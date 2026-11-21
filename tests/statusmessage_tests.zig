// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! `applib/statusmessage.zig`, the one-line message gwmd, gw-read,
//! salacommander and the file picker share.

const std = @import("std");
const testz = @import("testz");
const StatusMessage = @import("applib").StatusMessage;

pub fn statusMessageSetsAndClearsTest(_: std.Io, _: std.mem.Allocator) !void {
    var m: StatusMessage = .{};
    try testz.expectTrue(m.text() == null);
    // Nothing to clear: nothing on screen changed.
    try testz.expectFalse(m.clear());

    m.set("can't open {s}: {t}", .{ "/x", error.AccessDenied });
    try testz.expectEqualStr(m.text().?, "can't open /x: AccessDenied");
    // A second set replaces the first.
    m.set("{d} files copied", .{3});
    try testz.expectEqualStr(m.text().?, "3 files copied");

    try testz.expectTrue(m.clear());
    try testz.expectTrue(m.text() == null);
}

pub fn statusMessageKeepsAnEmptyMessageTest(_: std.Io, _: std.mem.Allocator) !void {
    var m: StatusMessage = .{};
    m.set("", .{});
    // Set to nothing is still a message, the way an empty string was.
    try testz.expectEqualStr(m.text().?, "");
    try testz.expectTrue(m.clear());
}

pub fn statusMessageCutsLongTextAtACharacterTest(_: std.Io, _: std.mem.Allocator) !void {
    var m: StatusMessage = .{};
    // One ASCII byte, then three-byte characters: the buffer ends one
    // byte into a character, which must go rather than show half of it.
    const filler = comptime blk: {
        var s: []const u8 = "a";
        for (0..StatusMessage.capacity / 3 + 1) |_| s = s ++ "\u{3042}";
        break :blk s;
    };
    try testz.expectTrue(filler.len > StatusMessage.capacity);
    m.set("{s}", .{filler});
    const got = m.text().?;
    try testz.expectTrue(got.len <= StatusMessage.capacity);
    try testz.expectTrue(std.unicode.utf8ValidateSlice(got));
    try testz.expectTrue(std.mem.startsWith(u8, filler, got));
    // As much as fits: no more than one character short.
    try testz.expectTrue(got.len + 3 > StatusMessage.capacity);
}
