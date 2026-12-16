// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

const std = @import("std");
const testz = @import("testz");
const glyphwire = @import("glyphwire");
const helpers = @import("session_helpers.zig");
const fullscreen = @import("applib").fullscreen;

/// Every `Client` and `Batch` method has to compile, including the ones no
/// program calls yet: each one's params are checked against the server's
/// struct (`protocol.ParamsOf`) only when its body is analysed.
pub fn clientEveryMethodCompilesTest() !void {
    // Not `std.testing.refAllDecls`, which does nothing outside `zig test`.
    inline for (.{ glyphwire.Client, glyphwire.Client.Batch }) |T| {
        inline for (comptime std.meta.declarations(T)) |d| {
            if (@typeInfo(@TypeOf(@field(T, d))) == .@"fn") _ = &@field(T, d);
        }
    }
}

/// `Client` leaves null fields off the wire, which is only safe while the
/// server reads an absent field the same as a null one: every optional in
/// a method's params has to default to null.
pub fn protocolParamsOptionalsDefaultToNullTest() !void {
    const Methods = @typeInfo(glyphwire.protocol.Methods).@"struct";
    inline for (Methods.field_types) |P| {
        const S = @typeInfo(P).@"struct";
        inline for (S.field_types, S.field_attrs) |FT, attrs| {
            if (@typeInfo(FT) == .optional) {
                const d = attrs.defaultValue(FT) orelse return error.OptionalWithoutDefault;
                try testz.expectTrue(d == null);
            }
        }
    }
}

pub fn clientWriteTextThenGetCellsRoundTripTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 10, 3, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-client-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    // One client connection makes every call below over the same socket,
    // so the server only needs to serve one connection to completion.
    const thread = try std.Thread.spawn(.{}, serveOne, .{ &srv, alloc });
    defer thread.join();

    var client = try glyphwire.Client.connect(io, alloc, socket_path);
    defer client.deinit();

    const rev_before = try client.getRevision();
    try testz.expectEqual(rev_before, 0);

    try client.writeText("hi", .{ .fg = .{ .r = 0, .g = 255, .b = 255, .a = 255 }, .bg = .{ .r = 40, .g = 40, .b = 90, .a = 255 } });

    const cursor = try client.getCursor(.{});
    try testz.expectEqual(cursor.row, 0);
    try testz.expectEqual(cursor.col, 2);

    const rev_after = try client.getRevision();
    try testz.expectEqual(rev_after, 1);

    var snapshot = try client.getCells(.{});
    defer snapshot.deinit();

    try testz.expectEqual(snapshot.cols(), 10);
    try testz.expectEqual(snapshot.rows(), 3);
    try testz.expectEqual(snapshot.revision(), 1);

    const h = snapshot.cellAt(0, 0);
    try testz.expectEqualStr("h", h.grapheme);
    try testz.expectEqual(h.fg.g, 255);
    try testz.expectEqual(h.fg.b, 255);
    try testz.expectEqual(h.bg.?.r, 40);
    try testz.expectEqual(h.bg.?.b, 90);

    const blank = snapshot.cellAt(1, 0);
    try testz.expectEqualStr("", blank.grapheme);
}

pub fn clientDrawsOnTheSurfaceFromGlyphwireLayerTest(io: std.Io, alloc: std.mem.Allocator) !void {
    // What a program launched inside another client's panel does without
    // a line of layer-aware code: `connectFromEnv` turns GLYPHWIRE_LAYER
    // into an `attach_layer`, and its writes land there instead of on
    // the root layer underneath the panel.
    var ctx = try glyphwire.Context.init(alloc, 10, 3, 0);
    defer ctx.deinit();
    const panel = try ctx.createLayer(10, 2, 0);

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-surface-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);
    const thread = try std.Thread.spawn(.{}, serveOne, .{ &srv, alloc });
    defer thread.join();

    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    // The surface is process-global (a program's connections all have to
    // agree on it), so put it back before the next test connects.
    defer glyphwire.noteSurface(null);
    try env.put("GLYPHWIRE_SOCK", socket_path);
    const layer_text = try std.fmt.allocPrint(alloc, "{d}", .{panel});
    defer alloc.free(layer_text);
    try env.put("GLYPHWIRE_LAYER", layer_text);
    // Deliberately no GLYPHWIRE_PANE: a panel is not a pane, and the two
    // variables are read independently.

    var client = try glyphwire.Client.connectFromEnv(io, alloc, &env);
    defer client.deinit();

    try client.writeText("hi", .{});
    // A request flushes the notifications before it, so the cells are
    // committed by the time this returns.
    _ = try client.getRevision();

    try testz.expectEqualStr(ctx.layerPtr(panel).?.cell(0, 0).grapheme(), "h");
    try testz.expectEqualStr(ctx.root.cell(0, 0).grapheme(), "");
}

pub fn clientClearWipesTheWholeLayerByDefaultTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 10, 3, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-client-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    const thread = try std.Thread.spawn(.{}, serveOne, .{ &srv, alloc });
    defer thread.join();

    var client = try glyphwire.Client.connect(io, alloc, socket_path);
    defer client.deinit();

    try client.writeText("hi", .{});
    try client.clear(.{});

    var snapshot = try client.getCells(.{});
    defer snapshot.deinit();
    try testz.expectEqualStr("", snapshot.cellAt(0, 0).grapheme);
}

pub fn clientSetCursorThenWriteTextPositionsAtCursorTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 10, 3, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-client-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    // errdefer, not a plain trailing statement: an early `try` failure
    // below (setCursor/writeText) must still join this thread, or it's
    // left running against this function's about-to-be-invalid stack and
    // per-test allocator -- see inputListenerReceivesReportedInputTest's
    // doc comment for what that corrupts. On the success path this is
    // joined explicitly instead (see below), deliberately before the
    // assertion, so errdefer never fires there.
    const thread = try std.Thread.spawn(.{}, serveOne, .{ &srv, alloc });
    errdefer thread.join();

    // Same reasoning, and registered after thread's errdefer so (LIFO) it
    // unwinds first: the server thread's acceptOne only returns once this
    // connection closes.
    var client = try glyphwire.Client.connect(io, alloc, socket_path);
    errdefer client.deinit();

    try client.setCursor(1, 3, .{});
    try client.writeText("x", .{});

    // Explicit sequencing, not just eventual cleanup: the assertion below
    // reads ctx directly rather than over the wire, so it must wait for
    // the connection to actually close and the server thread to finish
    // dispatching everything first.
    client.deinit();
    thread.join();

    try testz.expectEqualStr("x", ctx.root.cell(1, 3).grapheme());
}

/// A popup redrawn entirely from one `Client.Batch` using only typed
/// adders -- size, placement, a clear, text, visibility -- lands every
/// sub-message on the layer it names and leaves the root untouched. The
/// shape `gw-read`'s dialogs use, which used to need raw `b.notify` calls
/// because `Batch`'s helpers could only reach the root.
pub fn clientBatchTypedAddersTargetNamedLayerTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 10, 3, 0);
    defer ctx.deinit();
    const popup = try ctx.createLayer(4, 1, 0);

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-client-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    const thread = try std.Thread.spawn(.{}, serveOne, .{ &srv, alloc });
    errdefer thread.join();

    var client = try glyphwire.Client.connect(io, alloc, socket_path);
    errdefer client.deinit();

    {
        var b = client.batch();
        defer b.deinit();
        try b.setLayerVisible(popup, false);
        try b.setLayerSize(popup, 6, 2);
        try b.setLayerCellPosition(popup, 1, 2);
        try b.clear(.{ .layer = popup });
        try b.writeText("hi", .{ .layer = popup, .row = 0, .col = 0 });
        try b.setCursor(1, 0, .{ .layer = popup });
        try b.writeText("x", .{ .layer = popup });
        try b.setLayerVisible(popup, true);
        var results = try b.send();
        results.deinit();
    }

    client.deinit();
    thread.join();

    const layer = ctx.layerPtr(popup).?;
    try testz.expectEqual(layer.width, 6);
    try testz.expectEqual(layer.height, 2);
    try testz.expectTrue(layer.visible);
    try testz.expectEqual(layer.pos_cells.?.row, 1);
    try testz.expectEqual(layer.pos_cells.?.col, 2);
    try testz.expectEqualStr("h", layer.cell(0, 0).grapheme());
    try testz.expectEqualStr("i", layer.cell(0, 1).grapheme());
    try testz.expectEqualStr("x", layer.cell(1, 0).grapheme());
    // The root layer never saw any of it.
    try testz.expectEqualStr("", ctx.root.cell(0, 0).grapheme());
    try testz.expectEqualStr("", ctx.root.cell(1, 0).grapheme());
}

/// Ops that were `Client`-only before `client_ops.Ops` gave `Batch` every
/// notification apply from a batch too, and `moveContent` with a null
/// layer scrolls the root.
pub fn clientBatchSharesEveryNotificationOpTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 10, 3, 0);
    defer ctx.deinit();
    const pane = try ctx.createLayer(4, 1, 0);

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-client-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    const thread = try std.Thread.spawn(.{}, serveOne, .{ &srv, alloc });
    errdefer thread.join();

    var client = try glyphwire.Client.connect(io, alloc, socket_path);
    errdefer client.deinit();

    try client.writeText("a", .{ .row = 1, .col = 0 });
    {
        var b = client.batch();
        defer b.deinit();
        try b.setLayerPtyMode(pane, true);
        try b.setCaretVisible(false);
        try b.moveContent(null, null, null, 1, .up);
        var results = try b.send();
        results.deinit();
    }

    client.deinit();
    thread.join();

    try testz.expectTrue(ctx.layerPtr(pane).?.pty_mode);
    try testz.expectFalse(ctx.caret_visible);
    try testz.expectEqualStr("a", ctx.root.cell(0, 0).grapheme());
    try testz.expectEqualStr("", ctx.root.cell(1, 0).grapheme());
}

/// `BatchResults` finds each slot's response by index when nothing
/// failed, and still finds it when a failed sub-message was dropped from
/// the reply and shifted every later response down one.
pub fn clientBatchResultsSurviveAFailedSubRequestTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 10, 3, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-client-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    const thread = try std.Thread.spawn(.{}, serveOne, .{ &srv, alloc });
    errdefer thread.join();

    var client = try glyphwire.Client.connect(io, alloc, socket_path);
    errdefer client.deinit();

    var a_handle: glyphwire.MetadataHandle = @enumFromInt(0);
    var c_handle: glyphwire.MetadataHandle = @enumFromInt(0);
    {
        var b = client.batch();
        defer b.deinit();
        const a = try b.createMetadata("\"a\"");
        // No such layer: fails server-side and leaves no response.
        const bad = try b.request("get_metadata", .{ .layer = @as(glyphwire.LayerHandle, @enumFromInt(999)), .row = 0, .col = 0 });
        const c = try b.createMetadata("\"c\"");
        var results = try b.send();
        defer results.deinit();

        a_handle = try results.metadataHandle(a);
        try testz.expectError(results.metadataHandle(bad), error.BatchResultMissing);
        c_handle = try results.metadataHandle(c);
    }

    client.deinit();
    thread.join();

    try testz.expectEqualStr("\"a\"", ctx.metadataJson(a_handle).?);
    try testz.expectEqualStr("\"c\"", ctx.metadataJson(c_handle).?);
}

/// Exercises the full client-library path (not just the raw-socket
/// dispatch-level version in server_tests.zig): a subscribed
/// `InputListener` on one connection receives what a `Client` on another
/// connection reports, via the real background reader thread.
pub fn inputListenerReceivesReportedInputTest(_: std.Io, alloc: std.mem.Allocator) !void {
    // See e2e_tests.zig's comment: testz's default Io (global_single_threaded)
    // has deliberate limitations beyond just its failing allocator. This
    // test needs a real Io backing genuine cross-thread synchronization
    // (Io.Mutex contention between the broadcast and the connection
    // threads), so it builds its own instead of reusing the one testz passed in.
    var threaded: std.Io.Threaded = .init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-client-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    // Which of these two threads' acceptOne ends up serving the listener's
    // connection vs the reporter's is a race (both just call accept() on
    // the same listener). All four of these are `defer`, not plain
    // trailing statements: this test's remaining assertions read only
    // `listener`'s mutex-guarded local cache (not `ctx` directly), so
    // unlike clientSetCursorThenWriteTextPositionsAtCursorTest there's no
    // ordering requirement forcing an explicit mid-function close/join --
    // but an early `try` failure below still must not leave any of these
    // running against this function's about-to-be-invalid stack and
    // per-test allocator. That's exactly what happened before this was
    // fixed: an assertion failure here left thread1/thread2 orphaned,
    // and they went on to corrupt an unrelated *later* test's memory
    // (segfaults/hangs that didn't point back to their real cause).
    const thread1 = try std.Thread.spawn(.{}, serveOne, .{ &srv, alloc });
    defer thread1.join();
    const thread2 = try std.Thread.spawn(.{}, serveOne, .{ &srv, alloc });
    defer thread2.join();

    const listener = try glyphwire.InputListener.connect(io, alloc, socket_path, &.{ .key, .mouse_button });
    defer listener.deinit();
    try testz.expectTrue(!listener.isKeyDown(.a));

    var reporter = try helpers.connectReporter(io, alloc, socket_path);
    defer reporter.deinit();
    try reporter.reportKey(.a, true);
    try reporter.reportMouseButton(.left, true, .{ .x = 12, .y = 34 }, .{ .row = 1, .col = 2 }, 0, 1);

    // The listener's background thread updates asynchronously, and the key
    // and mouse-button reports are two separate notifications -- polling
    // only until the first lands doesn't guarantee the second has too, so
    // wait for both.
    var attempts: usize = 0;
    while (!(listener.isKeyDown(.a) and listener.isMouseButtonDown(.left)) and attempts < 100) : (attempts += 1) {
        std.Io.sleep(io, .fromMilliseconds(10), .awake) catch {};
    }

    try testz.expectTrue(listener.isKeyDown(.a));
    try testz.expectTrue(listener.isMouseButtonDown(.left));
    try testz.expectEqual(listener.cursorCell().row, 1);
    try testz.expectEqual(listener.cursorCell().col, 2);
    try testz.expectEqual(listener.cursorPixel().x, 12);
    try testz.expectEqual(listener.cursorPixel().y, 34);
}

/// `isMouseButtonDown`/`cursorCell` (above) are level state -- this proves
/// the edge events on the queue (`next` -> `Event.mouse_button`) a click
/// handler (glyphwire-shell's mouse-driven auto-cd) actually needs also
/// get queued, with both the press and the release as distinct events in
/// order.
pub fn inputListenerQueuesMouseButtonEventsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var threaded: std.Io.Threaded = .init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-client-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    const thread1 = try std.Thread.spawn(.{}, serveOne, .{ &srv, alloc });
    defer thread1.join();
    const thread2 = try std.Thread.spawn(.{}, serveOne, .{ &srv, alloc });
    defer thread2.join();

    const listener = try glyphwire.InputListener.connect(io, alloc, socket_path, &.{.mouse_button});
    defer listener.deinit();

    var reporter = try helpers.connectReporter(io, alloc, socket_path);
    defer reporter.deinit();
    try reporter.reportMouseButton(.left, true, .{ .x = 5, .y = 9 }, .{ .row = 2, .col = 3 }, 0, 1);
    try reporter.reportMouseButton(.left, false, .{ .x = 5, .y = 9 }, .{ .row = 2, .col = 3 }, 0, 1);

    const timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(2000), .clock = .awake } };
    const press = (try listener.next(timeout)) orelse return error.TestUnexpectedResult;
    defer press.deinit(alloc);
    try testz.expectTrue(press == .mouse_button);
    try testz.expectEqual(press.mouse_button.button, .left);
    try testz.expectTrue(press.mouse_button.pressed);
    try testz.expectEqual(press.mouse_button.cell.row, 2);
    try testz.expectEqual(press.mouse_button.cell.col, 3);

    const release = (try listener.next(timeout)) orelse return error.TestUnexpectedResult;
    defer release.deinit(alloc);
    try testz.expectTrue(release == .mouse_button);
    try testz.expectTrue(!release.mouse_button.pressed);
}

/// The `text` stream: a `Client.reportText` on one connection reaches a
/// `"text"`-subscribed `InputListener` on another as a queued `TextEvent`,
/// with a multi-byte (CJK) payload intact -- the whole point of the
/// separate stream, since that grapheme is not derivable from a key name.
pub fn inputListenerQueuesTextEventsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var threaded: std.Io.Threaded = .init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-client-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    const thread1 = try std.Thread.spawn(.{}, serveOne, .{ &srv, alloc });
    defer thread1.join();
    const thread2 = try std.Thread.spawn(.{}, serveOne, .{ &srv, alloc });
    defer thread2.join();

    const listener = try glyphwire.InputListener.connect(io, alloc, socket_path, &.{.text});
    defer listener.deinit();

    var reporter = try helpers.connectReporter(io, alloc, socket_path);
    defer reporter.deinit();
    try reporter.reportText("a\u{3042}b"); // "a", HIRAGANA A, "b"

    const ev = (try listener.next(.{ .duration = .{ .raw = .fromMilliseconds(2000), .clock = .awake } })) orelse
        return error.TestUnexpectedResult;
    defer ev.deinit(alloc);
    try testz.expectTrue(ev == .text);
    try testz.expectEqualStr(ev.text.text, "a\u{3042}b");
}

/// `InputListener.next`: one ordered queue across streams, key events
/// carrying the modifiers held when they were generated (not when they
/// are consumed), and a `resize` waking the waiter like any keystroke.
pub fn inputListenerNextKeepsOrderAndEventTimeModsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var threaded: std.Io.Threaded = .init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-client-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    const thread1 = try std.Thread.spawn(.{}, serveOne, .{ &srv, alloc });
    defer thread1.join();
    const thread2 = try std.Thread.spawn(.{}, serveOne, .{ &srv, alloc });
    defer thread2.join();

    const listener = try glyphwire.InputListener.connect(io, alloc, socket_path, &.{ .key, .text, .resize });
    defer listener.deinit();

    var reporter = try helpers.connectReporter(io, alloc, socket_path);
    defer reporter.deinit();
    // A fast Ctrl+W, fully released before anything is consumed.
    try reporter.reportKey(.left_control, true);
    try reporter.reportKey(.w, true);
    try reporter.reportKey(.w, false);
    try reporter.reportKey(.left_control, false);
    try reporter.reportText("x");

    const timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(2000), .clock = .awake } };
    const Expect = struct { key: glyphwire.Key, pressed: bool, ctrl: bool };
    const keys = [_]Expect{
        .{ .key = .left_control, .pressed = true, .ctrl = true },
        .{ .key = .w, .pressed = true, .ctrl = true },
        .{ .key = .w, .pressed = false, .ctrl = true },
        .{ .key = .left_control, .pressed = false, .ctrl = false },
    };
    for (keys) |want| {
        const ev = (try listener.next(timeout)) orelse return error.TestUnexpectedResult;
        defer ev.deinit(alloc);
        try testz.expectTrue(ev == .key);
        try testz.expectEqual(ev.key.key, want.key);
        try testz.expectEqual(ev.key.pressed, want.pressed);
        try testz.expectEqual(ev.key.ctrl(), want.ctrl);
    }
    // By now the live down-set says Ctrl is up -- the race the event's own
    // `mods` exists to avoid.
    try testz.expectTrue(!listener.isKeyDown(.left_control));

    {
        const ev = (try listener.next(timeout)) orelse return error.TestUnexpectedResult;
        defer ev.deinit(alloc);
        try testz.expectTrue(ev == .text);
        try testz.expectEqualStr(ev.text.text, "x");
    }

    try srv.reportResize(alloc, 100, 30);
    const ev = (try listener.next(timeout)) orelse return error.TestUnexpectedResult;
    defer ev.deinit(alloc);
    try testz.expectTrue(ev == .resize);
    try testz.expectEqual(ev.resize.cols, 100);
    // The context's cell metrics ride along (the defaults here).
    try testz.expectEqual(ev.resize.cell.w, 12);
    try testz.expectEqual(ev.resize.cell.h, 12);
    try testz.expectEqual(listener.size().?.rows, 30);
}

pub fn inputListenerBatchWaitsOnceThenPollsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var threaded: std.Io.Threaded = .init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-client-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    const thread1 = try std.Thread.spawn(.{}, serveOne, .{ &srv, alloc });
    defer thread1.join();
    const thread2 = try std.Thread.spawn(.{}, serveOne, .{ &srv, alloc });
    defer thread2.join();

    const listener = try glyphwire.InputListener.connect(io, alloc, socket_path, &.{.text});
    defer listener.deinit();

    // Nothing queued: a poll batch is empty at once, and a waiting batch
    // gives up after its timeout.
    {
        var events = listener.pollDrain();
        try testz.expectTrue((try events.next()) == null);
        try testz.expectEqual(events.taken, 0);
    }
    {
        var events = listener.drain(.{ .duration = .{ .raw = .fromMilliseconds(20), .clock = .awake } });
        try testz.expectTrue((try events.next()) == null);
        try testz.expectEqual(events.taken, 0);
    }

    var reporter = try helpers.connectReporter(io, alloc, socket_path);
    defer reporter.deinit();
    try reporter.reportText("x");

    // The first `next` waits for it; the second only polls.
    var events = listener.drain(.{ .duration = .{ .raw = .fromMilliseconds(2000), .clock = .awake } });
    const ev = (try events.next()) orelse return error.TestUnexpectedResult;
    defer ev.deinit(alloc);
    try testz.expectEqualStr(ev.text.text, "x");
    try testz.expectTrue((try events.next()) == null);
    try testz.expectEqual(events.taken, 1);
}

/// A minimal byte stream `pngDimensions` accepts -- see core_tests.zig's
/// identical fixture. Exercises `Client.loadImage` over a real socket, the
/// one path that needs the binary side-channel's raw-byte framing (see
/// wire.zig's `readRaw`/`takeRaw`) rather than plain JSON-RPC frames.
fn fakePngBytes(width: u32, height: u32) [24]u8 {
    var bytes: [24]u8 = undefined;
    @memcpy(bytes[0..8], &[_]u8{ 0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n' });
    std.mem.writeInt(u32, bytes[8..12], 13, .big);
    @memcpy(bytes[12..16], "IHDR");
    std.mem.writeInt(u32, bytes[16..20], width, .big);
    std.mem.writeInt(u32, bytes[20..24], height, .big);
    return bytes;
}

/// The same session driven by a JSON client and then a MessagePack one:
/// writes, a request-form batch, an image load (side-channel on JSON,
/// inline `bin` on MessagePack) and a `get_cells` read-back must agree.
pub fn clientSpeaksBothWireFormatsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 10, 4, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-client-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    for ([_]glyphwire.wire.Format{ .json, .msgpack }, 0..) |format, row| {
        const thread = try std.Thread.spawn(.{}, serveOne, .{ &srv, alloc });
        defer thread.join();

        var client = try glyphwire.Client.connectAs(io, alloc, socket_path, format);
        defer client.deinit();

        try client.setCursor(row, 0, .{});
        try client.writeText(@tagName(format), .{});

        var b = client.batch();
        defer b.deinit();
        const slot = try b.createMetadata("{\"k\":1}");
        try b.writeText("!", .{});
        var results = try b.send();
        defer results.deinit();
        const meta = try results.metadataHandle(slot);
        try testz.expectEqualStr(ctx.metadataJson(meta).?, "{\"k\":1}");

        const png = fakePngBytes(24, 12);
        const handle = try client.loadImage("png", &png);
        const info = try client.getImageInfo(handle);
        try testz.expectEqual(info.width, 24);

        var snapshot = try client.getCells(.{});
        defer snapshot.deinit();
        try testz.expectEqualStr(snapshot.cellAt(row, 0).grapheme, @tagName(format)[0..1]);
        try testz.expectEqualStr(snapshot.cellAt(row, @tagName(format).len).grapheme, "!");
    }
}

pub fn clientLoadImageDrawImageRoundTripTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 10, 10, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-client-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    // Same connection makes every call below, so one acceptOne suffices --
    // see clientWriteTextThenGetCellsRoundTripTest.
    const thread = try std.Thread.spawn(.{}, serveOne, .{ &srv, alloc });
    defer thread.join();

    var client = try glyphwire.Client.connect(io, alloc, socket_path);
    defer client.deinit();

    const metrics = try client.getCellMetrics();
    try testz.expectEqual(metrics.w, 12);
    try testz.expectEqual(metrics.h, 12);

    // 24x12px = exactly a 2x1-cell span at the session's 12px cells.
    const png = fakePngBytes(24, 12);
    const handle = try client.loadImage("png", &png);
    try testz.expectEqual(@intFromEnum(handle), 1);

    const info = try client.getImageInfo(handle);
    try testz.expectEqual(info.width, 24);
    try testz.expectEqual(info.height, 12);

    try client.drawImage(handle, .{ .row = 0, .col = 0, .row_span = 1, .col_span = 2 });

    var snapshot = try client.getCells(.{});
    defer snapshot.deinit();

    const c00 = snapshot.cellAt(0, 0);
    try testz.expectTrue(c00.bg == null);
    try testz.expectEqual(c00.bg_image.?.handle, handle);
    try testz.expectEqual(c00.bg_image.?.offset_x, 0);
    try testz.expectEqual(c00.bg_image.?.scale, 1.0);

    const c01 = snapshot.cellAt(0, 1);
    try testz.expectEqual(c01.bg_image.?.offset_x, 12);

    // Sending a normal notification right after `load_image`'s raw
    // payload proves the decoder correctly resumed normal frame parsing
    // afterward, rather than the raw bytes bleeding into the next frame's
    // header -- see wire.zig's `takeRaw` leaving any excess buffered.
    try client.writeText("z", .{});
    const cursor = try client.getCursor(.{});
    try testz.expectEqual(cursor.col, 1);
}

/// `create_rect`/`update_rect`/`destroy_rect` over a real socket: a
/// rect has no cell representation (`get_cells` can't see it), so this
/// round-trips through the server and back only to confirm the wire
/// shapes actually connect end to end -- the field-level behavior is
/// covered in-process by dispatch_tests.zig.
pub fn clientCreateUpdateDestroyRectRoundTripTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 20, 10, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-client-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);
    const thread = try std.Thread.spawn(.{}, serveOne, .{ &srv, alloc });
    defer thread.join();

    var client = try glyphwire.Client.connect(io, alloc, socket_path);
    defer client.deinit();

    const handle = try client.createRect(null, .{
        .x = 5,
        .y = 5,
        .w = 20,
        .h = 10,
        .color = .{ .r = 255, .g = 0, .b = 0, .a = 255 },
        .line_width = 2,
        .filled = false,
    });
    try testz.expectEqual(@intFromEnum(handle), 1);

    try client.updateRect(handle, .{ .x = 15 });
    try client.destroyRect(handle);

    // Nothing above should have severed the connection -- a plain
    // notification still lands afterward.
    try client.writeText("ok", .{});
    const cursor = try client.getCursor(.{});
    try testz.expectEqual(cursor.col, 2);
}

/// `Client.setDropTarget`'s wire form -- null fields and all -- parses on
/// the server for every shape, and null clears it.
pub fn clientSetDropTargetRoundTripTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 20, 10, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-client-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);
    const thread = try std.Thread.spawn(.{}, serveOne, .{ &srv, alloc });
    defer thread.join();

    var client = try glyphwire.Client.connect(io, alloc, socket_path);
    defer client.deinit();

    try client.setDropTarget(null, .{ .insert = .{ .row = 0, .col = 7, .rows = 1 } });
    // A request after it: the notification has been applied by the time
    // its answer comes back.
    _ = try client.getCursor(.{});
    try testz.expectEqual(ctx.root.drop_target.?.insert.col, 7);

    try client.setDropTarget(null, .{ .cells = .{ .row = 1, .col = 2, .rows = 3, .cols = 4 } });
    _ = try client.getCursor(.{});
    try testz.expectEqual(ctx.root.drop_target.?.cells.cols, 4);

    try client.setDropTarget(null, .layer);
    _ = try client.getCursor(.{});
    try testz.expectTrue(ctx.root.drop_target.? == .layer);

    try client.setDropTarget(null, null);
    _ = try client.getCursor(.{});
    try testz.expectTrue(ctx.root.drop_target == null);
}

/// A request-form `Client.Batch` (it used a request adder) sends one
/// frame, reads one response, and hands back each sub-request's result
/// keyed by the slot it returned at add time.
pub fn clientBatchRequestFormReturnsSlottedResultsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 20, 4, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-client-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);
    const thread = try std.Thread.spawn(.{}, serveOne, .{ &srv, alloc });
    defer thread.join();

    var client = try glyphwire.Client.connect(io, alloc, socket_path);
    defer client.deinit();

    var b = client.batch();
    defer b.deinit();
    const slot_a = try b.createMetadata("{\"path\":\"/a\"}");
    try b.writeText("hi", .{});
    const slot_b = try b.createMetadata("{\"path\":\"/b\"}");
    var results = try b.send();
    defer results.deinit();

    const handle_a = try results.metadataHandle(slot_a);
    const handle_b = try results.metadataHandle(slot_b);
    try testz.expectTrue(handle_a != handle_b);
    try testz.expectEqualStr("{\"path\":\"/a\"}", ctx.metadataJson(handle_a).?);
    try testz.expectEqualStr("{\"path\":\"/b\"}", ctx.metadataJson(handle_b).?);

    // The batched `write_text` applied too.
    try testz.expectEqualStr("h", ctx.root.cell(0, 0).grapheme());
}

/// `Batch.sendSynced` returns only after the server has applied the batch:
/// by the time it is back, the frame's writes are on the grid.
pub fn clientBatchSendSyncedReturnsAfterApplyTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 20, 4, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-client-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);
    const thread = try std.Thread.spawn(.{}, serveOne, .{ &srv, alloc });
    defer thread.join();

    var client = try glyphwire.Client.connect(io, alloc, socket_path);
    defer client.deinit();

    var b = client.batch();
    defer b.deinit();
    try b.writeText("synced", .{ .row = 1, .col = 2 });
    var results = try b.sendSynced();
    results.deinit();

    try testz.expectEqualStr("s", ctx.root.cell(1, 2).grapheme());
    try testz.expectEqualStr("d", ctx.root.cell(1, 7).grapheme());
}

/// Batched `create_rect`/`update_rect`/`destroy_rect`: several rects in
/// one round trip, each handle resolved from its slot, and the updates
/// and destroys applied by the next batch.
pub fn clientBatchCreatesUpdatesAndDestroysRectsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 20, 4, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-client-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);
    const thread = try std.Thread.spawn(.{}, serveOne, .{ &srv, alloc });
    defer thread.join();

    var client = try glyphwire.Client.connect(io, alloc, socket_path);
    defer client.deinit();

    const red: glyphwire.Color = .{ .r = 255, .g = 0, .b = 0 };
    var b = client.batch();
    defer b.deinit();
    const slot_a = try b.createRect(null, .{ .x = 1, .y = 2, .w = 30, .h = 40, .color = red });
    const slot_b = try b.createRect(null, .{ .x = 5, .y = 6, .w = 7, .h = 8, .color = red, .filled = true });
    var results = try b.send();
    defer results.deinit();
    const a = try results.rectHandle(slot_a);
    const b_handle = try results.rectHandle(slot_b);
    try testz.expectTrue(a != b_handle);
    try testz.expectEqual(ctx.root.rects.count(), 2);

    var b2 = client.batch();
    defer b2.deinit();
    try b2.updateRect(a, .{ .x = 11 });
    try b2.destroyRect(b_handle);
    var results2 = try b2.send();
    results2.deinit();

    // A request after the notification batch, so it has been applied.
    _ = try client.getCursor(.{});
    try testz.expectEqual(ctx.root.rects.count(), 1);
    try testz.expectEqual(ctx.root.rects.get(a).?.x, 11);
    try testz.expectEqual(ctx.root.rects.get(a).?.w, 30);
}

/// A notification-form `Client.Batch` (no request adders) sends one
/// frame and returns immediately -- no response is read -- with every
/// sub-message applied in order.
pub fn clientBatchNotificationFormAppliesWithoutReplyTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 20, 4, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-client-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);
    const thread = try std.Thread.spawn(.{}, serveOne, .{ &srv, alloc });
    defer thread.join();

    var client = try glyphwire.Client.connect(io, alloc, socket_path);
    defer client.deinit();

    {
        var b = client.batch();
        defer b.deinit();
        try b.writeText("one", .{});
        try b.setCursor(2, 1, .{});
        try b.writeText("two", .{});
        var results = try b.send();
        results.deinit();
    }

    // A following request on the same connection still round-trips, so
    // `send` didn't leave an unread response frame on the socket.
    const cursor = try client.getCursor(.{});
    try testz.expectEqual(cursor.row, 2);
    try testz.expectEqual(cursor.col, 4);
    try testz.expectEqualStr("o", ctx.root.cell(0, 0).grapheme());
    try testz.expectEqualStr("t", ctx.root.cell(2, 1).grapheme());
}

/// `Batch.clear` wipes cells mid-batch, ordered with the surrounding
/// sub-messages: a `clear` then a `write_text` over the same row in one
/// batch leaves only the rewritten text. This is the primitive the
/// shell's prompt redraw leans on -- clear stale prompt rows, then
/// redraw over them, in one frame.
pub fn clientBatchClearThenRedrawInOneBatchTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 20, 4, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-client-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);
    const thread = try std.Thread.spawn(.{}, serveOne, .{ &srv, alloc });
    defer thread.join();

    var client = try glyphwire.Client.connect(io, alloc, socket_path);
    defer client.deinit();

    // Seed two rows outside the batch.
    try client.setCursor(0, 0, .{});
    try client.writeText("stale-left", .{});
    try client.setCursor(1, 0, .{});
    try client.writeText("keep-me", .{});

    {
        var b = client.batch();
        defer b.deinit();
        // Wipe just row 0, then redraw a shorter string over it.
        try b.clear(.{ .rows = 1 });
        try b.setCursor(0, 0, .{});
        try b.writeText("new", .{});
        var results = try b.send();
        results.deinit();
    }

    // A round trip forces the server to have applied the notification-form
    // batch before the assertions read `ctx.root` directly.
    _ = try client.getCursor(.{});

    // Row 0: cleared then partly rewritten; the old tail is gone.
    try testz.expectEqualStr(ctx.root.cell(0, 0).grapheme(), "n");
    try testz.expectEqualStr(ctx.root.cell(0, 4).grapheme(), "");
    // Row 1: untouched by a single-row clear.
    try testz.expectEqualStr(ctx.root.cell(1, 0).grapheme(), "k");
}

/// `Client`'s selection and clipboard methods round-trip over a real
/// socket: set a selection, read its text back, then set/get the
/// clipboard.
pub fn clientSelectionAndClipboardRoundTripTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 20, 4, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-client-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);
    const thread = try std.Thread.spawn(.{}, serveOne, .{ &srv, alloc });
    defer thread.join();

    var client = try glyphwire.Client.connect(io, alloc, socket_path);
    defer client.deinit();

    try client.writeText("hello world", .{});

    const none = try client.getSelection(null);
    try testz.expectTrue(!none.active);

    try client.setSelection(null, .{ .above = 0, .col = 0 }, .{ .above = 0, .col = 5 });
    const some = try client.getSelection(null);
    try testz.expectTrue(some.active);
    try testz.expectEqual(some.active_end.?.col, 5);

    const sel_text = try client.getSelectionText(null);
    defer alloc.free(sel_text);
    try testz.expectEqualStr("hello", sel_text);

    try client.clearSelection(null);
    const cleared = try client.getSelection(null);
    try testz.expectTrue(!cleared.active);

    try client.setClipboard("board contents");
    const clip = try client.getClipboard();
    defer alloc.free(clip);
    try testz.expectEqualStr("board contents", clip);
}

/// A layer created over a connection is culled when that connection
/// closes without `destroy_layer` -- the crash-recovery path that keeps
/// a dead program's layers off the host's screen. Joining the server
/// thread is the barrier: `acceptOne` only returns once `serveConnection`
/// has fully unwound, and the disconnect cull runs in that unwind, so the
/// assertion afterward is race-free.
pub fn clientLayerCulledWhenCreatorDisconnectsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 10, 3, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-client-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    const thread = try std.Thread.spawn(.{}, serveOne, .{ &srv, alloc });
    errdefer thread.join();

    {
        var client = try glyphwire.Client.connect(io, alloc, socket_path);
        errdefer client.deinit();

        const h = try client.createLayer(6, 2, 0);
        try testz.expectEqual(@intFromEnum(h), 1);

        // The program dies without cleaning up after itself.
        client.deinit();
    }

    thread.join();

    try testz.expectEqual(ctx.layers.count(), 0);
    try testz.expectTrue(ctx.layerPtr(@enumFromInt(1)) == null);
}

fn serveOne(server: *glyphwire.server.Server, alloc: std.mem.Allocator) void {
    server.acceptOne(alloc) catch |err| {
        std.debug.print("test server connection failed: {t}\n", .{err});
    };
}

/// `update_image` rides the same binary side-channel `load_image` does, so
/// this covers both that the raw payload lands on the right handle and
/// that the decoder resumes normal frame parsing afterwards -- then
/// `destroy_image` releases it. The `.cbz` page-reader shape, end to end.
pub fn clientUpdateImageThenDestroyImageRoundTripTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 10, 10, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-client-imgupd-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    const thread = try std.Thread.spawn(.{}, serveOne, .{ &srv, alloc });
    defer thread.join();

    var client = try glyphwire.Client.connect(io, alloc, socket_path);
    defer client.deinit();

    const first = fakePngBytes(24, 12);
    const handle = try client.loadImage("png", &first);
    try testz.expectEqual(@intFromEnum(handle), 1);

    // A different page, a different size: the handle is kept.
    const second = fakePngBytes(48, 24);
    const same = try client.updateImage(handle, "png", &second);
    try testz.expectEqual(same, handle);

    const info = try client.getImageInfo(handle);
    try testz.expectEqual(info.width, 48);
    try testz.expectEqual(info.height, 24);

    // A plain framed request right after the raw payload proves the
    // decoder resumed normal parsing -- same check the load test makes.
    try client.destroyImage(handle);
    var snapshot = try client.getCells(.{});
    defer snapshot.deinit();
    try testz.expectEqual(snapshot.rows(), 10);

    try testz.expectTrue(ctx.imageInfo(handle) == null);
}

/// A request the host refuses comes back as a JSON-RPC error on either
/// encoding, the `Client` turns it into `error.RemoteError` with the
/// host's name for it, and the connection carries on.
pub fn clientRequestErrorKeepsTheConnectionTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 10, 4, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-client-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    for ([_]glyphwire.wire.Format{ .json, .msgpack }) |format| {
        const thread = try std.Thread.spawn(.{}, serveOne, .{ &srv, alloc });
        defer thread.join();

        var client = try glyphwire.Client.connectAs(io, alloc, socket_path, format);
        defer client.deinit();

        try testz.expectError(client.getImageInfo(@enumFromInt(9999)), error.RemoteError);
        const e = glyphwire.client.lastRemoteError();
        try testz.expectEqualStr(e.name(), "UnknownImage");
        try testz.expectEqual(e.code, -32000);

        // Still connected: the next request is answered.
        try testz.expectEqual(try client.getRevision(), 0);
    }
}

/// A connection that presents no token can't read the screen, but can
/// make a context of its own and use that.
pub fn clientWithoutATokenSeesNothingTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 10, 4, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-client-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try glyphwire.server.Server.bind(io, &ctx, socket_path);
    glyphwire.client.noteContext(null, null);
    defer srv.deinit(alloc);
    try ctx.root.writeText("secret", .{ .r = 255, .g = 255, .b = 255, .a = 255 }, null);

    const thread = try std.Thread.spawn(.{}, serveOne, .{ &srv, alloc });
    defer thread.join();
    var client = try glyphwire.Client.connect(io, alloc, socket_path);
    defer client.deinit();

    try testz.expectError(client.getCells(.{}), error.RemoteError);
    try testz.expectEqualStr(glyphwire.client.lastRemoteError().name(), "ContextAccessDenied");

    const grant = try client.createContext(null, null, 0, false);
    try testz.expectEqualStr(&grant.token, &srv.session.contextToken(grant.context).?);
    var snapshot = try client.getCells(.{});
    defer snapshot.deinit();
    // Its own fresh context, not the "secret" underneath.
    try testz.expectEqualStr(snapshot.cellAt(0, 0).grapheme, "");
}

/// `applib.fullscreen.open` (review C4): one call leaves a program in a
/// context of its own, titled, caret off, root background set, with the
/// window's size and a theme to keep. `close` takes it down again.
pub fn fullscreenOpenSeatsAContextTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 40, 12, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-client-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    const thread1 = try std.Thread.spawn(.{}, serveOne, .{ &srv, alloc });
    defer thread1.join();
    const thread2 = try std.Thread.spawn(.{}, serveOne, .{ &srv, alloc });
    defer thread2.join();

    var client = try glyphwire.Client.connect(io, alloc, socket_path);
    defer client.deinit();
    const listener = try glyphwire.InputListener.connect(io, alloc, socket_path, &.{.key});
    defer listener.deinit();

    const bg = glyphwire.Color.role(.status_bg);
    const opened = try fullscreen.open(&client, listener, .{
        .title = "probe",
        .keep_theme = true,
        .root_background = bg,
    });
    try testz.expectEqual(opened.size.cols, 40);
    try testz.expectEqual(opened.size.rows, 12);
    try testz.expectTrue(opened.th != null);
    // The root background goes out last, as a notification.
    _ = try client.getSize();
    {
        const session_lock = srv.lockSession();
        defer session_lock.unlock();
        const c = srv.session.contextPtr(opened.grant.context) orelse return error.TestUnexpectedResult;
        try testz.expectEqualStr(c.title.items, "probe");
        try testz.expectTrue(!c.caret_visible);
        try testz.expectTrue(c.root.background != null and c.root.background.?.eql(bg));
    }

    opened.close(&client);
    // `destroy_context` is a notification; any request after it on the
    // same connection is answered only once it has been applied.
    _ = try client.getSize();
    const session_lock = srv.lockSession();
    defer session_lock.unlock();
    try testz.expectTrue(srv.session.contextPtr(opened.grant.context) == null);
}

/// Restores one environment variable the terminal check rewrites, so a
/// later test that spawns a child doesn't hand it this one's seat.
/// "Unset" comes back as empty, which every reader takes as unset.
const SavedEnv = struct {
    name: [:0]const u8,
    value: [256:0]u8 = @splat(0),

    fn save(name: [:0]const u8) SavedEnv {
        var s: SavedEnv = .{ .name = name };
        if (std.c.getenv(name.ptr)) |v| {
            const span = std.mem.span(v);
            const n = @min(span.len, s.value.len);
            @memcpy(s.value[0..n], span[0..n]);
        }
        return s;
    }

    fn restore(self: *const SavedEnv) void {
        _ = setenv(self.name.ptr, &self.value, 1);
    }

    extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
};

/// The pane bug a stray program caused: a glyphwire program started by
/// a plain terminal job, but not on its terminal (an agent's build, its
/// output on a pipe), inherited the job's context and drew over the
/// job. `connect` moves it onto a context of its own behind the one on
/// screen, and a context the program then makes itself takes that one's
/// place, behind too.
pub fn clientOffTheJobsTerminalGetsAContextBehindTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 20, 6, 300);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-client-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);
    defer glyphwire.client.noteContext(null, null);

    const saved = [_]SavedEnv{ .save("GLYPHWIRE_CTX"), .save("GLYPHWIRE_TOKEN"), .save("GLYPHWIRE_LAYER"), .save(glyphwire.client.terminal_tty_env) };
    defer for (&saved) |*s| s.restore();

    var env: std.process.Environ.Map = .init(alloc);
    defer env.deinit();
    try helpers.putSessionEnv(&env, "unused");
    try env.put(glyphwire.client.terminal_tty_env, "/dev/pts/glyphwire-test-no-such-terminal");
    glyphwire.client.noteContextFromEnviron(&env);

    const thread = try std.Thread.spawn(.{}, serveOne, .{ &srv, alloc });
    defer thread.join();
    var client = try glyphwire.Client.connect(io, alloc, socket_path);
    defer client.deinit();

    const session = &srv.session;
    const stand_in = glyphwire.client.processContext().?;
    try testz.expectTrue(stand_in != glyphwire.root_context_handle);
    try testz.expectEqual(client.stand_in, stand_in);
    // Behind: the root is still what the pane shows.
    try client.sync();
    try testz.expectEqual(session.focusedContextHandle(), glyphwire.root_context_handle);
    try testz.expectEqual(session.contextPtr(stand_in).?.root.scrollback_rows, 300);
    try testz.expectEqualStr(std.mem.span(std.c.getenv(glyphwire.client.terminal_tty_env).?), "");

    // Its own context replaces the stand-in, still behind.
    const grant = try client.createContext(null, null, 0, false);
    try client.sync();
    try testz.expectEqual(glyphwire.client.processContext().?, grant.context);
    try testz.expectEqual(client.stand_in, null);
    try testz.expectTrue(session.contextPtr(stand_in) == null);
    try testz.expectEqual(session.focusedContextHandle(), glyphwire.root_context_handle);
    const stack = session.paneStack(glyphwire.root_pane_handle).?;
    try testz.expectEqual(stack[stack.len - 1], glyphwire.root_context_handle);
}

/// A program on the job's terminal (one of fds 0-2 is it) stays on the
/// job's context and draws inline, as `gw-ls` typed into a shell does.
/// The test's own stderr stands in for the terminal: the check compares
/// whatever `/proc/self/fd/2` names.
pub fn clientOnTheJobsTerminalStaysInlineTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 20, 6, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-client-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);
    defer glyphwire.client.noteContext(null, null);

    const saved = [_]SavedEnv{ .save("GLYPHWIRE_CTX"), .save("GLYPHWIRE_TOKEN"), .save("GLYPHWIRE_LAYER"), .save(glyphwire.client.terminal_tty_env) };
    defer for (&saved) |*s| s.restore();

    var link_buf: [256]u8 = undefined;
    const n = try std.Io.Dir.readLinkAbsolute(io, "/proc/self/fd/2", &link_buf);
    var env: std.process.Environ.Map = .init(alloc);
    defer env.deinit();
    try helpers.putSessionEnv(&env, "unused");
    try env.put(glyphwire.client.terminal_tty_env, link_buf[0..n]);
    glyphwire.client.noteContextFromEnviron(&env);

    const thread = try std.Thread.spawn(.{}, serveOne, .{ &srv, alloc });
    defer thread.join();
    var client = try glyphwire.Client.connect(io, alloc, socket_path);
    defer client.deinit();

    try client.sync();
    try testz.expectEqual(glyphwire.client.processContext().?, glyphwire.root_context_handle);
    try testz.expectEqual(client.stand_in, null);
    try testz.expectEqual(srv.session.paneStack(glyphwire.root_pane_handle).?.len, 1);
}
