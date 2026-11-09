// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! Tab completion of a filename on the `:` line, and the popup that
//! lists the candidates.
//!
//! Tab on a path argument (`:e`, `:w`, `:sp`, `:vs`, `:cd`, ...) completes
//! the last path segment before the caret against its directory, read by
//! `applib/pathcomplete`'s `scanDir` -- the same rule gw-shell's Tab uses,
//! dotfiles only once the segment starts with `.`. One match is filled
//! in outright (a directory with its `/`, ready for the next Tab); more
//! than one fill in what they share and open the popup over the `:` line,
//! where Tab / Shift+Tab / Up / Down pick, Enter takes the pick into the
//! line (it does not run the command) and Escape closes the popup only.
//!
//! The argument is the *rest of the line*, not a space-delimited word:
//! zoe's `:e` takes everything after the command as one path, spaces and
//! all, so completion has to agree with it about where the path starts.
//!
//! Pure, apart from what the caller hands in -- `zoe/ui.zig` does the
//! scan and the drawing; this decides what to scan and keeps the list.

const std = @import("std");
const pathcomplete = @import("applib").pathcomplete;

/// The commands whose argument is a path, and whether only directories
/// make sense for it.
const path_commands = [_]struct { name: []const u8, dirs_only: bool }{
    .{ .name = "e", .dirs_only = false },
    .{ .name = "edit", .dirs_only = false },
    .{ .name = "e!", .dirs_only = false },
    .{ .name = "edit!", .dirs_only = false },
    .{ .name = "w", .dirs_only = false },
    .{ .name = "write", .dirs_only = false },
    .{ .name = "w!", .dirs_only = false },
    .{ .name = "write!", .dirs_only = false },
    .{ .name = "view", .dirs_only = false },
    .{ .name = "open", .dirs_only = false },
    .{ .name = "saveas", .dirs_only = false },
    .{ .name = "wq", .dirs_only = false },
    .{ .name = "wq!", .dirs_only = false },
    .{ .name = "x", .dirs_only = false },
    .{ .name = "x!", .dirs_only = false },
    .{ .name = "sp", .dirs_only = false },
    .{ .name = "split", .dirs_only = false },
    .{ .name = "vs", .dirs_only = false },
    .{ .name = "vsp", .dirs_only = false },
    .{ .name = "vsplit", .dirs_only = false },
    .{ .name = "cd", .dirs_only = true },
    .{ .name = "chdir", .dirs_only = true },
    .{ .name = "addfolder", .dirs_only = true },
    .{ .name = "rmfolder", .dirs_only = true },
    .{ .name = "wssave", .dirs_only = false },
    .{ .name = "wsopen", .dirs_only = false },
    .{ .name = "wsopen!", .dirs_only = false },
};

/// Where the path being completed sits on the `:` line.
pub const Target = struct {
    /// Byte offset of the start of the last path segment -- the text a
    /// pick replaces, up to the caret.
    seg_start: usize,
    /// The directory part as typed (`src/`, `~/code/`, empty for the
    /// working directory), with `~` still unexpanded.
    dir: []const u8,
    /// The typed start of the last segment, what entries must begin with.
    prefix: []const u8,
    /// `:cd` -- only directories are candidates.
    dirs_only: bool,
};

/// What Tab at byte `caret` of `line` (the `:` line's text, without the
/// colon) should complete, or null when the caret is not in a path
/// argument: the command isn't one that takes a path, or the caret is
/// still on the command name.
pub fn target(line: []const u8, caret: usize) ?Target {
    std.debug.assert(caret <= line.len);
    // Leading blanks before the command are allowed, as runCommand trims.
    const name_start = std.mem.indexOfNone(u8, line, " \t") orelse return null;
    const name_end = std.mem.indexOfAnyPos(u8, line, name_start, " \t") orelse return null;
    if (caret <= name_end) return null;

    const name = line[name_start..name_end];
    const dirs_only = for (path_commands) |c| {
        if (std.mem.eql(u8, c.name, name)) break c.dirs_only;
    } else return null;

    // The argument starts at its first non-blank; a caret still in the
    // blanks completes from an empty argument right there.
    const arg_start = @min(caret, std.mem.indexOfNonePos(u8, line, name_end, " \t") orelse line.len);
    const word = line[arg_start..caret];
    const dp = pathcomplete.dirPrefix(word);
    return .{
        .seg_start = arg_start + dp.dir.len,
        .dir = dp.dir,
        .prefix = dp.prefix,
        .dirs_only = dirs_only,
    };
}

/// The list helpers and the popup's list are `applib/pathcomplete`'s,
/// shared with salacommander's path field.
pub const keepDirs = pathcomplete.keepDirs;
pub const insertion = pathcomplete.insertion;
pub const Menu = pathcomplete.Menu;
