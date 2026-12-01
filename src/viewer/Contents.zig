//! A filtered view of a document's preorder outline. Stable heading indices
//! let the selection survive edits without copying headings or allocating rows.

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

pub const Iterator = struct {
    entries: []const document.Outline.Entry,
    index: u32 = 0,
    tokens: [tokens_max][]const u8 = undefined,
    token_len: usize = 0,
    required: u64 = 0,
    masks: [document.outline_depth_max]u64 = undefined,

    pub fn next(iter: *Iterator) ?u32 {
        while (iter.index < iter.entries.len) {
            const index = iter.index;
            iter.index += 1;
            if (iter.token_len == 0) return index;
            const entry = iter.entries[index];
            // The previous entry at the parent depth is this heading's parent.
            var mask: u64 = if (entry.depth == 0) 0 else iter.masks[entry.depth - 1];
            for (iter.tokens[0..iter.token_len], 0..) |token, token_index| {
                const bit = @as(u64, 1) << @as(u6, @intCast(token_index));
                if (mask & bit == 0 and std.ascii.findIgnoreCase(entry.title, token) != null) mask |= bit;
            }
            iter.masks[entry.depth] = mask;
            if (mask == iter.required) return index;
        }
        return null;
    }
};

// ====================================================================================================
// Fields
// ====================================================================================================

outline: ?document.Outline,
filter: []const u8,
selected: ?u32,
first: u32,
count: u32,

// ====================================================================================================
// Public API
// ====================================================================================================

/// Each token may match the heading or an ancestor. ASCII letters ignore
/// case; other UTF-8 characters match exactly.
pub fn iterator(contents: Contents) Iterator {
    var iter: Iterator = .{ .entries = if (contents.outline) |outline| outline.entries else &.{} };
    var tokens = std.mem.tokenizeAny(u8, contents.filter, " \t");
    while (tokens.next()) |token| {
        iter.tokens[iter.token_len] = token;
        iter.required |= @as(u64, 1) << @as(u6, @intCast(iter.token_len));
        iter.token_len += 1;
    }
    return iter;
}
