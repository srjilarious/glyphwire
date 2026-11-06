// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! gw-view's `view.conf.lua` parse and its key table.

const std = @import("std");
const testz = @import("testz");
const view_support = @import("view_support");
const config = view_support.config;
const actions = view_support.actions;

fn parsed(alloc: std.mem.Allocator, source: [:0]const u8) !config.Config {
    var cfg = config.Config{ .arena = std.heap.ArenaAllocator.init(alloc) };
    errdefer cfg.deinit();
    if (config.parse(alloc, source, &cfg)) |err| {
        alloc.free(err);
        return error.LuaFailed;
    }
    return cfg;
}

pub fn viewConfigDefaultsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var cfg = try parsed(alloc, "config = {}");
    defer cfg.deinit();
    try testz.expectTrue(cfg.auto_orient);
    try testz.expectEqual(cfg.pan_step, 3);
    try testz.expectEqual(cfg.keys.len, 0);
}

pub fn viewConfigReadsOptionsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var cfg = try parsed(alloc, "config = { auto_orient = false, pan_step = 7 }");
    defer cfg.deinit();
    try testz.expectFalse(cfg.auto_orient);
    try testz.expectEqual(cfg.pan_step, 7);
}

/// An out-of-range pan step is clamped into 1..`pan_step_max` with a
/// warning, as every luaconf number is.
pub fn viewConfigPanStepOutOfRangeIsClampedTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var low = try parsed(alloc, "config = { pan_step = 0 }");
    defer low.deinit();
    try testz.expectEqual(low.pan_step, 1);
    var high = try parsed(alloc, "config = { pan_step = 5000 }");
    defer high.deinit();
    try testz.expectEqual(high.pan_step, config.pan_step_max);
}

/// `r` and Shift+R out of the box: the two are different chords, so a
/// plain `r` never reads as counter-clockwise.
pub fn viewDefaultRotateKeysTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var keymap = try actions.Keymap.initDefaults(alloc, &actions.defaults);
    defer keymap.deinit(alloc);
    try testz.expectEqual(keymap.lookup(.r, .{}), .rotateClockwise);
    try testz.expectEqual(keymap.lookup(.r, .{ .shift = true }), .rotateCounterClockwise);
    try testz.expectEqual(keymap.lookupText("+"), .zoomIn);
    try testz.expectEqual(keymap.lookupText("]"), .nextImageWrap);
}

/// `keys` rebinds by action name and `false` takes a key away.
pub fn viewConfigKeysRebindRotateTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var cfg = try parsed(alloc,
        \\config = { keys = {
        \\    ["e"] = "rotateClockwise",
        \\    ["shift+e"] = "rotateCounterClockwise",
        \\    ["r"] = false,
        \\} }
    );
    defer cfg.deinit();

    var keymap = try actions.Keymap.initDefaults(alloc, &actions.defaults);
    defer keymap.deinit(alloc);
    try keymap.apply(alloc, cfg.keys);
    try testz.expectEqual(keymap.lookup(.e, .{}), .rotateClockwise);
    try testz.expectEqual(keymap.lookup(.e, .{ .shift = true }), .rotateCounterClockwise);
    try testz.expectTrue(keymap.lookup(.r, .{}) == null);
    // Shift+R wasn't touched.
    try testz.expectEqual(keymap.lookup(.r, .{ .shift = true }), .rotateCounterClockwise);
}
