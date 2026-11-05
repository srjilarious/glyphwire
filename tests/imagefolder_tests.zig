// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! `applib/imagefolder.zig`: gw-view's list of the images beside the
//! one it opened, and stepping through it.

const std = @import("std");
const testz = @import("testz");
const imagefolder = @import("applib").imagefolder;
const Folder = imagefolder.Folder;

/// A throwaway directory under the cwd, named per thread so parallel
/// runs don't share one.
const Scratch = struct {
    io: std.Io,
    alloc: std.mem.Allocator,
    path: []u8,

    fn init(io: std.Io, alloc: std.mem.Allocator) !Scratch {
        const path = try std.fmt.allocPrint(alloc, "imagefolder-test-{d}", .{std.Thread.getCurrentId()});
        errdefer alloc.free(path);
        std.Io.Dir.cwd().deleteTree(io, path) catch {};
        try std.Io.Dir.cwd().createDirPath(io, path);
        return .{ .io = io, .alloc = alloc, .path = path };
    }

    fn deinit(self: *Scratch) void {
        std.Io.Dir.cwd().deleteTree(self.io, self.path) catch {};
        self.alloc.free(self.path);
    }

    fn file(self: *Scratch, name: []const u8) !void {
        const p = try std.fs.path.join(self.alloc, &.{ self.path, name });
        defer self.alloc.free(p);
        if (std.fs.path.dirname(p)) |d| try std.Io.Dir.cwd().createDirPath(self.io, d);
        try std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = p, .data = "" });
    }

    /// `name` inside the scratch directory, allocated.
    fn join(self: *Scratch, name: []const u8) ![]u8 {
        return std.fs.path.join(self.alloc, &.{ self.path, name });
    }
};

pub fn naturalOrderComparesDigitRunsAsNumbersTest(_: std.Io, _: std.mem.Allocator) !void {
    const lt = imagefolder.naturalLessThan;
    try testz.expectTrue(lt("img2.png", "img10.png"));
    try testz.expectFalse(lt("img10.png", "img2.png"));
    try testz.expectTrue(lt("a9b", "a10a"));
    // Case doesn't decide the order of different letters...
    try testz.expectTrue(lt("apple.png", "Banana.png"));
    try testz.expectTrue(lt("Apple.png", "banana.png"));
    // ...and a prefix goes first.
    try testz.expectTrue(lt("img.png", "img1.png"));
    // A number longer than any integer type still compares.
    try testz.expectTrue(lt("x99999999999999999999999.png", "x100000000000000000000000.png"));
}

pub fn naturalOrderIsTotalOnTiesTest(_: std.Io, _: std.mem.Allocator) !void {
    const order = imagefolder.naturalOrder;
    // Same value, different padding or case: still a strict order, so a
    // sort comes out the same every run.
    try testz.expectEqual(order("01.png", "1.png"), .lt);
    try testz.expectEqual(order("1.png", "01.png"), .gt);
    try testz.expectEqual(order("A.png", "a.png"), .lt);
    try testz.expectEqual(order("a.png", "a.png"), .eq);
}

pub fn isImageNameMatchesExtensionsAnyCaseTest(_: std.Io, _: std.mem.Allocator) !void {
    const is = imagefolder.isImageName;
    try testz.expectTrue(is("a.png"));
    try testz.expectTrue(is("a.JPG"));
    try testz.expectTrue(is("a.jpeg"));
    try testz.expectTrue(is("a.Bmp"));
    try testz.expectTrue(is("a.gif"));
    try testz.expectFalse(is("a.txt"));
    try testz.expectFalse(is("png"));
    try testz.expectFalse(is(".hidden.png"));
}

pub fn openListsImagesNaturallyAndFindsTheFileTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try Scratch.init(io, alloc);
    defer s.deinit();
    for ([_][]const u8{ "img10.png", "img2.jpg", "img1.PNG", "notes.txt", ".hidden.png", "sub/inner.png" }) |n| try s.file(n);

    const path = try s.join("img2.jpg");
    defer alloc.free(path);
    var f = try Folder.open(io, alloc, path);
    defer f.deinit();

    try testz.expectEqual(f.count(), 3);
    try testz.expectEqualStr(f.names.items[0], "img1.PNG");
    try testz.expectEqualStr(f.names.items[1], "img2.jpg");
    try testz.expectEqualStr(f.names.items[2], "img10.png");
    try testz.expectEqual(f.index, 1);
    try testz.expectEqualStr(f.currentName(), "img2.jpg");

    const p = try f.pathAt(alloc, 2);
    defer alloc.free(p);
    const want = try s.join("img10.png");
    defer alloc.free(want);
    try testz.expectEqualStr(p, want);
}

pub fn openKeepsAFileWithoutAnImageExtensionTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try Scratch.init(io, alloc);
    defer s.deinit();
    try s.file("a.png");
    try s.file("logo");

    const path = try s.join("logo");
    defer alloc.free(path);
    var f = try Folder.open(io, alloc, path);
    defer f.deinit();

    try testz.expectEqual(f.count(), 2);
    try testz.expectEqualStr(f.currentName(), "logo");
}

pub fn neighborStopsOrWrapsAtTheEndsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try Scratch.init(io, alloc);
    defer s.deinit();
    for ([_][]const u8{ "1.png", "2.png", "3.png" }) |n| try s.file(n);

    const path = try s.join("3.png");
    defer alloc.free(path);
    var f = try Folder.open(io, alloc, path);
    defer f.deinit();

    // On the last image: PgDn has nowhere to go, `]` wraps to the first.
    try testz.expectEqual(f.neighbor(.next, false), null);
    try testz.expectEqual(f.neighbor(.next, true), 0);
    try testz.expectEqual(f.neighbor(.prev, false), 1);

    f.index = 0;
    try testz.expectEqual(f.neighbor(.prev, false), null);
    try testz.expectEqual(f.neighbor(.prev, true), 2);
    try testz.expectEqual(f.neighbor(.next, false), 1);
}

pub fn neighborOfALoneImageIsNullTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try Scratch.init(io, alloc);
    defer s.deinit();
    try s.file("only.png");

    const path = try s.join("only.png");
    defer alloc.free(path);
    var f = try Folder.open(io, alloc, path);
    defer f.deinit();

    try testz.expectEqual(f.neighbor(.next, true), null);
    try testz.expectEqual(f.neighbor(.prev, true), null);
}

pub fn removeKeepsTheCurrentImageTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try Scratch.init(io, alloc);
    defer s.deinit();
    for ([_][]const u8{ "1.png", "2.png", "3.png", "4.png" }) |n| try s.file(n);

    const path = try s.join("3.png");
    defer alloc.free(path);
    var f = try Folder.open(io, alloc, path);
    defer f.deinit();

    // An entry before the current one shifts the index down with it.
    f.remove(0);
    try testz.expectEqualStr(f.currentName(), "3.png");
    // One after leaves it alone.
    f.remove(2);
    try testz.expectEqualStr(f.currentName(), "3.png");
    try testz.expectEqual(f.count(), 2);
    // The last entry is never removed.
    f.remove(0);
    f.remove(0);
    try testz.expectEqual(f.count(), 1);
    try testz.expectEqualStr(f.currentName(), "3.png");
}
