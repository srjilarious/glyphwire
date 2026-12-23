// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: MPL-2.0

//! Noticing that a program started in a context of its own has exited,
//! without ever waiting for it (salacommander's `launch.zig`, zoe's
//! `openwith.zig`). The run loop wakes every `poll_ms` while it has one
//! out, and asks `poll` about each.

const std = @import("std");

/// How long a loop sleeps between looks while a program is running.
pub const poll_ms = 250;

/// `pid`'s exit status if it has exited (and is now reaped), null while
/// it's still running. Never waits. A pid waitpid no longer knows
/// (ECHILD) counts as gone, with nothing to say about how.
pub fn poll(pid: std.posix.pid_t) ?std.process.Child.Term {
    var status: c_int = 0;
    const r = std.c.waitpid(pid, &status, std.c.W.NOHANG);
    if (r == 0) return null;
    if (r < 0) return .{ .unknown = 0 };
    const st: u32 = @bitCast(status);
    if (std.c.W.IFEXITED(st)) return .{ .exited = std.c.W.EXITSTATUS(st) };
    if (std.c.W.IFSIGNALED(st)) return .{ .signal = std.c.W.TERMSIG(st) };
    return .{ .unknown = st };
}

/// What a status line says about `name` having ended with `term`, in
/// `buf`: null when it went fine (or nobody knows).
pub fn message(term: std.process.Child.Term, name: []const u8, buf: []u8) ?[]const u8 {
    if (term.success()) return null;
    return switch (term) {
        .exited => |code| std.fmt.bufPrint(buf, "{s} exited with {d}", .{ name, code }) catch name,
        .unknown => null,
        else => std.fmt.bufPrint(buf, "{s} was killed", .{name}) catch name,
    };
}
