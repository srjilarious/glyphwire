// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: MPL-2.0

//! "Something changed in these directories": an inotify instance whose
//! thread wakes a program's run loop (zoe's `file_watch`, see
//! `zoe/diskglue.zig`; gwmd's reload of the open file; salacommander's
//! `dir_watch`, see `salacommander/dirwatch.zig`).
//!
//! It also holds the one policy all three configs share (`Mode`): inotify
//! where it sees every change, polling where it can't. On a network or
//! FUSE mount (`isRemoteFs`) the kernel only reports what this machine
//! did, so `.auto` polls there. `follow` applies the policy per directory
//! and remembers the answer, so a caller syncing every loop turn asks the
//! filesystem once per directory, not once per turn.
//!
//! It only says *that* something changed, never what. A thread blocks on
//! the inotify fd, and any event at all sets `changed` and wakes the run
//! loop (`InputListener.wake`), which then stats whatever it cares about.
//! So there is no event decoding to get wrong: the kernel's job is to end
//! the wait early, and the stats decide.
//!
//! The one thing read out of an event is its watch descriptor, folded
//! into `fired` so a caller watching several directories can skip
//! re-reading the ones that stayed quiet (salacommander's two panes, see
//! `salacommander/dirwatch.zig`). That answer is allowed to be too big,
//! never too small: see `takeFired`.
//!
//! Directories are watched, not files: a file replaced by a rename (how
//! most editors save) is a new inode a file watch would lose, and a
//! directory watch also sees a deletion and a creation. The caller
//! re-syncs the set each turn of its loop with `begin` / `want` /
//! `sweep` -- a mark and sweep over a map, so a turn that changes nothing
//! allocates nothing. A directory that doesn't exist can't be watched;
//! a file that later appears in it is noticed when something else wakes
//! the check.
//!
//! The thread only reads the fd and flips an atomic. Adding and removing
//! watches is the main thread's, which the kernel allows on the same fd
//! from any thread.

const std = @import("std");
const builtin = @import("builtin");
const glyphwire = @import("glyphwire");
const linux = std.os.linux;

/// What a watched directory reports: content written, metadata touched,
/// entries created, deleted or renamed, and the directory itself going.
/// Opens and reads are left out, which matters: the caller stats and reads
/// these directories itself, and must not wake itself doing so.
/// How a program follows its directories: `file_watch` in zoe.conf.lua
/// and md.conf.lua, `dir_watch` in salacommander.conf.lua.
pub const Mode = enum {
    /// inotify, but polling on network and FUSE mounts. The default.
    auto,
    /// inotify everywhere, network mounts included.
    inotify,
    /// Polling everywhere.
    poll,
    /// Never: outside changes go unnoticed until the program re-reads on
    /// its own (a key, its own write).
    off,
};

/// How one directory is followed.
pub const Source = enum { inotify, poll, off };

/// The source for a directory. `remote` is `isRemote` of it, and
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

/// Whether `mode` wants a watcher started at all.
pub fn wantsWatcher(mode: Mode) bool {
    return mode == .auto or mode == .inotify;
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

/// Whether `path` is on a network or FUSE mount (`isRemoteFs`). One
/// `statfs`; a path that can't be asked reads as local.
pub fn isRemote(path: []const u8) bool {
    return if (fsMagic(path)) |m| isRemoteFs(m) else false;
}

const mask: u32 = linux.IN.MODIFY | linux.IN.ATTRIB | linux.IN.CLOSE_WRITE |
    linux.IN.MOVED_FROM | linux.IN.MOVED_TO | linux.IN.CREATE | linux.IN.DELETE |
    linux.IN.DELETE_SELF | linux.IN.MOVE_SELF | linux.IN.ONLYDIR;

pub const Watcher = struct {
    alloc: std.mem.Allocator,
    /// The inotify instance, non-blocking so the thread can drain it.
    fd: i32,
    /// An eventfd `stop` writes to, so the thread's `poll` returns.
    stop_fd: i32,
    thread: std.Thread,
    /// Woken on the first event after `takeChanged` cleared the flag.
    /// Null in tests, which read the flag instead.
    listener: ?*glyphwire.InputListener,
    /// Set by the thread on any event; cleared by `takeChanged`.
    changed: std.atomic.Value(bool) = .init(false),
    /// One bit per watch that reported since `takeFired`: bit
    /// `wd % 64` (`firedBit`). Set before `changed`, so a caller woken
    /// by `changed` finds the bits already there.
    fired: std.atomic.Value(u64) = .init(0),
    /// Watched directory -> its watch. Keys owned, NUL-terminated for the
    /// syscall.
    dirs: std.StringHashMapUnmanaged(Watch) = .empty,

    const Watch = struct {
        /// The inotify watch, or -1 for a directory `follow` decided to
        /// poll: kept in the map so the next sync remembers that without
        /// asking the filesystem again.
        wd: i32,
        /// Wanted this sync (`want` or `follow` since the last `begin`).
        seen: bool,
    };

    /// Starts the instance and its thread. `error.Unsupported` off Linux.
    pub fn start(alloc: std.mem.Allocator, listener: ?*glyphwire.InputListener) !*Watcher {
        if (builtin.os.tag != .linux) return error.Unsupported;

        const fd_rc = linux.inotify_init1(linux.IN.NONBLOCK | linux.IN.CLOEXEC);
        if (linux.errno(fd_rc) != .SUCCESS) return error.InotifyInitFailed;
        const fd: i32 = @intCast(fd_rc);
        errdefer _ = linux.close(fd);

        const efd_rc = linux.eventfd(0, linux.EFD.CLOEXEC);
        if (linux.errno(efd_rc) != .SUCCESS) return error.EventFdFailed;
        const stop_fd: i32 = @intCast(efd_rc);
        errdefer _ = linux.close(stop_fd);

        const self = try alloc.create(Watcher);
        errdefer alloc.destroy(self);
        self.* = .{
            .alloc = alloc,
            .fd = fd,
            .stop_fd = stop_fd,
            .thread = undefined,
            .listener = listener,
        };
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        return self;
    }

    /// Stops the thread and frees everything, the watches included.
    pub fn stop(self: *Watcher) void {
        const one: u64 = 1;
        _ = linux.write(self.stop_fd, std.mem.asBytes(&one), @sizeOf(u64));
        self.thread.join();
        // Closing the instance drops every watch with it.
        _ = linux.close(self.fd);
        _ = linux.close(self.stop_fd);
        var it = self.dirs.keyIterator();
        while (it.next()) |k| self.freeKey(k.*);
        self.dirs.deinit(self.alloc);
        self.alloc.destroy(self);
    }

    /// Whether anything changed since the last call, clearing it. The
    /// thread only wakes the loop when it sets a cleared flag, so a
    /// caller that leaves it set (a check already pending) gets no more
    /// wakes until it takes it -- what keeps a directory under constant
    /// writes from spinning the loop.
    pub fn takeChanged(self: *Watcher) bool {
        return self.changed.swap(false, .acq_rel);
    }

    /// Which watches reported since the last call, clearing them. Ask
    /// `firedIn` about a directory with the mask. Independent of
    /// `takeChanged`: a caller using both takes both.
    pub fn takeFired(self: *Watcher) u64 {
        return self.fired.swap(0, .acq_rel);
    }

    /// Whether `fired` (from `takeFired`) covers `dir`'s watch. Two watches
    /// whose descriptors are 64 apart share a bit, so this can say yes
    /// for a directory that stayed quiet -- one re-read too many -- but
    /// never no for one that reported. A directory not watched is never
    /// covered.
    pub fn firedIn(self: *const Watcher, fired: u64, dir: []const u8) bool {
        const w = self.dirs.get(dir) orelse return false;
        if (w.wd < 0) return false;
        return fired & firedBit(w.wd) != 0;
    }

    /// Starts a sync: every watch is unwanted until `want` says otherwise.
    pub fn begin(self: *Watcher) void {
        var it = self.dirs.valueIterator();
        while (it.next()) |w| w.seen = false;
    }

    /// Wants `dir` watched, adding the watch if it is new. A directory
    /// that can't be watched (gone, unreadable) is skipped.
    pub fn want(self: *Watcher, dir: []const u8) !void {
        if (self.dirs.getPtr(dir)) |w| {
            w.seen = true;
            return;
        }
        const key = try self.alloc.dupeSentinel(u8, dir, 0);
        errdefer self.alloc.free(key);
        const rc = linux.inotify_add_watch(self.fd, key.ptr, mask);
        if (linux.errno(rc) != .SUCCESS) {
            self.alloc.free(key);
            return;
        }
        const wd: i32 = @intCast(rc);
        errdefer if (!self.wdInUse(wd)) {
            _ = linux.inotify_rm_watch(self.fd, wd);
        };
        try self.dirs.put(self.alloc, key, .{ .wd = wd, .seen = true });
    }

    /// Wants `dir` followed the way `mode` says, and returns how: `.auto`
    /// polls a directory on a network or FUSE mount (`isRemote`, asked
    /// once, when `dir` first comes up) and watches the rest; `.inotify`
    /// watches everything; `.poll` and `.off` watch nothing and say so. A
    /// directory inotify can't watch (gone, unreadable) comes back
    /// `.poll`, so the caller still looks at it on its beat.
    pub fn follow(self: *Watcher, dir: []const u8, mode: Mode) !Source {
        switch (mode) {
            .off => return .off,
            .poll => return .poll,
            .inotify, .auto => {},
        }
        if (self.dirs.getPtr(dir)) |w| {
            w.seen = true;
            return if (w.wd < 0) .poll else .inotify;
        }
        if (mode == .auto and isRemote(dir)) {
            const key = try self.alloc.dupeSentinel(u8, dir, 0);
            errdefer self.alloc.free(key);
            try self.dirs.put(self.alloc, key, .{ .wd = -1, .seen = true });
            return .poll;
        }
        try self.want(dir);
        return if (self.dirs.contains(dir)) .inotify else .poll;
    }

    /// Ends a sync: drops every watch `want` didn't ask for since `begin`.
    pub fn sweep(self: *Watcher) !void {
        var drop: std.ArrayList([]const u8) = .empty;
        defer drop.deinit(self.alloc);
        var it = self.dirs.iterator();
        while (it.next()) |e| {
            if (!e.value_ptr.seen) try drop.append(self.alloc, e.key_ptr.*);
        }
        for (drop.items) |key| {
            const w = self.dirs.fetchRemove(key).?;
            // Two spellings of one directory (a symlink) share a watch
            // descriptor: keep it while another key still uses it.
            if (w.value.wd >= 0 and !self.wdInUse(w.value.wd)) _ = linux.inotify_rm_watch(self.fd, w.value.wd);
            self.freeKey(w.key);
        }
    }

    fn wdInUse(self: *const Watcher, wd: i32) bool {
        var it = self.dirs.valueIterator();
        while (it.next()) |w| {
            if (w.wd == wd) return true;
        }
        return false;
    }

    /// Frees a key, which was allocated with its NUL.
    fn freeKey(self: *Watcher, key: []const u8) void {
        self.alloc.free(key.ptr[0 .. key.len + 1]);
    }

    fn run(self: *Watcher) void {
        var buf: [4096]u8 align(@alignOf(linux.inotify_event)) = undefined;
        while (true) {
            var fds = [_]linux.pollfd{
                .{ .fd = self.fd, .events = linux.POLL.IN, .revents = 0 },
                .{ .fd = self.stop_fd, .events = linux.POLL.IN, .revents = 0 },
            };
            const rc = linux.poll(&fds, fds.len, -1);
            switch (linux.errno(rc)) {
                .SUCCESS => {},
                .INTR => continue,
                else => return,
            }
            if (fds[1].revents != 0) return;
            if (fds[0].revents == 0) continue;

            // Drain: of the events only their watches matter (`fired`),
            // and that there were some (see the module comment).
            var any = false;
            var bits: u64 = 0;
            while (true) {
                const n = linux.read(self.fd, &buf, buf.len);
                switch (linux.errno(n)) {
                    .SUCCESS => {
                        if (n == 0) break;
                        any = true;
                        bits |= firedBits(buf[0..n]);
                    },
                    .INTR => continue,
                    else => break,
                }
            }
            if (bits != 0) _ = self.fired.fetchOr(bits, .acq_rel);
            if (any and !self.changed.swap(true, .acq_rel)) {
                if (self.listener) |l| l.wake();
            }
        }
    }
};

/// A watch descriptor's bit in `Watcher.fired`. A negative one is the
/// queue overflowing (`IN_Q_OVERFLOW` carries wd -1): events were lost,
/// so every watch counts as fired.
pub fn firedBit(wd: i32) u64 {
    if (wd < 0) return std.math.maxInt(u64);
    return @as(u64, 1) << @intCast(@mod(wd, 64));
}

/// The bits of every event in one `read` of the inotify fd: a header
/// each, then `len` bytes of name. The kernel only hands out whole
/// events, so a short tail would be a bug, and is ignored.
pub fn firedBits(events: []align(@alignOf(linux.inotify_event)) const u8) u64 {
    var bits: u64 = 0;
    var off: usize = 0;
    while (off + @sizeOf(linux.inotify_event) <= events.len) {
        const ev: *const linux.inotify_event = @ptrCast(@alignCast(events[off..].ptr));
        bits |= firedBit(ev.wd);
        off += @sizeOf(linux.inotify_event) + ev.len;
    }
    return bits;
}
