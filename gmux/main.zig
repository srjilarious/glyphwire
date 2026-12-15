// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! `gmux` -- a terminal multiplexer for glyphwire: a split tree of panes,
//! each running a program of its own. See `ui.zig` for the client.
//!
//! gmux is a pure window manager: it draws nothing, owns no context, and
//! never touches a program's input or output. It asks the server for panes
//! and tells it where they go; the panes do the rest.
//!
//! Launched from a glyphwire-aware shell (`GLYPHWIRE_SOCK` set), same as
//! `zoe`. Outside one, there's nothing to run against -- gmux has no
//! headless mode.
//!
//! `gmux --layout <name|file>` starts from a layout other than
//! `config.layout`: one of `config.layouts` by name, else a Lua file
//! assigning a global `layout` (see `startlayout.zig`).

const std = @import("std");
const glyphwire = @import("glyphwire");
const build_info = @import("build_info");
const gmux = @import("gmux_support");
const interrupt = @import("applib").interrupt;
const cli = @import("applib").cli;
const zargs = @import("zargunaught");

pub fn main(init: std.process.Init) !void {
    const alloc = init.gpa;
    const io = init.io;

    var parser = try zargs.ArgParser.init(alloc, .{
        .name = "gmux",
        .description = "A multiplexer for glyphwire: splits the window into panes, each running a program of its own.",
        .opts = &.{
            .{ .longName = "layout", .shortName = "l", .description = "Start from this layout: a name in gmux.conf.lua's `layouts`, or a Lua file assigning a global `layout`", .minNumParams = 1, .maxNumParams = 1, .valueName = "name|file" },
            .{ .longName = "help", .description = "Print this help and exit", .skipsPositionalChecks = true },
            .{ .longName = "version", .shortName = "V", .description = "Print the version and exit", .maxNumParams = 0, .skipsPositionalChecks = true },
        },
    });
    defer parser.deinit();
    var args = cli.parseArgsOrFail(io, "gmux", &parser, init.minimal.args);
    defer args.deinit();
    if (args.hasOption("version")) glyphwire.version.printAndExit(io, .of(build_info));
    if (args.hasOption("help")) {
        cli.printHelp(alloc, "gmux", &parser, &args);
        return;
    }

    // A Ctrl+C typed into a pane is that pane's program's business;
    // the shell that started gmux sees the key too and must not take the
    // whole multiplexer down with it.
    // See `applib.interrupt`.
    interrupt.keep();

    // `window_keys` is the prefix-command stream the session addresses to
    // us; `panes` carries pane rects and exits. The raw input streams are
    // gmux's own overlay's (the palette, layout mode): the listener binds
    // to that pane before anything can focus it (`Ui.init`), and the
    // session gates raw input on focus, so a program's keystrokes still
    // never arrive here. `resize` and `theme` follow the overlay too.
    var conn = cli.connectOrFail(io, alloc, init.environ_map, "gmux", &.{
        .window_keys,
        .panes,
        .shutdown,
        .key,
        .text,
        .clipboard,
        .mouse_button,
        .mouse_move,
        .scroll,
        .resize,
        .theme,
    });
    defer conn.deinit();

    var cfg = gmux.config.load(alloc, io, init.environ_map);
    defer cfg.deinit();

    // Chosen before anything is on screen, so a mistyped name is an error
    // message rather than a window with the wrong panes.
    var start: ?gmux.startlayout.Node = cfg.layout;
    if (args.option("layout")) |opt| if (opt.values.items.len > 0) {
        const arg = opt.values.items[0];
        start = gmux.config.chooseLayout(&cfg, io, arg) catch |err| cli.fail(io, "gmux: --layout {s}: {s}\n", .{ arg, switch (err) {
            error.NoSuchLayout => "no layout by that name in gmux.conf.lua, and no file there",
            error.LayoutFileFailed => "the file has a Lua error (see the log)",
            error.NoLayoutInFile => "the file doesn't assign a `layout` table",
        } });
    };

    const ui = gmux.ui.Ui.init(alloc, io, &conn.client, conn.listener, &cfg, if (start) |*s| s else null, init.environ_map.get("HOME")) catch |err| switch (err) {
        error.WindowManagerTaken => {
            try write(io, "gmux: a multiplexer is already running in this window\n");
            return err;
        },
        else => return err,
    };
    defer ui.deinit();

    try ui.run();
}

fn write(io: std.Io, text: []const u8) !void {
    var buf: [256]u8 = undefined;
    var w = std.Io.File.stdout().writer(io, &buf);
    try w.interface.writeAll(text);
    try w.interface.flush();
}
