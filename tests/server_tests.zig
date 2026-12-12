// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

const std = @import("std");
const testz = @import("testz");
const glyphwire = @import("glyphwire");
const helpers = @import("session_helpers.zig");
const wire = glyphwire.wire;

fn serveConnections(server: *glyphwire.server.Server, alloc: std.mem.Allocator, count: usize) void {
    var i: usize = 0;
    while (i < count) : (i += 1) {
        server.acceptOne(alloc) catch |err| {
            std.debug.print("test server connection failed: {t}\n", .{err});
            return;
        };
    }
}

/// Connects and attaches to the root context with the token the test
/// noted after binding its server (`glyphwire.client.noteContext`), as
/// every real client does from its environment -- without it the server
/// refuses everything a raw connection sends.
fn connectAttached(io: std.Io, addr: std.Io.net.UnixAddress) !std.Io.net.Stream {
    var stream = try addr.connect(io);
    errdefer stream.close(io);
    const token = glyphwire.client.processToken() orelse return stream;
    var body_buf: [160]u8 = undefined;
    const body = try std.fmt.bufPrint(&body_buf,
        \\{{"jsonrpc":"2.0","method":"attach_context","params":{{"context":0,"token":"{s}"}}}}
    , .{&token});
    var write_buf: [256]u8 = undefined;
    var w = stream.writer(io, &write_buf);
    try wire.writeFrame(&w.interface, body);
    try w.interface.flush();
    return stream;
}

fn sendMessage(io: std.Io, socket_path: []const u8, body: []const u8) !void {
    const addr = try std.Io.net.UnixAddress.init(socket_path);
    var stream = try connectAttached(io, addr);
    defer stream.close(io);

    var write_buf: [4096]u8 = undefined;
    var w = stream.writer(io, &write_buf);
    try wire.writeFrame(&w.interface, body);
    try w.interface.flush();
}

/// Sends `body` and reads back exactly one framed response.
fn requestMessage(io: std.Io, alloc: std.mem.Allocator, socket_path: []const u8, body: []const u8) ![]u8 {
    const addr = try std.Io.net.UnixAddress.init(socket_path);
    var stream = try connectAttached(io, addr);
    defer stream.close(io);

    var write_buf: [4096]u8 = undefined;
    var w = stream.writer(io, &write_buf);
    try wire.writeFrame(&w.interface, body);
    try w.interface.flush();

    var decoder: wire.FrameDecoder = .{};
    defer decoder.deinit(alloc);

    return try readOneFrame(io, alloc, &stream, &decoder);
}

/// Reads exactly one framed body off an already-connected `stream`, using
/// (and potentially leaving buffered bytes in) a caller-owned `decoder` --
/// unlike `requestMessage`, meant for a connection multiple frames are
/// read from over its lifetime (e.g. a subscribe ack followed later by a
/// broadcast notification on the same connection).
fn readOneFrame(io: std.Io, alloc: std.mem.Allocator, stream: *std.Io.net.Stream, decoder: *wire.FrameDecoder) ![]u8 {
    if (try decoder.next(alloc)) |body| return body;

    var read_buf: [4096]u8 = undefined;
    while (true) {
        var data: [1][]u8 = .{&read_buf};
        const n = try glyphwire.readSome(stream.*, io, &data);
        if (n == 0) return error.ConnectionClosedBeforeResponse;

        try decoder.feed(alloc, read_buf[0..n]);
        if (try decoder.next(alloc)) |body| return body;
    }
}

fn acceptOnce(server: *glyphwire.server.Server, alloc: std.mem.Allocator) void {
    server.acceptOne(alloc) catch |err| {
        std.debug.print("test server connection failed: {t}\n", .{err});
    };
}

pub fn socketWriteTextThenGetPropertyRoundTripTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    // Two client connections are expected: one to write "hello", a second
    // to inspect the resulting cursor. Both are served to completion
    // before this call returns.
    const thread = try std.Thread.spawn(.{}, serveConnections, .{ &srv, alloc, @as(usize, 2) });
    defer thread.join();

    try sendMessage(io, socket_path,
        \\{"jsonrpc":"2.0","method":"write_text","params":{"text":"hello"}}
    );

    const response_body = try requestMessage(io, alloc, socket_path,
        \\{"jsonrpc":"2.0","id":1,"method":"get_property","params":{"property":"cursor"}}
    );
    defer alloc.free(response_body);

    const Response = struct {
        id: i64,
        result: struct { row: usize, col: usize },
    };
    const parsed = try std.json.parseFromSlice(Response, alloc, response_body, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();

    try testz.expectEqual(parsed.value.id, 1);
    try testz.expectEqual(parsed.value.result.row, 0);
    try testz.expectEqual(parsed.value.result.col, 5);

    // Confirm the actual core state, not just what the response claims.
    try testz.expectEqualStr("h", ctx.root.cell(0, 0).grapheme());
    try testz.expectEqualStr("o", ctx.root.cell(0, 4).grapheme());
}

/// Proves concurrent connections and the subscribe/broadcast fan-out work
/// together: connection A subscribes to "key" events and stays open;
/// connection B (simulating glyphwire-host) reports a key press; A
/// receives the resulting key_down notification on its still-open
/// connection, not by polling.
pub fn subscribedConnectionReceivesBroadcastKeyEventTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-broadcast-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    // Two genuinely concurrent connections need two threads each blocked
    // in their own acceptOne -- unlike serveConnections above, which
    // serves connections to completion one at a time on a single thread.
    const thread_a = try std.Thread.spawn(.{}, acceptOnce, .{ &srv, alloc });
    const thread_b = try std.Thread.spawn(.{}, acceptOnce, .{ &srv, alloc });
    defer thread_a.join();
    defer thread_b.join();

    const addr = try std.Io.net.UnixAddress.init(socket_path);

    var stream_a = try connectAttached(io, addr);
    defer stream_a.close(io);
    var decoder_a: wire.FrameDecoder = .{};
    defer decoder_a.deinit(alloc);

    var write_buf_a: [4096]u8 = undefined;
    var wa = stream_a.writer(io, &write_buf_a);
    try wire.writeFrame(&wa.interface,
        \\{"jsonrpc":"2.0","id":1,"method":"subscribe","params":{"events":["key"]}}
    );
    try wa.interface.flush();

    // Wait for the subscribe ack before B reports anything, so the
    // subscription is guaranteed to be in effect first.
    const ack = try readOneFrame(io, alloc, &stream_a, &decoder_a);
    alloc.free(ack);

    var stream_b = try connectAttached(io, addr);
    var write_buf_b: [4096]u8 = undefined;
    var wb = stream_b.writer(io, &write_buf_b);
    // Synthetic input over a socket is the window manager's to send.
    try wire.writeFrame(&wb.interface,
        \\{"jsonrpc":"2.0","id":1,"method":"request_role","params":{"role":"window_manager"}}
    );
    try wb.interface.flush();
    var decoder_b: wire.FrameDecoder = .{};
    defer decoder_b.deinit(alloc);
    const granted = try readOneFrame(io, alloc, &stream_b, &decoder_b);
    alloc.free(granted);
    try wire.writeFrame(&wb.interface,
        \\{"jsonrpc":"2.0","method":"report_key","params":{"key":"a","pressed":true}}
    );
    try wb.interface.flush();
    stream_b.close(io);

    const notif_body = try readOneFrame(io, alloc, &stream_a, &decoder_a);
    defer alloc.free(notif_body);

    const Notification = struct {
        method: []const u8,
        params: struct { key: []const u8 },
    };
    const parsed = try std.json.parseFromSlice(Notification, alloc, notif_body, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();

    try testz.expectEqualStr("key_down", parsed.value.method);
    try testz.expectEqualStr("a", parsed.value.params.key);
    try testz.expectTrue(srv.session.input.isKeyDown(.a));
}

/// `Server.reportResize` (the in-process path glyphwire-host calls when
/// its window changes size) resizes the context's root layer and pushes
/// a `resize` notification to a connection subscribed to `"resize"`.
pub fn reportResizeResizesRootAndBroadcastsToSubscribersTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-resize-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    const accept_thread = try std.Thread.spawn(.{}, acceptOnce, .{ &srv, alloc });
    defer accept_thread.join();

    const addr = try std.Io.net.UnixAddress.init(socket_path);
    var stream = try connectAttached(io, addr);
    defer stream.close(io);
    var decoder: wire.FrameDecoder = .{};
    defer decoder.deinit(alloc);

    var write_buf: [4096]u8 = undefined;
    var w = stream.writer(io, &write_buf);
    try wire.writeFrame(&w.interface,
        \\{"jsonrpc":"2.0","id":1,"method":"subscribe","params":{"events":["resize"]}}
    );
    try w.interface.flush();

    // Wait for the subscribe ack so the subscription is in effect before
    // the resize is reported.
    const ack = try readOneFrame(io, alloc, &stream, &decoder);
    alloc.free(ack);

    try srv.reportResize(alloc, 100, 30);

    const notif_body = try readOneFrame(io, alloc, &stream, &decoder);
    defer alloc.free(notif_body);

    const Notification = struct {
        method: []const u8,
        params: struct { cols: usize, rows: usize },
    };
    const parsed = try std.json.parseFromSlice(Notification, alloc, notif_body, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();

    try testz.expectEqualStr("resize", parsed.value.method);
    try testz.expectEqual(parsed.value.params.cols, 100);
    try testz.expectEqual(parsed.value.params.rows, 30);
    try testz.expectEqual(ctx.root.width, 100);
    try testz.expectEqual(ctx.root.height, 30);
}

/// `Server.reportFontStep` (glyphwire-host's Ctrl+-/Ctrl++) always sends
/// a `resize`, even over an unchanged grid, since the cells themselves
/// changed; and it catches a backgrounded context up on both the new
/// metrics and the new size, telling that context's client too.
pub fn reportFontStepAlwaysResizesAndCatchesUpBackgroundContextsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-fontstep-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    const accept_thread = try std.Thread.spawn(.{}, acceptOnce, .{ &srv, alloc });
    defer accept_thread.join();

    const addr = try std.Io.net.UnixAddress.init(socket_path);
    var stream = try connectAttached(io, addr);
    defer stream.close(io);
    var decoder: wire.FrameDecoder = .{};
    defer decoder.deinit(alloc);

    var write_buf: [4096]u8 = undefined;
    var w = stream.writer(io, &write_buf);
    try wire.writeFrame(&w.interface,
        \\{"jsonrpc":"2.0","id":1,"method":"subscribe","params":{"events":["resize"]}}
    );
    try w.interface.flush();
    const ack = try readOneFrame(io, alloc, &stream, &decoder);
    alloc.free(ack);

    const Notification = struct {
        method: []const u8,
        params: struct { cols: usize, rows: usize },
    };

    // Same cell count as before: still announced.
    try srv.reportFontStep(alloc, glyphwire.root_tree_handle, 11, 22, 80, 24);
    {
        const body = try readOneFrame(io, alloc, &stream, &decoder);
        defer alloc.free(body);
        const parsed = try std.json.parseFromSlice(Notification, alloc, body, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        try testz.expectEqualStr("resize", parsed.value.method);
        try testz.expectEqual(parsed.value.params.cols, 80);
        try testz.expectEqual(parsed.value.params.rows, 24);
    }
    try testz.expectEqual(ctx.cell_px_w, 11);
    try testz.expectEqual(ctx.cell_px_h, 22);

    // A second context on top of the same pane backgrounds the first,
    // which is the one this connection draws into.
    const top = try srv.session.createContext(glyphwire.root_pane_handle, null, null, 0);

    try srv.reportFontStep(alloc, glyphwire.root_tree_handle, 8, 16, 100, 30);
    {
        const body = try readOneFrame(io, alloc, &stream, &decoder);
        defer alloc.free(body);
        const parsed = try std.json.parseFromSlice(Notification, alloc, body, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        try testz.expectEqualStr("resize", parsed.value.method);
        try testz.expectEqual(parsed.value.params.cols, 100);
        try testz.expectEqual(parsed.value.params.rows, 30);
    }
    try testz.expectEqual(ctx.root.width, 100);
    try testz.expectEqual(ctx.root.height, 30);
    try testz.expectEqual(ctx.cell_px_w, 8);
    try testz.expectEqual(ctx.cell_px_h, 16);

    const top_ctx = srv.session.contextPtr(top) orelse return error.TestExpectedContext;
    try testz.expectEqual(top_ctx.root.width, 100);
    try testz.expectEqual(top_ctx.root.height, 30);
    try testz.expectEqual(top_ctx.cell_px_w, 8);
    try testz.expectEqual(top_ctx.cell_px_h, 16);
}

/// `Server.reportScroll` (the in-process path glyphwire-host's mouse
/// wheel / scrollbar call) moves the root layer's scrollback view offset
/// and pushes a `scroll` notification to a `"scroll"` subscriber.
pub fn reportScrollMovesViewOffsetAndBroadcastsToSubscribersTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 4, 2, 5);
    defer ctx.deinit();
    // 3 rows of content over a 2-tall viewport => history_len 1.
    try ctx.root.writeText("aaaabbbbcccc", glyphwire.default_style.fg, glyphwire.default_style.bg);

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-scroll-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    const accept_thread = try std.Thread.spawn(.{}, acceptOnce, .{ &srv, alloc });
    defer accept_thread.join();

    const addr = try std.Io.net.UnixAddress.init(socket_path);
    var stream = try connectAttached(io, addr);
    defer stream.close(io);
    var decoder: wire.FrameDecoder = .{};
    defer decoder.deinit(alloc);

    var write_buf: [4096]u8 = undefined;
    var w = stream.writer(io, &write_buf);
    try wire.writeFrame(&w.interface,
        \\{"jsonrpc":"2.0","id":1,"method":"subscribe","params":{"events":["scroll"]}}
    );
    try w.interface.flush();

    const ack = try readOneFrame(io, alloc, &stream, &decoder);
    alloc.free(ack);

    // delta past history clamps to history_len (1).
    try srv.reportScroll(alloc, null, 9);

    const notif_body = try readOneFrame(io, alloc, &stream, &decoder);
    defer alloc.free(notif_body);

    const Notification = struct {
        method: []const u8,
        params: struct { offset: usize, max: usize },
    };
    const parsed = try std.json.parseFromSlice(Notification, alloc, notif_body, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();

    try testz.expectEqualStr("scroll", parsed.value.method);
    try testz.expectEqual(parsed.value.params.offset, 1);
    try testz.expectEqual(parsed.value.params.max, 1);
    try testz.expectEqual(ctx.root.view_scroll, 1);
}

/// `reportLayerScroll` is the pane-ring counterpart of `reportScroll`
/// (root-only) -- glyphwire-host's wheel over a `gmux` pane that has a
/// scrollback ring but no viewport slack. Moves that layer's own
/// `view_scroll`, leaves the root untouched, and broadcasts `scroll`
/// carrying the layer's handle.
pub fn reportLayerScrollMovesANonRootLayersRingTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();
    const pane = try ctx.createLayer(4, 2, 5);
    // 3 rows of content over a 2-tall viewport => history_len 1.
    try ctx.layerPtr(pane).?.writeText("aaaabbbbcccc", glyphwire.default_style.fg, glyphwire.default_style.bg);

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-layer-scroll-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    const accept_thread = try std.Thread.spawn(.{}, acceptOnce, .{ &srv, alloc });
    defer accept_thread.join();

    const addr = try std.Io.net.UnixAddress.init(socket_path);
    var stream = try connectAttached(io, addr);
    defer stream.close(io);
    var decoder: wire.FrameDecoder = .{};
    defer decoder.deinit(alloc);

    var write_buf: [4096]u8 = undefined;
    var w = stream.writer(io, &write_buf);
    try wire.writeFrame(&w.interface,
        \\{"jsonrpc":"2.0","id":1,"method":"subscribe","params":{"events":["scroll"]}}
    );
    try w.interface.flush();

    const ack = try readOneFrame(io, alloc, &stream, &decoder);
    alloc.free(ack);

    // delta past history clamps to history_len (1); the root is untouched.
    try srv.reportLayerScroll(alloc, pane, null, 9);

    const notif_body = try readOneFrame(io, alloc, &stream, &decoder);
    defer alloc.free(notif_body);

    const Notification = struct {
        method: []const u8,
        params: struct { layer: ?glyphwire.LayerHandle = null, offset: usize, max: usize },
    };
    const parsed = try std.json.parseFromSlice(Notification, alloc, notif_body, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();

    try testz.expectEqualStr("scroll", parsed.value.method);
    try testz.expectEqual(parsed.value.params.layer.?, pane);
    try testz.expectEqual(parsed.value.params.offset, 1);
    try testz.expectEqual(ctx.layerPtr(pane).?.view_scroll, 1);
    try testz.expectEqual(ctx.root.view_scroll, 0);
}

/// An unknown layer handle is a silent no-op, not an error -- the same
/// "fire and forget from an in-process caller" shape every other
/// `Server.report*` method has.
pub fn reportLayerScrollOnUnknownLayerIsANoOpTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-layer-scroll-unknown-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};
    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    try srv.reportLayerScroll(alloc, @enumFromInt(99), null, 1);
}

/// A notification whose dispatch fails server-side (here: draw_icon
/// naming an icon nothing registered) has no response channel to report
/// the error on anyway -- should just be logged, not sever the whole
/// connection. Proves it by sending a bad notification, then two more
/// ordinary messages on the *same* connection and confirming both still
/// land.
pub fn badNotificationDoesNotSeverTheConnectionTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-badnotif-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    const thread = try std.Thread.spawn(.{}, acceptOnce, .{ &srv, alloc });
    defer thread.join();

    const addr = try std.Io.net.UnixAddress.init(socket_path);
    var stream = try connectAttached(io, addr);
    defer stream.close(io);

    var write_buf: [4096]u8 = undefined;
    var w = stream.writer(io, &write_buf);

    try wire.writeFrame(&w.interface,
        \\{"jsonrpc":"2.0","method":"draw_icon","params":{"row":0,"col":0,"name":"not-registered"}}
    );
    try w.interface.flush();

    try wire.writeFrame(&w.interface,
        \\{"jsonrpc":"2.0","method":"write_text","params":{"text":"hi"}}
    );
    try w.interface.flush();

    try wire.writeFrame(&w.interface,
        \\{"jsonrpc":"2.0","id":1,"method":"get_property","params":{"property":"cursor"}}
    );
    try w.interface.flush();

    var decoder: wire.FrameDecoder = .{};
    defer decoder.deinit(alloc);
    const response_body = try readOneFrame(io, alloc, &stream, &decoder);
    defer alloc.free(response_body);

    const Response = struct { id: i64, result: struct { row: usize, col: usize } };
    const parsed = try std.json.parseFromSlice(Response, alloc, response_body, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();

    try testz.expectEqual(parsed.value.result.col, 2);
    try testz.expectEqualStr("h", ctx.root.cell(0, 0).grapheme());
}

/// A counter for `wakeCallbackFiresOnSocketDispatchTest`. File-scope
/// because `setWakeCallback` takes a bare fn pointer; the `?*anyopaque`
/// context is the test's own local `std.atomic.Value(u32)`.
fn countWake(ctx: ?*anyopaque) void {
    const c: *std.atomic.Value(u32) = @ptrCast(@alignCast(ctx.?));
    _ = c.fetchAdd(1, .monotonic);
}

/// A front end that only redraws on demand (glyphwire-host) registers a
/// wake hook so a socket client's dispatch -- which runs on that
/// connection's thread -- can nudge the render loop. Every dispatched
/// frame fires it; a second round trip on the same connection is the sync
/// point that proves the first one's wake ran.
pub fn wakeCallbackFiresOnSocketDispatchTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-wake-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    var wake_count: std.atomic.Value(u32) = .init(0);
    srv.setWakeCallback(&wake_count, countWake);

    const accept_thread = try std.Thread.spawn(.{}, acceptOnce, .{ &srv, alloc });
    defer accept_thread.join();

    const addr = try std.Io.net.UnixAddress.init(socket_path);
    var stream = try connectAttached(io, addr);
    defer stream.close(io);
    var decoder: wire.FrameDecoder = .{};
    defer decoder.deinit(alloc);

    var write_buf: [4096]u8 = undefined;
    var w = stream.writer(io, &write_buf);

    // A notification (no id): dispatched, no response frame.
    try wire.writeFrame(&w.interface,
        \\{"jsonrpc":"2.0","method":"write_text","params":{"text":"hi"}}
    );
    try w.interface.flush();

    // The server handles one frame at a time per connection, so by the
    // time this request's response is in hand the earlier notification's
    // post-dispatch `wake()` has run.
    try wire.writeFrame(&w.interface,
        \\{"jsonrpc":"2.0","id":2,"method":"get_property","params":{"property":"cursor"}}
    );
    try w.interface.flush();
    const r2 = try readOneFrame(io, alloc, &stream, &decoder);
    alloc.free(r2);

    try testz.expectTrue(wake_count.load(.monotonic) >= 1);
}

/// The headless server (`server/main.zig`) and any repaint-every-frame
/// front end never call `setWakeCallback`; dispatch must not depend on a
/// hook being present.
pub fn dispatchWorksWithNoWakeCallbackTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-nowake-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    const thread = try std.Thread.spawn(.{}, serveConnections, .{ &srv, alloc, @as(usize, 2) });
    defer thread.join();

    try sendMessage(io, socket_path,
        \\{"jsonrpc":"2.0","method":"write_text","params":{"text":"ok"}}
    );

    // A second connection's round trip both syncs against the write above
    // and exercises the null-hook path once more.
    const response_body = try requestMessage(io, alloc, socket_path,
        \\{"jsonrpc":"2.0","id":1,"method":"get_property","params":{"property":"cursor"}}
    );
    defer alloc.free(response_body);

    try testz.expectEqualStr("o", ctx.root.cell(0, 0).grapheme());
    try testz.expectEqualStr("k", ctx.root.cell(0, 1).grapheme());
}

// ─── Panes ──────────────────────────────────────────────────────────────

/// The load-bearing guarantee of the whole pane design: a keystroke reaches
/// the program in the *focused* pane and no other. Two connections, each
/// bound to its own pane, and only one of them hears the key.
///
/// Proved by ordering rather than by a read timeout (`std.Io.net.Stream` has
/// none): the key is reported while pane A has focus, then focus moves and a
/// second key is reported. If the gate were broken, B's first read would
/// return the first key rather than the second.
pub fn inputReachesOnlyTheFocusedPanesClientTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-pane-focus-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    // Two panes side by side, both mapped, root focused.
    const made = try srv.session.createPane(0, 0);
    const split = try srv.session.createPaneSplit(.row, true);
    try srv.session.setPaneSplitChildren(split, &.{
        .{ .target = .{ .pane = glyphwire.root_pane_handle }, .size = .{ .weight = 1 } },
        .{ .target = .{ .pane = made.pane }, .size = .{ .weight = 1 } },
    });
    try srv.session.setRootPaneSplit(glyphwire.root_tree_handle, split);
    try srv.session.layoutPanes(null, null);

    const t_a = try std.Thread.spawn(.{}, acceptOnce, .{ &srv, alloc });
    defer t_a.join();
    const addr = try std.Io.net.UnixAddress.init(socket_path);
    var a = try connectAttached(io, addr);
    defer a.close(io);
    var a_dec: wire.FrameDecoder = .{};
    defer a_dec.deinit(alloc);

    // The root pane's client. `pane` folded into `subscribe`, exactly as a
    // real client does it.
    var a_buf: [4096]u8 = undefined;
    var a_w = a.writer(io, &a_buf);
    try wire.writeFrame(&a_w.interface,
        \\{"jsonrpc":"2.0","id":1,"method":"subscribe","params":{"events":["key"]}}
    );
    try a_w.interface.flush();
    alloc.free(try readOneFrame(io, alloc, &a, &a_dec));

    const t_b = try std.Thread.spawn(.{}, acceptOnce, .{ &srv, alloc });
    defer t_b.join();
    var b = try connectAttached(io, addr);
    defer b.close(io);
    var b_dec: wire.FrameDecoder = .{};
    defer b_dec.deinit(alloc);

    var b_buf: [4096]u8 = undefined;
    var b_w = b.writer(io, &b_buf);
    // The other pane's program attaches to its context with its token, as
    // the host's `GLYPHWIRE_CTX` / `GLYPHWIRE_TOKEN` give it.
    const b_token = srv.session.contextToken(made.context).?;
    const b_sub = try std.fmt.allocPrint(alloc,
        \\{{"jsonrpc":"2.0","id":1,"method":"subscribe","params":{{"events":["key"],"context":{d},"token":"{s}"}}}}
    , .{ made.context, &b_token });
    defer alloc.free(b_sub);
    try wire.writeFrame(&b_w.interface, b_sub);
    try b_w.interface.flush();
    alloc.free(try readOneFrame(io, alloc, &b, &b_dec));

    // Root pane has focus: `a` gets this, `b` must not.
    try srv.reportKey(alloc, .x, true);
    const a_got = try readOneFrame(io, alloc, &a, &a_dec);
    defer alloc.free(a_got);
    try testz.expectTrue(std.mem.indexOf(u8, a_got, "\"key\":\"x\"") != null);

    // Focus moves to the other pane, and now only `b` hears.
    try srv.session.focusPane(made.pane);
    srv.ctx = srv.session.focusedContext();
    try srv.reportKey(alloc, .y, true);

    const b_got = try readOneFrame(io, alloc, &b, &b_dec);
    defer alloc.free(b_got);
    // `y`, not `x`: the first key never reached this connection at all.
    try testz.expectTrue(std.mem.indexOf(u8, b_got, "\"key\":\"y\"") != null);
    try testz.expectTrue(std.mem.indexOf(u8, b_got, "\"key\":\"x\"") == null);
}

/// A pane-tree change sends each client *its own* context's new size, not
/// the window's -- the per-connection `resize` that replaces one broadcast.
pub fn paneLayoutSendsEachClientItsOwnSizeTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 41, 10, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-pane-resize-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    const accept_thread = try std.Thread.spawn(.{}, acceptOnce, .{ &srv, alloc });
    defer accept_thread.join();
    const addr = try std.Io.net.UnixAddress.init(socket_path);
    var stream = try connectAttached(io, addr);
    defer stream.close(io);
    var decoder: wire.FrameDecoder = .{};
    defer decoder.deinit(alloc);

    var write_buf: [4096]u8 = undefined;
    var w = stream.writer(io, &write_buf);
    try wire.writeFrame(&w.interface,
        \\{"jsonrpc":"2.0","id":1,"method":"subscribe","params":{"events":["resize"]}}
    );
    try w.interface.flush();
    alloc.free(try readOneFrame(io, alloc, &stream, &decoder));

    // Split the window in two. The client is in the left pane, so it must
    // be told 20 columns, not the window's 41.
    const made = try srv.session.createPane(0, 0);
    const split = try srv.session.createPaneSplit(.row, true);
    try srv.session.setPaneSplitChildren(split, &.{
        .{ .target = .{ .pane = glyphwire.root_pane_handle }, .size = .{ .weight = 1 } },
        .{ .target = .{ .pane = made.pane }, .size = .{ .weight = 1 } },
    });
    try srv.session.setRootPaneSplit(glyphwire.root_tree_handle, split);
    try srv.applyPaneLayout(alloc);

    const body = try readOneFrame(io, alloc, &stream, &decoder);
    defer alloc.free(body);
    const Notification = struct {
        method: []const u8,
        params: struct { cols: usize, rows: usize },
    };
    const parsed = try std.json.parseFromSlice(Notification, alloc, body, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try testz.expectEqualStr("resize", parsed.value.method);
    try testz.expectEqual(parsed.value.params.cols, 20);
    try testz.expectEqual(parsed.value.params.rows, 10);
}

/// The prefix chord never reaches the program in the focused pane, and the
/// key after it is addressed to the manager instead. Same ordering trick as
/// the focus test: the program's next read must see the key that followed
/// the whole prefix sequence, not anything inside it.
pub fn thePrefixSequenceNeverReachesTheProgramTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-prefix-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    const accept_thread = try std.Thread.spawn(.{}, acceptOnce, .{ &srv, alloc });
    defer accept_thread.join();
    const addr = try std.Io.net.UnixAddress.init(socket_path);
    var stream = try connectAttached(io, addr);
    defer stream.close(io);
    var decoder: wire.FrameDecoder = .{};
    defer decoder.deinit(alloc);

    var write_buf: [4096]u8 = undefined;
    var w = stream.writer(io, &write_buf);
    try wire.writeFrame(&w.interface,
        \\{"jsonrpc":"2.0","id":1,"method":"subscribe","params":{"events":["key","text"]}}
    );
    try w.interface.flush();
    alloc.free(try readOneFrame(io, alloc, &stream, &decoder));

    srv.session.window_prefix = .{ .key = .b, .ctrl = true, .alt = false, .shift = false };

    // Ctrl-B then `q`: the whole sequence is withheld from this program.
    try srv.reportKey(alloc, .left_control, true);
    alloc.free(try readOneFrame(io, alloc, &stream, &decoder)); // the modifier itself passes
    try srv.reportKey(alloc, .b, true);
    try srv.reportKey(alloc, .b, false);
    try srv.reportText(alloc, "q");

    // An ordinary keystroke afterwards, which must be the next thing the
    // program sees.
    try srv.reportText(alloc, "z");
    const body = try readOneFrame(io, alloc, &stream, &decoder);
    defer alloc.free(body);
    try testz.expectTrue(std.mem.indexOf(u8, body, "\"text\":\"z\"") != null);
    try testz.expectTrue(std.mem.indexOf(u8, body, "\"q\"") == null);
    try testz.expectTrue(std.mem.indexOf(u8, body, "\"b\"") == null);
}

/// The prefix command actually *reaches* the manager when the keystrokes
/// arrive the way glyphwire-host sends them: the modifier as a key event of
/// its own first, then the keystroke as both a key event and committed
/// text. `thePrefixSequenceNeverReachesTheProgramTest` above only checked
/// the program's side and fed the text with no key event before it, which
/// is why `Ctrl-B "` looked fine in tests and did nothing in the real
/// window -- the shift press, and then the `apostrophe` press, each ate the
/// one-shot arm before the `"` text could be the command.
pub fn aShiftedPrefixCommandReachesTheManagerInHostOrderTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-wmcmd-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    const accept_thread = try std.Thread.spawn(.{}, acceptOnce, .{ &srv, alloc });
    defer accept_thread.join();
    const addr = try std.Io.net.UnixAddress.init(socket_path);
    var stream = try connectAttached(io, addr);
    defer stream.close(io);
    var decoder: wire.FrameDecoder = .{};
    defer decoder.deinit(alloc);

    var write_buf: [4096]u8 = undefined;
    var w = stream.writer(io, &write_buf);

    // One connection playing both halves of gmux: the manager role plus the
    // `window_keys` stream the commands are addressed to.
    try wire.writeFrame(&w.interface,
        \\{"jsonrpc":"2.0","id":1,"method":"request_role","params":{"role":"window_manager"}}
    );
    try w.interface.flush();
    const granted = try readOneFrame(io, alloc, &stream, &decoder);
    defer alloc.free(granted);
    try testz.expectTrue(std.mem.indexOf(u8, granted, "\"granted\":true") != null);

    try wire.writeFrame(&w.interface,
        \\{"jsonrpc":"2.0","id":2,"method":"subscribe","params":{"events":["window_keys"]}}
    );
    try w.interface.flush();
    alloc.free(try readOneFrame(io, alloc, &stream, &decoder));

    srv.session.window_prefix = .{ .key = .b, .ctrl = true, .alt = false, .shift = false };

    // Ctrl-B, released, exactly as the host reports it.
    try srv.reportKey(alloc, .left_control, true);
    try srv.reportKey(alloc, .b, true);
    try srv.reportKey(alloc, .b, false);
    try srv.reportKey(alloc, .left_control, false);

    // Then Shift + apostrophe: a modifier press, a key press, and the text.
    try srv.reportKey(alloc, .left_shift, true);
    try srv.reportKey(alloc, .apostrophe, true);
    try srv.reportText(alloc, "\"");
    try srv.reportKey(alloc, .apostrophe, false);
    try srv.reportKey(alloc, .left_shift, false);

    // The one thing this connection is subscribed to is `window_keys`, so
    // the next frame is the command -- and it is the text, not the key.
    const body = try readOneFrame(io, alloc, &stream, &decoder);
    defer alloc.free(body);
    try testz.expectTrue(std.mem.indexOf(u8, body, "\"window_text\"") != null);
    try testz.expectTrue(std.mem.indexOf(u8, body, "\\\"") != null);
}

/// `Ctrl-B <arrow>` twice in a row, with Ctrl held down throughout -- the
/// sequence that worked exactly once in the real window.
///
/// Moving focus repoints `Server.ctx` at the newly focused pane's context,
/// and the modifier down-set used to be read from *there*. glyphwire-host
/// edge-detects each modifier (`input.KeyInput.reportModifier`), so a Ctrl
/// still held across the focus change is never re-reported and the pane
/// just focused has no idea it is down: the second `Ctrl-B` matched no
/// chord, never armed the prefix, and both it and the arrow went to that
/// pane's program. The session owns the modifier state now -- a keyboard is
/// one keyboard.
pub fn thePrefixSurvivesAFocusChangeWithAModifierHeldTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-prefix-focus-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    // Two panes side by side, both mapped, root focused.
    const made = try srv.session.createPane(0, 0);
    const split = try srv.session.createPaneSplit(.row, true);
    try srv.session.setPaneSplitChildren(split, &.{
        .{ .target = .{ .pane = glyphwire.root_pane_handle }, .size = .{ .weight = 1 } },
        .{ .target = .{ .pane = made.pane }, .size = .{ .weight = 1 } },
    });
    try srv.session.setRootPaneSplit(glyphwire.root_tree_handle, split);
    try srv.session.layoutPanes(null, null);

    srv.session.window_prefix = .{ .key = .b, .ctrl = true, .alt = false, .shift = false };

    // Ctrl-B, Ctrl *not* released.
    try srv.reportKey(alloc, .left_control, true);
    try srv.reportKey(alloc, .b, true);
    try testz.expectTrue(srv.session.prefix_armed);
    try srv.reportKey(alloc, .b, false);

    // The arrow is the command; the manager answers it by moving focus,
    // which is what repoints `srv.ctx` at the other pane's context.
    try srv.reportKey(alloc, .left, true);
    try testz.expectTrue(!srv.session.prefix_armed);
    try srv.focusPane(alloc, made.pane);
    try testz.expectEqual(srv.session.focusedPaneHandle(), made.pane);
    try srv.reportKey(alloc, .left, false);

    // Ctrl-B again, still without ever having released Ctrl. This is the
    // one that used to fall through to the program.
    try srv.reportKey(alloc, .b, true);
    try testz.expectTrue(srv.session.prefix_armed);
    try testz.expectTrue(srv.session.mods.ctrl);
}

/// The same root cause from the other direction, and the likelier way to
/// hit it: a *stale* modifier rather than a missing one.
///
/// `Ctrl-B %` holds Shift while pane A is focused, so A's context records
/// `left_shift` down. The split then focuses the new pane, and the Shift
/// release lands on *that* context -- leaving A's stuck down for good. Back
/// in pane A, `Ctrl-B` used to be read as Ctrl-Shift-B, which matches no
/// chord, so the prefix was permanently dead in the pane the user had just
/// navigated into.
pub fn aStaleModifierInAPanesContextDoesNotKillThePrefixTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-prefix-stale-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    const made = try srv.session.createPane(0, 0);
    const split = try srv.session.createPaneSplit(.row, true);
    try srv.session.setPaneSplitChildren(split, &.{
        .{ .target = .{ .pane = glyphwire.root_pane_handle }, .size = .{ .weight = 1 } },
        .{ .target = .{ .pane = made.pane }, .size = .{ .weight = 1 } },
    });
    try srv.session.setRootPaneSplit(glyphwire.root_tree_handle, split);
    try srv.session.layoutPanes(null, null);

    srv.session.window_prefix = .{ .key = .b, .ctrl = true, .alt = false, .shift = false };

    // `Ctrl-B %` in the root pane: Ctrl-B, Ctrl up, then Shift plus the
    // key, and the split's own focus change lands between the Shift press
    // and its release.
    try srv.reportKey(alloc, .left_control, true);
    try srv.reportKey(alloc, .b, true);
    try srv.reportKey(alloc, .b, false);
    try srv.reportKey(alloc, .left_control, false);

    try srv.reportKey(alloc, .left_shift, true);
    try srv.reportKey(alloc, .five, true);
    try srv.reportText(alloc, "%");
    try srv.focusPane(alloc, made.pane);
    try srv.reportKey(alloc, .five, false);
    try srv.reportKey(alloc, .left_shift, false);
    try testz.expectTrue(!srv.session.mods.shift);

    // Back to the pane whose context still has Shift stuck down, and the
    // prefix has to work there.
    try srv.focusPane(alloc, glyphwire.root_pane_handle);
    try srv.reportKey(alloc, .left_control, true);
    try srv.reportKey(alloc, .b, true);
    try testz.expectTrue(srv.session.prefix_armed);
    try srv.reportKey(alloc, .left, true);
    try testz.expectTrue(!srv.session.prefix_armed);
}

/// glyphwire-host's copy shortcut asks the server which layer actually
/// holds the selection rather than assuming root, because a client can
/// set one on a layer of its own (`gw-read`'s OCR dialog does exactly
/// that, and its context is client-owned so the host never runs the
/// drag). Root reports as `null`, the handle every selection call takes
/// for it.
pub fn selectedLayerFindsANonRootSelectionTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-selected-layer-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};
    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    const panel = try ctx.createLayer(20, 5, 0);
    const layer = ctx.layerPtr(panel).?;
    try layer.writeText("hello", glyphwire.default_style.fg, glyphwire.default_style.bg);

    // Nothing selected anywhere.
    try testz.expectTrue(srv.selectedLayer() == null);

    try srv.setSelection(alloc, panel, .{ .above = 0, .col = 0 }, .{ .above = 0, .col = 5 });
    try testz.expectTrue(srv.selectedLayer().? == panel);

    // ...and the text comes back off that layer, which is what the copy
    // shortcut actually puts on the clipboard.
    const text = (try srv.selectionText(alloc, srv.selectedLayer())).?;
    defer alloc.free(text);
    try testz.expectEqualStr(text, "hello");

    try srv.clearSelection(alloc, panel);
    try testz.expectTrue(srv.selectedLayer() == null);
}

/// A root selection still reports as `null` -- the same handle root is
/// named by everywhere else -- so the copy path is unchanged for the
/// ordinary case.
pub fn selectedLayerReportsRootAsNullTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-selected-root-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};
    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    _ = try ctx.createLayer(20, 5, 0);
    try ctx.root.writeText("root text", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try srv.setSelection(alloc, null, .{ .above = 0, .col = 0 }, .{ .above = 0, .col = 4 });

    try testz.expectTrue(srv.selectedLayer() == null);
    const text = (try srv.selectionText(alloc, null)).?;
    defer alloc.free(text);
    try testz.expectEqualStr(text, "root");
}

/// A pointer that drifted out of the focused pane before the button came
/// up is still that pane's: `focusedCellClamped` pins the cell to the
/// nearest one inside, where `focusedCell` refuses outright.
///
/// The host leans on this to keep every press it sent paired with a
/// release (`host/input.zig`'s `mouse_down`). `InputState.setMouseButton`
/// dedupes a press-while-down into nothing, so one swallowed release
/// wedges that button down for the rest of the session and every later
/// click is silently a no-op -- with the keyboard still working, which is
/// what makes it look like the mouse rather than the session.
pub fn focusedCellClampedPinsAPointerOutsideThePaneTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-clamp-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    // Two panes side by side; the right-hand one takes focus, so its rect
    // has a non-zero column origin and the left pane is "outside".
    const made = try srv.session.createPane(0, 0);
    const split = try srv.session.createPaneSplit(.row, true);
    try srv.session.setPaneSplitChildren(split, &.{
        .{ .target = .{ .pane = glyphwire.root_pane_handle }, .size = .{ .weight = 1 } },
        .{ .target = .{ .pane = made.pane }, .size = .{ .weight = 1 } },
    });
    try srv.session.setRootPaneSplit(glyphwire.root_tree_handle, split);
    try srv.session.layoutPanes(null, null);
    try srv.session.focusPane(made.pane);
    srv.ctx = srv.session.focusedContext();

    const rect = srv.session.panePtr(made.pane).?.rect;
    try testz.expectTrue(rect.col > 0);

    // Inside: both agree, and both answer in the pane's own frame.
    const inside: glyphwire.CellPos = .{ .row = rect.row + 1, .col = rect.col + 2 };
    const plain = srv.focusedCell(inside).?;
    const clamped = srv.focusedCellClamped(inside).?;
    try testz.expectEqual(plain.row, 1);
    try testz.expectEqual(plain.col, 2);
    try testz.expectEqual(clamped.row, plain.row);
    try testz.expectEqual(clamped.col, plain.col);

    // Dragged off the left edge, into the neighbouring pane: refused by
    // one, pinned to the pane's first column by the other.
    const left_of: glyphwire.CellPos = .{ .row = rect.row + 1, .col = 0 };
    try testz.expectTrue(srv.focusedCell(left_of) == null);
    const pinned = srv.focusedCellClamped(left_of).?;
    try testz.expectEqual(pinned.row, 1);
    try testz.expectEqual(pinned.col, 0);

    // ...and off the bottom, which `cellFromPixel` can produce whenever
    // the pane is shorter than the window.
    const below: glyphwire.CellPos = .{ .row = rect.row + rect.rows + 5, .col = rect.col };
    try testz.expectTrue(srv.focusedCell(below) == null);
    const floored = srv.focusedCellClamped(below).?;
    try testz.expectEqual(floored.row, rect.rows - 1);
    try testz.expectEqual(floored.col, 0);
}

/// `copy_request` is addressed like raw input, not fanned out: Ctrl+Shift+C
/// produces one clipboard write, so every subscriber answering it would
/// just mean the last `set_clipboard` to arrive wins. The backgrounded
/// shell sitting behind salacommander must not answer with its prompt
/// line over salacommander's file paths.
pub fn copyRequestReachesOnlyTheFocusedPanesClientTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-copyreq-focus-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    const made = try srv.session.createPane(0, 0);
    const split = try srv.session.createPaneSplit(.row, true);
    try srv.session.setPaneSplitChildren(split, &.{
        .{ .target = .{ .pane = glyphwire.root_pane_handle }, .size = .{ .weight = 1 } },
        .{ .target = .{ .pane = made.pane }, .size = .{ .weight = 1 } },
    });
    try srv.session.setRootPaneSplit(glyphwire.root_tree_handle, split);
    try srv.session.layoutPanes(null, null);

    const t_a = try std.Thread.spawn(.{}, acceptOnce, .{ &srv, alloc });
    defer t_a.join();
    const addr = try std.Io.net.UnixAddress.init(socket_path);
    var a = try connectAttached(io, addr);
    defer a.close(io);
    var a_dec: wire.FrameDecoder = .{};
    defer a_dec.deinit(alloc);

    var a_buf: [4096]u8 = undefined;
    var a_w = a.writer(io, &a_buf);
    try wire.writeFrame(&a_w.interface,
        \\{"jsonrpc":"2.0","id":1,"method":"subscribe","params":{"events":["clipboard","key"]}}
    );
    try a_w.interface.flush();
    alloc.free(try readOneFrame(io, alloc, &a, &a_dec));

    const t_b = try std.Thread.spawn(.{}, acceptOnce, .{ &srv, alloc });
    defer t_b.join();
    var b = try connectAttached(io, addr);
    defer b.close(io);
    var b_dec: wire.FrameDecoder = .{};
    defer b_dec.deinit(alloc);

    var b_buf: [4096]u8 = undefined;
    var b_w = b.writer(io, &b_buf);
    const b_token = srv.session.contextToken(made.context).?;
    const b_sub = try std.fmt.allocPrint(alloc,
        \\{{"jsonrpc":"2.0","id":1,"method":"subscribe","params":{{"events":["clipboard","key"],"context":{d},"token":"{s}"}}}}
    , .{ made.context, &b_token });
    defer alloc.free(b_sub);
    try wire.writeFrame(&b_w.interface, b_sub);
    try b_w.interface.flush();
    alloc.free(try readOneFrame(io, alloc, &b, &b_dec));

    // Root pane has focus: only `a` is asked.
    try srv.requestCopy(alloc);
    const a_got = try readOneFrame(io, alloc, &a, &a_dec);
    defer alloc.free(a_got);
    try testz.expectTrue(std.mem.indexOf(u8, a_got, "copy_request") != null);

    // Focus moves; now only `b` is. The `key` that follows proves `b`'s
    // queue held nothing from the first request -- the next frame off it
    // is the keystroke, not a second `copy_request`.
    try srv.session.focusPane(made.pane);
    srv.ctx = srv.session.focusedContext();
    try srv.requestCopy(alloc);
    try srv.reportKey(alloc, .x, true);

    const b_first = try readOneFrame(io, alloc, &b, &b_dec);
    defer alloc.free(b_first);
    try testz.expectTrue(std.mem.indexOf(u8, b_first, "copy_request") != null);
    const b_second = try readOneFrame(io, alloc, &b, &b_dec);
    defer alloc.free(b_second);
    try testz.expectTrue(std.mem.indexOf(u8, b_second, "\"key\":\"x\"") != null);
}

pub fn windowThemeChangeReachesOnlyFollowersTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-theme-event-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    // Two panes, so the two clients are in two contexts.
    const made = try srv.session.createPane(0, 0);

    const t_a = try std.Thread.spawn(.{}, acceptOnce, .{ &srv, alloc });
    defer t_a.join();
    const addr = try std.Io.net.UnixAddress.init(socket_path);
    var a = try connectAttached(io, addr);
    defer a.close(io);
    var a_dec: wire.FrameDecoder = .{};
    defer a_dec.deinit(alloc);
    var a_buf: [4096]u8 = undefined;
    var a_w = a.writer(io, &a_buf);
    try wire.writeFrame(&a_w.interface,
        \\{"jsonrpc":"2.0","id":1,"method":"subscribe","params":{"events":["theme","shutdown"]}}
    );
    try a_w.interface.flush();
    alloc.free(try readOneFrame(io, alloc, &a, &a_dec));

    // `b` sets its own theme, so a window theme change passes it by. The
    // `get_theme` round trip makes sure the notification has landed.
    const t_b = try std.Thread.spawn(.{}, acceptOnce, .{ &srv, alloc });
    defer t_b.join();
    var b = try connectAttached(io, addr);
    defer b.close(io);
    var b_dec: wire.FrameDecoder = .{};
    defer b_dec.deinit(alloc);
    var b_buf: [4096]u8 = undefined;
    var b_w = b.writer(io, &b_buf);
    var subscribe_buf: [200]u8 = undefined;
    const b_token = srv.session.contextToken(made.context).?;
    try wire.writeFrame(&b_w.interface, try std.fmt.bufPrint(&subscribe_buf,
        \\{{"jsonrpc":"2.0","id":1,"method":"subscribe","params":{{"events":["theme","shutdown"],"context":{d},"token":"{s}"}}}}
    , .{ made.context, &b_token }));
    try wire.writeFrame(&b_w.interface,
        \\{"jsonrpc":"2.0","method":"set_theme","params":{"name":"nord"}}
    );
    try wire.writeFrame(&b_w.interface,
        \\{"jsonrpc":"2.0","id":2,"method":"get_theme","params":{}}
    );
    try b_w.interface.flush();
    alloc.free(try readOneFrame(io, alloc, &b, &b_dec));
    const b_theme = try readOneFrame(io, alloc, &b, &b_dec);
    defer alloc.free(b_theme);
    try testz.expectTrue(std.mem.indexOf(u8, b_theme, "\"own\":true") != null);

    try srv.setWindowTheme(alloc, glyphwire.theme.resolve("catppuccin-latte", &.{}).?);
    try testz.expectEqualStr(srv.session.theme.name(), "catppuccin-latte");
    // A shutdown goes to both, so the next thing off each connection
    // shows what the theme change sent it. (Not `focus`, which is per
    // connection now and `b`, in an unfocused pane, already has.)
    try srv.reportShutdown(alloc, 0);

    const a_first = try readOneFrame(io, alloc, &a, &a_dec);
    defer alloc.free(a_first);
    try testz.expectTrue(std.mem.indexOf(u8, a_first, "\"method\":\"theme\"") != null);
    try testz.expectTrue(std.mem.indexOf(u8, a_first, "\"name\":\"catppuccin-latte\"") != null);
    try testz.expectTrue(std.mem.indexOf(u8, a_first, "\"dark\":false") != null);
    try testz.expectTrue(std.mem.indexOf(u8, a_first, "\"panel_style\":\"panel_light\"") != null);

    const b_first = try readOneFrame(io, alloc, &b, &b_dec);
    defer alloc.free(b_first);
    try testz.expectTrue(std.mem.indexOf(u8, b_first, "\"method\":\"shutdown\"") != null);
}

/// A connected client bound to one pane, and the accept thread serving it.
const PaneClient = struct { stream: std.Io.net.Stream, thread: std.Thread };

/// Connects a client bound to `pane`, subscribed to `events_json` (a JSON
/// array literal), and reads away the subscribe response.
fn connectToPane(
    io: std.Io,
    alloc: std.mem.Allocator,
    srv: *glyphwire.server.Server,
    socket_path: []const u8,
    pane: glyphwire.PaneHandle,
    events_json: []const u8,
    decoder: *wire.FrameDecoder,
) !PaneClient {
    const thread = try std.Thread.spawn(.{}, acceptOnce, .{ srv, alloc });
    errdefer thread.join();
    const addr = try std.Io.net.UnixAddress.init(socket_path);
    var stream = try connectAttached(io, addr);
    errdefer stream.close(io);

    var buf: [4096]u8 = undefined;
    var w = stream.writer(io, &buf);
    // Attaches to what is on the pane with its token, as a program started
    // there does from its `GLYPHWIRE_CTX` / `GLYPHWIRE_TOKEN`.
    const context = srv.session.panePtr(pane).?.top();
    const token = srv.session.contextToken(context).?;
    const req = try std.fmt.allocPrint(alloc, "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"subscribe\",\"params\":{{\"events\":{s},\"context\":{d},\"token\":\"{s}\"}}}}", .{ events_json, context, &token });
    defer alloc.free(req);
    try wire.writeFrame(&w.interface, req);
    try w.interface.flush();
    alloc.free(try readOneFrame(io, alloc, &stream, decoder));
    return .{ .stream = stream, .thread = thread };
}

/// Two panes side by side, both mapped, the root one focused. Returns the
/// second pane's handle.
fn splitIntoTwoPanes(srv: *glyphwire.server.Server) !glyphwire.PaneHandle {
    const made = try srv.session.createPane(0, 0);
    const split = try srv.session.createPaneSplit(.row, true);
    try srv.session.setPaneSplitChildren(split, &.{
        .{ .target = .{ .pane = glyphwire.root_pane_handle }, .size = .{ .weight = 1 } },
        .{ .target = .{ .pane = made.pane }, .size = .{ .weight = 1 } },
    });
    try srv.session.setRootPaneSplit(glyphwire.root_tree_handle, split);
    try srv.session.layoutPanes(null, null);
    return made.pane;
}

/// Layer handles are per-context: two programs in two panes (two zoes)
/// both own layer 1. A relayout must tell each client its own layer 1's
/// bounds only -- pooled into one broadcast, each client applied both
/// entries and the second zoe's rows dragged the first one's panels.
pub fn layoutReachesOnlyItsOwnContextsClientsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 41, 10, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-pane-layout-scope-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    const other = try splitIntoTwoPanes(&srv);
    for ([_]glyphwire.PaneHandle{ glyphwire.root_pane_handle, other }) |p| {
        const c = srv.session.contextPtr(srv.session.panePtr(p).?.top()).?;
        const layer = try c.createLayer(null, null, 0);
        try testz.expectEqual(@intFromEnum(layer), 1);
        const root = try c.createSplit(.row);
        try c.setSplitChildren(root, &.{.{ .target = .{ .layer = layer } }});
        try c.setRootSplit(root);
    }

    var a_dec: wire.FrameDecoder = .{};
    defer a_dec.deinit(alloc);
    var a = try connectToPane(io, alloc, &srv, socket_path, glyphwire.root_pane_handle, "[\"layout\"]", &a_dec);
    defer a.thread.join();
    defer a.stream.close(io);
    var b_dec: wire.FrameDecoder = .{};
    defer b_dec.deinit(alloc);
    var b = try connectToPane(io, alloc, &srv, socket_path, other, "[\"layout\"]", &b_dec);
    defer b.thread.join();
    defer b.stream.close(io);

    try srv.reportLayout(alloc);

    const Notification = struct {
        method: []const u8,
        params: struct { layers: []const struct { layer: u32, cols: usize } },
    };
    const a_got = try readOneFrame(io, alloc, &a.stream, &a_dec);
    defer alloc.free(a_got);
    const a_parsed = try std.json.parseFromSlice(Notification, alloc, a_got, .{ .ignore_unknown_fields = true });
    defer a_parsed.deinit();
    try testz.expectEqual(a_parsed.value.params.layers.len, 1);

    const b_got = try readOneFrame(io, alloc, &b.stream, &b_dec);
    defer alloc.free(b_got);
    const b_parsed = try std.json.parseFromSlice(Notification, alloc, b_got, .{ .ignore_unknown_fields = true });
    defer b_parsed.deinit();
    try testz.expectEqual(b_parsed.value.params.layers.len, 1);

    // Each is its own pane's width, not the neighbour's.
    try testz.expectEqual(a_parsed.value.params.layers[0].cols, srv.session.panePtr(glyphwire.root_pane_handle).?.rect.cols);
    try testz.expectEqual(b_parsed.value.params.layers[0].cols, srv.session.panePtr(other).?.rect.cols);
}

/// The wheel over a full-screen program in an unfocused pane becomes
/// arrow keys for *that* pane's program, not the focused one's. Ordering
/// trick again: the focused client's first read must be the key reported
/// after the tap, never the tap.
pub fn aKeyTapReachesOnlyTheNamedContextTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-key-tap-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    const other = try splitIntoTwoPanes(&srv);

    var a_dec: wire.FrameDecoder = .{};
    defer a_dec.deinit(alloc);
    var a = try connectToPane(io, alloc, &srv, socket_path, glyphwire.root_pane_handle, "[\"key\"]", &a_dec);
    defer a.thread.join();
    defer a.stream.close(io);
    var b_dec: wire.FrameDecoder = .{};
    defer b_dec.deinit(alloc);
    var b = try connectToPane(io, alloc, &srv, socket_path, other, "[\"key\"]", &b_dec);
    defer b.thread.join();
    defer b.stream.close(io);

    // The root pane has focus; the tap names the other pane's context.
    try srv.reportKeyTapIn(alloc, srv.session.panePtr(other).?.top(), .up);
    const b_down = try readOneFrame(io, alloc, &b.stream, &b_dec);
    defer alloc.free(b_down);
    try testz.expectTrue(std.mem.indexOf(u8, b_down, "\"key\":\"up\"") != null);
    try testz.expectTrue(std.mem.indexOf(u8, b_down, "key_down") != null);

    try srv.reportKey(alloc, .x, true);
    const a_got = try readOneFrame(io, alloc, &a.stream, &a_dec);
    defer alloc.free(a_got);
    try testz.expectTrue(std.mem.indexOf(u8, a_got, "\"key\":\"x\"") != null);
}

/// The wheel over a mouse-reporting program in an unfocused pane reaches
/// that program as a wheel button, in its own pane's coordinates, and not
/// the focused pane's program.
pub fn aWheelTapReachesOnlyTheNamedContextTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-wheel-tap-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    const other = try splitIntoTwoPanes(&srv);

    var a_dec: wire.FrameDecoder = .{};
    defer a_dec.deinit(alloc);
    var a = try connectToPane(io, alloc, &srv, socket_path, glyphwire.root_pane_handle, "[\"mouse_button\"]", &a_dec);
    defer a.thread.join();
    defer a.stream.close(io);
    var b_dec: wire.FrameDecoder = .{};
    defer b_dec.deinit(alloc);
    var b = try connectToPane(io, alloc, &srv, socket_path, other, "[\"mouse_button\"]", &b_dec);
    defer b.thread.join();
    defer b.stream.close(io);

    try srv.reportWheelTapIn(alloc, srv.session.panePtr(other).?.top(), .wheel_up, .{ .x = 0, .y = 0 }, .{ .row = 2, .col = 3 });
    const b_got = try readOneFrame(io, alloc, &b.stream, &b_dec);
    defer alloc.free(b_got);
    try testz.expectTrue(std.mem.indexOf(u8, b_got, "\"button\":\"wheel_up\"") != null);
    try testz.expectTrue(std.mem.indexOf(u8, b_got, "\"col\":3") != null);

    // The focused client's first read is a real click, never the wheel.
    try srv.reportMouseButton(alloc, .left, true, .{ .x = 0, .y = 0 }, .{ .row = 0, .col = 0 }, 0, 1);
    const a_got = try readOneFrame(io, alloc, &a.stream, &a_dec);
    defer alloc.free(a_got);
    try testz.expectTrue(std.mem.indexOf(u8, a_got, "\"button\":\"left\"") != null);
}

/// The host's fast Alt+wheel reports its notches without Alt, while a
/// plain tap carries the modifiers as they are held.
pub fn aWheelTapCanDropAltTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-wheel-alt-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    const other = try splitIntoTwoPanes(&srv);
    var b_dec: wire.FrameDecoder = .{};
    defer b_dec.deinit(alloc);
    var b = try connectToPane(io, alloc, &srv, socket_path, other, "[\"mouse_button\"]", &b_dec);
    defer b.thread.join();
    defer b.stream.close(io);

    srv.session.mods.alt = true;
    const target = srv.session.panePtr(other).?.top();

    try srv.reportWheelTapInOpts(alloc, target, .wheel_up, .{ .x = 0, .y = 0 }, .{ .row = 1, .col = 1 }, .{ .drop_alt = true });
    const dropped = try readOneFrame(io, alloc, &b.stream, &b_dec);
    defer alloc.free(dropped);
    try testz.expectTrue(std.mem.indexOf(u8, dropped, "\"alt\":false") != null);
    // The release that pairs with it.
    const dropped_up = try readOneFrame(io, alloc, &b.stream, &b_dec);
    defer alloc.free(dropped_up);

    try srv.reportWheelTapIn(alloc, target, .wheel_up, .{ .x = 0, .y = 0 }, .{ .row = 1, .col = 1 });
    const kept = try readOneFrame(io, alloc, &b.stream, &b_dec);
    defer alloc.free(kept);
    try testz.expectTrue(std.mem.indexOf(u8, kept, "\"alt\":true") != null);
}

/// A paste goes to the focused pane's program only. Fanned out, a path
/// pasted into a shell pane was also inserted into the zoe beside it.
/// Ordering trick: the unfocused client's first read must be the key
/// reported after it gains focus, never the paste.
pub fn pasteReachesOnlyTheFocusedPanesClientTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-paste-focus-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    const other = try splitIntoTwoPanes(&srv);

    var a_dec: wire.FrameDecoder = .{};
    defer a_dec.deinit(alloc);
    var a = try connectToPane(io, alloc, &srv, socket_path, glyphwire.root_pane_handle, "[\"clipboard\",\"key\"]", &a_dec);
    defer a.thread.join();
    defer a.stream.close(io);
    var b_dec: wire.FrameDecoder = .{};
    defer b_dec.deinit(alloc);
    var b = try connectToPane(io, alloc, &srv, socket_path, other, "[\"clipboard\",\"key\"]", &b_dec);
    defer b.thread.join();
    defer b.stream.close(io);

    try srv.broadcastPaste(alloc, "/home/me/path");
    const a_got = try readOneFrame(io, alloc, &a.stream, &a_dec);
    defer alloc.free(a_got);
    try testz.expectTrue(std.mem.indexOf(u8, a_got, "\"method\":\"paste\"") != null);

    try srv.session.focusPane(other);
    srv.ctx = srv.session.focusedContext();
    try srv.reportKey(alloc, .x, true);
    const b_got = try readOneFrame(io, alloc, &b.stream, &b_dec);
    defer alloc.free(b_got);
    try testz.expectTrue(std.mem.indexOf(u8, b_got, "\"key\":\"x\"") != null);
}

/// A terminal query's reply reaches the `"terminal"` subscriber of the
/// context whose text asked it (it used to reach no one: the event name
/// wasn't mapped to the stream) and no other -- fanned out, htop's `CSI
/// 6n` in one pane would be answered into every other pane's pty child.
/// Ordering trick: the other pane's first read is a key reported
/// afterwards, never the reply.
pub fn terminalReplyStaysInItsContextTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-term-reply-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    const other = try splitIntoTwoPanes(&srv);

    var a_dec: wire.FrameDecoder = .{};
    defer a_dec.deinit(alloc);
    var a = try connectToPane(io, alloc, &srv, socket_path, glyphwire.root_pane_handle, "[\"terminal\",\"key\"]", &a_dec);
    defer a.thread.join();
    defer a.stream.close(io);
    var b_dec: wire.FrameDecoder = .{};
    defer b_dec.deinit(alloc);
    var b = try connectToPane(io, alloc, &srv, socket_path, other, "[\"terminal\"]", &b_dec);
    defer b.thread.join();
    defer b.stream.close(io);
    // The program drawing in the other pane, whose output carries the query.
    var w_dec: wire.FrameDecoder = .{};
    defer w_dec.deinit(alloc);
    var w = try connectToPane(io, alloc, &srv, socket_path, other, "[\"resize\"]", &w_dec);
    defer w.thread.join();
    defer w.stream.close(io);

    var w_buf: [4096]u8 = undefined;
    var w_w = w.stream.writer(io, &w_buf);
    try wire.writeFrame(&w_w.interface,
        \\{"jsonrpc":"2.0","method":"write_text","params":{"text":"\u001b[6n"}}
    );
    try w_w.interface.flush();

    const b_got = try readOneFrame(io, alloc, &b.stream, &b_dec);
    defer alloc.free(b_got);
    try testz.expectTrue(std.mem.indexOf(u8, b_got, "terminal_reply") != null);

    try srv.reportKey(alloc, .x, true);
    const a_got = try readOneFrame(io, alloc, &a.stream, &a_dec);
    defer alloc.free(a_got);
    try testz.expectTrue(std.mem.indexOf(u8, a_got, "\"key\":\"x\"") != null);
}

/// `focus` is "you are being typed into": window focus *and* pane focus.
/// Moving to another pane tells the one left behind (zoe then draws a
/// hollow cursor) and the one arrived at; the window losing the keyboard
/// tells only the one that had it.
pub fn focusFollowsThePaneAsWellAsTheWindowTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-pane-focus-flag-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    const other = try splitIntoTwoPanes(&srv);

    var a_dec: wire.FrameDecoder = .{};
    defer a_dec.deinit(alloc);
    var a = try connectToPane(io, alloc, &srv, socket_path, glyphwire.root_pane_handle, "[\"focus\"]", &a_dec);
    defer a.thread.join();
    defer a.stream.close(io);
    var b_dec: wire.FrameDecoder = .{};
    defer b_dec.deinit(alloc);
    var b = try connectToPane(io, alloc, &srv, socket_path, other, "[\"focus\"]", &b_dec);
    defer b.thread.join();
    defer b.stream.close(io);

    // `b` starts out of focus and is told so straight away.
    const b_initial = try readOneFrame(io, alloc, &b.stream, &b_dec);
    defer alloc.free(b_initial);
    try testz.expectTrue(std.mem.indexOf(u8, b_initial, "\"focused\":false") != null);

    try srv.focusPane(alloc, other);
    const a_left = try readOneFrame(io, alloc, &a.stream, &a_dec);
    defer alloc.free(a_left);
    try testz.expectTrue(std.mem.indexOf(u8, a_left, "\"focused\":false") != null);
    const b_arrived = try readOneFrame(io, alloc, &b.stream, &b_dec);
    defer alloc.free(b_arrived);
    try testz.expectTrue(std.mem.indexOf(u8, b_arrived, "\"focused\":true") != null);

    // The window losing the keyboard reaches `b`, the only one with it.
    // `a` hears nothing until it is focused again, which proves it.
    try srv.reportFocus(alloc, false);
    const b_blurred = try readOneFrame(io, alloc, &b.stream, &b_dec);
    defer alloc.free(b_blurred);
    try testz.expectTrue(std.mem.indexOf(u8, b_blurred, "\"focused\":false") != null);
    try srv.reportFocus(alloc, true);
    try srv.focusPane(alloc, glyphwire.root_pane_handle);
    const a_back = try readOneFrame(io, alloc, &a.stream, &a_dec);
    defer alloc.free(a_back);
    try testz.expectTrue(std.mem.indexOf(u8, a_back, "\"focused\":true") != null);
}

/// The host's click-to-focus moves focus without the manager asking, so
/// the manager has to be told -- otherwise gmux's `z` zooms whichever pane
/// it last focused itself, not the one the user clicked into.
pub fn clickToFocusTellsTheManagerTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-pane-focus-event-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    const other = try splitIntoTwoPanes(&srv);

    var dec: wire.FrameDecoder = .{};
    defer dec.deinit(alloc);
    var m = try connectToPane(io, alloc, &srv, socket_path, glyphwire.root_pane_handle, "[\"panes\"]", &dec);
    defer m.thread.join();
    defer m.stream.close(io);

    try srv.focusPane(alloc, other);

    const got = try readOneFrame(io, alloc, &m.stream, &dec);
    defer alloc.free(got);
    const Notification = struct { method: []const u8, params: struct { pane: glyphwire.PaneHandle } };
    const parsed = try std.json.parseFromSlice(Notification, alloc, got, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try testz.expectEqualStr("pane_focus", parsed.value.method);
    try testz.expectEqual(parsed.value.params.pane, other);
}

/// A context backgrounded through a window resize is owed a `layout` when
/// it comes back. salacommander opening gwmd, the window resized, gwmd
/// quit: gwmd's own `destroy_context` popped the stack, the silent
/// re-layout on the way up (`Session.republish`) applied the new rects,
/// and nobody told salacommander, whose panes kept their old size.
pub fn destroyContextSendsTheRevealedContextItsOwedLayoutTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-owed-layout-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    const layer = try ctx.createLayer(null, null, 0);
    const root = try ctx.createSplit(.row);
    try ctx.setSplitChildren(root, &.{.{ .target = .{ .layer = layer } }});
    try ctx.setRootSplit(root);

    // The file manager: draws on the root context, listens for `layout`.
    var a_dec: wire.FrameDecoder = .{};
    defer a_dec.deinit(alloc);
    var a = try connectToPane(io, alloc, &srv, socket_path, glyphwire.root_pane_handle, "[\"layout\"]", &a_dec);
    defer a.thread.join();
    defer a.stream.close(io);

    const Notification = struct {
        method: []const u8,
        params: struct { layers: []const struct { layer: u32, cols: usize } },
    };

    try srv.reportLayout(alloc);
    {
        const got = try readOneFrame(io, alloc, &a.stream, &a_dec);
        defer alloc.free(got);
        const parsed = try std.json.parseFromSlice(Notification, alloc, got, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        try testz.expectEqual(parsed.value.params.layers[0].cols, ctx.root.width);
    }
    const before = ctx.root.width;

    // The viewer it opened: a context of its own on top.
    const b_thread = try std.Thread.spawn(.{}, acceptOnce, .{ &srv, alloc });
    defer b_thread.join();
    const addr = try std.Io.net.UnixAddress.init(socket_path);
    var b = try connectAttached(io, addr);
    defer b.close(io);
    var b_dec: wire.FrameDecoder = .{};
    defer b_dec.deinit(alloc);
    var b_buf: [4096]u8 = undefined;
    var bw = b.writer(io, &b_buf);
    try wire.writeFrame(&bw.interface,
        \\{"jsonrpc":"2.0","id":1,"method":"create_context","params":{"title":"viewer"}}
    );
    try bw.interface.flush();
    const created = try readOneFrame(io, alloc, &b, &b_dec);
    defer alloc.free(created);
    const Created = struct { result: struct { context: u32 } };
    const c_parsed = try std.json.parseFromSlice(Created, alloc, created, .{ .ignore_unknown_fields = true });
    defer c_parsed.deinit();

    // The window grows while the viewer is on screen...
    try srv.reportResize(alloc, 60, 10);
    try testz.expectTrue(ctx.root.width != before);

    // ...and the viewer quits the polite way.
    const destroy = try std.fmt.allocPrint(alloc, "{{\"jsonrpc\":\"2.0\",\"method\":\"destroy_context\",\"params\":{{\"context\":{d}}}}}", .{c_parsed.value.result.context});
    defer alloc.free(destroy);
    try wire.writeFrame(&bw.interface, destroy);
    try bw.interface.flush();

    const got = try readOneFrame(io, alloc, &a.stream, &a_dec);
    defer alloc.free(got);
    const parsed = try std.json.parseFromSlice(Notification, alloc, got, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try testz.expectEqualStr("layout", parsed.value.method);
    try testz.expectEqual(parsed.value.params.layers[0].cols, ctx.root.width);
}

pub fn shellContextIsMadeOnTopFlaggedAndDroppedByTheHostTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 500);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-shellctx-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    const handle = try srv.createShellContext(alloc, glyphwire.root_pane_handle);
    try testz.expectEqual(srv.session.focusedContextHandle(), handle);
    const made = srv.session.contextPtr(handle).?;
    try testz.expectTrue(made.spawned_shell);
    try testz.expectTrue(srv.session.isShellContext(handle));
    // A shell's screen: the base's scrollback, and no owner to cull it.
    try testz.expectEqual(made.root.scrollback_rows, 500);
    try testz.expectFalse(made.connection_owned);

    try srv.destroyShellContext(alloc, handle);
    try testz.expectTrue(srv.session.contextPtr(handle) == null);
    try testz.expectEqual(srv.session.focusedContextHandle(), glyphwire.root_context_handle);
    // Already gone: a no-op, not an error.
    try srv.destroyShellContext(alloc, handle);
}

/// One selection on screen across gmux panes: each pane is its own
/// context, so a selection left in the last pane has to be cleared from
/// *there* when a new one starts, and the copy shortcut has to find a
/// selection in a pane that no longer has focus.
pub fn selectionsAcrossPanesStayOneTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-pane-sel-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);

    const made = try srv.session.createPane(0, 0);
    const split = try srv.session.createPaneSplit(.row, true);
    try srv.session.setPaneSplitChildren(split, &.{
        .{ .target = .{ .pane = glyphwire.root_pane_handle }, .size = .{ .weight = 1 } },
        .{ .target = .{ .pane = made.pane }, .size = .{ .weight = 1 } },
    });
    try srv.session.setRootPaneSplit(glyphwire.root_tree_handle, split);
    try srv.session.layoutPanes(null, null);

    // Select "left" in the left (root) pane, then move focus right.
    try ctx.root.writeText("left", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try srv.setSelection(alloc, null, .{ .above = 0, .col = 0 }, .{ .above = 0, .col = 4 });
    try srv.session.focusPane(made.pane);
    srv.ctx = srv.session.focusedContext();
    try testz.expectTrue(srv.ctx != &ctx);

    // Copy still finds it, though the visible context has none.
    try testz.expectTrue(try srv.selectionText(alloc, null) == null);
    const copied = (try srv.anySelectionText(alloc)).?;
    defer alloc.free(copied);
    try testz.expectEqualStr(copied, "left");

    // A selection starting in the right pane takes the left one down.
    try srv.ctx.root.writeText("right", glyphwire.default_style.fg, glyphwire.default_style.bg);
    try srv.clearOtherSelections(alloc, null);
    try testz.expectTrue(ctx.root.sel.range == null);
    try srv.setSelection(alloc, null, .{ .above = 0, .col = 0 }, .{ .above = 0, .col = 5 });
    const now = (try srv.anySelectionText(alloc)).?;
    defer alloc.free(now);
    try testz.expectEqualStr(now, "right");

    // ...and clearing everything reaches the right pane's as well.
    try srv.clearAllSelections(alloc);
    try testz.expectTrue(srv.ctx.root.sel.range == null);
    try testz.expectTrue(try srv.anySelectionText(alloc) == null);
}

// ─── A client that stops reading (review A2) ────────────────────────────

/// Connects to `addr`, subscribes to `events` (a JSON array body) and
/// waits for the ack, leaving the connection's read side to the caller.
fn connectSubscribed(io: std.Io, alloc: std.mem.Allocator, addr: std.Io.net.UnixAddress, comptime events: []const u8, decoder: *wire.FrameDecoder) !std.Io.net.Stream {
    var stream = try connectAttached(io, addr);
    errdefer stream.close(io);
    var buf: [256]u8 = undefined;
    var w = stream.writer(io, &buf);
    try wire.writeFrame(&w.interface, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"subscribe\",\"params\":{\"events\":" ++ events ++ "}}");
    try w.interface.flush();
    alloc.free(try readOneFrame(io, alloc, &stream, decoder));
    return stream;
}

/// How many connections the server still has registered.
fn connectionCount(srv: *glyphwire.server.Server) usize {
    srv.registry_mutex.lockUncancelable(srv.io);
    defer srv.registry_mutex.unlock(srv.io);
    return srv.connections.items.len;
}

/// A client that subscribed and then never reads again must not hold up
/// anyone else: far more input than its socket buffer holds is reported,
/// the in-process report calls all return, and a client that is reading
/// still gets every key. Before the outbound queue, the first report past
/// the stuck client's buffer blocked forever, and with it the host's input
/// thread.
pub fn aClientThatStopsReadingHoldsNoOneUpTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 200, 100, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-stuck-client-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);
    const addr = try std.Io.net.UnixAddress.init(socket_path);

    const t_stuck = try std.Thread.spawn(.{}, acceptOnce, .{ &srv, alloc });
    defer t_stuck.join();
    var stuck_dec: wire.FrameDecoder = .{};
    defer stuck_dec.deinit(alloc);
    var stuck = try connectSubscribed(io, alloc, addr, "[\"key\",\"mouse_move\"]", &stuck_dec);
    defer stuck.close(io);

    const t_reader = try std.Thread.spawn(.{}, acceptOnce, .{ &srv, alloc });
    defer t_reader.join();
    var reader_dec: wire.FrameDecoder = .{};
    defer reader_dec.deinit(alloc);
    var reader = try connectSubscribed(io, alloc, addr, "[\"key\"]", &reader_dec);
    defer reader.close(io);

    // Pointer moves, each to a new cell so each is pushed: these merge in
    // the stuck client's queue rather than piling up.
    for (0..20_000) |i| {
        const cell: glyphwire.CellPos = .{ .row = (i / 200) % 100, .col = i % 200 };
        try srv.reportMouseMove(alloc, .{ .x = @floatFromInt(cell.col * 8), .y = @floatFromInt(cell.row * 16) }, cell);
    }
    // Keys can't merge: well past a socket buffer's worth, still well
    // under the queue's bound.
    const presses = 3000;
    for (0..presses) |_| {
        try srv.reportKey(alloc, .a, true);
        try srv.reportKey(alloc, .a, false);
    }
    try srv.reportKey(alloc, .z, true);

    var downs: usize = 0;
    while (true) {
        const body = try readOneFrame(io, alloc, &reader, &reader_dec);
        defer alloc.free(body);
        if (std.mem.indexOf(u8, body, "\"key\":\"z\"") != null) break;
        if (std.mem.indexOf(u8, body, "key_down") != null) downs += 1;
    }
    try testz.expectEqual(downs, presses);
    // Still connected: slow is not the same as stuck past the bound.
    try testz.expectEqual(connectionCount(&srv), 2);
}

/// A client whose backlog passes `max_queued_bytes` with input that can't
/// be dropped is disconnected, rather than holding that memory forever.
pub fn aClientPastTheQueueBoundIsDisconnectedTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-queue-bound-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);
    srv.max_queued_bytes = 16 * 1024;
    const addr = try std.Io.net.UnixAddress.init(socket_path);

    const t_stuck = try std.Thread.spawn(.{}, acceptOnce, .{ &srv, alloc });
    defer t_stuck.join();
    var stuck_dec: wire.FrameDecoder = .{};
    defer stuck_dec.deinit(alloc);
    var stuck = try connectSubscribed(io, alloc, addr, "[\"key\"]", &stuck_dec);
    defer stuck.close(io);
    try testz.expectEqual(connectionCount(&srv), 1);

    // Enough to fill the socket buffer and then the 16 KiB queue.
    var i: usize = 0;
    while (i < 50_000 and connectionCount(&srv) == 1) : (i += 1) {
        try srv.reportKey(alloc, .a, true);
        try srv.reportKey(alloc, .a, false);
    }

    var waited: usize = 0;
    while (connectionCount(&srv) != 0 and waited < 200) : (waited += 1) {
        std.Io.sleep(io, .fromMilliseconds(10), .awake) catch {};
    }
    try testz.expectEqual(connectionCount(&srv), 0);
}

/// Review G1: `serveForever` joins a connection's thread once the peer
/// has gone, instead of keeping every thread ever spawned until `deinit`
/// (which glyphwire-host never reaches). After many short connections,
/// the recorded threads come back down to the ones still open.
pub fn serveForeverReapsFinishedConnectionThreadsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    var ctx = try glyphwire.Context.init(alloc, 20, 5, 0);
    defer ctx.deinit();

    const socket_path = try std.fmt.allocPrint(alloc, "/tmp/glyphwire-reap-test-{d}.sock", .{std.Thread.getCurrentId()});
    defer alloc.free(socket_path);
    defer std.Io.Dir.deleteFileAbsolute(io, socket_path) catch {};

    var srv = try helpers.bindServer(io, &ctx, socket_path);
    defer srv.deinit(alloc);
    const serve = try helpers.ServeLoop.start(&srv, alloc);
    defer serve.stop();

    for (0..40) |_| {
        var c = try glyphwire.Client.connect(io, alloc, socket_path);
        // A round trip, so the server thread really served it.
        _ = try c.getRevision();
        c.deinit();
    }

    // One left open: it must stay recorded while its peer is there.
    var kept = try glyphwire.Client.connect(io, alloc, socket_path);
    defer kept.deinit();
    _ = try kept.getRevision();

    // The closed ones' threads finish on their own schedule; give them
    // up to two seconds.
    var live = srv.liveConnectionThreads(alloc);
    var waited: usize = 0;
    while (live > 1 and waited < 200) : (waited += 1) {
        std.Io.sleep(io, .fromMilliseconds(10), .awake) catch {};
        live = srv.liveConnectionThreads(alloc);
    }
    try testz.expectEqual(live, 1);
}
