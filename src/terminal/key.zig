//! Key presses decoded from the terminal's input bytes.

// std
const std = @import("std");

// ====================================================================================================
// Types
// ====================================================================================================

pub const Key = union(enum) {
    /// A printable character, including space.
    char: u21,
    /// Ctrl plus a lowercase letter, e.g. `'d'` for Ctrl-D.
    ctrl: u8,
    enter,
    tab,
    backspace,
    escape,
    up,
    down,
    left,
    right,
    home,
    end,
    page_up,
    page_down,
    /// A key release is consumed without sending an action to the viewer.
    release,
    /// A sequence ptz doesn't use, such as F-keys or a stray query reply.
    unknown,

    pub const Decoded = struct {
        key: Key,
        /// Bytes consumed, at least one.
        len: u32,
    };

    /// Decodes the first key in `bytes`, which must not be empty, or returns
    /// null if `bytes` ends inside a sequence; decode again once more bytes
    /// have arrived. A lone ESC is ambiguous; the caller resolves it as
    /// Escape only after an input timeout.
    pub fn decode(bytes: []const u8) ?Decoded {
        std.debug.assert(bytes.len > 0);
        const byte = bytes[0];
        switch (byte) {
            0x1b => return decodeEscape(bytes),
            '\r', '\n' => return .{ .key = .enter, .len = 1 },
            '\t' => return .{ .key = .tab, .len = 1 },
            0x7f, 0x08 => return .{ .key = .backspace, .len = 1 },
            0x01...0x07, 0x0b, 0x0c, 0x0e...0x1a => return .{ .key = .{ .ctrl = 'a' + byte - 1 }, .len = 1 },
            0x00, 0x1c...0x1f => return .{ .key = .unknown, .len = 1 },
            else => {},
        }
        const len = std.unicode.utf8ByteSequenceLength(byte) catch return .{ .key = .unknown, .len = 1 };
        for (bytes[1..@min(len, bytes.len)], 1..) |continuation, i| {
            if (continuation & 0xc0 != 0x80) return .{ .key = .unknown, .len = @intCast(i) };
        }
        if (len > bytes.len) return null;
        const char = std.unicode.utf8Decode(bytes[0..len]) catch return .{ .key = .unknown, .len = len };
        return .{ .key = .{ .char = char }, .len = len };
    }

    fn decodeEscape(bytes: []const u8) ?Decoded {
        std.debug.assert(bytes[0] == 0x1b);
        if (bytes.len == 1) return null;
        // SS3 sequences (`ESC O A`) are what arrow keys send in application mode.
        if (bytes[1] == 'O') {
            if (bytes.len < 3) return null;
            if (bytes[2] < 0x20 or bytes[2] > 0x7e) return .{ .key = .unknown, .len = 2 };
            return .{ .key = finalKey(bytes[2], 0), .len = 3 };
        }
        // OSC, DCS and APC strings, e.g. stray replies to queries, run to
        // ST (`ESC \`) or BEL.
        if (bytes[1] == ']' or bytes[1] == 'P' or bytes[1] == '_') {
            for (bytes[2..], 2..) |byte, i| {
                if (byte == 0x07) return .{ .key = .unknown, .len = @intCast(i + 1) };
                if (byte == 0x1b and i + 1 < bytes.len and bytes[i + 1] == '\\') {
                    return .{ .key = .unknown, .len = @intCast(i + 2) };
                }
            }
            return null;
        }
        if (bytes[1] != '[') return .{ .key = .escape, .len = 1 };

        // CSI: parameters and intermediates, then a final byte in 0x40...0x7e.
        var end: u32 = 2;
        while (end < bytes.len) : (end += 1) {
            // A new escape, control key or UTF-8 character interrupts a
            // truncated sequence. Leave it for the next decode.
            if (bytes[end] < 0x20 or bytes[end] > 0x7e) return .{ .key = .unknown, .len = end };
            if (bytes[end] >= 0x40) break;
        } else return null;

        // Kitty also reports press, repeat and release on legacy CSI keys
        // such as arrows and Page Down, using the same modifier field.
        var fields = std.mem.splitScalar(u8, bytes[2..end], ';');
        const first = fields.first();
        var mod_field = std.mem.splitScalar(u8, fields.next() orelse "", ':');
        const mod_text = mod_field.first();
        const event = mod_field.next() orelse "1";
        const key: Key = blk: {
            if (mod_field.next() != null or fields.next() != null) break :blk .unknown;
            if (std.mem.eql(u8, event, "3")) break :blk .release;
            if (!(std.mem.eql(u8, event, "1") or std.mem.eql(u8, event, "2"))) break :blk .unknown;
            if (bytes[end] != 'u') break :blk finalKey(bytes[end], std.fmt.parseInt(u8, first, 10) catch 0);

            // CSI-u distinguishes Ctrl-I from Tab. Disregard lock keys
            // when matching shortcuts.
            var code_field = std.mem.splitScalar(u8, first, ':');
            const code = std.fmt.parseInt(u8, code_field.first(), 10) catch 0;
            const mods = if (mod_text.len == 0) 1 else std.fmt.parseInt(u8, mod_text, 10) catch 0;
            if (mods == 0) break :blk .unknown;
            const modifiers = (mods - 1) & 63;
            if (modifiers == 4 and code >= 'a' and code <= 'z') break :blk .{ .ctrl = code };
            if (modifiers != 0) break :blk .unknown;
            break :blk switch (code) {
                9 => .tab,
                13 => .enter,
                27 => .escape,
                127 => .backspace,
                else => .unknown,
            };
        };
        return .{ .key = key, .len = end + 1 };
    }

    /// Maps a CSI or SS3 final byte, with the first parameter for `~` keys.
    fn finalKey(final: u8, param: u8) Key {
        return switch (final) {
            'A' => .up,
            'B' => .down,
            'C' => .right,
            'D' => .left,
            'H' => .home,
            'F' => .end,
            '~' => switch (param) {
                1, 7 => .home,
                4, 8 => .end,
                5 => .page_up,
                6 => .page_down,
                else => .unknown,
            },
            else => .unknown,
        };
    }
};

// ====================================================================================================
// Tests
// ====================================================================================================

fn expectKeys(input: []const u8, expected: []const Key) !void {
    var rest = input;
    for (expected) |key| {
        const decoded = Key.decode(rest).?;
        try std.testing.expectEqual(key, decoded.key);
        rest = rest[decoded.len..];
    }
    try std.testing.expectEqual(0, rest.len);
}

test "plain, control and multi-byte keys" {
    try expectKeys("j\x04\x15:\xc3\xa9\r\x7f", &.{
        .{ .char = 'j' },  .{ .ctrl = 'd' }, .{ .ctrl = 'u' }, .{ .char = ':' },
        .{ .char = 0xe9 }, .enter,           .backspace,
    });
}

test "a broken UTF-8 sequence leaves the next key intact" {
    try expectKeys("\xc3q", &.{ .unknown, .{ .char = 'q' } });
    try expectKeys("\xe2q", &.{ .unknown, .{ .char = 'q' } });
    try expectKeys("\xf0\x9f\x1b[A", &.{ .unknown, .up });
}

test "escape sequences for navigation keys" {
    try expectKeys("\x1b[A\x1bOB\x1b[1;5C\x1b[5~\x1b[6~\x1b[H\x1b[4~", &.{
        .up, .down, .right, .page_up, .page_down, .home, .end,
    });
}

test "lone escape and unrecognized sequences" {
    try std.testing.expectEqual(null, Key.decode("\x1b"));
    try expectKeys("\x1bx", &.{ .escape, .{ .char = 'x' } });
    // A query reply and an F-key are skipped as single units.
    try expectKeys("\x1b[?62;22c\x1b[15~q", &.{ .unknown, .unknown, .{ .char = 'q' } });
    try expectKeys("\x1b_Gi=31;OK\x1b\\\x1b]11;rgb:0/0/0\x07j", &.{ .unknown, .unknown, .{ .char = 'j' } });
}

test "a sequence cut off at the end waits for the rest" {
    try std.testing.expectEqual(null, Key.decode("\x1b[1;5"));
    try std.testing.expectEqual(null, Key.decode("\x1bO"));
    try std.testing.expectEqual(null, Key.decode("\xc3"));
    try std.testing.expectEqual(null, Key.decode("\x1b_Gi=31;OK\x1b"));
    try expectKeys("\x1b[1;5C", &.{.right});
}

test "CSI-u distinguishes the Ctrl-I press and release from legacy Tab" {
    try expectKeys("\x1b[105;5u\x1b[105;5:3u\tj", &.{ .{ .ctrl = 'i' }, .release, .tab, .{ .char = 'j' } });
}

test "navigation keys act on press and repeat but not release" {
    try expectKeys("\x1b[1;1B\x1b[1;1:2B\x1b[1;1:3B\x1b[6;1~\x1b[6;1:3~", &.{
        .down, .down, .release, .page_down, .release,
    });
}

test "interrupted navigation sequences preserve control keys and following sequences" {
    try expectKeys("\x1b[1;\x03\x1bO\x1b[B\x1b[\xc3\xa9", &.{
        .unknown, .{ .ctrl = 'c' }, .unknown, .down, .unknown, .{ .char = 0xe9 },
    });
}
