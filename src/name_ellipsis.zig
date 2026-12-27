// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: MPL-2.0

//! Where a file name too long for its place is cut. Shared by the table's
//! `.ellipsis_middle` cells and the programs that cut names themselves
//! (`applib/names.zig`), so one name looks the same in both.

const std = @import("std");
const unicode_width = @import("unicode_width.zig");
const codepointWidth = unicode_width.codepointWidth;
const stringWidth = unicode_width.stringWidth;

/// The window's preference for long file names (`host.conf.lua`
/// `name_ellipsis`, `get_display_options`).
pub const NameEllipsis = enum {
    /// `Some Show - S01…E07.mkv`: the start and the extension survive.
    middle,
    /// `Some Show - S01E0…`.
    end,
};

/// What is left of a cut text: `text[0..head]`, an ellipsis (one cell),
/// `text[tail..]`.
pub const Cut = struct { head: usize, tail: usize };

/// How to fit `text` in `width` cells, or null when it fits as it is.
/// Never splits a codepoint, so with wide ones the result can be a cell
/// or two short. `text` must be valid UTF-8.
///
/// `.middle` gives each side half. For a path the end gets more, up to
/// three quarters, when that keeps the whole last name: the directories
/// in the middle are the part to lose.
pub fn cut(text: []const u8, width: usize, mode: NameEllipsis) ?Cut {
    const total = stringWidth(text);
    if (total <= width) return null;
    if (width == 0) return .{ .head = 0, .tail = text.len };
    const keep = width - 1;
    const tail_cols = switch (mode) {
        .end => 0,
        .middle => tail: {
            const half = keep / 2;
            const body = std.mem.trimEnd(u8, text, "/");
            const slash = std.mem.lastIndexOfScalar(u8, body, '/') orelse break :tail half;
            const name = stringWidth(text[slash..]);
            break :tail if (name > half and name <= keep - keep / 4) name else half;
        },
    };
    return .{ .head = prefix(text, keep - tail_cols), .tail = suffix(text, total, tail_cols) };
}

/// The bytes of `text` that fit in `cols` cells from the start.
fn prefix(text: []const u8, cols: usize) usize {
    var used: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        used += codepointWidth(std.unicode.utf8Decode(text[i..][0..len]) catch 0xFFFD);
        if (used > cols) break;
        i += len;
    }
    return i;
}

/// Where the last `cols` cells of `text` (`total` cells wide) start.
fn suffix(text: []const u8, total: usize, cols: usize) usize {
    var left = total;
    var i: usize = 0;
    while (i < text.len and left > cols) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        left -|= codepointWidth(std.unicode.utf8Decode(text[i..][0..len]) catch 0xFFFD);
        i += len;
    }
    // A mark goes with the character that was cut.
    while (i < text.len and unicode_width.joinsPrevious(text[i..])) i = unicode_width.clusterEnd(text, i);
    return i;
}
