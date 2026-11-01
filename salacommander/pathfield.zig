// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! Completion in the Alt+D path field: the dim hint drawn after the
//! caret, and what Tab completes.
//!
//! The whole field is one path (spaces and all, as `Ui.resolveTyped`
//! reads it), so the segment being completed is everything after the
//! last `/` before the caret. Only directories are offered: the field
//! changes the pane's directory, so a file would only be a dead end.
//!
//! The hint works the way gw-shell's does. A directory the pane has
//! been to (its `DirHistory.recent`, newest first) that starts with what
//! is typed wins, written the way it was typed -- absolute, or `~/...`
//! when the field starts with `~`; otherwise the first directory on disk
//! whose name starts with the last segment, with its `/`. No disk hint
//! is given for an empty segment (every directory would match) or when
//! the segment already names a directory exactly, so a bare path never
//! grows a guess it didn't ask for. Right or End at the end of the field
//! takes the hint whole; Tab completes from disk (`Ui.completePathField`).
//!
//! Pure: `Ui` does the reads and checks that a history entry still
//! exists before showing it, as gw-shell skips gone paths.

const std = @import("std");
const pathcomplete = @import("applib").pathcomplete;

/// Where the segment Tab completes sits in the field.
pub const Target = struct {
    /// Byte offset of the start of the last segment -- the text a pick
    /// replaces, up to the caret.
    seg_start: usize,
    /// The directory part as typed (`/usr/`, `~/code/`, empty for the
    /// pane's own directory), with `~` still unexpanded.
    dir: []const u8,
    /// The typed start of the last segment, what entries must begin with.
    prefix: []const u8,
};

/// What Tab at byte `caret` of the field's `text` completes. Leading
/// blanks are skipped, as `Ui.resolveTyped` trims them.
pub fn target(text: []const u8, caret: usize) Target {
    std.debug.assert(caret <= text.len);
    const start = @min(caret, std.mem.indexOfNone(u8, text, " ") orelse text.len);
    const dp = pathcomplete.dirPrefix(text[start..caret]);
    return .{ .seg_start = start + dp.dir.len, .dir = dp.dir, .prefix = dp.prefix };
}

/// The rest of `dir` (absolute, a history entry) after `typed`, when
/// `dir` is a longer path that starts with it -- matched as written, or
/// in its `~/` form when `typed` starts with `~` and `home` is known.
/// Borrows `dir` or `buf`; null when it doesn't extend `typed`.
pub fn historyTail(typed: []const u8, dir: []const u8, home: ?[]const u8, buf: []u8) ?[]const u8 {
    if (typed.len == 0) return null;
    const shown: []const u8 = if (typed[0] == '~') blk: {
        const h = home orelse return null;
        if (!std.mem.startsWith(u8, dir, h)) return null;
        const rest = dir[h.len..];
        if (rest.len > 0 and rest[0] != '/') return null;
        break :blk std.fmt.bufPrint(buf, "~{s}", .{rest}) catch return null;
    } else dir;
    if (shown.len <= typed.len or !std.mem.startsWith(u8, shown, typed)) return null;
    return shown[typed.len..];
}

/// The disk hint for `prefix` among `matches` (directories, sorted by
/// name): the first one's rest after `prefix`, plus `/`. Null for an
/// empty prefix, or when one of them is `prefix` itself. Caller owns it.
pub fn diskTail(alloc: std.mem.Allocator, prefix: []const u8, matches: []const pathcomplete.Match) !?[]u8 {
    if (prefix.len == 0) return null;
    var first: ?[]const u8 = null;
    for (matches) |m| {
        if (!m.is_dir or !std.mem.startsWith(u8, m.name, prefix)) continue;
        if (m.name.len == prefix.len) return null;
        if (first == null) first = m.name;
    }
    const name = first orelse return null;
    return try std.mem.concat(alloc, u8, &.{ name[prefix.len..], "/" });
}
