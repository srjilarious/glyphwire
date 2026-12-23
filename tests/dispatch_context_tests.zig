// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! Contexts and panes over the wire: creating, destroying, activating,
//! attaching and adopting contexts, panes and their programs, and the
//! context access rules (tokens, what an unattached connection sees).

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
const freeResult = dispatch_helpers.freeResult;
const attachContextMsg = dispatch_helpers.attachContextMsg;
const listContexts = dispatch_helpers.listContexts;

// ── Context management: create/destroy/activate/attach/adopt ───────────

pub fn createContextRetargetsTheConnectionAndBroadcastsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();
    var d = try helpers.attachedConnection(&session, 7);

    const result = try d.handle(alloc,
        \\{"jsonrpc":"2.0","id":1,"method":"create_context","params":{"scrollback_rows":0}}
    );
    defer if (result.response) |r| alloc.free(r);
    defer if (result.broadcast) |b| alloc.free(b.body);

    try testz.expectTrue(std.mem.indexOf(u8, result.response.?, "\"context\":1") != null);
    try testz.expectTrue(result.broadcast != null);
    try testz.expectEqual(result.broadcast.?.event, .context);
    try expectPushHas(alloc, result.broadcast.?.body, "\"context\":1");

    // The dispatcher now points at the new context, and it's visible.
    try testz.expectEqual(d.active_ctx, @as(glyphwire.ContextHandle, @enumFromInt(1)));
    try testz.expectEqual(session.focusedContextHandle(), @as(glyphwire.ContextHandle, @enumFromInt(1)));
    try testz.expectEqual(session.contextPtr(@enumFromInt(1)).?, d.ctx);
}

/// The shell's Enter launches a full-screen program, whose context takes
/// focus before the key comes back up. The release has to clear the same
/// down-set the press went into, or the next Enter once the program has
/// exited is dropped as a redundant press-while-down (the "have to hit
/// Enter twice after gwmd" bug).
pub fn keyReleasedAfterAContextSwitchDoesNotSwallowTheNextPressTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();
    var d = try helpers.managerConnection(&session, 7);

    const press =
        \\{"jsonrpc":"2.0","method":"report_key","params":{"key":"enter","pressed":true}}
    ;
    const release =
        \\{"jsonrpc":"2.0","method":"report_key","params":{"key":"enter","pressed":false}}
    ;

    const first_press = try d.handle(alloc, press);
    alloc.free(first_press.broadcast.?.body);

    const created = try d.handle(alloc,
        \\{"jsonrpc":"2.0","id":1,"method":"create_context","params":{"scrollback_rows":0}}
    );
    if (created.response) |r| alloc.free(r);
    if (created.broadcast) |b| alloc.free(b.body);
    try testz.expectEqual(session.focusedContextHandle(), @as(glyphwire.ContextHandle, @enumFromInt(1)));

    const first_release = try d.handle(alloc, release);
    try testz.expectTrue(first_release.broadcast != null);
    alloc.free(first_release.broadcast.?.body);

    const destroyed = try d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"destroy_context","params":{"context":1}}
    );
    if (destroyed.response) |r| alloc.free(r);
    if (destroyed.broadcast) |b| alloc.free(b.body);
    try testz.expectEqual(session.focusedContextHandle(), glyphwire.root_context_handle);

    const second_press = try d.handle(alloc, press);
    try testz.expectTrue(second_press.broadcast != null);
    defer alloc.free(second_press.broadcast.?.body);
    try expectPushHas(alloc, second_press.broadcast.?.body, "key_down");
}

pub fn createContextAndSetWindowScrollbarToggleTheFlagTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();
    var d = try helpers.attachedConnection(&session, 7);

    // A pure-TUI client creates its context with the window bar off.
    const created = try d.handle(alloc,
        \\{"jsonrpc":"2.0","id":1,"method":"create_context","params":{"scrollback_rows":0,"window_scrollbar":false}}
    );
    if (created.response) |r| alloc.free(r);
    if (created.broadcast) |b| alloc.free(b.body);
    try testz.expectTrue(!session.contextPtr(@enumFromInt(1)).?.window_scrollbar);
    // The root context keeps its default.
    try testz.expectTrue(root.window_scrollbar);

    // And it can turn it back on at runtime.
    _ = try d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"set_window_scrollbar","params":{"visible":true}}
    );
    try testz.expectTrue(session.contextPtr(@enumFromInt(1)).?.window_scrollbar);
}

pub fn writeTextAfterCreateContextLandsOnTheNewContextNotRootTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();
    var d = try helpers.attachedConnection(&session, 7);

    const created = try d.handle(alloc,
        \\{"jsonrpc":"2.0","id":1,"method":"create_context","params":{"scrollback_rows":0}}
    );
    if (created.response) |r| alloc.free(r);
    if (created.broadcast) |b| alloc.free(b.body);

    _ = try d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"write_text","params":{"text":"hi"}}
    );

    // The shell's root context is untouched; the new context has it.
    try testz.expectEqual(root.root.cell(0, 0).grapheme_len, @as(u8, 0));
    try testz.expectTrue(std.mem.eql(u8, session.contextPtr(@enumFromInt(1)).?.root.cell(0, 0).grapheme(), "h"));
}

pub fn destroyContextFromNonOwnerIsRejectedTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    var owner = try helpers.attachedConnection(&session, 7);
    const created = try owner.handle(alloc,
        \\{"jsonrpc":"2.0","id":1,"method":"create_context","params":{"scrollback_rows":0}}
    );
    if (created.response) |r| alloc.free(r);
    if (created.broadcast) |b| alloc.free(b.body);

    var other = try helpers.attachedConnection(&session, 8);
    try testz.expectError(other.handle(alloc,
        \\{"jsonrpc":"2.0","method":"destroy_context","params":{"context":1}}
    ), dispatch.DispatchError.ContextPermissionDenied);
    try testz.expectTrue(session.contextPtr(@enumFromInt(1)) != null);
}

pub fn destroyContextFromOwnerRestoresThePreviousVisibleTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();
    var d = try helpers.attachedConnection(&session, 7);

    const created = try d.handle(alloc,
        \\{"jsonrpc":"2.0","id":1,"method":"create_context","params":{"scrollback_rows":0}}
    );
    if (created.response) |r| alloc.free(r);
    if (created.broadcast) |b| alloc.free(b.body);

    const gone = try d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"destroy_context","params":{"context":1}}
    );
    defer if (gone.broadcast) |b| alloc.free(b.body);
    try testz.expectTrue(gone.broadcast != null);
    try testz.expectEqual(session.focusedContextHandle(), glyphwire.root_context_handle);
    // The dispatcher fell back to the visible (root) context.
    try testz.expectEqual(d.active_ctx, glyphwire.root_context_handle);
    try testz.expectEqual(d.ctx, &root);

    try testz.expectError(d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"destroy_context","params":{"context":0}}
    ), dispatch.DispatchError.RootContextImmutable);
}

pub fn activateContextChangesVisibilityNotWhichContextTheConnectionDrawsOnTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();
    var d = try helpers.attachedConnection(&session, 7);

    const created = try d.handle(alloc,
        \\{"jsonrpc":"2.0","id":1,"method":"create_context","params":{"scrollback_rows":0}}
    );
    if (created.response) |r| alloc.free(r);
    if (created.broadcast) |b| alloc.free(b.body);

    // Background self: show root, but keep drawing on context 1.
    const bg = try d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"activate_context","params":{"context":0}}
    );
    if (bg.broadcast) |b| alloc.free(b.body);
    try testz.expectEqual(session.focusedContextHandle(), glyphwire.root_context_handle);
    try testz.expectEqual(d.active_ctx, @as(glyphwire.ContextHandle, @enumFromInt(1)));

    _ = try d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"write_text","params":{"text":"x"}}
    );
    try testz.expectTrue(std.mem.eql(u8, session.contextPtr(@enumFromInt(1)).?.root.cell(0, 0).grapheme(), "x"));
    try testz.expectEqual(root.root.cell(0, 0).grapheme_len, @as(u8, 0));

    // Restore self.
    const fg = try d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"activate_context","params":{"context":1}}
    );
    if (fg.broadcast) |b| alloc.free(b.body);
    try testz.expectEqual(session.focusedContextHandle(), @as(glyphwire.ContextHandle, @enumFromInt(1)));
}

pub fn attachContextRetargetsWithoutOwningTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    var creator = try helpers.attachedConnection(&session, 7);
    const created = try creator.handle(alloc,
        \\{"jsonrpc":"2.0","id":1,"method":"create_context","params":{"scrollback_rows":0}}
    );
    if (created.response) |r| alloc.free(r);
    if (created.broadcast) |b| alloc.free(b.body);

    // A second connection (a paired listener) attaches -- retargeted, but
    // not an owner, so it can't destroy it.
    var listener = try helpers.attachedConnection(&session, 8);
    _ = try listener.handle(alloc,
        \\{"jsonrpc":"2.0","method":"attach_context","params":{"context":1}}
    );
    try testz.expectEqual(listener.active_ctx, @as(glyphwire.ContextHandle, @enumFromInt(1)));
    try testz.expectTrue(!session.contextHasOwner(@enumFromInt(1), 8));

    try testz.expectError(listener.handle(alloc,
        \\{"jsonrpc":"2.0","method":"destroy_context","params":{"context":1}}
    ), dispatch.DispatchError.ContextPermissionDenied);

    try testz.expectError(listener.handle(alloc,
        \\{"jsonrpc":"2.0","method":"attach_context","params":{"context":999}}
    ), dispatch.DispatchError.UnknownContext);
}

pub fn attachLayerMakesAnOmittedLayerMeanTheSurfaceTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();

    // The panel: what a host (salacommander's Ctrl+` layer) creates for
    // the program it is about to launch.
    var d = dispatch.Dispatcher.init(&root);
    const created = try d.handle(alloc,
        \\{"jsonrpc":"2.0","id":1,"method":"create_layer","params":{"width":20,"height":4}}
    );
    if (created.response) |r| alloc.free(r);
    if (created.broadcast) |b| alloc.free(b.body);

    // The program declares it, as `Client.connect` does from
    // GLYPHWIRE_LAYER, and then draws with no layer of its own.
    _ = try d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"attach_layer","params":{"layer":1}}
    );
    _ = try d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"set_property","params":{"property":"cursor","row":1,"col":0}}
    );
    _ = try d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"write_text","params":{"text":"panel"}}
    );

    const panel = root.layerPtr(@enumFromInt(1)).?;
    try testz.expectEqualStr(panel.cell(1, 0).grapheme(), "p");
    // ...and the root layer underneath it was never touched, which is
    // the bug this exists to stop.
    try testz.expectEqualStr(root.layerPtr(null).?.cell(1, 0).grapheme(), "");

    // Null puts it back, and an unknown handle is refused rather than
    // silently redirecting every later draw.
    _ = try d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"attach_layer","params":{}}
    );
    _ = try d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"set_property","params":{"property":"cursor","row":2,"col":0}}
    );
    _ = try d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"write_text","params":{"text":"root"}}
    );
    try testz.expectEqualStr(root.layerPtr(null).?.cell(2, 0).grapheme(), "r");

    try testz.expectError(d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"attach_layer","params":{"layer":999}}
    ), dispatch.DispatchError.UnknownLayer);
}

pub fn attachLayerSurvivesItsLayerBeingDestroyedTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();

    var d = dispatch.Dispatcher.init(&root);
    const created = try d.handle(alloc,
        \\{"jsonrpc":"2.0","id":1,"method":"create_layer","params":{"width":20,"height":4}}
    );
    if (created.response) |r| alloc.free(r);
    if (created.broadcast) |b| alloc.free(b.body);
    _ = try d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"attach_layer","params":{"layer":1}}
    );
    _ = try d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"destroy_layer","params":{"layer":1}}
    );

    // The panel is gone -- the client keeps drawing, on the root layer,
    // rather than failing every message from here on.
    _ = try d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"set_property","params":{"property":"cursor","row":0,"col":0}}
    );
    _ = try d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"write_text","params":{"text":"x"}}
    );
    try testz.expectEqualStr(root.layerPtr(null).?.cell(0, 0).grapheme(), "x");
}

/// A program launched in a panel (`GLYPHWIRE_LAYER`) that goes full
/// screen: its surface is the panel's handle, which means nothing in the
/// context it creates -- and every context numbers its layers from 1, so
/// it can name one of the program's own there. Dropped on the switch, the
/// program's omitted-`layer` calls land on its own root, and after it
/// destroys that context and falls back, never on the panel.
pub fn surfaceDoesNotFollowCreateContextTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    var d = try helpers.attachedConnection(&session, 7);
    const panel_made = try d.handle(alloc,
        \\{"jsonrpc":"2.0","id":1,"method":"create_layer","params":{"width":20,"height":4}}
    );
    if (panel_made.response) |r| alloc.free(r);
    if (panel_made.broadcast) |b| alloc.free(b.body);
    _ = try d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"attach_layer","params":{"layer":1}}
    );

    const created = try d.handle(alloc,
        \\{"jsonrpc":"2.0","id":2,"method":"create_context","params":{"scrollback_rows":0}}
    );
    if (created.response) |r| alloc.free(r);
    if (created.broadcast) |b| alloc.free(b.body);
    // Its first layer: the same handle as the panel.
    const own = try d.handle(alloc,
        \\{"jsonrpc":"2.0","id":3,"method":"create_layer","params":{"width":20,"height":4}}
    );
    if (own.response) |r| alloc.free(r);
    if (own.broadcast) |b| alloc.free(b.body);

    _ = try d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"write_text","params":{"text":"full"}}
    );
    const full = session.contextPtr(@enumFromInt(1)).?;
    try testz.expectEqualStr(full.layerPtr(null).?.cell(0, 0).grapheme(), "f");
    try testz.expectEqualStr(full.layerPtr(@enumFromInt(1)).?.cell(0, 0).grapheme(), "");

    const gone = try d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"destroy_context","params":{"context":1}}
    );
    if (gone.broadcast) |b| alloc.free(b.body);

    // Back on the context it was started in, drawing on its root.
    _ = try d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"write_text","params":{"text":"back"}}
    );
    try testz.expectEqualStr(root.layerPtr(null).?.cell(0, 0).grapheme(), "b");
    try testz.expectEqualStr(root.layerPtr(@enumFromInt(1)).?.cell(0, 0).grapheme(), "");
}

pub fn adoptContextLetsASecondConnectionDestroyItTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    var creator = try helpers.attachedConnection(&session, 7);
    const created = try creator.handle(alloc,
        \\{"jsonrpc":"2.0","id":1,"method":"create_context","params":{"scrollback_rows":0}}
    );
    if (created.response) |r| alloc.free(r);
    if (created.broadcast) |b| alloc.free(b.body);

    var adopter = try helpers.attachedConnection(&session, 8);
    _ = try adopter.handle(alloc,
        \\{"jsonrpc":"2.0","method":"adopt_context","params":{"context":1}}
    );
    try testz.expectTrue(session.contextHasOwner(@enumFromInt(1), 7));
    try testz.expectTrue(session.contextHasOwner(@enumFromInt(1), 8));

    const gone = try adopter.handle(alloc,
        \\{"jsonrpc":"2.0","method":"destroy_context","params":{"context":1}}
    );
    if (gone.broadcast) |b| alloc.free(b.body);
    try testz.expectTrue(session.contextPtr(@enumFromInt(1)) == null);
}

pub fn createContextTitleIsListedTopFirstWithTheCallersOwnContextTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    // The shell: inherits the root context and names it.
    var shell = try helpers.attachedConnection(&session, 7);
    _ = try shell.handle(alloc,
        \\{"jsonrpc":"2.0","method":"set_context_title","params":{"title":"gw-shell"}}
    );

    // An editor started from it: its own context, named at creation.
    var editor = try helpers.attachedConnection(&session, 8);
    const created = try editor.handle(alloc,
        \\{"jsonrpc":"2.0","id":1,"method":"create_context","params":{"title":"zoe main.zig"}}
    );
    if (created.response) |r| alloc.free(r);
    if (created.broadcast) |b| alloc.free(b.body);

    var list = try listContexts(&shell, alloc);
    defer list.deinit();
    const r = list.value.result;
    // `current` is the *asking* connection's context, not what's on top.
    try testz.expectEqual(r.current, glyphwire.root_context_handle);
    try testz.expectEqual(r.contexts.len, 2);
    try testz.expectEqual(@intFromEnum(r.contexts[0].context), 1);
    try testz.expectEqualStr(r.contexts[0].title, "zoe main.zig");
    try testz.expectTrue(r.contexts[0].visible);
    try testz.expectEqual(r.contexts[1].context, glyphwire.root_context_handle);
    try testz.expectEqualStr(r.contexts[1].title, "gw-shell");
    try testz.expectFalse(r.contexts[1].visible);
}

pub fn activateContextReordersListContextsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    var a = try helpers.attachedConnection(&session, 7);
    var b = try helpers.attachedConnection(&session, 8);
    inline for (.{ &a, &b }) |d| {
        const created = try d.handle(alloc,
            \\{"jsonrpc":"2.0","id":1,"method":"create_context","params":{}}
        );
        if (created.response) |r| alloc.free(r);
        if (created.broadcast) |bc| alloc.free(bc.body);
    }

    // Bringing the first one back moves it above the second, and the
    // second keeps running underneath -- nothing is destroyed.
    const act = try b.handle(alloc,
        \\{"jsonrpc":"2.0","method":"activate_context","params":{"context":1}}
    );
    if (act.broadcast) |bc| alloc.free(bc.body);

    var list = try listContexts(&b, alloc);
    defer list.deinit();
    const r = list.value.result;
    try testz.expectEqual(@intFromEnum(r.current), 2);
    try testz.expectEqual(r.contexts.len, 3);
    try testz.expectEqual(@intFromEnum(r.contexts[0].context), 1);
    try testz.expectEqual(@intFromEnum(r.contexts[1].context), 2);
    try testz.expectEqual(r.contexts[2].context, glyphwire.root_context_handle);
    // Nobody named these.
    try testz.expectEqualStr(r.contexts[0].title, "");
}

pub fn contextMessagesOnASessionlessDispatcherReportNoContextSessionTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer ctx.deinit();
    var d = dispatch.Dispatcher.init(&ctx);

    try testz.expectError(d.handle(alloc,
        \\{"jsonrpc":"2.0","id":1,"method":"create_context","params":{"scrollback_rows":0}}
    ), dispatch.DispatchError.NoContextSession);
    try testz.expectError(d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"activate_context","params":{"context":1}}
    ), dispatch.DispatchError.NoContextSession);
    try testz.expectError(d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"attach_context","params":{"context":1}}
    ), dispatch.DispatchError.NoContextSession);
}

// ─── Panes ──────────────────────────────────────────────────────────────

pub fn paneTreeOpsRequireTheWindowManagerRoleTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();
    var d = try helpers.attachedConnection(&session, 7);

    // A program that merely runs inside a pane must not be able to reshape
    // the window around itself.
    try testz.expectError(d.handle(alloc,
        \\{"jsonrpc":"2.0","id":1,"method":"create_pane","params":{}}
    ), error.NotWindowManager);
    try testz.expectError(d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"set_root_split","params":{"scope":"window","split":null}}
    ), error.NotWindowManager);

    // Claim the role, and the same calls go through.
    const role = try d.handle(alloc,
        \\{"jsonrpc":"2.0","id":2,"method":"request_role","params":{"role":"window_manager"}}
    );
    defer if (role.response) |r| alloc.free(r);
    try testz.expectTrue(std.mem.indexOf(u8, role.response.?, "\"granted\":true") != null);

    const made = try d.handle(alloc,
        \\{"jsonrpc":"2.0","id":3,"method":"create_pane","params":{"scrollback_rows":0}}
    );
    defer if (made.response) |r| alloc.free(r);
    try testz.expectTrue(std.mem.indexOf(u8, made.response.?, "\"pane\":1") != null);
    // A pane-tree edit tells the caller to re-lay-out.
    try testz.expectTrue(made.panes_changed);
}

/// `set_overlay_pane` puts a pane over the whole window at once -- so a
/// `focus_pane` right behind it lands -- wins every hit test while raised,
/// keeps the window's size through a relayout, and moves focus off itself
/// when lowered. The root pane can't be raised, and destroying the raised
/// pane lowers it.
pub fn setOverlayPaneRaisesAPaneOverTheWindowTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();
    var d = try helpers.attachedConnection(&session, 7);

    try testz.expectError(d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"set_overlay_pane","params":{"pane":1}}
    ), error.NotWindowManager);
    try testz.expectTrue(session.claimManager(7, 0) != null);

    const made = try session.createPane(7, 0);
    try testz.expectFalse(session.panePtr(made.pane).?.mapped);
    try testz.expectError(d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"set_overlay_pane","params":{"pane":0}}
    ), error.RootPaneImmutable);
    try testz.expectError(d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"set_overlay_pane","params":{"pane":9}}
    ), error.UnknownPane);

    const raised = try d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"set_overlay_pane","params":{"pane":1}}
    );
    try testz.expectTrue(raised.panes_changed);
    try testz.expectTrue(session.panePtr(made.pane).?.mapped);
    try session.focusPane(made.pane);
    try testz.expectEqual(session.paneAt(3, 3).?, made.pane);

    try session.layoutPanes(null, null);
    const r = session.panePtr(made.pane).?.rect;
    try testz.expectEqual(r.cols, 40);
    try testz.expectEqual(r.rows, 10);
    try testz.expectEqual(session.paneAt(3, 3).?, made.pane);

    _ = try d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"set_overlay_pane","params":{"pane":null}}
    );
    try testz.expectFalse(session.panePtr(made.pane).?.mapped);
    try testz.expectEqual(session.focusedPaneHandle(), glyphwire.root_pane_handle);
    try testz.expectEqual(session.paneAt(3, 3).?, glyphwire.root_pane_handle);

    try session.setOverlayPane(made.pane, null);
    try session.destroyPane(made.pane);
    try testz.expectTrue(session.overlay_pane == null);
}

/// `create_tree` / `destroy_tree` and `set_root_split`'s `tree` over the
/// wire: the manager's only, a tree's handle comes back, a split roots
/// one tree at a time, and a tree still holding a pane won't go.
pub fn createAndDestroyTreeOverTheWireTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();
    var d = try helpers.attachedConnection(&session, 7);

    try testz.expectError(d.handle(alloc,
        \\{"jsonrpc":"2.0","id":1,"method":"create_tree","params":{}}
    ), error.NotWindowManager);
    try testz.expectTrue(session.claimManager(7, 0) != null);

    const a = try session.createPane(7, 0);
    const split = try session.createPaneSplit(.row, true);
    try session.setPaneSplitChildren(split, &.{.{ .target = .{ .pane = a.pane }, .size = .{ .weight = 1 } }});

    // An empty tree, then rooted with `set_root_split`'s `tree`.
    const made = try d.handle(alloc,
        \\{"jsonrpc":"2.0","id":2,"method":"create_tree","params":{}}
    );
    defer if (made.response) |r| alloc.free(r);
    try testz.expectTrue(made.panes_changed);
    try testz.expectTrue(std.mem.indexOf(u8, made.response.?, "\"tree\":1") != null);
    _ = try d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"set_root_split","params":{"scope":"window","split":1,"tree":1}}
    );
    try testz.expectEqual(session.trees.get(@enumFromInt(1)).?.root.?, split);

    // The same split can't also root the main window's tree.
    try testz.expectError(d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"set_root_split","params":{"scope":"window","split":1}}
    ), error.SplitInOtherTree);
    try testz.expectError(d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"set_root_split","params":{"scope":"window","split":1,"tree":9}}
    ), error.UnknownTree);

    try testz.expectError(d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"destroy_tree","params":{"tree":1}}
    ), error.TreeNotEmpty);
    try testz.expectError(d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"destroy_tree","params":{"tree":0}}
    ), error.RootTreeImmutable);

    _ = try d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"set_root_split","params":{"scope":"window","split":null,"tree":1}}
    );
    const gone = try d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"destroy_tree","params":{"tree":1}}
    );
    try testz.expectTrue(gone.panes_changed);
    try testz.expectTrue(!session.trees.contains(@enumFromInt(1)));
}

/// `move_context` is the window manager's, moves a program's context to
/// another pane, and the program's own connection follows it there:
/// what it creates next lands beside it. A shell left behind hears the
/// move in `list_contexts`' `moved_out`.
pub fn moveContextFollowsTheProgramsConnectionTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();
    var shell = try helpers.attachedConnection(&session, 6);
    var prog = try helpers.attachedConnection(&session, 8);
    var wm = try helpers.managerConnection(&session, 7);

    const made = try prog.handle(alloc,
        \\{"jsonrpc":"2.0","id":1,"method":"create_context","params":{"scrollback_rows":0}}
    );
    defer if (made.response) |r| alloc.free(r);
    defer if (made.broadcast) |b| alloc.free(b.body);
    const ctx = session.paneStack(glyphwire.root_pane_handle).?[1];
    const target = try session.createPane(7, 0);

    try testz.expectError(prog.handle(alloc,
        \\{"jsonrpc":"2.0","method":"move_context","params":{"context":1,"pane":1}}
    ), error.NotWindowManager);

    var buf: [128]u8 = undefined;
    const base_msg = try std.fmt.bufPrint(&buf, "{{\"jsonrpc\":\"2.0\",\"method\":\"move_context\",\"params\":{{\"context\":{d},\"pane\":{d}}}}}", .{ target.context, glyphwire.root_pane_handle });
    try testz.expectError(wm.handle(alloc, base_msg), error.BaseContextImmovable);

    const msg = try std.fmt.bufPrint(&buf, "{{\"jsonrpc\":\"2.0\",\"method\":\"move_context\",\"params\":{{\"context\":{d},\"pane\":{d}}}}}", .{ ctx, target.pane });
    const moved = try wm.handle(alloc, msg);
    defer if (moved.broadcast) |b| alloc.free(b.body);
    try testz.expectTrue(moved.panes_changed);
    try testz.expectEqual(session.panePtr(target.pane).?.top(), ctx);

    // The shell left behind sees the program moved out, not destroyed.
    const listed = try shell.handle(alloc,
        \\{"jsonrpc":"2.0","id":2,"method":"list_contexts"}
    );
    defer if (listed.response) |r| alloc.free(r);
    var want: [64]u8 = undefined;
    try testz.expectTrue(std.mem.indexOf(u8, listed.response.?, try std.fmt.bufPrint(&want, "\"moved_out\":[{d}]", .{ctx})) != null);

    // The program's next context goes into the pane it was moved to.
    const again = try prog.handle(alloc,
        \\{"jsonrpc":"2.0","id":3,"method":"create_context","params":{"scrollback_rows":0}}
    );
    defer if (again.response) |r| alloc.free(r);
    defer if (again.broadcast) |b| alloc.free(b.body);
    try testz.expectEqual(session.paneStack(target.pane).?.len, 3);
}

/// `list_contexts` names the process behind each context, but only to a
/// connection from the machine that process runs on: a remote program's
/// id would name some unrelated process here, and the reverse.
pub fn listContextsGivesThePidToTheSameMachineOnlyTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();
    var shell = try helpers.attachedConnection(&session, 6);
    var remote_shell = try helpers.attachedConnection(&session, 7);
    remote_shell.origin = .{ .remote = 3 };
    var other_session = try helpers.attachedConnection(&session, 8);
    other_session.origin = .{ .remote = 4 };
    var prog = try helpers.attachedConnection(&session, 9);
    prog.client_pid = 1234;
    var remote_prog = try helpers.attachedConnection(&session, 10);
    remote_prog.origin = .{ .remote = 3 };
    remote_prog.client_pid = 77;

    for ([_]*dispatch.Dispatcher{ &prog, &remote_prog }) |d| {
        dispatch_helpers.freeResult(alloc, try d.handle(alloc,
            \\{"jsonrpc":"2.0","id":1,"method":"create_context","params":{"scrollback_rows":0}}
        ));
    }

    // Top first: the remote program's, the local one's, the pane's base.
    const cases = [_]struct { d: *dispatch.Dispatcher, want: [3]?i32 }{
        .{ .d = &shell, .want = .{ null, 1234, null } },
        .{ .d = &remote_shell, .want = .{ 77, null, null } },
        .{ .d = &other_session, .want = .{ null, null, null } },
    };
    for (cases) |c| {
        const listed = try dispatch_helpers.listContexts(c.d, alloc);
        defer listed.deinit();
        const entries = listed.value.result.contexts;
        try testz.expectEqual(entries.len, 3);
        for (entries, c.want) |e, want| try testz.expectTrue(std.meta.eql(e.pid, want));
    }
}

/// A pane-tree edit inside a `batch` still tells the caller to re-lay-out
/// (gmux's rotate sends all its slot swaps as one); without it, the
/// programs in the moved panes never got their `resize`.
pub fn batchedPaneEditReportsPanesChangedTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();
    var d = try helpers.attachedConnection(&session, 7);

    const role = try d.handle(alloc,
        \\{"jsonrpc":"2.0","id":1,"method":"request_role","params":{"role":"window_manager"}}
    );
    defer if (role.response) |r| alloc.free(r);

    const quiet = try d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"batch","params":{"messages":[]}}
    );
    try testz.expectTrue(!quiet.panes_changed);

    const notified = try d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"batch","params":{"messages":[
        \\  {"jsonrpc":"2.0","method":"set_root_split","params":{"scope":"window","split":null}}
        \\]}}
    );
    try testz.expectTrue(notified.panes_changed);

    const requested = try d.handle(alloc,
        \\{"jsonrpc":"2.0","id":2,"method":"batch","params":{"messages":[
        \\  {"jsonrpc":"2.0","method":"set_root_split","params":{"scope":"window","split":null}}
        \\]}}
    );
    defer if (requested.response) |r| alloc.free(r);
    try testz.expectTrue(requested.panes_changed);
}

pub fn requestRoleIsRefusedWhenAnotherConnectionHoldsItTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    var first = try helpers.attachedConnection(&session, 1);
    var second = try helpers.attachedConnection(&session, 2);

    const a = try first.handle(alloc,
        \\{"jsonrpc":"2.0","id":1,"method":"request_role","params":{"role":"window_manager"}}
    );
    defer if (a.response) |r| alloc.free(r);
    try testz.expectTrue(std.mem.indexOf(u8, a.response.?, "\"granted\":true") != null);

    // Answered, not thrown -- a second multiplexer gets to say so cleanly.
    const b = try second.handle(alloc,
        \\{"jsonrpc":"2.0","id":1,"method":"request_role","params":{"role":"window_manager"}}
    );
    defer if (b.response) |r| alloc.free(r);
    try testz.expectTrue(std.mem.indexOf(u8, b.response.?, "\"granted\":false") != null);
}

pub fn subscribeWithAContextBindsTheConnectionAtomicallyTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    const made = try session.createPane(1, 0);

    // What a program spawned into a pane's listener sends: its context and
    // token ride inside `subscribe`, so there is no window in which it is
    // subscribed but still bound somewhere else.
    var d = dispatch.Dispatcher.initForConnection(&session, 9, null, null);
    try testz.expectEqual(d.active_pane, glyphwire.root_pane_handle);

    const token = session.contextToken(made.context).?;
    const msg = try std.fmt.allocPrint(alloc,
        \\{{"jsonrpc":"2.0","id":1,"method":"subscribe","params":{{"events":["key"],"context":{d},"token":"{s}"}}}}
    , .{ made.context, &token });
    defer alloc.free(msg);
    const resp = try d.handle(alloc, msg);
    defer if (resp.response) |r| alloc.free(r);

    try testz.expectEqual(d.active_pane, made.pane);
    try testz.expectEqual(d.active_ctx, made.context);
    try testz.expectEqual(d.ctx, session.contextPtr(made.context).?);
    try testz.expectTrue(d.subscriptions.has(.key));
}

pub fn subscribeWithAnUnknownPaneStillSubscribesTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();
    // Binding by pane is the window manager's.
    var d = try helpers.managerConnection(&session, 9);

    // The pane was destroyed between the spawn and the connect. Leaving the
    // connection where it is beats refusing to subscribe at all.
    const resp = try d.handle(alloc,
        \\{"jsonrpc":"2.0","id":1,"method":"subscribe","params":{"events":["key"],"pane":99}}
    );
    defer if (resp.response) |r| alloc.free(r);
    try testz.expectTrue(d.subscriptions.has(.key));
    try testz.expectEqual(d.active_pane, glyphwire.root_pane_handle);
}

pub fn attachPaneIsTheWindowManagersTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();
    const made = try session.createPane(1, 0);

    // Naming a pane is no proof of having been started in it.
    var program = try helpers.attachedConnection(&session, 9);
    try testz.expectError(program.handle(alloc,
        \\{"jsonrpc":"2.0","method":"attach_pane","params":{"pane":1}}
    ), dispatch.DispatchError.NotWindowManager);
    try testz.expectEqual(program.active_pane, glyphwire.root_pane_handle);

    // The manager may, and lands on what is on screen there.
    var manager = try helpers.managerConnection(&session, 4);
    _ = try manager.handle(alloc,
        \\{"jsonrpc":"2.0","method":"attach_pane","params":{"pane":1}}
    );
    try testz.expectEqual(manager.active_pane, made.pane);
    try testz.expectEqual(manager.active_ctx, made.context);
}

pub fn createContextLandsInTheConnectionsOwnPaneTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    const made = try session.createPane(1, 0);
    var d = dispatch.Dispatcher.initForConnection(&session, 9, null, null);
    const attach = try attachContextMsg(alloc, made.context, &session.contextToken(made.context).?);
    defer alloc.free(attach);
    _ = try d.handle(alloc, attach);

    // A full-screen program in that pane opens its own context. It must
    // cover the pane, not the window.
    const created = try d.handle(alloc,
        \\{"jsonrpc":"2.0","id":1,"method":"create_context","params":{"scrollback_rows":0}}
    );
    defer if (created.response) |r| alloc.free(r);
    defer if (created.broadcast) |b| alloc.free(b.body);

    const ctx = session.contextPtr(d.active_ctx).?;
    try testz.expectEqual(ctx.pane, made.pane);
    try testz.expectEqual(session.panePtr(made.pane).?.top(), d.active_ctx);
    // The root pane, and focus, are untouched.
    try testz.expectEqual(session.rootPane().top(), glyphwire.root_context_handle);
    try testz.expectEqual(session.focusedContextHandle(), glyphwire.root_context_handle);
}

pub fn setWindowPrefixRequiresTheRoleAndRegistersTheChordTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();
    var d = try helpers.attachedConnection(&session, 4);

    try testz.expectError(d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"set_window_prefix","params":{"key":"b"}}
    ), error.NotWindowManager);

    try testz.expectTrue(session.claimManager(4, 0) != null);
    _ = try d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"set_window_prefix","params":{"key":"a","ctrl":true}}
    );
    try testz.expectTrue(session.window_prefix != null);
    try testz.expectEqual(session.window_prefix.?.key, .a);
    try testz.expectTrue(session.window_prefix.?.ctrl);

    // Clearing it re-arms nothing.
    session.prefix_armed = true;
    _ = try d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"set_window_prefix","params":{"key":null}}
    );
    try testz.expectTrue(session.window_prefix == null);
    try testz.expectTrue(!session.prefix_armed);
}

const KeyNotif = struct {
    method: []const u8,
    params: struct { key: []const u8, mods: glyphwire.Mods = .{} },
};

/// `send_window_prefix` hands the chord the session holds to the focused
/// pane as a whole keystroke, with the chord's own modifiers, and leaves
/// the real keyboard's state alone.
pub fn sendWindowPrefixDeliversTheChordAsAKeystrokeTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();
    var d = try helpers.attachedConnection(&session, 4);
    const send =
        \\{"jsonrpc":"2.0","method":"send_window_prefix"}
    ;

    try testz.expectError(d.handle(alloc, send), error.NotWindowManager);
    try testz.expectTrue(session.claimManager(4, 0) != null);

    // Nothing registered: nothing to send.
    const none = try d.handle(alloc, send);
    try testz.expectTrue(none.broadcast == null);
    try testz.expectTrue(none.broadcast_after == null);

    _ = try d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"set_window_prefix","params":{"key":"b","ctrl":true}}
    );
    const res = try d.handle(alloc, send);
    const down = res.broadcast.?;
    defer alloc.free(down.body);
    const up = res.broadcast_after.?;
    defer alloc.free(up.body);
    try testz.expectEqual(down.event, .key);
    try testz.expectEqual(up.event, .key);

    const pd = try glyphwire.msgpack.decode(KeyNotif, alloc, down.body, .{});
    defer pd.deinit();
    try testz.expectEqualStr(pd.value.method, "key_down");
    try testz.expectEqualStr(pd.value.params.key, "b");
    try testz.expectTrue(pd.value.params.mods.ctrl);
    try testz.expectFalse(pd.value.params.mods.alt);
    const pu = try glyphwire.msgpack.decode(KeyNotif, alloc, up.body, .{});
    defer pu.deinit();
    try testz.expectEqualStr(pu.value.method, "key_up");
    try testz.expectEqualStr(pu.value.params.key, "b");

    // Synthetic: the prefix stays disarmed and nothing is held down.
    try testz.expectFalse(session.prefix_armed);
    try testz.expectFalse(session.mods.ctrl);
    try testz.expectTrue(session.swallowed_key == null);
}

pub fn spawnInPaneWithoutASpawnerIsUnsupportedTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();
    var d = try helpers.attachedConnection(&session, 4);
    try testz.expectTrue(session.claimManager(4, 0) != null);
    _ = try session.createPane(4, 0);

    // The headless server has no window to put a program in and no
    // business forking one.
    try testz.expectError(d.handle(alloc,
        \\{"jsonrpc":"2.0","id":1,"method":"spawn_in_pane","params":{"pane":1,"argv":["true"]}}
    ), error.SpawnUnsupported);
}

/// A `PaneSpawner` that forks nothing and records where it was asked to
/// start the child.
const FakeSpawner = struct {
    calls: usize = 0,
    path: [64]u8 = undefined,
    path_len: ?usize = null,
    from: ?glyphwire.PaneHandle = null,

    fn spawner(self: *FakeSpawner) dispatch.PaneSpawner {
        return .{ .ctx = self, .spawn_fn = spawnFn, .kill_fn = killFn };
    }

    fn spawnFn(
        ctx: ?*anyopaque,
        _: glyphwire.PaneHandle,
        _: glyphwire.ContextHandle,
        _: []const []const u8,
        _: usize,
        _: usize,
        cwd: dispatch.SpawnCwd,
    ) anyerror!i32 {
        const self: *FakeSpawner = @ptrCast(@alignCast(ctx.?));
        self.calls += 1;
        self.path_len = null;
        if (cwd.path) |p| {
            const n = @min(p.len, self.path.len);
            @memcpy(self.path[0..n], p[0..n]);
            self.path_len = n;
        }
        self.from = cwd.from;
        return 1234;
    }

    fn killFn(_: ?*anyopaque, _: glyphwire.PaneHandle) void {}
};

/// `spawn_in_pane`'s `cwd` and `cwd_from` reach the spawner as given,
/// and a request with neither leaves the directory to the host.
pub fn spawnInPanePassesTheStartDirectoryTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    var fake: FakeSpawner = .{};
    const sp = fake.spawner();
    var d = try helpers.attachedConnection(&session, 4);
    d.spawner = &sp;
    try testz.expectTrue(session.claimManager(4, 0) != null);
    _ = try session.createPane(4, 0);
    _ = try session.createPane(4, 0);

    const plain = try d.handle(alloc,
        \\{"jsonrpc":"2.0","id":1,"method":"spawn_in_pane","params":{"pane":1,"argv":["true"]}}
    );
    if (plain.response) |r| alloc.free(r);
    try testz.expectEqual(fake.calls, 1);
    try testz.expectTrue(fake.path_len == null);
    try testz.expectTrue(fake.from == null);

    const placed = try d.handle(alloc,
        \\{"jsonrpc":"2.0","id":2,"method":"spawn_in_pane","params":{"pane":2,"argv":["true"],"cwd":"/srv/work","cwd_from":1}}
    );
    if (placed.response) |r| alloc.free(r);
    try testz.expectEqual(fake.calls, 2);
    try testz.expectEqualStr(fake.path[0..fake.path_len.?], "/srv/work");
    try testz.expectEqual(@intFromEnum(fake.from.?), 1);
}

// ── Context access ──────────────────────────────────────────────────────

pub fn aFreshConnectionMayNotTouchAnythingTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();
    var d = dispatch.Dispatcher.initForConnection(&session, 7, null, null);
    try testz.expectFalse(d.attached());

    // Neither draw on nor read the context that happens to be on screen.
    try testz.expectError(d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"write_text","params":{"text":"hi"}}
    ), dispatch.DispatchError.ContextAccessDenied);
    try testz.expectError(d.handle(alloc,
        \\{"jsonrpc":"2.0","id":1,"method":"get_cells","params":{}}
    ), dispatch.DispatchError.ContextAccessDenied);
    try testz.expectEqual(root.root.revision, 0);

    // What touches no context still works.
    const v = try d.handle(alloc,
        \\{"jsonrpc":"2.0","id":2,"method":"get_version","params":{}}
    );
    defer if (v.response) |r| alloc.free(r);
    try testz.expectTrue(v.response != null);
}

pub fn attachContextNeedsTheRightTokenTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();
    var d = dispatch.Dispatcher.initForConnection(&session, 7, null, null);

    const wrong = try attachContextMsg(alloc, @enumFromInt(0), "00000000000000000000000000000000");
    defer alloc.free(wrong);
    try testz.expectError(d.handle(alloc, wrong), dispatch.DispatchError.ContextAccessDenied);
    try testz.expectFalse(d.attached());

    const right = try attachContextMsg(alloc, @enumFromInt(0), &root.token);
    defer alloc.free(right);
    _ = try d.handle(alloc, right);
    try testz.expectTrue(d.attached());
    _ = try d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"write_text","params":{"text":"hi"}}
    );
    try testz.expectTrue(root.root.revision > 0);
}

pub fn createContextHandsBackATokenAnotherConnectionCanUseTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    // A connection with no access at all may still make a context of its
    // own, and is attached to it.
    var maker = dispatch.Dispatcher.initForConnection(&session, 1, null, null);
    const created = try maker.handle(alloc,
        \\{"jsonrpc":"2.0","id":1,"method":"create_context","params":{}}
    );
    defer if (created.response) |r| alloc.free(r);
    defer if (created.broadcast) |b| alloc.free(b.body);
    try testz.expectTrue(maker.attached());

    const Resp = struct { result: glyphwire.protocol.CreateContextResult };
    const parsed = try std.json.parseFromSlice(Resp, alloc, created.response.?, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const made = parsed.value.result;
    try testz.expectEqual(made.token.len, @sizeOf(glyphwire.AccessToken));
    try testz.expectEqualStr(made.token, &session.contextToken(made.context).?);

    // Its listener joins with that token.
    var listener = dispatch.Dispatcher.initForConnection(&session, 2, null, null);
    const join = try attachContextMsg(alloc, made.context, made.token);
    defer alloc.free(join);
    _ = try listener.handle(alloc, join);
    try testz.expectEqual(listener.active_ctx, made.context);
    try testz.expectTrue(listener.attached());

    // Access is not ownership: the listener still may not destroy it.
    try testz.expectError(listener.handle(alloc,
        \\{"jsonrpc":"2.0","method":"destroy_context","params":{"context":1}}
    ), dispatch.DispatchError.ContextPermissionDenied);
}

/// `attach_context` without a token: a program zoe opens belongs in zoe's
/// pane, wherever the focus is, but may not draw on zoe's screen.
pub fn attachingWithoutATokenOnlyPlacesTheConnectionTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();
    const other = try session.createPane(1, 0);
    const msg = try std.fmt.allocPrint(alloc,
        \\{{"jsonrpc":"2.0","method":"attach_context","params":{{"context":{d}}}}}
    , .{other.context});
    defer alloc.free(msg);

    var d = dispatch.Dispatcher.initForConnection(&session, 7, null, null);
    try testz.expectEqual(d.active_pane, glyphwire.root_pane_handle);
    _ = try d.handle(alloc, msg);
    try testz.expectFalse(d.attached());
    try testz.expectError(d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"write_text","params":{"text":"hi"}}
    ), dispatch.DispatchError.ContextAccessDenied);
    try testz.expectError(d.handle(alloc,
        \\{"jsonrpc":"2.0","id":1,"method":"get_cells","params":{}}
    ), dispatch.DispatchError.ContextAccessDenied);
    try testz.expectEqual(session.contextPtr(other.context).?.root.revision, 0);

    // Its own screen opens there, and is its to draw on.
    dispatch_helpers.freeResult(alloc, try d.handle(alloc,
        \\{"jsonrpc":"2.0","id":2,"method":"create_context","params":{}}
    ));
    try testz.expectTrue(d.attached());
    try testz.expectEqual(d.ctx.pane, other.pane);

    // A `subscribe` places its connection the same way.
    const sub = try std.fmt.allocPrint(alloc,
        \\{{"jsonrpc":"2.0","id":3,"method":"subscribe","params":{{"events":["key"],"context":{d}}}}}
    , .{other.context});
    defer alloc.free(sub);
    var listener = dispatch.Dispatcher.initForConnection(&session, 8, null, null);
    dispatch_helpers.freeResult(alloc, try listener.handle(alloc, sub));
    try testz.expectTrue(listener.subscriptions.has(.key));
    try testz.expectFalse(listener.attached());
}

/// A remote program can be placed only by what its own session made, known
/// process id or not.
pub fn aRemoteConnectionIsPlacedOnlyByItsOwnSessionTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();
    var maker = try helpers.attachedConnection(&session, 6);
    maker.origin = .{ .remote = 3 };
    dispatch_helpers.freeResult(alloc, try maker.handle(alloc,
        \\{"jsonrpc":"2.0","id":1,"method":"create_context","params":{}}
    ));
    const msg = try std.fmt.allocPrint(alloc,
        \\{{"jsonrpc":"2.0","method":"attach_context","params":{{"context":{d}}}}}
    , .{maker.active_ctx});
    defer alloc.free(msg);

    var same = dispatch.Dispatcher.initForConnection(&session, 7, null, null);
    same.origin = .{ .remote = 3 };
    _ = try same.handle(alloc, msg);
    try testz.expectEqual(same.active_ctx, maker.active_ctx);
    try testz.expectFalse(same.attached());

    var stranger = dispatch.Dispatcher.initForConnection(&session, 8, null, null);
    stranger.origin = .{ .remote = 4 };
    try testz.expectError(stranger.handle(alloc, msg), dispatch.DispatchError.ContextAccessDenied);
    // Nor by one the host made.
    try testz.expectError(same.handle(alloc,
        \\{"jsonrpc":"2.0","method":"attach_context","params":{"context":0}}
    ), dispatch.DispatchError.ContextAccessDenied);
}

pub fn subscribeWithAWrongTokenIsRefusedTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();
    var d = dispatch.Dispatcher.initForConnection(&session, 7, null, null);

    try testz.expectError(d.handle(alloc,
        \\{"jsonrpc":"2.0","id":1,"method":"subscribe","params":{"events":["key"],"context":0,"token":"nope"}}
    ), dispatch.DispatchError.ContextAccessDenied);
    // Refused before it armed anything.
    try testz.expectFalse(d.subscriptions.has(.key));
}

pub fn synthesizedInputNeedsTheWindowManagerRoleTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();
    var d = try helpers.attachedConnection(&session, 7);

    // Attached is not enough: typing into whatever has focus is the
    // window manager's business.
    try testz.expectError(d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"report_key","params":{"key":"a","pressed":true}}
    ), dispatch.DispatchError.NotWindowManager);
    try testz.expectError(d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"report_text","params":{"text":"rm -rf ~\n"}}
    ), dispatch.DispatchError.NotWindowManager);

    // The in-process host is the window, and needs no role.
    var host = dispatch.Dispatcher.init(&root);
    const r = try host.handle(alloc,
        \\{"jsonrpc":"2.0","method":"report_key","params":{"key":"a","pressed":true}}
    );
    if (r.broadcast) |b| alloc.free(b.body);
}

pub fn adoptContextNeedsAccessFirstTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();
    const other = try session.createContext(glyphwire.root_pane_handle, null, null, 0);
    try session.addContextOwner(other, 1);

    var d = dispatch.Dispatcher.initForConnection(&session, 7, null, null);
    try session.addContextMember(glyphwire.root_context_handle, 7);
    try testz.expectError(d.handle(alloc,
        \\{"jsonrpc":"2.0","method":"adopt_context","params":{"context":1}}
    ), dispatch.DispatchError.ContextAccessDenied);
    try testz.expectFalse(session.contextHasOwner(other, 7));
}

pub fn activateContextRaisesOnlyWithinTheCallersPaneTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    // The shell, on its pane's base context, and a job's context over it
    // that the shell has no access to: `fg` may still raise it.
    var shell = dispatch.Dispatcher.initForConnection(&session, 7, null, null);
    try session.addContextMember(glyphwire.root_context_handle, 7);
    const job = try session.createContext(glyphwire.root_pane_handle, null, null, 0);
    try session.activateContext(glyphwire.root_context_handle);
    const raised = try shell.handle(alloc,
        \\{"jsonrpc":"2.0","method":"activate_context","params":{"context":1}}
    );
    if (raised.broadcast) |b| alloc.free(b.body);
    try testz.expectEqual(session.rootPane().top(), job);

    // Another pane's is not the shell's to rearrange.
    const made = try session.createPane(1, 0);
    const msg = try std.fmt.allocPrint(alloc,
        \\{{"jsonrpc":"2.0","method":"activate_context","params":{{"context":{d}}}}}
    , .{made.context});
    defer alloc.free(msg);
    try testz.expectError(shell.handle(alloc, msg), dispatch.DispatchError.ContextAccessDenied);
}

pub fn accessGoesWithTheConnectionTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    try session.grantContext(glyphwire.root_context_handle, 7, &root.token);
    try testz.expectTrue(session.mayAccess(glyphwire.root_context_handle, 7));
    try testz.expectError(session.grantContext(glyphwire.root_context_handle, 8, "x"), error.ContextAccessDenied);

    var culled_contexts: std.ArrayList(glyphwire.ContextHandle) = .empty;
    defer culled_contexts.deinit(alloc);
    var culled_panes: std.ArrayList(glyphwire.PaneHandle) = .empty;
    defer culled_panes.deinit(alloc);
    try session.reapConnection(7, &culled_contexts, &culled_panes);
    try testz.expectFalse(session.mayAccess(glyphwire.root_context_handle, 7));
}

pub fn everyContextGetsItsOwnTokenTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();
    const a = try session.createContext(glyphwire.root_pane_handle, null, null, 0);
    const ta = session.contextToken(a).?;
    try testz.expectFalse(std.mem.eql(u8, &ta, &root.token));
    for (ta) |ch| try testz.expectTrue(std.ascii.isHex(ch));
    // A token is only good for its own context.
    try testz.expectError(session.grantContext(glyphwire.root_context_handle, 7, &ta), error.ContextAccessDenied);
}

pub fn failedRequestsMapToJsonRpcCodesTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    _ = alloc;
    try testz.expectEqual(dispatch.errorCode(error.UnknownMethod), -32601);
    try testz.expectEqual(dispatch.errorCode(error.NotARequest), -32600);
    try testz.expectEqual(dispatch.errorCode(error.OutOfMemory), -32603);
    try testz.expectEqual(dispatch.errorCode(error.ContextAccessDenied), -32000);
    try testz.expectEqual(dispatch.errorCode(error.UnknownLayer), -32000);
    try testz.expectEqual(dispatch.errorCode(error.MissingField), -32602);
}

/// `write_text`'s `line_join` reaches the cells: the selection copies the
/// two rows as one line.
pub fn writeTextLineJoinJoinsCopiedRowsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 80, 24, 0);
    defer ctx.deinit();
    var d = dispatch.Dispatcher.init(&ctx);
    const panel = try ctx.createLayer(20, 4, 0);

    try notifyThrough(alloc, &d,
        \\{"jsonrpc":"2.0","method":"write_text","params":{"layer":1,"row":0,"col":0,"spans":[{"text":"soft"},{"text":" wrap"}],"line_join":"space"}}
    );
    try notifyThrough(alloc, &d,
        \\{"jsonrpc":"2.0","method":"write_text","params":{"layer":1,"row":1,"col":0,"text":"here"}}
    );
    const layer = ctx.layerPtr(panel).?;
    layer.sel.set(.{ .above = 0, .col = 0 }, .{ .above = -1, .col = 19 });
    const text = (try layer.sel.text(alloc)).?;
    defer alloc.free(text);
    try testz.expectEqualStr("soft wrap here", text);
}

/// An unknown `line_join` name is a parse error, like `underline`'s.
pub fn writeTextRejectsUnknownLineJoinTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 12, 2, 0);
    defer ctx.deinit();
    var d = dispatch.Dispatcher.init(&ctx);

    const msg =
        \\{"jsonrpc":"2.0","method":"write_text","params":{"text":"hi","line_join":"tab"}}
    ;
    try testz.expectError(d.handle(alloc, msg), dispatch.DispatchError.InvalidLineJoin);
}

/// `wrap` is VT autowrap's own mark, not a `write_text` name.
pub fn writeTextRejectsWrapLineJoinTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 12, 2, 0);
    defer ctx.deinit();
    var d = dispatch.Dispatcher.init(&ctx);

    const msg =
        \\{"jsonrpc":"2.0","method":"write_text","params":{"text":"hi","line_join":"wrap"}}
    ;
    try testz.expectError(d.handle(alloc, msg), dispatch.DispatchError.InvalidLineJoin);
}

/// `reflow` round-trips `enabled` and the floor row; a set without `row`
/// clears the floor.
pub fn reflowPropertyRoundTripsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 20, 6, 0);
    defer ctx.deinit();
    var d = dispatch.Dispatcher.init(&ctx);
    try testz.expectFalse(ctx.root.reflow);

    try notifyThrough(alloc, &d,
        \\{"jsonrpc":"2.0","method":"set_property","params":{"property":"reflow","enabled":true,"row":4}}
    );
    try testz.expectTrue(ctx.root.reflow);
    try testz.expectEqual(ctx.root.reflow_floor.?, 4);

    const get_msg =
        \\{"jsonrpc":"2.0","id":9,"method":"get_property","params":{"property":"reflow"}}
    ;
    const Response = struct { id: i64, result: struct { enabled: bool, row: ?usize = null } };
    {
        const get_decoded = try roundTripThroughWire(alloc, get_msg);
        defer alloc.free(get_decoded);
        const body = (try d.handle(alloc, get_decoded)).response.?;
        defer alloc.free(body);
        const parsed = try std.json.parseFromSlice(Response, alloc, body, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        try testz.expectTrue(parsed.value.result.enabled);
        try testz.expectEqual(parsed.value.result.row.?, 4);
    }

    try notifyThrough(alloc, &d,
        \\{"jsonrpc":"2.0","method":"set_property","params":{"property":"reflow","enabled":true}}
    );
    try testz.expectEqual(ctx.root.reflow_floor, null);
    {
        const get_decoded = try roundTripThroughWire(alloc, get_msg);
        defer alloc.free(get_decoded);
        const body = (try d.handle(alloc, get_decoded)).response.?;
        defer alloc.free(body);
        const parsed = try std.json.parseFromSlice(Response, alloc, body, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        try testz.expectEqual(parsed.value.result.row, null);
    }
}

/// `write_text`'s `strikethrough` reaches the cells, and a span inherits
/// the message's unless it says otherwise.
pub fn writeTextStrikethroughPerSpanTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 20, 2, 0);
    defer ctx.deinit();
    var d = dispatch.Dispatcher.init(&ctx);

    try notifyThrough(alloc, &d,
        \\{"jsonrpc":"2.0","method":"write_text","params":{"row":0,"col":0,"strikethrough":true,"spans":[{"text":"a"},{"text":"b","strikethrough":false}]}}
    );
    const layer = ctx.layerPtr(glyphwire.root_layer_handle).?;
    try testz.expectTrue(layer.cell(0, 0).style.strike);
    try testz.expectFalse(layer.cell(0, 1).style.strike);
}

/// Creates a borderless, unruled table at (0, 0) -- header on row 0,
/// body from row 1 -- with `columns` (a JSON array) and sends it `rows`
/// (a JSON array of arrays). Returns its handle.
fn tableWithRows(alloc: std.mem.Allocator, d: *dispatch.Dispatcher, ctx: *glyphwire.Context, columns: []const u8, rows: []const u8) !glyphwire.TableHandle {
    const create = try std.fmt.allocPrint(alloc,
        \\{{"jsonrpc":"2.0","id":1,"method":"create_table","params":{{"row":0,"col":0,"columns":{s},"style":{{"borders":false,"header_separator":false}}}}}}
    , .{columns});
    defer alloc.free(create);
    freeResult(alloc, try d.handle(alloc, create));
    const handle = ctx.root.tables.handles()[ctx.root.tables.handles().len - 1];
    const set_rows = try std.fmt.allocPrint(alloc,
        \\{{"jsonrpc":"2.0","method":"table_set_rows","params":{{"table":{d},"rows":{s}}}}}
    , .{ handle, rows });
    defer alloc.free(set_rows);
    try notifyThrough(alloc, d, set_rows);
    return handle;
}

/// A `spans` cell joins its texts into `display` (and so its default sort
/// key), and each glyph takes its own span's colour and line, the cell's
/// `fg` filling in where a span has none. The alignment padding takes the
/// cell's plain ink; a "…" takes the last glyph's, so a cut-off struck
/// run stays struck to the column's edge.
pub fn tableCellSpansStyleTheirOwnTextTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 20, 4, 0);
    defer ctx.deinit();
    var d = dispatch.Dispatcher.init(&ctx);

    // A = cols 0..3, gap 4, B = cols 5..8.
    const handle = try tableWithRows(alloc, &d, &ctx,
        \\[{"name":"A","width":4},{"name":"B","width":4}]
    ,
        \\[[{"fg":{"r":10,"g":10,"b":10},"spans":[{"text":"ab","strikethrough":true,"fg":{"r":250,"g":0,"b":0}},{"text":"c"}]},
        \\  {"spans":[{"text":"x"},{"text":"yzwv","strikethrough":true}]}]]
    );
    const table = ctx.root.tables.getPtr(handle).?;
    try testz.expectEqualStr("abc", table.rows[0].cells[0].display);
    try testz.expectEqualStr("abc", table.rows[0].cells[0].sort_key.text);

    const layer = ctx.layerPtr(glyphwire.root_layer_handle).?;
    try testz.expectTrue(layer.cell(1, 0).style.strike);
    try testz.expectTrue(layer.cell(1, 1).style.strike);
    try testz.expectEqual(layer.cell(1, 1).style.fg.r, 250);
    try testz.expectFalse(layer.cell(1, 2).style.strike);
    try testz.expectEqual(layer.cell(1, 2).style.fg.r, 10);
    try testz.expectEqualStr(" ", layer.cell(1, 3).grapheme());
    try testz.expectFalse(layer.cell(1, 3).style.strike);

    // "xyzwv" is cut to "xyz…".
    try testz.expectFalse(layer.cell(1, 5).style.strike);
    try testz.expectTrue(layer.cell(1, 6).style.strike);
    try testz.expectEqualStr("\u{2026}", layer.cell(1, 8).grapheme());
    try testz.expectTrue(layer.cell(1, 8).style.strike);
}

/// A wrapped `spans` cell keeps each span's style on whichever line its
/// text lands, and a span's `metadata_id` tags only its own glyphs.
pub fn tableCellSpansSurviveWrapAndCarryTheirOwnMetadataTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 20, 6, 0);
    defer ctx.deinit();
    var d = dispatch.Dispatcher.init(&ctx);

    freeResult(alloc, try d.handle(alloc,
        \\{"jsonrpc":"2.0","id":1,"method":"create_metadata","params":{"json":"{}"}}
    ));
    _ = try tableWithRows(alloc, &d, &ctx,
        \\[{"name":"A","width":3,"overflow":"wrap"}]
    ,
        \\[[{"spans":[{"text":"aa "},{"text":"bb","strikethrough":true,"metadata_id":1}]}]]
    );
    const layer = ctx.layerPtr(glyphwire.root_layer_handle).?;
    try testz.expectEqualStr("a", layer.cell(1, 0).grapheme());
    try testz.expectFalse(layer.cell(1, 0).style.strike);
    try testz.expectTrue(layer.cell(1, 0).metadata_id == null);
    try testz.expectEqualStr("b", layer.cell(2, 0).grapheme());
    try testz.expectTrue(layer.cell(2, 1).style.strike);
    try testz.expectEqual(@intFromEnum(layer.cell(2, 1).metadata_id.?), 1);
    // The padding after "bb" is the cell's: no line, no link.
    try testz.expectFalse(layer.cell(2, 2).style.strike);
    try testz.expectTrue(layer.cell(2, 2).metadata_id == null);
}

/// Re-sorting repaints each row's cells in place, so a struck cell's line
/// moves with its row instead of staying on the screen line it was drawn
/// on.
pub fn tableResortMovesStrikethroughWithItsRowTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 20, 4, 0);
    defer ctx.deinit();
    var d = dispatch.Dispatcher.init(&ctx);

    const handle = try tableWithRows(alloc, &d, &ctx,
        \\[{"name":"A","width":3,"sortable":true}]
    ,
        \\[[{"spans":[{"text":"b","strikethrough":true}]}],[{"display":"a"}]]
    );
    const layer = ctx.layerPtr(glyphwire.root_layer_handle).?;
    try testz.expectTrue(layer.cell(1, 0).style.strike);
    try testz.expectFalse(layer.cell(2, 0).style.strike);

    const sort = try std.fmt.allocPrint(alloc,
        \\{{"jsonrpc":"2.0","method":"table_set_sort","params":{{"table":{d},"column":0,"direction":"ascending"}}}}
    , .{handle});
    defer alloc.free(sort);
    try notifyThrough(alloc, &d, sort);
    try testz.expectEqualStr("a", layer.cell(1, 0).grapheme());
    try testz.expectFalse(layer.cell(1, 0).style.strike);
    try testz.expectTrue(layer.cell(2, 0).style.strike);
}

/// A cell sends exactly one of `display` and `spans`.
pub fn tableCellNeedsExactlyOneOfDisplayAndSpansTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 20, 4, 0);
    defer ctx.deinit();
    var d = dispatch.Dispatcher.init(&ctx);

    freeResult(alloc, try d.handle(alloc,
        \\{"jsonrpc":"2.0","id":1,"method":"create_table","params":{"row":0,"col":0,"columns":[{"name":"A","width":3}]}}
    ));
    const handle = ctx.root.tables.handles()[0];
    for ([_][]const u8{
        \\{"display":"a","spans":[{"text":"a"}]}
        ,
        \\{"fg":{"r":1,"g":1,"b":1}}
    }) |cell| {
        const msg = try std.fmt.allocPrint(alloc,
            \\{{"jsonrpc":"2.0","method":"table_set_rows","params":{{"table":{d},"rows":[[{s}]]}}}}
        , .{ handle, cell });
        defer alloc.free(msg);
        try testz.expectError(d.handle(alloc, msg), dispatch.DispatchError.InvalidSpans);
    }
}

/// `create_context` with `behind` goes under the context on screen in
/// the pane, which stays on screen, and `default_scrollback` takes the
/// root context's scrollback size: what a program turned away from a
/// terminal job's context asks for (`Client.leaveTerminal`).
pub fn createContextBehindLeavesThePaneShowingWhatItWasTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 500);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();
    var d = try helpers.attachedConnection(&session, 7);

    const result = try d.handle(alloc,
        \\{"jsonrpc":"2.0","id":1,"method":"create_context","params":{"default_scrollback":true,"behind":true}}
    );
    defer if (result.response) |r| alloc.free(r);
    defer if (result.broadcast) |b| alloc.free(b.body);

    const made: glyphwire.ContextHandle = @enumFromInt(1);
    try testz.expectEqual(d.active_ctx, made);
    try testz.expectEqual(session.focusedContextHandle(), glyphwire.root_context_handle);
    const stack = session.paneStack(glyphwire.root_pane_handle).?;
    try testz.expectEqual(stack.len, 2);
    try testz.expectEqual(stack[0], made);
    try testz.expectEqual(stack[1], glyphwire.root_context_handle);
    try testz.expectEqual(session.contextPtr(made).?.root.scrollback_rows, 500);

    // An ordinary one still goes on top, and `behind` then means under it.
    const top = try d.handle(alloc,
        \\{"jsonrpc":"2.0","id":2,"method":"create_context","params":{"scrollback_rows":0}}
    );
    if (top.response) |r| alloc.free(r);
    if (top.broadcast) |b| alloc.free(b.body);
    const behind = try d.handle(alloc,
        \\{"jsonrpc":"2.0","id":3,"method":"create_context","params":{"behind":true}}
    );
    if (behind.response) |r| alloc.free(r);
    if (behind.broadcast) |b| alloc.free(b.body);
    const after = session.paneStack(glyphwire.root_pane_handle).?;
    try testz.expectEqual(after.len, 4);
    try testz.expectEqual(after[2], @as(glyphwire.ContextHandle, @enumFromInt(3)));
    try testz.expectEqual(after[3], @as(glyphwire.ContextHandle, @enumFromInt(2)));
    try testz.expectEqual(session.focusedContextHandle(), @as(glyphwire.ContextHandle, @enumFromInt(2)));
    try testz.expectEqual(session.contextPtr(@enumFromInt(3)).?.root.scrollback_rows, 0);
}
