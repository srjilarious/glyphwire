// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! `applib/filepicker.zig` and `applib/filedialog.zig`: the file
//! dialog's model over a scratch directory, and its layout. Drawing is
//! left to running zoe.

const std = @import("std");
const testz = @import("testz");
const applib = @import("applib");
const filepicker = applib.filepicker;
const filedialog = applib.filedialog;
const Picker = filepicker.Picker;

/// A throwaway directory, absolute, named per thread so parallel runs
/// don't share one.
const Scratch = struct {
    io: std.Io,
    alloc: std.mem.Allocator,
    path: []u8,

    fn init(io: std.Io, alloc: std.mem.Allocator) !Scratch {
        const rel = try std.fmt.allocPrint(alloc, "filedialog-test-{d}", .{std.Thread.getCurrentId()});
        defer alloc.free(rel);
        std.Io.Dir.cwd().deleteTree(io, rel) catch {};
        try std.Io.Dir.cwd().createDirPath(io, rel);
        const path = try applib.homepath.absolute(io, alloc, rel);
        return .{ .io = io, .alloc = alloc, .path = path };
    }

    fn deinit(self: *Scratch) void {
        std.Io.Dir.cwd().deleteTree(self.io, self.path) catch {};
        self.alloc.free(self.path);
    }

    fn file(self: *Scratch, name: []const u8) !void {
        const p = try self.join(name);
        defer self.alloc.free(p);
        if (std.fs.path.dirname(p)) |d| try std.Io.Dir.cwd().createDirPath(self.io, d);
        try std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = p, .data = "x" });
    }

    fn dir(self: *Scratch, name: []const u8) !void {
        const p = try self.join(name);
        defer self.alloc.free(p);
        try std.Io.Dir.cwd().createDirPath(self.io, p);
    }

    fn join(self: *Scratch, name: []const u8) ![]u8 {
        return std.fs.path.join(self.alloc, &.{ self.path, name });
    }

    /// The usual tree: two folders, three files, one hidden.
    fn standard(self: *Scratch) !void {
        try self.dir("src");
        try self.dir("Docs");
        try self.file("build.zig");
        try self.file("README.md");
        try self.file("notes.txt");
        try self.file(".hidden");
        try self.file("src/main.zig");
    }
};

/// The names shown, joined with spaces.
fn shownNames(p: *const Picker, buf: []u8) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    for (0..p.shownCount()) |i| {
        if (i > 0) w.writeAll(" ") catch break;
        w.writeAll(p.shownAt(i).?.name) catch break;
    }
    return w.buffered();
}

fn typeText(p: *Picker, t: []const u8) !void {
    _ = try p.name.insert(p.alloc, t);
    p.nameEdited();
}

pub fn globMatchTest(_: std.Io, _: std.mem.Allocator) !void {
    const g = filepicker.globMatch;
    try testz.expectTrue(g("*.zig", "build.zig"));
    try testz.expectTrue(g("*.ZIG", "build.zig"));
    try testz.expectFalse(g("*.zig", "build.zig.zon"));
    try testz.expectTrue(g("*.zig*", "build.zig.zon"));
    try testz.expectTrue(g("?ain.*", "main.c"));
    try testz.expectFalse(g("?ain.*", "ain.c"));
    try testz.expectTrue(g("*", ""));
    try testz.expectTrue(g("a*b*c", "aXXbYYc"));
    try testz.expectFalse(g("a*b*c", "aXXbYY"));
    try testz.expectTrue(g("Makefile", "makefile"));
}

pub fn listsFoldersFirstWithUpRowTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try Scratch.init(io, alloc);
    defer s.deinit();
    try s.standard();
    var p = try Picker.init(alloc, io, .{ .start_dir = s.path });
    defer p.deinit();
    var buf: [256]u8 = undefined;
    // Hidden left out, folders before files, case aside.
    try testz.expectEqualStr(".. Docs src build.zig notes.txt README.md", shownNames(&p, &buf));
    try testz.expectEqual(p.shownAt(1).?.kind, .dir);

    p.toggleHidden();
    try testz.expectEqualStr(".. Docs src .hidden build.zig notes.txt README.md", shownNames(&p, &buf));
}

pub fn filterNarrowsFilesNotFoldersTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try Scratch.init(io, alloc);
    defer s.deinit();
    try s.standard();
    const zig_only: filepicker.Filter = .{ .label = "Zig", .patterns = &.{"*.zig"} };
    var p = try Picker.init(alloc, io, .{ .start_dir = s.path, .filters = &.{zig_only} });
    defer p.deinit();
    var buf: [256]u8 = undefined;
    // "All files" was added after the one given.
    try testz.expectEqual(p.filters.len, 2);
    try testz.expectEqualStr(".. Docs src build.zig", shownNames(&p, &buf));
    p.cycleFilter(1);
    try testz.expectEqualStr("All files", p.filter().label);
    try testz.expectEqualStr(".. Docs src build.zig notes.txt README.md", shownNames(&p, &buf));
}

pub fn pickDirListsFoldersWithHereRowTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try Scratch.init(io, alloc);
    defer s.deinit();
    try s.standard();
    var p = try Picker.init(alloc, io, .{ .start_dir = s.path, .mode = .pick_dir });
    defer p.deinit();
    var buf: [256]u8 = undefined;
    try testz.expectEqualStr(". .. Docs src", shownNames(&p, &buf));

    // Enter on `.` picks the folder shown.
    const a = try p.activate(false);
    try testz.expectEqualStr(s.path, a.accept);
    alloc.free(a.accept);

    // Enter on a folder goes into it; Ctrl+Enter picks it.
    p.setCursor(3);
    try testz.expectEqual(try p.activate(false), .none);
    try testz.expectTrue(std.mem.endsWith(u8, p.dir, "/src"));
    try testz.expectTrue(p.goUp());
    // Back up, the folder just left is highlighted.
    try testz.expectEqualStr("src", p.selected().?.name);
    const picked = try p.activate(true);
    defer alloc.free(picked.accept);
    try testz.expectTrue(std.mem.endsWith(u8, picked.accept, "/src"));
}

pub fn typingNarrowsAndHighlightsPrefixTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try Scratch.init(io, alloc);
    defer s.deinit();
    try s.standard();
    var p = try Picker.init(alloc, io, .{ .start_dir = s.path });
    defer p.deinit();
    var buf: [256]u8 = undefined;
    try typeText(&p, "r");
    // `..` stays; "src" matches and comes first, but "README.md" starts
    // with what was typed, so it is the one highlighted.
    try testz.expectEqualStr(".. src README.md", shownNames(&p, &buf));
    try testz.expectEqualStr("README.md", p.selected().?.name);

    const a = try p.activate(false);
    defer alloc.free(a.accept);
    try testz.expectTrue(std.mem.endsWith(u8, a.accept, "/README.md"));
}

pub fn typedPathNavigatesOrPicksTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try Scratch.init(io, alloc);
    defer s.deinit();
    try s.standard();
    var p = try Picker.init(alloc, io, .{ .start_dir = s.path });
    defer p.deinit();

    // A folder path goes there and empties the field.
    try typeText(&p, "src/");
    try testz.expectEqual(try p.activate(false), .none);
    try testz.expectTrue(std.mem.endsWith(u8, p.dir, "/src"));
    try testz.expectTrue(p.name.isEmpty());

    // A file path is picked, `..` and all.
    try typeText(&p, "../build.zig");
    const a = try p.activate(false);
    defer alloc.free(a.accept);
    const want = try s.join("build.zig");
    defer alloc.free(want);
    try testz.expectEqualStr(want, a.accept);

    // A path that isn't there is a message, not a pick.
    p.name.clear();
    try typeText(&p, "nope/x");
    try testz.expectEqual(try p.activate(false), .none);
    try testz.expectTrue(p.message.text() != null);
}

pub fn saveAsksBeforeReplacingTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try Scratch.init(io, alloc);
    defer s.deinit();
    try s.standard();
    var p = try Picker.init(alloc, io, .{ .start_dir = s.path, .mode = .save_file, .name = "new.txt" });
    defer p.deinit();
    var buf: [256]u8 = undefined;
    // Saving doesn't narrow by the name.
    try testz.expectEqualStr(".. Docs src build.zig notes.txt README.md", shownNames(&p, &buf));

    // A new name is picked outright.
    const a = try p.activate(false);
    const want = try s.join("new.txt");
    defer alloc.free(want);
    try testz.expectEqualStr(want, a.accept);
    alloc.free(a.accept);

    // Moving onto a file takes its name; Enter then asks.
    p.setCursor(3);
    try testz.expectEqualStr("build.zig", p.name.text());
    try testz.expectEqual(try p.activate(false), .confirm);
    const yes = p.confirmReplace().?;
    defer alloc.free(yes);
    try testz.expectTrue(std.mem.endsWith(u8, yes, "/build.zig"));
}

pub fn saveEnterGoesWhereLastTouchedTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try Scratch.init(io, alloc);
    defer s.deinit();
    try s.standard();
    var p = try Picker.init(alloc, io, .{ .start_dir = s.path, .mode = .save_file });
    defer p.deinit();
    // Typed after the list moved onto a folder: the name wins.
    p.setCursor(2); // src
    try typeText(&p, "out.txt");
    const a = try p.activate(false);
    defer alloc.free(a.accept);
    try testz.expectTrue(std.mem.endsWith(u8, a.accept, "/out.txt"));

    // The list moved after typing: Enter goes into the folder, the name
    // kept for saving there.
    p.setCursor(2);
    try testz.expectEqual(try p.activate(false), .none);
    try testz.expectTrue(std.mem.endsWith(u8, p.dir, "/src"));
    try testz.expectEqualStr("out.txt", p.name.text());

    // Into a folder that doesn't exist: refused with a message.
    p.name.clear();
    try typeText(&p, "missing/out.txt");
    try testz.expectEqual(try p.activate(false), .none);
    try testz.expectTrue(p.message.text() != null);
}

pub fn unreadableStartFallsBackTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try Scratch.init(io, alloc);
    defer s.deinit();
    try s.standard();
    const gone = try s.join("not-there");
    defer alloc.free(gone);
    var p = try Picker.init(alloc, io, .{ .start_dir = gone, .home = s.path });
    defer p.deinit();
    try testz.expectEqualStr(s.path, p.dir);
}

pub fn placesAndFocusTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var s = try Scratch.init(io, alloc);
    defer s.deinit();
    try s.standard();
    const src = try s.join("src");
    defer alloc.free(src);
    var p = try Picker.init(alloc, io, .{
        .start_dir = s.path,
        .places = &.{ .{ .label = "top", .path = s.path }, .{ .label = "src", .path = src } },
    });
    defer p.deinit();
    try testz.expectEqual(p.currentPlace(), 0);
    try testz.expectTrue(p.goToPlace(1));
    try testz.expectEqualStr(src, p.dir);
    try testz.expectEqual(p.currentPlace(), 1);

    // Tab skips the filter stop when there's nothing to choose.
    try testz.expectEqual(p.focus, .list);
    p.cycleFocus(true);
    try testz.expectEqual(p.focus, .places);
    p.cycleFocus(true);
    try testz.expectEqual(p.focus, .list);
}

pub fn layoutDropsColumnsWhenNarrowTest(_: std.Io, _: std.mem.Allocator) !void {
    const wide = filedialog.layout(.{ .cols = 100, .rows = 24 }).?;
    try testz.expectTrue(wide.places_cols > 0);
    try testz.expectEqual(wide.places_cols + wide.list_cols, 100);
    try testz.expectEqual(wide.body_rows, 24 - filedialog.header_rows - filedialog.footer_rows);
    try testz.expectTrue(wide.show_size and wide.show_date);

    const narrow = filedialog.layout(.{ .cols = 40, .rows = 12 }).?;
    try testz.expectEqual(narrow.places_cols, 0);
    try testz.expectTrue(narrow.show_size);
    try testz.expectFalse(narrow.show_date);

    try testz.expectEqual(filedialog.layout(.{ .cols = 80, .rows = 5 }), null);
}
