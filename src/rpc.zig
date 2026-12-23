// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: MPL-2.0

const std = @import("std");
const core = @import("core.zig");
const protocol = @import("protocol.zig");
const codec = @import("codec.zig");

/// Tiny JSON-RPC envelope builders shared by the socket path
/// (`dispatch.zig`) and the in-process path (`server.zig`). Not a
/// framework -- each returns one owned, framed-body-ready slice the
/// caller frees with the same `alloc`. The message catalog still lives at
/// the call sites (they pick the method name and hand over a typed result
/// / params value); this only removes the `const Response = struct { ... }`
/// / `Stringify.valueAlloc` boilerplate that was repeated per handler.
///
/// A pushed notification is built once, as MessagePack (the reference
/// client's encoding), for every subscriber, and
/// `server.Connection.send` converts it for a JSON connection (a script,
/// `gw-probe`). A request's reply is encoded in the asking
/// connection's format to begin with (`codec.response`, via
/// `Dispatcher.respond`); `response` below is the JSON form of that.

/// `{"jsonrpc":"2.0","id":<id>,"result":<result>}` for a request reply.
pub fn response(alloc: std.mem.Allocator, id: std.json.Value, result: anytype) ![]u8 {
    const Envelope = struct {
        jsonrpc: []const u8 = "2.0",
        id: std.json.Value,
        result: @TypeOf(result),
    };
    return std.json.Stringify.valueAlloc(alloc, Envelope{ .id = id, .result = result }, .{});
}

/// `{method, params}` as MessagePack, for a notification (no `id`, no
/// response expected). `codec.msgpackToJson` gives its JSON form,
/// `{"jsonrpc":"2.0","method":<method>,"params":<params>}`.
pub fn notification(alloc: std.mem.Allocator, method: []const u8, params: anytype) ![]u8 {
    return codec.notification(.msgpack, alloc, method, params, .{});
}

// ─── Input event notification builders ───────────────────────────────────
//
// One definition each for the four server->client input notifications, so
// the socket handlers in `dispatch.zig` and the in-process reporters in
// `server.zig` can't drift on method name or param shape. Parsed back on
// the client by `InputListener.handleNotification` against the same
// `protocol.*Params` types.

/// `key_down` (pressed) or `key_up` (released) for `key`, stamped with
/// the modifiers held at routing time.
pub fn keyNotification(alloc: std.mem.Allocator, key: core.Key, pressed: bool, mods: core.Mods) ![]u8 {
    return notification(alloc, if (pressed) "key_down" else "key_up", protocol.KeyParams{ .key = key.name(), .mods = mods });
}

/// `key_down` for an already-held `key` -- a typematic repeat. Same shape
/// as a fresh press; nothing downstream needs to tell them apart (see
/// `Server.reportKeyRepeat`).
pub fn keyRepeatNotification(alloc: std.mem.Allocator, key: core.Key, mods: core.Mods) ![]u8 {
    return notification(alloc, "key_down", protocol.KeyParams{ .key = key.name(), .mods = mods });
}

/// `text` -- committed text input (`text` is a UTF-8 string of one or
/// more codepoints). Separate from `key_down`; see `protocol.TextParams`.
pub fn textNotification(alloc: std.mem.Allocator, text: []const u8) ![]u8 {
    return notification(alloc, "text", protocol.TextParams{ .text = text });
}

/// `mouse_button` press/release at `px`/`cell`, carrying the click-time
/// scrollback `view_offset` and the press's click count (`clicks`).
pub fn mouseButtonNotification(
    alloc: std.mem.Allocator,
    button: core.MouseButton,
    pressed: bool,
    px: protocol.PxPos,
    cell: protocol.CellPos,
    view_offset: usize,
    mods: core.Mods,
    clicks: u8,
) ![]u8 {
    return notification(alloc, "mouse_button", protocol.MouseButtonParams{
        .button = button.name(),
        .pressed = pressed,
        .px = px,
        .cell = cell,
        .view_offset = view_offset,
        .mods = mods,
        .clicks = clicks,
    });
}

/// `mouse_move` -- the pointer moved to a new cell (`px`/`cell`). See
/// `protocol.MouseMoveParams`; broadcast by `Server.reportMouseMove` /
/// `handleReportMouseMove` only on a cell change.
pub fn mouseMoveNotification(alloc: std.mem.Allocator, px: protocol.PxPos, cell: protocol.CellPos, mods: core.Mods) ![]u8 {
    return notification(alloc, "mouse_move", protocol.MouseMoveParams{ .px = px, .cell = cell, .mods = mods });
}

/// `scroll` -- a layer's scrollback-ring view moved to `offset` (of
/// `max` retained rows). `layer` is `null` for the root layer's
/// scrollback, a handle for a non-root layer's ring.
pub fn scrollNotification(alloc: std.mem.Allocator, layer: ?core.LayerHandle, offset: usize, max: usize) ![]u8 {
    return notification(alloc, "scroll", protocol.ScrollParams{ .layer = layer, .offset = offset, .max = max });
}

/// `scroll_offset` -- a layer's viewport moved over its content grid.
/// See `protocol.ScrollOffsetParams`; delivered to `"scroll"`
/// subscribers, same as the root layer's `scroll`.
pub fn scrollOffsetNotification(
    alloc: std.mem.Allocator,
    layer: core.LayerHandle,
    row: usize,
    col: usize,
    max_row: usize,
    max_col: usize,
) ![]u8 {
    return notification(alloc, "scroll_offset", protocol.ScrollOffsetParams{
        .layer = layer,
        .row = row,
        .col = col,
        .max_row = max_row,
        .max_col = max_col,
    });
}

/// `layout` -- the panes whose bounds changed after a split re-layout.
pub fn layoutNotification(alloc: std.mem.Allocator, layers: []const protocol.LayoutBounds) ![]u8 {
    return notification(alloc, "layout", protocol.LayoutParams{ .layers = layers });
}

/// `layer_resize` -- the user dragged a layer's `resize_edge`. See
/// `protocol.LayerResizeParams`; delivered to `"layout"` subscribers.
pub fn layerResizeNotification(alloc: std.mem.Allocator, context: core.ContextHandle, layer: core.LayerHandle, cols: usize, rows: usize) ![]u8 {
    return notification(alloc, "layer_resize", protocol.LayerResizeParams{ .context = context, .layer = layer, .rows = rows, .cols = cols });
}

/// `terminal_reply` -- `bytes` are a terminal query answer a `write_text`
/// produced (see `core.Layer.takeReply`), for a `"terminal"` subscriber
/// to write to the pty master.
pub fn terminalReplyNotification(alloc: std.mem.Allocator, bytes: []const u8) ![]u8 {
    return notification(alloc, "terminal_reply", protocol.TerminalReplyParams{ .bytes = bytes });
}

/// `resize` -- the receiving connection's own context is now `cols` x
/// `rows` cells. Window-sized for a client that has the window to itself;
/// pane-sized for one running inside a pane, which is why
/// `Server.reportContextSizes` builds this per connection rather than
/// broadcasting one body. `cell` is the context's cell size in pixels.
pub fn resizeNotification(alloc: std.mem.Allocator, cols: usize, rows: usize, cell: core.CellMetrics) ![]u8 {
    return notification(alloc, "resize", protocol.ResizeParams{ .cols = cols, .rows = rows, .cell_w = cell.w, .cell_h = cell.h });
}

/// `pane_layout` -- every mapped pane's window rect. The only
/// message that exposes where panes sit; only a window manager
/// subscribes to it (see session.zig's Panes section).
pub fn paneLayoutNotification(alloc: std.mem.Allocator, panes: []const protocol.PaneBounds) ![]u8 {
    return notification(alloc, "pane_layout", protocol.PaneLayoutParams{ .panes = panes });
}

/// `window_key_down` / `window_key_up` -- a key that belongs to the window
/// manager rather than to the focused pane: the one following its
/// registered prefix. Addressed to the manager alone, never broadcast,
/// because a window command has exactly one recipient by definition.
/// Press/release is in the method name, matching `key_down`/`key_up`.
pub fn windowKeyNotification(alloc: std.mem.Allocator, key: core.Key, pressed: bool, mods: core.Mods) ![]u8 {
    return notification(
        alloc,
        if (pressed) "window_key_down" else "window_key_up",
        protocol.KeyParams{ .key = key.name(), .mods = mods },
    );
}

/// `window_text` -- committed text that belongs to the window manager. How
/// most prefix commands arrive: a plain printable key with no modifiers is
/// delivered as text, not as a key.
pub fn windowTextNotification(alloc: std.mem.Allocator, text: []const u8) ![]u8 {
    return notification(alloc, "window_text", protocol.TextParams{ .text = text });
}

/// `split_context_request` -- the host's context switcher asking the
/// window manager to give `context` (in `pane`) a pane of its own.
pub fn splitContextRequestNotification(alloc: std.mem.Allocator, pane: core.PaneHandle, context: core.ContextHandle, axis: core.SplitAxis) ![]u8 {
    return notification(alloc, "split_context_request", protocol.SplitContextRequestParams{
        .pane = pane,
        .context = context,
        .axis = @tagName(axis),
    });
}

/// `move_context_request` -- the host's context switcher asking the
/// window manager to move `context` (in `pane`) to another pane, which
/// the manager has the user pick.
pub fn moveContextRequestNotification(alloc: std.mem.Allocator, pane: core.PaneHandle, context: core.ContextHandle) ![]u8 {
    return notification(alloc, "move_context_request", protocol.MoveContextRequestParams{ .pane = pane, .context = context });
}

/// `close_tree_request` -- the host asking the window manager to close
/// the window showing `tree`, merging its panes into the root tree or
/// closing them.
pub fn closeTreeRequestNotification(alloc: std.mem.Allocator, tree: core.TreeHandle, merge: bool) ![]u8 {
    return notification(alloc, "close_tree_request", protocol.CloseTreeRequestParams{ .tree = tree, .merge = merge });
}

/// `pane_exit` -- the program `spawn_in_pane` started in `pane` has
/// finished, with wait status `status`. The pane itself is untouched: it
/// belongs to the manager, which decides whether to respawn or tear down.
pub fn paneExitNotification(alloc: std.mem.Allocator, pane: core.PaneHandle, status: i64) ![]u8 {
    return notification(alloc, "pane_exit", protocol.PaneExitParams{ .pane = pane, .status = status });
}

/// `pane_focus` -- input focus moved to `pane`, by whatever moved it (a
/// `focus_pane`, the host's click-to-focus, a fallback when the focused
/// pane went away).
pub fn paneFocusNotification(alloc: std.mem.Allocator, pane: core.PaneHandle) ![]u8 {
    return notification(alloc, "pane_focus", protocol.PaneFocusParams{ .pane = pane });
}

/// `remote_exit` -- the remote session `session` has ended (its `ssh`
/// exited, or the trunk failed), with wait status `status`. Broadcast on
/// the `remote` stream rather than addressed to the connection that asked
/// for it: a program's drawing `Client` and its `InputListener` are two
/// separate connections, and it is the listener that waits for this.
pub fn remoteExitNotification(alloc: std.mem.Allocator, params: protocol.RemoteExitParams) ![]u8 {
    return notification(alloc, "remote_exit", params);
}

/// `focus` -- the host window gained or lost the keyboard.
pub fn focusNotification(alloc: std.mem.Allocator, focused: bool) ![]u8 {
    return notification(alloc, "focus", protocol.FocusParams{ .focused = focused });
}

/// `shutdown` -- the host window is closing; flush and exit within
/// roughly `grace_ms`.
pub fn shutdownNotification(alloc: std.mem.Allocator, grace_ms: u32) ![]u8 {
    return notification(alloc, "shutdown", protocol.ShutdownParams{ .grace_ms = grace_ms });
}

/// `theme` -- the window theme changed to `name`; see
/// `protocol.ThemeChangedParams`.
pub fn themeNotification(alloc: std.mem.Allocator, name: []const u8, dark: bool, panel_style: []const u8) ![]u8 {
    return notification(alloc, "theme", protocol.ThemeChangedParams{ .name = name, .dark = dark, .panel_style = panel_style });
}

/// `context` -- the visible context changed to `context` (its handle),
/// whose root layer is `cols` x `rows`. Sent by `create_context` /
/// `activate_context` / `destroy_context` and by the disconnect-cull
/// auto-restore.
pub fn contextNotification(alloc: std.mem.Allocator, context: core.ContextHandle, cols: usize, rows: usize) ![]u8 {
    return notification(alloc, "context", protocol.ContextParams{ .context = context, .cols = cols, .rows = rows });
}

/// `selection` -- a layer's selection changed (from `set_selection` /
/// `update_selection` / `clear_selection`, or the host's in-process
/// path). `sel` null means the selection was cleared.
pub fn selectionNotification(alloc: std.mem.Allocator, sel: ?core.Selection) ![]u8 {
    const body: protocol.SelectionState = if (sel) |s| .{
        .active = true,
        .anchor = .{ .above = s.anchor.above, .col = s.anchor.col },
        .active_end = .{ .above = s.active.above, .col = s.active.col },
    } else .{ .active = false };
    return notification(alloc, "selection", body);
}

/// `copy_request` -- the user pressed the copy shortcut with nothing
/// selected; a subscriber that owns editable text (glyphwire-shell)
/// should answer with `set_clipboard`. No params.
pub fn copyRequestNotification(alloc: std.mem.Allocator) ![]u8 {
    return notification(alloc, "copy_request", struct {}{});
}

/// `paste` -- committed clipboard text to insert, distinct from the
/// `text` typing stream so a client can treat it differently (e.g. not
/// auto-executing a multi-line paste).
pub fn pasteNotification(alloc: std.mem.Allocator, text: []const u8) ![]u8 {
    return notification(alloc, "paste", protocol.PasteParams{ .text = text });
}
