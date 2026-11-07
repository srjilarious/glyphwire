// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! What a session with no `.zoe-workspace` of its own remembers between
//! runs: the sidebar's width and whether it is shown, and the editor
//! groups with their tabs -- exactly what a `.zoe-workspace` carries
//! under `sidebar` and `editors`, so the file *is* one, in zoe's state
//! directory instead of next to a project. Reusing the format means one
//! parser, one writer and one restore path (`workspaceglue.restoreEditors`) for both.
//!
//! `zoe.conf.lua`'s `session_memory` picks which file:
//!
//! - `"global"` (the default): one `session.zoe-workspace` for every plain
//!   session, wherever it was started. Whatever the last zoe left is what
//!   the next one opens with.
//! - `"folders"`: one file per set of sidebar folders,
//!   `sessions/<hash>.zoe-workspace`, hashed the way untitled backups are
//!   scoped (`backup.scopeKey`), so each project comes back as it was left.
//! - `"off"`: nothing is read or written.
//!
//! The folders written into the file are informational only: a plain
//! session's folders are the command line's, never the file's. Started
//! with a file argument (`zoe foo.zig`), zoe takes only the sidebar from
//! it and, on the way out, writes the sidebar back over the groups it
//! found there rather than replacing them with the one file it was asked
//! to open (`workspaceglue.saveSession`).
//!
//! Written where the workspace file would be: `:q`, `:wq` and the window
//! closing, never `:q!`.

const std = @import("std");
const workspaceglue = @import("workspaceglue.zig");
const backup = @import("backup.zig");
const workspace = @import("workspace.zig");

pub const Memory = enum { global, folders, off };

/// The global file's name, and the per-folder files' extension.
const global_name = "session" ++ workspace.zoe_extension;

/// `$XDG_STATE_HOME/glyphwire/zoe`, else `$HOME/.local/state/glyphwire/zoe`,
/// owned. Null with neither set.
pub fn stateDir(alloc: std.mem.Allocator, environ: *const std.process.Environ.Map) !?[]u8 {
    if (environ.get("XDG_STATE_HOME")) |xdg| {
        if (xdg.len > 0) return try std.fs.path.join(alloc, &.{ xdg, "glyphwire", "zoe" });
    }
    const home = environ.get("HOME") orelse return null;
    return try std.fs.path.join(alloc, &.{ home, ".local", "state", "glyphwire", "zoe" });
}

/// The session file for `folders` under `memory`, owned and absolute, or
/// null when `memory` is `off` or there is no state directory.
pub fn filePath(
    alloc: std.mem.Allocator,
    environ: *const std.process.Environ.Map,
    memory: Memory,
    folders: []const []const u8,
) !?[]u8 {
    if (memory == .off) return null;
    const dir = (try stateDir(alloc, environ)) orelse return null;
    defer alloc.free(dir);
    return try pathIn(alloc, dir, memory, folders);
}

/// `filePath` under an already-known state directory: what the tests use.
pub fn pathIn(alloc: std.mem.Allocator, dir: []const u8, memory: Memory, folders: []const []const u8) !?[]u8 {
    switch (memory) {
        .off => return null,
        .global => return try std.fs.path.join(alloc, &.{ dir, global_name }),
        .folders => {
            var key_buf: [4096]u8 = undefined;
            const key = backup.scopeKey(&key_buf, null, folders);
            var name_buf: [32 + workspace.zoe_extension.len]u8 = undefined;
            const name = std.fmt.bufPrint(&name_buf, "{x:0>16}" ++ workspace.zoe_extension, .{backup.hash(key)}) catch unreachable;
            return try std.fs.path.join(alloc, &.{ dir, "sessions", name });
        },
    }
}

/// Reads the session file at `path`, or null when it is missing or
/// unreadable: a session that can't be remembered starts fresh rather
/// than failing.
pub fn load(alloc: std.mem.Allocator, io: std.Io, path: []const u8) ?workspace.Workspace {
    return workspace.load(alloc, io, "/", path) catch null;
}

/// Writes `snap` to `path`, creating its directory (`0700`, like the
/// backups beside it) first.
pub fn save(alloc: std.mem.Allocator, io: std.Io, path: []const u8, snap: workspace.Snapshot) !void {
    const dir = std.fs.path.dirname(path) orelse "/";
    _ = try std.Io.Dir.cwd().createDirPathStatus(io, dir, .fromMode(0o700));
    const written = try workspace.save(alloc, io, "/", path, snap);
    alloc.free(written);
}
