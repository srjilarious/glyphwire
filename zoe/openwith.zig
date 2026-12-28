// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! Opening a sidebar entry in some other program: `openAssociated`
//! (Ctrl+click, Alt+click, Alt+Enter) runs what its extension maps to in
//! `open_actions` over the built-in table (`applib/openaction.zig`), and
//! `openSystem` (Ctrl+Alt+click, Super+click, Super+Enter) hands it to
//! `xdg-open`, except in a remote session, where it only says it can't.
//!
//! An associated program is a glyphwire client, or a terminal program
//! behind `gw-shell --run`. Either way it opens a context of its own,
//! which the host stacks over zoe's and gives the keyboard to; zoe
//! carries on underneath and never waits for it. It is remembered
//! (`Opened`) only so its exit can be collected, and mentioned if it
//! failed: `reap` looks each `childexit.poll_ms` while any is out.

const std = @import("std");
const applib = @import("applib");
const childexit = applib.childexit;
const openaction = applib.openaction;
const openexternal = applib.openexternal;

const remote = @import("remote.zig");
const treepane = @import("treepane.zig");
const ui = @import("ui.zig");
const Ui = ui.Ui;

/// A started program that hasn't been reaped yet.
pub const Program = struct {
    pid: std.posix.pid_t,
    /// What the statusline calls it. Owned.
    name: []u8,
};

/// Every program opened from the sidebar that is still running.
pub const Opened = struct {
    running: std.ArrayList(Program) = .empty,

    /// Forgets them without touching the processes: they outlive zoe.
    pub fn deinit(self: *Opened, alloc: std.mem.Allocator) void {
        for (self.running.items) |p| alloc.free(p.name);
        self.running.deinit(alloc);
    }
};

/// `openAssociated`: the entry under the tree's cursor in its program.
/// A folder opens or closes, as Enter does.
pub fn openAssociated(self: *Ui) !void {
    const entry = self.tree.at(self.tree.cursor) orelse return;
    if (entry.is_dir) return treepane.treeActivate(self);
    const user: []const openaction.Action = if (self.config) |cfg| cfg.open_actions else &.{};
    const action = openaction.resolveAction(user, entry.path) orelse return openSystem(self);
    self.status_dirty = true;

    var arena: std.heap.ArenaAllocator = .init(self.alloc);
    defer arena.deinit();
    var argv_buf: [openaction.max_args][]const u8 = undefined;
    const argv = openaction.buildCommand(arena.allocator(), &argv_buf, action.command, entry.path, action.terminal) catch |err| {
        self.buf.ed.setStatus("E: open_actions \"{s}\": {t}", .{ action.command, err });
        return;
    };
    // Named for the program, not for the gw-shell that gives a terminal
    // one its screen.
    const name = argv[if (action.terminal) openaction.terminal_prefix.len else 0];
    start(self, argv, name, std.fs.path.dirname(entry.path) orelse "/") catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => self.buf.ed.setStatus("E: couldn't run {s} ({t})", .{ name, err }),
    };
}

/// `openSystem`: the entry under the tree's cursor to `xdg-open`. Not
/// asked about even when it's executable: the user picked this entry, it
/// isn't a link someone else wrote.
pub fn openSystem(self: *Ui) !void {
    const entry = self.tree.at(self.tree.cursor) orelse return;
    self.status_dirty = true;
    openexternal.spawn(self.io, self.environ, entry.path) catch |err| {
        switch (err) {
            error.RemoteSession => self.buf.ed.setStatus("E: {s}", .{openexternal.remote_refusal}),
            else => self.buf.ed.setStatus("E: couldn't run xdg-open ({t})", .{err}),
        }
        return;
    };
    self.buf.ed.setStatus(" Opening {s} with xdg-open", .{entry.name});
}

fn start(self: *Ui, argv: []const []const u8, name: []const u8, cwd: []const u8) !void {
    const opened = &self.opened;
    // In hand before the child starts: one running with nothing tracking
    // it would never be reaped.
    try opened.running.ensureUnusedCapacity(self.alloc, 1);
    const owned_name = try self.alloc.dupe(u8, name);
    errdefer self.alloc.free(owned_name);
    // Opens in the pane we are in now, but not on our screen.
    var env = try self.shell.openedEnv();
    defer env.deinit();
    // For the shell panel only: a `zoe` run anywhere else is its own.
    _ = env.swapRemove(remote.env_var);
    const child = try std.process.spawn(self.io, .{
        .argv = argv,
        .environ_map = &env,
        .cwd = .{ .path = cwd },
        // This pane's stdout is the shell's screen, underneath zoe.
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        // A group of its own: a Ctrl+C or hangup meant for zoe's isn't
        // for a program with a context of its own.
        .pgid = 0,
    });
    opened.running.appendAssumeCapacity(.{ .pid = child.id.?, .name = owned_name });
    if (!self.timers.armed(.opened)) self.timers.armIn(self.io, .opened, childexit.poll_ms);
}

/// The `opened` timer: collects the programs that have exited, saying so
/// on the statusline if one failed, and looks again later if any haven't.
pub fn reap(self: *Ui) void {
    const running = &self.opened.running;
    var i: usize = 0;
    while (i < running.items.len) {
        const term = childexit.poll(running.items[i].pid) orelse {
            i += 1;
            continue;
        };
        const done = running.orderedRemove(i);
        defer self.alloc.free(done.name);
        var buf: [256]u8 = undefined;
        if (childexit.message(term, done.name, &buf)) |msg| {
            self.buf.ed.setStatus("E: {s}", .{msg});
            self.status_dirty = true;
        }
    }
    if (running.items.len > 0) self.timers.armIn(self.io, .opened, childexit.poll_ms);
}
