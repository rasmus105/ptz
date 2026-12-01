//! Ranked matches for a document's preorder outline. A query computes the
//! result order once, which the viewer then uses for drawing and navigation.

// std
const std = @import("std");

// project
const document = @import("../document/main.zig");

// local
const search = @import("search.zig");

// aliases
const Contents = @This();

// ====================================================================================================
// Constants
// ====================================================================================================

const tokens_max = (search.query_max + 1) / 2;

// ====================================================================================================
// Types
// ====================================================================================================

const Token = struct {
    bytes: []const u8,
    codepoints: usize,
};

pub const Match = struct {
    index: u32,
    direct: u16 = 0,
    score: u16 = 0,

    fn before(_: void, a: Match, b: Match) bool {
        if (a.direct != b.direct) return a.direct > b.direct;
        if (a.score != b.score) return a.score > b.score;
        return a.index < b.index;
    }
};

// ====================================================================================================
// Fields
// ====================================================================================================

outline: ?document.Outline,
filter: []const u8,
matches: []const Match,
selected: u32,
first: u32,

// ====================================================================================================
// Public API
// ====================================================================================================

/// Every token must match the heading or an ancestor. ASCII letters ignore
/// case; non-ASCII characters match exactly. An empty query keeps outline order.
pub fn rank(entries: []const document.Outline.Entry, query: []const u8, matches: *[document.outline_entries_max]Match) usize {
    var tokens: [tokens_max]Token = undefined;
    var token_count: usize = 0;
    var words = std.mem.tokenizeAny(u8, query, " \t");
    while (words.next()) |word| {
        for (tokens[0..token_count]) |token| {
            if (std.ascii.eqlIgnoreCase(token.bytes, word)) break;
        } else {
            tokens[token_count] = .{
                .bytes = word,
                .codepoints = std.unicode.utf8CountCodepoints(word) catch unreachable,
            };
            token_count += 1;
        }
    }
    if (token_count == 0) {
        for (matches[0..entries.len], 0..) |*match, index| match.* = .{ .index = @intCast(index) };
        return entries.len;
    }

    var ancestors: [document.outline_depth_max][tokens_max]u16 = undefined;
    var count: usize = 0;
    for (entries, 0..) |entry, index| {
        var match: Match = .{ .index = @intCast(index) };
        var complete = true;
        for (tokens[0..token_count], 0..) |token, i| {
            // In preorder the previous entry at the parent depth is this
            // heading's parent. Carry its best score along each branch.
            const inherited = if (entry.depth == 0) 0 else ancestors[entry.depth - 1][i];
            const direct = tokenScore(entry.title, token);
            ancestors[entry.depth][i] = @max(direct, inherited);
            if (direct > 0) match.direct += 1;
            const score = if (direct > 0) direct else inherited;
            if (score == 0) complete = false;
            match.score += score;
        }
        if (!complete) continue;
        matches[count] = match;
        count += 1;
    }
    std.mem.sortUnstable(Match, matches[0..count], {}, Match.before);
    return count;
}

// ====================================================================================================
// Private Functions
// ====================================================================================================

fn tokenScore(title: []const u8, token: Token) u16 {
    const word = token.bytes;
    if (word.len > title.len) return 0;
    if (word.len == title.len) return if (std.ascii.eqlIgnoreCase(title, word)) 512 else 0;

    if (std.ascii.findIgnoreCase(title, word)) |first| {
        if (first == 0) return 400;
        // A later word start is more useful than an earlier mid-word hit.
        for (first..title.len - word.len + 1) |pos| {
            const prev = title[pos - 1];
            if (prev < 0x80 and !std.ascii.isAlphanumeric(prev) and
                std.ascii.eqlIgnoreCase(title[pos..][0..word.len], word))
                return 400 - @as(u16, @intCast(@min(pos, 63)));
        }
        return 256 - @as(u16, @intCast(@min(first, 63)));
    }
    if (token.codepoints == 1) return 0;

    var cursor: usize = 0;
    var offset: usize = 0;
    var best: u16 = 0;
    while (cursor < title.len) {
        const from = cursor;
        // Match whole codepoints, then tighten the start. Score successive
        // disjoint occurrences so repeated letters keep the scan linear.
        var chars: std.unicode.Utf8Iterator = .{ .bytes = word, .i = 0 };
        while (chars.nextCodepointSlice()) |char| {
            const pos = std.ascii.findIgnoreCasePos(title, cursor, char) orelse return best;
            cursor = pos + char.len;
        }
        var start = cursor;
        var end = word.len;
        while (end > 0) {
            var lead = end - 1;
            while (word[lead] & 0xc0 == 0x80) lead -= 1;
            const char = word[lead..end];
            start -= char.len;
            while (!std.ascii.eqlIgnoreCase(title[start..][0..char.len], char)) start -= 1;
            end = lead;
        }
        const skipped = title[from..start];
        offset += std.unicode.utf8CountCodepoints(skipped) catch skipped.len;
        const matched = title[start..cursor];
        const span = std.unicode.utf8CountCodepoints(matched) catch matched.len;
        const gaps = span - token.codepoints;
        const start_penalty: u16 = @intCast(@min(offset, 31));
        best = @max(best, 128 - @as(u16, @intCast(@min(gaps * 4 + start_penalty, 127))));
        if (gaps == 1) break;
        offset += span;
    }
    return best;
}

// ====================================================================================================
// Tests
// ====================================================================================================

test "fuzzy paths rank direct hits before descendants and keep outline order without a query" {
    const entries = [_]document.Outline.Entry{
        .{ .title = "Installation", .parent = null, .depth = 0, .destination = null },
        .{ .title = "Configuration", .parent = 0, .depth = 1, .destination = null },
        .{ .title = "Examples", .parent = 1, .depth = 2, .destination = null },
        .{ .title = "Uninstallation", .parent = null, .depth = 0, .destination = null },
        .{ .title = "Configuration", .parent = 3, .depth = 1, .destination = null },
        .{ .title = "Installation Configuration", .parent = null, .depth = 0, .destination = null },
    };
    var matches: [document.outline_entries_max]Match = undefined;
    const ranked = rank(&entries, "INST cfg", &matches);
    try std.testing.expectEqual(4, ranked);
    for (matches[0..ranked], [4]u32{ 5, 1, 4, 2 }) |match, expected| {
        try std.testing.expectEqual(expected, match.index);
    }
    const all = rank(&entries, " ", &matches);
    try std.testing.expectEqual(entries.len, all);
    for (matches[0..all], 0..) |match, index| try std.testing.expectEqual(index, match.index);
}

test "fuzzy ranking finds later compact matches and measures gaps in codepoints" {
    const entries = [_]document.Outline.Entry{
        .{ .title = "a---------b a-b", .parent = null, .depth = 0, .destination = null },
        .{ .title = "a-----b", .parent = null, .depth = 0, .destination = null },
        .{ .title = "a--b", .parent = null, .depth = 0, .destination = null },
        .{ .title = "a\xe4\xb8\x96b", .parent = null, .depth = 0, .destination = null },
    };
    var matches: [document.outline_entries_max]Match = undefined;
    const ranked = rank(&entries, "ab", &matches);
    try std.testing.expectEqual(entries.len, ranked);
    for (matches[0..ranked], [4]u32{ 3, 2, 0, 1 }) |match, expected| {
        try std.testing.expectEqual(expected, match.index);
    }
}
