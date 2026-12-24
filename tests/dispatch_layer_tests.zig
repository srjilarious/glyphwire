// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! Layers over the wire: selection and the clipboard, geometry,
//! visibility and stacking, the viewport, scroll offsets and splits, and
//! who owns a layer.

const std = @import("std");
const testz = @import("testz");
const glyphwire = @import("glyphwire");
const helpers = @import("session_helpers.zig");
const wire = glyphwire.wire;
const dispatch = glyphwire.dispatch;
const dispatch_helpers = @import("dispatch_helpers.zig");
const roundTripThroughWire = dispatch_helpers.roundTripThroughWire;
const expectPushHas = dispatch_helpers.expectPushHas;
const notifyThrough = dispatch_helpers.notifyThrough;

// ─── selection & clipboard ─────────────────────────────────────────────

/// `set_selection` applies the selection and broadcasts a `selection`
/// notification; `get_selection_text` then returns the selected text.
pub fn setSelectionAppliesAndGetSelectionTextReturnsItTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 20, 4, 0);
    defer ctx.deinit();
    var d = dispatch.Dispatcher.init(&ctx);

    try testz.expectTrue((try d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"write_text","params":{"text":"hello world"}}
    )).response == null);

    const set_result = try d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"set_selection","params":{"anchor":{"above":0,"col":0},"active":{"above":0,"col":5}}}
    );
    const broadcast = set_result.broadcast.?;
    defer alloc.free(broadcast.body);
    try testz.expectEqual(broadcast.event, .selection);
    try expectPushHas(alloc, broadcast.body, "\"active\":true");

    const Response = struct { jsonrpc: []const u8, id: u32, result: struct { text: []const u8 } };
    const text_body = (try d.handle(alloc,
        \\{"jsonrpc":"2.0","id":7,"method":"get_selection_text","params":{}}
    )).response.?;
    defer alloc.free(text_body);
    const parsed = try std.json.parseFromSlice(Response, alloc, text_body, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try testz.expectEqualStr("hello", parsed.value.result.text);
}

/// `clear_selection` broadcasts an inactive `selection` and
/// `get_selection` then reports nothing selected.
pub fn clearSelectionBroadcastsInactiveTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 10, 3, 0);
    defer ctx.deinit();
    var d = dispatch.Dispatcher.init(&ctx);

    const set_result = try d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"set_selection","params":{"anchor":{"above":0,"col":0},"active":{"above":0,"col":3}}}
    );
    if (set_result.broadcast) |b| alloc.free(b.body);
    const clear_result = try d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"clear_selection","params":{}}
    );
    const broadcast = clear_result.broadcast.?;
    defer alloc.free(broadcast.body);
    try expectPushHas(alloc, broadcast.body, "\"active\":false");

    const Response = struct { jsonrpc: []const u8, id: u32, result: struct { active: bool } };
    const body = (try d.handle(alloc,
        \\{"jsonrpc":"2.0","id":1,"method":"get_selection","params":{}}
    )).response.?;
    defer alloc.free(body);
    const parsed = try std.json.parseFromSlice(Response, alloc, body, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try testz.expectTrue(!parsed.value.result.active);
}

/// `toggle_highlight` resolves the cell to its metadata id, flips it in
/// the layer's highlighted-id set, and answers with a `HighlightState`
/// carrying every highlighted id and its stored blob. Toggling the same
/// cell again removes it; `clear_highlight` empties the set.
pub fn toggleHighlightFlipsIdAndReturnsStateTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 20, 4, 0);
    defer ctx.deinit();
    var d = dispatch.Dispatcher.init(&ctx);

    const create_result = try d.handle(alloc,
        \\{"jsonrpc":"2.0","id":1,"method":"create_metadata","params":{"json":"{\"kind\":\"directory\",\"path\":\"/tmp/d\"}"}}
    );
    defer if (create_result.response) |r| alloc.free(r);

    try testz.expectTrue((try d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"write_text","params":{"text":"d","metadata_id":1}}
    )).response == null);

    // First toggle: id 1 becomes highlighted; response carries it + blob.
    const on = try d.handle(alloc,
        \\{"jsonrpc":"2.0","id":2,"method":"toggle_highlight","params":{"row":0,"col":0}}
    );
    defer if (on.response) |r| alloc.free(r);
    try testz.expectEqual(ctx.root.sel.highlighted_ids.items.len, 1);
    try testz.expectEqual(@intFromEnum(ctx.root.sel.highlighted_ids.items[0]), 1);
    try testz.expectTrue(std.mem.indexOf(u8, on.response.?, "\"id\":1") != null);
    try testz.expectTrue(std.mem.indexOf(u8, on.response.?, "\\\"path\\\":\\\"/tmp/d\\\"") != null);

    // A cell with no tag: no change.
    const untagged = try d.handle(alloc,
        \\{"jsonrpc":"2.0","id":3,"method":"toggle_highlight","params":{"row":0,"col":5}}
    );
    defer if (untagged.response) |r| alloc.free(r);
    try testz.expectEqual(ctx.root.sel.highlighted_ids.items.len, 1);

    // Toggling the same tagged cell again removes the id.
    const off = try d.handle(alloc,
        \\{"jsonrpc":"2.0","id":4,"method":"toggle_highlight","params":{"row":0,"col":0}}
    );
    defer if (off.response) |r| alloc.free(r);
    try testz.expectEqual(ctx.root.sel.highlighted_ids.items.len, 0);
    try testz.expectTrue(std.mem.indexOf(u8, off.response.?, "\"entries\":[]") != null);
}

/// `find_metadata` walks from `(above, col)` to the first visible
/// character of the adjacent metadata-id span, skipping the current span
/// and any leading blank/icon cells of the next one; `found:false` when
/// there's nothing further that way, and a bad `direction` is rejected.
pub fn findMetadataWalksToNextSpanFirstCharacterTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 20, 3, 0);
    defer ctx.deinit();
    var d = dispatch.Dispatcher.init(&ctx);

    const m1 = try d.handle(alloc,
        \\{"jsonrpc":"2.0","id":1,"method":"create_metadata","params":{"json":"{\"n\":1}"}}
    );
    defer if (m1.response) |r| alloc.free(r);
    const m2 = try d.handle(alloc,
        \\{"jsonrpc":"2.0","id":2,"method":"create_metadata","params":{"json":"{\"n\":2}"}}
    );
    defer if (m2.response) |r| alloc.free(r);

    // Row 0: cols 0-2 = "aa " tagged 1; cols 3-6 = "  bb" tagged 2 (two
    // leading blank cells before the first real character at col 5).
    try testz.expectTrue((try d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"write_text","params":{"text":"aa ","metadata_id":1}}
    )).response == null);
    try testz.expectTrue((try d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"write_text","params":{"text":"  bb","metadata_id":2}}
    )).response == null);

    const Response = struct {
        result: struct { found: bool, above: i64 = 0, col: usize = 0, id: ?u32 = null },
    };

    const fwd = (try d.handle(alloc,
        \\{"jsonrpc":"2.0","id":3,"method":"find_metadata","params":{"above":0,"col":0,"direction":"next"}}
    )).response.?;
    defer alloc.free(fwd);
    const fwd_p = try std.json.parseFromSlice(Response, alloc, fwd, .{ .ignore_unknown_fields = true });
    defer fwd_p.deinit();
    try testz.expectTrue(fwd_p.value.result.found);
    try testz.expectEqual(fwd_p.value.result.above, @as(i64, 0));
    try testz.expectEqual(fwd_p.value.result.col, @as(usize, 5));
    try testz.expectEqual(fwd_p.value.result.id.?, @as(u32, 2));

    // Past the last span: nothing further.
    const none = (try d.handle(alloc,
        \\{"jsonrpc":"2.0","id":4,"method":"find_metadata","params":{"above":0,"col":6,"direction":"next"}}
    )).response.?;
    defer alloc.free(none);
    const none_p = try std.json.parseFromSlice(Response, alloc, none, .{ .ignore_unknown_fields = true });
    defer none_p.deinit();
    try testz.expectFalse(none_p.value.result.found);

    // An unrecognised direction is rejected.
    try testz.expectError(d.handle(alloc,
        \\{"jsonrpc":"2.0","id":5,"method":"find_metadata","params":{"above":0,"col":0,"direction":"sideways"}}
    ), dispatch.DispatchError.InvalidMetadataDirection);
}

/// `set_highlight` replaces the id set wholesale; `clear_highlight` empties
/// it. Both answer with the resulting `HighlightState`.
pub fn setAndClearHighlightReplaceTheIdSetTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 20, 4, 0);
    defer ctx.deinit();
    var d = dispatch.Dispatcher.init(&ctx);

    const set_result = try d.handle(alloc,
        \\{"jsonrpc":"2.0","id":1,"method":"set_highlight","params":{"ids":[3,7,9]}}
    );
    defer if (set_result.response) |r| alloc.free(r);
    try testz.expectEqual(ctx.root.sel.highlighted_ids.items.len, 3);
    // No metadata was created, so every entry's json is null (dangling).
    try testz.expectTrue(std.mem.indexOf(u8, set_result.response.?, "\"id\":7") != null);

    const clear_result = try d.handle(alloc,
        \\{"jsonrpc":"2.0","id":2,"method":"clear_highlight","params":{}}
    );
    defer if (clear_result.response) |r| alloc.free(r);
    try testz.expectEqual(ctx.root.sel.highlighted_ids.items.len, 0);
}

/// `set_clipboard` stores the text on the session; `get_clipboard`
/// returns it.
pub fn setClipboardThenGetClipboardRoundTripTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 10, 3, 0);
    defer ctx.deinit();
    var session = try glyphwire.Session.init(alloc, &ctx);
    defer session.deinit();
    var d = try helpers.attachedConnection(&session, 7);

    try testz.expectTrue((try d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"set_clipboard","params":{"text":"clip me"}}
    )).response == null);
    try testz.expectEqualStr("clip me", session.clipboardText());
    try testz.expectEqual(session.clipboard_serial, 1);

    const Response = struct { jsonrpc: []const u8, id: u32, result: struct { text: []const u8 } };
    const body = (try d.handle(alloc,
        \\{"jsonrpc":"2.0","id":9,"method":"get_clipboard","params":{}}
    )).response.?;
    defer alloc.free(body);
    const parsed = try std.json.parseFromSlice(Response, alloc, body, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try testz.expectEqualStr("clip me", parsed.value.result.text);
}

/// `set_clipboard` with `files` holds them as files beside the text,
/// `cut` included, and `get_clipboard` hands all three back. Plain text
/// after it drops the files, the way a text copy replaces a file copy on
/// the desktop. A relative path is refused: the host turns them into
/// `file://` URIs for other programs.
pub fn setClipboardFilesTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 10, 3, 0);
    defer ctx.deinit();
    var session = try glyphwire.Session.init(alloc, &ctx);
    defer session.deinit();
    var d = try helpers.attachedConnection(&session, 7);

    _ = try d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"set_clipboard","params":{"text":"/a /b","files":["/a","/b"],"cut":true}}
    );
    try testz.expectEqual(session.clipboard_serial, 1);
    try testz.expectEqual(session.clipboardFiles().len, 2);
    try testz.expectTrue(session.clipboard_cut);

    const Response = struct { jsonrpc: []const u8, id: u32, result: struct { text: []const u8, files: []const []const u8, cut: bool } };
    {
        const body = (try d.handle(alloc,
            \\{"jsonrpc":"2.0","id":2,"method":"get_clipboard","params":{}}
        )).response.?;
        defer alloc.free(body);
        const parsed = try std.json.parseFromSlice(Response, alloc, body, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        try testz.expectEqualStr("/a /b", parsed.value.result.text);
        try testz.expectEqual(parsed.value.result.files.len, 2);
        try testz.expectEqualStr("/b", parsed.value.result.files[1]);
        try testz.expectTrue(parsed.value.result.cut);
    }

    _ = try d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"set_clipboard","params":{"text":"just text"}}
    );
    try testz.expectEqual(session.clipboardFiles().len, 0);
    try testz.expectFalse(session.clipboard_cut);
    {
        const body = (try d.handle(alloc,
            \\{"jsonrpc":"2.0","id":3,"method":"get_clipboard","params":{}}
        )).response.?;
        defer alloc.free(body);
        const parsed = try std.json.parseFromSlice(Response, alloc, body, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        try testz.expectEqual(parsed.value.result.files.len, 0);
        try testz.expectFalse(parsed.value.result.cut);
    }

    // `cut` with no files is plain text: nothing to move.
    _ = try d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"set_clipboard","params":{"text":"x","cut":true}}
    );
    try testz.expectFalse(session.clipboard_cut);

    try testz.expectError(d.handle(alloc,
        \\{"jsonrpc":"2.0","id":4,"method":"set_clipboard","params":{"text":"x","files":["/ok","relative/no"]}}
    ), error.InvalidClipboardFiles);
    // Refused whole: the clipboard is what it was.
    try testz.expectEqualStr("x", session.clipboardText());
}

/// One clipboard per session, whichever context a connection is on and
/// whichever is on screen. Per-context buffers let glyphwire-host push a
/// stale one to the OS on every focus change between gmux panes, and
/// left a backgrounded program's `set_clipboard` stranded until its
/// context came back.
pub fn setClipboardIsSharedAcrossContextsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 10, 3, 0);
    defer ctx.deinit();
    var session = try glyphwire.Session.init(alloc, &ctx);
    defer session.deinit();
    var shell = try helpers.attachedConnection(&session, 7);
    var program = try helpers.attachedConnection(&session, 8);

    // The program takes the screen with a context of its own, leaving
    // the shell's backgrounded.
    const created = try program.handle(alloc,
        \\{"jsonrpc":"2.0","id":1,"method":"create_context","params":{}}
    );
    if (created.response) |r| alloc.free(r);
    if (created.broadcast) |b| alloc.free(b.body);
    try testz.expectTrue(session.focusedContextHandle() != glyphwire.root_context_handle);

    _ = try shell.handle(alloc,
        \\{"jsonrpc":"2.0","method":"set_clipboard","params":{"text":"from the background"}}
    );
    try testz.expectEqualStr("from the background", session.clipboardText());
    try testz.expectEqual(session.clipboard_serial, 1);

    const Response = struct { jsonrpc: []const u8, id: u32, result: struct { text: []const u8 } };
    const body = (try program.handle(alloc,
        \\{"jsonrpc":"2.0","id":2,"method":"get_clipboard","params":{}}
    )).response.?;
    defer alloc.free(body);
    const parsed = try std.json.parseFromSlice(Response, alloc, body, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try testz.expectEqualStr("from the background", parsed.value.result.text);
}

/// An OSC 52 inside `write_text` (a pty program's copy, Claude Code's
/// among them) lands on the session clipboard.
pub fn writeTextOsc52SetsTheSessionClipboardTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 10, 3, 0);
    defer ctx.deinit();
    var session = try glyphwire.Session.init(alloc, &ctx);
    defer session.deinit();
    var d = try helpers.attachedConnection(&session, 7);

    const result = try d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"write_text","params":{"text":"\u001b]52;c;Y29waWVk\u0007"}}
    );
    try testz.expectTrue(result.response == null);
    try testz.expectEqualStr("copied", session.clipboardText());
    try testz.expectEqual(session.clipboard_serial, 1);
}

/// A connection can subscribe to the new `selection` and `clipboard`
/// event streams.
pub fn subscribeAcceptsSelectionAndClipboardTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 10, 3, 0);
    defer ctx.deinit();
    var d = dispatch.Dispatcher.init(&ctx);

    const ack = (try d.handle(alloc,
        \\{"jsonrpc":"2.0","id":1,"method":"subscribe","params":{"events":["selection","clipboard"]}}
    )).response.?;
    alloc.free(ack);
    try testz.expectTrue(d.subscriptions.hasStream(.selection));
    try testz.expectTrue(d.subscriptions.hasStream(.clipboard));
}

// ─── Layer geometry, visibility and stacking over the wire ──────────────

pub fn setPropertySizeResizesANonRootLayerTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();
    var d = dispatch.Dispatcher.init(&ctx);
    const pane = try ctx.createLayer(null, null, 0);

    try notifyThrough(alloc, &d,
        \\{"jsonrpc":"2.0","method":"set_property","params":{"layer":1,"property":"size","cols":24,"rows":10}}
    );

    try testz.expectEqual(ctx.layerPtr(pane).?.width, 24);
    try testz.expectEqual(ctx.layerPtr(pane).?.height, 10);
    // The root is untouched -- the host owns the window size.
    try testz.expectEqual(ctx.root.width, 80);
}

pub fn setPropertySizeOnRootIsRejectedTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();
    var d = dispatch.Dispatcher.init(&ctx);

    const body =
        \\{"jsonrpc":"2.0","method":"set_property","params":{"property":"size","cols":5,"rows":5}}
    ;
    const decoded = try roundTripThroughWire(alloc, body);
    defer alloc.free(decoded);

    try testz.expectError(d.handle(alloc, decoded), error.ReadOnlyProperty);
    try testz.expectEqual(ctx.root.width, 80);
}

pub fn visibilityPropertyRoundTripsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();
    var d = dispatch.Dispatcher.init(&ctx);
    _ = try ctx.createLayer(20, 20, 0);

    try notifyThrough(alloc, &d,
        \\{"jsonrpc":"2.0","method":"set_property","params":{"layer":1,"property":"visibility","visible":false}}
    );

    const get_msg =
        \\{"jsonrpc":"2.0","id":4,"method":"get_property","params":{"layer":1,"property":"visibility"}}
    ;
    const get_decoded = try roundTripThroughWire(alloc, get_msg);
    defer alloc.free(get_decoded);
    const response_body = (try d.handle(alloc, get_decoded)).response.?;
    defer alloc.free(response_body);

    const Response = struct { id: i64, result: struct { visible: bool } };
    const parsed = try std.json.parseFromSlice(Response, alloc, response_body, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();
    try testz.expectEqual(parsed.value.id, 4);
    try testz.expectFalse(parsed.value.result.visible);
}

pub fn ptyModePropertyRoundTripsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();
    var d = dispatch.Dispatcher.init(&ctx);
    const pane = try ctx.createLayer(20, 20, 0);

    try notifyThrough(alloc, &d,
        \\{"jsonrpc":"2.0","method":"set_property","params":{"layer":1,"property":"pty_mode","enabled":true}}
    );
    try testz.expectTrue(ctx.layerPtr(pane).?.pty_mode);

    const get_msg =
        \\{"jsonrpc":"2.0","id":8,"method":"get_property","params":{"layer":1,"property":"pty_mode"}}
    ;
    const get_decoded = try roundTripThroughWire(alloc, get_msg);
    defer alloc.free(get_decoded);
    const response_body = (try d.handle(alloc, get_decoded)).response.?;
    defer alloc.free(response_body);

    const Response = struct { id: i64, result: struct { enabled: bool } };
    const parsed = try std.json.parseFromSlice(Response, alloc, response_body, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();
    try testz.expectEqual(parsed.value.id, 8);
    try testz.expectTrue(parsed.value.result.enabled);
}

pub fn mouseSelectPropertyRoundTripsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();
    var d = dispatch.Dispatcher.init(&ctx);
    const panel = try ctx.createLayer(20, 20, 0);

    // Off until a client asks for it: the host only selects on a
    // client-owned context's layer that opted in.
    try testz.expectFalse(ctx.layerPtr(panel).?.mouse_select);

    try notifyThrough(alloc, &d,
        \\{"jsonrpc":"2.0","method":"set_property","params":{"layer":1,"property":"mouse_select","enabled":true}}
    );
    try testz.expectTrue(ctx.layerPtr(panel).?.mouse_select);

    const get_msg =
        \\{"jsonrpc":"2.0","id":9,"method":"get_property","params":{"layer":1,"property":"mouse_select"}}
    ;
    const get_decoded = try roundTripThroughWire(alloc, get_msg);
    defer alloc.free(get_decoded);
    const response_body = (try d.handle(alloc, get_decoded)).response.?;
    defer alloc.free(response_body);

    const Response = struct { id: i64, result: struct { enabled: bool } };
    const parsed = try std.json.parseFromSlice(Response, alloc, response_body, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();
    try testz.expectEqual(parsed.value.id, 9);
    try testz.expectTrue(parsed.value.result.enabled);

    try notifyThrough(alloc, &d,
        \\{"jsonrpc":"2.0","method":"set_property","params":{"layer":1,"property":"mouse_select","enabled":false}}
    );
    try testz.expectFalse(ctx.layerPtr(panel).?.mouse_select);
}

pub fn mouseReportPropertyRoundTripsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();
    var d = dispatch.Dispatcher.init(&ctx);

    // Off until a mouse-mode program turns it on, root included.
    try testz.expectFalse(ctx.root.mouse_report);

    try notifyThrough(alloc, &d,
        \\{"jsonrpc":"2.0","method":"set_property","params":{"layer":0,"property":"mouse_report","enabled":true}}
    );
    try testz.expectTrue(ctx.root.mouse_report);

    const get_decoded = try roundTripThroughWire(alloc,
        \\{"jsonrpc":"2.0","id":4,"method":"get_property","params":{"layer":0,"property":"mouse_report"}}
    );
    defer alloc.free(get_decoded);
    const response_body = (try d.handle(alloc, get_decoded)).response.?;
    defer alloc.free(response_body);
    const Response = struct { id: i64, result: struct { enabled: bool } };
    const parsed = try std.json.parseFromSlice(Response, alloc, response_body, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try testz.expectTrue(parsed.value.result.enabled);

    // Independent of `mouse_select`.
    try testz.expectFalse(ctx.root.mouse_select);

    try notifyThrough(alloc, &d,
        \\{"jsonrpc":"2.0","method":"set_property","params":{"layer":0,"property":"mouse_report","enabled":false}}
    );
    try testz.expectFalse(ctx.root.mouse_report);
}

/// `selection_flow` sets and reports a layer's mode and column grid; an
/// unknown mode is refused and leaves the layer as it was; `{}` with no
/// mode puts it back to horizontal.
pub fn selectionFlowPropertyRoundTripsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();
    var d = dispatch.Dispatcher.init(&ctx);
    const panel = try ctx.createLayer(20, 20, 0);
    try testz.expectEqual(ctx.layerPtr(panel).?.sel.flow.mode, .horizontal);

    try notifyThrough(alloc, &d,
        \\{"jsonrpc":"2.0","method":"set_property","params":{"layer":1,"property":"selection_flow","mode":"vertical_rl","cols":4,"col":2}}
    );
    const flow = ctx.layerPtr(panel).?.sel.flow;
    try testz.expectEqual(flow.mode, .vertical_rl);
    try testz.expectEqual(flow.column_cols, 4);
    try testz.expectEqual(flow.origin_col, 2);

    const get_msg =
        \\{"jsonrpc":"2.0","id":9,"method":"get_property","params":{"layer":1,"property":"selection_flow"}}
    ;
    const get_decoded = try roundTripThroughWire(alloc, get_msg);
    defer alloc.free(get_decoded);
    const response_body = (try d.handle(alloc, get_decoded)).response.?;
    defer alloc.free(response_body);
    const Response = struct { id: i64, result: struct { mode: []const u8, cols: usize, col: usize } };
    const parsed = try std.json.parseFromSlice(Response, alloc, response_body, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();
    try testz.expectEqualStr("vertical_rl", parsed.value.result.mode);
    try testz.expectEqual(parsed.value.result.cols, 4);
    try testz.expectEqual(parsed.value.result.col, 2);

    const bad_msg =
        \\{"jsonrpc":"2.0","method":"set_property","params":{"layer":1,"property":"selection_flow","mode":"sideways"}}
    ;
    const bad_decoded = try roundTripThroughWire(alloc, bad_msg);
    defer alloc.free(bad_decoded);
    try testz.expectError(d.handle(alloc, bad_decoded), dispatch.DispatchError.InvalidSelectionFlow);
    try testz.expectEqual(ctx.layerPtr(panel).?.sel.flow.mode, .vertical_rl);

    try notifyThrough(alloc, &d,
        \\{"jsonrpc":"2.0","method":"set_property","params":{"layer":1,"property":"selection_flow"}}
    );
    try testz.expectEqual(ctx.layerPtr(panel).?.sel.flow.mode, .horizontal);
}

/// `resize_edge` sets and reports a layer's draggable edge; an unknown
/// edge is refused and leaves the layer as it was; omitting `edge` takes
/// it back off.
pub fn resizeEdgePropertyRoundTripsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();
    var d = dispatch.Dispatcher.init(&ctx);
    const panel = try ctx.createLayer(20, 20, 0);
    try testz.expectEqual(ctx.layerPtr(panel).?.resize_edge, .none);

    try notifyThrough(alloc, &d,
        \\{"jsonrpc":"2.0","method":"set_property","params":{"layer":1,"property":"resize_edge","edge":"top"}}
    );
    try testz.expectEqual(ctx.layerPtr(panel).?.resize_edge, .top);

    const get_msg =
        \\{"jsonrpc":"2.0","id":9,"method":"get_property","params":{"layer":1,"property":"resize_edge"}}
    ;
    const get_decoded = try roundTripThroughWire(alloc, get_msg);
    defer alloc.free(get_decoded);
    const response_body = (try d.handle(alloc, get_decoded)).response.?;
    defer alloc.free(response_body);
    const Response = struct { id: i64, result: struct { edge: []const u8 } };
    const parsed = try std.json.parseFromSlice(Response, alloc, response_body, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();
    try testz.expectEqualStr("top", parsed.value.result.edge);

    const bad_msg =
        \\{"jsonrpc":"2.0","method":"set_property","params":{"layer":1,"property":"resize_edge","edge":"diagonal"}}
    ;
    const bad_decoded = try roundTripThroughWire(alloc, bad_msg);
    defer alloc.free(bad_decoded);
    try testz.expectError(d.handle(alloc, bad_decoded), dispatch.DispatchError.InvalidResizeEdge);
    try testz.expectEqual(ctx.layerPtr(panel).?.resize_edge, .top);

    // The side and bottom edges a docked panel's other positions use.
    try notifyThrough(alloc, &d,
        \\{"jsonrpc":"2.0","method":"set_property","params":{"layer":1,"property":"resize_edge","edge":"left"}}
    );
    try testz.expectEqual(ctx.layerPtr(panel).?.resize_edge, .left);
    try notifyThrough(alloc, &d,
        \\{"jsonrpc":"2.0","method":"set_property","params":{"layer":1,"property":"resize_edge","edge":"bottom"}}
    );
    try testz.expectEqual(ctx.layerPtr(panel).?.resize_edge, .bottom);

    try notifyThrough(alloc, &d,
        \\{"jsonrpc":"2.0","method":"set_property","params":{"layer":1,"property":"resize_edge"}}
    );
    try testz.expectEqual(ctx.layerPtr(panel).?.resize_edge, .none);
}

/// `set_divider_style` stores a preset and glyphs on the context; a bad
/// preset or glyph is refused and leaves it as it was; no params goes
/// back to inheriting the host's style.
pub fn setDividerStyleRoundTripsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();
    var d = dispatch.Dispatcher.init(&ctx);
    try testz.expectTrue(ctx.divider_style.inherits());

    try notifyThrough(alloc, &d,
        \\{"jsonrpc":"2.0","method":"set_divider_style","params":{"style":"heavy","chars":{"v":"┇"}}}
    );
    try testz.expectTrue(ctx.divider_style.preset.? == .heavy);
    try testz.expectEqualStr("┇", ctx.divider_style.chars.v.?.slice());
    const gen = ctx.divider_style_gen;

    const bad_style = try roundTripThroughWire(alloc,
        \\{"jsonrpc":"2.0","method":"set_divider_style","params":{"style":"wavy"}}
    );
    defer alloc.free(bad_style);
    try testz.expectError(d.handle(alloc, bad_style), dispatch.DispatchError.UnknownDividerStyle);
    const bad_char = try roundTripThroughWire(alloc,
        \\{"jsonrpc":"2.0","method":"set_divider_style","params":{"chars":{"h":"--"}}}
    );
    defer alloc.free(bad_char);
    try testz.expectError(d.handle(alloc, bad_char), dispatch.DispatchError.InvalidDividerChar);
    try testz.expectTrue(ctx.divider_style.preset.? == .heavy);
    try testz.expectEqual(ctx.divider_style_gen, gen);

    try notifyThrough(alloc, &d,
        \\{"jsonrpc":"2.0","method":"set_divider_style","params":{}}
    );
    try testz.expectTrue(ctx.divider_style.inherits());
}

/// What `Client.setDividerStyle` puts on the wire reads back as the same
/// override.
pub fn dividerStyleWireRoundTripsTest(_: std.Io, _: std.mem.Allocator) !void {
    const ds = glyphwire.divider_style;
    const sent: ds.Override = .{ .preset = .double, .chars = .{ .tl = ds.Glyph.init("╭").? } };
    const on_wire = glyphwire.protocol.DividerStyleWire.fromOverride(&sent);
    try testz.expectEqualStr("double", on_wire.style.?);
    try testz.expectTrue(on_wire.chars.?.h == null);
    const back = try on_wire.toOverride();
    try testz.expectTrue(back.preset.? == .double);
    try testz.expectEqualStr("╭", back.chars.tl.?.slice());
    try testz.expectTrue(back.chars.br == null);

    const none = glyphwire.protocol.DividerStyleWire.fromOverride(&.{});
    try testz.expectTrue(none.style == null and none.chars == null);
}

/// `layer_resize` rides the `layout` stream, and can be asked for by its
/// own name.
pub fn layerResizeSubscribesThroughLayoutTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();
    var d = dispatch.Dispatcher.init(&ctx);

    const result = try d.handle(alloc,
        \\{"jsonrpc":"2.0","id":1,"method":"subscribe","params":{"events":["layer_resize"]}}
    );
    if (result.response) |r| alloc.free(r);
    try testz.expectTrue(d.subscriptions.hasStream(.layout));
    try testz.expectTrue(d.subscriptions.has(.layer_resize));
    try testz.expectTrue(d.subscriptions.has(.layout));
}

/// `write_text`'s `copy_text` reaches the cells: a selection over the
/// glyph copies the stand-in's original text.
pub fn writeTextCopyTextIsWhatSelectionCopiesTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();
    var d = dispatch.Dispatcher.init(&ctx);
    const panel = try ctx.createLayer(20, 4, 0);

    try notifyThrough(alloc, &d,
        \\{"jsonrpc":"2.0","method":"write_text","params":{"layer":1,"row":0,"col":0,"text":"﹁","copy_text":"「"}}
    );
    try notifyThrough(alloc, &d,
        \\{"jsonrpc":"2.0","method":"write_text","params":{"layer":1,"text":"あ"}}
    );
    const layer = ctx.layerPtr(panel).?;
    layer.sel.set(.{ .above = 0, .col = 0 }, .{ .above = 0, .col = 3 });
    const text = (try layer.sel.text(alloc)).?;
    defer alloc.free(text);
    try testz.expectEqualStr("「あ", text);
}

pub fn setCaretLayerPointsAndClearsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();
    var d = dispatch.Dispatcher.init(&ctx);
    const pane = try ctx.createLayer(20, 20, 0);

    try notifyThrough(alloc, &d,
        \\{"jsonrpc":"2.0","method":"set_caret_layer","params":{"layer":1}}
    );
    try testz.expectEqual(ctx.caret_layer.?, pane);

    // A null layer restores the root cursor.
    try notifyThrough(alloc, &d,
        \\{"jsonrpc":"2.0","method":"set_caret_layer","params":{"layer":null}}
    );
    try testz.expectEqual(ctx.caret_layer, null);
}

/// `set_caret_visible` flips the context's caret flag and leaves the root
/// layer's own DECTCEM flag alone.
pub fn setCaretVisibleHidesAndShowsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();
    var d = dispatch.Dispatcher.init(&ctx);
    try testz.expectTrue(ctx.caret_visible);

    try notifyThrough(alloc, &d,
        \\{"jsonrpc":"2.0","method":"set_caret_visible","params":{"visible":false}}
    );
    try testz.expectFalse(ctx.caret_visible);
    try testz.expectTrue(ctx.root.vt.cursor_visible);

    try notifyThrough(alloc, &d,
        \\{"jsonrpc":"2.0","method":"set_caret_visible","params":{"visible":true}}
    );
    try testz.expectTrue(ctx.caret_visible);
}

/// `set_caret_shape` picks one of the four named shapes, `null` (or an
/// absent field) goes back to the host's configured one, and a name the
/// host has no shape for is refused and leaves the setting alone.
pub fn setCaretShapeSetsAndClearsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();
    var d = dispatch.Dispatcher.init(&ctx);
    try testz.expectEqual(ctx.caret_shape, null);

    try notifyThrough(alloc, &d,
        \\{"jsonrpc":"2.0","method":"set_caret_shape","params":{"shape":"line"}}
    );
    try testz.expectEqual(ctx.caret_shape.?, glyphwire.CaretShape.line);

    try notifyThrough(alloc, &d,
        \\{"jsonrpc":"2.0","method":"set_caret_shape","params":{"shape":"underline"}}
    );
    try testz.expectEqual(ctx.caret_shape.?, glyphwire.CaretShape.underline);

    // A shape that doesn't exist is a bad request, not a silent reset.
    const bad = try roundTripThroughWire(alloc,
        \\{"jsonrpc":"2.0","method":"set_caret_shape","params":{"shape":"squiggle"}}
    );
    defer alloc.free(bad);
    if (d.handle(alloc, bad)) |_| return error.ExpectedFailure else |_| {}
    try testz.expectEqual(ctx.caret_shape.?, glyphwire.CaretShape.underline);

    try notifyThrough(alloc, &d,
        \\{"jsonrpc":"2.0","method":"set_caret_shape","params":{"shape":null}}
    );
    try testz.expectEqual(ctx.caret_shape, null);
}

/// `create_metadata`'s optional `drag` reaches the tag; `start_drag`
/// queues its payload for the host; an empty URI list is refused.
pub fn createMetadataDragAndStartDragTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();
    var d = dispatch.Dispatcher.init(&ctx);

    const create_msg =
        \\{"jsonrpc":"2.0","id":1,"method":"create_metadata","params":{"json":"{}","drag":{"uris":["file:///tmp/x.txt"],"label":"x.txt","icon":"file/text"}}}
    ;
    const created = try d.handle(alloc, create_msg);
    defer if (created.response) |r| alloc.free(r);
    try testz.expectTrue(std.mem.indexOf(u8, created.response.?, "\"handle\":1") != null);
    const drag = ctx.metadataDrag(@enumFromInt(1)).?;
    try testz.expectEqualStr(drag.uris[0], "file:///tmp/x.txt");
    try testz.expectEqualStr(drag.label.?, "x.txt");

    try notifyThrough(alloc, &d,
        \\{"jsonrpc":"2.0","method":"start_drag","params":{"uris":["file:///a","file:///b"],"label":"2 files"}}
    );
    var req = ctx.takeDragRequest().?;
    defer req.deinit(alloc);
    try testz.expectEqual(req.uris.len, 2);
    try testz.expectTrue(req.icon == null);

    const empty_start = try roundTripThroughWire(alloc,
        \\{"jsonrpc":"2.0","method":"start_drag","params":{"uris":[]}}
    );
    defer alloc.free(empty_start);
    if (d.handle(alloc, empty_start)) |_| return error.ExpectedFailure else |_| {}
    try testz.expectTrue(ctx.takeDragRequest() == null);
}

/// `set_drop_target`'s three shapes land on the layer, `"none"` clears
/// it, a cell shape missing its `row` / `col` or an unknown `mode` is
/// refused and leaves what was there, and repeating the target already
/// shown doesn't invalidate the layer's render cache.
pub fn setDropTargetSetsMovesAndClearsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();
    var d = dispatch.Dispatcher.init(&ctx);
    try testz.expectTrue(ctx.root.drop_target == null);

    try notifyThrough(alloc, &d,
        \\{"jsonrpc":"2.0","method":"set_drop_target","params":{"mode":"layer"}}
    );
    try testz.expectTrue(ctx.root.drop_target.? == .layer);

    try notifyThrough(alloc, &d,
        \\{"jsonrpc":"2.0","method":"set_drop_target","params":{"mode":"cells","row":2,"col":3,"rows":4,"cols":5}}
    );
    const c = ctx.root.drop_target.?.cells;
    try testz.expectEqual(c.row, 2);
    try testz.expectEqual(c.col, 3);
    try testz.expectEqual(c.rows, 4);
    try testz.expectEqual(c.cols, 5);

    // `rows` left out (or null, as `Client.setDropTarget` sends it) is one.
    try notifyThrough(alloc, &d,
        \\{"jsonrpc":"2.0","method":"set_drop_target","params":{"mode":"insert","row":0,"col":12,"rows":null}}
    );
    const ins = ctx.root.drop_target.?.insert;
    try testz.expectEqual(ins.col, 12);
    try testz.expectEqual(ins.rows, 1);

    // The same target again: nothing for the renderer to rebuild.
    const gen = ctx.root.renderGeneration();
    try notifyThrough(alloc, &d,
        \\{"jsonrpc":"2.0","method":"set_drop_target","params":{"mode":"insert","row":0,"col":12}}
    );
    try testz.expectEqual(ctx.root.renderGeneration(), gen);

    const bad_mode = try roundTripThroughWire(alloc,
        \\{"jsonrpc":"2.0","method":"set_drop_target","params":{"mode":"sideways"}}
    );
    defer alloc.free(bad_mode);
    if (d.handle(alloc, bad_mode)) |_| return error.ExpectedFailure else |_| {}
    const no_col = try roundTripThroughWire(alloc,
        \\{"jsonrpc":"2.0","method":"set_drop_target","params":{"mode":"cells","row":1}}
    );
    defer alloc.free(no_col);
    if (d.handle(alloc, no_col)) |_| return error.ExpectedFailure else |_| {}
    try testz.expectEqual(ctx.root.drop_target.?.insert.col, 12);

    try notifyThrough(alloc, &d,
        \\{"jsonrpc":"2.0","method":"set_drop_target","params":{"mode":"none"}}
    );
    try testz.expectTrue(ctx.root.drop_target == null);
}

pub fn setKeyRepeatSetsAndClearsOverrideTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();
    var d = dispatch.Dispatcher.init(&ctx);

    // Nothing asked for: the host's own default stands.
    try testz.expectEqual(ctx.key_repeat, null);

    try notifyThrough(alloc, &d,
        \\{"jsonrpc":"2.0","method":"set_key_repeat","params":{"delay_ms":30,"interval_ms":30}}
    );
    try testz.expectEqual(ctx.key_repeat.?.delay_ms, 30.0);
    try testz.expectEqual(ctx.key_repeat.?.interval_ms, 30.0);

    // Empty params clear the override.
    try notifyThrough(alloc, &d,
        \\{"jsonrpc":"2.0","method":"set_key_repeat","params":{}}
    );
    try testz.expectEqual(ctx.key_repeat, null);
}

pub fn setKeyRepeatBumpsGenerationEveryTimeTest(io: std.Io, alloc: std.mem.Allocator) !void {
    // The host cancels whatever is held on each arrival, so an arrival
    // has to be observable even when it sets the same numbers again --
    // zoe retimes on every mode change, and both modes may be
    // configured identically.
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();
    var d = dispatch.Dispatcher.init(&ctx);
    try testz.expectEqual(ctx.key_repeat_gen, 0);

    try notifyThrough(alloc, &d,
        \\{"jsonrpc":"2.0","method":"set_key_repeat","params":{"delay_ms":300,"interval_ms":30}}
    );
    try testz.expectEqual(ctx.key_repeat_gen, 1);

    try notifyThrough(alloc, &d,
        \\{"jsonrpc":"2.0","method":"set_key_repeat","params":{"delay_ms":300,"interval_ms":30}}
    );
    try testz.expectEqual(ctx.key_repeat_gen, 2);

    // Clearing the override counts too.
    try notifyThrough(alloc, &d,
        \\{"jsonrpc":"2.0","method":"set_key_repeat","params":{}}
    );
    try testz.expectEqual(ctx.key_repeat_gen, 3);
}

pub fn setKeyRepeatPartialParamsKeepTheOtherFieldTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();
    var d = dispatch.Dispatcher.init(&ctx);

    // With no override yet, the unnamed field comes from the protocol's
    // own default, not from whatever the host was running at.
    try notifyThrough(alloc, &d,
        \\{"jsonrpc":"2.0","method":"set_key_repeat","params":{"interval_ms":25}}
    );
    try testz.expectEqual(ctx.key_repeat.?.delay_ms, glyphwire.KeyRepeat.default_delay_ms);
    try testz.expectEqual(ctx.key_repeat.?.interval_ms, 25.0);

    // A second call naming only the delay keeps the interval just set.
    try notifyThrough(alloc, &d,
        \\{"jsonrpc":"2.0","method":"set_key_repeat","params":{"delay_ms":0}}
    );
    try testz.expectEqual(ctx.key_repeat.?.delay_ms, 0.0);
    try testz.expectEqual(ctx.key_repeat.?.interval_ms, 25.0);
}

pub fn setCaretLayerRejectsUnknownHandleTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();
    var d = dispatch.Dispatcher.init(&ctx);
    _ = try ctx.createLayer(20, 20, 0);
    try notifyThrough(alloc, &d,
        \\{"jsonrpc":"2.0","method":"set_caret_layer","params":{"layer":1}}
    );

    // An unknown handle is refused and the current setting is left alone
    // (root handle 0 counts as unknown here -- it has no lifecycle).
    const decoded = try roundTripThroughWire(alloc,
        \\{"jsonrpc":"2.0","method":"set_caret_layer","params":{"layer":99}}
    );
    defer alloc.free(decoded);
    try testz.expectError(d.handle(alloc, decoded), dispatch.DispatchError.UnknownLayer);
    try testz.expectEqual(ctx.caret_layer.?, @as(glyphwire.LayerHandle, @enumFromInt(1)));

    // Destroying the tracked layer drops the dangling handle.
    try ctx.destroyLayer(@enumFromInt(1));
    try testz.expectEqual(ctx.caret_layer, null);
}

pub fn cellPositionPropertyRoundTripsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();
    ctx.setCellMetrics(9, 18);
    var d = dispatch.Dispatcher.init(&ctx);
    const pane = try ctx.createLayer(20, 20, 0);

    try notifyThrough(alloc, &d,
        \\{"jsonrpc":"2.0","method":"set_property","params":{"layer":1,"property":"cell_position","row":3,"col":4}}
    );
    try testz.expectEqual(ctx.layerPtr(pane).?.pos.x, 36.0);
    try testz.expectEqual(ctx.layerPtr(pane).?.pos.y, 54.0);

    const get_msg =
        \\{"jsonrpc":"2.0","id":5,"method":"get_property","params":{"layer":1,"property":"cell_position"}}
    ;
    const get_decoded = try roundTripThroughWire(alloc, get_msg);
    defer alloc.free(get_decoded);
    const response_body = (try d.handle(alloc, get_decoded)).response.?;
    defer alloc.free(response_body);

    const Response = struct { id: i64, result: struct { row: usize, col: usize } };
    const parsed = try std.json.parseFromSlice(Response, alloc, response_body, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();
    try testz.expectEqual(parsed.value.result.row, 3);
    try testz.expectEqual(parsed.value.result.col, 4);
}

pub fn raiseAndLowerLayerNotificationsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();
    var d = dispatch.Dispatcher.init(&ctx);
    const a = try ctx.createLayer(4, 4, 0);
    const b = try ctx.createLayer(4, 4, 0);

    try notifyThrough(alloc, &d,
        \\{"jsonrpc":"2.0","method":"raise_layer","params":{"layer":1}}
    );
    try testz.expectEqual(ctx.layer_order.items[1], a);

    try notifyThrough(alloc, &d,
        \\{"jsonrpc":"2.0","method":"lower_layer","params":{"layer":1,"below":2}}
    );
    try testz.expectEqual(ctx.layer_order.items[0], a);
    try testz.expectEqual(ctx.layer_order.items[1], b);
}

pub fn raiseLayerRejectsAnUnknownHandleTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();
    var d = dispatch.Dispatcher.init(&ctx);

    const body =
        \\{"jsonrpc":"2.0","method":"raise_layer","params":{"layer":42}}
    ;
    const decoded = try roundTripThroughWire(alloc, body);
    defer alloc.free(decoded);
    try testz.expectError(d.handle(alloc, decoded), error.UnknownLayer);
}

// ─── Viewport, scroll offset and splits over the wire ───────────────────

pub fn viewportAndScrollOffsetRoundTripTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();
    var d = dispatch.Dispatcher.init(&ctx);
    const pane = try ctx.createLayer(90, 500, 0);

    try notifyThrough(alloc, &d,
        \\{"jsonrpc":"2.0","method":"set_property","params":{"layer":1,"property":"viewport","cols":30,"rows":40}}
    );
    try notifyThrough(alloc, &d,
        \\{"jsonrpc":"2.0","method":"set_property","params":{"layer":1,"property":"scroll_offset","row":100,"col":10}}
    );
    try testz.expectEqual(ctx.layerPtr(pane).?.scroll_off.row, 100);

    const get_msg =
        \\{"jsonrpc":"2.0","id":9,"method":"get_property","params":{"layer":1,"property":"scroll_offset"}}
    ;
    const get_decoded = try roundTripThroughWire(alloc, get_msg);
    defer alloc.free(get_decoded);
    const response_body = (try d.handle(alloc, get_decoded)).response.?;
    defer alloc.free(response_body);

    const Response = struct {
        id: i64,
        result: struct { row: usize, col: usize, max_row: usize, max_col: usize },
    };
    const parsed = try std.json.parseFromSlice(Response, alloc, response_body, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();
    try testz.expectEqual(parsed.value.result.row, 100);
    try testz.expectEqual(parsed.value.result.col, 10);
    try testz.expectEqual(parsed.value.result.max_row, 460);
    try testz.expectEqual(parsed.value.result.max_col, 60);
}

pub fn scrollOffsetIsClampedServerSideTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();
    var d = dispatch.Dispatcher.init(&ctx);
    const pane = try ctx.createLayer(40, 100, 0);

    try notifyThrough(alloc, &d,
        \\{"jsonrpc":"2.0","method":"set_property","params":{"layer":1,"property":"viewport","cols":40,"rows":10}}
    );
    try notifyThrough(alloc, &d,
        \\{"jsonrpc":"2.0","method":"set_property","params":{"layer":1,"property":"scroll_offset","row":9999,"col":9999}}
    );

    // A client can't park the viewport off the end of its own content.
    try testz.expectEqual(ctx.layerPtr(pane).?.scroll_off.row, 90);
    try testz.expectEqual(ctx.layerPtr(pane).?.scroll_off.col, 0);
}

pub fn scrollbarsPropertyRoundTripsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();
    var d = dispatch.Dispatcher.init(&ctx);
    _ = try ctx.createLayer(90, 500, 0);

    try notifyThrough(alloc, &d,
        \\{"jsonrpc":"2.0","method":"set_property","params":{"layer":1,"property":"viewport","cols":30,"rows":40}}
    );
    try notifyThrough(alloc, &d,
        \\{"jsonrpc":"2.0","method":"set_property","params":{"layer":1,"property":"scrollbars","vertical":true,"horizontal":true}}
    );

    const get_msg =
        \\{"jsonrpc":"2.0","id":11,"method":"get_property","params":{"layer":1,"property":"scrollbars"}}
    ;
    const get_decoded = try roundTripThroughWire(alloc, get_msg);
    defer alloc.free(get_decoded);
    const response_body = (try d.handle(alloc, get_decoded)).response.?;
    defer alloc.free(response_body);

    const Response = struct {
        result: struct {
            vertical: bool,
            horizontal: bool,
            row: usize,
            col: usize,
            max_row: usize,
            max_col: usize,
        },
    };
    const parsed = try std.json.parseFromSlice(Response, alloc, response_body, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();
    try testz.expectTrue(parsed.value.result.vertical);
    try testz.expectTrue(parsed.value.result.horizontal);
    try testz.expectEqual(parsed.value.result.max_row, 460);
}

pub fn createSplitReturnsAHandleTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();
    var d = dispatch.Dispatcher.init(&ctx);

    const msg =
        \\{"jsonrpc":"2.0","id":2,"method":"create_split","params":{"axis":"row"}}
    ;
    const decoded = try roundTripThroughWire(alloc, msg);
    defer alloc.free(decoded);
    const body = (try d.handle(alloc, decoded)).response.?;
    defer alloc.free(body);

    const Response = struct { result: struct { split: glyphwire.SplitHandle } };
    const parsed = try std.json.parseFromSlice(Response, alloc, body, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();
    try testz.expectEqual(@intFromEnum(parsed.value.result.split), 1);
    try testz.expectEqual(ctx.split_tree.node(@enumFromInt(1)).?.axis, .row);
}

pub fn createSplitCarriesTheResizableFlagTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();
    var d = dispatch.Dispatcher.init(&ctx);

    // Default (omitted) is resizable.
    {
        const decoded = try roundTripThroughWire(alloc,
            \\{"jsonrpc":"2.0","id":1,"method":"create_split","params":{"axis":"row"}}
        );
        defer alloc.free(decoded);
        const body = (try d.handle(alloc, decoded)).response.?;
        defer alloc.free(body);
    }
    try testz.expectTrue(ctx.split_tree.node(@enumFromInt(1)).?.resizable);

    // Explicit false lands on the split.
    {
        const decoded = try roundTripThroughWire(alloc,
            \\{"jsonrpc":"2.0","id":2,"method":"create_split","params":{"axis":"column","resizable":false}}
        );
        defer alloc.free(decoded);
        const body = (try d.handle(alloc, decoded)).response.?;
        defer alloc.free(body);
    }
    try testz.expectTrue(!ctx.split_tree.node(@enumFromInt(2)).?.resizable);
}

pub fn createSplitRejectsABadAxisTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();
    var d = dispatch.Dispatcher.init(&ctx);

    const msg =
        \\{"jsonrpc":"2.0","id":2,"method":"create_split","params":{"axis":"diagonal"}}
    ;
    const decoded = try roundTripThroughWire(alloc, msg);
    defer alloc.free(decoded);
    try testz.expectError(d.handle(alloc, decoded), error.InvalidSplitAxis);
}

pub fn splitChildrenLayOutAndBroadcastTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 100, 40, 0);
    defer ctx.deinit();
    var d = dispatch.Dispatcher.init(&ctx);
    const tree = try ctx.createLayer(30, 200, 0);
    _ = try ctx.createLayer(200, 500, 0);
    _ = try ctx.createSplit(.row);

    try notifyThrough(alloc, &d,
        \\{"jsonrpc":"2.0","method":"set_split_children","params":{"split":1,"children":[{"layer":1,"fixed":20},{"layer":2,"weight":1}]}}
    );

    // Nothing is laid out until a root split is named, so the broadcast
    // comes with `set_root_split`, not before it.
    const msg =
        \\{"jsonrpc":"2.0","method":"set_root_split","params":{"split":1}}
    ;
    const decoded = try roundTripThroughWire(alloc, msg);
    defer alloc.free(decoded);
    const result = try d.handle(alloc, decoded);
    const broadcast = result.broadcast.?;
    defer alloc.free(broadcast.body);
    try testz.expectEqual(broadcast.event, .layout);

    const Notif = struct {
        method: []const u8,
        params: struct {
            layers: []const struct { layer: u32, row: usize, col: usize, cols: usize, rows: usize },
        },
    };
    const parsed = try glyphwire.msgpack.decode(Notif, alloc, broadcast.body, .{});
    defer parsed.deinit();
    try testz.expectEqualStr(parsed.value.method, "layout");
    try testz.expectEqual(parsed.value.params.layers.len, 2);
    try testz.expectEqual(parsed.value.params.layers[0].cols, 20);
    try testz.expectEqual(parsed.value.params.layers[1].col, 21);
    try testz.expectEqual(ctx.layerPtr(tree).?.viewportCols(), 20);
}

/// A split edit inside a `batch` still ends in a `layout`: one, for the
/// whole batch, carrying every pane any of its edits moved. A batch
/// can't pass a sub-message's own broadcast on, and dropping it left
/// salacommander's zoom (a batched `set_split_children`) drawing at the
/// old width until a window resize laid everything out again.
pub fn batchedSplitEditBroadcastsOneLayoutTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 100, 40, 0);
    defer ctx.deinit();
    var d = dispatch.Dispatcher.init(&ctx);
    const left = try ctx.createLayer(200, 500, 0);
    const right = try ctx.createLayer(200, 500, 0);
    _ = try ctx.createSplit(.row);
    try notifyThrough(alloc, &d,
        \\{"jsonrpc":"2.0","method":"set_split_children","params":{"split":1,"children":[{"layer":1},{"layer":2}]}}
    );
    {
        const decoded = try roundTripThroughWire(alloc,
            \\{"jsonrpc":"2.0","method":"set_root_split","params":{"split":1}}
        );
        defer alloc.free(decoded);
        const r = try d.handle(alloc, decoded);
        if (r.broadcast) |b| alloc.free(b.body);
    }
    try testz.expectTrue(ctx.layerPtr(right).?.viewportCols() < 100);

    // Zoom: the right layer alone, then a hide, in one notification batch.
    const decoded = try roundTripThroughWire(alloc,
        \\{"jsonrpc":"2.0","method":"batch","params":{"messages":[
        \\{"jsonrpc":"2.0","method":"set_split_children","params":{"split":1,"children":[{"layer":2}]}},
        \\{"jsonrpc":"2.0","method":"set_property","params":{"layer":1,"property":"visibility","visible":false}}
        \\]}}
    );
    defer alloc.free(decoded);
    const result = try d.handle(alloc, decoded);
    try testz.expectTrue(result.response == null);
    const broadcast = result.broadcast.?;
    defer alloc.free(broadcast.body);
    try testz.expectEqual(broadcast.event, .layout);

    const Notif = struct {
        method: []const u8,
        params: struct {
            layers: []const struct { layer: u32, row: usize, col: usize, cols: usize, rows: usize },
        },
    };
    const parsed = try glyphwire.msgpack.decode(Notif, alloc, broadcast.body, .{});
    defer parsed.deinit();
    try testz.expectEqual(parsed.value.params.layers.len, 1);
    try testz.expectEqual(parsed.value.params.layers[0].layer, @intFromEnum(right));
    try testz.expectEqual(parsed.value.params.layers[0].col, 0);
    try testz.expectEqual(parsed.value.params.layers[0].cols, 100);
    try testz.expectEqual(ctx.layerPtr(right).?.viewportCols(), 100);
    _ = left;
    // Nothing left owed: a later relayout with no change reports nothing.
    try testz.expectFalse(d.layout_owed);
}

pub fn splitChildRejectsAnAmbiguousTargetTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 100, 40, 0);
    defer ctx.deinit();
    var d = dispatch.Dispatcher.init(&ctx);
    _ = try ctx.createLayer(10, 10, 0);
    _ = try ctx.createSplit(.row);

    // Both a layer and a split named in one child: malformed, not
    // something to pick a winner for.
    const both =
        \\{"jsonrpc":"2.0","method":"set_split_children","params":{"split":1,"children":[{"layer":1,"split":1}]}}
    ;
    const both_decoded = try roundTripThroughWire(alloc, both);
    defer alloc.free(both_decoded);
    try testz.expectError(d.handle(alloc, both_decoded), error.InvalidSplitChild);

    const neither =
        \\{"jsonrpc":"2.0","method":"set_split_children","params":{"split":1,"children":[{"weight":1}]}}
    ;
    const neither_decoded = try roundTripThroughWire(alloc, neither);
    defer alloc.free(neither_decoded);
    try testz.expectError(d.handle(alloc, neither_decoded), error.InvalidSplitChild);
}

pub fn moveDividerOverTheWireTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 100, 40, 0);
    defer ctx.deinit();
    var d = dispatch.Dispatcher.init(&ctx);
    const tree = try ctx.createLayer(30, 200, 0);
    _ = try ctx.createLayer(200, 500, 0);
    const split = try ctx.createSplit(.row);
    try ctx.setSplitChildren(split, &.{
        .{ .target = .{ .layer = @enumFromInt(1) }, .size = .{ .fixed = 20 } },
        .{ .target = .{ .layer = @enumFromInt(2) }, .size = .{ .weight = 1 } },
    });
    try ctx.setRootSplit(split);
    try ctx.layoutSplits(null, null);

    try notifyThrough(alloc, &d,
        \\{"jsonrpc":"2.0","method":"move_divider","params":{"split":1,"index":0,"delta":5}}
    );
    try testz.expectEqual(ctx.layerPtr(tree).?.viewportCols(), 25);
}

pub fn splitMessagesRejectUnknownHandlesTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 100, 40, 0);
    defer ctx.deinit();
    var d = dispatch.Dispatcher.init(&ctx);

    const msg =
        \\{"jsonrpc":"2.0","method":"set_root_split","params":{"split":42}}
    ;
    const decoded = try roundTripThroughWire(alloc, msg);
    defer alloc.free(decoded);
    try testz.expectError(d.handle(alloc, decoded), error.UnknownSplit);
}

pub fn scrollAndLayoutAreSubscribableTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();
    var d = dispatch.Dispatcher.init(&ctx);

    const msg =
        \\{"jsonrpc":"2.0","id":3,"method":"subscribe","params":{"events":["layout","scroll_offset"]}}
    ;
    const decoded = try roundTripThroughWire(alloc, msg);
    defer alloc.free(decoded);
    const body = (try d.handle(alloc, decoded)).response.?;
    defer alloc.free(body);

    try testz.expectTrue(d.subscriptions.hasStream(.layout));
    // `scroll_offset` rides the `scroll` subscription -- a client that
    // wants to know the view moved wants both kinds.
    try testz.expectTrue(d.subscriptions.hasStream(.scroll));
    try testz.expectTrue(d.subscriptions.has(.scroll_offset));
}

// ── Layer ownership: create records an owner, destroy enforces it, ──────
//    adopt adds a co-owner (see `core.ConnId` / `Dispatcher.conn_id`).

pub fn createLayerOverConnectionRecordsOwnerTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer ctx.deinit();
    var session = try glyphwire.Session.init(alloc, &ctx);
    defer session.deinit();
    var d = try helpers.attachedConnection(&session, 7);

    const create =
        \\{"jsonrpc":"2.0","id":1,"method":"create_layer","params":{"scrollback_rows":0}}
    ;
    const result = try d.handle(alloc, create);
    defer if (result.response) |r| alloc.free(r);
    try testz.expectTrue(std.mem.indexOf(u8, result.response.?, "\"handle\":1") != null);

    try testz.expectTrue(ctx.layerHasOwner(@enumFromInt(1), 7));
    try testz.expectTrue(!ctx.layerHasOwner(@enumFromInt(1), 8));
}

pub fn destroyLayerFromNonOwnerConnectionIsRejectedTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer ctx.deinit();
    var session = try glyphwire.Session.init(alloc, &ctx);
    defer session.deinit();

    var owner = try helpers.attachedConnection(&session, 7);
    const create =
        \\{"jsonrpc":"2.0","id":1,"method":"create_layer","params":{"scrollback_rows":0}}
    ;
    const created = try owner.handle(alloc, create);
    if (created.response) |r| alloc.free(r);

    var other = try helpers.attachedConnection(&session, 8);
    const destroy =
        \\{"jsonrpc":"2.0","method":"destroy_layer","params":{"layer":1}}
    ;
    try testz.expectError(other.handle(alloc, destroy), dispatch.DispatchError.LayerPermissionDenied);
    try testz.expectTrue(ctx.layerPtr(@enumFromInt(1)) != null);
}

pub fn destroyLayerFromOwnerConnectionSucceedsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer ctx.deinit();
    var session = try glyphwire.Session.init(alloc, &ctx);
    defer session.deinit();
    var d = try helpers.attachedConnection(&session, 7);

    const create =
        \\{"jsonrpc":"2.0","id":1,"method":"create_layer","params":{"scrollback_rows":0}}
    ;
    const created = try d.handle(alloc, create);
    if (created.response) |r| alloc.free(r);

    const destroy =
        \\{"jsonrpc":"2.0","method":"destroy_layer","params":{"layer":1}}
    ;
    try testz.expectTrue((try d.handle(alloc, destroy)).response == null);
    try testz.expectTrue(ctx.layerPtr(@enumFromInt(1)) == null);
}

pub fn adoptLayerLetsSecondConnectionDestroyItTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer ctx.deinit();
    var session = try glyphwire.Session.init(alloc, &ctx);
    defer session.deinit();

    var creator = try helpers.attachedConnection(&session, 7);
    const create =
        \\{"jsonrpc":"2.0","id":1,"method":"create_layer","params":{"scrollback_rows":0}}
    ;
    const created = try creator.handle(alloc, create);
    if (created.response) |r| alloc.free(r);

    var adopter = try helpers.attachedConnection(&session, 8);
    const adopt =
        \\{"jsonrpc":"2.0","method":"adopt_layer","params":{"layer":1}}
    ;
    try testz.expectTrue((try adopter.handle(alloc, adopt)).response == null);
    try testz.expectTrue(ctx.layerHasOwner(@enumFromInt(1), 7));
    try testz.expectTrue(ctx.layerHasOwner(@enumFromInt(1), 8));

    const destroy =
        \\{"jsonrpc":"2.0","method":"destroy_layer","params":{"layer":1}}
    ;
    try testz.expectTrue((try adopter.handle(alloc, destroy)).response == null);
    try testz.expectTrue(ctx.layerPtr(@enumFromInt(1)) == null);
}

pub fn adoptLayerUnknownHandleErrorsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer ctx.deinit();
    var session = try glyphwire.Session.init(alloc, &ctx);
    defer session.deinit();
    var d = try helpers.attachedConnection(&session, 8);

    const adopt =
        \\{"jsonrpc":"2.0","method":"adopt_layer","params":{"layer":999}}
    ;
    try testz.expectError(d.handle(alloc, adopt), dispatch.DispatchError.UnknownLayer);
}

pub fn inProcessDispatcherBypassesLayerOwnershipTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer ctx.deinit();
    var session = try glyphwire.Session.init(alloc, &ctx);
    defer session.deinit();

    // No connection id: `init`, not `initForConnection`.
    var in_process = dispatch.Dispatcher.init(&ctx);
    const create =
        \\{"jsonrpc":"2.0","id":1,"method":"create_layer","params":{"scrollback_rows":0}}
    ;
    const created = try in_process.handle(alloc, create);
    if (created.response) |r| alloc.free(r);

    // The in-process layer has no owners, so a real connection can't
    // destroy it...
    var conn = try helpers.attachedConnection(&session, 9);
    const destroy =
        \\{"jsonrpc":"2.0","method":"destroy_layer","params":{"layer":1}}
    ;
    try testz.expectError(conn.handle(alloc, destroy), dispatch.DispatchError.LayerPermissionDenied);

    // ...but the in-process dispatcher itself still can.
    try testz.expectTrue((try in_process.handle(alloc, destroy)).response == null);
    try testz.expectTrue(ctx.layerPtr(@enumFromInt(1)) == null);
}

/// Each of these once overflowed in a handler, which panics the host and
/// takes every pane with it. Numbers are clamped as they are decoded, so
/// each now does what the same request with a merely large one would.
pub fn extremeNumbersAreClampedTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    const requests = [_][]const u8{
        \\{"method":"clear","params":{"row":1,"col":1,"rows":18446744073709551615,"cols":18446744073709551615}}
        ,
        \\{"method":"set_bg","params":{"row":1,"col":1,"rows":18446744073709551615,"cols":18446744073709551615,"bg":{"r":1,"g":2,"b":3}}}
        ,
        \\{"method":"write_text","params":{"row":0,"col":3,"max_cols":18446744073709551615,"text":"x"}}
        ,
        \\{"method":"write_text","params":{"row":18446744073709551615,"col":18446744073709551615,"text":"x"}}
        ,
        \\{"id":1,"method":"scroll_view","params":{"offset":18446744073709551615}}
        ,
        \\{"id":1,"method":"scroll_view","params":{"offset":1,"delta":9223372036854775807}}
        ,
        \\{"method":"set_selection","params":{"anchor":{"above":9223372036854775807,"col":0},"active":{"above":-9223372036854775808,"col":18446744073709551615}}}
        ,
        \\{"id":1,"method":"create_table","params":{"row":18446744073709551615,"col":0,"columns":[{"name":"A","width":18446744073709551615}]}}
        ,
        \\{"method":"table_set_rows","params":{"table":1,"rows":[[{"display":"x"}]]}}
        ,
    };
    for (requests) |request| {
        var ctx = try glyphwire.Context.init(alloc, 20, 6, 20);
        defer ctx.deinit();
        var d = dispatch.Dispatcher.init(&ctx);
        // A table for `table_set_rows`, anchored where nothing can scroll
        // it into view.
        dispatch_helpers.freeResult(alloc, try d.handle(alloc,
            \\{"id":1,"method":"create_table","params":{"row":18446744073709551615,"col":0,"columns":[{"name":"A","width":4}]}}
        ));
        dispatch_helpers.freeResult(alloc, try d.handle(alloc, request));
        // The next output scrolls whatever the request left behind.
        dispatch_helpers.freeResult(alloc, try d.handle(alloc,
            \\{"method":"write_text","params":{"text":"1\n2\n3\n4\n5\n6\n7\n8\n"}}
        ));
    }
}

/// A clamped scrollback count must still fail like the nonsense it was,
/// not become a layer of millions of rows.
pub fn hugeScrollbackIsStillLayerTooLargeTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 20, 6, 0);
    defer ctx.deinit();
    var d = dispatch.Dispatcher.init(&ctx);
    try testz.expectError(d.handle(alloc,
        \\{"id":1,"method":"create_layer","params":{"width":1,"height":1,"scrollback_rows":9223372036854775807}}
    ), error.LayerTooLarge);
}

/// A float past any screen is clamped to one the renderer can turn into a
/// pixel; NaN, which only MessagePack can carry, is refused.
pub fn extremeFloatsAreClampedAndNanRefusedTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 20, 6, 0);
    defer ctx.deinit();
    const handle = try ctx.createLayer(4, 2, 0);
    var d = dispatch.Dispatcher.init(&ctx);
    d.format = .msgpack;

    const Move = struct {
        id: u32 = 1,
        method: []const u8 = "set_property",
        params: struct { layer: glyphwire.LayerHandle, property: []const u8 = "position", x: f32, y: f32 = 0 },
    };
    const far = try glyphwire.msgpack.encodeAlloc(alloc, Move{ .params = .{ .layer = handle, .x = std.math.inf(f32) } }, .{});
    defer alloc.free(far);
    dispatch_helpers.freeResult(alloc, try d.handle(alloc, far));
    try testz.expectEqual(ctx.layerPtr(handle).?.pos.x, @as(f32, dispatch.max_param));

    const nan = try glyphwire.msgpack.encodeAlloc(alloc, Move{ .params = .{ .layer = handle, .x = std.math.nan(f32) } }, .{});
    defer alloc.free(nan);
    try testz.expectError(d.handle(alloc, nan), dispatch.DispatchError.InvalidNumber);
    try testz.expectEqual(ctx.layerPtr(handle).?.pos.x, @as(f32, dispatch.max_param));
}
