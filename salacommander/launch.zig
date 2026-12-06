// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! Programs salacommander starts in a context of their own -- an
//! `open_actions` reader, the F4 editor, sudoedit -- and their exits.
//!
//! The loop never waits on one: `Launcher.spawn` starts it in a process
//! group of its own and keeps it in a list, and `takeExited` hands back,
//! one at a time and without blocking, any that have since exited. The
//! loop polls (`poll_ms`) while the list isn't empty, so an exit with
//! nothing else happening is still noticed. Quitting leaves them be.
//!
//! What an exit means for the panes -- reread them, put Shift+F4's cursor
//! on the file it made (`Landing`) -- is `ui.zig`'s; this knows only the
//! processes, and what to say about one that failed (`exitMessage`).

const std = @import("std");
const sudo = @import("sudo.zig");

/// How long the loop waits for an event while a launched program is
/// still running, so one that exits with nothing else happening is
/// still noticed (and the panes reread) without a keystroke.
pub const poll_ms = 250;

/// Shift+F4's new file, which only exists once the editor has saved it:
/// when the editor exits, pane `pane` lands on `path` if it never left
/// the directory it was showing. One that went elsewhere -- even back
/// again -- has a cursor the user put there since, and keeps it.
pub const Landing = struct {
    pane: usize,
    path: []const u8,
    /// The pane's `visits` when the editor started.
    visits: u64,
    /// The side's `Ui.shown_serial` then: a different tab shown since
    /// counts as having gone elsewhere, even one on the same directory.
    serial: u64,
};

/// A started program that hasn't been reaped yet.
pub const Launched = struct {
    pid: std.posix.pid_t,
    /// What the bar calls it. Owned.
    name: []u8,
    /// sudoedit's stderr, read for the bar once it exits. Owned: closed
    /// with the entry.
    complaint: ?sudo.Complaint,
    /// Where to put the cursor once it exits. `land.path` is owned.
    land: ?Landing,

    pub fn deinit(self: Launched, alloc: std.mem.Allocator, io: std.Io) void {
        alloc.free(self.name);
        if (self.complaint) |c| c.close(io);
        if (self.land) |l| alloc.free(l.path);
    }
};

/// One that has exited, from `takeExited`. `deinit` it when done.
pub const Exited = struct {
    launched: Launched,
    term: std.process.Child.Term,
};

pub const Launcher = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    running: std.ArrayList(Launched) = .empty,

    pub fn init(alloc: std.mem.Allocator, io: std.Io) Launcher {
        return .{ .alloc = alloc, .io = io };
    }

    /// Forgets every entry without touching the processes: they outlive
    /// salacommander.
    pub fn deinit(self: *Launcher) void {
        for (self.running.items) |l| l.deinit(self.alloc, self.io);
        self.running.deinit(self.alloc);
    }

    pub fn isEmpty(self: *const Launcher) bool {
        return self.running.items.len == 0;
    }

    /// Starts `argv` in `cwd`, named `name` in the bar, with stderr kept
    /// in `complaint` (when given) so a failure can say why, and `land`
    /// (when given) to put the cursor on once it exits. Takes `complaint`
    /// over, closing it when the child is reaped or failed to start;
    /// `land` is copied. The spawn's own error is returned for the bar.
    pub fn spawn(self: *Launcher, argv: []const []const u8, name: []const u8, complaint: ?sudo.Complaint, cwd: []const u8, land: ?Landing) !void {
        // Everything the entry needs is in hand before the child starts:
        // one that's running with nothing tracking it would never be
        // reaped.
        var entry = self.newEntry(name, complaint, land) catch |err| {
            if (complaint) |c| c.close(self.io);
            return err;
        };
        const child = std.process.spawn(self.io, .{
            .argv = argv,
            .cwd = .{ .path = cwd },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = if (complaint) |c| c.stdio() else .ignore,
            // A group of its own, like the shell panel's: a Ctrl+C the
            // shell that started us sends our group, or the host's
            // SIGHUP when our pane closes, is not for a program that has
            // a context of its own and outlives us.
            .pgid = 0,
        }) catch |err| {
            entry.deinit(self.alloc, self.io);
            return err;
        };
        entry.pid = child.id.?;
        self.running.appendAssumeCapacity(entry);
    }

    /// An entry for a child not yet started (its `pid` is filled in once
    /// it is), with room reserved for it in the list. Owns copies of
    /// `name` and `land`, and takes `complaint` over only on success.
    fn newEntry(self: *Launcher, name: []const u8, complaint: ?sudo.Complaint, land: ?Landing) !Launched {
        try self.running.ensureUnusedCapacity(self.alloc, 1);
        const owned_name = try self.alloc.dupe(u8, name);
        errdefer self.alloc.free(owned_name);
        const owned_land: ?Landing = if (land) |l| .{ .pane = l.pane, .path = try self.alloc.dupe(u8, l.path), .visits = l.visits, .serial = l.serial } else null;
        return .{ .pid = 0, .name = owned_name, .complaint = complaint, .land = owned_land };
    }

    /// The next program that has exited, now reaped and out of the list,
    /// or null when none has. Never waits.
    pub fn takeExited(self: *Launcher) ?Exited {
        for (self.running.items, 0..) |l, i| {
            const term = pollExit(l.pid) orelse continue;
            return .{ .launched = self.running.orderedRemove(i), .term = term };
        }
        return null;
    }

    /// What the bar says about `done`, in `buf`: null when it went fine,
    /// else what it last said on stderr if that was kept (sudoedit), or
    /// its status.
    pub fn exitMessage(self: *const Launcher, done: Exited, buf: []u8) ?[]const u8 {
        if (done.term.success()) return null;
        const l = done.launched;
        var why_buf: [512]u8 = undefined;
        const why = if (l.complaint) |c| c.last(self.io, &why_buf) else "";
        if (why.len > 0) return std.fmt.bufPrint(buf, "{s}: {s}", .{ l.name, why }) catch l.name;
        return switch (done.term) {
            .exited => |code| std.fmt.bufPrint(buf, "{s} exited with {d}", .{ l.name, code }) catch l.name,
            .unknown => null,
            else => std.fmt.bufPrint(buf, "{s} was killed", .{l.name}) catch l.name,
        };
    }
};

/// `pid`'s exit status if it has exited (and is now reaped), null while
/// it's still running. Never waits. A pid waitpid no longer knows
/// (ECHILD) counts as gone, with nothing to say about how.
pub fn pollExit(pid: std.posix.pid_t) ?std.process.Child.Term {
    var status: c_int = 0;
    const r = std.c.waitpid(pid, &status, std.c.W.NOHANG);
    if (r == 0) return null;
    if (r < 0) return .{ .unknown = 0 };
    const st: u32 = @bitCast(status);
    if (std.c.W.IFEXITED(st)) return .{ .exited = std.c.W.EXITSTATUS(st) };
    if (std.c.W.IFSIGNALED(st)) return .{ .signal = std.c.W.TERMSIG(st) };
    return .{ .unknown = st };
}
