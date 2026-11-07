// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: MPL-2.0

//! The startup boilerplate every interactive glyphwire client repeats:
//! bail out with a message on stderr, and open the two connections a
//! full-screen program runs on (a `Client` for requests and drawing, an
//! `InputListener` subscribed to the events it handles).
//!
//! `connect` hands the failure back, for a program with a headless
//! fallback (gwmd's dump, gw-read's listing, zoe's message); `connectOrFail`
//! is for one with none. Programs that write into the shell's own layer
//! without a listener (gw-ls, gw-grep) don't use either.
//!
//! `parseArgsOrFail` and `printHelp` are the zargunaught side: one wording
//! for argument errors and one way to print `--help` across the programs.

const std = @import("std");
const glyphwire = @import("glyphwire");
const zargs = @import("zargunaught");

/// Prints `fmt` to stderr and exits with status 1. A write error is
/// ignored: there's nowhere left to report it.
pub fn fail(io: std.Io, comptime fmt: []const u8, args: anytype) noreturn {
    var buf: [1024]u8 = undefined;
    var w = std.Io.File.stderr().writer(io, &buf);
    w.interface.print(fmt, args) catch {};
    w.interface.flush() catch {};
    std.process.exit(1);
}

/// Parses the process arguments, exiting with `<prog>: <problem> <arg>`
/// on stderr when they don't parse, e.g. `gw-view: unknown option --zoom`.
pub fn parseArgsOrFail(io: std.Io, prog: []const u8, parser: *zargs.ArgParser, args: std.process.Args) zargs.ArgParserResult {
    return parser.parse(args) catch |err| {
        const problem: []const u8 = switch (err) {
            error.UnknownOption => "unknown option",
            error.TooFewOptionParams => "missing value for",
            error.OptionTakesNoParams => "no value allowed for",
            error.TooManyOptionOccurences => "given too many times:",
            error.StackedOptionCantTakeParams => "an option that takes a value can't be grouped:",
            error.TooFewPositionalArguments => "missing arguments",
            error.TooManyPositionalArguments => "too many arguments",
            else => @errorName(err),
        };
        if (parser.failedArg) |arg| fail(io, "{s}: {s} {s} (see --help)\n", .{ prog, problem, arg });
        fail(io, "{s}: {s} (see --help)\n", .{ prog, problem });
    };
}

/// Prints the `--help` text for what was parsed to stdout.
pub fn printHelp(alloc: std.mem.Allocator, prog: []const u8, parser: *const zargs.ArgParser, result: *const zargs.ArgParserResult) void {
    var stdout = zargs.print.Printer.stdout(alloc) catch return;
    // Deinit flushes.
    defer stdout.deinit();
    var help = zargs.help.HelpFormatter.init(parser, stdout, zargs.help.DefaultTheme, alloc) catch return;
    defer help.deinit();
    help.printHelp(result) catch |err| std.debug.print("{s}: error printing help: {t}\n", .{ prog, err });
}

/// The two connections a full-screen client runs on. `client` is held by
/// value, so keep the `Connection` itself where it won't move while
/// something points at `client`.
pub const Connection = struct {
    client: glyphwire.Client,
    listener: *glyphwire.InputListener,

    pub fn deinit(self: *Connection) void {
        self.listener.deinit();
        self.client.deinit();
    }
};

pub const ConnectError = error{
    /// No `GLYPHWIRE_SOCK`, or nothing listening on it.
    NoSession,
    /// The client connected but the listener's subscription failed.
    SubscribeFailed,
};

/// Connects a client and a listener subscribed to `streams`, both from
/// `GLYPHWIRE_SOCK`. On failure nothing is left open.
pub fn connect(
    io: std.Io,
    alloc: std.mem.Allocator,
    environ: *const std.process.Environ.Map,
    streams: []const glyphwire.dispatch.Stream,
) ConnectError!Connection {
    var client = glyphwire.Client.connectFromEnv(io, alloc, environ) catch return error.NoSession;
    errdefer client.deinit();
    const listener = glyphwire.InputListener.connectFromEnv(io, alloc, environ, streams) catch
        return error.SubscribeFailed;
    return .{ .client = client, .listener = listener };
}

/// `connect`, exiting with `<prog>: ...` on stderr when it fails.
pub fn connectOrFail(
    io: std.Io,
    alloc: std.mem.Allocator,
    environ: *const std.process.Environ.Map,
    prog: []const u8,
    streams: []const glyphwire.dispatch.Stream,
) Connection {
    return connect(io, alloc, environ, streams) catch |err| switch (err) {
        error.NoSession => fail(io, "{s}: needs a glyphwire session (GLYPHWIRE_SOCK not set)\n", .{prog}),
        error.SubscribeFailed => fail(io, "{s}: couldn't subscribe to input\n", .{prog}),
    };
}
