// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: MPL-2.0

//! Which process is on the other end of a local socket. The `Server` asks
//! for every connection it accepts, and `gw-agent` for every one it
//! accepts on a remote box, to pass along its trunk.

const std = @import("std");

/// The peer's process id, by `SO_PEERCRED`: the kernel's record of who
/// called `connect`, not something the peer said. Null when the kernel
/// won't say, or on another OS.
pub fn peerPid(stream: std.Io.net.Stream) ?std.posix.pid_t {
    if (@import("builtin").os.tag != .linux) return null;
    const linux = std.os.linux;
    // `struct ucred` from <sys/socket.h>; this std doesn't carry it.
    const Ucred = extern struct { pid: i32, uid: u32, gid: u32 };
    var cred: Ucred = undefined;
    var len: linux.socklen_t = @sizeOf(Ucred);
    const rc = linux.getsockopt(stream.socket.handle, linux.SOL.SOCKET, linux.SO.PEERCRED, @ptrCast(&cred), &len);
    if (linux.errno(rc) != .SUCCESS or cred.pid <= 0) return null;
    return cred.pid;
}
