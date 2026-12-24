// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! gw-fuzz: runs the rounds in `fuzz_rounds.zig` over many seeds.
//!
//!     zig build fuzz -Doptimize=ReleaseSafe                    every target
//!     zig build fuzz -Doptimize=ReleaseSafe -- vt              one target
//!     zig build fuzz -Doptimize=ReleaseSafe -- vt 500000 9000  from a seed, that many rounds
//!
//! A panic prints the target and seed that caused it; run that seed alone
//! with a round count of 1. ReleaseSafe keeps the checks this looks for and
//! is several times faster than Debug.

const std = @import("std");
const rounds = @import("fuzz_rounds.zig");

const default_rounds = 20_000;

/// What is running, for the panic handler.
var current: ?struct { target: rounds.Target, seed: u64 } = null;

pub const panic = std.debug.FullPanic(panicWithSeed);

fn panicWithSeed(msg: []const u8, first_trace_addr: ?usize) noreturn {
    if (current) |c| std.debug.print("\ngw-fuzz: crashed; replay with: zig build fuzz -- {t} {d} 1\n", .{ c.target, c.seed });
    std.debug.defaultPanic(msg, first_trace_addr);
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const only: ?rounds.Target = if (args.len > 1)
        std.meta.stringToEnum(rounds.Target, args[1]) orelse return usage()
    else
        null;
    const first_seed = if (args.len > 2) std.fmt.parseInt(u64, args[2], 10) catch return usage() else 0;
    const count = if (args.len > 3) std.fmt.parseInt(u64, args[3], 10) catch return usage() else default_rounds;

    for (std.enums.values(rounds.Target)) |target| {
        if (only) |o| if (o != target) continue;
        for (0..count) |i| {
            current = .{ .target = target, .seed = first_seed +% i };
            try rounds.round(target, init.gpa, first_seed +% i);
        }
        std.debug.print("{t}: {d} rounds, no crash\n", .{ target, count });
    }
}

fn usage() error{Usage} {
    std.debug.print("usage: zig build fuzz -- [vt|requests|msgpack|mux] [first seed] [rounds]\n", .{});
    return error.Usage;
}
