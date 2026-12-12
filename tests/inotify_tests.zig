// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! `applib/inotify.zig`: the watcher zoe, gwmd and salacommander share,
//! and the `file_watch` / `dir_watch` policy (`Mode`) all three read.

const std = @import("std");
const testz = @import("testz");
const inotify = @import("applib").inotify;

/// "auto" polls network mounts and uses inotify elsewhere; every inotify
/// mode polls when the watcher couldn't start.
pub fn sourceForPicksPerDirectoryTest(_: std.Io, _: std.mem.Allocator) !void {
    try testz.expectEqual(inotify.sourceFor(.auto, false, true), .inotify);
    try testz.expectEqual(inotify.sourceFor(.auto, true, true), .poll);
    try testz.expectEqual(inotify.sourceFor(.auto, false, false), .poll);
    try testz.expectEqual(inotify.sourceFor(.inotify, true, true), .inotify);
    try testz.expectEqual(inotify.sourceFor(.inotify, false, false), .poll);
    try testz.expectEqual(inotify.sourceFor(.poll, false, true), .poll);
    try testz.expectEqual(inotify.sourceFor(.off, true, true), .off);

    try testz.expectTrue(inotify.isRemoteFs(0x6969)); // NFS
    try testz.expectTrue(inotify.isRemoteFs(0x65735546)); // FUSE
    try testz.expectTrue(!inotify.isRemoteFs(0xEF53)); // ext4
    try testz.expectTrue(!inotify.isRemoteFs(0x01021994)); // tmpfs
}

/// The inotify watcher wakes on a deletion in a watched directory, and
/// stops seeing one it has swept away.
pub fn inotifyWatcherReportsADeletionTest(io: std.Io, alloc: std.mem.Allocator) !void {
    if (@import("builtin").os.tag != .linux) return;
    const dir = try std.fmt.allocPrint(alloc, "inotify-test-{d}", .{std.Thread.getCurrentId()});
    defer alloc.free(dir);
    std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    try std.Io.Dir.cwd().createDirPath(io, dir);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    const file = try std.fs.path.join(alloc, &.{ dir, "a.txt" });
    defer alloc.free(file);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = file, .data = "x" });

    const w = try inotify.Watcher.start(alloc, null);
    defer w.stop();
    w.begin();
    try w.want(dir);
    try w.sweep();
    try testz.expectEqual(w.dirs.count(), 1);
    try testz.expectTrue(!w.takeChanged());

    try std.Io.Dir.cwd().deleteFile(io, file);
    var seen = false;
    for (0..200) |_| {
        if (w.takeChanged()) {
            seen = true;
            break;
        }
        std.Io.sleep(io, .fromMilliseconds(10), .awake) catch {};
    }
    try testz.expectTrue(seen);

    // A sync that no longer wants it drops the watch.
    w.begin();
    try w.sweep();
    try testz.expectEqual(w.dirs.count(), 0);
}

/// `follow` under each mode: `poll` and `off` watch nothing, `inotify`
/// and `auto` watch a local directory, and one that can't be watched
/// comes back to be polled instead of being dropped.
pub fn followAppliesTheModeTest(io: std.Io, alloc: std.mem.Allocator) !void {
    if (@import("builtin").os.tag != .linux) return;
    const dir = try std.fmt.allocPrint(alloc, "inotify-follow-{d}", .{std.Thread.getCurrentId()});
    defer alloc.free(dir);
    std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    try std.Io.Dir.cwd().createDirPath(io, dir);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    const missing = try std.fs.path.join(alloc, &.{ dir, "nope" });
    defer alloc.free(missing);

    const w = try inotify.Watcher.start(alloc, null);
    defer w.stop();

    w.begin();
    try testz.expectEqual(try w.follow(dir, .off), .off);
    try testz.expectEqual(try w.follow(dir, .poll), .poll);
    try w.sweep();
    try testz.expectEqual(w.dirs.count(), 0);

    // The scratch directory sits under the test's cwd, a local disk.
    if (inotify.isRemote(dir)) return;
    w.begin();
    try testz.expectEqual(try w.follow(dir, .auto), .inotify);
    try testz.expectEqual(try w.follow(missing, .auto), .poll);
    try w.sweep();
    try testz.expectEqual(w.dirs.count(), 1);

    // Remembered: the next sync answers the same without a new watch.
    w.begin();
    try testz.expectEqual(try w.follow(dir, .inotify), .inotify);
    try w.sweep();
    try testz.expectEqual(w.dirs.count(), 1);
}

/// A polled entry (the shape `follow` keeps for a network mount) is never
/// reported fired, even by a queue overflow that fires every watch, and
/// sweeping it doesn't touch inotify.
pub fn polledEntriesNeverFireTest(_: std.Io, alloc: std.mem.Allocator) !void {
    if (@import("builtin").os.tag != .linux) return;
    const w = try inotify.Watcher.start(alloc, null);
    defer w.stop();
    const key = try alloc.dupeSentinel(u8, "/net/share", 0);
    try w.dirs.put(alloc, key, .{ .wd = -1, .seen = true });
    try testz.expectTrue(!w.firedIn(std.math.maxInt(u64), "/net/share"));
    // Still wanted by `follow` under `.auto` without asking statfs again.
    w.begin();
    try testz.expectEqual(try w.follow("/net/share", .auto), .poll);
    try w.sweep();
    try testz.expectEqual(w.dirs.count(), 1);
    w.begin();
    try w.sweep();
    try testz.expectEqual(w.dirs.count(), 0);
}
