// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! Following each pane's directory on disk, so a file another program
//! writes, deletes or renames shows up without Ctrl+R.
//!
//! Only the shown tab of each side is followed: a hidden tab is re-read
//! when it's switched to (`Ui.tabShown`), so it needs no watch while
//! it's out of sight.
//!
//! How a directory is followed is its `Source`, picked per directory
//! from the `dir_watch` setting (`Mode`) and the filesystem it's on
//! (`sourceFor`):
//!
//!  - `.inotify`: the kernel says when the directory or anything in it
//!    changed (`applib/inotify.zig`), so a file growing under a download
//!    shows its new size too. The re-read waits `settle_ms` for a burst
//!    to finish, and comes at most every `min_gap_ms` while events keep
//!    arriving, so a busy directory can't spin the loop.
//!  - `.poll`: the directory itself is stat'ed every `poll_ms` and
//!    re-read when its mtime or inode moved. That catches entries coming,
//!    going and being renamed, not a file changing in place. It's what
//!    `.auto` uses on a network or FUSE mount (`isRemoteFs`), where
//!    inotify only sees what this machine did.
//!  - `.off`: never re-read on its own.
//!
//! A future backend that isn't a local path at all (an sftp pane) would
//! be another `Source`, with `sourceFor` the place that picks it.
//!
//! The re-read itself, and what happens when the directory is gone, are
//! the caller's (`Ui.followDirs`): this only says *when*.

const std = @import("std");
const builtin = @import("builtin");
const glyphwire = @import("glyphwire");
const inotify_mod = @import("applib").inotify;
const linux = std.os.linux;

/// `dir_watch` in salacommander.conf.lua.
pub const Mode = enum {
    /// inotify, but polling on network and FUSE mounts. The default.
    auto,
    /// inotify everywhere, network mounts included.
    inotify,
    /// Polling everywhere.
    poll,
    /// Never: the listing changes only on Ctrl+R or salacommander's own
    /// operations.
    off,
};

/// How one directory is followed. See the module doc.
pub const Source = enum { inotify, poll, off };

/// How often a `.poll` directory is stat'ed.
pub const poll_ms = 1000;

/// How long after an inotify event the re-read runs: long enough for a
/// save-by-rename or an `rm -r` to finish, so the listing shows where
/// the burst ended rather than the middle of it.
pub const settle_ms = 50;

/// The least time between two re-reads of one directory while events
/// keep coming (a download, a build writing into it).
pub const min_gap_ms = 500;

const ns_per_ms = std.time.ns_per_ms;

/// The source for a directory. `remote` is `isRemoteFs` of it, and
/// `have_inotify` whether the watcher is running (it may have failed to
/// start, in which case inotify modes fall back to polling).
pub fn sourceFor(mode: Mode, remote: bool, have_inotify: bool) Source {
    return switch (mode) {
        .off => .off,
        .poll => .poll,
        .inotify => if (have_inotify) .inotify else .poll,
        .auto => if (have_inotify and !remote) .inotify else .poll,
    };
}

/// Whether a `statfs` `f_type` is a filesystem whose files can change
/// from another machine: there inotify sees only local writes, so `.auto`
/// polls. FUSE is in the list as a whole -- sshfs, rclone and virtiofs
/// all report it, and a local FUSE filesystem only pays a stat a second.
pub fn isRemoteFs(magic: u64) bool {
    return switch (magic) {
        0x6969, // NFS
        0x517B, // SMB
        0xFF534D42, // CIFS
        0xFE534D42, // SMB2
        0x65735546, // FUSE (sshfs, rclone, virtiofs, ...)
        0x01021997, // 9p
        0x00C36400, // Ceph
        0x5346414F, // AFS
        0x6B414653, // kAFS
        0x73757245, // Coda
        0x0000564C, // NCP
        0x01161970, // GFS2
        0x7461636F, // OCFS2
        => true,
        else => false,
    };
}

/// `path`'s filesystem type (`statfs`'s `f_type`), or null when it can't
/// be asked: not Linux, an architecture whose `struct statfs` doesn't
/// lead with a 64-bit `f_type`, or the call failing. Null reads as local.
pub fn fsMagic(path: []const u8) ?u64 {
    if (builtin.os.tag != .linux) return null;
    switch (builtin.cpu.arch) {
        .x86_64, .aarch64, .riscv64 => {},
        else => return null,
    }
    var z: [std.fs.max_path_bytes + 1]u8 = undefined;
    if (path.len >= z.len) return null;
    @memcpy(z[0..path.len], path);
    z[path.len] = 0;
    // `struct statfs` is 120 bytes on these architectures; room to spare.
    var buf: [32]u64 = undefined;
    const rc = linux.syscall2(.statfs, @intFromPtr(&z), @intFromPtr(&buf));
    if (linux.errno(rc) != .SUCCESS) return null;
    return buf[0];
}

/// What polling compares: the directory's mtime moves when an entry is
/// added, removed or renamed, and its inode when the directory itself
/// was replaced.
pub const Stamp = struct {
    mtime_ns: i96,
    inode: u64,

    pub fn eql(a: Stamp, b: Stamp) bool {
        return a.mtime_ns == b.mtime_ns and a.inode == b.inode;
    }
};

/// Whether a polled directory changed: its stamp moved, or it was there
/// and isn't any more (or the other way round).
pub fn stampChanged(known: ?Stamp, current: ?Stamp) bool {
    const a = known orelse return current != null;
    const b = current orelse return true;
    return !a.eql(b);
}

/// When a change first noticed at `pending_ns` should be re-read:
/// `settle_ms` after it, and not within `min_gap_ms` of the last re-read.
pub fn dueAt(pending_ns: i96, last_reload_ns: ?i96) i96 {
    const settled = pending_ns + settle_ms * ns_per_ms;
    const last = last_reload_ns orelse return settled;
    return @max(settled, last + min_gap_ms * ns_per_ms);
}

/// One side's shown directory and how it's being followed.
pub const Side = struct {
    /// The directory `source` was picked for. Owned; empty before the
    /// first `sync`.
    path: []u8 = &.{},
    source: Source = .off,
    /// Under `.poll`: the stamp the listing was read against.
    stamp: ?Stamp = null,
    /// When a change was noticed that hasn't been re-read yet.
    pending_ns: ?i96 = null,
    last_reload_ns: ?i96 = null,
};

pub const Watch = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    mode: Mode,
    /// Running under `.auto` and `.inotify`, unless it failed to start.
    inotify: ?*inotify_mod.Watcher = null,
    /// Why the watcher didn't start, for the bar to say once.
    start_error: ?anyerror = null,
    sides: [2]Side = .{ .{}, .{} },
    /// When the `.poll` sides are next stat'ed.
    next_poll_ns: i96 = 0,

    /// Starts the inotify watcher when `mode` wants one. A watcher that
    /// can't start (not Linux, out of instances) leaves `start_error`
    /// set and everything polling instead (`sourceFor`).
    pub fn init(alloc: std.mem.Allocator, io: std.Io, mode: Mode, listener: ?*glyphwire.InputListener) Watch {
        var self: Watch = .{ .alloc = alloc, .io = io, .mode = mode };
        if (mode == .auto or mode == .inotify) {
            self.inotify = inotify_mod.Watcher.start(alloc, listener) catch |err| blk: {
                self.start_error = err;
                break :blk null;
            };
        }
        return self;
    }

    pub fn deinit(self: *Watch) void {
        if (self.inotify) |w| w.stop();
        for (&self.sides) |*s| self.alloc.free(s.path);
    }

    /// Points the sides at the directories now shown. Run every loop
    /// turn, which costs a compare per side when nothing moved -- cheaper
    /// than hooking every place a pane changes directory or tab. A side
    /// whose directory changed picks its source again, starts a fresh
    /// stamp and drops a pending re-read meant for the old one.
    pub fn sync(self: *Watch, paths: [2][]const u8) !void {
        for (&self.sides, paths) |*s, path| {
            if (std.mem.eql(u8, s.path, path)) continue;
            const copy = try self.alloc.dupe(u8, path);
            self.alloc.free(s.path);
            s.path = copy;
            const remote = if (fsMagic(path)) |m| isRemoteFs(m) else false;
            s.source = sourceFor(self.mode, remote, self.inotify != null);
            s.stamp = if (s.source == .poll) self.stampOf(path) else null;
            s.pending_ns = null;
        }
        const w = self.inotify orelse return;
        w.begin();
        for (self.sides) |s| {
            if (s.source == .inotify) try w.want(s.path);
        }
        try w.sweep();
    }

    /// Collects what changed since the last call and says which sides are
    /// due a re-read at `now_ns`. A side reported due is taken as re-read
    /// (`markReloaded`), so the caller must re-read it. `hold` (a drag or
    /// a rename field over the listing) notes changes but reports none,
    /// leaving them pending for a later call.
    pub fn due(self: *Watch, now_ns: i96, hold: bool) [2]bool {
        self.collect(now_ns);
        var out: [2]bool = .{ false, false };
        if (hold) return out;
        for (&self.sides, &out) |*s, *o| {
            const pending = s.pending_ns orelse continue;
            if (now_ns < dueAt(pending, s.last_reload_ns)) continue;
            self.markReloaded(s, now_ns);
            o.* = true;
        }
        return out;
    }

    /// When the loop has to wake next for `due` to have anything to say,
    /// or null to wait for events alone (inotify wakes the loop itself).
    pub fn nextWakeNs(self: *const Watch, hold: bool) ?i96 {
        var next: ?i96 = null;
        for (self.sides) |s| {
            const at: ?i96 = if (s.pending_ns) |p|
                (if (hold) null else dueAt(p, s.last_reload_ns))
            else if (s.source == .poll)
                self.next_poll_ns
            else
                null;
            if (at) |a| next = if (next) |n| @min(n, a) else a;
        }
        return next;
    }

    /// Turns inotify reports and poll stamps into `pending_ns`.
    fn collect(self: *Watch, now_ns: i96) void {
        if (self.inotify) |w| {
            // `changed` first: taking it re-arms the watcher's wake, and
            // an event landing after it sets its bit before waking again.
            // The other order could take the bits, miss a wake that found
            // `changed` still set, and leave a later bit unread.
            _ = w.takeChanged();
            const mask = w.takeFired();
            for (&self.sides) |*s| {
                if (s.source != .inotify) continue;
                if (w.firedIn(mask, s.path) and s.pending_ns == null) s.pending_ns = now_ns;
            }
        }
        if (now_ns >= self.next_poll_ns) {
            var polled = false;
            for (&self.sides) |*s| {
                if (s.source != .poll) continue;
                polled = true;
                if (s.pending_ns == null and stampChanged(s.stamp, self.stampOf(s.path))) s.pending_ns = now_ns;
            }
            if (polled) self.next_poll_ns = now_ns + poll_ms * ns_per_ms;
        }
    }

    /// Stamped before the caller's read, so a change landing during it
    /// moves the mtime past the stamp and is seen next poll.
    fn markReloaded(self: *Watch, s: *Side, now_ns: i96) void {
        s.pending_ns = null;
        s.last_reload_ns = now_ns;
        if (s.source == .poll) s.stamp = self.stampOf(s.path);
    }

    fn stampOf(self: *Watch, path: []const u8) ?Stamp {
        const st = std.Io.Dir.cwd().statFile(self.io, path, .{}) catch return null;
        return .{ .mtime_ns = st.mtime.nanoseconds, .inode = st.inode };
    }
};
