// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! Helpers more than one of the zoe test files use (`zoe_tests.zig`,
//! `zoe_commands_tests.zig`, `zoe_files_tests.zig`, ...). Not a test
//! group itself.

const std = @import("std");
const testz = @import("testz");
const zoe = @import("zoe_support");
const Buffer = zoe.Buffer;
const Editor = zoe.Editor;
const keys = zoe.keys;
const langconf = zoe.langconf;
const syntax = @import("applib").syntax;

/// Where `zig build` installs the grammars the highlighting tests load.
pub const grammar_test_dir = "zig-out/share/glyphwire/grammars";

/// Builds an editor over `text`, runs `script`, and asserts the buffer
/// matches `expected`. Most cases below are one call to this.
pub fn expectEdit(alloc: std.mem.Allocator, text: []const u8, script: []const u8, expected: []const u8) !void {
    var ed = try Editor.initFromText(alloc, text, null);
    defer ed.deinit();
    _ = try keys.feed(&ed, script);

    const got = try ed.buf.text(alloc);
    defer alloc.free(got);
    try testz.expectEqualStr(got, expected);
}

pub fn expectText(alloc: std.mem.Allocator, buf: *const Buffer, expected: []const u8) !void {
    const got = try buf.text(alloc);
    defer alloc.free(got);
    try testz.expectEqualStr(got, expected);
}

/// `"l0\nl1\n...\nl<n-1>"` -- a buffer tall enough to page through.
pub fn numberedLines(alloc: std.mem.Allocator, n: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        if (i > 0) try out.append(alloc, '\n');
        try out.print(alloc, "l{d}", .{i});
    }
    return out.toOwnedSlice(alloc);
}

/// Parses `src` as a `zoe.conf.lua` and hands back the config. The caller
/// deinits it.
pub fn parseConf(alloc: std.mem.Allocator, src: [:0]const u8) !langconf.Config {
    var env: std.process.Environ.Map = .init(alloc);
    defer env.deinit();
    return langconf.parseSource(alloc, src, &env, langconf.defaults(alloc));
}

/// The grammar `.so`s only exist after `zig build` has run the install
/// step; when they don't, the two tests below no-op rather than fail (a
/// bare `zig test` on this file has nothing to load).
pub fn grammarsInstalled(io: std.Io) bool {
    std.Io.Dir.cwd().access(io, grammar_test_dir ++ "/json/libtree-sitter-json.so", .{}) catch return false;
    return true;
}

/// A throwaway directory tree to walk, removed when the test ends. The
/// scan is the one part of the finder that touches a filesystem, so it
/// is the one part that needs a real one.
pub const ScanScratch = struct {
    io: std.Io,
    alloc: std.mem.Allocator,
    path: []u8,
    dir: std.Io.Dir,

    pub fn init(io: std.Io, alloc: std.mem.Allocator, label: []const u8) !ScanScratch {
        const rel = try std.fmt.allocPrint(alloc, "zoe-test-{s}-{d}", .{ label, std.Thread.getCurrentId() });
        defer alloc.free(rel);
        std.Io.Dir.cwd().deleteTree(io, rel) catch {};
        try std.Io.Dir.cwd().createDirPath(io, rel);
        const cwd = try std.process.currentPathAlloc(io, alloc);
        defer alloc.free(cwd);
        const path = try std.fs.path.join(alloc, &.{ cwd, rel });
        errdefer alloc.free(path);
        return .{
            .io = io,
            .alloc = alloc,
            .path = path,
            .dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }),
        };
    }

    pub fn deinit(self: *ScanScratch) void {
        self.dir.close(self.io);
        std.Io.Dir.cwd().deleteTree(self.io, self.path) catch {};
        self.alloc.free(self.path);
    }

    pub fn file(self: *ScanScratch, name: []const u8, contents: []const u8) !void {
        if (std.fs.path.dirname(name)) |parent| try self.dir.createDirPath(self.io, parent);
        try self.dir.writeFile(self.io, .{ .sub_path = name, .data = contents });
    }
};

/// The span covering line-relative byte `off`, or null.
pub fn spanAt(spans: []const syntax.Span, off: usize) ?syntax.Span {
    for (spans) |s| {
        if (off >= s.start and off < s.end) return s;
    }
    return null;
}
