// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! `applib/openexternal.zig`: which link and path targets go to
//! `xdg-open` straight away, which are asked about, which never go,
//! and that none do in a remote session.
//! The spawn itself is left to running gwmd and salacommander.

const std = @import("std");
const testz = @import("testz");
const openexternal = @import("applib").openexternal;

pub fn webAndMailOpenDirectlyTest(_: std.Io, _: std.mem.Allocator) !void {
    try testz.expectEqual(openexternal.classify("https://example.org/a?b"), .open);
    try testz.expectEqual(openexternal.classify("http://example.org"), .open);
    try testz.expectEqual(openexternal.classify("mailto:someone@example.org"), .open);
    // Schemes are case-insensitive.
    try testz.expectEqual(openexternal.classify("HTTPS://example.org"), .open);
}

pub fn otherSchemesAskTest(_: std.Io, _: std.mem.Allocator) !void {
    try testz.expectEqual(openexternal.classify("vscode://file/etc/passwd"), .ask);
    try testz.expectEqual(openexternal.classify("steam://run/1"), .ask);
    try testz.expectEqual(openexternal.classify("ftp://example.org"), .ask);
    // Not one of the three, however close.
    try testz.expectEqual(openexternal.classify("https+x://example.org"), .ask);
}

pub fn optionLikeTargetsAreRefusedTest(io: std.Io, alloc: std.mem.Allocator) !void {
    try testz.expectEqual(openexternal.classify("--help"), .refuse);
    try testz.expectEqual(openexternal.classify("-x"), .refuse);
    try testz.expectEqual(openexternal.classify(""), .refuse);
    var env: std.process.Environ.Map = .init(alloc);
    defer env.deinit();
    try testz.expectError(openexternal.spawn(io, &env, "--version"), error.RefusedTarget);
}

pub fn pathsOpenTest(_: std.Io, _: std.mem.Allocator) !void {
    try testz.expectEqual(openexternal.classify("/home/me/picture.png"), .open);
    try testz.expectEqual(openexternal.classify("docs/a:b.pdf"), .open);
    try testz.expectEqual(openexternal.scheme("docs/a:b.pdf"), null);
    try testz.expectEqualStr(openexternal.scheme("mailto:x").?, "mailto");
    try testz.expectEqual(openexternal.scheme(":nothing"), null);
    try testz.expectEqual(openexternal.scheme("1abc:x"), null);
}

pub fn localLaunchersAndExecutablesAskTest(io: std.Io, alloc: std.mem.Allocator) !void {
    const cwd = std.Io.Dir.cwd();
    const base = try std.fmt.allocPrint(alloc, "openexternal-test-{d}", .{std.Thread.getCurrentId()});
    defer alloc.free(base);
    cwd.deleteTree(io, base) catch {};
    try cwd.createDirPath(io, base);
    defer cwd.deleteTree(io, base) catch {};

    const plain = try std.fs.path.join(alloc, &.{ base, "plain.pdf" });
    defer alloc.free(plain);
    const script = try std.fs.path.join(alloc, &.{ base, "run.sh" });
    defer alloc.free(script);
    const folder = try std.fs.path.join(alloc, &.{ base, "folder" });
    defer alloc.free(folder);
    const launcher = try std.fs.path.join(alloc, &.{ base, "missing.desktop" });
    defer alloc.free(launcher);

    try cwd.writeFile(io, .{ .sub_path = plain, .data = "x" });
    try cwd.writeFile(io, .{ .sub_path = script, .data = "#!/bin/sh\n", .flags = .{ .permissions = .executable_file } });
    try cwd.createDirPath(io, folder);

    try testz.expectFalse(openexternal.localNeedsAsk(io, plain));
    try testz.expectTrue(openexternal.localNeedsAsk(io, script));
    try testz.expectFalse(openexternal.localNeedsAsk(io, folder));
    // By its name alone, whether or not it's there.
    try testz.expectTrue(openexternal.localNeedsAsk(io, launcher));
}

/// `$GLYPHWIRE_REMOTE` is what `gw-agent` sets; empty counts as unset.
pub fn remoteSessionNeverOpensTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var env: std.process.Environ.Map = .init(alloc);
    defer env.deinit();
    try testz.expectFalse(openexternal.remoteSession(&env));
    try env.put("GLYPHWIRE_REMOTE", "");
    try testz.expectFalse(openexternal.remoteSession(&env));
    try env.put("GLYPHWIRE_REMOTE", "me@box");
    try testz.expectTrue(openexternal.remoteSession(&env));
    // A target no opener could do anything with, should this ever spawn.
    try testz.expectError(openexternal.spawn(io, &env, "/nonexistent/glyphwire-test"), error.RemoteSession);
}
