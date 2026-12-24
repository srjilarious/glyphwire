// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! A short run of every `zig build fuzz` target, so the suite notices when
//! a change lets hostile input panic the host. Fixed seeds: a failure here
//! repeats.

const std = @import("std");
const rounds = @import("fuzz_rounds.zig");

const rounds_per_target = 150;

fn runTarget(target: rounds.Target, alloc: std.mem.Allocator) !void {
    for (0..rounds_per_target) |seed| try rounds.round(target, alloc, seed);
}

pub fn escapesNeverPanicTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try runTarget(.vt, alloc);
}

pub fn requestsNeverPanicTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try runTarget(.requests, alloc);
}

pub fn msgpackRequestsNeverPanicTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try runTarget(.msgpack, alloc);
}

pub fn muxHeadersNeverPanicTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try runTarget(.mux, alloc);
}
