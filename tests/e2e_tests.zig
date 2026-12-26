// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

const std = @import("std");
const testz = @import("testz");
const glyphwire = @import("glyphwire");
const helpers = @import("session_helpers.zig");
const shellpanel = @import("applib").shellpanel;
const wire = glyphwire.wire;

/// Every test here that spawns the real `glyphwire-shell` binary with an
/// interactive prompt runs it through this first. The prompt now reads
/// `~/.config/glyphwire/shell.conf.lua` and persists command history to
/// `~/.config/glyphwire/history` (see shell/main.zig) -- without this a
/// test that threads a real `$HOME` (e.g. the `~/` expansion test) would
/// write its typed commands into the developer's actual history file and
/// could pick up a stray real `shell.conf.lua`. `GLYPHWIRE_NO_HISTORY`
/// disables history entirely; `GLYPHWIRE_CONFIG_DIR` points `shell.conf.lua`
/// lookup at a throwaway directory whose only config is `sandbox_conf`.
fn sandboxShellConfig(env: *std.process.Environ.Map, alloc: std.mem.Allocator) !void {
    try env.put("GLYPHWIRE_NO_HISTORY", "1");
    const cfg_dir = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-e2e-cfg-{d}", .{std.Thread.getCurrentId()});
    defer alloc.free(cfg_dir);
    const io = std.Io.Threaded.global_single_threaded.io();
    try std.Io.Dir.cwd().createDirPath(io, cfg_dir);
    var dir = try std.Io.Dir.cwd().openDir(io, cfg_dir, .{});
    defer dir.close(io);
    try dir.writeFile(io, .{ .sub_path = "shell.conf.lua", .data = sandbox_conf });
    try env.put("GLYPHWIRE_CONFIG_DIR", cfg_dir);
}

/// The sandboxed shell's config: the plain one-row prompt these tests
/// read the screen against, in place of the bundled two-row default
/// (`shell/defaults.lua`), which would put the input on row 1.
const sandbox_conf = "prompt{ left = \"{cwd_full} > \" }\n";

/// `std.process.spawn` only reports whether the *fork* itself succeeded --
/// a missing or misnamed executable then fails in the forked child at
/// `execve`, which exits 127 while this call still hands back a `Child` as
/// though all were well. Every spawn in this file launches a freshly-built
/// repo binary by an absolute `zig-out/bin/...` path; when one of those
/// names goes stale (a binary gets renamed and a test isn't updated -- the
/// `glyphwire-shell` -> `gw-shell` rename did this to most of these tests
/// at once) the silent no-op child means no client ever connects and the
/// test's poll loop runs out its whole budget before failing with a
/// misleading `TimedOutWaitingForCell`. Checking argv[0] exists first
/// turns that into an immediate `error.TestBinaryMissing` naming the path.
fn spawnChecked(io: std.Io, options: std.process.SpawnOptions) !std.process.Child {
    const exe_path = options.argv[0];
    std.Io.Dir.accessAbsolute(io, exe_path, .{}) catch |err| {
        std.debug.print("e2e: required binary not found: {s} ({t})\n", .{ exe_path, err });
        return error.TestBinaryMissing;
    };
    return std.process.spawn(io, options);
}

/// Proves real inter-process discovery still works end to end: a separately
/// spawned OS process (the real `gw-demo` binary, not a library call)
/// finds a socket purely via the `GLYPHWIRE_SOCK` env var and writes several
/// styled `write_text` runs that land correctly in the server's `Context`.
///
/// Superseded the original `shellSpawnsServerAndExecsClientTest`, which
/// spawned `glyphwire-shell` itself and waited for it to exit. That no
/// longer applies: glyphwire-host is now the SDL3-windowed renderer and
/// stays open rendering the grid rather than
/// exiting after launching a child, so it can't be driven headlessly from a
/// test. The `Server`/discovery-env-var mechanism this test cares about is
/// unchanged, so it's exercised directly against a library-bound `Server`
/// instead of going through the shell binary.
pub fn demoClientWritesStyledTextOverRealSocketTest(_: std.Io, alloc: std.mem.Allocator) !void {
    // testz hands every test `global_single_threaded`'s Io, which uses a
    // deliberately failing allocator (fine for the socket-only tests
    // elsewhere in this suite, since raw socket syscalls need no
    // allocation) -- but std.process.spawn needs a real arena internally
    // for argv/env blocks, so this test builds its own Io backed by a real
    // allocator instead of reusing the one testz passed in.
    var threaded: std.Io.Threaded = .init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var ctx = try glyphwire.Context.init(alloc, 120, 50, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-e2e-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    // One accept loop, not a joined `serveOne` worker -- a fixed worker
    // count deadlocks `join()` if the spawned client never connects (see
    // shellPromptEchoesTypedInputTest). No barrier is lost: the demo
    // client's `Client.deinit` does a final `get_property` round trip
    // before it exits, so once `child.wait` below returns, every write it
    // made has already been applied to `ctx`.
    const serve = try helpers.ServeLoop.start(&srv, alloc);
    defer serve.stop();

    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try std.process.currentPath(io, &cwd_buf);
    const demo_path = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/gw-demo", .{cwd_buf[0..cwd_len]});
    defer alloc.free(demo_path);

    var environ_map = std.process.Environ.Map.init(alloc);
    defer environ_map.deinit();
    try helpers.putSessionEnv(&environ_map, socket_path);

    var child = try spawnChecked(io, .{
        .argv = &.{demo_path},
        .environ_map = &environ_map,
    });
    const term = try child.wait(io);
    switch (term) {
        .exited => |code| try testz.expectEqual(code, 0),
        else => return error.TestUnexpectedResult,
    }

    // "glyphwire" written at row 0, col 0 in cyan (see demo/main.zig).
    const c00 = ctx.root.cell(0, 0);
    try testz.expectEqualStr("g", c00.grapheme());
    try testz.expectEqual(c00.style.fg.r, 0);
    try testz.expectEqual(c00.style.fg.g, 255);
    try testz.expectEqual(c00.style.fg.b, 255);

    // "colored text over glyphwire" at row 2, col 0 with a navy background.
    const c20 = ctx.root.cell(2, 0);
    try testz.expectEqualStr("c", c20.grapheme());
    switch (c20.style.bg) {
        .color => |bg| {
            try testz.expectEqual(bg.r, 40);
            try testz.expectEqual(bg.g, 40);
            try testz.expectEqual(bg.b, 90);
        },
        .image, .icon => return error.TestUnexpectedResult,
    }

    // A bg-only color swatch (space glyph, red background) at row 6, col 0.
    const c60 = ctx.root.cell(6, 0);
    try testz.expectEqualStr(" ", c60.grapheme());
    switch (c60.style.bg) {
        .color => |bg| {
            try testz.expectEqual(bg.r, 255);
            try testz.expectEqual(bg.g, 85);
            try testz.expectEqual(bg.b, 85);
        },
        .image, .icon => return error.TestUnexpectedResult,
    }
}

/// Drives the real glyphwire-shell binary's interactive prompt (its
/// no-args mode) through a full real process: connects it to a
/// library-bound Server, reports simulated key presses over a second
/// connection (standing in for glyphwire-host, which would normally
/// capture and report them), and asserts the resulting grid content --
/// echo, Enter running the typed line as a command (see
/// `Prompt.runCommand`), and Backspace erasing a character in the prompt
/// that follows. Types a command name unlikely to exist so the failure
/// path is deterministic rather than depending on what's installed.
pub fn shellPromptEchoesTypedInputTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var threaded: std.Io.Threaded = .init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-shell-e2e-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    // One `serveForever` accept loop rather than a hand-counted set of
    // joined `serveOne` workers. Three connections have to be alive at
    // once here (the shell's own Client and InputListener, plus this
    // test's reporter), but a *fixed* worker count is a silent-hang
    // footgun: if a spawned client fails to start, the surplus worker
    // sits in `accept()` forever and `defer thread.join()` deadlocks the
    // whole run (closing the listener does not wake a blocked `accept`;
    // `Server.stopAccepting` does).
    // `serveForever` needs no count, and `serve.stop()` ends it. Same
    // pattern as shellExpandsTildeInCommandArgsTest below.
    const serve = try helpers.ServeLoop.start(&srv, alloc);
    defer serve.stop();

    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try std.process.currentPath(io, &cwd_buf);
    const shell_path = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/gw-shell", .{cwd_buf[0..cwd_len]});
    defer alloc.free(shell_path);

    var shell_env = std.process.Environ.Map.init(alloc);
    defer shell_env.deinit();
    try helpers.putSessionEnv(&shell_env, socket_path);
    try sandboxShellConfig(&shell_env, alloc);

    // No args: triggers the interactive prompt rather than exec'ing into
    // a given command -- see shell/main.zig.
    var shell_child = try spawnChecked(io, .{
        .argv = &.{shell_path},
        .environ_map = &shell_env,
    });
    // kill() itself blocks until the process actually terminates and
    // reaps it -- it's not a signal-and-return; calling wait() after it
    // too would be a double-wait (Child.kill's doc comment: "idempotent
    // and does nothing after wait returns", implying kill already is one).
    defer shell_child.kill(io);

    var reporter = try helpers.connectReporter(io, alloc, socket_path);
    defer reporter.deinit();

    // The prompt is now prefixed with the shell's cwd ("{cwd} > "), which
    // the spawned shell inherits from this test process -- `cwd_len`
    // (already computed above for `shell_path`) gives the column
    // assertions below without hardcoding the path this repo happens to
    // be checked out at.
    const arrow_col = cwd_len + 1;
    const text_col = cwd_len + 3;

    // Waits for the shell's initial prompt to land before typing, rather
    // than assuming a fixed startup delay is enough.
    try waitForCell(&reporter, 0, arrow_col, ">");

    // "nosuchcmd" resolves to nothing in zig-out/bin or $PATH, so Enter
    // reports the failure on the row below rather than crashing the
    // prompt -- see `Prompt.runCommand`. Characters go in as a `text`
    // notification (what the host sends after resolving the OS layout);
    // Enter is still a key event.
    try reporter.reportText("nosuchcmd");
    try reporter.reportKey(.enter, true);
    try reporter.reportKey(.enter, false);

    // The failed-command report lands on row 1 (always at col 0 -- it's
    // written before any prompt prefix). It has no trailing newline, so
    // row 2 is the blank gap `promptrow.afterCommand` leaves and the next
    // prompt starts on row 3.
    try waitForCell(&reporter, 3, arrow_col, ">");

    // "z" after the backspace is an unambiguous completion marker: it can
    // only land where "e" was if the backspace actually ran first, so
    // waiting for it also proves the backspace worked, not just that
    // events arrived in order. (Waiting for "y" to land instead, tried
    // first, is wrong: "y" appears in the sequence *before*
    // "e"/"backspace" are even sent, so it doesn't wait for the
    // asynchronous hop through the real shell process at all -- it was
    // passing on stale state.)
    try reporter.reportText("bye");
    try reporter.reportKey(.backspace, true);
    try reporter.reportKey(.backspace, false);
    try reporter.reportText("z");

    try waitForCell(&reporter, 3, text_col + 2, "z");

    var snapshot = try reporter.getCells(.{});
    defer snapshot.deinit();
    try testz.expectEqualStr(">", snapshot.cellAt(0, arrow_col).grapheme);
    try testz.expectEqualStr("n", snapshot.cellAt(0, text_col).grapheme);
    try testz.expectEqualStr("o", snapshot.cellAt(0, text_col + 1).grapheme);
    try testz.expectEqualStr("n", snapshot.cellAt(1, 0).grapheme); // "nosuchcmd: command not found (...)"
    try testz.expectEqualStr("o", snapshot.cellAt(1, 1).grapheme);
    try testz.expectEqualStr(":", snapshot.cellAt(1, 9).grapheme);
    try testz.expectEqualStr(">", snapshot.cellAt(3, arrow_col).grapheme);
    try testz.expectEqualStr("b", snapshot.cellAt(3, text_col).grapheme);
    try testz.expectEqualStr("y", snapshot.cellAt(3, text_col + 1).grapheme);
    try testz.expectEqualStr("z", snapshot.cellAt(3, text_col + 2).grapheme); // "e" was backspaced away, "z" took its place
}

/// Pastes a block of commands at the real shell's prompt: it shows as
/// several input lines and runs nothing until Enter, which then runs each
/// command at a prompt of its own, skipping the comment. A paste into a
/// command already begun joins with spaces instead.
pub fn shellPasteRunsEachLineTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var threaded: std.Io.Threaded = .init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-paste-e2e-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);
    // One accept loop, not a fixed count of joined workers -- see
    // shellPromptEchoesTypedInputTest for why the count is a hang footgun.
    const serve = try helpers.ServeLoop.start(&srv, alloc);
    defer serve.stop();

    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try std.process.currentPath(io, &cwd_buf);
    const shell_path = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/gw-shell", .{cwd_buf[0..cwd_len]});
    defer alloc.free(shell_path);

    var shell_env = std.process.Environ.Map.init(alloc);
    defer shell_env.deinit();
    try helpers.putSessionEnv(&shell_env, socket_path);
    try sandboxShellConfig(&shell_env, alloc);
    try shell_env.put("PATH", if (std.c.getenv("PATH")) |p| std.mem.sliceTo(p, 0) else "/usr/bin:/bin");

    // From `/`, so the prompt is short enough for the text to fit.
    var shell_child = try spawnChecked(io, .{
        .argv = &.{shell_path},
        .environ_map = &shell_env,
        .cwd = .{ .path = "/" },
    });
    defer shell_child.kill(io);

    var reporter = try helpers.connectReporter(io, alloc, socket_path);
    defer reporter.deinit();

    // The prompt is "/ > ", so input starts at column 4.
    try waitForCell(&reporter, 0, 2, ">");
    try srv.broadcastPaste(alloc, "echo one\n# don't\necho two\n");

    // Drawn as four input lines, the last one empty; nothing has run.
    try waitForCell(&reporter, 3, 0, ">");
    {
        var snapshot = try reporter.getCells(.{});
        defer snapshot.deinit();
        try testz.expectEqualStr("e", snapshot.cellAt(0, 4).grapheme);
        try testz.expectEqualStr("#", snapshot.cellAt(1, 2).grapheme);
        try testz.expectEqualStr("w", snapshot.cellAt(2, 8).grapheme);
    }

    try reporter.reportKey(.enter, true);
    try reporter.reportKey(.enter, false);

    // Each command below its own prompt, a blank row between them.
    try waitForCell(&reporter, 6, 2, ">");
    {
        var snapshot = try reporter.getCells(.{});
        defer snapshot.deinit();
        try testz.expectEqualStr("o", snapshot.cellAt(1, 0).grapheme);
        try testz.expectEqualStr("e", snapshot.cellAt(3, 4).grapheme);
        try testz.expectEqualStr("t", snapshot.cellAt(4, 0).grapheme);
    }

    // Mid-command, the pasted lines are arguments.
    try reporter.reportText("echo ");
    try waitForCell(&reporter, 6, 4, "e");
    try srv.broadcastPaste(alloc, "a\nb\n");
    try waitForCell(&reporter, 6, 11, "b");
    try reporter.reportKey(.enter, true);
    try reporter.reportKey(.enter, false);
    try waitForCell(&reporter, 7, 2, "b");

    // Ctrl-C drops the commands after the one it ends: the prompt after
    // `sleep` is the last, and stays empty.
    try waitForCell(&reporter, 9, 2, ">");
    try srv.broadcastPaste(alloc, "sleep 30\necho no");
    try waitForCell(&reporter, 10, 2, "e");
    try reporter.reportKey(.enter, true);
    try reporter.reportKey(.enter, false);
    // The block's second line is gone once the first command is running.
    try waitForCursorCol(&reporter, 0);
    std.Io.sleep(io, .fromMilliseconds(300), .awake) catch {};
    try reporter.reportKey(.left_control, true);
    try reporter.reportKey(.c, true);
    try reporter.reportKey(.c, false);
    try reporter.reportKey(.left_control, false);
    try waitForCursorCol(&reporter, 4);
    std.Io.sleep(io, .fromMilliseconds(300), .awake) catch {};
    const idle = try reporter.getCursor(.{});
    try testz.expectEqual(@as(usize, 4), idle.col);
    {
        var snapshot = try reporter.getCells(.{});
        defer snapshot.deinit();
        try testz.expectTrue(!std.mem.eql(u8, snapshot.cellAt(idle.row -| 1, 0).grapheme, "n"));
        try testz.expectTrue(!std.mem.eql(u8, snapshot.cellAt(idle.row -| 2, 0).grapheme, "n"));
    }

    // A block taller than the grid scrolls to its caret, and all of it
    // runs.
    var block: std.ArrayList(u8) = .empty;
    defer block.deinit(alloc);
    for (0..30) |n| try block.print(alloc, "echo {d}\n", .{n + 100});
    try srv.broadcastPaste(alloc, block.items);
    try waitForCell(&reporter, 22, 9, "9"); // "> echo 129"
    try waitForCell(&reporter, 23, 0, ">");
    {
        var snapshot = try reporter.getCells(.{});
        defer snapshot.deinit();
        try testz.expectEqualStr("1", snapshot.cellAt(22, 7).grapheme);
        try testz.expectEqualStr("2", snapshot.cellAt(22, 8).grapheme);
    }
    try reporter.reportKey(.enter, true);
    try reporter.reportKey(.enter, false);
    try waitForCell(&reporter, 21, 2, "9"); // the last output, "129"
    try waitForCell(&reporter, 23, 2, ">");
}

/// Drives the real glyphwire-shell binary with a `shell.conf.lua` that
/// configures a powerline `left_segments` prompt, and checks the
/// segment's text lands *on* its coloured background strip -- the
/// regression `emitOps` had where `writeSpaces` left the cursor at the
/// end of the strip so the text was written one strip-width to the
/// right, over blank default-background cells.
pub fn shellPowerlinePromptDrawsSegmentTextOnItsBackgroundTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var threaded: std.Io.Threaded = .init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-pl-e2e-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    // One accept loop, not a fixed count of joined workers -- see
    // shellPromptEchoesTypedInputTest for why the count is a hang footgun.
    const serve = try helpers.ServeLoop.start(&srv, alloc);
    defer serve.stop();

    // A throwaway config dir with a powerline shell.conf.lua. One segment,
    // literal text "AB" (no `{cwd}` etc.), a distinctive blue bg.
    const cfg_dir = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-pl-e2e-cfg-{d}", .{std.Thread.getCurrentId()});
    defer alloc.free(cfg_dir);
    try std.Io.Dir.cwd().createDirPath(io, cfg_dir);
    defer std.Io.Dir.cwd().deleteTree(io, cfg_dir) catch {};
    const conf_path = try std.fs.path.join(alloc, &.{ cfg_dir, "shell.conf.lua" });
    defer alloc.free(conf_path);
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = conf_path,
        .data = "prompt { left_segments = { { \"AB\", fg = \"#ffffff\", bg = \"#1e88e5\" } }, lines = 1, input = \"> \" }\n",
    });

    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try std.process.currentPath(io, &cwd_buf);
    const shell_path = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/gw-shell", .{cwd_buf[0..cwd_len]});
    defer alloc.free(shell_path);

    var shell_env = std.process.Environ.Map.init(alloc);
    defer shell_env.deinit();
    try helpers.putSessionEnv(&shell_env, socket_path);
    try shell_env.put("GLYPHWIRE_NO_HISTORY", "1");
    try shell_env.put("GLYPHWIRE_CONFIG_DIR", cfg_dir);

    var shell_child = try spawnChecked(io, .{
        .argv = &.{shell_path},
        .environ_map = &shell_env,
    });
    defer shell_child.kill(io);

    var reporter = try helpers.connectReporter(io, alloc, socket_path);
    defer reporter.deinit();

    // Segment strip is cols [0,2) on row 0; the input "> " follows it.
    try waitForCell(&reporter, 0, 0, "A");
    try waitForCell(&reporter, 0, 1, "B");

    var snapshot = try reporter.getCells(.{});
    defer snapshot.deinit();

    // The text sits on the segment's blue background, not on blank cells.
    const a = snapshot.cellAt(0, 0);
    try testz.expectEqualStr("A", a.grapheme);
    try testz.expectTrue(a.bg != null);
    try testz.expectEqual(a.bg.?.r, 30);
    try testz.expectEqual(a.bg.?.g, 136);
    try testz.expectEqual(a.bg.?.b, 229);

    const b = snapshot.cellAt(0, 1);
    try testz.expectEqualStr("B", b.grapheme);
    try testz.expectTrue(b.bg != null);
    try testz.expectEqual(b.bg.?.b, 229);

    // And the input prompt follows the segment, not buried under shifted text.
    try testz.expectEqualStr(">", snapshot.cellAt(0, 2).grapheme);
}

/// Drives the real glyphwire-shell binary through a filename Tab
/// completion: types `ls sr` at the prompt and presses Tab, expecting the
/// only `sr*` entry in the shell's cwd (`src/`, this repo's source dir --
/// the test process runs from the repo root, same assumption
/// `shellPromptEchoesTypedInputTest` already makes for finding the shell
/// binary) to be filled in, with the trailing `/` a directory match
/// appends. Proves the whole path works over the real wire: key event ->
/// `Prompt.doComplete` -> directory scan -> `insert_cells`/`write_text`
/// back onto the grid.
pub fn shellTabCompletesUniqueFilenameTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var threaded: std.Io.Threaded = .init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-shell-tab-e2e-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    // One accept loop, not a fixed count of joined workers -- see
    // shellPromptEchoesTypedInputTest for why the count is a hang footgun.
    const serve = try helpers.ServeLoop.start(&srv, alloc);
    defer serve.stop();

    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try std.process.currentPath(io, &cwd_buf);
    const shell_path = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/gw-shell", .{cwd_buf[0..cwd_len]});
    defer alloc.free(shell_path);

    var shell_env = std.process.Environ.Map.init(alloc);
    defer shell_env.deinit();
    try helpers.putSessionEnv(&shell_env, socket_path);
    try sandboxShellConfig(&shell_env, alloc);

    var shell_child = try spawnChecked(io, .{
        .argv = &.{shell_path},
        .environ_map = &shell_env,
    });
    defer shell_child.kill(io);

    var reporter = try helpers.connectReporter(io, alloc, socket_path);
    defer reporter.deinit();

    const arrow_col = cwd_len + 1;
    const text_col = cwd_len + 3;

    try waitForCell(&reporter, 0, arrow_col, ">");

    try typeText(&reporter, "ls sr");
    // Wait for the last typed character to land before pressing Tab, so
    // the completion acts on the full word rather than a partial one.
    try waitForCell(&reporter, 0, text_col + 4, "r");

    try reporter.reportKey(.tab, true);
    try reporter.reportKey(.tab, false);

    // "ls sr" + Tab -> "ls src/": the "c" and "/" are what completion
    // added; waiting on the "/" proves the directory suffix ran.
    try waitForCell(&reporter, 0, text_col + 6, "/");

    var snapshot = try reporter.getCells(.{});
    defer snapshot.deinit();
    try testz.expectEqualStr("s", snapshot.cellAt(0, text_col + 3).grapheme);
    try testz.expectEqualStr("r", snapshot.cellAt(0, text_col + 4).grapheme);
    try testz.expectEqualStr("c", snapshot.cellAt(0, text_col + 5).grapheme);
    try testz.expectEqualStr("/", snapshot.cellAt(0, text_col + 6).grapheme);
}

/// Same candidate path as the Tab completion test, but without pressing
/// Tab: after the prompt sits idle for ~500ms, the first completion
/// candidate is drawn as dim text after the caret. The line buffer is not
/// changed; this is only a repaint-time hint.
///
/// Was "disabled" 2026-09-06 with a `_DISABLED` suffix -- but testz's
/// `discoverTests` keys off the function signature, not the name, so it
/// kept running and just spawned the stale `zig-out/bin/glyphwire-shell`
/// path (the shell binary is `gw-shell` now). That missing binary was a
/// big part of why the e2e run hung on a clean checkout. Fixed here:
/// correct `gw-shell` path; `spawnChecked` now also fails a rename like
/// this fast instead of leaving it to time out. (testz's real skip
/// mechanism is a `skip_` name prefix, for next time.)
pub fn shellShowsInlineCompletionHintAfterIdleTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var threaded: std.Io.Threaded = .init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-shell-hint-e2e-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    // One accept loop, not a fixed count of joined workers -- see
    // shellPromptEchoesTypedInputTest for why the count is a hang footgun.
    const serve = try helpers.ServeLoop.start(&srv, alloc);
    defer serve.stop();

    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try std.process.currentPath(io, &cwd_buf);
    const shell_path = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/gw-shell", .{cwd_buf[0..cwd_len]});
    defer alloc.free(shell_path);

    var shell_env = std.process.Environ.Map.init(alloc);
    defer shell_env.deinit();
    try helpers.putSessionEnv(&shell_env, socket_path);
    try sandboxShellConfig(&shell_env, alloc);

    var shell_child = try spawnChecked(io, .{
        .argv = &.{shell_path},
        .environ_map = &shell_env,
    });
    defer shell_child.kill(io);

    var reporter = try helpers.connectReporter(io, alloc, socket_path);
    defer reporter.deinit();

    const arrow_col = cwd_len + 1;
    const text_col = cwd_len + 3;

    try waitForCell(&reporter, 0, arrow_col, ">");
    try typeText(&reporter, "ls sr");
    try waitForCell(&reporter, 0, text_col + 4, "r");

    try waitForCell(&reporter, 0, text_col + 6, "/");

    var snapshot = try reporter.getCells(.{});
    defer snapshot.deinit();
    const hinted_c = snapshot.cellAt(0, text_col + 5);
    const hinted_slash = snapshot.cellAt(0, text_col + 6);
    try testz.expectEqualStr("c", hinted_c.grapheme);
    try testz.expectEqualStr("/", hinted_slash.grapheme);
    try testz.expectEqual(hinted_c.fg.r, suggestionFg().r);
    try testz.expectEqual(hinted_c.fg.g, suggestionFg().g);
    try testz.expectEqual(hinted_c.fg.b, suggestionFg().b);
    try testz.expectEqual(hinted_slash.fg.r, suggestionFg().r);
    try testz.expectEqual(hinted_slash.fg.g, suggestionFg().g);
    try testz.expectEqual(hinted_slash.fg.b, suggestionFg().b);

    const cur = try reporter.getCursor(.{});
    try testz.expectEqual(cur.row, @as(usize, 0));
    try testz.expectEqual(cur.col, text_col + 5);

    try reporter.reportKey(.left, true);
    try reporter.reportKey(.left, false);
    try waitForCursorCol(&reporter, text_col + 4);

    var left_snapshot = try reporter.getCells(.{});
    defer left_snapshot.deinit();
    const left_c = left_snapshot.cellAt(0, text_col + 5);
    const left_slash = left_snapshot.cellAt(0, text_col + 6);
    try testz.expectEqualStr("c", left_c.grapheme);
    try testz.expectEqualStr("/", left_slash.grapheme);
    try testz.expectEqual(left_c.fg.r, suggestionFg().r);
    try testz.expectEqual(left_slash.fg.r, suggestionFg().r);

    try reporter.reportKey(.right, true);
    try reporter.reportKey(.right, false);
    try waitForCursorCol(&reporter, text_col + 5);

    var right_snapshot = try reporter.getCells(.{});
    defer right_snapshot.deinit();
    const right_c = right_snapshot.cellAt(0, text_col + 5);
    const right_slash = right_snapshot.cellAt(0, text_col + 6);
    try testz.expectEqualStr("c", right_c.grapheme);
    try testz.expectEqualStr("/", right_slash.grapheme);
    try testz.expectEqual(right_c.fg.r, suggestionFg().r);
    try testz.expectEqual(right_slash.fg.r, suggestionFg().r);

    try reporter.reportKey(.right, true);
    try reporter.reportKey(.right, false);
    try waitForCursorCol(&reporter, text_col + 7);

    var accepted = try reporter.getCells(.{});
    defer accepted.deinit();
    try testz.expectEqualStr("c", accepted.cellAt(0, text_col + 5).grapheme);
    try testz.expectEqualStr("/", accepted.cellAt(0, text_col + 6).grapheme);
}

/// "cd d" + Tab matches four repo-root directories (debug, demo, docker,
/// docs) sharing no more than the typed "d" -- the tie case that now opens
/// the interactive picker instead of bash's flat printed list (see
/// `Prompt.recomputeAndDrawPicker`). Checks the picker actually draws
/// (marker + dimmed name on row 1, right below the input line), that Down
/// moves the marker to row 2, and that Enter completes the word with the
/// row-2 candidate ("demo/") rather than the first -- proving selection,
/// not just the picker's existence, drives what gets inserted.
pub fn shellTabOpensPickerAndDownSelectsSecondCandidateTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var threaded: std.Io.Threaded = .init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-shell-picker-e2e-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);
    const serve = try helpers.ServeLoop.start(&srv, alloc);
    defer serve.stop();

    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try std.process.currentPath(io, &cwd_buf);
    const shell_path = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/gw-shell", .{cwd_buf[0..cwd_len]});
    defer alloc.free(shell_path);

    var shell_env = std.process.Environ.Map.init(alloc);
    defer shell_env.deinit();
    try helpers.putSessionEnv(&shell_env, socket_path);
    try sandboxShellConfig(&shell_env, alloc);

    var shell_child = try spawnChecked(io, .{
        .argv = &.{shell_path},
        .environ_map = &shell_env,
    });
    defer shell_child.kill(io);

    var reporter = try helpers.connectReporter(io, alloc, socket_path);
    defer reporter.deinit();

    const arrow_col = cwd_len + 1;
    const text_col = cwd_len + 3;

    try waitForCell(&reporter, 0, arrow_col, ">");
    try typeText(&reporter, "cd d");
    try waitForCell(&reporter, 0, text_col + 3, "d");

    try reporter.reportKey(.tab, true);
    try reporter.reportKey(.tab, false);

    // Sorted candidates: debug, demo, docker, docs -- row 1 (right below
    // the input line) is "debug", the initial selection.
    try waitForCell(&reporter, 1, 0, ">");
    var opened = try reporter.getCells(.{});
    defer opened.deinit();
    try testz.expectEqualStr(">", opened.cellAt(1, 0).grapheme);
    try testz.expectEqualStr("d", opened.cellAt(1, 2).grapheme);
    try testz.expectEqualStr("e", opened.cellAt(1, 3).grapheme);
    try testz.expectEqualStr("b", opened.cellAt(1, 4).grapheme);
    // Row 2 ("demo") isn't selected yet, so it's dimmed like the ghost hint.
    const demo_row = opened.cellAt(2, 2);
    try testz.expectEqualStr("d", demo_row.grapheme);
    try testz.expectEqual(demo_row.fg.r, suggestionFg().r);
    try testz.expectEqual(demo_row.fg.g, suggestionFg().g);
    try testz.expectEqual(demo_row.fg.b, suggestionFg().b);

    try reporter.reportKey(.down, true);
    try reporter.reportKey(.down, false);
    try waitForCell(&reporter, 2, 0, ">");

    var moved = try reporter.getCells(.{});
    defer moved.deinit();
    try testz.expectEqualStr(" ", moved.cellAt(1, 0).grapheme); // debug: no longer selected
    try testz.expectEqualStr(">", moved.cellAt(2, 0).grapheme); // demo: now selected

    try reporter.reportKey(.enter, true);
    try reporter.reportKey(.enter, false);

    // "cd d" + "emo/" -> "cd demo/"; also proves the picker's rows were
    // cleared (Enter doesn't submit the line -- see `acceptCompletionPicker`).
    try waitForCell(&reporter, 0, text_col + 7, "/");
    var accepted = try reporter.getCells(.{});
    defer accepted.deinit();
    try testz.expectEqualStr("e", accepted.cellAt(0, text_col + 4).grapheme);
    try testz.expectEqualStr("m", accepted.cellAt(0, text_col + 5).grapheme);
    try testz.expectEqualStr("o", accepted.cellAt(0, text_col + 6).grapheme);
    try testz.expectEqualStr("/", accepted.cellAt(0, text_col + 7).grapheme);
    // The picker's row was `clear`ed, not filled with space glyphs (that's
    // `appendInputLine`'s box repaint, a different path) -- a cleared cell
    // reports an empty grapheme.
    try testz.expectEqualStr("", accepted.cellAt(1, 0).grapheme);
}

/// Ctrl+Backspace / Ctrl+Delete delete a whole word, using the same
/// class-based span Ctrl+Left/Right jump over (see `Prompt.wordLeft`/
/// `wordRight` and `deleteWordBackward`/`deleteWordForward`), not bash's
/// whitespace-only `unix-word-rubout`.
pub fn shellCtrlBackspaceAndDeleteRemoveWholeWordsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var threaded: std.Io.Threaded = .init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    // Wide enough that the cwd prompt plus "echo foo bar" stays on one
    // unscrolled line from a long checkout path (a worktree under
    // .claude/worktrees/). At 80 columns it overflowed there, the input
    // scrolled to keep the cursor in view, and "ec" went off the left.
    var ctx = try glyphwire.Context.init(alloc, 200, 24, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-shell-wordkill-e2e-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);
    const serve = try helpers.ServeLoop.start(&srv, alloc);
    defer serve.stop();

    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try std.process.currentPath(io, &cwd_buf);
    const shell_path = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/gw-shell", .{cwd_buf[0..cwd_len]});
    defer alloc.free(shell_path);

    var shell_env = std.process.Environ.Map.init(alloc);
    defer shell_env.deinit();
    try helpers.putSessionEnv(&shell_env, socket_path);
    try sandboxShellConfig(&shell_env, alloc);

    var shell_child = try spawnChecked(io, .{
        .argv = &.{shell_path},
        .environ_map = &shell_env,
    });
    defer shell_child.kill(io);

    var reporter = try helpers.connectReporter(io, alloc, socket_path);
    defer reporter.deinit();

    const arrow_col = cwd_len + 1;
    const text_col = cwd_len + 3;

    try waitForCell(&reporter, 0, arrow_col, ">");
    try typeText(&reporter, "echo foo bar");
    try waitForCell(&reporter, 0, text_col + 11, "r");

    try reporter.reportKey(.left_control, true);
    try reporter.reportKey(.backspace, true);
    try reporter.reportKey(.backspace, false);
    try reporter.reportKey(.left_control, false);

    // "echo foo bar" -> "echo foo " (the trailing space Ctrl+Left would
    // have stopped just past is kept; only "bar" itself is deleted).
    try waitForCursorCol(&reporter, text_col + 9);
    var after_backspace = try reporter.getCells(.{});
    defer after_backspace.deinit();
    try testz.expectEqualStr(" ", after_backspace.cellAt(0, text_col + 8).grapheme);
    try testz.expectEqualStr(" ", after_backspace.cellAt(0, text_col + 9).grapheme);

    try reporter.reportKey(.home, true);
    try reporter.reportKey(.home, false);
    try waitForCursorCol(&reporter, text_col);

    try reporter.reportKey(.left_control, true);
    try reporter.reportKey(.delete, true);
    try reporter.reportKey(.delete, false);
    try reporter.reportKey(.left_control, false);

    // "echo foo " -> " foo " ("echo" deleted, cursor stays at column 0).
    try waitForCell(&reporter, 0, text_col, " ");
    var after_delete = try reporter.getCells(.{});
    defer after_delete.deinit();
    try testz.expectEqualStr(" ", after_delete.cellAt(0, text_col).grapheme);
    try testz.expectEqualStr("f", after_delete.cellAt(0, text_col + 1).grapheme);
    try testz.expectEqualStr("o", after_delete.cellAt(0, text_col + 2).grapheme);
    try testz.expectEqualStr("o", after_delete.cellAt(0, text_col + 3).grapheme);
    try testz.expectEqualStr(" ", after_delete.cellAt(0, text_col + 4).grapheme);
    const cur = try reporter.getCursor(.{});
    try testz.expectEqual(cur.col, text_col);
}

/// Ctrl+R end to end, shell side: Ctrl+R spawns whatever `gw-hist` is
/// first on `PATH`, and a line that program writes to
/// `$GLYPHWIRE_RESULT_FD` becomes the prompt's line --
/// `Prompt.historySearch` / `Prompt.runCommand` /
/// `Prompt.takePendingResultLine` in one pass.
///
/// The `gw-hist` here is a two-line `sh` stand-in, not the real binary.
/// The real one opens its own context and reads keys from an
/// `InputListener` attached to it, and this file's bare `Server` over one
/// `Context` has no session to route input to that context -- so it sat
/// waiting for keys that never came, and the test timed out on every run.
/// The stand-in keeps what this test is actually about (the shell's
/// spawn -> result pipe -> `setLine` path) and drops the part that needs
/// a whole session to drive; `gw-hist`'s own filtering is covered by
/// unit tests of `applib.fuzzy`.
pub fn shellCtrlRLoadsResultFdLineIntoPromptTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var threaded: std.Io.Threaded = .init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    // Wider than the usual 80 columns these tests use: the prompt is the
    // repo's absolute path, and once the picked line is loaded after it
    // the row has to still fit or the line editor scrolls it sideways and
    // the assertions below read the wrong cells. Checked out somewhere
    // deep (a worktree under `.claude/worktrees/`), 80 isn't enough.
    var ctx = try glyphwire.Context.init(alloc, 240, 24, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-shell-ctrlr-e2e-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);
    const serve = try helpers.ServeLoop.start(&srv, alloc);
    defer serve.stop();

    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try std.process.currentPath(io, &cwd_buf);
    const shell_path = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/gw-shell", .{cwd_buf[0..cwd_len]});
    defer alloc.free(shell_path);

    // The stand-in `gw-hist`. `/dev/fd/N` rather than `>&N`: POSIX `sh`
    // (dash) only accepts a single-digit fd in a redirect, and the result
    // pipe's number isn't guaranteed to be one. No trailing newline, same
    // as the real `gw-hist` writes.
    const fake_bin = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-e2e-ctrlr-bin-{d}", .{std.Thread.getCurrentId()});
    defer alloc.free(fake_bin);
    defer std.Io.Dir.cwd().deleteTree(io, fake_bin) catch {};
    try std.Io.Dir.cwd().createDirPath(io, fake_bin);
    const fake_hist = try std.fs.path.join(alloc, &.{ fake_bin, "gw-hist" });
    defer alloc.free(fake_hist);
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = fake_hist,
        .data = "#!/bin/sh\nprintf 'echo ctrlr-e2e-marker' > \"/dev/fd/$GLYPHWIRE_RESULT_FD\"\n",
        .flags = .{ .permissions = .executable_file },
    });

    var shell_env = std.process.Environ.Map.init(alloc);
    defer shell_env.deinit();
    try helpers.putSessionEnv(&shell_env, socket_path);
    try sandboxShellConfig(&shell_env, alloc);
    // `runCommand` resolves `gw-hist` via `execvp`'s `PATH` search, same
    // as any other bare command name (see shell/main.zig's top doc
    // comment), so the stand-in only has to come first. The shell
    // prepends its own bin dir at startup (`prependZigOutBinToPath`),
    // which would put the real `gw-hist` back in front -- pointing
    // `GLYPHWIRE_BIN_DIR` at the stand-in's directory makes that prepend
    // name it instead.
    try shell_env.put("GLYPHWIRE_BIN_DIR", fake_bin);
    const path_env = if (std.c.getenv("PATH")) |p| std.mem.sliceTo(p, 0) else "";
    const new_path = try std.fmt.allocPrint(alloc, "{s}:{s}/zig-out/bin:{s}", .{ fake_bin, cwd_buf[0..cwd_len], path_env });
    defer alloc.free(new_path);
    try shell_env.put("PATH", new_path);

    var shell_child = try spawnChecked(io, .{
        .argv = &.{shell_path},
        .environ_map = &shell_env,
    });
    defer shell_child.kill(io);

    var reporter = try helpers.connectReporter(io, alloc, socket_path);
    defer reporter.deinit();

    const arrow_col = cwd_len + 1;
    const text_col = cwd_len + 3;
    try waitForCell(&reporter, 0, arrow_col, ">");

    try reporter.reportKey(.left_control, true);
    try reporter.reportKey(.r, true);
    try reporter.reportKey(.r, false);
    try reporter.reportKey(.left_control, false);

    // Back on the same prompt row (nothing ran to advance it) -- now
    // loaded with the picked line instead of an empty one. Checked at
    // the line's *end* so the wait can't pass on a half-drawn line.
    const line = "echo ctrlr-e2e-marker";
    try waitForCell(&reporter, 0, text_col + line.len - 1, "r");
    var snapshot = try reporter.getCells(.{});
    defer snapshot.deinit();
    for (line, 0..) |ch, i| {
        try testz.expectEqualStr(&.{ch}, snapshot.cellAt(0, text_col + i).grapheme);
    }
    const cur = try reporter.getCursor(.{});
    try testz.expectEqual(cur.col, text_col + line.len);
}

/// The seeding half of Ctrl+R: whatever is already typed at the prompt
/// is handed to `gw-hist` as its *one* argument, so the search opens
/// filtered on it instead of discarding it (`Prompt.historySearch` ->
/// `runCommandOpts` -> `gw-hist`'s `seedQuery`).
///
/// Same `sh` stand-in trick as `shellCtrlRLoadsResultFdLineIntoPromptTest`
/// above, and for the same reason -- see its doc comment. Here the
/// stand-in echoes its `"$1"` straight back down the result pipe, so what
/// lands on the prompt line *is* the argv the shell built. The typed line
/// has a space in it deliberately: it has to arrive as one argument, not
/// word-split into two, or `"$1"` would come back as just `git`.
pub fn shellCtrlRSeedsGwHistWithTypedLineTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var threaded: std.Io.Threaded = .init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    // Wide for the same reason the sibling test is: prompt path plus the
    // loaded line has to fit on one row. See its comment.
    var ctx = try glyphwire.Context.init(alloc, 240, 24, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-shell-ctrlr-seed-e2e-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);
    const serve = try helpers.ServeLoop.start(&srv, alloc);
    defer serve.stop();

    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try std.process.currentPath(io, &cwd_buf);
    const shell_path = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/gw-shell", .{cwd_buf[0..cwd_len]});
    defer alloc.free(shell_path);

    const fake_bin = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-e2e-ctrlr-seed-bin-{d}", .{std.Thread.getCurrentId()});
    defer alloc.free(fake_bin);
    defer std.Io.Dir.cwd().deleteTree(io, fake_bin) catch {};
    try std.Io.Dir.cwd().createDirPath(io, fake_bin);
    const fake_hist = try std.fs.path.join(alloc, &.{ fake_bin, "gw-hist" });
    defer alloc.free(fake_hist);
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = fake_hist,
        .data = "#!/bin/sh\nprintf 'echo seed=[%s]' \"$1\" > \"/dev/fd/$GLYPHWIRE_RESULT_FD\"\n",
        .flags = .{ .permissions = .executable_file },
    });

    var shell_env = std.process.Environ.Map.init(alloc);
    defer shell_env.deinit();
    try helpers.putSessionEnv(&shell_env, socket_path);
    try sandboxShellConfig(&shell_env, alloc);
    try shell_env.put("GLYPHWIRE_BIN_DIR", fake_bin);
    const path_env = if (std.c.getenv("PATH")) |p| std.mem.sliceTo(p, 0) else "";
    const new_path = try std.fmt.allocPrint(alloc, "{s}:{s}/zig-out/bin:{s}", .{ fake_bin, cwd_buf[0..cwd_len], path_env });
    defer alloc.free(new_path);
    try shell_env.put("PATH", new_path);

    var shell_child = try spawnChecked(io, .{
        .argv = &.{shell_path},
        .environ_map = &shell_env,
    });
    defer shell_child.kill(io);

    var reporter = try helpers.connectReporter(io, alloc, socket_path);
    defer reporter.deinit();

    const arrow_col = cwd_len + 1;
    const text_col = cwd_len + 3;
    try waitForCell(&reporter, 0, arrow_col, ">");

    try typeText(&reporter, "git com");
    // The last character of what was typed, so Ctrl+R can't race ahead of
    // the line the shell is supposed to pass on.
    try waitForCell(&reporter, 0, text_col + "git com".len - 1, "m");

    try reporter.reportKey(.left_control, true);
    try reporter.reportKey(.r, true);
    try reporter.reportKey(.r, false);
    try reporter.reportKey(.left_control, false);

    const line = "echo seed=[git com]";
    try waitForCell(&reporter, 0, text_col + line.len - 1, "]");
    var snapshot = try reporter.getCells(.{});
    defer snapshot.deinit();
    for (line, 0..) |ch, i| {
        try testz.expectEqualStr(&.{ch}, snapshot.cellAt(0, text_col + i).grapheme);
    }
}

/// Drives the real glyphwire-shell binary through a `*` glob expansion:
/// types `echo *.zon` at the prompt and presses Enter. The shell's cwd
/// (this repo's root, same assumption the other shell e2e tests make)
/// contains exactly one `*.zon` file, `build.zig.zon`, so the expanded
/// argv is `echo build.zig.zon` and that filename is what lands on the
/// grid as the command's captured stdout. Proves the whole path:
/// `dispatchLine` -> `expandGlobs` -> directory scan -> spawn with the
/// substituted argument.
pub fn shellExpandsStarGlobInCommandArgsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var threaded: std.Io.Threaded = .init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-shell-glob-e2e-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    // One accept loop, not a fixed count of joined workers -- see
    // shellPromptEchoesTypedInputTest for why the count is a hang footgun.
    const serve = try helpers.ServeLoop.start(&srv, alloc);
    defer serve.stop();

    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try std.process.currentPath(io, &cwd_buf);
    const shell_path = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/gw-shell", .{cwd_buf[0..cwd_len]});
    defer alloc.free(shell_path);

    var shell_env = std.process.Environ.Map.init(alloc);
    defer shell_env.deinit();
    try helpers.putSessionEnv(&shell_env, socket_path);
    try sandboxShellConfig(&shell_env, alloc);
    // `echo` lives on the system PATH, not under zig-out/bin -- forward
    // it explicitly, same as shellCapturesPlainCommandStdoutTest.
    const path_env = if (std.c.getenv("PATH")) |p| std.mem.sliceTo(p, 0) else "";
    const new_path = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin:{s}", .{ cwd_buf[0..cwd_len], path_env });
    defer alloc.free(new_path);
    try shell_env.put("PATH", new_path);

    var shell_child = try spawnChecked(io, .{
        .argv = &.{shell_path},
        .environ_map = &shell_env,
    });
    defer shell_child.kill(io);

    var reporter = try helpers.connectReporter(io, alloc, socket_path);
    defer reporter.deinit();

    const arrow_col = cwd_len + 1;
    try waitForCell(&reporter, 0, arrow_col, ">");

    try typeText(&reporter, "echo *.zon");
    try reporter.reportKey(.enter, true);
    try reporter.reportKey(.enter, false);

    // Expanded stdout is "build.zig.zon\n" on row 1 from col 0. The final
    // "n" landing proves the whole expanded name made it across.
    try waitForCell(&reporter, 1, 12, "n");

    var snapshot = try reporter.getCells(.{});
    defer snapshot.deinit();
    for ("build.zig.zon", 0..) |expected_ch, i| {
        var expected_buf: [1]u8 = .{expected_ch};
        try testz.expectEqualStr(&expected_buf, snapshot.cellAt(1, i).grapheme);
    }
}

/// Types `text` at the shell prompt the way the host does: one `text`
/// notification carrying the already-layout-resolved characters. The
/// shell's prompt loop inserts from the `text` stream, so this is all it
/// takes -- no per-key `charFromKeyName` reverse table any more. Navigation
/// keys (Enter, Tab, arrows, Backspace) are still sent via `reportKey` by
/// the callers.
fn typeText(reporter: *glyphwire.Client, text: []const u8) !void {
    try reporter.reportText(text);
}

/// Proves `Prompt.runCommand` captures a plain (non-glyphwire-aware)
/// command's real stdout and mirrors it onto the grid via `write_text`,
/// the default behavior `pumpChildOutput` gives any spawned command that
/// never connects (`Client.connect` is what writes
/// `glyphwire.handshake_marker`) -- see shell/main.zig's top doc comment.
/// `/usr/bin/echo` is about as plain as a program gets: it
/// never touches `GLYPHWIRE_SOCK`, so this only passes if the shell
/// itself is putting its stdout on the grid, not `echo` doing it.
/// `shellExpandsTildeInCommandArgsTest`/`lsClientWritesEntriesOverRealSocketTest`
/// cover the opposite case (a real `glyphwire-ls` handshaking and drawing
/// structured output itself, not raw stdout bytes) implicitly, by still
/// passing under this same capture path.
pub fn shellCapturesPlainCommandStdoutTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var threaded: std.Io.Threaded = .init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-echo-e2e-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    // One accept loop, not a fixed worker count -- see
    // shellPromptEchoesTypedInputTest. (`echo` itself never connects; the
    // live connections are the shell's Client + InputListener and this
    // test's reporter.)
    const serve = try helpers.ServeLoop.start(&srv, alloc);
    defer serve.stop();

    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try std.process.currentPath(io, &cwd_buf);
    const shell_path = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/gw-shell", .{cwd_buf[0..cwd_len]});
    defer alloc.free(shell_path);

    var shell_env = std.process.Environ.Map.init(alloc);
    defer shell_env.deinit();
    try helpers.putSessionEnv(&shell_env, socket_path);
    try sandboxShellConfig(&shell_env, alloc);
    // `/usr/bin/echo` isn't under `zig-out/bin`, so the real inherited
    // PATH has to be forwarded explicitly -- an explicit `environ_map`
    // replaces the child's whole environment rather than layering on top
    // of it, same reasoning as shellExpandsTildeInCommandArgsTest.
    const path_env = if (std.c.getenv("PATH")) |p| std.mem.sliceTo(p, 0) else "";
    const new_path = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin:{s}", .{ cwd_buf[0..cwd_len], path_env });
    defer alloc.free(new_path);
    try shell_env.put("PATH", new_path);

    var shell_child = try spawnChecked(io, .{
        .argv = &.{shell_path},
        .environ_map = &shell_env,
    });
    defer shell_child.kill(io);

    var reporter = try helpers.connectReporter(io, alloc, socket_path);
    defer reporter.deinit();

    const arrow_col = cwd_len + 1;
    try waitForCell(&reporter, 0, arrow_col, ">");

    try typeText(&reporter, "echo hello");
    try reporter.reportKey(.enter, true);
    try reporter.reportKey(.enter, false);

    // "echo hello"'s stdout ("hello\n") lands on row 1 starting at col 0,
    // same placement `runCommand`'s "command not found" report uses for
    // an unrecognized command -- both are written before any prompt
    // prefix. The whole chunk (trailing "\n" included) goes across as one
    // `write_text`; `Layer.writeText`'s own C0 handling turns the "\n"
    // into the row advance. Waiting for the final "o" (rather than the
    // first "h") proves the whole word made it across, not just that
    // capture started.
    try waitForCell(&reporter, 1, 4, "o");

    var snapshot = try reporter.getCells(.{});
    defer snapshot.deinit();
    for ("hello", 0..) |expected_ch, i| {
        var expected_buf: [1]u8 = .{expected_ch};
        try testz.expectEqualStr(&expected_buf, snapshot.cellAt(1, i).grapheme);
    }

    // The next prompt lands two rows below the captured line: the
    // trailing newline `Layer.writeText` advanced past while mirroring the
    // output left the cursor at column 0 of row 2, which
    // `promptrow.afterCommand` keeps as the blank gap before the prompt on
    // row 3. Proves the shell picked its cursor back up correctly after a
    // captured command ran, not just that the capture itself worked.
    try waitForCell(&reporter, 3, arrow_col, ">");
}

/// A two-stage pipeline: `echo hello | tr a-z A-Z`. Only the last stage's
/// stdout ("HELLO\n") is mirrored onto the grid, at row 1 -- proving the
/// pipe executor wired `echo`'s stdout into `tr`'s stdin and drained the
/// tail of the pipeline back to the shell. (See `Prompt.spawnAndPump`.)
pub fn shellRunsATwoStagePipelineTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var threaded: std.Io.Threaded = .init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-pipe-e2e-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    // One accept loop, not a fixed count of joined workers -- see
    // shellPromptEchoesTypedInputTest for why the count is a hang footgun.
    const serve = try helpers.ServeLoop.start(&srv, alloc);
    defer serve.stop();

    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try std.process.currentPath(io, &cwd_buf);
    const shell_path = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/gw-shell", .{cwd_buf[0..cwd_len]});
    defer alloc.free(shell_path);

    var shell_env = std.process.Environ.Map.init(alloc);
    defer shell_env.deinit();
    try helpers.putSessionEnv(&shell_env, socket_path);
    try sandboxShellConfig(&shell_env, alloc);
    const path_env = if (std.c.getenv("PATH")) |p| std.mem.sliceTo(p, 0) else "";
    const new_path = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin:{s}", .{ cwd_buf[0..cwd_len], path_env });
    defer alloc.free(new_path);
    try shell_env.put("PATH", new_path);

    var shell_child = try spawnChecked(io, .{
        .argv = &.{shell_path},
        .environ_map = &shell_env,
    });
    defer shell_child.kill(io);

    var reporter = try helpers.connectReporter(io, alloc, socket_path);
    defer reporter.deinit();

    const arrow_col = cwd_len + 1;
    try waitForCell(&reporter, 0, arrow_col, ">");

    const cmd = "echo hello | tr a-z A-Z";
    const out_row = 1 + wrapRows(arrow_col, cmd);
    try typeText(&reporter, cmd);
    try reporter.reportKey(.enter, true);
    try reporter.reportKey(.enter, false);

    // Wait for the last "O" of "HELLO" so the whole word is proven across.
    try waitForCell(&reporter, out_row, 4, "O");

    var snapshot = try reporter.getCells(.{});
    defer snapshot.deinit();
    for ("HELLO", 0..) |expected_ch, i| {
        var expected_buf: [1]u8 = .{expected_ch};
        try testz.expectEqualStr(&expected_buf, snapshot.cellAt(out_row, i).grapheme);
    }
}

/// `echo saved-line > FILE` -- the pipe executor opens the redirect
/// target and wires it onto the child's fd 1, so nothing reaches the grid
/// and the file holds the output. (See `Prompt.resolveRedir` /
/// `pipeexec.applyRedir`.)
pub fn shellRedirectsStdoutToAFileTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var threaded: std.Io.Threaded = .init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-redir-e2e-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    const out_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-redir-e2e-out-{d}.txt", .{std.Thread.getCurrentId()});
    defer alloc.free(out_path);
    std.Io.Dir.deleteFileAbsolute(io, out_path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, out_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    // One accept loop, not a fixed count of joined workers -- see
    // shellPromptEchoesTypedInputTest for why the count is a hang footgun.
    const serve = try helpers.ServeLoop.start(&srv, alloc);
    defer serve.stop();

    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try std.process.currentPath(io, &cwd_buf);
    const shell_path = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/gw-shell", .{cwd_buf[0..cwd_len]});
    defer alloc.free(shell_path);

    var shell_env = std.process.Environ.Map.init(alloc);
    defer shell_env.deinit();
    try helpers.putSessionEnv(&shell_env, socket_path);
    try sandboxShellConfig(&shell_env, alloc);
    const path_env = if (std.c.getenv("PATH")) |p| std.mem.sliceTo(p, 0) else "";
    const new_path = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin:{s}", .{ cwd_buf[0..cwd_len], path_env });
    defer alloc.free(new_path);
    try shell_env.put("PATH", new_path);

    var shell_child = try spawnChecked(io, .{
        .argv = &.{shell_path},
        .environ_map = &shell_env,
    });
    defer shell_child.kill(io);

    var reporter = try helpers.connectReporter(io, alloc, socket_path);
    defer reporter.deinit();

    const arrow_col = cwd_len + 1;
    try waitForCell(&reporter, 0, arrow_col, ">");

    const line = try std.fmt.allocPrint(alloc, "echo saved-line > {s}", .{out_path});
    defer alloc.free(line);
    try typeText(&reporter, line);
    try reporter.reportKey(.enter, true);
    try reporter.reportKey(.enter, false);

    // Poll for the file: the redirect means no grid output to wait on.
    var attempts: usize = 0;
    const contents = while (attempts < 500) : (attempts += 1) {
        if (std.Io.Dir.cwd().readFileAlloc(io, out_path, alloc, .limited(4096))) |bytes| {
            if (bytes.len > 0) break bytes;
            alloc.free(bytes);
        } else |_| {}
        std.Io.sleep(io, .fromMilliseconds(10), .awake) catch {};
    } else return error.TimedOutWaitingForRedirectFile;
    defer alloc.free(contents);

    try testz.expectEqualStr("saved-line\n", contents);
}

/// After a command whose output scrolls the layer, the next powerline
/// prompt must settle on a real grid row and stay there -- not keep
/// creeping down one row per idle tick. `writePowerlinePrefix` used to
/// record its pre-scroll target row (`start.row + prompt_lines - 1`) as
/// `line_start_row`; when the input row landed past the bottom the layer
/// scrolled but `line_start_row` stayed one past the last valid row, so
/// every `renderInputLine` / idle `drawRightChain` re-`setCursor`'d off
/// the bottom and scrolled again.
pub fn shellPowerlinePromptStableAfterOutputScrollTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var threaded: std.Io.Threaded = .init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-plscroll-e2e-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);
    // One accept loop, not a fixed count of joined workers -- see
    // shellPromptEchoesTypedInputTest for why the count is a hang footgun.
    const serve = try helpers.ServeLoop.start(&srv, alloc);
    defer serve.stop();

    // Config: a 2-line powerline prompt with a right chain (so the idle
    // refresh path is active), plus a 40-line file to `cat`.
    const cfg_dir = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-plscroll-cfg-{d}", .{std.Thread.getCurrentId()});
    defer alloc.free(cfg_dir);
    try std.Io.Dir.cwd().createDirPath(io, cfg_dir);
    defer std.Io.Dir.cwd().deleteTree(io, cfg_dir) catch {};
    const conf_path = try std.fs.path.join(alloc, &.{ cfg_dir, "shell.conf.lua" });
    defer alloc.free(conf_path);
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = conf_path,
        .data =
        \\prompt {
        \\  left_segments = { { " L ", fg = "#fff", bg = "#3a3a3a" } },
        \\  right_segments = { { " R ", fg = "#fff", bg = "#5f87af" } },
        \\  lines = 2, input = "> ",
        \\}
        ,
    });
    var lines40: [400]u8 = undefined;
    var w: usize = 0;
    var n: usize = 0;
    while (n < 40) : (n += 1) {
        lines40[w] = 'x';
        lines40[w + 1] = '\n';
        w += 2;
    }
    const file_path = try std.fs.path.join(alloc, &.{ cfg_dir, "big.txt" });
    defer alloc.free(file_path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = file_path, .data = lines40[0..w] });

    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try std.process.currentPath(io, &cwd_buf);
    const shell_path = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/gw-shell", .{cwd_buf[0..cwd_len]});
    defer alloc.free(shell_path);

    var shell_env = std.process.Environ.Map.init(alloc);
    defer shell_env.deinit();
    try helpers.putSessionEnv(&shell_env, socket_path);
    try shell_env.put("GLYPHWIRE_NO_HISTORY", "1");
    try shell_env.put("GLYPHWIRE_CONFIG_DIR", cfg_dir);
    const path_env = if (std.c.getenv("PATH")) |p| std.mem.sliceTo(p, 0) else "";
    const new_path = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin:{s}", .{ cwd_buf[0..cwd_len], path_env });
    defer alloc.free(new_path);
    try shell_env.put("PATH", new_path);

    var shell_child = try spawnChecked(io, .{ .argv = &.{shell_path}, .environ_map = &shell_env });
    defer shell_child.kill(io);

    var reporter = try helpers.connectReporter(io, alloc, socket_path);
    defer reporter.deinit();

    // First prompt: the "> " input row of the 2-line prompt is row 1.
    try waitForCell(&reporter, 1, 0, ">");

    var cmd_buf: [256]u8 = undefined;
    try typeText(&reporter, try std.fmt.bufPrint(&cmd_buf, "cat {s}", .{file_path}));
    try reporter.reportKey(.enter, true);
    try reporter.reportKey(.enter, false);

    // Give `cat` time to run and the next prompt to be drawn. 40 lines of
    // output through a 24-row grid pushes the new prompt to the bottom.
    std.Io.sleep(io, .fromMilliseconds(700), .awake) catch {};

    // The new prompt's input row: a ">" at col 0 that the cursor sits just
    // after (col 2). The old prompt (row 1) has long since scrolled off.
    // Require the same row twice, ~120ms apart, so a mid-scroll snapshot
    // doesn't get mistaken for "settled".
    var settled_row: usize = 0;
    var attempts: usize = 0;
    while (attempts < 200) : (attempts += 1) {
        const r1 = promptInputRow(&reporter) catch null;
        std.Io.sleep(reporter.io, .fromMilliseconds(120), .awake) catch {};
        const r2 = promptInputRow(&reporter) catch null;
        if (r1 != null and r2 != null and r1.? == r2.?) {
            settled_row = r1.?;
            break;
        }
    }
    try testz.expectTrue(settled_row > 1 and settled_row < 24);

    // Hold still across several idle ticks (500ms each). A stuck prompt
    // creeps down one row per tick; a fixed one doesn't move.
    std.Io.sleep(io, .fromMilliseconds(1700), .awake) catch {};
    const after = try promptInputRow(&reporter);
    try testz.expectEqual(after, settled_row);
}

/// The row of the 2-line powerline prompt's input line, or an error if
/// the cursor isn't currently on a ">"-at-col-0 input row (mid-redraw).
fn promptInputRow(reporter: *glyphwire.Client) !usize {
    const cur = try reporter.getCursor(.{});
    if (cur.col != 2 or cur.row >= 24) return error.NotOnInputRow;
    var snap = try reporter.getCells(.{});
    defer snap.deinit();
    if (!std.mem.eql(u8, snap.cellAt(cur.row, 0).grapheme, ">")) return error.NotOnInputRow;
    return cur.row;
}

/// Proves `Prompt.runCommand` actually expands a leading `~/` in a
/// command's arguments before spawning, the same way `doCd` already did
/// for `cd`'s target -- see shell/main.zig. Types `ls ~/<marker dir>` at
/// the real interactive prompt (`glyphwire-ls`, itself a real spawned
/// process, writes the result onto the grid) and confirms the marker
/// file inside a real directory under `$HOME` shows up -- proving `~/`
/// resolved to the actual home directory, not a literal `~` that
/// `openDir` would just fail to find.
pub fn shellExpandsTildeInCommandArgsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var threaded: std.Io.Threaded = .init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const home_z = std.c.getenv("HOME") orelse return error.HomeNotSetInTestEnvironment;
    const home = std.mem.sliceTo(home_z, 0);
    const dir_name = try std.fmt.allocPrint(alloc, "glyphwire-tilde-test-{d}", .{std.Thread.getCurrentId()});
    defer alloc.free(dir_name);
    const dir_path = try std.fs.path.join(alloc, &.{ home, dir_name });
    defer alloc.free(dir_path);

    try std.Io.Dir.cwd().createDirPath(io, dir_path);
    defer std.Io.Dir.cwd().deleteTree(io, dir_path) catch {};
    var marker_dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{});
    defer marker_dir.close(io);
    (try marker_dir.createFile(io, "marker.txt", .{})).close(io);

    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-tilde-e2e-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    // serveForever (not a fixed count of acceptOne threads, the pattern
    // the other e2e tests in this file use): this test's own reporter,
    // the shell's Client + InputListener, *and* gw-ls's own Client
    // once the typed command spawns it all need servicing, and getting a
    // fixed accept-thread count wrong is exactly the kind of bug that
    // doesn't fail loudly -- it hangs. An earlier version of this test
    // hand-counted 3, then 4, connections and was wrong both times: ls's
    // connection would succeed at the socket layer (kernel-queued, within
    // the listen backlog) but sit unaccepted forever, so its first
    // request (`get_property` cursor, in `writeGrid`) blocked forever
    // waiting for a response that would never come -- which hung `ls`,
    // which hung `Prompt.runCommand`'s `child.wait()`, which hung the
    // shell. This test's own `waitForCell` still timed out on its own,
    // but `shell_child.kill()` afterward can't un-hang a *grandchild* it
    // doesn't own, so the shell was left orphaned and permanently
    // blocked. `serveForever` (same as `glyphwire-host` itself runs, see
    // host/main.zig's `serveForeverThread`) accepts connections as they
    // arrive instead of needing to know the count in advance.
    const serve = try helpers.ServeLoop.start(&srv, alloc);
    defer serve.stop();

    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try std.process.currentPath(io, &cwd_buf);
    const shell_path = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/gw-shell", .{cwd_buf[0..cwd_len]});
    defer alloc.free(shell_path);

    var shell_env = std.process.Environ.Map.init(alloc);
    defer shell_env.deinit();
    try helpers.putSessionEnv(&shell_env, socket_path);
    try sandboxShellConfig(&shell_env, alloc);
    // Explicit environ_map replaces the child's whole environment (unlike
    // a plain inherited spawn), so HOME has to be threaded through by
    // hand for the shell's own expandTilde to resolve against the same
    // $HOME this test just created the marker directory under.
    try shell_env.put("HOME", home);
    // Same dev-mode PATH convenience shell/main.zig's own
    // prependZigOutBinToPath gives itself, so "gw-ls" (typed below)
    // resolves to the real binary this test just built.
    const path_env = if (std.c.getenv("PATH")) |p| std.mem.sliceTo(p, 0) else "";
    const new_path = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin:{s}", .{ cwd_buf[0..cwd_len], path_env });
    defer alloc.free(new_path);
    try shell_env.put("PATH", new_path);

    var shell_child = try spawnChecked(io, .{
        .argv = &.{shell_path},
        .environ_map = &shell_env,
    });
    defer shell_child.kill(io);

    var reporter = try helpers.connectReporter(io, alloc, socket_path);
    defer reporter.deinit();

    const arrow_col = cwd_len + 1;
    try waitForCell(&reporter, 0, arrow_col, ">");

    var cmd_buf: [128]u8 = undefined;
    const cmd = try std.fmt.bufPrint(&cmd_buf, "gw-ls ~/{s}", .{dir_name});
    const extra = wrapRows(arrow_col, cmd);
    try typeText(&reporter, cmd);
    try reporter.reportKey(.enter, true);
    try reporter.reportKey(.enter, false);

    // If ~/ expanded correctly, gw-ls lists the marker directory
    // and "marker.txt" lands on row 2 starting at ls/main.zig's
    // icon_col_width -- 4 at this ctx's default 12x12 cell metrics, see
    // lsClientWritesEntriesOverRealSocketTest's comment for the formula
    // (row 2, not 1: `writeGrid` leaves a blank leading row). If it didn't
    // (a literal "~" directory that doesn't exist), the listing is empty
    // and the *next prompt* shows up on row 1 instead -- so waiting
    // specifically for "marker.txt"'s first letter here fails (times out)
    // rather than false-passing on an empty listing.
    try waitForCell(&reporter, 2 + extra, 4, "m");

    var snapshot = try reporter.getCells(.{});
    defer snapshot.deinit();
    for ("marker.txt", 0..) |expected_ch, i| {
        var expected_buf: [1]u8 = .{expected_ch};
        try testz.expectEqualStr(&expected_buf, snapshot.cellAt(2 + extra, 4 + i).grapheme);
    }

    // glyphwire-ls handshakes by writing only `handshake_marker` to its
    // stdout and then drawing over its own wire connection -- it never
    // produces more stdout for `pumpChildOutput`'s read loop to wake on,
    // so the marker sits unresolved until EOF. `pumpChildOutput` must
    // recognize it there; otherwise its bytes get mirrored onto the grid
    // as the literal text "glyphwire-handshake-v1". Scan the first few
    // rows to prove none did.
    var row: usize = 0;
    while (row < 4 + extra) : (row += 1) {
        var col: usize = 0;
        var line_buf: [80]u8 = undefined;
        var line_len: usize = 0;
        while (col < 40) : (col += 1) {
            const g = snapshot.cellAt(row, col).grapheme;
            if (g.len == 1 and line_len < line_buf.len) {
                line_buf[line_len] = g[0];
                line_len += 1;
            }
        }
        if (std.mem.indexOf(u8, line_buf[0..line_len], "glyphwire-handshake") != null) {
            return error.HandshakeMarkerLeakedToGrid;
        }
    }
}

/// Polls `get_property(cursor)` until its row matches `want_row` -- the
/// same "poll real state, don't guess timing" philosophy `waitForCell`
/// already uses, needed here because `browseUp`'s effect (moving the
/// server-side cursor) isn't otherwise observable through `get_cells`.
fn waitForCursorRow(client: *glyphwire.Client, want_row: usize) !void {
    var attempts: usize = 0;
    while (attempts < 1000) : (attempts += 1) {
        const cur = try client.getCursor(.{});
        if (cur.row == want_row) return;
        std.Io.sleep(client.io, .fromMilliseconds(10), .awake) catch {};
    }
    return error.TimedOutWaitingForCursorRow;
}

/// Same as `waitForCursorRow`, for the column.
fn waitForCursorCol(client: *glyphwire.Client, want_col: usize) !void {
    var attempts: usize = 0;
    while (attempts < 1000) : (attempts += 1) {
        const cur = try client.getCursor(.{});
        if (cur.col == want_col) return;
        std.Io.sleep(client.io, .fromMilliseconds(10), .awake) catch {};
    }
    return error.TimedOutWaitingForCursorCol;
}

/// End-to-end proof of the browse-mode auto-cd feature (glyphwire-shell's
/// `Prompt.browseUp`/`browseEnter`, driven by Ctrl+Up to break in then
/// Up/Enter): types `ls <dir>` where `<dir>` contains one subdirectory,
/// waits for the listing and the next prompt, presses Ctrl+Up then Up
/// enough times to land the browse
/// cursor back on the subdirectory's row (deterministic here -- a single
/// entry's icon lands at row 2, per `lsClientWritesEntriesOverRealSocketTest`'s
/// row-math comment (`writeGrid` leaves a blank leading row), and the next
/// prompt four rows below that, at row 6, since `writeGrid` leaves the
/// cursor at `entry_row + block_rows` (3 at this test's 12px cells) at
/// column 0 and `promptrow.afterCommand` keeps that row as a blank gap),
/// then presses Enter and confirms the *next* prompt's cwd
/// echo shows the subdirectory -- i.e. a real `cd` actually ran, not just
/// that browsing moved a cursor around.
///
/// Shares `shellExpandsTildeInCommandArgsTest`'s known flakiness under
/// load: it also spawns a real `glyphwire-shell` that spawns a real
/// `glyphwire-ls` grandchild, so `waitForCell`/`waitForCursorRow`/
/// `waitForCursorCol`'s polling budgets can occasionally not be enough --
/// intermittent, not a logic bug (feature confirmed working manually
/// against a real interactive session), but a real one; don't chase it as
/// a regression.
pub fn shellBrowseUpAndEnterAutoCdsIntoDirectoryTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var threaded: std.Io.Threaded = .init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir_name = try std.fmt.allocPrint(alloc, "glyphwire-browse-cd-test-{d}", .{std.Thread.getCurrentId()});
    defer alloc.free(dir_name);
    const dir_path = try std.fs.path.join(alloc, &.{ "/tmp", dir_name });
    defer alloc.free(dir_path);

    try std.Io.Dir.cwd().createDirPath(io, dir_path);
    defer std.Io.Dir.cwd().deleteTree(io, dir_path) catch {};
    var parent_dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{});
    defer parent_dir.close(io);
    try parent_dir.createDir(io, "target", .default_dir);

    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-browse-cd-e2e-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);
    // serveForever, not a fixed accept-thread count -- see
    // shellExpandsTildeInCommandArgsTest's comment on why: this test also
    // spawns gw-ls as a grandchild via the typed command.
    const serve = try helpers.ServeLoop.start(&srv, alloc);
    defer serve.stop();

    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try std.process.currentPath(io, &cwd_buf);
    const shell_path = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/gw-shell", .{cwd_buf[0..cwd_len]});
    defer alloc.free(shell_path);

    var shell_env = std.process.Environ.Map.init(alloc);
    defer shell_env.deinit();
    try helpers.putSessionEnv(&shell_env, socket_path);
    try sandboxShellConfig(&shell_env, alloc);
    const path_env = if (std.c.getenv("PATH")) |p| std.mem.sliceTo(p, 0) else "";
    const new_path = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin:{s}", .{ cwd_buf[0..cwd_len], path_env });
    defer alloc.free(new_path);
    try shell_env.put("PATH", new_path);

    var shell_child = try spawnChecked(io, .{
        .argv = &.{shell_path},
        .environ_map = &shell_env,
    });
    defer shell_child.kill(io);

    var reporter = try helpers.connectReporter(io, alloc, socket_path);
    defer reporter.deinit();

    const arrow_col = cwd_len + 1;
    try waitForCell(&reporter, 0, arrow_col, ">");

    var cmd_buf: [128]u8 = undefined;
    const cmd = try std.fmt.bufPrint(&cmd_buf, "gw-ls {s}", .{dir_path});
    // Everything below is laid out relative to the prompt; a long
    // checkout path wraps the echoed command and moves it all down.
    const extra = wrapRows(arrow_col, cmd);
    try typeText(&reporter, cmd);
    try reporter.reportKey(.enter, true);
    try reporter.reportKey(.enter, false);

    // "target"'s row/col per lsClientWritesEntriesOverRealSocketTest's
    // formula (default 12x12 cell metrics, one entry -> row 2 after
    // `writeGrid`'s blank leading row, name at icon_col_width == 4).
    try waitForCell(&reporter, 2 + extra, 4, "t");
    // The next prompt: entry_row (2) + 3 (writeGrid's post-entry advance,
    // block_rows at 12px cells) == row 5, left blank by
    // `promptrow.afterCommand`, so the prompt is on row 6. Same cwd
    // (nothing's cd'd yet) so the same arrow_col.
    try waitForCell(&reporter, 6 + extra, arrow_col, ">");

    // Ctrl+Up breaks into scrollback browse mode, a one-row step off the
    // prompt line (row 6 -> row 5). Gate the modifier release on the
    // cursor actually having moved so the shell's key loop sees `up` with
    // ctrl still held (isKeyDown is a level cache, not queue-ordered).
    try reporter.reportKey(.left_control, true);
    try reporter.reportKey(.up, true);
    try reporter.reportKey(.up, false);
    try waitForCursorRow(&reporter, 5 + extra);
    try reporter.reportKey(.left_control, false);

    // Three more plain Up presses walk the browse cursor from row 5 up to
    // the entry's row (2).
    var row_presses: usize = 0;
    while (row_presses < 3) : (row_presses += 1) {
        try reporter.reportKey(.up, true);
        try reporter.reportKey(.up, false);
    }
    try waitForCursorRow(&reporter, 2 + extra);

    // Up only ever changes the browse cursor's *row* -- its column starts
    // (and, until Left/Right move it, stays) wherever the real cursor was
    // on the prompt line, i.e. right after the "{cwd} > " prefix
    // (`cwd_len + 3`: space, '>', space), nowhere near "target"'s tagged
    // cells (icon at col 0, name at icon_col_width == 4). Left has to walk
    // it back over there before Enter means anything.
    const line_start_col = cwd_len + 3;
    const icon_col_width = 4;
    var col_presses: usize = 0;
    while (col_presses < line_start_col - icon_col_width) : (col_presses += 1) {
        try reporter.reportKey(.left, true);
        try reporter.reportKey(.left, false);
    }
    try waitForCursorCol(&reporter, icon_col_width);

    try reporter.reportKey(.enter, true);
    try reporter.reportKey(.enter, false);

    // A real `cd` ran: the next prompt's cwd echo includes "target". Row
    // 8 -- `doCd` writes nothing to the grid on success, so `submitLine`'s
    // post-command `getCursor()` still reads back the row it set for
    // itself before running browseEnter's synthesized "cd ..." line
    // (prompt row 6, + 1 == 7), which `promptrow.afterCommand` keeps as
    // the blank gap before the prompt.
    // The synthesized `cd` line is echoed like a typed one, and a long
    // path wraps it too.
    const cd_line = try std.fmt.allocPrint(alloc, "cd '{s}/target'", .{dir_path});
    defer alloc.free(cd_line);
    const prompt_row = 8 + extra + wrapRows(arrow_col, cd_line);
    var found = false;
    var attempts: usize = 0;
    while (attempts < 1000 and !found) : (attempts += 1) {
        var snapshot = try reporter.getCells(.{});
        defer snapshot.deinit();
        var col: usize = 0;
        while (col + 6 <= snapshot.cols()) : (col += 1) {
            var matched = true;
            for ("target", 0..) |expected_ch, i| {
                if (snapshot.cellAt(prompt_row, col + i).grapheme.len != 1 or snapshot.cellAt(prompt_row, col + i).grapheme[0] != expected_ch) {
                    matched = false;
                    break;
                }
            }
            if (matched) {
                found = true;
                break;
            }
        }
        if (!found) std.Io.sleep(reporter.io, .fromMilliseconds(10), .awake) catch {};
    }
    if (!found) dumpGrid(&reporter, prompt_row, 0, "target");
    try testz.expectTrue(found);
}

/// Same drill as `shellBrowseUpAndEnterAutoCdsIntoDirectoryTest`, but the
/// browsed entry is a *symlink to a directory* rather than a real one --
/// regression coverage for `entryMetadataJson` tagging a resolvable
/// symlink with its target's effective kind (`"directory"`) rather than
/// `"symlink"`, so `shell/openaction.zig`'s built-in `cd {sel}` default
/// fires on activation exactly as it would for a real directory. Reuses
/// the parent test's exact row/column math: the entry is still named
/// "target" (now a symlink, at `dir_path/target -> real_target_dir`, a
/// directory that deliberately lives *outside* `dir_path` so a successful
/// `cd` can only have followed the link, not stumbled onto a same-named
/// real directory) so the icon-column width and name-start column are
/// identical to the real-directory case.
pub fn shellBrowseUpAndEnterAutoCdsIntoSymlinkedDirectoryTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var threaded: std.Io.Threaded = .init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const dir_name = try std.fmt.allocPrint(alloc, "glyphwire-browse-cd-symlink-test-{d}", .{std.Thread.getCurrentId()});
    defer alloc.free(dir_name);
    const dir_path = try std.fs.path.join(alloc, &.{ "/tmp", dir_name });
    defer alloc.free(dir_path);
    const real_target_dir = try std.fmt.allocPrint(alloc, "/tmp/{s}-realtarget", .{dir_name});
    defer alloc.free(real_target_dir);
    const link_path = try std.fs.path.join(alloc, &.{ dir_path, "target" });
    defer alloc.free(link_path);

    try std.Io.Dir.cwd().createDirPath(io, dir_path);
    defer std.Io.Dir.cwd().deleteTree(io, dir_path) catch {};
    try std.Io.Dir.cwd().createDirPath(io, real_target_dir);
    defer std.Io.Dir.cwd().deleteTree(io, real_target_dir) catch {};
    try std.Io.Dir.symLinkAbsolute(io, real_target_dir, link_path, .{});

    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-browse-cd-symlink-e2e-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);
    const serve = try helpers.ServeLoop.start(&srv, alloc);
    defer serve.stop();

    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try std.process.currentPath(io, &cwd_buf);
    const shell_path = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/gw-shell", .{cwd_buf[0..cwd_len]});
    defer alloc.free(shell_path);

    var shell_env = std.process.Environ.Map.init(alloc);
    defer shell_env.deinit();
    try helpers.putSessionEnv(&shell_env, socket_path);
    try sandboxShellConfig(&shell_env, alloc);
    const path_env = if (std.c.getenv("PATH")) |p| std.mem.sliceTo(p, 0) else "";
    const new_path = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin:{s}", .{ cwd_buf[0..cwd_len], path_env });
    defer alloc.free(new_path);
    try shell_env.put("PATH", new_path);

    var shell_child = try spawnChecked(io, .{
        .argv = &.{shell_path},
        .environ_map = &shell_env,
    });
    defer shell_child.kill(io);

    var reporter = try helpers.connectReporter(io, alloc, socket_path);
    defer reporter.deinit();

    const arrow_col = cwd_len + 1;
    try waitForCell(&reporter, 0, arrow_col, ">");

    var cmd_buf: [128]u8 = undefined;
    const cmd = try std.fmt.bufPrint(&cmd_buf, "gw-ls {s}", .{dir_path});
    // Everything below is laid out relative to the prompt; a long
    // checkout path wraps the echoed command and moves it all down.
    const extra = wrapRows(arrow_col, cmd);
    try typeText(&reporter, cmd);
    try reporter.reportKey(.enter, true);
    try reporter.reportKey(.enter, false);

    try waitForCell(&reporter, 2 + extra, 4, "t");
    try waitForCell(&reporter, 6 + extra, arrow_col, ">");

    try reporter.reportKey(.left_control, true);
    try reporter.reportKey(.up, true);
    try reporter.reportKey(.up, false);
    try waitForCursorRow(&reporter, 5 + extra);
    try reporter.reportKey(.left_control, false);

    var row_presses: usize = 0;
    while (row_presses < 3) : (row_presses += 1) {
        try reporter.reportKey(.up, true);
        try reporter.reportKey(.up, false);
    }
    try waitForCursorRow(&reporter, 2 + extra);

    const line_start_col = cwd_len + 3;
    const icon_col_width = 4;
    var col_presses: usize = 0;
    while (col_presses < line_start_col - icon_col_width) : (col_presses += 1) {
        try reporter.reportKey(.left, true);
        try reporter.reportKey(.left, false);
    }
    try waitForCursorCol(&reporter, icon_col_width);

    try reporter.reportKey(.enter, true);
    try reporter.reportKey(.enter, false);

    // Proves the click resolved the symlink to a directory action, not to
    // nothing: the next prompt's cwd echo names the *symlink's* path
    // (`link_path`, matching `Prompt.chdir`'s logical `$PWD` -- see
    // `shellCdDotDotAfterSymlinkStaysPhysicallyInSyncTest`), which only
    // ever appears there if a real `cd` ran.
    try waitForTextInRows(&reporter, alloc, 12 + extra, link_path);
}

/// Polls `get_cells` until some cell in `[0, row_limit)` starts a run of
/// `expected`'s length matching it exactly, scanning the whole row width.
/// Used where the exact column varies (unlike `waitForCell`) -- e.g. a
/// `pwd` result whose column depends on how long the path is.
fn waitForTextInRows(client: *glyphwire.Client, alloc: std.mem.Allocator, row_limit: usize, expected: []const u8) !void {
    var attempts: usize = 0;
    while (attempts < 1000) : (attempts += 1) {
        var snapshot = try client.getCells(.{});
        defer snapshot.deinit();
        var row: usize = 0;
        while (row < row_limit) : (row += 1) {
            var line: std.ArrayList(u8) = .empty;
            defer line.deinit(alloc);
            var col: usize = 0;
            while (col < snapshot.cols()) : (col += 1) {
                const g = snapshot.cellAt(row, col).grapheme;
                if (g.len == 1) try line.append(alloc, g[0]);
            }
            if (std.mem.indexOf(u8, line.items, expected) != null) return;
        }
        std.Io.sleep(client.io, .fromMilliseconds(10), .awake) catch {};
    }
    return error.TimedOutWaitingForText;
}

/// Regression test for the `Prompt.chdir` logical-`$PWD` bug where `cd ..`
/// after entering a symlinked directory left the *real* process cwd out of
/// sync with the displayed `$PWD`: `chdir` used to open the raw typed
/// target (a literal ".."), which the kernel resolves relative to whatever
/// the *physical* cwd already is -- the symlink's target, not the symlink
/// itself -- landing one level up from there instead of one level up from
/// the symlink. The fix chdirs to the same lexically-collapsed logical
/// path `$PWD` is set to, so both stay in agreement. See
/// `shell/logicalpath.zig` and `Prompt.chdir`'s doc comment.
///
/// Layout: `<base>/temp` (a real directory) holds a symlink `link ->
/// <base>/otherreal` (a real directory that is *not* a child of `temp`).
/// `cd <base>/temp`, `cd link`, `cd ..`, then a real `pwd` -- fixed
/// behavior lands back in `<base>/temp` (the symlink's own parent);
/// the pre-fix bug landed in `<base>` (the physical parent of
/// `otherreal`, one level higher and a different directory entirely).
pub fn shellCdDotDotAfterSymlinkStaysPhysicallyInSyncTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var threaded: std.Io.Threaded = .init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const base_name = try std.fmt.allocPrint(alloc, "glyphwire-cdlink-e2e-test-{d}", .{std.Thread.getCurrentId()});
    defer alloc.free(base_name);
    const base = try std.fs.path.join(alloc, &.{ "/tmp", base_name });
    defer alloc.free(base);
    const temp_dir = try std.fs.path.join(alloc, &.{ base, "temp" });
    defer alloc.free(temp_dir);
    const other_dir = try std.fs.path.join(alloc, &.{ base, "otherreal" });
    defer alloc.free(other_dir);
    const link_path = try std.fs.path.join(alloc, &.{ temp_dir, "link" });
    defer alloc.free(link_path);

    try std.Io.Dir.cwd().createDirPath(io, temp_dir);
    defer std.Io.Dir.cwd().deleteTree(io, base) catch {};
    try std.Io.Dir.cwd().createDirPath(io, other_dir);
    try std.Io.Dir.symLinkAbsolute(io, other_dir, link_path, .{});

    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-cdlink-e2e-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);
    const serve = try helpers.ServeLoop.start(&srv, alloc);
    defer serve.stop();

    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try std.process.currentPath(io, &cwd_buf);
    const shell_path = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/gw-shell", .{cwd_buf[0..cwd_len]});
    defer alloc.free(shell_path);

    var shell_env = std.process.Environ.Map.init(alloc);
    defer shell_env.deinit();
    try helpers.putSessionEnv(&shell_env, socket_path);
    try sandboxShellConfig(&shell_env, alloc);
    // `pwd` is a shell builtin in most real shells but not this one, so it
    // resolves to the real coreutils binary -- needs the real PATH, same
    // reasoning as shellCapturesPlainCommandStdoutTest's `echo`.
    const path_env = if (std.c.getenv("PATH")) |p| std.mem.sliceTo(p, 0) else "";
    const new_path = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin:{s}", .{ cwd_buf[0..cwd_len], path_env });
    defer alloc.free(new_path);
    try shell_env.put("PATH", new_path);

    var shell_child = try spawnChecked(io, .{
        .argv = &.{shell_path},
        .environ_map = &shell_env,
    });
    defer shell_child.kill(io);

    var reporter = try helpers.connectReporter(io, alloc, socket_path);
    defer reporter.deinit();

    const arrow_col = cwd_len + 1;
    try waitForCell(&reporter, 0, arrow_col, ">");

    var cmd_buf: [512]u8 = undefined;
    const cd_temp = try std.fmt.bufPrint(&cmd_buf, "cd {s}", .{temp_dir});
    try typeText(&reporter, cd_temp);
    try reporter.reportKey(.enter, true);
    try reporter.reportKey(.enter, false);
    // `cd`'s own success writes nothing to the grid -- wait for `link`'s
    // prompt (identifiable by its now-longer cwd echo) before typing the
    // next command, so keystrokes land at the live prompt rather than
    // mid-redraw.
    try waitForTextInRows(&reporter, alloc, 4, temp_dir);

    try typeText(&reporter, "cd link");
    try reporter.reportKey(.enter, true);
    try reporter.reportKey(.enter, false);
    try waitForTextInRows(&reporter, alloc, 6, link_path);

    try typeText(&reporter, "cd ..");
    try reporter.reportKey(.enter, true);
    try reporter.reportKey(.enter, false);
    try waitForTextInRows(&reporter, alloc, 8, temp_dir);

    try typeText(&reporter, "pwd");
    try reporter.reportKey(.enter, true);
    try reporter.reportKey(.enter, false);

    // The real, physical process cwd -- if `cd ..` chdir'd using the raw
    // ".." (the pre-fix bug), this prints `otherreal`'s physical parent
    // (`base`) instead of `temp_dir`.
    try waitForTextInRows(&reporter, alloc, 12, temp_dir);
}

/// Proves the real `glyphwire-ls` binary (see ls/main.zig, the first
/// "ported real program" client, built on lsz's directory-scanning logic)
/// connects, lists a directory, and writes the entries onto the grid --
/// the same discovery/write path `demoClientWritesStyledTextOverRealSocketTest`
/// exercises for the styled-text demo, but for the client meant to be
/// launched from glyphwire-shell's prompt. Uses a throwaway temp directory
/// with known contents rather than this repo's own tree, so the assertions
/// don't depend on glyphwire's directory layout.
/// The Ctrl+` panel's whole point, end to end: a program that knows
/// nothing about layers, launched with `GLYPHWIRE_LAYER` the way the
/// embedded shell launches its children, draws into that layer instead
/// of the root one underneath it. Uses the real `gw-ls` binary, because
/// what is being tested is precisely that an *unmodified* client does
/// the right thing.
pub fn clientDrawsIntoGlyphwireLayerOverRealSocketTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var threaded: std.Io.Threaded = .init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const tmp_name = try std.fmt.allocPrint(alloc, "glyphwire-surface-e2e-{d}", .{std.Thread.getCurrentId()});
    defer alloc.free(tmp_name);
    try std.Io.Dir.cwd().createDirPath(io, tmp_name);
    defer std.Io.Dir.cwd().deleteTree(io, tmp_name) catch {};
    var tmp_dir = try std.Io.Dir.cwd().openDir(io, tmp_name, .{ .iterate = true });
    defer tmp_dir.close(io);
    (try tmp_dir.createFile(io, "afile.txt", .{})).close(io);

    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();
    // The panel: what salacommander creates for the shell it is about to
    // start, sized like one.
    const panel = try ctx.createLayer(80, 8, 0);

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-surface-e2e-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);
    const serve = try helpers.ServeLoop.start(&srv, alloc);
    defer serve.stop();

    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try std.process.currentPath(io, &cwd_buf);
    const ls_path = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/gw-ls", .{cwd_buf[0..cwd_len]});
    defer alloc.free(ls_path);

    var environ_map = std.process.Environ.Map.init(alloc);
    defer environ_map.deinit();
    try helpers.putSessionEnv(&environ_map, socket_path);
    const layer_text = try std.fmt.allocPrint(alloc, "{d}", .{panel});
    defer alloc.free(layer_text);
    try environ_map.put("GLYPHWIRE_LAYER", layer_text);

    var child = try spawnChecked(io, .{
        .argv = &.{ ls_path, tmp_name },
        .environ_map = &environ_map,
    });
    const term = try child.wait(io);
    switch (term) {
        .exited => |code| try testz.expectEqual(code, 0),
        else => return error.TestUnexpectedResult,
    }

    // Same layout as `lsClientWritesEntriesOverRealSocketTest` -- a blank
    // leading row, then the name `icon_cols` in -- but on the panel.
    try testz.expectEqualStr("a", ctx.layerPtr(panel).?.cell(1, 4).grapheme());
    // The root layer, which is what the file panes would be sitting on,
    // never saw any of it.
    try testz.expectEqualStr("", ctx.root.cell(1, 4).grapheme());
}

pub fn lsClientWritesEntriesOverRealSocketTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var threaded: std.Io.Threaded = .init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const tmp_name = try std.fmt.allocPrint(alloc, "glyphwire-ls-e2e-test-{d}", .{std.Thread.getCurrentId()});
    defer alloc.free(tmp_name);
    try std.Io.Dir.cwd().createDirPath(io, tmp_name);
    defer std.Io.Dir.cwd().deleteTree(io, tmp_name) catch {};
    var tmp_dir = try std.Io.Dir.cwd().openDir(io, tmp_name, .{ .iterate = true });
    defer tmp_dir.close(io);

    // Sorted by name: "afile.txt" < "bdir" < "clink" < ".hidden" is
    // excluded by default (no -a), proving that filter still applies.
    (try tmp_dir.createFile(io, "afile.txt", .{})).close(io);
    try tmp_dir.createDir(io, "bdir", .default_dir);
    try tmp_dir.symLink(io, "afile.txt", "clink", .{});
    (try tmp_dir.createFile(io, ".hidden", .{})).close(io);

    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-ls-e2e-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    // One accept loop -- see the demo test above; `child.wait` plus the
    // ls client's own `Client.deinit` round trip is the write barrier.
    const serve = try helpers.ServeLoop.start(&srv, alloc);
    defer serve.stop();

    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try std.process.currentPath(io, &cwd_buf);
    const ls_path = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/gw-ls", .{cwd_buf[0..cwd_len]});
    defer alloc.free(ls_path);

    var environ_map = std.process.Environ.Map.init(alloc);
    defer environ_map.deinit();
    try helpers.putSessionEnv(&environ_map, socket_path);

    // `--no-git`: the fixture sits untracked in the checkout, and the
    // `?` marks that would earn it widen every column this test measures.
    var child = try spawnChecked(io, .{
        .argv = &.{ ls_path, "--no-git", tmp_name },
        .environ_map = &environ_map,
    });
    const term = try child.wait(io);
    switch (term) {
        .exited => |code| try testz.expectEqual(code, 0),
        else => return error.TestUnexpectedResult,
    }

    // `writeGrid` now packs entries into columns across the layer width
    // (column-major, like `ls -C`) instead of one per row. Each entry's
    // block is `icon_cols + name_cols + gap` wide: the `.natural` icon
    // reserves columns for its native 32px width (`(32 + 12 - 1) / 12 + 1
    // == 4` at this ctx's default 12x12 cell metrics), the name area is
    // the longest display string clamped to [8, 40] ("clink -> afile.txt"
    // == 18), and the gap is 2 -- so `block_cols == 24`. An 80-wide layer
    // fits 3 such blocks, and with only 3 entries that's one row of three
    // columns at base columns 0, 24, 48; names start `icon_cols == 4`
    // past each. `writeGrid` leaves a blank leading row for breathing
    // room, so the band lands on row 1, not row 0.
    try testz.expectEqualStr("a", ctx.root.cell(1, 4).grapheme()); // "afile.txt"
    try testz.expectEqualStr("b", ctx.root.cell(1, 28).grapheme());
    try testz.expectEqualStr("/", ctx.root.cell(1, 32).grapheme()); // "bdir/"
    try testz.expectEqualStr("c", ctx.root.cell(1, 52).grapheme());
    try testz.expectEqualStr(">", ctx.root.cell(1, 59).grapheme()); // "clink -> afile.txt"
}

/// Proves the multi-operand + file-operand path (`classifyAndList` in
/// ls/main.zig): a non-directory operand and a directory operand
/// together produce the coreutils layout -- the loose file first with no
/// header, then the directory under an `<operand>:` header, on a later
/// row. Uses the real binary like `lsClientWritesEntriesOverRealSocketTest`.
pub fn lsMultipleOperandsGroupsLooseFilesThenDirsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var threaded: std.Io.Threaded = .init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const tmp_name = try std.fmt.allocPrint(alloc, "glyphwire-ls-multi-e2e-{d}", .{std.Thread.getCurrentId()});
    defer alloc.free(tmp_name);
    try std.Io.Dir.cwd().createDirPath(io, tmp_name);
    defer std.Io.Dir.cwd().deleteTree(io, tmp_name) catch {};
    var tmp_dir = try std.Io.Dir.cwd().openDir(io, tmp_name, .{ .iterate = true });
    defer tmp_dir.close(io);

    (try tmp_dir.createFile(io, "zeta.txt", .{})).close(io);
    try tmp_dir.createDir(io, "sub", .default_dir);
    var sub_dir = try tmp_dir.openDir(io, "sub", .{});
    defer sub_dir.close(io);
    (try sub_dir.createFile(io, "inner.txt", .{})).close(io);

    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-ls-multi-e2e-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    // One accept loop -- see the demo test above; `child.wait` plus the
    // ls client's own `Client.deinit` round trip is the write barrier.
    const serve = try helpers.ServeLoop.start(&srv, alloc);
    defer serve.stop();

    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try std.process.currentPath(io, &cwd_buf);
    const ls_path = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/gw-ls", .{cwd_buf[0..cwd_len]});
    defer alloc.free(ls_path);

    const file_operand = try std.fmt.allocPrint(alloc, "{s}/zeta.txt", .{tmp_name});
    defer alloc.free(file_operand);
    const dir_operand = try std.fmt.allocPrint(alloc, "{s}/sub", .{tmp_name});
    defer alloc.free(dir_operand);

    var environ_map = std.process.Environ.Map.init(alloc);
    defer environ_map.deinit();
    try helpers.putSessionEnv(&environ_map, socket_path);

    var child = try spawnChecked(io, .{
        .argv = &.{ ls_path, file_operand, dir_operand },
        .environ_map = &environ_map,
    });
    const term = try child.wait(io);
    switch (term) {
        .exited => |code| try testz.expectEqual(code, 0),
        else => return error.TestUnexpectedResult,
    }

    // The loose file block is first, headerless. `writeGrid` leaves a
    // blank leading row, so it lands on row 1: its name is the operand
    // string as typed ("<tmp>/zeta.txt"), drawn after the icon reserve
    // (col 4). `tmp_name` starts with 'g'.
    try testz.expectEqualStr("g", ctx.root.cell(1, 4).grapheme());

    // Find the row where "inner.txt" was written (col 4 onward). Two rows
    // above it is the "<tmp>/sub:" header (`writeGrid`'s blank leading row
    // sits between the header and the band) -- starts with 'g', ends in
    // ':'.
    var inner_row: ?usize = null;
    var r: usize = 1;
    while (r < 24) : (r += 1) {
        if (ctx.root.cell(r, 4).grapheme().len == 1 and ctx.root.cell(r, 4).grapheme()[0] == 'i' and
            ctx.root.cell(r, 5).grapheme().len == 1 and ctx.root.cell(r, 5).grapheme()[0] == 'n')
        {
            inner_row = r;
            break;
        }
    }
    try testz.expectTrue(inner_row != null);
    const header_row = inner_row.? - 2;
    try testz.expectEqualStr("g", ctx.root.cell(header_row, 0).grapheme());
    var saw_colon = false;
    var c: usize = 0;
    while (c < 60) : (c += 1) {
        const g = ctx.root.cell(header_row, c).grapheme();
        if (g.len == 1 and g[0] == ':') saw_colon = true;
    }
    try testz.expectTrue(saw_colon);
}

/// `gw-ls --tree` of one file in a real session: an outline whose rows
/// still carry each entry's absolute path once gw-ls has exited, which is
/// what clicking and copying paths go by.
pub fn lsTreeRowsCarryAbsolutePathsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var threaded: std.Io.Threaded = .init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const tmp_name = try std.fmt.allocPrint(alloc, "gwtree-{d}", .{std.Thread.getCurrentId()});
    defer alloc.free(tmp_name);
    const file_operand = try std.fmt.allocPrint(alloc, "{s}/movie.mkv", .{tmp_name});
    defer alloc.free(file_operand);
    try std.Io.Dir.cwd().createDirPath(io, tmp_name);
    defer std.Io.Dir.cwd().deleteTree(io, tmp_name) catch {};
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = file_operand, .data = "" });

    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();
    // The icons a host would have loaded: an outline refuses an unknown
    // name. Nothing renders them here, so any handle does.
    try ctx.registerIcon("file/folder", @enumFromInt(1));
    try ctx.registerIcon("file/video", @enumFromInt(2));

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-ls-tree-e2e-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};
    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);
    const serve = try helpers.ServeLoop.start(&srv, alloc);
    defer serve.stop();

    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = cwd_buf[0..try std.process.currentPath(io, &cwd_buf)];
    const ls_path = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/gw-ls", .{cwd});
    defer alloc.free(ls_path);
    var environ_map = std.process.Environ.Map.init(alloc);
    defer environ_map.deinit();
    try helpers.putSessionEnv(&environ_map, socket_path);

    var child = try spawnChecked(io, .{
        .argv = &.{ ls_path, "--tree", file_operand },
        .environ_map = &environ_map,
    });
    const term = try child.wait(io);
    try testz.expectTrue(term.success());

    var reporter = try helpers.connectReporter(io, alloc, socket_path);
    defer reporter.deinit();
    // Row 0 is the directory (marker, icon, name), row 1 the file one
    // indent step in.
    try waitForCell(&reporter, 0, 0, "▾");
    try waitForCell(&reporter, 0, 4, "g");
    try waitForCell(&reporter, 1, 6, "m");
    for ([_][]const u8{ tmp_name, file_operand }, [_]usize{ 4, 6 }, 0..) |rel, col, row| {
        const got = try reporter.getMetadata(null, row, col, 0);
        const json = got.json orelse return error.NoMetadata;
        defer alloc.free(json);
        const want = try std.fmt.allocPrint(alloc, "\"path\":\"{s}/{s}\"", .{ cwd, rel });
        defer alloc.free(want);
        try testz.expectTrue(std.mem.indexOf(u8, json, want) != null);
    }
}

/// `gw-ls -G -l` on a directory with an ignored file: that one is left out
/// and counted, and a name too long for its column keeps its extension.
pub fn lsHidesIgnoredAndCutsNamesInTheMiddleTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var threaded: std.Io.Threaded = .init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const tmp_name = try std.fmt.allocPrint(alloc, "gwignored-{d}", .{std.Thread.getCurrentId()});
    defer alloc.free(tmp_name);
    try std.Io.Dir.cwd().createDirPath(io, tmp_name);
    defer std.Io.Dir.cwd().deleteTree(io, tmp_name) catch {};
    var dir = try std.Io.Dir.cwd().openDir(io, tmp_name, .{});
    defer dir.close(io);
    try dir.writeFile(io, .{ .sub_path = ".gitignore", .data = "*.tmp\n" });
    try dir.writeFile(io, .{ .sub_path = "junk.tmp", .data = "" });
    try dir.writeFile(io, .{ .sub_path = "a-very-long-name-that-can-not-fit-in-the-column-at-all.mkv", .data = "" });

    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();
    try ctx.registerIcon("file/video", @enumFromInt(1));

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-ls-ignored-e2e-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};
    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);
    const serve = try helpers.ServeLoop.start(&srv, alloc);
    defer serve.stop();

    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = cwd_buf[0..try std.process.currentPath(io, &cwd_buf)];
    const ls_path = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/gw-ls", .{cwd});
    defer alloc.free(ls_path);
    var environ_map = std.process.Environ.Map.init(alloc);
    defer environ_map.deinit();
    try helpers.putSessionEnv(&environ_map, socket_path);

    var child = try spawnChecked(io, .{
        .argv = &.{ ls_path, "-G", "-l", "-S", tmp_name },
        .environ_map = &environ_map,
    });
    const term = try child.wait(io);
    try testz.expectTrue(term.success());

    var reporter = try helpers.connectReporter(io, alloc, socket_path);
    defer reporter.deinit();
    var attempts: usize = 0;
    while (true) : (attempts += 1) {
        var snap = try reporter.getCells(.{});
        defer snap.deinit();
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(alloc);
        for (0..24) |row| {
            for (0..80) |col| {
                const g = snap.cellAt(row, col).grapheme;
                try text.appendSlice(alloc, if (g.len == 0) " " else g);
            }
            try text.append(alloc, '\n');
        }
        // The note is the last thing drawn.
        if (std.mem.indexOf(u8, text.items, "1 ignored file not shown (-g shows them)") == null) {
            if (attempts == 500) return error.NoNote;
            try io.sleep(.fromMilliseconds(10), .awake);
            continue;
        }
        try testz.expectTrue(std.mem.indexOf(u8, text.items, "junk") == null);
        const cut = std.mem.indexOf(u8, text.items, "\u{2026}") orelse return error.NotCut;
        const end = std.mem.indexOf(u8, text.items, ".mkv") orelse return error.NotCut;
        try testz.expectTrue(cut < end);
        return;
    }
}

/// Polls get_cells (briefly) until `cell(row,col)`'s grapheme matches, so
/// this test doesn't race the shell's own asynchronous processing with a
/// guessed fixed delay. 1000 attempts (~10s worst case) rather than a
/// tighter bound: `shellExpandsTildeInCommandArgsTest` waits on a second
/// spawned process (glyphwire-ls) on top of the shell itself, and under
/// load a smaller budget wasn't consistently enough for that extra
/// process-spawn hop -- intermittent, not a logic bug, but a real one (it
/// read as a hang until bisected with a standalone repro outside testz's
/// output capturing).
/// Rows the echoed command line takes past the prompt's first row. With
/// a long checkout path, `{cwd} > {command}` wraps at these tests' 80
/// columns, and everything the command prints lands that much lower.
fn wrapRows(arrow_col: usize, command: []const u8) usize {
    const text_col = arrow_col + 2;
    return (text_col + command.len - 1) / 80;
}

/// The dimmed colour of the shell's completion hint and of an unselected
/// picker row: the default theme's `suggestion` role, which the sandboxed
/// shell (no theme config) draws with.
fn suggestionFg() glyphwire.Color {
    return glyphwire.theme.initDefault().roleColor(.suggestion);
}

/// Fails, rather than letting `cellAt` panic, when a test asks for a
/// cell past the grid's edge. That is a wrong expectation (a prompt row
/// worked out from a cwd longer than the test assumed), and a panic
/// skips every `defer` that would stop the test's children.
fn checkInGrid(snapshot: *const glyphwire.CellsSnapshot, row: usize, col: usize) !void {
    if (row < snapshot.rows() and col < snapshot.cols()) return;
    std.log.err("cell ({d}, {d}) is outside the {d}x{d} grid", .{ row, col, snapshot.cols(), snapshot.rows() });
    return error.CellOutsideGrid;
}

fn waitForCell(client: *glyphwire.Client, row: usize, col: usize, expected: []const u8) !void {
    var attempts: usize = 0;
    while (attempts < 1000) : (attempts += 1) {
        var snapshot = try client.getCells(.{});
        defer snapshot.deinit();
        try checkInGrid(&snapshot, row, col);
        if (std.mem.eql(u8, snapshot.cellAt(row, col).grapheme, expected)) return;
        std.Io.sleep(client.io, .fromMilliseconds(10), .awake) catch {};
    }
    dumpGrid(client, row, col, expected);
    return error.TimedOutWaitingForCell;
}

/// Logs the grid a timed-out wait gave up on, so a failure says what was
/// on screen instead of only that the expected cell never appeared.
fn dumpGrid(client: *glyphwire.Client, row: usize, col: usize, expected: []const u8) void {
    var snapshot = client.getCells(.{}) catch return;
    defer snapshot.deinit();
    std.log.err("waited for \"{s}\" at row {d}, col {d}; the grid holds:", .{ expected, row, col });
    var line: [512]u8 = undefined;
    for (0..snapshot.rows()) |r| {
        var len: usize = 0;
        for (0..snapshot.cols()) |c| {
            const g = snapshot.cellAt(r, c).grapheme;
            const cell = if (g.len == 0) " " else g;
            if (len + cell.len > line.len) break;
            @memcpy(line[len..][0..cell.len], cell);
            len += cell.len;
        }
        const text = std.mem.trimEnd(u8, line[0..len], " ");
        if (text.len > 0) std.log.err("{d:>3}| {s}", .{ r, text });
    }
}

/// The context switcher's "new shell" path, minus the host window: a
/// context made the way glyphwire-host makes one (`createShellContext`),
/// then put *behind* the base context before `gw-shell --context <n>`
/// starts. The prompt has to land on context n anyway, which only the
/// explicit attach gets right -- a shell that took whatever was on screen
/// at connect time would draw on the base instead.
pub fn shellWithContextFlagDrawsOnThatContextNotTheVisibleOneTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var threaded: std.Io.Threaded = .init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-shellctx-e2e-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);
    const serve = try helpers.ServeLoop.start(&srv, alloc);
    defer serve.stop();

    const shell_ctx = try srv.createShellContext(alloc, glyphwire.root_pane_handle);
    _ = try srv.activateContext(alloc, glyphwire.root_context_handle);

    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try std.process.currentPath(io, &cwd_buf);
    const shell_path = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/gw-shell", .{cwd_buf[0..cwd_len]});
    defer alloc.free(shell_path);

    var shell_env = std.process.Environ.Map.init(alloc);
    defer shell_env.deinit();
    try helpers.putSessionEnv(&shell_env, socket_path);
    try sandboxShellConfig(&shell_env, alloc);

    var handle_buf: [16]u8 = undefined;
    const handle_arg = try std.fmt.bufPrint(&handle_buf, "{d}", .{shell_ctx});
    // What the host hands a shell it starts on a context: the context and
    // its token, which `--context` checks it was seated with.
    const shell_token = blk: {
        const session_lock = srv.lockSession();
        defer session_lock.unlock();
        break :blk srv.session.contextToken(shell_ctx).?;
    };
    try shell_env.put("GLYPHWIRE_CTX", handle_arg);
    try shell_env.put("GLYPHWIRE_TOKEN", &shell_token);
    var shell_child = try spawnChecked(io, .{
        .argv = &.{ shell_path, "--context", handle_arg },
        .environ_map = &shell_env,
    });
    defer shell_child.kill(io);

    var reporter = try helpers.connectReporter(io, alloc, socket_path);
    defer reporter.deinit();
    try reporter.attachContext(shell_ctx, &shell_token);

    const arrow_col = cwd_len + 1;
    try waitForCell(&reporter, 0, arrow_col, ">");

    // Nothing reached the base context, which is still the one on screen.
    const root_token = blk: {
        const session_lock = srv.lockSession();
        defer session_lock.unlock();
        break :blk srv.session.contextToken(glyphwire.root_context_handle).?;
    };
    try reporter.attachContext(glyphwire.root_context_handle, &root_token);
    var base = try reporter.getCells(.{});
    defer base.deinit();
    try testz.expectFalse(std.mem.eql(u8, base.cellAt(0, arrow_col).grapheme, ">"));

    var list = try reporter.listContexts();
    defer list.deinit();
    const entries = list.entries();
    try testz.expectEqual(entries.len, 2);
    try testz.expectEqual(entries[0].context, glyphwire.root_context_handle);
    try testz.expectEqual(entries[1].context, shell_ctx);
    try testz.expectTrue(entries[1].shell);
}

/// Waits until the session's context list has `want` entries: a
/// full-screen program's context has come (or gone).
fn waitForContextCount(client: *glyphwire.Client, want: usize) !void {
    var attempts: usize = 0;
    while (attempts < 1000) : (attempts += 1) {
        var list = try client.listContexts();
        defer list.deinit();
        if (list.entries().len == want) return;
        std.Io.sleep(client.io, .fromMilliseconds(10), .awake) catch {};
    }
    return error.TimedOutWaitingForContexts;
}

/// The Ctrl+` panel's prompt after a full-screen program: `gwmd` run
/// from an embedded shell opens a context of its own over the panel's,
/// and once it quits the next prompt goes under the command line, where
/// it was, rather than back at the top of the panel. The `resize` a
/// multiplexer sends while it runs reports the whole window, which the
/// shell used to take as the panel's size (`Prompt.adoptPendingResize`).
pub fn embeddedShellPromptStaysPutAfterFullScreenProgramTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var threaded: std.Io.Threaded = .init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();
    // Tall enough that the prompt still fits under a wrapped command line
    // when the checkout lives at a long path (a worktree under
    // .claude/worktrees/): the prompt row below is worked out from the
    // cwd's length, and a 10-row panel ran out of rows there.
    const panel = try ctx.createLayer(80, 16, 200);

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-embed-fs-e2e-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);
    const serve = try helpers.ServeLoop.start(&srv, alloc);
    defer serve.stop();

    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try std.process.currentPath(io, &cwd_buf);
    const cwd = cwd_buf[0..cwd_len];
    const shell_path = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/gw-shell", .{cwd});
    defer alloc.free(shell_path);

    var fds: [2]i32 = undefined;
    if (std.c.pipe2(&fds, .{ .NONBLOCK = true }) != 0) return error.PipeFailed;
    defer _ = std.c.close(fds[1]);
    var arg_buf: [64]u8 = undefined;
    const embed_arg = try std.fmt.bufPrint(&arg_buf, "{d},{d},{d}", .{ glyphwire.root_context_handle, panel, fds[0] });

    var shell_env = std.process.Environ.Map.init(alloc);
    defer shell_env.deinit();
    try helpers.putSessionEnv(&shell_env, socket_path);
    try sandboxShellConfig(&shell_env, alloc);

    var shell_child = try spawnChecked(io, .{
        .argv = &.{ shell_path, "--embed", embed_arg },
        .environ_map = &shell_env,
    });
    defer shell_child.kill(io);
    _ = std.c.close(fds[0]);
    _ = std.c.write(fds[1], "focus\n", 6);

    var reporter = try helpers.connectReporter(io, alloc, socket_path);
    defer reporter.deinit();

    const arrow_col = cwd_len + 1;
    try waitForPanelCell(&reporter, panel, 0, arrow_col, ">");

    // Two failed commands walk the prompt down off the panel's top row.
    for (0..2) |_| {
        try reporter.reportText("nosuchcmd");
        try reporter.reportKey(.enter, true);
        try reporter.reportKey(.enter, false);
    }
    try waitForPanelCell(&reporter, panel, 6, arrow_col, ">");

    // Relative to the shell's cwd (the repo root, inherited from this
    // process), so the command's length doesn't grow with the checkout's
    // path the way the prompt in front of it does.
    const command = "zig-out/bin/gwmd README.md";
    try reporter.reportText(command);
    try reporter.reportKey(.enter, true);
    try reporter.reportKey(.enter, false);

    try waitForContextCount(&reporter, 2);
    // What a multiplexer's pane-tree edit sends every program: a
    // `resize` carrying its context's size, which for the panel's shell
    // is the whole window rather than the panel.
    try srv.applyPaneLayout(alloc);
    std.Io.sleep(io, .fromMilliseconds(300), .awake) catch {};
    try reporter.reportKey(.q, true);
    try reporter.reportKey(.q, false);
    try waitForContextCount(&reporter, 1);

    // The command line on row 6 (and whatever rows it wrapped onto),
    // nothing under it, then the blank gap `promptrow.afterCommand`
    // leaves.
    const after = 6 + wrapRows(arrow_col, command) + 2;
    try waitForPanelCell(&reporter, panel, after, arrow_col, ">");

    // The host re-placing the panel (zoe's `layout` handling) must not
    // move it either.
    // Given time to be drained (at the prompt's idle pass) before the
    // keystroke, so the re-layout it causes has happened by the check.
    _ = std.c.write(fds[1], "size\n", 5);
    std.Io.sleep(io, .fromMilliseconds(500), .awake) catch {};
    try reporter.reportText("z");
    try waitForPanelCell(&reporter, panel, after, arrow_col + 2, "z");
}

/// The Ctrl+` panel of a program typed at a terminal job's prompt (zoe,
/// salacommander). Its startup environment names that job's terminal,
/// and the panel's shell, with its stdio on /dev/null, took itself for a
/// program started off it: it moved to a context of its own and quit.
/// `Panel.childEnv` leaves the variable out, so the prompt lands on the
/// panel and no other context appears.
pub fn panelShellStartsUnderATerminalJobTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var threaded: std.Io.Threaded = .init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();
    const layer = try ctx.createLayer(80, 16, 200);

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-panel-tty-e2e-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);
    const serve = try helpers.ServeLoop.start(&srv, alloc);
    defer serve.stop();

    var reporter = try helpers.connectReporter(io, alloc, socket_path);
    defer reporter.deinit();

    var program_env = std.process.Environ.Map.init(alloc);
    defer program_env.deinit();
    try helpers.putSessionEnv(&program_env, socket_path);
    try sandboxShellConfig(&program_env, alloc);
    try program_env.put(glyphwire.client.terminal_tty_env, "/dev/pts/glyphwire-test-no-such-terminal");

    const panel = shellpanel.Panel.init(
        alloc,
        io,
        &reporter,
        .{ .context = glyphwire.root_context_handle, .token = ctx.token },
        .{ .frame = layer, .shell = layer },
        &program_env,
    );
    var shell_env = try panel.childEnv();
    defer shell_env.deinit();
    // Seated on the panel's own context, with nothing left of the one the
    // program was started on.
    try testz.expectEqualStr(shell_env.get("GLYPHWIRE_TOKEN").?, &ctx.token);
    try testz.expectTrue(shell_env.get("GLYPHWIRE_LAYER") == null);
    // What the program opens files in gets the place without the key.
    var opened_env = try panel.openedEnv();
    defer opened_env.deinit();
    try testz.expectEqualStr(opened_env.get("GLYPHWIRE_CTX").?, shell_env.get("GLYPHWIRE_CTX").?);
    try testz.expectTrue(opened_env.get("GLYPHWIRE_TOKEN") == null);

    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try std.process.currentPath(io, &cwd_buf);
    const shell_path = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/gw-shell", .{cwd_buf[0..cwd_len]});
    defer alloc.free(shell_path);
    var arg_buf: [64]u8 = undefined;
    const embed_arg = try std.fmt.bufPrint(&arg_buf, "{d},{d}", .{ glyphwire.root_context_handle, layer });

    // Stdio as `Panel.start` sets it.
    var shell_child = try spawnChecked(io, .{
        .argv = &.{ shell_path, "--embed", embed_arg },
        .environ_map = &shell_env,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer shell_child.kill(io);

    try waitForPanelCell(&reporter, layer, 0, cwd_len + 1, ">");
    try waitForContextCount(&reporter, 1);
}

fn waitForPanelCell(client: *glyphwire.Client, layer: glyphwire.LayerHandle, row: usize, col: usize, expected: []const u8) !void {
    var attempts: usize = 0;
    while (attempts < 500) : (attempts += 1) {
        var snapshot = try client.getCells(.{ .layer = layer });
        defer snapshot.deinit();
        try checkInGrid(&snapshot, row, col);
        if (std.mem.eql(u8, snapshot.cellAt(row, col).grapheme, expected)) return;
        std.Io.sleep(client.io, .fromMilliseconds(10), .awake) catch {};
    }
    var snapshot = client.getCells(.{ .layer = layer }) catch return error.TimedOutWaitingForCell;
    defer snapshot.deinit();
    std.log.err("waited for \"{s}\" at row {d}, col {d}; the panel holds:", .{ expected, row, col });
    var line: [512]u8 = undefined;
    for (0..snapshot.rows()) |r| {
        var len: usize = 0;
        for (0..snapshot.cols()) |c| {
            const g = snapshot.cellAt(r, c).grapheme;
            const cell = if (g.len == 0) " " else g;
            if (len + cell.len > line.len) break;
            @memcpy(line[len..][0..cell.len], cell);
            len += cell.len;
        }
        std.log.err("{d:>3}| {s}", .{ r, std.mem.trimEnd(u8, line[0..len], " ") });
    }
    return error.TimedOutWaitingForCell;
}

/// A plain program in the Ctrl+` panel is sized to the panel, not the
/// window: the host shrinking the panel (and saying `size`) reaches the
/// child's pty while it runs, and the window-wide `resize` a
/// multiplexer sends at the same time does not.
pub fn embeddedShellSizesPlainChildToThePanelTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var threaded: std.Io.Threaded = .init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();
    const panel = try ctx.createLayer(80, 10, 200);

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-embed-size-e2e-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);
    const serve = try helpers.ServeLoop.start(&srv, alloc);
    defer serve.stop();

    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try std.process.currentPath(io, &cwd_buf);
    const shell_path = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/gw-shell", .{cwd_buf[0..cwd_len]});
    defer alloc.free(shell_path);

    var fds: [2]i32 = undefined;
    if (std.c.pipe2(&fds, .{ .NONBLOCK = true }) != 0) return error.PipeFailed;
    defer _ = std.c.close(fds[1]);
    var arg_buf: [64]u8 = undefined;
    const embed_arg = try std.fmt.bufPrint(&arg_buf, "{d},{d},{d}", .{ glyphwire.root_context_handle, panel, fds[0] });

    var shell_env = std.process.Environ.Map.init(alloc);
    defer shell_env.deinit();
    try helpers.putSessionEnv(&shell_env, socket_path);
    try sandboxShellConfig(&shell_env, alloc);

    var shell_child = try spawnChecked(io, .{
        .argv = &.{ shell_path, "--embed", embed_arg },
        .environ_map = &shell_env,
    });
    defer shell_child.kill(io);
    _ = std.c.close(fds[0]);
    _ = std.c.write(fds[1], "focus\n", 6);

    var reporter = try helpers.connectReporter(io, alloc, socket_path);
    defer reporter.deinit();
    try waitForPanelCell(&reporter, panel, 0, cwd_len + 1, ">");

    // Reads its terminal's size only after the panel has changed.
    try reporter.reportText("/bin/sh -c '/usr/bin/sleep 1.5; /usr/bin/stty size'");
    try reporter.reportKey(.enter, true);
    try reporter.reportKey(.enter, false);
    std.Io.sleep(io, .fromMilliseconds(400), .awake) catch {};

    try reporter.setLayerSize(panel, 80, 6);
    _ = std.c.write(fds[1], "size\n", 5);
    try srv.applyPaneLayout(alloc);

    try waitForPanelText(&reporter, panel, "6 80");
}

/// Polls the panel until some row holds `needle`.
fn waitForPanelText(client: *glyphwire.Client, layer: glyphwire.LayerHandle, needle: []const u8) !void {
    var attempts: usize = 0;
    while (attempts < 500) : (attempts += 1) {
        if (try panelHasText(client, layer, needle)) return;
        std.Io.sleep(client.io, .fromMilliseconds(10), .awake) catch {};
    }
    // Leaves the panel in the log, the way `waitForPanelCell` does.
    return waitForPanelCell(client, layer, 0, 0, needle);
}

/// Whether some row of the panel holds `needle` right now.
fn panelHasText(client: *glyphwire.Client, layer: glyphwire.LayerHandle, needle: []const u8) !bool {
    var snapshot = try client.getCells(.{ .layer = layer });
    defer snapshot.deinit();
    var line: [512]u8 = undefined;
    for (0..snapshot.rows()) |r| {
        var len: usize = 0;
        for (0..snapshot.cols()) |c| {
            const g = snapshot.cellAt(r, c).grapheme;
            const cell = if (g.len == 0) " " else g;
            if (len + cell.len > line.len) break;
            @memcpy(line[len..][0..cell.len], cell);
            len += cell.len;
        }
        if (std.mem.indexOf(u8, line[0..len], needle) != null) return true;
    }
    return false;
}

/// A command running in the Ctrl+` panel gets no input while the host has
/// the keyboard back (`blur`): both programs see every event, so passing
/// them on typed into the child and the host at once. The toggle key is
/// pressed on the way back too; legacy encoding sends nothing for Ctrl+`,
/// so this only shows it doesn't disturb the line.
pub fn embeddedShellJobIgnoresInputWhileBlurredTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var threaded: std.Io.Threaded = .init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();
    const panel = try ctx.createLayer(80, 10, 200);

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-embed-blur-e2e-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);
    const serve = try helpers.ServeLoop.start(&srv, alloc);
    defer serve.stop();

    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try std.process.currentPath(io, &cwd_buf);
    const shell_path = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/gw-shell", .{cwd_buf[0..cwd_len]});
    defer alloc.free(shell_path);

    var fds: [2]i32 = undefined;
    if (std.c.pipe2(&fds, .{ .NONBLOCK = true }) != 0) return error.PipeFailed;
    defer _ = std.c.close(fds[1]);
    var arg_buf: [64]u8 = undefined;
    const embed_arg = try std.fmt.bufPrint(&arg_buf, "{d},{d},{d}", .{ glyphwire.root_context_handle, panel, fds[0] });

    var shell_env = std.process.Environ.Map.init(alloc);
    defer shell_env.deinit();
    try helpers.putSessionEnv(&shell_env, socket_path);
    try sandboxShellConfig(&shell_env, alloc);

    var shell_child = try spawnChecked(io, .{
        .argv = &.{ shell_path, "--embed", embed_arg },
        .environ_map = &shell_env,
    });
    defer shell_child.kill(io);
    _ = std.c.close(fds[0]);
    _ = std.c.write(fds[1], "focus\n", 6);

    var reporter = try helpers.connectReporter(io, alloc, socket_path);
    defer reporter.deinit();
    try waitForPanelCell(&reporter, panel, 0, cwd_len + 1, ">");

    try reporter.reportText("/bin/sh -c 'read a; echo \"got:$a\"'");
    try reporter.reportKey(.enter, true);
    try reporter.reportKey(.enter, false);
    std.Io.sleep(io, .fromMilliseconds(400), .awake) catch {};

    // Typed into the host while it has the keyboard.
    _ = std.c.write(fds[1], "blur\n", 5);
    std.Io.sleep(io, .fromMilliseconds(300), .awake) catch {};
    try reporter.reportText("host");
    try reporter.reportKey(.enter, true);
    try reporter.reportKey(.enter, false);
    std.Io.sleep(io, .fromMilliseconds(300), .awake) catch {};

    // Back to the panel, and the toggle key pressed on the way.
    _ = std.c.write(fds[1], "focus\n", 6);
    std.Io.sleep(io, .fromMilliseconds(300), .awake) catch {};
    try reporter.reportKey(.left_control, true);
    try reporter.reportKey(.grave_accent, true);
    try reporter.reportKey(.grave_accent, false);
    try reporter.reportKey(.left_control, false);
    try reporter.reportText("ok");
    try reporter.reportKey(.enter, true);
    try reporter.reportKey(.enter, false);

    try waitForPanelText(&reporter, panel, "got:ok");
    try testz.expectTrue(!try panelHasText(&reporter, panel, "host"));
}

fn expectFile(io: std.Io, alloc: std.mem.Allocator, path: []const u8, expected: []const u8) !void {
    const got = try std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(1 << 16));
    defer alloc.free(got);
    try testz.expectEqualStr(got, expected);
}

fn waitForFile(io: std.Io, alloc: std.mem.Allocator, path: []const u8, expected: []const u8) !void {
    var attempts: usize = 0;
    while (attempts < 500) : (attempts += 1) {
        const got = std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(1 << 16)) catch null;
        if (got) |g| {
            defer alloc.free(g);
            if (std.mem.eql(u8, g, expected)) return;
        }
        std.Io.sleep(io, .fromMilliseconds(10), .awake) catch {};
    }
    return error.TimedOutWaitingForFile;
}

fn pressLetter(reporter: *glyphwire.Client, key: glyphwire.Key, text: []const u8) !void {
    try reporter.reportKey(key, true);
    try reporter.reportText(text);
    try reporter.reportKey(key, false);
}

/// zoe's `:w` on a file something else changed since zoe read it stops
/// and asks before writing (review G5): n leaves the other program's
/// text on disk, and y then writes zoe's.
pub fn zoeAsksBeforeOverwritingAFileChangedOnDiskTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var threaded: std.Io.Threaded = .init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const cwd = std.Io.Dir.cwd();

    var ctx = try glyphwire.Context.init(alloc, 100, 30, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-zoe-save-e2e-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);
    const serve = try helpers.ServeLoop.start(&srv, alloc);
    defer serve.stop();

    // A scratch home: zoe's config, backups and session memory all land
    // under it, and it is zoe's cwd so the sidebar has one file in it.
    const base = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-zoe-save-e2e-{d}", .{std.Thread.getCurrentId()});
    defer alloc.free(base);
    cwd.deleteTree(io, base) catch {};
    try cwd.createDirPath(io, base);
    defer cwd.deleteTree(io, base) catch {};
    const file = try std.fs.path.join(alloc, &.{ base, "notes.txt" });
    defer alloc.free(file);
    try cwd.writeFile(io, .{ .sub_path = file, .data = "one\n" });

    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try std.process.currentPath(io, &cwd_buf);
    const zoe_path = try std.fmt.allocPrint(alloc, "{s}/zig-out/bin/zoe", .{cwd_buf[0..cwd_len]});
    defer alloc.free(zoe_path);

    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try helpers.putSessionEnv(&env, socket_path);
    try env.put("HOME", base);
    try env.put("XDG_STATE_HOME", base);
    try env.put("XDG_CONFIG_HOME", base);
    try env.put("XDG_RUNTIME_DIR", base);
    try env.put("GLYPHWIRE_CONFIG_DIR", base);

    var child = try spawnChecked(io, .{
        .argv = &.{ zoe_path, "notes.txt" },
        .environ_map = &env,
        .cwd = .{ .path = base },
    });
    defer child.kill(io);

    var reporter = try helpers.connectReporter(io, alloc, socket_path);
    defer reporter.deinit();

    // zoe draws in a context of its own, which this test has no token
    // for, so what it checks is the file. The context appearing (and a
    // moment for zoe to subscribe and read the file) is the cue to type.
    try waitForContextCount(&reporter, 2);
    std.Io.sleep(io, .fromMilliseconds(500), .awake) catch {};

    // A plain edit and `:w` first: the file as zoe left it is written
    // without a question. This is also what shows zoe is taking keys.
    try insertAtStart(&reporter, "x");
    try typeCommand(&reporter, ":w");
    try waitForFile(io, alloc, file, "xone\n");

    // Another edit, then another program writes the file (a different
    // size, so the stamp moves whatever the mtime resolution).
    try insertAtStart(&reporter, "y");
    try cwd.writeFile(io, .{ .sub_path = file, .data = "from elsewhere\n" });

    // `:w` asks instead of writing...
    try typeCommand(&reporter, ":w");
    std.Io.sleep(io, .fromMilliseconds(500), .awake) catch {};
    try expectFile(io, alloc, file, "from elsewhere\n");
    // ...and n leaves it alone.
    try pressLetter(&reporter, .n, "n");
    std.Io.sleep(io, .fromMilliseconds(300), .awake) catch {};
    try expectFile(io, alloc, file, "from elsewhere\n");

    // Asked again, y: zoe's text goes over it.
    try typeCommand(&reporter, ":w");
    std.Io.sleep(io, .fromMilliseconds(300), .awake) catch {};
    try expectFile(io, alloc, file, "from elsewhere\n");
    try pressLetter(&reporter, .y, "y");
    try waitForFile(io, alloc, file, "yxone\n");
}

/// `i<text><Escape>` in zoe, with the cursor at the start of the line.
fn insertAtStart(reporter: *glyphwire.Client, text: []const u8) !void {
    try pressLetter(reporter, .i, "i");
    try reporter.reportText(text);
    try reporter.reportKey(.escape, true);
    try reporter.reportKey(.escape, false);
}

/// A `:` command and Enter.
fn typeCommand(reporter: *glyphwire.Client, command: []const u8) !void {
    try reporter.reportText(command);
    try reporter.reportKey(.enter, true);
    try reporter.reportKey(.enter, false);
}
