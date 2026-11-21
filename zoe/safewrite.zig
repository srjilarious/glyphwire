// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! Writing a file without risking the copy already on disk (review G5).
//!
//! The text goes to a temporary file in the same directory, which is
//! given the old file's owner and mode, synced, and renamed over the
//! old one. A crash, a full disk or a kill mid-write leaves either the
//! old file or the new one, never half of either. A symlink is followed
//! first, so the link stays a link and its target is what gets replaced.
//!
//! Some files can't take a rename and are written in place instead,
//! the way they always were:
//!
//!  - one with more than one hard link: a rename would split it off
//!    from the others, which would keep the old text;
//!  - one in a directory this user can't create files in (editing
//!    `/etc/foo` with write access to the file only);
//!  - one whose owner or group the new file can't be given (a file owned
//!    by someone else that this user can write);
//!  - a dangling symlink or a file that doesn't exist yet: there is no
//!    old copy to protect, and writing through the path creates the
//!    link's target as before.
//!
//! The fallback was chosen over refusing to save: those files saved
//! before this change and should keep saving. Extended attributes and
//! ACLs are not copied to the new file; a file that depends on them is
//! rare enough in an editor's day that it is noted rather than handled.

const std = @import("std");
const builtin = @import("builtin");

/// How a `write` landed, for the tests and for anyone curious.
pub const Method = enum { atomic, in_place };

/// Writes `bytes` as `path`, atomically when the file allows it (see the
/// module doc). An error means nothing was written, except for an
/// in-place write that failed part way, which is the same risk every
/// save took before this module.
pub fn write(alloc: std.mem.Allocator, io: std.Io, path: []const u8, bytes: []const u8) !Method {
    const cwd = std.Io.Dir.cwd();
    const real = cwd.realPathFileAlloc(io, path, alloc) catch |err| switch (err) {
        error.FileNotFound => return writeInPlace(io, path, bytes),
        else => return err,
    };
    defer alloc.free(real);

    const st = try cwd.statFile(io, real, .{});
    if (st.kind != .file or st.nlink > 1) return writeInPlace(io, real, bytes);

    if (try writeAtomic(io, real, bytes, st.permissions)) return .atomic;
    return writeInPlace(io, real, bytes);
}

fn writeInPlace(io: std.Io, path: []const u8, bytes: []const u8) !Method {
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes });
    return .in_place;
}

/// The atomic path for an existing regular file at `real` (already
/// resolved). False when this file can't take it and the caller should
/// write in place; an error when writing itself failed (a full disk),
/// with the old file untouched.
fn writeAtomic(io: std.Io, real: []const u8, bytes: []const u8, perms: std.Io.File.Permissions) !bool {
    const cwd = std.Io.Dir.cwd();
    const dir_path = std.fs.path.dirname(real) orelse "/";
    const owner = ownerOf(real);

    var dir = cwd.openDir(io, dir_path, .{}) catch return false;
    defer dir.close(io);
    var af = dir.createFileAtomic(io, std.fs.path.basename(real), .{ .permissions = perms, .replace = true }) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem => return false,
        else => return err,
    };
    defer af.deinit(io);

    // The new file is this user's with this user's group; the old one
    // may have had another group (or, for root, another owner). If it
    // can't be given the old ones, the rename would quietly change who
    // owns the file, so it is written in place instead.
    if (owner) |o| af.file.setOwner(io, o.uid, o.gid) catch return false;
    // `createFileAtomic` goes through the umask; the old mode is what
    // the file should keep.
    af.file.setPermissions(io, perms) catch return false;

    try af.file.writeStreamingAll(io, bytes);
    try af.file.sync(io);
    try af.replace(io);
    return true;
}

const Owner = struct { uid: std.Io.File.Uid, gid: std.Io.File.Gid };

/// The owner and group of `path` (following links), through a raw
/// `statx(2)`: `std.Io.File.Stat` has neither. Null off Linux or when it
/// can't be read, which leaves the new file with this user's.
fn ownerOf(path: []const u8) ?Owner {
    if (builtin.os.tag != .linux) return null;
    const linux = std.os.linux;
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    if (path.len >= buf.len) return null;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    var stx: linux.Statx = undefined;
    const rc = linux.statx(linux.AT.FDCWD, buf[0..path.len :0].ptr, 0, .{ .UID = true, .GID = true }, &stx);
    if (linux.errno(rc) != .SUCCESS) return null;
    return .{ .uid = stx.uid, .gid = stx.gid };
}
