//! Rendered tiles: waiting to be uploaded to the terminal, or uploaded.
//! Keeps the terminal's image memory within a budget by deleting the least
//! recently used tiles, and never deletes tiles used in the current frame.

// std
const std = @import("std");

// project
const graphics = @import("../graphics/main.zig");
const viewer = @import("../viewer/main.zig");

// aliases
const Cache = @This();
const Tile = viewer.Tile;

// ====================================================================================================
// Constants
// ====================================================================================================

/// Image ids are shared with other programs in the terminal; ptz's start
/// here ("pt") to stay clear of the small ids most programs use.
const image_id_base: graphics.ImageId = 0x7074_0000;

/// Upper bound on decoded pixel bytes tracked as uploaded. Terminals can
/// enforce a smaller quota; missing-image replies invalidate those entries.
pub const uploaded_bytes_max = 256 * 1024 * 1024;

/// Pixel bytes of rendered tiles kept while not wanted, e.g. when scrolling
/// back. Shared memory tiles hold this much memory in the kernel.
pub const pending_bytes_max = 128 * 1024 * 1024;

comptime {
    // A frame's tiles must fit, or eviction would have to delete visible ones.
    std.debug.assert(viewer.wanted_bytes_max <= uploaded_bytes_max);
}

// ====================================================================================================
// Types
// ====================================================================================================

const Entry = struct {
    id: graphics.ImageId,
    state: union(enum) {
        pending: graphics.Encoded,
        uploaded,
        /// Kept so the tile isn't requested again.
        failed,
    },
    /// `clock` when last used.
    last_used: u64,
};

// ====================================================================================================
// Fields
// ====================================================================================================

entries: std.AutoArrayHashMapUnmanaged(Tile, Entry),
/// Names remain owned after eviction until the terminal consumes the upload.
transfers: std.ArrayList(graphics.Transfer),
transfer_bytes: u64,
transfer_budget_bytes: u64,
next_id: graphics.ImageId,
/// Budgets; the constants above except in tests.
uploaded_budget_bytes: u64,
/// Terminal memory occupied by the search palette.
reserved_bytes: u64 = 0,
pending_budget_bytes: u64,
uploaded_bytes: u64,
pending_bytes: u64,
/// Advanced once per frame by `evict`.
clock: u64,
visible: [viewer.tiles_max]Tile,
visible_len: usize,
/// Recovery is bounded for an unchanged view: a quota smaller than the view
/// cannot be fixed by endlessly retransmitting the images it just evicted.
recoveries: usize,
generation: u32 = 0,
/// Only a reload of the same file may borrow the previous load's pixels.
previous_generation: ?u32 = null,

// ====================================================================================================
// Public API
// ====================================================================================================

pub fn init(uploaded_budget_bytes: u64, pending_budget_bytes: u64) Cache {
    return .{
        .entries = .empty,
        .transfers = .empty,
        .transfer_bytes = 0,
        .transfer_budget_bytes = uploaded_bytes_max,
        .next_id = image_id_base,
        .uploaded_budget_bytes = uploaded_budget_bytes,
        .pending_budget_bytes = pending_budget_bytes,
        .uploaded_bytes = 0,
        .pending_bytes = 0,
        .clock = 1,
        .visible = undefined,
        .visible_len = 0,
        .recoveries = 0,
    };
}

pub fn deinit(cache: *Cache, gpa: std.mem.Allocator) void {
    for (cache.entries.values()) |entry| if (entry.state == .pending) entry.state.pending.deinit(gpa);
    cache.entries.deinit(gpa);
    for (cache.transfers.items) |transfer| transfer.deinit();
    cache.transfers.deinit(gpa);
    cache.* = undefined;
}

/// Takes ownership of `encoded`.
pub fn put(cache: *Cache, gpa: std.mem.Allocator, tile: Tile, encoded: graphics.Encoded) std.mem.Allocator.Error!void {
    std.debug.assert(encoded.width == tile.width());
    std.debug.assert(encoded.height == tile.height());
    errdefer encoded.deinit(gpa);
    const slot = try cache.entries.getOrPut(gpa, tile);
    if (slot.found_existing) return encoded.deinit(gpa);
    cache.pending_bytes += bytes(tile);
    slot.value_ptr.* = .{ .id = cache.next_id, .state = .{ .pending = encoded }, .last_used = cache.clock };
    cache.next_id = if (cache.next_id == std.math.maxInt(graphics.ImageId)) image_id_base else cache.next_id + 1;
}

pub fn putFailed(cache: *Cache, gpa: std.mem.Allocator, tile: Tile) std.mem.Allocator.Error!void {
    const slot = try cache.entries.getOrPut(gpa, tile);
    if (!slot.found_existing) slot.value_ptr.* = .{ .id = 0, .state = .failed, .last_used = cache.clock };
}

pub fn beginDocument(cache: *Cache, generation: u32, moved: bool) void {
    std.debug.assert(generation > cache.generation);
    cache.previous_generation = if (moved or cache.generation == 0) null else cache.generation;
    cache.generation = generation;
}

/// Protects visible uploads before making room for new ones. Prefetch tiles
/// may be kept decoded without competing for the terminal's image quota.
pub fn beginFrame(cache: *Cache, visible: []const Tile) void {
    const previous = cache.visible[0..cache.visible_len];
    const changed = previous.len != visible.len or changed: {
        for (previous, visible) |a, b| if (!std.meta.eql(a, b)) break :changed true;
        break :changed false;
    };
    if (changed) {
        @memcpy(cache.visible[0..visible.len], visible);
        cache.visible_len = visible.len;
        cache.recoveries = 0;
        var index: usize = 0;
        while (index < cache.entries.count()) {
            if (cache.entries.values()[index].state == .failed) cache.entries.swapRemoveAt(index) else index += 1;
        }
    }
    for (visible) |tile| _ = cache.shown(tile);
}

/// A completed tile only needs a frame for visible upload or cache eviction.
pub fn needsFrame(cache: *const Cache, tile: Tile) bool {
    if (cache.pending_bytes > cache.pending_budget_bytes) return true;
    for (cache.visible[0..cache.visible_len]) |visible| {
        if (std.meta.eql(visible, tile)) return true;
    }
    return false;
}

pub fn reserve(cache: *Cache, writer: *std.Io.Writer, amount: u64) std.Io.Writer.Error!void {
    if (amount > cache.reserved_bytes)
        try cache.deleteUploaded(writer, cache.uploaded_budget_bytes -| amount);
    cache.reserved_bytes = amount;
}

/// Forgets only the failed id. A delayed reply cannot discard a replacement
/// upload, which receives a fresh id through `put`.
pub fn reject(cache: *Cache, reply: graphics.Reply) enum { ignored, retry, failed } {
    if (reply.status == .ok) return .ignored;
    // Transfers outlive cache eviction, but an error confirms the terminal
    // has finished trying to read that object even if its tile is gone.
    var transfer_index: usize = 0;
    while (transfer_index < cache.transfers.items.len) {
        if (cache.transfers.items[transfer_index].image == reply.image) {
            const transfer = cache.transfers.swapRemove(transfer_index);
            cache.transfer_bytes -= transfer.bytes;
            transfer.deinit();
        } else transfer_index += 1;
    }
    for (cache.entries.values(), 0..) |*entry, index| {
        if (entry.id != reply.image or entry.state != .uploaded) continue;
        const tile = cache.entries.keys()[index];
        cache.uploaded_bytes -= bytes(tile);
        var visible = false;
        for (cache.visible[0..cache.visible_len]) |shown_tile| {
            if (tile.sameArea(shown_tile) and cache.shown(shown_tile) == reply.image) {
                visible = true;
                break;
            }
        }
        if (reply.status == .not_found and reply.placement == 1 and
            (!visible or cache.recoveries < 2 * cache.visible_len))
        {
            cache.entries.swapRemoveAt(index);
            if (!visible) return .ignored;
            cache.recoveries += 1;
            return .retry;
        }
        entry.state = .failed;
        return if (visible) .failed else .ignored;
    }
    return .ignored;
}

/// Marks pending work as used and returns uncached tiles in order. Uploaded
/// tiles are protected only by `beginFrame`/`shown`, not by prefetch requests.
pub fn findMissing(cache: *Cache, tiles: []const Tile, missing: []Tile) []Tile {
    std.debug.assert(missing.len >= tiles.len);
    var len: usize = 0;
    for (tiles) |tile| {
        if (cache.entries.getPtr(tile)) |entry| {
            if (entry.state != .uploaded) entry.last_used = cache.clock;
        } else {
            missing[len] = tile;
            len += 1;
        }
    }
    return missing[0..len];
}

/// Uploads pending tiles in order, bounding both output bytes and decoded
/// image bytes by `budget_bytes`. Returns whether uploads remain.
pub fn upload(cache: *Cache, gpa: std.mem.Allocator, writer: *std.Io.Writer, tiles: []const Tile, budget_bytes: usize) (std.mem.Allocator.Error || std.Io.Writer.Error)!bool {
    var index: usize = 0;
    while (index < cache.transfers.items.len) {
        if (cache.transfers.items[index].pending()) {
            index += 1;
        } else {
            cache.transfer_bytes -= cache.transfers.swapRemove(index).bytes;
        }
    }
    var written: usize = 0;
    for (tiles) |tile| {
        const pending = cache.entries.get(tile) orelse continue;
        if (pending.state != .pending) continue;
        const encoded = pending.state.pending;
        // The first upload always goes, so a huge tile can't stall forever.
        const cost = @max(encoded.transmitLen(), bytes(tile));
        if (written > 0 and written + cost > budget_bytes) return true;
        written += cost;
        if (encoded.data == .shared_memory) {
            // A non-consuming terminal must not leave unlimited kernel memory
            // linked outside the cache's image budgets.
            if (bytes(tile) > cache.transfer_budget_bytes -| cache.transfer_bytes) return error.OutOfMemory;
            try cache.transfers.ensureUnusedCapacity(gpa, 1);
        }
        // Make room first: a terminal over its quota deletes images on its
        // own, starting with those not on screen, which ptz would then
        // place as if they were still there.
        try cache.deleteUploaded(writer, cache.uploaded_budget_bytes -| cache.reserved_bytes -| bytes(tile));
        const entry = cache.entries.getPtr(tile).?;
        entry.state = .failed;
        cache.pending_bytes -= bytes(tile);
        if (try graphics.transmit(gpa, writer, entry.id, encoded)) |transfer| {
            cache.transfers.appendAssumeCapacity(transfer);
            cache.transfer_bytes += transfer.bytes;
        }
        entry.state = .uploaded;
        cache.uploaded_bytes += bytes(tile);
    }
    return false;
}

/// The uploaded image to show for `tile`: its own, or while that isn't
/// uploaded, one of the same area from another version (an older load of
/// the document, or the other colours).
pub fn shown(cache: *Cache, tile: Tile) ?graphics.ImageId {
    var candidate = tile;
    for ([_]?u32{ tile.generation, cache.previous_generation }) |generation| {
        candidate.generation = generation orelse break;
        for ([_]bool{ tile.dark, !tile.dark }) |dark| {
            candidate.dark = dark;
            const entry = cache.entries.getPtr(candidate) orelse continue;
            // A fallback is temporary. Don't leave stale content on screen
            // indefinitely if the replacement failed to render or upload.
            if (entry.state == .failed and candidate.generation == tile.generation and dark == tile.dark)
                return null;
            if (entry.state == .uploaded) {
                entry.last_used = cache.clock;
                return entry.id;
            }
        }
    }
    return null;
}

/// Ends the frame: forgets failures not seen this frame, so they are tried
/// again when back in view, and drops the least recently used pending and
/// uploaded tiles until each kind fits its budget. Tiles used this frame
/// are kept.
pub fn evict(cache: *Cache, gpa: std.mem.Allocator, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    var index: usize = 0;
    while (index < cache.entries.count()) {
        const entry = cache.entries.values()[index];
        const tile = cache.entries.keys()[index];
        if (tile.generation < cache.generation and
            !(tile.generation == cache.previous_generation and entry.state == .uploaded))
        {
            switch (entry.state) {
                .pending => |encoded| {
                    encoded.deinit(gpa);
                    cache.pending_bytes -= bytes(tile);
                },
                .uploaded => {
                    try graphics.free(writer, entry.id);
                    cache.uploaded_bytes -= bytes(tile);
                },
                .failed => {},
            }
            cache.entries.swapRemoveAt(index);
        } else if (entry.state == .failed and entry.last_used < cache.clock) {
            cache.entries.swapRemoveAt(index);
        } else index += 1;
    }
    while (cache.pending_bytes > cache.pending_budget_bytes) {
        const evicted = cache.leastRecentlyUsed(.pending) orelse break;
        cache.entries.values()[evicted].state.pending.deinit(gpa);
        cache.pending_bytes -= bytes(cache.entries.keys()[evicted]);
        cache.entries.swapRemoveAt(evicted);
    }
    try cache.deleteUploaded(writer, cache.uploaded_budget_bytes -| cache.reserved_bytes);
    cache.clock += 1;
}

/// Forgets all tiles, deleting uploaded ones from the terminal as far as
/// `writer` still works: this runs while shutting down, when the terminal
/// may be gone.
pub fn clear(cache: *Cache, gpa: std.mem.Allocator, writer: *std.Io.Writer) void {
    for (cache.entries.values()) |entry| switch (entry.state) {
        .pending => |encoded| encoded.deinit(gpa),
        .uploaded => graphics.free(writer, entry.id) catch {},
        .failed => {},
    };
    cache.entries.clearRetainingCapacity();
    for (cache.transfers.items) |transfer| transfer.deinit();
    cache.transfers.clearRetainingCapacity();
    cache.transfer_bytes = 0;
    cache.uploaded_bytes = 0;
    cache.pending_bytes = 0;
    cache.visible_len = 0;
    cache.recoveries = 0;
}

// ====================================================================================================
// Private Functions
// ====================================================================================================

fn bytes(tile: Tile) u64 {
    return @as(u64, tile.width()) * tile.height() * 4;
}

/// Deletes the least recently used uploaded tiles not used this frame until
/// at most `limit` bytes are uploaded, or no such tiles are left.
fn deleteUploaded(cache: *Cache, writer: *std.Io.Writer, limit: u64) std.Io.Writer.Error!void {
    while (cache.uploaded_bytes > limit) {
        const evicted = cache.leastRecentlyUsed(.uploaded) orelse break;
        try graphics.free(writer, cache.entries.values()[evicted].id);
        cache.uploaded_bytes -= bytes(cache.entries.keys()[evicted]);
        cache.entries.swapRemoveAt(evicted);
    }
}

/// The index of the least recently used entry in `state`, not used this
/// frame.
fn leastRecentlyUsed(cache: *const Cache, state: std.meta.Tag(@FieldType(Entry, "state"))) ?usize {
    var oldest: ?usize = null;
    for (cache.entries.values(), 0..) |entry, index| {
        if (entry.state != state or entry.last_used == cache.clock) continue;
        if (oldest == null or entry.last_used < cache.entries.values()[oldest.?].last_used) oldest = index;
    }
    return oldest;
}

// ====================================================================================================
// Tests
// ====================================================================================================

/// A 16x16 tile: 1 KiB of pixels.
fn testTile(page: u32, generation: u32) Tile {
    return .{ .generation = generation, .page = page, .page_width = 16, .page_height = 16, .column = 0, .row = 0, .dark = false };
}

fn testEncoded(gpa: std.mem.Allocator) !graphics.Encoded {
    const canvas: graphics.Canvas = try .init(gpa, .direct, 16, 16);
    @memset(canvas.pixels, 0);
    return canvas.finish(gpa);
}

test "tiles are uploaded once and stand in for other versions of their area" {
    const gpa = std.testing.allocator;
    var cache: Cache = .init(1 << 20, 1 << 20);
    defer cache.deinit(gpa);
    var output: std.Io.Writer.Allocating = .init(gpa);
    defer output.deinit();

    cache.beginDocument(1, false);
    var missing: [2]Tile = undefined;
    try std.testing.expectEqual(2, cache.findMissing(&.{ testTile(0, 1), testTile(1, 1) }, &missing).len);
    try cache.put(gpa, testTile(0, 1), try testEncoded(gpa));
    try std.testing.expectEqual(null, cache.shown(testTile(0, 1)));
    try std.testing.expect(!try cache.upload(gpa, &output.writer, &.{testTile(0, 1)}, 1 << 20));
    const id = cache.shown(testTile(0, 1)).?;
    try std.testing.expectEqual(null, cache.shown(testTile(1, 1)));

    // Uploading again sends nothing.
    const sent = output.written().len;
    _ = try cache.upload(gpa, &output.writer, &.{testTile(0, 1)}, 1 << 20);
    try std.testing.expectEqual(sent, output.written().len);

    // A replacement may borrow these pixels only while it is still pending.
    try cache.put(gpa, testTile(1, 1), try testEncoded(gpa));
    cache.beginDocument(2, false);
    try cache.evict(gpa, &output.writer);
    try std.testing.expectEqual(0, cache.pending_bytes);
    try std.testing.expectEqual(id, cache.shown(testTile(0, 2)));
    try cache.putFailed(gpa, testTile(0, 2));
    try std.testing.expectEqual(null, cache.shown(testTile(0, 2)));
}

test "a delayed rejection matters only while the older image is still on screen" {
    const gpa = std.testing.allocator;
    for ([_]bool{ false, true }) |replaced| {
        var cache: Cache = .init(1 << 20, 1 << 20);
        defer cache.deinit(gpa);
        var output: std.Io.Writer.Allocating = .init(gpa);
        defer output.deinit();
        const old = testTile(0, 1);
        const current = testTile(0, 2);
        cache.beginDocument(1, false);
        cache.beginFrame(&.{old});
        try cache.put(gpa, old, try testEncoded(gpa));
        _ = try cache.upload(gpa, &output.writer, &.{old}, 1 << 20);
        const id = cache.shown(old).?;
        try cache.evict(gpa, &output.writer);

        cache.beginDocument(2, false);
        cache.beginFrame(&.{current});
        if (replaced) {
            try cache.put(gpa, current, try testEncoded(gpa));
            _ = try cache.upload(gpa, &output.writer, &.{current}, 1 << 20);
        }
        const response = cache.reject(.{ .image = id, .placement = null, .status = .rejected });
        if (replaced) {
            try std.testing.expect(response == .ignored);
            try std.testing.expect(cache.shown(current) != null);
        } else {
            try std.testing.expect(response == .failed);
            try std.testing.expect(cache.shown(current) == null);
        }
    }
}

test "each kind of tile is kept within its budget, least recently used first" {
    const gpa = std.testing.allocator;
    // Room for three uploaded and two pending 1 KiB tiles.
    var cache: Cache = .init(3 * 1024, 2 * 1024);
    defer cache.deinit(gpa);
    var output: std.Io.Writer.Allocating = .init(gpa);
    defer output.deinit();

    for (0..4) |page| {
        const tile = testTile(@intCast(page), 1);
        try cache.put(gpa, tile, try testEncoded(gpa));
        _ = try cache.upload(gpa, &output.writer, &.{tile}, 1 << 20);
        try cache.evict(gpa, &output.writer);
    }
    try std.testing.expectEqual(null, cache.shown(testTile(0, 1)));
    try std.testing.expect(cache.shown(testTile(1, 1)) != null);
    try std.testing.expectEqual(3 * 1024, cache.uploaded_bytes);

    // Put this frame, so kept until the next.
    for (10..13) |page| try cache.put(gpa, testTile(@intCast(page), 1), try testEncoded(gpa));
    try cache.evict(gpa, &output.writer);
    try std.testing.expectEqual(3 * 1024, cache.pending_bytes);
    try cache.evict(gpa, &output.writer);
    try std.testing.expectEqual(2 * 1024, cache.pending_bytes);
}

test "uploads delete old tiles first, so the terminal never holds more than the budget" {
    const gpa = std.testing.allocator;
    // Room for two 1 KiB tiles.
    var cache: Cache = .init(2 * 1024, 1 << 20);
    defer cache.deinit(gpa);
    var output: std.Io.Writer.Allocating = .init(gpa);
    defer output.deinit();

    for ([_][2]u32{ .{ 0, 1 }, .{ 2, 3 } }) |pages| {
        const tiles = [_]Tile{ testTile(pages[0], 1), testTile(pages[1], 1) };
        var missing: [2]Tile = undefined;
        _ = cache.findMissing(&tiles, &missing);
        for (tiles) |tile| try cache.put(gpa, tile, try testEncoded(gpa));
        _ = try cache.upload(gpa, &output.writer, &tiles, 1 << 20);
        try std.testing.expect(cache.uploaded_bytes <= 2 * 1024);
        try cache.evict(gpa, &output.writer);
    }
    try std.testing.expect(cache.shown(testTile(2, 1)) != null);
    try std.testing.expect(cache.shown(testTile(3, 1)) != null);
}

test "tiles used this frame are kept even over budget" {
    const gpa = std.testing.allocator;
    var cache: Cache = .init(1024, 1024);
    defer cache.deinit(gpa);
    var output: std.Io.Writer.Allocating = .init(gpa);
    defer output.deinit();

    const tiles = [_]Tile{ testTile(0, 1), testTile(1, 1), testTile(2, 1) };
    for (tiles) |tile| try cache.put(gpa, tile, try testEncoded(gpa));
    _ = try cache.upload(gpa, &output.writer, &tiles, 1 << 20);
    try cache.evict(gpa, &output.writer);
    try std.testing.expectEqual(3, cache.entries.count());
}

test "clear forgets everything even when the terminal is gone" {
    const gpa = std.testing.allocator;
    var cache: Cache = .init(1 << 20, 1 << 20);
    defer cache.deinit(gpa);
    var output: std.Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    try cache.put(gpa, testTile(0, 1), try testEncoded(gpa));
    _ = try cache.upload(gpa, &output.writer, &.{testTile(0, 1)}, 1 << 20);
    try cache.put(gpa, testTile(1, 1), try testEncoded(gpa));

    var failing: std.Io.Writer = .failing;
    cache.clear(gpa, &failing);
    try std.testing.expectEqual(0, cache.entries.count());
}

test "failed shared-memory output releases objects even after buffering" {
    const gpa = std.testing.allocator;
    for ([_]bool{ false, true }) |buffered| {
        var cache: Cache = .init(1024, 1024);
        defer cache.deinit(gpa);
        const canvas = try graphics.Canvas.init(gpa, .shared_memory, 16, 16);
        @memset(canvas.pixels, 255);
        const encoded = try canvas.finish(gpa);
        const name = encoded.data.shared_memory;
        defer name.unlink();
        try cache.put(gpa, testTile(0, 1), encoded);

        var buffer: [1024]u8 = undefined;
        var output: std.Io.Writer = .failing;
        if (buffered) output.buffer = &buffer;
        if (buffered) {
            try std.testing.expect(!try cache.upload(gpa, &output, &.{testTile(0, 1)}, 1024));
            try std.testing.expect(name.exists());
            try std.testing.expectError(error.WriteFailed, output.flush());
        } else {
            try std.testing.expectError(error.WriteFailed, cache.upload(gpa, &output, &.{testTile(0, 1)}, 1024));
        }
        cache.clear(gpa, &output);
        try std.testing.expect(!name.exists());
    }
}

test "eviction preserves a shared-memory upload until the terminal reads it" {
    const gpa = std.testing.allocator;
    var cache: Cache = .init(0, 0);
    defer cache.deinit(gpa);
    const canvas = try graphics.Canvas.init(gpa, .shared_memory, 16, 16);
    @memset(canvas.pixels, 255);
    const encoded = try canvas.finish(gpa);
    const name = encoded.data.shared_memory;
    defer name.unlink();
    const tile = testTile(0, 1);
    try cache.put(gpa, tile, encoded);
    var output: std.Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    try std.testing.expect(!try cache.upload(gpa, &output.writer, &.{tile}, 1024));
    const transmitted_len = output.written().len;
    const id = cache.shown(tile).?;
    try cache.evict(gpa, &output.writer);
    try cache.evict(gpa, &output.writer);
    try std.testing.expectEqual(null, cache.shown(tile));
    try std.testing.expect(name.exists());

    const Emulator = @import("../emulator/main.zig").Emulator;
    const emulator: *Emulator = try .create(std.testing.io, gpa, .{ .cols = 2, .rows = 2, .cell_width = 16, .cell_height = 16 });
    defer emulator.destroy();
    try emulator.output.writeAll(output.written()[0..transmitted_len]);
    try graphics.place(&emulator.output, .{
        .image = id,
        .source = .{ .x = 0, .y = 0, .width = 16, .height = 16 },
        .col = 0,
        .row = 0,
        .x_offset = 0,
        .y_offset = 0,
    });
    try emulator.output.flush();
    const screen = try emulator.screenshot(gpa);
    defer gpa.free(screen.pixels);
    try std.testing.expectEqual([4]u8{ 255, 255, 255, 255 }, screen.pixel(8, 8));
    try std.testing.expect(!name.exists());
    try std.testing.expect(!try cache.upload(gpa, &output.writer, &.{}, 1024));
}

test "a non-consuming terminal cannot retain unbounded shared memory" {
    const gpa = std.testing.allocator;
    var cache: Cache = .init(1024, 2048);
    defer cache.deinit(gpa);
    cache.transfer_budget_bytes = 1024;
    const first = try graphics.Canvas.init(gpa, .shared_memory, 16, 16);
    const first_encoded = try first.finish(gpa);
    defer first_encoded.data.shared_memory.unlink();
    const second = try graphics.Canvas.init(gpa, .shared_memory, 16, 16);
    const second_encoded = try second.finish(gpa);
    defer second_encoded.data.shared_memory.unlink();
    try cache.put(gpa, testTile(0, 1), first_encoded);
    try cache.put(gpa, testTile(1, 1), second_encoded);
    var output: std.Io.Writer.Allocating = .init(gpa);
    defer output.deinit();
    try std.testing.expect(!try cache.upload(gpa, &output.writer, &.{testTile(0, 1)}, 1024));
    const transmitted_len = output.written().len;
    try std.testing.expectError(error.OutOfMemory, cache.upload(gpa, &output.writer, &.{testTile(1, 1)}, 1024));
    try std.testing.expectEqual(transmitted_len, output.written().len);
    try std.testing.expect(first_encoded.data.shared_memory.exists());
    try std.testing.expect(second_encoded.data.shared_memory.exists());
    // The terminal releases this name after consuming its pixels.
    first_encoded.data.shared_memory.unlink();
    try std.testing.expect(!try cache.upload(gpa, &output.writer, &.{testTile(1, 1)}, 1024));
    try std.testing.expect(output.written().len > transmitted_len);
    cache.clear(gpa, &output.writer);
    try std.testing.expect(!first_encoded.data.shared_memory.exists());
    try std.testing.expect(!second_encoded.data.shared_memory.exists());
}
