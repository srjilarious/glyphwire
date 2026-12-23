// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! Whether a process belongs to one of this shell's jobs, from
//! `/proc/<pid>/stat`. How the shell tells a job's screen from any other
//! that comes up in its pane: `list_contexts` says which process made a
//! context, and this says whose process that is.
//!
//! A job is started as the leader of a session of its own (`Pty.spawn`),
//! so a process belongs to it when walking up its parents reaches the job
//! or anything in the job's session. The session matters when a process
//! in between has exited, which hands its children to another parent; the
//! walk matters when the program is on a terminal of its own deeper down
//! (a `gw-shell` run inside the job, `sudo` with a pty).

const std = @import("std");

pub const Pid = std.posix.pid_t;

pub const Stat = struct {
    ppid: Pid,
    session: Pid,
};

/// Parses `/proc/<pid>/stat`: `pid (comm) state ppid pgrp session ...`.
/// `comm` may hold spaces and parentheses, so the fields are counted from
/// the last `)`.
pub fn parseStat(text: []const u8) ?Stat {
    const close = std.mem.lastIndexOfScalar(u8, text, ')') orelse return null;
    var it = std.mem.tokenizeAny(u8, text[close + 1 ..], " \n");
    _ = it.next() orelse return null; // state
    const ppid = std.fmt.parseInt(Pid, it.next() orelse return null, 10) catch return null;
    _ = it.next() orelse return null; // pgrp
    const session = std.fmt.parseInt(Pid, it.next() orelse return null, 10) catch return null;
    return .{ .ppid = ppid, .session = session };
}

/// Reads the live process table.
pub const Proc = struct {
    pub fn stat(_: Proc, pid: Pid) ?Stat {
        var path_buf: [32]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&path_buf, "/proc/{d}/stat", .{pid}, 0) catch return null;
        const fd = std.c.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
        if (fd < 0) return null;
        defer _ = std.c.close(fd);
        // The kernel writes the whole line in one read, and the fields
        // wanted are near its start.
        var buf: [512]u8 = undefined;
        const n = std.c.read(fd, &buf, buf.len);
        if (n <= 0) return null;
        return parseStat(buf[0..@intCast(n)]);
    }
};

/// Deeper than any real process tree; a guard against a table that
/// changes under the walk.
pub const max_depth = 64;

/// `pid` and its ancestors as far up as `job`, nearest first, when `pid`
/// belongs to the job led by `job`; empty when it doesn't, or can't be
/// told (it has exited). `procs` answers `stat(pid) ?Stat`: `Proc`, or a
/// fake table in the tests.
pub fn lineage(procs: anytype, job: Pid, pid: Pid, out: *[max_depth]Pid) []const Pid {
    var n: usize = 0;
    var in_job: usize = 0;
    var at = pid;
    while (at > 1 and n < out.len) {
        out[n] = at;
        n += 1;
        if (at == job) return out[0..n];
        const st = procs.stat(at) orelse break;
        if (st.session == job) in_job = n;
        at = st.ppid;
    }
    return out[0..in_job];
}
