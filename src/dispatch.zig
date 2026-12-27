// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: MPL-2.0

const std = @import("std");
const core = @import("core.zig");
const protocol = @import("protocol.zig");
const rpc = @import("rpc.zig");
const codec = @import("codec.zig");
const wire = @import("wire.zig");
const version = @import("version.zig");

/// The largest magnitude a numeric parameter keeps: `parseParams` clamps
/// everything past it. Handlers add positions and counts together and
/// multiply them by cell metrics, and an overflow there would panic the
/// host, so no handler ever sees a number it could overflow with. It is
/// far past any real layer (`layer.max_side`) or scrollback, while a
/// clamped count of cells times a cell's pixel size still fits an `i32`.
pub const max_param: comptime_int = 1 << 24;

/// The widest table column or outline, the tallest table row and the
/// largest image span kept. Drawing one visits each of its cells, on the
/// layer or not, so `max_param` would hold up the whole host for seconds.
/// No layer is wider than this, so nothing visible is lost.
const max_layout_cells = @import("layer.zig").max_side;

/// `codec.parseParams` for a request's parameters, with every number in
/// the result clamped to `max_param`. Every handler decodes through this;
/// `imagePayloadHeader` doesn't, since its number is a byte count.
fn parseParams(comptime T: type, alloc: std.mem.Allocator, params: codec.Params) !std.json.Parsed(T) {
    var parsed = try codec.parseParams(T, alloc, params);
    errdefer parsed.deinit();
    try clampNumbers(T, &parsed.value);
    return parsed;
}

/// Clamps the numbers in `value`, through optionals, slices and nested
/// structs. `u64`s are ids rather than amounts and are left alone, as are
/// enums (handles), and raw JSON, whose reader checks its own numbers.
fn clampNumbers(comptime T: type, value: *T) DispatchError!void {
    if (T == std.json.Value) return;
    switch (@typeInfo(T)) {
        .int => |info| switch (T) {
            usize, u32, c_uint => value.* = @min(value.*, max_param),
            i64, i32 => value.* = std.math.clamp(value.*, -max_param, max_param),
            u64 => {},
            else => if (info.bits > 24) @compileError("clampNumbers: say what to do with " ++ @typeName(T)),
        },
        .float => {
            if (std.math.isNan(value.*)) return DispatchError.InvalidNumber;
            value.* = std.math.clamp(value.*, -max_param, max_param);
        },
        .optional => |info| if (value.*) |*inner| try clampNumbers(info.child, inner),
        .@"struct" => |info| inline for (info.field_names, info.field_types) |name, FT| {
            try clampNumbers(FT, &@field(value, name));
        },
        .@"union" => switch (value.*) {
            inline else => |*inner| try clampNumbers(@TypeOf(inner.*), inner),
        },
        // Parsed slices live in the result's own arena, so writing through
        // the `const` is safe. Strings may borrow the message; they hold
        // no numbers.
        .pointer => |info| if (info.size == .slice and info.child != u8) {
            for (value.*) |*item| try clampNumbers(info.child, @constCast(item));
        },
        .array => |info| for (value) |*item| try clampNumbers(info.child, item),
        else => {},
    }
}

/// Dispatches decoded message bodies (the wire module's frame payloads,
/// JSON or MessagePack) against one connection's `Context`, through the
/// method catalog below.
///
/// Draw and state-change commands (`write_text`, `set_property`, ...) are
/// notifications with no response, so a client can stream them without
/// waiting on a round trip; anything that has to return a value
/// (`get_property`, `create_layer`, ...) is a request. A handler fails
/// with one of these errors: server.zig answers a failed request with a
/// JSON-RPC error response (`errorCode` picks the code) and logs a failed
/// notification, recording it for `get_errors` if the connection
/// subscribed to `"error"`. Either way the connection carries on.
pub const DispatchError = error{
    UnknownMethod,
    UnknownProperty,
    /// The property name is known but this layer refuses a write to it --
    /// `size` / `visibility` on the root layer, or any get-only property.
    /// See `core.PropertyError.ReadOnlyProperty`.
    ReadOnlyProperty,
    /// `content_extent` set on a `scroll_mode: "host"` layer. See
    /// `core.PropertyName.scroll_mode`.
    WrongScrollMode,
    /// `scroll_mode`'s `mode` wasn't `"host"` or `"client"`.
    InvalidScrollMode,
    /// `set_property "selection_flow"` with a `mode` other than
    /// `"horizontal"` / `"vertical_rl"`.
    InvalidSelectionFlow,
    /// `set_property "resize_edge"` with an `edge` that isn't one of
    /// `"top"` / `"bottom"` / `"left"` / `"right"` / `"none"`.
    InvalidResizeEdge,
    /// `set_drop_target`'s `mode` wasn't `"none"` / `"layer"` / `"cells"`
    /// / `"insert"`, or a `cells` / `insert` target left out `row` / `col`.
    InvalidDropTarget,
    /// `start_drag` or `create_metadata`'s `drag` carried no URIs.
    EmptyDrag,
    /// `write_text` carried both `text` and `spans`, or neither.
    InvalidSpans,
    NotARequest,
    UnknownImage,
    /// `draw_image`'s `orientation` was outside the EXIF range 1-8.
    InvalidImageOrientation,
    /// A float parameter was NaN, which MessagePack can carry.
    InvalidNumber,
    UnknownIcon,
    UnknownLayer,
    /// A socket connection issued `destroy_layer` for a layer it doesn't
    /// own (never created and never `adopt_layer`'d) -- see
    /// `handleDestroyLayer`. `destroy_layer` is a notification with no
    /// response channel, so server.zig logs it (and records it for a
    /// connection subscribed to `"error"`); the layer is left intact.
    LayerPermissionDenied,
    InvalidIconOption,
    /// `write_text`'s `scale` wasn't `"x1"`, `"x1_5"`, `"x2"`, or `"x3"`.
    InvalidTextScale,
    /// `write_text`'s `underline` wasn't one of `core.Underline`'s names.
    InvalidUnderline,
    /// `write_text`'s `line_join` wasn't one of `core.LineJoin`'s names.
    InvalidLineJoin,
    /// A colour's `slot` was outside 0-23.
    InvalidColor,
    /// A colour's `role` isn't a `core.theme.Role` name.
    UnknownColorRole,
    /// `set_theme`'s `name` isn't a built-in theme. (A `theme.lua`
    /// theme is resolved by the client and sent whole.)
    UnknownTheme,
    /// `set_divider_style`'s `style` isn't a `core.divider_style.Preset`.
    UnknownDividerStyle,
    /// A `set_divider_style` `chars` entry isn't exactly one cell wide.
    InvalidDividerChar,
    /// `move_content`'s `direction` wasn't `"up"` or `"down"`.
    InvalidMoveDirection,
    /// `find_metadata`'s `direction` wasn't `"next"` or `"prev"`.
    InvalidMetadataDirection,
    UnknownMetadata,
    UnknownTable,
    InvalidTableOption,
    /// `update_rect`/`destroy_rect` named a rect that doesn't exist (or
    /// already existed and was destroyed).
    UnknownRect,
    /// `update_nine_patch`/`destroy_nine_patch` named a nine-patch that
    /// doesn't exist.
    UnknownNinePatch,
    /// `create_nine_patch`/`update_nine_patch`'s `style` isn't a
    /// registered `.9.png`.
    UnknownNinePatchStyle,
    UnknownOutline,
    OutlineNodeOutOfRange,
    TableRowShapeMismatch,
    UnsupportedImageFormat,
    /// A `load_image` / `update_image` whose header gives a size past the
    /// session's `image_limits` (`core.ImageLimits`).
    ImageTooLarge,
    /// A `load_image` / `update_image` on a MessagePack connection had no
    /// `data`: the side-channel is JSON's, so the bytes must be inline.
    MissingImageData,
    /// A split message named a split its tree doesn't have. Each scope
    /// has its own tree, so a context split's handle is unknown in window
    /// scope and the other way round.
    UnknownSplit,
    /// `create_split`'s `axis` wasn't `"row"` or `"column"`.
    InvalidSplitAxis,
    /// A split message's `scope` wasn't `"context"` or `"window"`.
    InvalidSplitScope,
    /// A `set_split_children` entry named no target or more than one, or
    /// a leaf of the other scope's kind (a `pane` in context scope, a
    /// `layer` in window scope).
    InvalidSplitChild,
    /// `replace_split_child` named a slot past the end of the split's
    /// child list.
    SplitChildOutOfRange,
    /// `set_clipboard`'s `files` held a path that isn't absolute: the
    /// host hands them to other programs as `file://` URIs.
    InvalidClipboardFiles,
    /// `create_context` / `destroy_context` / `activate_context` /
    /// `adopt_context` named a context that doesn't exist.
    UnknownContext,
    /// `destroy_context` named the root context, which has no lifecycle
    /// (mirrors `UnknownLayer` for the root layer).
    RootContextImmutable,
    /// A socket connection issued `destroy_context` for a context it
    /// doesn't own (never created and never `adopt_context`'d). Like
    /// `LayerPermissionDenied`: `destroy_context` is a notification, so
    /// server.zig logs this and the context is left intact.
    ContextPermissionDenied,
    /// A socket connection acted on a context it has no access to: it
    /// never created it, never presented its token (`attach_context` /
    /// `attach_pane` / `subscribe`), and isn't the window manager. Also
    /// what every context-scoped message reports from a connection that
    /// hasn't attached to anything yet, and what a wrong token reports.
    ContextAccessDenied,
    /// A context-management message reached a `Dispatcher` with no
    /// `Session` behind it (a bare `Dispatcher.init` -- tests, or a
    /// headless caller from before multi-context). Nothing in production
    /// hits this.
    NoContextSession,
    /// `create_pane` / `destroy_pane` / `focus_pane` / `attach_pane` /
    /// a window-scope split op named a pane that doesn't exist, or one that isn't
    /// currently placed in the tree.
    UnknownPane,
    /// `destroy_pane` named the root pane, which has no lifecycle.
    RootPaneImmutable,
    /// A window-scope message named a pane tree that doesn't exist.
    UnknownTree,
    /// `destroy_tree` named a tree that still reaches a live pane.
    TreeNotEmpty,
    /// `destroy_tree` named the root tree, which has no lifecycle.
    RootTreeImmutable,
    /// `create_tree` / `set_root_split` named a split that is already
    /// another tree's root.
    SplitInOtherTree,
    /// `move_context` named a pane's base context, which lives and dies
    /// with its pane.
    BaseContextImmovable,
    /// A pane-tree message arrived from a connection that doesn't hold the
    /// window-manager role. Claim it with `request_role` first; if another
    /// connection holds it, there is already a multiplexer in this window.
    NotWindowManager,
    /// `request_role` named a role this server doesn't have.
    UnknownRole,
    /// `spawn_in_pane` reached a server with no spawner registered -- the
    /// headless `server/main.zig`, which has no window to put a program in
    /// and no business forking one.
    SpawnUnsupported,
    /// `spawn_in_pane`'s `argv` was empty, or the fork/exec failed.
    SpawnFailed,
    /// `start_remote` / `stop_remote` reached a server with no remote
    /// starter registered -- the headless `server/main.zig`, which has no
    /// window for a remote session to draw into and no business spawning
    /// `ssh`.
    RemoteUnsupported,
    /// `start_remote`'s `dest` was empty, or `ssh` never came up (the
    /// agent's `hello` frame never arrived).
    RemoteStartFailed,
    /// `start_remote`'s `dest` starts with `-` or holds whitespace or a
    /// control character: `ssh` would read it as an option, or it is not
    /// a host name any `ssh` config could mean.
    InvalidRemoteDest,
    /// The message came over a remote session's trunk and is one only
    /// this machine may send (see `Origin`): the window-manager role,
    /// `ssh` options or a far-side command for a nested `start_remote`,
    /// another pane's `stop_remote`, or a clipboard read the host turned
    /// off for remote programs (`remote_clipboard_read`).
    RemoteNotAllowed,
};

/// Where a connection came from. Everything a remote session's programs
/// send arrives over its `gw-agent` trunk (`Server.servePreconnected`),
/// and the remote box is a weaker boundary than this one: whoever can
/// reach `gw-agent`'s socket there, root included, can speak for it. A
/// remote connection is refused what would reach past the window into
/// this machine (`Dispatcher.Access.local`, and the checks in
/// `start_remote`, `stop_remote` and `get_clipboard`), the way plain
/// `ssh` gives its far side no way back in.
pub const Origin = union(enum) {
    local,
    /// The remote session's id in the host's registry, 0 for the
    /// `glyphwire --ssh` session that owns the whole window.
    remote: u64,
};

/// Whether `dest` can go on an `ssh` command line as the destination and
/// nothing else: not empty, not starting with `-` (`ssh` would take
/// `-oProxyCommand=...` as an option and run it), and no whitespace or
/// control characters, which no host name or `~/.ssh/config` alias has.
/// Checked for every caller: a local typo shouldn't become an option
/// either.
pub fn validRemoteDest(dest: []const u8) bool {
    if (dest.len == 0 or dest[0] == '-') return false;
    for (dest) |c| {
        if (c <= ' ' or c == 0x7f) return false;
    }
    return true;
}

const Envelope = codec.Envelope;

/// `get_theme`'s result, in `protocol.ThemeWire`'s shape. `roles` is
/// written by hand (`RolesJson`) because its keys are the enum's tags.
const GetThemeResult = struct {
    name: []const u8,
    dark: bool,
    panel_style: []const u8,
    own: bool,
    slots: []const protocol.Color,
    roles: RolesJson,
};

const RolesJson = struct {
    theme: *const core.theme.Theme,

    pub fn jsonStringify(self: RolesJson, jw: anytype) !void {
        try jw.beginObject();
        inline for (comptime std.enums.values(core.theme.Role)) |r| {
            try jw.objectField(@tagName(r));
            try jw.write(protocol.roleValueToWire(self.theme.roles.get(r)));
        }
        try jw.endObject();
    }
};

/// Parses `draw_icon`'s `scale`/`h_align`/`v_align` wire strings against
/// their `core` enums. `null` (the field omitted) means `default`.
fn parseIconOption(comptime E: type, value: ?[]const u8, default: E) !E {
    const s = value orelse return default;
    return std.meta.stringToEnum(E, s) orelse DispatchError.InvalidIconOption;
}

/// `write_text`'s `scale` -- same shape as `parseIconOption`, but with its
/// own error so a bad value is reported as `InvalidTextScale` rather than
/// `InvalidIconOption`.
/// `write_text`'s `fg`, defaulting to the default style's.
fn resolveFg(c: ?protocol.Color) DispatchError!core.Color {
    const v = c orelse return core.default_style.fg;
    return colorFromJson(v);
}

/// `write_text`'s background: null (leave each cell's own) under
/// `transparent_bg`, else `bg`, else the default style's (transparent).
fn resolveBg(c: ?protocol.Color, transparent_bg: bool) DispatchError!?core.Background {
    if (transparent_bg) return null;
    const v = c orelse return core.default_style.bg;
    return .{ .color = try colorFromJson(v) };
}

fn parseTextScale(value: ?[]const u8) !core.TextScale {
    const s = value orelse return .x1;
    return std.meta.stringToEnum(core.TextScale, s) orelse DispatchError.InvalidTextScale;
}

/// `write_text`'s `underline` + `underline_color` as one `core.UnderlineStyle`.
/// An absent style is `.none` (no underline), and an absent colour is null
/// ("use the text's fg") -- so a colour given without a style is stored and
/// simply has nothing to paint, the same way `bg` is kept on a cell with no
/// glyph in it.
fn parseUnderline(style: ?[]const u8, color: ?protocol.Color) !core.UnderlineStyle {
    const s: core.Underline = if (style) |name|
        std.meta.stringToEnum(core.Underline, name) orelse return DispatchError.InvalidUnderline
    else
        .none;
    return .{ .style = s, .color = try optColorFromJson(color) };
}

const colorFromJson = protocol.colorFromWire;

fn optColorFromJson(c: ?protocol.Color) DispatchError!?core.Color {
    return if (c) |v| try colorFromJson(v) else null;
}

const colorToJson = protocol.colorToWire;

/// `get_cells`' colour: the reference, if any, and the RGB it resolves
/// to under `th` -- so a test or a client inspecting the grid sees both
/// what was asked for and what is on screen.
fn colorToJsonResolved(c: core.Color, th: *const core.theme.Stored) protocol.Color {
    const rgb = th.resolve(c);
    var out = colorToJson(c);
    out.r = rgb.r;
    out.g = rgb.g;
    out.b = rgb.b;
    out.a = rgb.a;
    out.resolved = true;
    return out;
}

/// Parses a table-related wire string against enum `E` -- same shape
/// `parseIconOption` already has for `draw_icon`'s `scale`/`h_align`/
/// `v_align`, split out under its own error (`InvalidTableOption` rather
/// than `InvalidIconOption`) since a bad `column.kind`/`h_align` or
/// `table_set_sort`'s `direction` isn't an icon problem.
fn parseTableOption(comptime E: type, value: ?[]const u8, default: E) !E {
    const s = value orelse return default;
    return std.meta.stringToEnum(E, s) orelse DispatchError.InvalidTableOption;
}

/// The header of a request that carries image bytes (`load_image`,
/// `update_image`). On a JSON connection the bytes ride the binary
/// side-channel, so this is peeked out of a frame body before the payload
/// it declares (`bytes` raw bytes, following directly on the wire) can be
/// read — see `peekImagePayload` and wire.zig's
/// `readRaw`. `id` is copied by value straight out of the envelope's
/// arena: safe only because `Client` always sends integer request ids
/// (never a string, which would need its own copy) — see
/// `Client.request`'s `next_id: i64`. `format` is the wire string already
/// resolved to a `core.ImageFormat` (`peekImagePayload` rejects an unknown
/// one with `DispatchError.UnsupportedImageFormat`).
pub const LoadImageHeader = struct {
    id: std.json.Value,
    format: core.ImageFormat,
    bytes: usize,
    /// The handle to replace, for `update_image`; null for `load_image`,
    /// which allocates a fresh one. What tells the two apart after the
    /// peek, so server.zig's side-channel path stays one branch.
    target: ?core.ImageHandle = null,
    /// The payload itself, when it arrived inside the message (a
    /// MessagePack `bin` field) rather than on the side-channel. Borrowed
    /// from the frame body.
    data: ?[]const u8 = null,
};

/// A subscription stream: what a `subscribe` request names, and what
/// `Subscriptions` holds one bit for. Subscription is opt-in per stream
/// (the X11 event-mask precedent), so a client only parses what it asked
/// for. Every pushed notification belongs to exactly one stream (see
/// `PushEvent.route`); a stream can carry several.
pub const Stream = enum {
    /// `key_down` / `key_up`.
    key,
    /// `text` (`{text}`), committed text input -- see `Server.reportText`
    /// / `handleReportText`. A separate stream from `key`: a client
    /// wanting to edit a line subscribes to both (`key` for
    /// navigation/chords, `text` for the characters).
    text,
    mouse_button,
    /// `mouse_move` (`{px, cell}`), sent on a pointer cell change -- see
    /// `Server.reportMouseMove` / `handleReportMouseMove`. Opt-in on its
    /// own because a client that only cares about clicks doesn't want the
    /// motion firehose; glyphwire-shell subscribes while a pty child has
    /// motion reporting on.
    mouse_move,
    /// `resize` (`{cols, rows}`): the connection's own context changed
    /// size -- see `Server.reportContextSizes`.
    resize,
    /// `shutdown` (`{grace_ms}`), sent once when the host window is
    /// closing so a client can flush persistent state and exit cleanly --
    /// see `Server.reportShutdown`. glyphwire-shell subscribes and treats
    /// it like a typed `exit`.
    shutdown,
    /// `focus` (`{focused}`), sent when this connection gains or loses the
    /// keyboard -- see `Server.syncConnectionFocus`. Only a client that
    /// paints its own cursor has a reason to subscribe; zoe does, to
    /// hollow its block out.
    focus,
    /// `scroll` (`{offset, max}`), sent when the root layer's scrollback
    /// view offset moves -- see `Server.reportScroll` (mouse wheel /
    /// scrollbar) and `handleScrollView` (another client's browse cursor).
    /// Also carries `scroll_offset` (a *layer's* viewport moving over its
    /// content grid): one stream, because a client that wants to know when
    /// the view moved wants both kinds.
    scroll,
    /// `layout`, sent when the split tree is re-laid-out and some pane's
    /// bounds changed -- a window resize or a divider drag -- and
    /// `layer_resize`. Its own stream rather than folding into `resize`:
    /// the payload is per-layer bounds, and a client with no panes
    /// shouldn't have to parse them.
    layout,
    /// `selection` (`SelectionState`), sent when a layer's selection
    /// changes -- see `handleSetSelection` and `Server.setSelection`.
    selection,
    /// `copy_request` and `paste` -- the clipboard interplay. One stream
    /// covers both: a client that wants to answer copy-with-nothing-
    /// selected also wants pasted text.
    clipboard,
    /// `terminal_reply` -- the bytes a `write_text` produced in answer to a
    /// `CSI 6n` / DA / DECRQM query from the text it mirrored.
    /// glyphwire-shell subscribes while a pty child is foregrounded and
    /// writes them to the pty master.
    terminal,
    /// `context` (`{context, cols, rows}`), sent when the visible context
    /// changes (`create_context` / `activate_context` / `destroy_context`,
    /// or the disconnect-cull auto-restore). A client managing its own
    /// context subscribes to learn it's been backgrounded or brought back.
    context,
    /// `theme` (`{name, dark, panel_style}`), sent when the window theme
    /// changes, to connections whose context follows it. A client that
    /// resolved a frame or a blend from the theme itself re-reads it.
    theme,
    /// Not a pushed stream like the rest: subscribing to `"error"` tells
    /// this connection's `Dispatcher` to start recording its own failed
    /// notifications into a ring (see `Dispatcher.error_ring`), which the
    /// client pulls with `get_errors`.
    @"error",
    /// `pane_layout` / `pane_exit` / `pane_focus` -- the window-manager
    /// stream. `pane_layout` is the only message that reveals where panes
    /// sit. Nothing but a window manager has a reason to subscribe, which
    /// is why they are one stream: wanting one means wanting all.
    panes,
    /// `window_key_down` / `window_key_up` / `window_text` -- the key
    /// following the manager's registered prefix chord, addressed to the
    /// manager instead of reaching the focused pane's program. See
    /// `core.WindowPrefix` for why the session decides this rather than the
    /// manager.
    window_keys,
    /// `remote_exit` -- a `start_remote` session ended. Its own stream
    /// because only the program that asked for a remote session is waiting
    /// on one, and it waits on its `InputListener` connection rather than
    /// the `Client` that made the request.
    remote,

    /// The stream `subscribe` means by `name`: a stream's own name, or the
    /// name of any event it carries (so a client can name what it wants
    /// rather than the stream), or null for a name this host doesn't know.
    /// An unknown name is skipped rather than failing the subscribe, so a
    /// client written against a newer host still gets the streams this one
    /// has.
    pub fn fromName(name: []const u8) ?Stream {
        if (std.meta.stringToEnum(Stream, name)) |s| return s;
        if (std.meta.stringToEnum(PushEvent, name)) |e| return e.route().stream;
        // The name both window-key events went by before they were routed
        // separately; clients written then still send it.
        if (std.mem.eql(u8, name, "window_key")) return .window_keys;
        return null;
    }
};

/// How a pushed event picks its recipients among the connections
/// subscribed to its stream. Applied in one place, `Server.broadcastIn`.
pub const Delivery = enum {
    /// Every subscriber, whatever its context.
    fan_out,
    /// Only the subscribers whose context is the one it came from: an
    /// event naming a layer by its per-context handle, or a terminal's
    /// answer to a query. Fanned out, htop's `CSI 6n` in one pane would
    /// have its cursor-position reply written into every other pane's pty
    /// child as stray input, and a `layout` for layer 3 would move
    /// whatever layer 3 happened to be in every other pane's program.
    context_scoped,
    /// Only the subscriber whose context is on screen in the focused pane:
    /// raw input, and anything that answers one keystroke.
    focus_gated,
    /// The window manager alone, never fanned out: a window command has
    /// exactly one recipient by definition.
    window_manager,
    /// Sent by its own `Server` method, which builds a different body per
    /// connection (`resize`, `focus`) or picks recipients by a rule of its
    /// own (`theme`'s followers); never handed to `broadcastIn`.
    addressed,
};

/// Every notification the server pushes, under the name the fan-out
/// routes it by. That is the wire method except where one event covers a
/// pair (`key` is `key_down` / `key_up`). Adding an event is one tag here
/// and one row in `route`, whose exhaustive switch makes a forgotten rule
/// a compile error rather than an event nobody receives.
pub const PushEvent = enum {
    key,
    text,
    mouse_button,
    mouse_move,
    resize,
    shutdown,
    focus,
    scroll,
    scroll_offset,
    layout,
    layer_resize,
    selection,
    copy_request,
    paste,
    terminal_reply,
    context,
    theme,
    pane_layout,
    pane_exit,
    pane_focus,
    split_context_request,
    move_context_request,
    close_tree_request,
    window_key_down,
    window_key_up,
    window_text,
    remote_exit,

    pub const Route = struct { stream: Stream, delivery: Delivery };

    /// The event a pushed notification's wire `method` is, or null for a
    /// method this build doesn't know (a newer host's). The inverse of
    /// the naming rule above: `key_down` and `key_up` are both `key`.
    pub fn fromMethod(method: []const u8) ?PushEvent {
        if (std.mem.eql(u8, method, "key_down") or std.mem.eql(u8, method, "key_up")) return .key;
        if (std.mem.eql(u8, method, "key")) return null;
        return std.meta.stringToEnum(PushEvent, method);
    }

    pub fn route(self: PushEvent) Route {
        return switch (self) {
            .key => .{ .stream = .key, .delivery = .focus_gated },
            .text => .{ .stream = .text, .delivery = .focus_gated },
            .mouse_button => .{ .stream = .mouse_button, .delivery = .focus_gated },
            .mouse_move => .{ .stream = .mouse_move, .delivery = .focus_gated },
            .resize => .{ .stream = .resize, .delivery = .addressed },
            .shutdown => .{ .stream = .shutdown, .delivery = .fan_out },
            .focus => .{ .stream = .focus, .delivery = .addressed },
            .scroll => .{ .stream = .scroll, .delivery = .context_scoped },
            .scroll_offset => .{ .stream = .scroll, .delivery = .context_scoped },
            .layout => .{ .stream = .layout, .delivery = .context_scoped },
            // Names its context in the body, so every subscriber can tell
            // whose layer it was.
            .layer_resize => .{ .stream = .layout, .delivery = .fan_out },
            .selection => .{ .stream = .selection, .delivery = .fan_out },
            // Not raw input, but the direct answer to one keystroke
            // (Ctrl+Shift+C) and so addressed the same way: exactly one
            // program should answer it, and it is the one on screen.
            // Fanned out, every `"clipboard"` subscriber answers with
            // `set_clipboard` and the last write wins at random -- a
            // backgrounded gw-shell overwriting salacommander's file
            // paths with its own prompt line.
            .copy_request => .{ .stream = .clipboard, .delivery = .focus_gated },
            // Ctrl+Shift+V's text, which is typed input in all but name:
            // fanned out, every pane's program inserted it.
            .paste => .{ .stream = .clipboard, .delivery = .focus_gated },
            .terminal_reply => .{ .stream = .terminal, .delivery = .context_scoped },
            .context => .{ .stream = .context, .delivery = .fan_out },
            .theme => .{ .stream = .theme, .delivery = .addressed },
            .pane_layout => .{ .stream = .panes, .delivery = .fan_out },
            .pane_exit => .{ .stream = .panes, .delivery = .fan_out },
            .pane_focus => .{ .stream = .panes, .delivery = .fan_out },
            // A request to the manager, which is the one connection that
            // can answer it (`Server.requestContextSplit`).
            .split_context_request => .{ .stream = .panes, .delivery = .window_manager },
            // The same (`Server.requestContextMove`).
            .move_context_request => .{ .stream = .panes, .delivery = .window_manager },
            // The same: only the manager can close or merge its tree
            // (`Server.requestTreeClose`).
            .close_tree_request => .{ .stream = .panes, .delivery = .window_manager },
            .window_key_down => .{ .stream = .window_keys, .delivery = .window_manager },
            .window_key_up => .{ .stream = .window_keys, .delivery = .window_manager },
            .window_text => .{ .stream = .window_keys, .delivery = .window_manager },
            // Broadcast rather than addressed: the waiter is the
            // requesting program's `InputListener`, not the `Client` that
            // sent `start_remote` (see `Server.reportRemoteExit`).
            .remote_exit => .{ .stream = .remote, .delivery = .fan_out },
        };
    }
};

/// Which streams a connection has opted into. Set via the `subscribe`
/// request; consulted by server.zig when fanning out a `Broadcast` from
/// `HandleResult` to other connections.
pub const Subscriptions = struct {
    streams: std.EnumSet(Stream) = .empty,

    /// Whether this connection subscribed to the stream `event` is on.
    pub fn has(self: Subscriptions, event: PushEvent) bool {
        return self.streams.contains(event.route().stream);
    }

    pub fn hasStream(self: Subscriptions, stream: Stream) bool {
        return self.streams.contains(stream);
    }

    fn fromNames(names: []const []const u8) Subscriptions {
        var s: Subscriptions = .{};
        for (names) |name| {
            if (Stream.fromName(name)) |stream| s.streams.insert(stream);
        }
        return s;
    }
};

/// An owned MessagePack notification body (caller frees with the same
/// allocator passed to `handle`) to fan out to every *other* connection
/// subscribed to `event`. `handle`'s caller (server.zig) owns actually
/// doing that fan-out; `Dispatcher` itself has no knowledge of other
/// connections, to keep it testable in-process with no sockets.
pub const Broadcast = struct {
    event: PushEvent,
    body: []u8,
};

pub const HandleResult = struct {
    /// Owned response body for a request, freed by the caller. Null for a
    /// notification (no response) or when nothing changed worth
    /// broadcasting.
    response: ?[]u8 = null,
    broadcast: ?Broadcast = null,
    /// A second broadcast, sent right after `broadcast` and the same way:
    /// the release half of a synthetic press/release pair
    /// (`send_window_prefix`), so a program never sees half a keystroke.
    broadcast_after: ?Broadcast = null,
    /// Set by every handler that reshaped the pane tree. The caller
    /// (`server.zig`) re-runs `Session.layoutPanes`, broadcasts
    /// `pane_layout`, and sends each affected connection a `resize` for
    /// its *own* context's new size.
    ///
    /// A flag rather than the work itself because the work is
    /// per-connection: the pane tree moved one rect, but every client in
    /// an affected pane needs a different `resize` body, and only the
    /// connection registry knows who they are.
    panes_changed: bool = false,
};

/// How a `spawn_in_pane` request actually starts a program. Registered by
/// whatever owns processes and a window (glyphwire-host, via
/// `Server.setPaneSpawner`); left null by the headless server, which
/// rejects `spawn_in_pane` with `SpawnUnsupported`.
///
/// Kept as an injected hook rather than built into the server so that
/// `src/` never grows fork/exec policy: what env a pane's child gets, how
/// its PTY output reaches the grid, and how it is reaped are all host
/// concerns. See `host/pane_proc.zig`.
/// Where a `spawn_in_pane` child starts: `spawn_in_pane`'s `cwd` and
/// `cwd_from`, borrowed from the request for the length of the call.
pub const SpawnCwd = struct {
    /// An explicit directory, or null for the host's own.
    path: ?[]const u8 = null,
    /// A pane whose shell's directory wins over `path` when it can be
    /// read. Resolving it is the spawner's job: only the host knows which
    /// process in a pane is the shell.
    from: ?core.PaneHandle = null,
};

pub const PaneSpawner = struct {
    ctx: ?*anyopaque,
    /// Starts `argv` seated in `pane`, whose base context is `context`,
    /// with a PTY sized `cols` x `rows`, in the directory `cwd` describes.
    /// Returns the child pid. Called with the server's `ctx_mutex` held,
    /// like every handler: it must not take that lock itself.
    spawn_fn: *const fn (
        ctx: ?*anyopaque,
        pane: core.PaneHandle,
        context: core.ContextHandle,
        argv: []const []const u8,
        cols: usize,
        rows: usize,
        cwd: SpawnCwd,
    ) anyerror!i32,
    /// Stops whatever is running in `pane` and reaps it. A no-op for a
    /// pane with nothing spawned in it.
    kill_fn: *const fn (ctx: ?*anyopaque, pane: core.PaneHandle) void,
    /// `context` has just moved from pane `from` to pane `to`
    /// (`move_context` / `join_pane`), so whatever the spawner runs on it
    /// now belongs to `to`: its PTY takes `to`'s size and goes when `to`
    /// does. Called with `ctx_mutex` held. Optional: a spawner that never
    /// starts anything on a context of its own has nothing to follow.
    moved_fn: ?*const fn (ctx: ?*anyopaque, context: core.ContextHandle, from: core.PaneHandle, to: core.PaneHandle) void = null,

    pub fn spawn(
        self: *const PaneSpawner,
        pane: core.PaneHandle,
        context: core.ContextHandle,
        argv: []const []const u8,
        cols: usize,
        rows: usize,
        cwd: SpawnCwd,
    ) anyerror!i32 {
        return self.spawn_fn(self.ctx, pane, context, argv, cols, rows, cwd);
    }

    pub fn kill(self: *const PaneSpawner, pane: core.PaneHandle) void {
        self.kill_fn(self.ctx, pane);
    }

    pub fn moved(self: *const PaneSpawner, context: core.ContextHandle, from: core.PaneHandle, to: core.PaneHandle) void {
        if (self.moved_fn) |f| f(self.ctx, context, from, to);
    }
};

/// How a `start_remote` request actually brings up a remote session.
/// Registered by whatever owns processes and a window (glyphwire-host, via
/// `Server.setRemoteStarter`); left null by the headless server, which
/// rejects `start_remote` with `RemoteUnsupported`.
///
/// Injected for the same reason as `PaneSpawner`: `src/` stays free of
/// fork/exec policy. Spawning `ssh`, relaying its auth prompts onto the
/// grid, and turning the trunk's channels back into server connections are
/// all host concerns. See `host/remote.zig`.
pub const RemoteStarter = struct {
    ctx: ?*anyopaque,
    /// Starts a session to `dest` whose remote clients land in `pane`, on
    /// its base context `context`. Returns the session id `stop_remote`
    /// and the `remote_exit` notification use. `origin` is the requesting
    /// connection's: a session asked for from inside another one (nested
    /// `gwssh`) waits for the user to allow it on this machine first.
    start_fn: *const fn (
        ctx: ?*anyopaque,
        dest: []const u8,
        ssh_args: []const []const u8,
        remote_command: ?[]const u8,
        pane: core.PaneHandle,
        context: core.ContextHandle,
        origin: Origin,
    ) anyerror!u64,
    /// Tears a session down. A no-op for one that has already ended, and,
    /// when `only_pane` is set, for one seated in any other pane.
    stop_fn: *const fn (ctx: ?*anyopaque, session: u64, only_pane: ?core.PaneHandle) void,
    /// Tears down every session seated in `pane` -- what `destroy_pane`
    /// needs, since a remote session outlives the pane's own program.
    stop_for_pane_fn: *const fn (ctx: ?*anyopaque, pane: core.PaneHandle) void,

    pub fn start(
        self: *const RemoteStarter,
        dest: []const u8,
        ssh_args: []const []const u8,
        remote_command: ?[]const u8,
        pane: core.PaneHandle,
        context: core.ContextHandle,
        origin: Origin,
    ) anyerror!u64 {
        return self.start_fn(self.ctx, dest, ssh_args, remote_command, pane, context, origin);
    }

    pub fn stop(self: *const RemoteStarter, session: u64, only_pane: ?core.PaneHandle) void {
        self.stop_fn(self.ctx, session, only_pane);
    }

    pub fn stopForPane(self: *const RemoteStarter, pane: core.PaneHandle) void {
        self.stop_for_pane_fn(self.ctx, pane);
    }
};

/// Peeks at a decoded frame body to see whether it's a request that
/// carries image bytes on the binary side-channel (`load_image` or
/// `update_image`) — if so, the caller must read `bytes` raw bytes
/// directly off the wire next, before normal frame processing can
/// continue (the side-channel: a JSON header frame declares a byte count,
/// then that many raw bytes follow directly on the wire, not wrapped in
/// `Content-Length` framing, so image bytes skip JSON's base64).
/// Returns null for every other message, which the caller should route to
/// `handle` as usual. Module-level (not a `Dispatcher` method) since it
/// needs no `Context` access — it's pure parsing, done before dispatch.
///
/// `update_image` rides the same path for the same reason `load_image`
/// does: its payload is raw bytes that have to come off the stream before
/// anything else on the connection can be read, whether they are becoming
/// a new handle or replacing an existing one.
pub fn peekImagePayload(alloc: std.mem.Allocator, body: []const u8) !?LoadImageHeader {
    const parsed = try codec.parseEnvelope(.json, alloc, body);
    defer parsed.deinit();
    return imagePayloadHeader(alloc, parsed.value);
}

/// `peekImagePayload` on an envelope that's already decoded, in either
/// format. A MessagePack connection carries the bytes inline as a `data`
/// `bin` field instead of declaring a side-channel count, so its header
/// comes back with `data` set (borrowed from the frame body) and
/// `bytes` its length.
pub fn imagePayloadHeader(alloc: std.mem.Allocator, envelope: Envelope) !?LoadImageHeader {
    const is_load = std.mem.eql(u8, envelope.method, "load_image");
    const is_update = std.mem.eql(u8, envelope.method, "update_image");
    if (!is_load and !is_update) return null;
    const id = envelope.id orelse return DispatchError.NotARequest;

    const Params = struct {
        format: []const u8,
        bytes: usize = 0,
        handle: ?core.ImageHandle = null,
        data: ?[]const u8 = null,
    };
    const p = try codec.parseParams(Params, alloc, envelope.params);
    defer p.deinit();

    const format = core.ImageFormat.fromName(p.value.format) orelse return DispatchError.UnsupportedImageFormat;
    // `update_image` names the handle it replaces; without one there is
    // nothing to update, and silently loading a new image instead would
    // hand the caller a handle it isn't expecting.
    const target = if (is_update) p.value.handle orelse return DispatchError.UnknownImage else null;
    // The side-channel is JSON's; a MessagePack message must carry its
    // bytes. `data` points into the frame body, not `p`'s arena (strings
    // are borrowed), so it outlives the `deinit` above.
    const data: ?[]const u8 = switch (envelope.params) {
        .json => null,
        .msgpack => p.value.data orelse return DispatchError.MissingImageData,
    };
    const bytes = if (data) |d| d.len else p.value.bytes;
    return .{ .id = id, .format = format, .bytes = bytes, .target = target, .data = data };
}

/// The JSON-RPC error `code` a failed request is answered with (see
/// `codec.errorResponse`); its `message` is always the error's name.
/// `-32601` for a method the host doesn't have, `-32600` for a
/// request-only method sent as a notification's opposite, `-32603` for
/// running out of memory, `-32000` (the first implementation-defined
/// server error) for any `DispatchError` -- the host understood the
/// request and refused it -- and `-32602` for everything else, which is
/// the params failing to decode into the method's shape.
pub fn errorCode(err: anyerror) i64 {
    if (err == error.UnknownMethod) return -32601;
    if (err == error.NotARequest) return -32600;
    if (err == error.OutOfMemory) return -32603;
    inline for (@typeInfo(DispatchError).error_set.error_names.?) |name| {
        if (err == @field(anyerror, name)) return -32000;
    }
    return -32602;
}

/// Peeks at a decoded frame body to determine whether it's a notification
/// (no `id`) rather than a request. Used by server.zig to decide whether a
/// `Dispatcher.handle` error should just be logged or propagated: a
/// notification has no response channel to report an error on anyway (per
/// JSON-RPC, that's a server-side log line, not a wire message), so
/// severing the whole
/// connection over e.g. one `draw_icon` naming an unregistered icon would
/// be a disproportionate failure mode. A request is answered with a
/// JSON-RPC error response instead (`codec.errorResponse`, `errorCode`),
/// and the connection carries on.
pub fn isNotification(alloc: std.mem.Allocator, body: []const u8) !bool {
    const parsed = try codec.parseEnvelope(.json, alloc, body);
    defer parsed.deinit();
    return parsed.value.id == null;
}

/// The method name in `body`, copied into `out` and returned as a slice of
/// it, or `"?"` when the body won't parse. For log messages about a failed
/// message: "notification failed: UnknownMethod" on its own gives a reader
/// nothing to act on.
pub fn peekMethod(alloc: std.mem.Allocator, body: []const u8, out: []u8) []const u8 {
    const parsed = codec.parseEnvelope(.json, alloc, body) catch return "?";
    defer parsed.deinit();
    const n = @min(parsed.value.method.len, out.len);
    @memcpy(out[0..n], parsed.value.method[0..n]);
    return out[0..n];
}

/// How many recent notification-dispatch errors a connection's ring
/// holds once it has subscribed to `"error"` (see `Dispatcher.recordError`
/// / `handleGetErrors`). Small on purpose: a client polls `get_errors`
/// between batches of work, and the `dropped` count in the reply tells it
/// if it fell behind -- keeping every error indefinitely would just be an
/// unbounded leak for a client that subscribed and never drained.
pub const error_ring_capacity = 5;

/// One entry in a `Dispatcher`'s error ring. Self-contained (no owned
/// slices): `method` is copied into a fixed inline buffer and `code` is a
/// `@errorName` string, which is static -- so the ring needs no allocator
/// and the `Dispatcher` needs no `deinit`.
const ErrorEntry = struct {
    method_buf: [24]u8 = undefined,
    method_len: u8 = 0,
    /// The `DispatchError` name, e.g. `"LayerPermissionDenied"`.
    code: []const u8 = "",
    /// Per-connection monotonic counter, assigned when the error is
    /// recorded. Lets a client order errors and notice gaps.
    seq: u64 = 0,

    fn method(self: *const ErrorEntry) []const u8 {
        return self.method_buf[0..self.method_len];
    }
};

pub const Dispatcher = struct {
    /// The context this connection is currently acting on -- every
    /// `layer?`-scoped message resolves against it. It starts as the
    /// context that was visible when the connection was accepted -- but
    /// with no access to it (see `attached`), so a fresh connection can't
    /// touch it -- and is retargeted by `create_context`, `attach_context`
    /// and `attach_pane`. `activate_context` does
    /// *not* move it -- that message only changes which context is on
    /// screen, so a client can background itself and keep drawing. A
    /// cached pointer, kept live against `session` by `syncActiveContext`
    /// (its context could be `destroy_context`'d by another owner).
    ctx: *core.Context,
    /// The multi-context registry, or null for a bare `Dispatcher.init`
    /// (tests / headless callers that predate multi-context). When null,
    /// every context-management message reports `NoContextSession`.
    session: ?*core.Session = null,
    /// Handle of `ctx` -- mirrored onto the `Connection` after each
    /// `handle` so `Server.broadcast` can withhold raw input from a
    /// backgrounded connection. Root context by default.
    active_ctx: core.ContextHandle = core.root_context_handle,
    /// This connection's current subscriptions; see `Subscriptions`. Not
    /// persisted anywhere else -- server.zig mirrors it onto its own
    /// per-connection record after each `handle` call so the fan-out
    /// logic can consult it without this type knowing about connections.
    subscriptions: Subscriptions = .{},
    /// Set while `handleBatch` runs its sub-messages. A batched split
    /// edit then lays out without collecting (`relayout`) and leaves
    /// `layout_owed`, so the batch sends one `layout` at its end covering
    /// every pane any of its edits moved. A batch can't carry a
    /// sub-message's own broadcast, and dropping it lost the `layout`:
    /// salacommander's zoom moved its panes and never heard.
    in_batch: bool = false,
    layout_owed: bool = false,
    /// Ring of recent failed-notification records, populated only while
    /// this connection is subscribed to `"error"` (see `recordError`).
    /// A notification (standalone or batched) that errors in its handler
    /// otherwise vanishes -- no response, no severed connection -- so this
    /// is how a client that opted in can find out after the fact. Drained
    /// by `get_errors`. `error` isn't a legal field name, hence the `_ev`.
    error_ring: [error_ring_capacity]ErrorEntry = @splat(.{}),
    error_ring_start: usize = 0,
    error_ring_len: usize = 0,
    /// Monotonic per-connection error counter (last value assigned to an
    /// `ErrorEntry.seq`). Never reset -- only the ring contents are.
    error_seq: u64 = 0,
    /// Count of errors evicted because the ring was full since the last
    /// drain. Returned by `get_errors` as `dropped`, then reset to 0 with
    /// the ring -- so it always means "lost since you last checked".
    error_dropped: u64 = 0,
    /// The identity of the socket connection this dispatcher serves, or
    /// null for an in-process caller with no connection (the headless
    /// `server/main.zig`, tests, glyphwire-host driving the `Context`
    /// directly). Threads through to layer ownership: a non-null id is
    /// recorded as the owner on `create_layer` / `adopt_layer` and
    /// checked on `destroy_layer`; a null id owns nothing and bypasses
    /// the `destroy_layer` ownership check entirely. See `core.ConnId`.
    conn_id: ?core.ConnId = null,
    /// Which pane this connection lives in. Every context it creates goes
    /// into this pane, and a fallback after its own context is destroyed
    /// stays inside it -- so a program can never be displaced into someone
    /// else's pane by anything another client does.
    ///
    /// Set at connect time to the focused pane (which is the only pane in
    /// a plain session), and retargeted by `attach_pane` -- what a program
    /// spawned into a pane sends as its first message, from
    /// `GLYPHWIRE_PANE`. Because it is the connection's *first* message,
    /// ordered ahead of everything else on the same stream, there is no
    /// window in which the connection is bound to the wrong pane.
    active_pane: core.PaneHandle = core.root_pane_handle,
    /// This connection's **surface**: the layer an omitted `layer` field
    /// resolves to. Null is the context's root layer, which is every
    /// program that has its context to itself.
    ///
    /// Set by `attach_layer`, which a client sends at connect time from
    /// `GLYPHWIRE_LAYER` the way it sends `attach_pane` from
    /// `GLYPHWIRE_PANE` -- so a program drawing inline (`gw-ls`, `gw-view`)
    /// lands in the panel it was launched from rather than on the root
    /// layer underneath it, with no layer-aware code of its own. Cleared
    /// whenever the connection changes context, since a layer handle only
    /// means anything inside the context that owns it.
    surface: ?core.LayerHandle = null,
    /// How `spawn_in_pane` starts a program, or null on a server that
    /// can't (see `PaneSpawner`). Injected by `Server`.
    spawner: ?*const PaneSpawner = null,
    /// How `start_remote` brings up a remote session, or null on a server
    /// that can't (see `RemoteStarter`). Injected by `Server`.
    remote_starter: ?*const RemoteStarter = null,
    /// Whether this connection came over a remote session's trunk (see
    /// `Origin`). Set by `Server.servePreconnected`; an in-process caller
    /// is local.
    origin: Origin = .local,
    /// The process on the other end of the connection, on the machine
    /// `origin` says it runs on; null when that isn't known. Recorded on
    /// the contexts it creates (`core.Context.creator`).
    client_pid: ?std.posix.pid_t = null,
    /// The encoding this connection's messages arrive in and its responses
    /// go out in (see `wire.Format`). JSON until the server learns
    /// otherwise from the connection's first bytes.
    format: wire.Format = .json,

    pub fn init(ctx: *core.Context) Dispatcher {
        return .{ .ctx = ctx };
    }

    /// Like `init`, but for a dispatcher serving a real socket connection
    /// whose id participates in layer/context/pane ownership (see
    /// `conn_id`). The connection starts in the focused pane, on whatever
    /// context is on screen there. Call under the server's `ctx_mutex` --
    /// it reads the pane table.
    pub fn initForConnection(
        session: *core.Session,
        conn_id: core.ConnId,
        spawner: ?*const PaneSpawner,
        remote_starter: ?*const RemoteStarter,
    ) Dispatcher {
        return .{
            .ctx = session.focusedContext(),
            .session = session,
            .active_ctx = session.focusedContextHandle(),
            .active_pane = session.focusedPaneHandle(),
            .conn_id = conn_id,
            .spawner = spawner,
            .remote_starter = remote_starter,
        };
    }

    /// Keeps `ctx` live: if this connection's `active_ctx` was destroyed
    /// by another owner (`adopt_context` + `destroy_context` elsewhere),
    /// fall back to whatever is on screen *in this connection's own pane*
    /// -- never to another pane's context, which would silently move a
    /// program's output into someone else's rectangle. Runs at the top of
    /// every dispatch, under `ctx_mutex`. A no-op for a sessionless
    /// `Dispatcher`.
    fn syncActiveContext(self: *Dispatcher) void {
        const session = self.session orelse return;
        if (session.contextPtr(self.active_ctx)) |c| {
            self.ctx = c;
            // The window manager may have moved the context to another
            // pane (`move_context`); the connection goes with it, so what
            // it creates from now on lands beside it.
            self.active_pane = c.pane;
            return;
        }
        if (session.panePtr(self.active_pane)) |pane| {
            // The topmost context there this connection may still act on
            // (a full-screen program falling back to the shell context it
            // was started on); failing that the pane's top, which the
            // access gate then keeps it from touching.
            var i = pane.stack.items.len;
            while (i > 0) {
                i -= 1;
                const h = pane.stack.items[i];
                if (!self.mayAccess(h)) continue;
                if (session.contextPtr(h)) |c| {
                    self.enterContext(h, c);
                    return;
                }
            }
            if (session.contextPtr(pane.top())) |c| {
                self.enterContext(pane.top(), c);
                return;
            }
        }
        // This connection's pane is gone too (the manager destroyed it).
        self.active_pane = session.focusedPaneHandle();
        self.enterContext(session.focusedContextHandle(), session.focusedContext());
    }

    /// Moves this connection onto context `target`. Every switch goes
    /// through here because the surface has to be dropped on each one: a
    /// layer handle only means anything inside the context that owns it,
    /// and every context numbers its layers from 1. Kept across a switch,
    /// a program started in a panel (`GLYPHWIRE_LAYER`) would draw its
    /// full-screen context's root calls onto whichever of its own layers
    /// shares the panel's number, and once that context was destroyed and
    /// it fell back to the panel's, onto the panel itself.
    fn enterContext(self: *Dispatcher, target: core.ContextHandle, ctx: *core.Context) void {
        self.active_ctx = target;
        self.ctx = ctx;
        self.surface = null;
    }

    /// Handles one decoded frame body. See `HandleResult`.
    pub fn handle(self: *Dispatcher, alloc: std.mem.Allocator, body: []const u8) !HandleResult {
        const parsed = try codec.parseEnvelope(self.format, alloc, body);
        defer parsed.deinit();
        return self.dispatchEnvelope(alloc, parsed.value);
    }

    /// `handle` for an envelope the caller already decoded -- server.zig
    /// decodes each frame once and needs the `id`/`method` itself to decide
    /// what a failure means.
    pub fn handleEnvelope(self: *Dispatcher, alloc: std.mem.Allocator, envelope: Envelope) !HandleResult {
        return self.dispatchEnvelope(alloc, envelope);
    }

    /// The response to request `req`, in this connection's format.
    /// Only request-kind handlers call it, and `dispatchCatalog` has
    /// already refused one of those sent without an `id`.
    fn reply(self: *const Dispatcher, alloc: std.mem.Allocator, req: Envelope, result: anytype) !HandleResult {
        return .{ .response = try self.responseBody(alloc, req, result) };
    }

    /// `reply`'s body alone, for a handler that also broadcasts and
    /// builds its `HandleResult` itself.
    fn responseBody(self: *const Dispatcher, alloc: std.mem.Allocator, req: Envelope, result: anytype) ![]u8 {
        return codec.response(self.format, alloc, req.id.?, result);
    }

    /// Routes an already-parsed envelope through `dispatchCatalog` and, on
    /// error, records it in the connection's ring when the message was a
    /// notification (`id == null`) and the connection subscribed to
    /// `"error"`. A failed notification is otherwise silent -- no
    /// response, and (unlike a failed request) the connection isn't
    /// severed -- so this is the only place a client can learn about one.
    /// The error still propagates: server.zig / `handleBatch` keep logging
    /// and swallowing it exactly as before. `handleBatch` calls this per
    /// sub-message, so batched notification failures are recorded too.
    fn dispatchEnvelope(self: *Dispatcher, alloc: std.mem.Allocator, envelope: Envelope) !HandleResult {
        return self.dispatchCatalog(alloc, envelope) catch |err| {
            if (envelope.id == null and self.subscriptions.hasStream(.@"error")) {
                self.recordError(envelope.method, err);
            }
            return err;
        };
    }

    /// Records one failed notification into the error ring (see
    /// `Dispatcher.error_ring`). When the ring is full the oldest entry is
    /// dropped and `error_dropped` is bumped. `code` is `@errorName(err)`,
    /// a static string, and `method` is copied into the entry's inline
    /// buffer (truncated at 24 bytes, which no real method name reaches),
    /// so nothing here allocates.
    fn recordError(self: *Dispatcher, method: []const u8, err: anyerror) void {
        self.error_seq += 1;

        const slot = (self.error_ring_start + self.error_ring_len) % error_ring_capacity;
        if (self.error_ring_len == error_ring_capacity) {
            self.error_ring_start = (self.error_ring_start + 1) % error_ring_capacity;
            self.error_dropped += 1;
        } else {
            self.error_ring_len += 1;
        }

        const e = &self.error_ring[slot];
        const n = @min(method.len, e.method_buf.len);
        @memcpy(e.method_buf[0..n], method[0..n]);
        e.method_len = @intCast(n);
        e.code = @errorName(err);
        e.seq = self.error_seq;
    }

    /// The one signature every handler has. `req` is the whole envelope:
    /// a request-kind handler answers through `reply`, which reads its
    /// `id`; a notification-kind one returns `.{}` or a broadcast.
    /// `anyerror` rather than a spelled-out set: handlers raise a mix of
    /// `DispatchError`, decode errors and `Allocator.Error`, and
    /// `dispatchEnvelope` treats them all the same. A plain function
    /// pointer also breaks the `batch` -> `handleBatch` ->
    /// `dispatchEnvelope` -> catalog error-set cycle.
    const Handler = *const fn (*Dispatcher, std.mem.Allocator, Envelope) anyerror!HandleResult;

    /// Whether a method is a request or a notification, which the spec
    /// fixes per method (protocol.md 3.1). Checked once, in
    /// `dispatchCatalog`.
    pub const Kind = enum {
        /// Must carry an `id` (else `NotARequest`) and is answered.
        request,
        /// Never answered; an `id` sent anyway is ignored.
        notification,
        /// `batch` alone: answered only when it carries an `id`.
        request_or_notification,
    };

    /// Who may send a message over a socket. Checked once, in
    /// `dispatchCatalog`, before the handler runs; an in-process caller
    /// (`conn_id` null) passes every check.
    const Access = enum {
        /// Needs access to the connection's current context (see
        /// `attached`), or `ContextAccessDenied`. Every message that
        /// reads, draws on or configures a context: the default.
        context,
        /// Needs nothing. The way in (`create_context`, `attach_context`,
        /// `subscribe`), messages that check their own target
        /// (`destroy_context`, `activate_context`, `adopt_context`), and
        /// ones that touch no context (`sync`, `get_version`, the role
        /// messages). `batch` too, so each sub-message meets its own row.
        open,
        /// Needs the window-manager role, or `NotWindowManager`: the pane
        /// tree, `spawn_in_pane`, the prefix, and synthetic input
        /// (`report_*`), which anyone else could use to type into whatever
        /// has focus. The host's own input comes in-process and never
        /// passes through here.
        manager,
        /// Needs nothing more than `open`, but only from this machine:
        /// `RemoteNotAllowed` over a remote session's trunk (`Origin`).
        /// The window-manager role, since it unlocks `spawn_in_pane` and
        /// synthetic input; a gmux has to run here to manage the window.
        local,
    };

    pub const CatalogEntry = struct {
        kind: Kind,
        access: Access,
        run: Handler,
    };

    /// A catalog row's value, one per `Kind`, so each row reads as what
    /// the method is, then who may send it.
    fn request(access: Access, run: Handler) CatalogEntry {
        return .{ .kind = .request, .access = access, .run = run };
    }

    fn notification(access: Access, run: Handler) CatalogEntry {
        return .{ .kind = .notification, .access = access, .run = run };
    }

    fn requestOrNotification(access: Access, run: Handler) CatalogEntry {
        return .{ .kind = .request_or_notification, .access = access, .run = run };
    }

    /// Every method name the catalog accepts. For the test that holds
    /// `docs/protocol.md` to the catalog, so a message can't ship without
    /// a spec entry.
    pub fn methodNames() []const []const u8 {
        return catalog.keys();
    }

    /// `method`'s catalog row, or null for a name the catalog doesn't
    /// have. For the tests that hold `protocol.Methods` and the spec's
    /// request/notification column to the catalog.
    pub fn catalogEntry(method: []const u8) ?CatalogEntry {
        return catalog.get(method);
    }

    /// Method name -> kind, who may send it, and handler. A compile-time
    /// perfect-hash map, so the method name is looked up once rather than
    /// compared against every name in turn. Adding a message is one row
    /// here, plus its params struct in `protocol.Methods`.
    /// `dispatchEnvelope` (error recording) and `handleBatch` both
    /// route through `dispatchCatalog`, so a batched sub-message and a
    /// standalone one still hit precisely the same handler.
    const catalog = std.StaticStringMap(CatalogEntry).initComptime(.{
        .{ "write_text", notification(.context, handleWriteText) },
        .{ "insert_cells", notification(.context, handleInsertCells) },
        .{ "delete_cells", notification(.context, handleDeleteCells) },
        .{ "move_content", notification(.context, handleMoveContent) },
        .{ "set_property", notification(.context, handleSetProperty) },
        .{ "get_property", request(.context, handleGetProperty) },
        .{ "get_cells", request(.context, handleGetCells) },
        .{ "scroll_view", request(.context, handleScrollView) },
        .{ "create_layer", request(.context, handleCreateLayer) },
        .{ "destroy_layer", notification(.context, handleDestroyLayer) },
        .{ "adopt_layer", notification(.context, handleAdoptLayer) },
        .{ "create_context", request(.open, handleCreateContext) },
        .{ "destroy_context", notification(.open, handleDestroyContext) },
        .{ "activate_context", notification(.open, handleActivateContext) },
        .{ "attach_context", notification(.open, handleAttachContext) },
        .{ "attach_layer", notification(.context, handleAttachLayer) },
        .{ "adopt_context", notification(.open, handleAdoptContext) },
        .{ "set_context_title", notification(.context, handleSetContextTitle) },
        .{ "set_theme", notification(.context, handleSetTheme) },
        .{ "set_divider_style", notification(.context, handleSetDividerStyle) },
        .{ "get_theme", request(.context, handleGetTheme) },
        .{ "list_contexts", request(.context, handleListContexts) },
        .{ "get_version", request(.open, handleGetVersion) },
        .{ "set_window_scrollbar", notification(.context, handleSetWindowScrollbar) },
        .{ "set_caret_layer", notification(.context, handleSetCaretLayer) },
        .{ "set_caret_visible", notification(.context, handleSetCaretVisible) },
        .{ "set_caret_shape", notification(.context, handleSetCaretShape) },
        .{ "set_key_repeat", notification(.context, handleSetKeyRepeat) },
        .{ "request_role", request(.local, handleRequestRole) },
        .{ "join_role", notification(.local, handleJoinRole) },
        .{ "attach_pane", notification(.manager, handleAttachPane) },
        .{ "create_pane", request(.manager, handleCreatePane) },
        .{ "destroy_pane", notification(.manager, handleDestroyPane) },
        .{ "focus_pane", notification(.manager, handleFocusPane) },
        .{ "set_overlay_pane", notification(.manager, handleSetOverlayPane) },
        .{ "create_tree", request(.manager, handleCreateTree) },
        .{ "destroy_tree", notification(.manager, handleDestroyTree) },
        .{ "move_context", notification(.manager, handleMoveContext) },
        .{ "join_pane", request(.manager, handleJoinPane) },
        .{ "spawn_in_pane", request(.manager, handleSpawnInPane) },
        .{ "start_remote", request(.context, handleStartRemote) },
        .{ "stop_remote", notification(.context, handleStopRemote) },
        .{ "set_window_prefix", notification(.manager, handleSetWindowPrefix) },
        .{ "send_window_prefix", notification(.manager, handleSendWindowPrefix) },
        .{ "create_split", request(.open, handleCreateSplit) },
        .{ "destroy_split", notification(.open, handleDestroySplit) },
        .{ "set_split_children", notification(.open, handleSetSplitChildren) },
        .{ "replace_split_child", notification(.open, handleReplaceSplitChild) },
        .{ "get_split", request(.open, handleGetSplit) },
        .{ "set_root_split", notification(.open, handleSetRootSplit) },
        .{ "move_divider", notification(.open, handleMoveDivider) },
        .{ "raise_layer", notification(.context, handleRaiseLayer) },
        .{ "lower_layer", notification(.context, handleLowerLayer) },
        .{ "report_key", notification(.manager, handleReportKey) },
        .{ "report_text", notification(.manager, handleReportText) },
        .{ "report_mouse_button", notification(.manager, handleReportMouseButton) },
        .{ "report_mouse_move", notification(.manager, handleReportMouseMove) },
        .{ "subscribe", request(.open, handleSubscribe) },
        .{ "get_input_state", request(.context, handleGetInputState) },
        .{ "get_image_info", request(.context, handleGetImageInfo) },
        .{ "destroy_image", notification(.context, handleDestroyImage) },
        .{ "draw_image", notification(.context, handleDrawImage) },
        .{ "draw_icon", notification(.context, handleDrawIcon) },
        .{ "tag_metadata", notification(.context, handleTagMetadata) },
        .{ "clear", notification(.context, handleClear) },
        .{ "set_bg", notification(.context, handleSetBg) },
        .{ "set_fg", notification(.context, handleSetFg) },
        .{ "set_underline", notification(.context, handleSetUnderline) },
        .{ "get_cell_metrics", request(.context, handleGetCellMetrics) },
        .{ "get_display_options", request(.open, handleGetDisplayOptions) },
        .{ "create_metadata", request(.context, handleCreateMetadata) },
        .{ "destroy_metadata", notification(.context, handleDestroyMetadata) },
        .{ "get_metadata", request(.context, handleGetMetadata) },
        .{ "find_metadata", request(.context, handleFindMetadata) },
        .{ "create_table", request(.context, handleCreateTable) },
        .{ "destroy_table", notification(.context, handleDestroyTable) },
        .{ "table_set_rows", notification(.context, handleTableSetRows) },
        .{ "table_set_sort", notification(.context, handleTableSetSort) },
        .{ "table_set_style", notification(.context, handleTableSetStyle) },
        .{ "table_get_state", request(.context, handleTableGetState) },
        .{ "create_outline", request(.context, handleCreateOutline) },
        .{ "destroy_outline", notification(.context, handleDestroyOutline) },
        .{ "outline_set_nodes", notification(.context, handleOutlineSetNodes) },
        .{ "outline_set_collapsed", notification(.context, handleOutlineSetCollapsed) },
        .{ "outline_set_all_collapsed", notification(.context, handleOutlineSetAllCollapsed) },
        .{ "outline_set_style", notification(.context, handleOutlineSetStyle) },
        .{ "outline_get_state", request(.context, handleOutlineGetState) },
        .{ "create_rect", request(.context, handleCreateRect) },
        .{ "update_rect", notification(.context, handleUpdateRect) },
        .{ "destroy_rect", notification(.context, handleDestroyRect) },
        .{ "set_drop_target", notification(.context, handleSetDropTarget) },
        .{ "start_drag", notification(.context, handleStartDrag) },
        .{ "create_nine_patch", request(.context, handleCreateNinePatch) },
        .{ "update_nine_patch", notification(.context, handleUpdateNinePatch) },
        .{ "destroy_nine_patch", notification(.context, handleDestroyNinePatch) },
        .{ "set_selection", notification(.context, handleSetSelection) },
        .{ "update_selection", notification(.context, handleUpdateSelection) },
        .{ "clear_selection", notification(.context, handleClearSelection) },
        .{ "get_selection", request(.context, handleGetSelection) },
        .{ "get_selection_text", request(.context, handleGetSelectionText) },
        .{ "toggle_highlight", request(.context, handleToggleHighlight) },
        .{ "activate_at", request(.context, handleActivateAt) },
        .{ "set_highlight", request(.context, handleSetHighlight) },
        .{ "clear_highlight", request(.context, handleClearHighlight) },
        .{ "get_highlight", request(.context, handleGetHighlight) },
        .{ "set_clipboard", notification(.context, handleSetClipboard) },
        .{ "get_clipboard", request(.context, handleGetClipboard) },
        .{ "get_errors", request(.open, handleGetErrors) },
        .{ "sync", request(.open, handleSync) },
        .{ "batch", requestOrNotification(.open, handleBatch) },
    });

    /// Looks the method up in `catalog` and runs its handler. Split from
    /// `handle` so a batched sub-message and a standalone one hit
    /// precisely the same handler.
    fn dispatchCatalog(self: *Dispatcher, alloc: std.mem.Allocator, envelope: Envelope) !HandleResult {
        self.syncActiveContext();
        const entry = catalog.get(envelope.method) orelse return DispatchError.UnknownMethod;
        if (entry.kind == .request and envelope.id == null) return DispatchError.NotARequest;
        switch (entry.access) {
            .context => if (!self.attached()) return DispatchError.ContextAccessDenied,
            .open => {},
            .manager => if (self.conn_id != null) {
                _ = try self.requireManager();
            },
            .local => if (self.origin != .local) return DispatchError.RemoteNotAllowed,
        }
        const result = try entry.run(self, alloc, envelope);
        // A notification sent with an `id` still runs, but is never
        // answered (protocol.md 3.1).
        std.debug.assert(entry.kind != .notification or result.response == null);
        return result;
    }

    /// A `batch` sub-message method that can't run inside a batch,
    /// regardless of params: another `batch` (nesting is disallowed) or
    /// `load_image` / `update_image` (handled by their own pre-dispatch
    /// path in server.zig because of the binary side-channel payload --
    /// they have no branch in `dispatchEnvelope` at all). Everything else
    /// in the catalog is allowed; a sub-message that happens to produce a
    /// `broadcast` (`report_key`, `scroll_view`, ...) still applies its
    /// state change, but the broadcast is dropped -- see `handleBatch`.
    ///
    /// `destroy_image` is *not* on this list: it carries no payload, so
    /// it batches like any other notification -- which is what lets a
    /// client clear a region and release the image it held in one frame.
    fn batchSubMethodInvalid(method: []const u8) bool {
        return std.mem.eql(u8, method, "batch") or
            std.mem.eql(u8, method, "load_image") or
            std.mem.eql(u8, method, "update_image");
    }

    /// `batch`: applies an ordered list of sub-messages in one go. The
    /// whole batch runs under the single `ctx_mutex` hold server.zig
    /// already takes for this outer message, so nothing renders a
    /// half-updated grid partway through -- the motivating fix for
    /// glyphwire-ls's listing visibly painting itself one row at a time.
    ///
    /// Best-effort, matching how server.zig already treats a standalone
    /// notification's dispatch error: a sub-message that fails to parse,
    /// names a batch-invalid method, or errors in its handler is logged
    /// and skipped, and the rest of the batch still runs. The batch is
    /// atomic only in the "one render" sense, not all-or-nothing -- core
    /// has no transaction/rollback support.
    ///
    /// `outer_id` present (request form): the response is
    /// `{responses: [<response object>, ...]}`, one element per
    /// sub-message that carried an `id` and whose handler produced a
    /// response, in order. Each element is a complete JSON-RPC response
    /// object (`{jsonrpc, id, result}`) carrying that sub-message's own
    /// `id`, so a caller correlates by matching ids (a missing id means
    /// that sub-message was a notification, or it failed). `outer_id`
    /// absent (notification form): no response at all; any response a
    /// sub-request produced is dropped with a warning.
    ///
    /// The return set is spelled out (`anyerror`) rather than inferred, to
    /// break the inferred-error-set cycle with `dispatchEnvelope`: every
    /// error `dispatchEnvelope` can raise is caught per sub-message below,
    /// so this function only ever surfaces its own params parse /
    /// allocation failures.
    fn handleBatch(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const outer_id = req.id;
        const parsed = try codec.parseBatchMessages(alloc, req.params);
        defer parsed.deinit();

        // Each sub-response stays as the body its handler encoded; the
        // reply splices them in rather than decoding them back into a
        // tree to re-encode (what made a 1000-request batch slow).
        var responses: std.ArrayList([]u8) = .empty;
        defer {
            for (responses.items) |r| alloc.free(r);
            responses.deinit(alloc);
        }
        // Any sub-message that reshaped the pane tree makes the whole
        // batch one that did: the caller's `applyPaneLayout` is what sends
        // the affected programs their `resize`. Dropped, a batched pane
        // edit (gmux's rotate) moved panes on screen -- the host re-lays
        // out on `pane_layout_gen` alone -- while the programs inside kept
        // drawing at their old size.
        var panes_changed = false;

        self.in_batch = true;
        self.layout_owed = false;
        defer self.in_batch = false;

        for (parsed.value) |msg| {
            const sub = codec.parseEnvelopeFrom(alloc, msg) catch |err| {
                std.log.warn("glyphwire: batch sub-message parse failed: {t}", .{err});
                continue;
            };
            defer sub.deinit();

            if (batchSubMethodInvalid(sub.value.method)) {
                std.log.warn("glyphwire: batch sub-message '{s}' is not allowed in a batch, skipped", .{sub.value.method});
                continue;
            }

            const result = self.dispatchEnvelope(alloc, sub.value) catch |err| {
                std.log.warn("glyphwire: batch sub-message '{s}' failed: {t}", .{ sub.value.method, err });
                continue;
            };
            panes_changed = panes_changed or result.panes_changed;

            if (result.broadcast) |b| {
                alloc.free(b.body);
                std.log.warn("glyphwire: broadcast from batched '{s}' dropped", .{sub.value.method});
            }
            if (result.broadcast_after) |b| alloc.free(b.body);

            if (result.response) |resp| {
                if (outer_id == null) {
                    alloc.free(resp);
                    std.log.warn("glyphwire: response from batched '{s}' dropped (notification-form batch)", .{sub.value.method});
                    continue;
                }
                responses.append(alloc, resp) catch |err| {
                    alloc.free(resp);
                    return err;
                };
            }
        }

        // The split edits' one `layout`, collected now that every edit
        // has landed. Against the context the batch ended on: one that
        // switched contexts partway leaves the earlier one's rects owed,
        // sent with that context's next layout.
        self.in_batch = false;
        var layout: ?Broadcast = null;
        if (self.layout_owed) {
            self.layout_owed = false;
            layout = (try self.relayout(alloc)).broadcast;
        }
        errdefer if (layout) |b| alloc.free(b.body);

        const id = outer_id orelse return .{ .panes_changed = panes_changed, .broadcast = layout };
        return .{
            .response = try codec.batchResponse(self.format, alloc, id, responses.items),
            .broadcast = layout,
            .panes_changed = panes_changed,
        };
    }

    /// Handles a `load_image` / `update_image` request's JSON header once
    /// its binary payload has already been read off the wire by the caller
    /// (see server.zig's `serveConnection`, which special-cases these
    /// methods instead of routing them through `handle` — the payload
    /// isn't a normal frame `handle` can see). Stores `raw_bytes` and
    /// returns the response frame for `hdr.id`.
    ///
    /// `update_image` (a non-null `hdr.target`) answers with the same
    /// handle it was given, so a caller can use one response shape for
    /// both and a page reader's update loop reads like its first load.
    pub fn handleLoadImage(self: *Dispatcher, alloc: std.mem.Allocator, hdr: LoadImageHeader, raw_bytes: []const u8) ![]u8 {
        // Past `dispatchCatalog`, so it meets the access gate here.
        self.syncActiveContext();
        if (!self.attached()) return DispatchError.ContextAccessDenied;
        // Measured here as well as in `Context.loadImageFrom`, to refuse an
        // image the host would choke decoding before it is stored. The
        // in-process loaders (the icon catalog) don't come through here:
        // their art is the host's own.
        const info = try core.imageDimensions(hdr.format, raw_bytes);
        const limits: core.ImageLimits = if (self.session) |s| s.image_limits else .{};
        if (!limits.allows(info)) return DispatchError.ImageTooLarge;
        const image_handle = if (hdr.target) |target| blk: {
            try self.ctx.updateImage(target, hdr.format, raw_bytes);
            break :blk target;
        } else try self.ctx.loadImageFrom(hdr.format, raw_bytes, self.conn_id);

        // Reclaim scrollback images now that this call has grown the
        // session's image footprint -- see `Session.sweepImages`. Best
        // effort: a sweep that can't allocate its mark set is not a
        // reason to fail an otherwise successful load.
        if (self.session) |session| {
            _ = session.sweepImagesIfOverBudget(core.default_image_sweep_budget) catch |err| {
                std.log.warn("glyphwire: image sweep failed: {t}", .{err});
            };
        }
        return try codec.response(self.format, alloc, hdr.id, protocol.LoadImageResult{ .handle = image_handle });
    }

    /// `destroy_image`: releases a loaded image's bytes. A notification,
    /// like every other `destroy_*` — see `handleDestroyImage`'s
    /// registration below.
    fn handleDestroyImage(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.ImageInfoParams, alloc, req.params);
        defer parsed.deinit();
        try self.ctx.destroyImage(parsed.value.handle);
        return .{};
    }

    /// Resolves a wire-level `layer` field to its `Layer` -- shared by
    /// every layer-scoped handler below. An omitted `layer` means this
    /// connection's *surface*: the root layer, unless the connection said
    /// otherwise with `attach_layer` (see `surface`).
    ///
    /// A surface that no longer resolves -- the host destroyed the panel
    /// this connection was drawing in -- falls back to root rather than
    /// failing every message from here on. The client is still alive and
    /// still has a context; it has simply lost its corner of it.
    fn resolveLayer(self: *Dispatcher, layer: ?core.LayerHandle) !*core.Layer {
        return self.ctx.layerPtr(self.surfaceOr(layer)) orelse DispatchError.UnknownLayer;
    }

    /// The same substitution as a wire handle, for the handlers that hand
    /// an optional handle to a `Context` method rather than resolving a
    /// `*Layer` themselves (`set_property`, the table and rect calls):
    /// an omitted `layer` is this connection's surface. A surface that
    /// has been destroyed is forgotten here too, so one dead panel
    /// doesn't poison every later message.
    fn surfaceOr(self: *Dispatcher, layer: ?core.LayerHandle) ?core.LayerHandle {
        if (layer) |explicit| return explicit;
        const s = self.surface orelse return null;
        if (self.ctx.layerPtr(s) != null) return s;
        self.surface = null;
        return null;
    }

    /// Validates an optional `metadata_id` param against `Context.metadata`
    /// before it's stored on a cell (`write_text`/`draw_icon`), the same
    /// "fail loud on a bad handle at the point of use" treatment
    /// `UnknownImage`/`UnknownIcon`/`UnknownLayer` already get -- catches a
    /// typo'd or already-`destroy_metadata`'d id immediately rather than
    /// silently tagging a cell with a dangling reference. `null` (the
    /// field omitted) passes through untouched.
    fn resolveMetadata(self: *Dispatcher, id: ?core.MetadataHandle) !?core.MetadataHandle {
        if (id) |m| {
            if (self.ctx.metadataJson(m) == null) return DispatchError.UnknownMetadata;
        }
        return id;
    }

    fn handleWriteText(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.WriteTextParams, alloc, req.params);
        defer parsed.deinit();
        const p = parsed.value;
        const layer = try self.resolveLayer(p.layer);

        const transparent_bg = p.transparent_bg orelse false;
        const fg = try resolveFg(p.fg);
        const bg = try resolveBg(p.bg, transparent_bg);
        const metadata_id = try self.resolveMetadata(p.metadata_id);
        const scale = try parseTextScale(p.scale);
        const underline = try parseUnderline(p.underline, p.underline_color);
        const strikethrough = p.strikethrough orelse false;

        // Everything is validated into runs before the cursor moves, so a
        // bad span can't leave the write half-applied.
        var one: [1]core.Layer.TextRun = undefined;
        const runs: []const core.Layer.TextRun = if (p.text) |text| blk: {
            if (p.spans != null) return DispatchError.InvalidSpans;
            one[0] = .{ .text = text, .fg = fg, .bg = bg, .metadata_id = metadata_id, .scale = scale, .underline = underline, .strikethrough = strikethrough };
            break :blk &one;
        } else if (p.spans) |spans| blk: {
            const out = try alloc.alloc(core.Layer.TextRun, spans.len);
            errdefer alloc.free(out);
            for (spans, out) |s, *r| {
                r.* = .{
                    .text = s.text,
                    .fg = if (s.fg != null) try resolveFg(s.fg) else fg,
                    .bg = if (s.bg != null or s.transparent_bg != null)
                        try resolveBg(s.bg orelse p.bg, s.transparent_bg orelse transparent_bg)
                    else
                        bg,
                    .metadata_id = if (s.metadata_id != null) try self.resolveMetadata(s.metadata_id) else metadata_id,
                    .scale = if (s.scale != null) try parseTextScale(s.scale) else scale,
                    // Per field, not as a pair: a span that names a style
                    // and leaves the colour off means "this style, the
                    // message's colour", which is how one underlined
                    // colour serves a row of several marked spans.
                    .underline = if (s.underline != null or s.underline_color != null)
                        try parseUnderline(s.underline orelse p.underline, s.underline_color orelse p.underline_color)
                    else
                        underline,
                    .strikethrough = s.strikethrough orelse strikethrough,
                };
            }
            break :blk out;
        } else return DispatchError.InvalidSpans;
        defer if (p.spans != null) alloc.free(runs);

        if (p.row != null or p.col != null) {
            const anchor = resolveAnchor(layer, p.row, p.col);
            layer.setProperty(.{ .cursor = .{ .row = anchor.row, .col = anchor.col } });
        }
        try layer.writeRuns(runs, .{
            .max_cols = p.max_cols,
            .pad = p.pad orelse false,
            .pad_fg = fg,
            .pad_bg = bg,
            .pad_metadata_id = metadata_id,
            .selectable = p.selectable orelse true,
            .masked = p.masked orelse false,
            .copy_text = p.copy_text,
            .line_join = if (p.line_join) |name| blk: {
                const j = std.meta.stringToEnum(core.LineJoin, name) orelse return DispatchError.InvalidLineJoin;
                // `wrap` is VT autowrap's internal mark (see `core.LineJoin`),
                // placed on the last column rather than the last glyph; a
                // client asking for it would get neither meaning right.
                if (j == .wrap) return DispatchError.InvalidLineJoin;
                break :blk j;
            } else .newline,
        });

        // An OSC 52 clipboard write the text carried: onto the session
        // clipboard, which glyphwire-host mirrors to the OS. A
        // sessionless dispatcher has no clipboard, so it's dropped.
        if (layer.takeClipboard()) |text| {
            defer layer.alloc.free(text);
            if (self.session) |session| try session.setClipboard(text);
        }

        // A terminal query the text carried (`CSI 6n` / DA / DECRQM):
        // hand the reply bytes to `"terminal"` subscribers -- glyphwire-
        // shell writes them to the pty master. See `core.Layer.takeReply`.
        if (layer.takeReply()) |bytes| {
            const body = try rpc.terminalReplyNotification(alloc, bytes);
            return .{ .broadcast = .{ .event = .terminal_reply, .body = body } };
        }
        return .{};
    }

    fn handleInsertCells(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.CellCountParams, alloc, req.params);
        defer parsed.deinit();
        const layer = try self.resolveLayer(parsed.value.layer);
        layer.insertCells(parsed.value.count);
        return .{};
    }

    fn handleDeleteCells(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.CellCountParams, alloc, req.params);
        defer parsed.deinit();
        const layer = try self.resolveLayer(parsed.value.layer);
        layer.deleteCells(parsed.value.count);
        return .{};
    }

    /// `move_content`: shifts a band of a layer's content grid vertically
    /// in place (`Layer.moveContent` -> `scrollRange`) so a client-
    /// scrolled pane can scroll without retransmitting every visible row.
    /// A notification -- the shift is best-effort and batchable next to
    /// the follow-up redraw of the newly-exposed band.
    fn handleMoveContent(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.MoveContentParams, alloc, req.params);
        defer parsed.deinit();
        const p = parsed.value;
        const layer = try self.resolveLayer(p.layer);
        const dir: core.Layer.ScrollDir = if (p.direction) |d|
            (std.meta.stringToEnum(core.Layer.ScrollDir, d) orelse return DispatchError.InvalidMoveDirection)
        else
            .up;
        layer.moveContent(p.top, p.bot, p.count, dir);
        return .{};
    }

    fn handleSetProperty(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.PropertyParams, alloc, req.params);
        defer parsed.deinit();
        const p = parsed.value;
        // The bag's defaults -- see `protocol.PropertyParams`.
        const row = p.row orelse 0;
        const col = p.col orelse 0;
        const cols = p.cols orelse 0;
        const rows = p.rows orelse 0;
        const enabled = p.enabled orelse false;

        const value: core.PropertyValue = if (std.mem.eql(u8, p.property, "cursor"))
            .{ .cursor = .{ .row = row, .col = col } }
        else if (std.mem.eql(u8, p.property, "position"))
            .{ .position = .{ .x = p.x orelse 0, .y = p.y orelse 0 } }
        else if (std.mem.eql(u8, p.property, "cell_position"))
            .{ .cell_position = .{ .row = row, .col = col } }
        else if (std.mem.eql(u8, p.property, "size"))
            .{ .size = .{ .cols = cols, .rows = rows } }
        else if (std.mem.eql(u8, p.property, "visibility"))
            .{ .visibility = p.visible orelse true }
        else if (std.mem.eql(u8, p.property, "opacity"))
            .{ .opacity = p.value orelse 1.0 }
        else if (std.mem.eql(u8, p.property, "viewport"))
            .{ .viewport = .{ .cols = cols, .rows = rows } }
        else if (std.mem.eql(u8, p.property, "scroll_offset"))
            .{ .scroll_offset = .{ .row = row, .col = col } }
        else if (std.mem.eql(u8, p.property, "scrollbars"))
            // The other four `ScrollbarState` fields are derived, so
            // whatever a client sends for them is ignored -- see
            // `core.PropertyName.scrollbars`.
            .{ .scrollbars = .{
                .vertical = p.vertical orelse false,
                .horizontal = p.horizontal orelse false,
                .row = 0,
                .col = 0,
                .max_row = 0,
                .max_col = 0,
            } }
        else if (std.mem.eql(u8, p.property, "content_extent"))
            .{ .content_extent = .{ .cols = cols, .rows = rows } }
        else if (std.mem.eql(u8, p.property, "scroll_mode"))
            .{ .scroll_mode = std.meta.stringToEnum(core.ScrollMode, p.mode orelse "") orelse
                return DispatchError.InvalidScrollMode }
        else if (std.mem.eql(u8, p.property, "background"))
            .{ .background = try optColorFromJson(p.color) }
        else if (std.mem.eql(u8, p.property, "pty_mode"))
            .{ .pty_mode = enabled }
        else if (std.mem.eql(u8, p.property, "mouse_select"))
            .{ .mouse_select = enabled }
        else if (std.mem.eql(u8, p.property, "mouse_report"))
            .{ .mouse_report = enabled }
        else if (std.mem.eql(u8, p.property, "shadow"))
            .{ .shadow = if (p.shadow) |sh| try sh.toCore() else null }
        else if (std.mem.eql(u8, p.property, "selection_flow"))
            // `mode` omitted means horizontal, so `{}` resets it; `cols`
            // omitted (0) is one wide character's two cells.
            .{ .selection_flow = .{
                .mode = std.meta.stringToEnum(core.SelectionFlow.Mode, p.mode orelse "horizontal") orelse
                    return DispatchError.InvalidSelectionFlow,
                .column_cols = if (cols == 0) 2 else cols,
                .origin_col = col,
            } }
        else if (std.mem.eql(u8, p.property, "resize_edge"))
            .{ .resize_edge = std.meta.stringToEnum(core.ResizeEdge, p.edge orelse "none") orelse
                return DispatchError.InvalidResizeEdge }
        else if (std.mem.eql(u8, p.property, "reflow"))
            .{ .reflow = .{ .enabled = enabled, .floor = p.row } }
        else
            return DispatchError.UnknownProperty;

        // `Context.setLayerProperty` (not `Layer`'s own) owns the root
        // guards, the cell-metric resolution and `size`'s reallocation.
        self.ctx.setLayerProperty(self.surfaceOr(p.layer), value) catch |err| return switch (err) {
            error.UnknownLayer => DispatchError.UnknownLayer,
            error.ReadOnlyProperty => DispatchError.ReadOnlyProperty,
            error.WrongScrollMode => DispatchError.WrongScrollMode,
            error.UnknownProperty => DispatchError.UnknownProperty,
            // Answered as invalid params (`errorCode`'s default): the
            // client asked for a size no layer can have.
            error.EmptyLayer, error.LayerTooLarge => |e| e,
            error.OutOfMemory => error.OutOfMemory,
        };
        return .{};
    }

    fn handleGetProperty(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.PropertyParams, alloc, req.params);
        defer parsed.deinit();
        const p = parsed.value;

        // `profile` is a host-wide diagnostic, not a per-layer property:
        // no `layer`, and it is answered straight from the session
        // snapshot glyphwire-host refreshes each frame under `ctx_mutex`
        // (see src/profiler.zig, host/profiler.zig). `active` is false
        // whenever the host isn't profiling.
        if (std.mem.eql(u8, p.property, "profile")) {
            const snap: core.ProfileSnapshot = if (self.session) |s| s.profile else .{};
            const View = struct {
                active: bool,
                fps: f32,
                skips_per_sec: f32,
                phases: []const core.ProfilePhase,
                counters: []const core.ProfileCount,
            };
            return self.reply(alloc, req, View{
                .active = snap.active,
                .fps = snap.fps,
                .skips_per_sec = snap.skips_per_sec,
                .phases = snap.phaseSlice(),
                .counters = snap.counterSlice(),
            });
        }

        const layer = try self.resolveLayer(p.layer);

        if (std.mem.eql(u8, p.property, "cursor")) {
            const cursor = layer.getProperty(.cursor).cursor;
            return self.reply(alloc, req, protocol.CursorResult{ .row = cursor.row, .col = cursor.col });
        } else if (std.mem.eql(u8, p.property, "revision")) {
            const revision = layer.getProperty(.revision).revision;
            return self.reply(alloc, req, protocol.RevisionResult{ .revision = revision });
        } else if (std.mem.eql(u8, p.property, "position")) {
            const pos = layer.getProperty(.position).position;
            return self.reply(alloc, req, protocol.PositionResult{ .x = pos.x, .y = pos.y });
        } else if (std.mem.eql(u8, p.property, "cell_position")) {
            // Needs the session's cell metrics, so it goes through the
            // context rather than the resolved layer -- see
            // `core.Context.getLayerProperty`.
            const value = self.ctx.getLayerProperty(self.surfaceOr(p.layer), .cell_position) catch
                return DispatchError.UnknownLayer;
            const cell = value.cell_position;
            return self.reply(alloc, req, protocol.CellPositionResult{ .row = cell.row, .col = cell.col });
        } else if (std.mem.eql(u8, p.property, "visibility")) {
            const visible = layer.getProperty(.visibility).visibility;
            return self.reply(alloc, req, protocol.VisibilityResult{ .visible = visible });
        } else if (std.mem.eql(u8, p.property, "viewport")) {
            const vp = layer.getProperty(.viewport).viewport;
            return self.reply(alloc, req, protocol.SizeResult{ .cols = vp.cols, .rows = vp.rows });
        } else if (std.mem.eql(u8, p.property, "scroll_offset")) {
            const off = layer.getProperty(.scroll_offset).scroll_offset;
            const max = layer.maxScroll();
            return self.reply(alloc, req, protocol.ScrollOffsetResult{
                .row = off.row,
                .col = off.col,
                .max_row = max.row,
                .max_col = max.col,
            });
        } else if (std.mem.eql(u8, p.property, "scrollbars")) {
            const sb = layer.getProperty(.scrollbars).scrollbars;
            return self.reply(alloc, req, protocol.ScrollbarsResult{
                .vertical = sb.vertical,
                .horizontal = sb.horizontal,
                .row = sb.row,
                .col = sb.col,
                .max_row = sb.max_row,
                .max_col = sb.max_col,
            });
        } else if (std.mem.eql(u8, p.property, "size")) {
            const sz = layer.getProperty(.size).size;
            return self.reply(alloc, req, protocol.SizeResult{ .cols = sz.cols, .rows = sz.rows });
        } else if (std.mem.eql(u8, p.property, "content_extent")) {
            const ce = layer.getProperty(.content_extent).content_extent;
            return self.reply(alloc, req, protocol.SizeResult{ .cols = ce.cols, .rows = ce.rows });
        } else if (std.mem.eql(u8, p.property, "scroll")) {
            const sc = layer.getProperty(.scroll).scroll;
            return self.reply(alloc, req, protocol.ScrollResult{ .offset = sc.offset, .max = sc.max });
        } else if (std.mem.eql(u8, p.property, "scroll_mode")) {
            const mode = layer.getProperty(.scroll_mode).scroll_mode;
            return self.reply(alloc, req, protocol.ScrollModeResult{ .mode = @tagName(mode) });
        } else if (std.mem.eql(u8, p.property, "background")) {
            const bg: ?protocol.Color = if (layer.getProperty(.background).background) |c|
                colorToJson(c)
            else
                null;
            return self.reply(alloc, req, protocol.BackgroundResult{ .color = bg });
        } else if (std.mem.eql(u8, p.property, "pty_mode")) {
            const on = layer.getProperty(.pty_mode).pty_mode;
            return self.reply(alloc, req, protocol.PtyModeResult{ .enabled = on });
        } else if (std.mem.eql(u8, p.property, "mouse_select")) {
            const on = layer.getProperty(.mouse_select).mouse_select;
            return self.reply(alloc, req, protocol.PtyModeResult{ .enabled = on });
        } else if (std.mem.eql(u8, p.property, "mouse_report")) {
            const on = layer.getProperty(.mouse_report).mouse_report;
            return self.reply(alloc, req, protocol.PtyModeResult{ .enabled = on });
        } else if (std.mem.eql(u8, p.property, "opacity")) {
            const v = layer.getProperty(.opacity).opacity;
            return self.reply(alloc, req, protocol.OpacityResult{ .value = v });
        } else if (std.mem.eql(u8, p.property, "shadow")) {
            const sh: ?protocol.ShadowWire = if (layer.getProperty(.shadow).shadow) |v| protocol.ShadowWire.fromCore(v) else null;
            return self.reply(alloc, req, protocol.ShadowResult{ .shadow = sh });
        } else if (std.mem.eql(u8, p.property, "selection_flow")) {
            const f = layer.getProperty(.selection_flow).selection_flow;
            return self.reply(alloc, req, protocol.SelectionFlowResult{ .mode = @tagName(f.mode), .cols = f.column_cols, .col = f.origin_col });
        } else if (std.mem.eql(u8, p.property, "resize_edge")) {
            const e = layer.getProperty(.resize_edge).resize_edge;
            return self.reply(alloc, req, protocol.ResizeEdgeResult{ .edge = @tagName(e) });
        } else if (std.mem.eql(u8, p.property, "reflow")) {
            const r = layer.getProperty(.reflow).reflow;
            return self.reply(alloc, req, protocol.ReflowResult{ .enabled = r.enabled, .row = r.floor });
        }
        return DispatchError.UnknownProperty;
    }

    /// `create_layer`: allocates a fresh layer parented to the root (see
    /// `Context.createLayer`) and returns its handle. When this dispatcher
    /// serves a real connection (`conn_id` set), that connection is
    /// recorded as the layer's first owner, so the layer is culled if the
    /// connection later closes without destroying it (see
    /// `Context.removeConnectionOwnership`).
    fn handleCreateLayer(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.CreateLayerParams, alloc, req.params);
        defer parsed.deinit();
        const p = parsed.value;

        const layer_handle = try self.ctx.createLayer(p.width, p.height, p.scrollback_rows);
        // A layer its creator doesn't own can't be destroyed by anyone and
        // would leak, so a failed ownership record undoes the create.
        errdefer self.ctx.destroyLayer(layer_handle) catch {};
        if (self.conn_id) |cid| try self.ctx.addLayerOwner(layer_handle, cid);
        return self.reply(alloc, req, protocol.CreateLayerResult{ .handle = layer_handle });
    }

    /// `destroy_layer`: frees a layer and drops it from compositing (see
    /// `Context.destroyLayer`). Errors (an unknown handle, or the root's)
    /// surface as `DispatchError.UnknownLayer` via `core.LayerError`'s own
    /// single member. When this dispatcher serves a real connection, that
    /// connection must own the layer (created it, or `adopt_layer`'d it) --
    /// otherwise `DispatchError.LayerPermissionDenied`, which server.zig
    /// logs and drops without touching the layer. An in-process caller
    /// (`conn_id` null) bypasses the check.
    fn handleDestroyLayer(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.DestroyLayerParams, alloc, req.params);
        defer parsed.deinit();
        const layer_handle = parsed.value.layer;
        if (self.conn_id) |cid| {
            // An unknown handle falls through to the UnknownLayer path
            // below rather than being reported as a permission problem.
            if (self.ctx.layers.contains(layer_handle) and !self.ctx.layerHasOwner(layer_handle, cid))
                return DispatchError.LayerPermissionDenied;
        }
        self.ctx.destroyLayer(layer_handle) catch return DispatchError.UnknownLayer;
        return .{};
    }

    /// `adopt_layer`: adds this connection to `layer`'s owner set, so the
    /// layer survives its original creator disconnecting as long as this
    /// connection stays up, and this connection may itself `destroy_layer`
    /// it. Errors `UnknownLayer` for an unknown or root handle. A no-op
    /// for an in-process caller (`conn_id` null) -- it owns nothing and
    /// needs no ownership to act.
    fn handleAdoptLayer(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.AdoptLayerParams, alloc, req.params);
        defer parsed.deinit();
        if (self.conn_id) |cid| {
            self.ctx.addLayerOwner(parsed.value.layer, cid) catch return DispatchError.UnknownLayer;
        }
        return .{};
    }

    // ── Contexts ────────────────────────────────────────────────────────

    /// The `context` broadcast (`{context, cols, rows}`) every
    /// context-management message ends with, naming whatever context is
    /// visible now and the size of its root layer -- so a subscriber can
    /// tell "I'm on screen" from "I've been backgrounded" without a
    /// follow-up request. Sessionless dispatchers never get here (the
    /// handlers reject those before building it).
    fn contextBroadcast(self: *Dispatcher, alloc: std.mem.Allocator) !HandleResult {
        const session = self.session.?;
        const visible = session.focusedContext();
        const body = try rpc.contextNotification(
            alloc,
            session.focusedContextHandle(),
            visible.root.width,
            visible.root.height,
        );
        return .{ .broadcast = .{ .event = .context, .body = body } };
    }

    /// `create_context`: a fresh independent context (see `core.Session`),
    /// shown immediately. Retargets this connection onto it -- every
    /// later `layer?`-scoped message from this connection now resolves
    /// against the new context, not the shell's. The connection is
    /// recorded as first owner, so the context (and everything in it) is
    /// culled if the connection closes without `destroy_context`.
    fn handleCreateContext(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const session = self.session orelse return DispatchError.NoContextSession;
        const parsed = try parseParams(protocol.CreateContextParams, alloc, req.params);
        defer parsed.deinit();
        const p = parsed.value;

        // Into *this connection's* pane. That is what makes a pane a
        // sequestered host: a full-screen program inside a pane covers the
        // pane, not the window, without knowing panes exist.
        const scrollback_rows = if (p.default_scrollback) session.rootContext().root.scrollback_rows else p.scrollback_rows;
        const place: core.Session.StackPlace = if (p.behind) .behind else .top;
        const new_handle = session.createContextAt(self.active_pane, p.width, p.height, scrollback_rows, place) catch |err| switch (err) {
            error.UnknownPane => return DispatchError.UnknownPane,
            else => |e| return e,
        };
        // Until the switch below, a failure undoes the create: a context
        // its creator isn't a member of answers every later message with
        // `ContextAccessDenied` and is never culled on disconnect.
        {
            errdefer session.destroyContext(new_handle) catch {};
            if (self.conn_id) |cid| try session.addContextOwner(new_handle, cid);
            const new_ctx = session.contextPtr(new_handle).?;
            new_ctx.creator = .{ .pid = self.client_pid, .remote = self.remoteSession() };
            new_ctx.window_scrollbar = p.window_scrollbar;
            if (p.title) |t| try new_ctx.setTitle(t);
        }
        self.enterContext(new_handle, session.contextPtr(new_handle).?);

        var result = try self.contextBroadcast(alloc);
        result.response = try self.responseBody(alloc, req, protocol.CreateContextResult{
            .context = new_handle,
            .token = &self.ctx.token,
        });
        return result;
    }

    /// `destroy_context`: frees a context and everything in it, dropping
    /// it from the visibility stack (if it was visible, the context under
    /// it becomes visible -- the alt-screen auto-restore). Ownership-
    /// checked exactly like `destroy_layer`: honored only from a
    /// connection that owns the context (`ContextPermissionDenied`
    /// otherwise, logged and dropped by server.zig). The root context
    /// reports `RootContextImmutable`. An in-process caller bypasses the
    /// check.
    fn handleDestroyContext(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const session = self.session orelse return DispatchError.NoContextSession;
        const parsed = try parseParams(protocol.ContextHandleParams, alloc, req.params);
        defer parsed.deinit();
        const target = parsed.value.context;

        if (self.conn_id) |cid| {
            // A pane's base context falls through to
            // `RootContextImmutable` below rather than being reported as a
            // permission problem (it's in `contexts` but never owned).
            if (!session.isBaseContext(target) and
                session.contexts.contains(target) and
                !session.contextHasOwner(target, cid))
                return DispatchError.ContextPermissionDenied;
        }
        session.destroyContext(target) catch |err| return switch (err) {
            error.RootContextImmutable => DispatchError.RootContextImmutable,
            error.UnknownContext => DispatchError.UnknownContext,
        };
        // If this connection just destroyed its own active context, fall
        // back to whatever is visible now.
        self.syncActiveContext();
        return try self.contextBroadcast(alloc);
    }

    /// `activate_context`: makes a context visible without changing which
    /// context this connection *draws* on. A client backgrounds itself by
    /// activating the root context, and un-backgrounds by activating its
    /// own handle again. `UnknownContext` for an unknown handle; a no-op
    /// if it's already visible.
    ///
    /// Any context *in this connection's own pane* may be raised, not
    /// only ones it has access to: which of a pane's programs is on top
    /// is the pane's job control (a shell's `fg` raises a context its job
    /// made), and raising one reveals nothing to the caller. Another
    /// pane's context needs access, like everything else.
    fn handleActivateContext(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const session = self.session orelse return DispatchError.NoContextSession;
        const parsed = try parseParams(protocol.ContextHandleParams, alloc, req.params);
        defer parsed.deinit();
        const target = parsed.value.context;
        const target_ctx = session.contextPtr(target) orelse return DispatchError.UnknownContext;
        const own_pane = self.attached() and target_ctx.pane == self.active_pane;
        if (!own_pane and !self.mayAccess(target)) return DispatchError.ContextAccessDenied;
        session.activateContext(target) catch return DispatchError.UnknownContext;
        return try self.contextBroadcast(alloc);
    }

    /// `attach_context`: retargets this connection onto an *existing*
    /// context (`create_context` does this for a new one) -- every later
    /// `layer?`-scoped message resolves against it, and, for a subscribed
    /// connection, the raw input streams it receives now follow that
    /// context's visibility. The primitive a paired `InputListener` uses
    /// to join the context its `Client` created, and what every client
    /// sends at connect time from `GLYPHWIRE_CTX` / `GLYPHWIRE_TOKEN`.
    /// With no token it only places the connection there. `UnknownContext`
    /// for an unknown handle, `ContextAccessDenied` for a wrong token (see
    /// `bindContext`); ownership is untouched (attaching isn't adopting).
    fn handleAttachContext(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const session = self.session orelse return DispatchError.NoContextSession;
        const parsed = try parseParams(protocol.AttachContextParams, alloc, req.params);
        defer parsed.deinit();
        try self.bindContext(session, parsed.value.context, parsed.value.token);
        return .{};
    }

    /// Whether this connection may act on `context`: it owns it or holds
    /// access to it (`Session.mayAccess`), or it is the window manager,
    /// which arranges every pane and so sees into all of them. An
    /// in-process caller (`conn_id` null) and a sessionless dispatcher
    /// always may: they *are* the host.
    fn mayAccess(self: *const Dispatcher, context: core.ContextHandle) bool {
        const session = self.session orelse return true;
        const cid = self.conn_id orelse return true;
        if (session.isManager(cid)) return true;
        return session.mayAccess(context, cid);
    }

    /// Whether this connection may act on its own active context -- the
    /// gate every context-scoped message passes (`dispatchCatalog`), and
    /// what server.zig mirrors onto `Connection.Route.attached` to keep pushed
    /// events away from a connection that has no business seeing them. A
    /// fresh connection is not attached to anything until it presents a
    /// token or creates a context of its own.
    pub fn attached(self: *const Dispatcher) bool {
        return self.mayAccess(self.active_ctx);
    }

    /// Retargets this connection onto `target`, first granting it access
    /// with `token` when it doesn't already have it. The grant is checked
    /// before anything moves, so a refused attach leaves the connection
    /// exactly where it was.
    ///
    /// No token at all is not a refusal: the connection is *placed* there.
    /// What it creates opens in `target`'s pane, but `attached` stays
    /// false, so it can neither draw on nor read `target` and is pushed
    /// nothing. That is how zoe and salacommander start the programs they
    /// open files in, which belong beside them and not on top of them. A
    /// remote connection may only be placed by its own session's contexts,
    /// so it can't open a screen in a pane it was never let into.
    fn bindContext(self: *Dispatcher, session: *core.Session, target: core.ContextHandle, token: ?[]const u8) !void {
        const target_ctx = session.contextPtr(target) orelse return DispatchError.UnknownContext;
        if (!self.mayAccess(target)) {
            if (token) |t| {
                session.grantContext(target, self.conn_id.?, t) catch |err| return switch (err) {
                    error.ContextAccessDenied => DispatchError.ContextAccessDenied,
                    error.UnknownContext => DispatchError.UnknownContext,
                    else => |e| e,
                };
            } else if (self.origin != .local) {
                const creator = target_ctx.creator orelse return DispatchError.ContextAccessDenied;
                if (creator.remote != self.remoteSession()) return DispatchError.ContextAccessDenied;
            }
        }
        self.enterContext(target, target_ctx);
        // Follow the context into its pane: attaching to a context means
        // joining wherever it lives, and anything this connection creates
        // afterwards belongs there too.
        self.active_pane = target_ctx.pane;
    }

    /// Binds this connection to `pane_handle` and whatever is on screen
    /// there. The window manager's only (`requireManager`): it arranges
    /// every pane and may act on any of them. A program is bound to its
    /// pane by attaching to its context, which lives in exactly one.
    fn bindPane(self: *Dispatcher, pane_handle: core.PaneHandle) !void {
        const session = try self.requireManager();
        const pane = session.panePtr(pane_handle) orelse return DispatchError.UnknownPane;
        const top = pane.top();
        const ctx = session.contextPtr(top) orelse return DispatchError.UnknownContext;
        self.active_pane = pane_handle;
        self.enterContext(top, ctx);
    }

    /// `attach_layer`: declares this connection's surface -- the layer an
    /// omitted `layer` field resolves to from here on (see `surface`).
    /// Null restores the context's root layer. `UnknownLayer` for a handle
    /// this context doesn't have, so a typo fails at the point of use
    /// rather than silently drawing somewhere else.
    fn handleAttachLayer(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.SetCaretLayerParams, alloc, req.params);
        defer parsed.deinit();
        const target = parsed.value.layer orelse {
            self.surface = null;
            return .{};
        };
        if (self.ctx.layerPtr(target) == null) return DispatchError.UnknownLayer;
        // The root layer *is* "no surface": asking for it explicitly and
        // clearing are the same state, so they store the same thing.
        self.surface = if (target == core.root_layer_handle) null else target;
        return .{};
    }

    /// `adopt_context`: adds this connection to a context's owner set, so
    /// it outlives its original creator disconnecting (and this
    /// connection may then `destroy_context` it). `UnknownContext` for an
    /// unknown or root handle; a no-op for an in-process caller. The
    /// context-level mirror of `adopt_layer`. Only a connection that
    /// already has access may adopt (`ContextAccessDenied` otherwise):
    /// adopting is taking on responsibility for a context you were given,
    /// not a way in.
    fn handleAdoptContext(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const session = self.session orelse return DispatchError.NoContextSession;
        const parsed = try parseParams(protocol.ContextHandleParams, alloc, req.params);
        defer parsed.deinit();
        const target = parsed.value.context;
        if (session.contextPtr(target) == null) return DispatchError.UnknownContext;
        if (!self.mayAccess(target)) return DispatchError.ContextAccessDenied;
        if (self.conn_id) |cid| {
            session.addContextOwner(target, cid) catch return DispatchError.UnknownContext;
        }
        return .{};
    }

    /// `set_context_title`: renames this connection's active context (see
    /// `core.Context.title`). Needs no ownership: naming what you are
    /// drawing on is not a privilege, and a shell names the root context
    /// it inherited this way.
    fn handleSetContextTitle(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.SetContextTitleParams, alloc, req.params);
        defer parsed.deinit();
        try self.ctx.setTitle(parsed.value.title);
        return .{};
    }

    /// `set_theme`: gives this connection's active context its own theme
    /// (see `core.Context.theme`), or with neither `name` nor `theme`
    /// puts it back on the window's. Needs no ownership, like a title: a
    /// program colours what it draws.
    fn handleSetTheme(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.SetThemeParams, alloc, req.params);
        defer parsed.deinit();
        const p = parsed.value;

        if (p.theme) |tj| {
            var t = core.theme.initDefault();
            try tj.applyTo(&t);
            self.ctx.setOwnTheme(t);
        } else if (p.name) |name| {
            const t = core.theme.resolve(name, &.{}) orelse return DispatchError.UnknownTheme;
            self.ctx.setOwnTheme(t);
        } else {
            const session = self.session orelse return DispatchError.NoContextSession;
            self.ctx.followTheme(&session.theme);
        }
        return .{};
    }

    /// `set_divider_style`: how the host draws the bands of this
    /// connection's active context's own split tree (see
    /// `core.Context.divider_style`). Replaces any earlier override
    /// wholesale; neither param goes back to the host's style. A bad
    /// name or glyph leaves the setting as it was. Needs no ownership,
    /// like a theme.
    fn handleSetDividerStyle(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.DividerStyleWire, alloc, req.params);
        defer parsed.deinit();
        const style = parsed.value.toOverride() catch |err| return switch (err) {
            error.UnknownDividerStyle => DispatchError.UnknownDividerStyle,
            error.InvalidDividerChar => DispatchError.InvalidDividerChar,
        };
        self.ctx.setDividerStyle(style);
        return .{};
    }

    /// `get_theme`: the active context's theme, every slot and role.
    fn handleGetTheme(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const st = &self.ctx.theme;
        var slots: [core.theme.slot_count]protocol.Color = undefined;
        for (st.theme.slots, 0..) |c, i| slots[i] = colorToJson(c);
        return self.reply(alloc, req, GetThemeResult{
            .name = st.name(),
            .dark = st.theme.dark,
            .panel_style = st.panelStyle(),
            .own = self.ctx.theme_own,
            .slots = &slots,
            .roles = .{ .theme = &st.theme },
        });
    }

    /// The remote session this connection came over, or null for a local
    /// one.
    fn remoteSession(self: *const Dispatcher) ?u64 {
        return switch (self.origin) {
            .local => null,
            .remote => |id| id,
        };
    }

    /// `list_contexts`: this connection's pane stack, top first, with
    /// titles, which belong to shells and which process made each, plus
    /// its own active context handle. A process id is only given to a
    /// connection from the same machine as that process: anywhere else
    /// the number names some other process. Only the connection's
    /// own pane: a program inside a pane never learns what other panes
    /// hold (see the Panes section of api.md).
    fn handleListContexts(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const session = self.session orelse return DispatchError.NoContextSession;
        const stack = session.paneStack(self.active_pane) orelse return DispatchError.UnknownPane;
        const entries = try alloc.alloc(protocol.ContextEntry, stack.len);
        defer alloc.free(entries);
        for (entries, 0..) |*e, i| {
            const h = stack[stack.len - 1 - i];
            const ctx = session.contextPtr(h).?;
            const pid: ?i32 = if (ctx.creator) |c| (if (c.remote == self.remoteSession()) c.pid else null) else null;
            e.* = .{ .context = h, .title = ctx.title.items, .visible = i == 0, .shell = session.isShellContext(h), .pid = pid };
        }
        var moved_buf: [32]core.ContextHandle = undefined;
        return self.reply(alloc, req, protocol.ListContextsResult{
            .current = self.active_ctx,
            .contexts = entries,
            .moved_out = session.movedOutOf(self.active_pane, &moved_buf),
        });
    }

    /// `get_version`: the program serving the session (whatever it put
    /// in `Session.host_info`) and the protocol version. A dispatcher
    /// without a session still answers, with empty program fields, so a
    /// client can always learn the protocol.
    fn handleGetVersion(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const info: version.Info = if (self.session) |s| s.host_info else .{};
        return self.reply(alloc, req, protocol.VersionResult{
            .program = info.program,
            .version = info.version,
            .suite_version = info.suite_version,
            .git = info.git,
            .protocol = protocol.protocol_version,
        });
    }

    // ── Panes ───────────────────────────────────────────────────────────

    /// Every pane-tree mutation goes through here first. The role is
    /// per-connection rather than per-message so that a program which
    /// merely *runs inside* a pane can never reshape the window around
    /// itself: only whoever explicitly asked to be the window manager, and
    /// was granted it, can.
    ///
    /// An in-process caller (`conn_id` null -- glyphwire-host driving its
    /// own session, tests) is always allowed: it *is* the window.
    fn requireManager(self: *Dispatcher) !*core.Session {
        const session = self.session orelse return DispatchError.NoContextSession;
        const cid = self.conn_id orelse return session;
        if (!session.isManager(cid)) return DispatchError.NotWindowManager;
        return session;
    }

    /// `request_role`: claims a privileged role for this connection.
    /// Answers `{granted}` rather than failing, so a client can fall back
    /// gracefully (a second `gmux` in the same window tells the user
    /// there's already one, instead of dying on a wire error).
    fn handleRequestRole(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const session = self.session orelse return DispatchError.NoContextSession;
        const parsed = try parseParams(protocol.RequestRoleParams, alloc, req.params);
        defer parsed.deinit();
        if (!std.mem.eql(u8, parsed.value.role, "window_manager")) return DispatchError.UnknownRole;
        // An in-process caller already has every privilege and needs no
        // registration; report success without taking the slot away from a
        // real client.
        const cid = self.conn_id orelse
            return self.reply(alloc, req, protocol.RequestRoleResult{ .granted = true });
        const token = session.claimManager(cid, parsed.value.token orelse 0);
        return self.reply(alloc, req, protocol.RequestRoleResult{
            .granted = token != null,
            .token = token,
        });
    }

    /// `join_role`: joins a role this program's other connection already
    /// holds, by presenting the token that claim returned.
    ///
    /// A notification rather than a request because the joining connection
    /// is a subscribed `InputListener` with a reader thread already
    /// running, so it has nowhere to read a response -- the same reason
    /// `attach_context` is a notification. It needs no answer: the caller
    /// already has the token, and a bad one simply grants nothing.
    fn handleJoinRole(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const session = self.session orelse return DispatchError.NoContextSession;
        const parsed = try parseParams(protocol.RequestRoleParams, alloc, req.params);
        defer parsed.deinit();
        if (!std.mem.eql(u8, parsed.value.role, "window_manager")) return DispatchError.UnknownRole;
        const cid = self.conn_id orelse return .{};
        if (session.claimManager(cid, parsed.value.token orelse 0) == null) {
            return DispatchError.NotWindowManager;
        }
        return .{};
    }

    /// `attach_pane`: binds this connection to a pane, and to whatever
    /// context is on screen there (see `bindPane`). The window manager's:
    /// a pane handle is a small counter, and naming one is no proof of
    /// having been started in it.
    fn handleAttachPane(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.AttachPaneParams, alloc, req.params);
        defer parsed.deinit();
        try self.bindPane(parsed.value.pane);
        return .{};
    }

    /// `create_pane`: a pane and the base context it shows. The pane is
    /// not on screen yet -- the manager places it by editing the tree,
    /// which is one window-scope `set_split_children` away and keeps creation and
    /// placement separately undoable.
    fn handleCreatePane(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const session = try self.requireManager();
        const parsed = try parseParams(protocol.CreatePaneParams, alloc, req.params);
        defer parsed.deinit();

        const made = try session.createPane(self.conn_id orelse 0, parsed.value.scrollback_rows);
        return .{
            .response = try self.responseBody(alloc, req, protocol.CreatePaneResult{
                .pane = made.pane,
                .context = made.context,
            }),
            .panes_changed = true,
        };
    }

    /// `destroy_pane`: stops whatever is running in the pane, then frees
    /// the pane and every context in it. The program is killed first, so
    /// it never gets a chance to draw onto a context that is about to be
    /// freed underneath it.
    fn handleDestroyPane(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const session = try self.requireManager();
        const parsed = try parseParams(protocol.PaneHandleParams, alloc, req.params);
        defer parsed.deinit();
        const target = parsed.value.pane;

        if (self.spawner) |sp| sp.kill(target);
        // A remote session seated here outlives the pane's own program
        // (the shell that ran `gwssh` is only the thing waiting behind it),
        // so killing the pane has to end the `ssh` too -- otherwise the
        // trunk stays up feeding clients that have nowhere left to draw.
        if (self.remote_starter) |rs| rs.stopForPane(target);
        session.destroyPane(target) catch |err| return switch (err) {
            error.RootPaneImmutable => DispatchError.RootPaneImmutable,
            error.UnknownPane => DispatchError.UnknownPane,
            error.NotWindowManager => DispatchError.NotWindowManager,
        };
        self.syncActiveContext();
        return .{ .panes_changed = true };
    }

    /// `focus_pane`: which pane raw input goes to. An unmapped pane (one
    /// not currently placed in the tree) reports `UnknownPane` rather than
    /// swallowing every subsequent keystroke into something invisible.
    fn handleFocusPane(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const session = try self.requireManager();
        const parsed = try parseParams(protocol.PaneHandleParams, alloc, req.params);
        defer parsed.deinit();
        session.focusPane(parsed.value.pane) catch return DispatchError.UnknownPane;
        return try self.contextBroadcast(alloc);
    }

    /// `set_overlay_pane`: raises a pane over the whole window, or lowers
    /// it. A pane-layout change like any other, so the manager hears the
    /// overlay's rect in `pane_layout` and its program a `resize`.
    fn handleSetOverlayPane(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const session = try self.requireManager();
        const parsed = try parseParams(protocol.SetOverlayPaneParams, alloc, req.params);
        defer parsed.deinit();
        session.setOverlayPane(parsed.value.pane, parsed.value.tree) catch |err| return switch (err) {
            error.RootPaneImmutable => DispatchError.RootPaneImmutable,
            error.UnknownTree => DispatchError.UnknownTree,
            else => DispatchError.UnknownPane,
        };
        return .{ .panes_changed = true };
    }

    /// `create_tree`: a new top-level pane tree, which glyphwire-host
    /// shows in a window of its own. Answers its handle.
    fn handleCreateTree(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const session = try self.requireManager();
        const parsed = try parseParams(protocol.CreateTreeParams, alloc, req.params);
        defer parsed.deinit();
        const tree = session.createTree(parsed.value.split) catch |err| return switch (err) {
            error.UnknownPaneSplit => DispatchError.UnknownSplit,
            error.SplitInOtherTree => DispatchError.SplitInOtherTree,
            else => |e| e,
        };
        return .{
            .response = try self.responseBody(alloc, req, protocol.CreateTreeResult{ .tree = tree }),
            .panes_changed = true,
        };
    }

    /// `destroy_tree`: drops an empty tree, and with it the host window
    /// that showed it.
    fn handleDestroyTree(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const session = try self.requireManager();
        const parsed = try parseParams(protocol.TreeHandleParams, alloc, req.params);
        defer parsed.deinit();
        session.destroyTree(parsed.value.tree) catch |err| return switch (err) {
            error.UnknownTree => DispatchError.UnknownTree,
            error.TreeNotEmpty => DispatchError.TreeNotEmpty,
            error.RootTreeImmutable => DispatchError.RootTreeImmutable,
            error.SplitInOtherTree => DispatchError.SplitInOtherTree,
        };
        return .{ .panes_changed = true };
    }

    /// `move_context`: a context onto the top of another pane's stack
    /// (`Session.moveContext`). The host hears of it (`PaneSpawner.moved`)
    /// so a shell it spawned on that context follows; every shell hears
    /// `context`, since two panes' stacks just changed.
    fn handleMoveContext(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const session = try self.requireManager();
        const parsed = try parseParams(protocol.MoveContextParams, alloc, req.params);
        defer parsed.deinit();
        const p = parsed.value;
        const from = (session.contextPtr(p.context) orelse return DispatchError.UnknownContext).pane;
        session.moveContext(p.context, p.pane) catch |err| return switch (err) {
            error.UnknownContext => DispatchError.UnknownContext,
            error.UnknownPane => DispatchError.UnknownPane,
            error.BaseContextImmovable => DispatchError.BaseContextImmovable,
            else => |e| e,
        };
        if (self.spawner) |sp| sp.moved(p.context, from, p.pane);
        self.syncActiveContext();
        var result = try self.contextBroadcast(alloc);
        result.panes_changed = true;
        return result;
    }

    /// `join_pane`: every context above `pane`'s base onto `into`'s
    /// stack, in order, or only the one on screen with `top_only`
    /// (`Session.joinPane`). Answers how many moved, so a
    /// manager can tell a pane that held nothing to join.
    fn handleJoinPane(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const session = try self.requireManager();
        const parsed = try parseParams(protocol.JoinPaneParams, alloc, req.params);
        defer parsed.deinit();
        const p = parsed.value;
        var buf: [64]core.ContextHandle = undefined;
        const moved = session.joinPane(p.pane, p.into, p.top_only, &buf) catch |err| return switch (err) {
            error.UnknownContext => DispatchError.UnknownContext,
            error.UnknownPane => DispatchError.UnknownPane,
            error.BaseContextImmovable => DispatchError.BaseContextImmovable,
            else => |e| e,
        };
        if (self.spawner) |sp| for (moved) |h| sp.moved(h, p.pane, p.into);
        self.syncActiveContext();
        var result = try self.contextBroadcast(alloc);
        result.response = try self.responseBody(alloc, req, protocol.JoinPaneResult{ .moved = moved.len });
        result.panes_changed = moved.len > 0;
        return result;
    }

    /// `spawn_in_pane`: starts a program seated in a pane, through the
    /// host's registered `PaneSpawner`.
    ///
    /// This is a server-side operation rather than something the manager
    /// does itself because a pane is meant to be a sequestered host: the
    /// thing that owns the window is the thing that knows what env a child
    /// needs to find it (`GLYPHWIRE_SOCK`, `GLYPHWIRE_PANE`,
    /// `GLYPHWIRE_CTX`), how to size its PTY, and where its plain-terminal
    /// output should land. A manager that forked children itself would
    /// have to reconstruct all of that, and would be the only thing able
    /// to reap them -- which is what makes detach/reattach impossible.
    fn handleSpawnInPane(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const session = try self.requireManager();
        const spawner = self.spawner orelse return DispatchError.SpawnUnsupported;
        const parsed = try parseParams(protocol.SpawnInPaneParams, alloc, req.params);
        defer parsed.deinit();
        const p = parsed.value;
        if (p.argv.len == 0) return DispatchError.SpawnFailed;

        const pane = session.panePtr(p.pane) orelse return DispatchError.UnknownPane;
        const cols = p.cols orelse @max(pane.rect.cols, 1);
        const rows = p.rows orelse @max(pane.rect.rows, 1);
        const base = pane.base;

        const pid = spawner.spawn(p.pane, base, p.argv, cols, rows, .{ .path = p.cwd, .from = p.cwd_from }) catch
            return DispatchError.SpawnFailed;
        return self.reply(alloc, req, protocol.SpawnInPaneResult{ .pid = pid });
    }

    /// `start_remote`: brings up an `ssh` trunk whose remote clients draw
    /// into this connection's own pane, through the host's registered
    /// `RemoteStarter`.
    ///
    /// Server-side for the same reason `spawn_in_pane` is: the thing that
    /// owns the window is the thing that can spawn `ssh`, put its auth
    /// prompts on the grid, and hand each trunk channel back to itself as
    /// a connection. But unlike `spawn_in_pane` this needs no
    /// window-manager role and takes no pane: the caller is a program
    /// already seated in the pane it is handing over, and the pane it may
    /// hand over is exactly the one it is already in.
    ///
    /// The caller is *not* replaced. Its own connection stays bound to the
    /// pane and comes back the moment the session ends -- the shell that
    /// ran `gwssh` is still sitting there, the way it sits behind `ssh` in
    /// an ordinary terminal.
    ///
    /// From a remote session (nested `gwssh`) the `ssh` still runs on
    /// *this* machine, with its keys and config, so the far side gets only
    /// a bare `dest`: `ssh_args` and `remote_command` are exactly what it
    /// would use to run a command here (`-oProxyCommand=...`), and are
    /// refused with `RemoteNotAllowed`. The host then asks the user before
    /// connecting (`RemoteStarter.start`'s `origin`).
    fn handleStartRemote(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const starter = self.remote_starter orelse return DispatchError.RemoteUnsupported;
        const parsed = try parseParams(protocol.StartRemoteParams, alloc, req.params);
        defer parsed.deinit();
        const p = parsed.value;
        if (p.dest.len == 0) return DispatchError.RemoteStartFailed;
        if (!validRemoteDest(p.dest)) return DispatchError.InvalidRemoteDest;
        if (self.origin != .local and (p.ssh_args.len != 0 or p.remote_command != null))
            return DispatchError.RemoteNotAllowed;

        const session = starter.start(p.dest, p.ssh_args, p.remote_command, self.active_pane, self.active_ctx, self.origin) catch
            return DispatchError.RemoteStartFailed;
        return self.reply(alloc, req, protocol.StartRemoteResult{ .session = session });
    }

    /// `stop_remote`: ends a session `start_remote` returned. Deliberately
    /// forgiving about an unknown id -- the caller is racing the
    /// `remote_exit` notification every time it cancels one.
    ///
    /// A remote connection may only end a session seated in its own pane:
    /// a nested `gwssh`'s Ctrl-C, not some other pane's session.
    fn handleStopRemote(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const starter = self.remote_starter orelse return DispatchError.RemoteUnsupported;
        const parsed = try parseParams(protocol.StopRemoteParams, alloc, req.params);
        defer parsed.deinit();
        const only_pane: ?core.PaneHandle = if (self.origin == .local) null else self.active_pane;
        starter.stop(parsed.value.session, only_pane);
        return .{};
    }

    /// `set_window_prefix`: registers the chord after which one keystroke
    /// belongs to this window manager rather than to the focused pane.
    ///
    /// The session enforces it, not the manager -- see `core.WindowPrefix`
    /// for why that distinction is the whole point. A manager therefore
    /// receives *only* its own commands (`window_key_*` / `window_text`) and
    /// never sees a program's keystrokes at all.
    fn handleSetWindowPrefix(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const session = try self.requireManager();
        const parsed = try parseParams(protocol.SetWindowPrefixParams, alloc, req.params);
        defer parsed.deinit();
        const p = parsed.value;

        if (p.key) |k| {
            // A name this build doesn't know decodes to `unknown`, which
            // `WindowPrefix.matches` never matches: an inert prefix.
            session.window_prefix = .{ .key = core.Key.fromName(k), .ctrl = p.ctrl, .alt = p.alt, .shift = p.shift };
        } else {
            session.window_prefix = null;
        }
        // Clearing or re-registering resets the one-shot, so a chord that
        // was armed when the binding changed can't fire the new one.
        session.prefix_armed = false;
        session.swallowed_key = null;
        return .{};
    }

    /// `send_window_prefix`: hands the registered prefix chord itself to
    /// the focused pane's program, as one press and release -- tmux's
    /// `send-prefix`, what a manager binds to the prefix pressed twice so
    /// a program can still have the chord the manager took (zoe's Ctrl+B
    /// under gmux).
    ///
    /// The session builds the keystroke from the chord it already holds,
    /// carrying the chord's own modifiers: the manager names no key, so it
    /// still never relays input, it only says "let the prefix through
    /// once". Synthetic like `Server.reportKeyTapIn`: no physical key
    /// changed, so neither the down-set nor the prefix state is touched.
    /// A no-op with no prefix registered.
    fn handleSendWindowPrefix(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        _ = req.params;
        const session = try self.requireManager();
        const prefix = session.window_prefix orelse return .{};
        const mods: core.Mods = .{ .ctrl = prefix.ctrl, .alt = prefix.alt, .shift = prefix.shift };
        const down = try rpc.keyNotification(alloc, prefix.key, true, mods);
        errdefer alloc.free(down);
        const up = try rpc.keyNotification(alloc, prefix.key, false, mods);
        return .{
            .broadcast = .{ .event = .key, .body = down },
            .broadcast_after = .{ .event = .key, .body = up },
        };
    }

    /// `set_window_scrollbar`: toggles glyphwire-host's always-on
    /// right-edge scrollbar for this connection's active context (see
    /// `core.Context.window_scrollbar`). The runtime counterpart of the
    /// `window_scrollbar` field on `create_context`. Changes nothing
    /// else, so the host picks it up on its next repaint
    /// (`host/redraw.zig` folds the flag into the change-detection
    /// fingerprint).
    fn handleSetWindowScrollbar(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.SetWindowScrollbarParams, alloc, req.params);
        defer parsed.deinit();
        self.ctx.window_scrollbar = parsed.value.visible;
        return .{};
    }

    /// `set_caret_layer`: points glyphwire-host's caret at a
    /// `create_layer` layer for this connection's active context, or
    /// `null` to restore the root cursor (see `core.Context.caret_layer`).
    /// An unknown or root handle reports `UnknownLayer` and leaves the
    /// setting as it was. Changes nothing else; the host picks it up on
    /// its next repaint (`host/redraw.zig` folds it into the fingerprint).
    fn handleSetCaretLayer(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.SetCaretLayerParams, alloc, req.params);
        defer parsed.deinit();
        self.ctx.setCaretLayer(parsed.value.layer) catch |err| return switch (err) {
            error.UnknownLayer => DispatchError.UnknownLayer,
        };
        return .{};
    }

    /// `set_caret_visible`: shows or hides glyphwire-host's caret for this
    /// connection's active context (see `core.Context.caret_visible`),
    /// whichever layer it tracks. The host picks it up on its next repaint
    /// (`host/redraw.zig` folds the flag into the fingerprint).
    fn handleSetCaretVisible(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.SetCaretVisibleParams, alloc, req.params);
        defer parsed.deinit();
        self.ctx.caret_visible = parsed.value.visible;
        return .{};
    }

    /// `set_caret_shape`: sets the shape glyphwire-host draws this
    /// connection's caret in (see `core.Context.caret_shape`), or `null`
    /// to go back to the shape `host.conf.lua` configured. An unknown
    /// shape name fails to parse like any other bad param.
    fn handleSetCaretShape(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.SetCaretShapeParams, alloc, req.params);
        defer parsed.deinit();
        self.ctx.caret_shape = parsed.value.shape;
        return .{};
    }

    /// `set_key_repeat`: retimes the typematic key repeat glyphwire-host
    /// synthesizes while this connection's active context is focused (see
    /// `core.Context.key_repeat`). A shell wants the OS-typical long hold
    /// before a held key starts repeating; zoe, where every repeat is a
    /// cursor motion rather than a command, asks for no hold at all.
    ///
    /// Both fields absent clears the override, putting the context back
    /// on the host's own default. One field alone keeps the other from
    /// the current override, or from `core.KeyRepeat`'s defaults when
    /// there is none. Changes nothing else: the host reads the focused
    /// context's value on its next tick and hands it to the engine.
    fn handleSetKeyRepeat(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.SetKeyRepeatParams, alloc, req.params);
        defer parsed.deinit();
        const p = parsed.value;

        // Every arrival is a boundary, even one that sets the same
        // numbers again -- see `core.Context.key_repeat_gen`.
        self.ctx.key_repeat_gen +%= 1;

        if (p.delay_ms == null and p.interval_ms == null) {
            self.ctx.key_repeat = null;
            return .{};
        }
        const current = self.ctx.key_repeat orelse core.KeyRepeat{};
        self.ctx.key_repeat = .{
            .delay_ms = p.delay_ms orelse current.delay_ms,
            .interval_ms = p.interval_ms orelse current.interval_ms,
        };
        return .{};
    }

    /// Re-lays-out the split tree and, if any pane's bounds moved, builds
    /// the `layout` broadcast for it. Every split mutation ends here, so
    /// a client never has to ask what the change did to its panes.
    fn relayout(self: *Dispatcher, alloc: std.mem.Allocator) !HandleResult {
        if (self.in_batch) {
            // Applied now, reported when the batch ends: a run that
            // doesn't collect leaves the moved rects owed
            // (`Context.layoutSplits`).
            try self.ctx.layoutSplits(null, null);
            self.layout_owed = true;
            return .{};
        }
        var changed: std.ArrayList(core.LayerBounds) = .empty;
        defer changed.deinit(alloc);
        // `layoutSplits` appends through the context's allocator, which is
        // the same one the server hands dispatch.
        try self.ctx.layoutSplits(&changed, null);
        if (changed.items.len == 0) return .{};

        const bounds = try alloc.alloc(protocol.LayoutBounds, changed.items.len);
        defer alloc.free(bounds);
        for (changed.items, 0..) |b, i| {
            bounds[i] = .{ .layer = b.layer, .row = b.row, .col = b.col, .cols = b.cols, .rows = b.rows };
        }
        const body = try rpc.layoutNotification(alloc, bounds);
        return .{ .broadcast = .{ .event = .layout, .body = body } };
    }

    /// The tree a split message's `scope` names, after checking this
    /// connection may edit it: its current context for `"context"` (the
    /// default), the window manager's pane tree for `"window"`. The
    /// catalog lists the split messages as `open` because which check
    /// applies depends on this member.
    fn splitScope(self: *Dispatcher, scope: ?[]const u8) !protocol.SplitScope {
        const s = std.meta.stringToEnum(protocol.SplitScope, scope orelse "context") orelse
            return DispatchError.InvalidSplitScope;
        switch (s) {
            .context => if (!self.attached()) return DispatchError.ContextAccessDenied,
            .window => _ = try self.requireManager(),
        }
        return s;
    }

    /// What a split edit sends: a context's `layout` (through `relayout`)
    /// or, for the pane tree, the `panes_changed` flag server.zig turns
    /// into `pane_layout` and per-program `resize`s.
    fn splitEdited(self: *Dispatcher, alloc: std.mem.Allocator, scope: protocol.SplitScope) !HandleResult {
        return switch (scope) {
            .context => try self.relayout(alloc),
            .window => .{ .panes_changed = true },
        };
    }

    /// `create_split`: an empty container in the `scope`'s tree.
    fn handleCreateSplit(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.CreateSplitParams, alloc, req.params);
        defer parsed.deinit();
        const p = parsed.value;
        const scope = try self.splitScope(p.scope);
        const axis = std.meta.stringToEnum(core.SplitAxis, p.axis) orelse
            return DispatchError.InvalidSplitAxis;
        const split = switch (scope) {
            .context => blk: {
                const h = try self.ctx.createSplit(axis);
                // `Context.createSplit` takes no resizable flag (keeps its
                // in-process and test callers short); set it before the
                // split has children or a layout.
                if (self.ctx.split_tree.node(h)) |node| node.resizable = p.resizable;
                break :blk h;
            },
            .window => try self.session.?.createPaneSplit(axis, p.resizable),
        };
        return self.reply(alloc, req, protocol.CreateSplitResult{ .split = split });
    }

    fn handleDestroySplit(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.SplitHandleParams, alloc, req.params);
        defer parsed.deinit();
        const p = parsed.value;
        const scope = try self.splitScope(p.scope);
        switch (scope) {
            .context => self.ctx.destroySplit(p.split) catch return DispatchError.UnknownSplit,
            .window => self.session.?.destroyPaneSplit(p.split) catch return DispatchError.UnknownSplit,
        }
        return self.splitEdited(alloc, scope);
    }

    /// A context-scope `set_split_children` / `replace_split_child`
    /// entry's target: exactly one of `layer` / `split`. A `pane`, two
    /// targets or none is a malformed child rather than something to
    /// guess at.
    fn layerChildTarget(c: protocol.SplitChildParams) DispatchError!core.SplitChild.Target {
        if (c.pane != null) return DispatchError.InvalidSplitChild;
        if (c.layer) |h| {
            if (c.split != null) return DispatchError.InvalidSplitChild;
            return .{ .layer = h };
        }
        if (c.split) |h| return .{ .split = h };
        return DispatchError.InvalidSplitChild;
    }

    /// The window-scope twin of `layerChildTarget`: exactly one of
    /// `pane` / `split`.
    fn paneChildTarget(c: protocol.SplitChildParams) DispatchError!core.PaneSplitChild.Target {
        if (c.layer != null) return DispatchError.InvalidSplitChild;
        if (c.pane) |h| {
            if (c.split != null) return DispatchError.InvalidSplitChild;
            return .{ .pane = h };
        }
        if (c.split) |h| return .{ .split = h };
        return DispatchError.InvalidSplitChild;
    }

    /// An entry's declared size, or null when it gave neither `weight`
    /// nor `fixed`.
    fn splitChildSize(c: protocol.SplitChildParams) ?core.SplitChild.Size {
        if (c.fixed) |f| return .{ .fixed = f };
        if (c.weight) |w| return .{ .weight = w };
        return null;
    }

    fn handleSetSplitChildren(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.SetSplitChildrenParams, alloc, req.params);
        defer parsed.deinit();
        const p = parsed.value;
        const scope = try self.splitScope(p.scope);
        switch (scope) {
            .context => {
                const children = try alloc.alloc(core.SplitChild, p.children.len);
                defer alloc.free(children);
                for (p.children, children) |c, *out| {
                    out.* = .{ .target = try layerChildTarget(c), .size = splitChildSize(c) orelse .{ .weight = 1 } };
                }
                self.ctx.setSplitChildren(p.split, children) catch |err| return switch (err) {
                    error.OutOfMemory => error.OutOfMemory,
                    else => DispatchError.UnknownSplit,
                };
            },
            .window => {
                const children = try alloc.alloc(core.PaneSplitChild, p.children.len);
                defer alloc.free(children);
                for (p.children, children) |c, *out| {
                    out.* = .{ .target = try paneChildTarget(c), .size = splitChildSize(c) orelse .{ .weight = 1 } };
                }
                self.session.?.setPaneSplitChildren(p.split, children) catch |err| return switch (err) {
                    error.OutOfMemory => error.OutOfMemory,
                    else => DispatchError.UnknownSplit,
                };
            },
        }
        return self.splitEdited(alloc, scope);
    }

    /// `replace_split_child`: swaps what sits in one slot, keeping the
    /// slot's size unless the entry gives one.
    fn handleReplaceSplitChild(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.ReplaceSplitChildParams, alloc, req.params);
        defer parsed.deinit();
        const p = parsed.value;
        const scope = try self.splitScope(p.scope);
        const size = splitChildSize(p.child);
        switch (scope) {
            .context => {
                const target = try layerChildTarget(p.child);
                self.ctx.replaceSplitChild(p.split, p.index, target, size) catch |err| return switch (err) {
                    error.SplitChildOutOfRange => DispatchError.SplitChildOutOfRange,
                    else => DispatchError.UnknownSplit,
                };
            },
            .window => {
                const target = try paneChildTarget(p.child);
                self.session.?.replacePaneSplitChild(p.split, p.index, target, size) catch |err| return switch (err) {
                    error.PaneSplitChildOutOfRange => DispatchError.SplitChildOutOfRange,
                    else => DispatchError.UnknownSplit,
                };
            },
        }
        return self.splitEdited(alloc, scope);
    }

    /// `get_split`: the split as its tree holds it now, with each child's
    /// laid-out extent.
    fn handleGetSplit(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.SplitHandleParams, alloc, req.params);
        defer parsed.deinit();
        const p = parsed.value;
        switch (try self.splitScope(p.scope)) {
            .context => {
                const node = self.ctx.split_tree.node(p.split) orelse return DispatchError.UnknownSplit;
                const extents = try alloc.alloc(usize, node.children.items.len);
                defer alloc.free(extents);
                self.ctx.splitExtents(node, extents);
                return self.replySplit(alloc, req, node, extents);
            },
            .window => {
                const session = self.session.?;
                const node = session.pane_tree.node(p.split) orelse return DispatchError.UnknownSplit;
                const extents = try alloc.alloc(usize, node.children.items.len);
                defer alloc.free(extents);
                session.paneSplitExtents(node, extents);
                return self.replySplit(alloc, req, node, extents);
            },
        }
    }

    /// `get_split`'s answer for `node` (a `core.Split` or a
    /// `core.PaneSplit`), whose children took `extents` cells.
    fn replySplit(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope, node: anytype, extents: []const usize) !HandleResult {
        const children = try alloc.alloc(protocol.SplitChildInfo, extents.len);
        defer alloc.free(children);
        for (node.children.items, children, extents) |c, *out, extent| {
            out.* = .{ .extent = extent };
            switch (c.target) {
                .split => |h| out.split = h,
                // The leaf: `layer` in a context split, `pane` in a pane
                // split, the same name as its `SplitChildInfo` field.
                inline else => |h, leaf| @field(out, @tagName(leaf)) = h,
            }
            switch (c.size) {
                .weight => |w| out.weight = w,
                .fixed => |f| out.fixed = f,
            }
        }
        return self.reply(alloc, req, protocol.GetSplitResult{
            .axis = @tagName(node.axis),
            .resizable = node.resizable,
            .children = children,
        });
    }

    fn handleSetRootSplit(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.SetRootSplitParams, alloc, req.params);
        defer parsed.deinit();
        const p = parsed.value;
        const scope = try self.splitScope(p.scope);
        switch (scope) {
            .context => self.ctx.setRootSplit(p.split) catch return DispatchError.UnknownSplit,
            .window => self.session.?.setRootPaneSplit(p.tree orelse core.root_tree_handle, p.split) catch |err| return switch (err) {
                error.UnknownTree => DispatchError.UnknownTree,
                error.SplitInOtherTree => DispatchError.SplitInOtherTree,
                else => DispatchError.UnknownSplit,
            },
        }
        return self.splitEdited(alloc, scope);
    }

    fn handleMoveDivider(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.MoveDividerParams, alloc, req.params);
        defer parsed.deinit();
        const p = parsed.value;
        const scope = try self.splitScope(p.scope);
        switch (scope) {
            .context => self.ctx.moveDivider(p.split, p.index, p.delta) catch return DispatchError.UnknownSplit,
            .window => self.session.?.movePaneDivider(p.split, p.index, p.delta) catch return DispatchError.UnknownSplit,
        }
        return self.splitEdited(alloc, scope);
    }

    /// `raise_layer`: restacks a layer toward the top of the compositing
    /// order (see `Context.raiseLayer`). The root layer is always the
    /// bottom of the stack and isn't in the order at all, so naming it as
    /// `layer` or `above` reports `UnknownLayer`.
    fn handleRaiseLayer(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.RaiseLayerParams, alloc, req.params);
        defer parsed.deinit();
        self.ctx.raiseLayer(parsed.value.layer, parsed.value.above) catch
            return DispatchError.UnknownLayer;
        return .{};
    }

    /// `lower_layer`: the mirror of `raise_layer` (see
    /// `Context.lowerLayer`).
    fn handleLowerLayer(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.LowerLayerParams, alloc, req.params);
        defer parsed.deinit();
        self.ctx.lowerLayer(parsed.value.layer, parsed.value.below) catch
            return DispatchError.UnknownLayer;
        return .{};
    }

    /// `create_metadata`: stores `json` verbatim (see `Context.createMetadata`
    /// -- the server never parses it, just stores/returns it) and returns a
    /// fresh handle a later `write_text`/`draw_icon`/`destroy_metadata` can
    /// reference.
    fn handleCreateMetadata(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.CreateMetadataParams, alloc, req.params);
        defer parsed.deinit();

        const metadata_handle = self.ctx.createMetadataDrag(parsed.value.json, parsed.value.drag) catch |err| switch (err) {
            error.EmptyDrag => return DispatchError.EmptyDrag,
            else => |e| return e,
        };
        return self.reply(alloc, req, protocol.CreateMetadataResult{ .handle = metadata_handle });
    }

    /// `destroy_metadata`: frees `id`'s stored JSON (see
    /// `Context.destroyMetadata`'s doc comment on why a cell still tagged
    /// with `id` afterward isn't this call's problem -- there's no
    /// reference counting yet). Errors on an unknown id, same treatment
    /// `destroy_layer` gives an unknown layer handle.
    fn handleDestroyMetadata(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.DestroyMetadataParams, alloc, req.params);
        defer parsed.deinit();
        self.ctx.destroyMetadata(parsed.value.id) catch return DispatchError.UnknownMetadata;
        return .{};
    }

    /// `get_metadata`: resolves `(row, col)` on `layer` (root when omitted)
    /// to a cell and reports its `metadata_id` plus that id's stored JSON
    /// -- see `protocol.GetMetadataResult`'s doc comment for how those two can
    /// diverge (a dangling id). Unlike `draw_icon`/`draw_image`, `row`/
    /// `col` are required rather than cursor-defaulted: this is a targeted
    /// lookup (e.g. resolving whatever cell a mouse click landed on), not
    /// a draw at "wherever the cursor currently is".
    fn handleGetMetadata(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.GetMetadataParams, alloc, req.params);
        defer parsed.deinit();
        const p = parsed.value;
        const layer = try self.resolveLayer(p.layer);

        const metadata_id = if (p.row < layer.height and p.col < layer.width)
            (if (p.view_offset > 0)
                layer.viewRow(p.view_offset, p.row)[p.col].metadata_id
            else
                layer.cell(p.row, p.col).metadata_id)
        else
            null;
        const json = if (metadata_id) |m| self.ctx.metadataJson(m) else null;

        return self.reply(alloc, req, protocol.GetMetadataResult{ .id = metadata_id, .json = json });
    }

    /// `find_metadata`: from the content cell `(above, col)`, reports the
    /// first visible character of the metadata-id span adjacent in
    /// `direction` -- see `core.Layer.adjacentMetadataSpan`. The shell's
    /// Ctrl+PgUp / Ctrl+PgDn scrollback-span navigation is the caller; the
    /// walk runs server-side so it never has to `get_cells` the grid to
    /// find spans itself.
    fn handleFindMetadata(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.FindMetadataParams, alloc, req.params);
        defer parsed.deinit();
        const p = parsed.value;
        const layer = try self.resolveLayer(p.layer);

        const dir: core.MetadataSpanDir = if (p.direction) |d|
            (std.meta.stringToEnum(core.MetadataSpanDir, d) orelse return DispatchError.InvalidMetadataDirection)
        else
            .next;

        const result: protocol.FindMetadataResult = if (layer.adjacentMetadataSpan(p.above, p.col, dir)) |hit|
            .{ .found = true, .above = hit.above, .col = hit.col, .id = hit.id }
        else
            .{ .found = false };
        return self.reply(alloc, req, result);
    }

    /// Returns a full row-major snapshot of the given layer's (default:
    /// root's) visible viewport, plus its current revision -- the
    /// grid's read-back path over the wire.
    fn handleGetCells(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.GetCellsParams, alloc, req.params);
        defer parsed.deinit();
        const layer = try self.resolveLayer(parsed.value.layer);
        const view_offset = parsed.value.view_offset;
        const cells = try alloc.alloc(protocol.WireCell, layer.width * layer.height);
        defer alloc.free(cells);

        const blank_cell: core.Cell = .{};
        var row: usize = 0;
        while (row < layer.height) : (row += 1) {
            const view_row: ?[]const core.Cell = if (view_offset > 0) layer.viewRow(view_offset, row) else null;
            var col: usize = 0;
            while (col < layer.width) : (col += 1) {
                const stored: *const core.Cell = if (view_row) |vr| &vr[col] else layer.cell(row, col);
                // A masked cell reads back exactly as a never-written one,
                // so a scan can't find a password field or count its ●s.
                // See `core.Cell.masked`.
                const cell: *const core.Cell = if (stored.masked) &blank_cell else stored;
                const bg: ?protocol.Color = switch (cell.style.bg) {
                    .color => |bgc| colorToJsonResolved(bgc, &self.ctx.theme),
                    .image, .icon => null,
                };
                const bg_image: ?protocol.ImageBg = switch (cell.style.bg) {
                    .image => |img| .{
                        .handle = img.handle,
                        .offset_x = img.offset_x,
                        .offset_y = img.offset_y,
                        .scale = img.scale,
                        .src_right = img.src_right,
                        .src_bottom = img.src_bottom,
                        .orientation = @intFromEnum(img.orientation),
                    },
                    .color, .icon => null,
                };
                const bg_icon: ?protocol.IconBg = switch (cell.style.bg) {
                    .icon => |icon| .{
                        .handle = icon.handle,
                        .scale = @tagName(icon.scale),
                        .h_align = @tagName(icon.h_align),
                        .v_align = @tagName(icon.v_align),
                        .max_w = icon.max_w,
                        .max_h = icon.max_h,
                    },
                    .color, .image => null,
                };
                const fg_icon: ?protocol.IconBg = if (cell.fg_icon) |icon| .{
                    .handle = icon.handle,
                    .scale = @tagName(icon.scale),
                    .h_align = @tagName(icon.h_align),
                    .v_align = @tagName(icon.v_align),
                    .max_w = icon.max_w,
                    .max_h = icon.max_h,
                } else null;
                cells[row * layer.width + col] = .{
                    .g = cell.grapheme(),
                    .fg = colorToJsonResolved(cell.style.fg, &self.ctx.theme),
                    .bg = bg,
                    .bg_image = bg_image,
                    .bg_icon = bg_icon,
                    .fg_icon = fg_icon,
                    .metadata_id = cell.metadata_id,
                    .focus = cell.meta_focus,
                    .wide = switch (cell.wide) {
                        .narrow => null,
                        .wide_lead => "lead",
                        .wide_spacer => "spacer",
                    },
                    .underline = if (cell.style.underline.style == .none)
                        null
                    else
                        @tagName(cell.style.underline.style),
                    .underline_color = if (cell.style.underline.color) |c|
                        colorToJsonResolved(c, &self.ctx.theme)
                    else
                        null,
                    .strikethrough = if (cell.style.strike) true else null,
                };
            }
        }

        return self.reply(alloc, req, protocol.CellsResult{
            .cols = layer.width,
            .rows = layer.height,
            .revision = layer.revision,
            .cells = cells,
        });
    }

    /// `scroll_view`: moves the layer's scrollback view offset (see
    /// `core.Layer.scrollView` / `PropertyName.scroll`) and returns the
    /// resulting `{offset, max}`. Also broadcasts a `scroll` notification
    /// (same `{offset, max}`) to every *other* connection subscribed to
    /// `"scroll"` -- glyphwire-shell drives this from its browse cursor,
    /// and glyphwire-host, which owns the field directly, just reads it
    /// next frame. A request, unlike the host-internal `Server.reportScroll`
    /// path the mouse wheel/scrollbar use.
    fn handleScrollView(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.ScrollViewParams, alloc, req.params);
        defer parsed.deinit();
        const p = parsed.value;
        const layer = try self.resolveLayer(p.layer);
        const new_offset = layer.scrollView(p.offset, p.delta);

        const resp_body = try self.responseBody(alloc, req, protocol.ScrollResult{ .offset = new_offset, .max = layer.history_len });
        errdefer alloc.free(resp_body);

        // Null for the root layer's scrollback, a handle for a non-root
        // layer's ring -- exactly what `scroll`'s `layer` field carries.
        // Through `surfaceOr`, so a connection that scrolled *its
        // surface* by omitting the field still names that layer to
        // everyone else listening.
        const notif_body = try rpc.scrollNotification(alloc, self.surfaceOr(p.layer), new_offset, layer.history_len);
        return .{ .response = resp_body, .broadcast = .{ .event = .scroll, .body = notif_body } };
    }

    /// The modifiers to stamp on an input notification: the session's
    /// window-global set (see `core.Session.mods`), or none for a bare
    /// dispatcher with no session, which only tests build.
    fn currentMods(self: *Dispatcher) core.Mods {
        if (self.session) |session| return session.mods;
        return .{};
    }

    /// The window-wide key/button down-set (`core.Session.input`), or
    /// null for a bare dispatcher with no session -- there's no keyboard
    /// to track then, so every report counts as a change and
    /// `get_input_state` reports nothing held.
    fn inputState(self: *Dispatcher) ?*core.InputState {
        const session = self.session orelse return null;
        return &session.input;
    }

    /// A notification from an input-capturing client (glyphwire-host, in
    /// practice -- nothing here restricts it to a particular sender).
    /// Updates
    /// the authoritative down-set and, if the key's state actually
    /// changed, returns a `key_down`/`key_up` broadcast for other
    /// connections subscribed to `"key"`.
    fn handleReportKey(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.ReportKeyParams, alloc, req.params);
        defer parsed.deinit();
        const p = parsed.value;
        // Decoded once, here: everything past this compares enums.
        const key = core.Key.fromName(p.key);

        const changed = if (self.inputState()) |in| in.setKey(key, p.pressed) else true;

        // The same routing the in-process path does (`Server.reportKey`):
        // a window manager's prefix has to work regardless of who injected
        // the keystroke, or a client-driven session behaves differently
        // from a real keyboard. The modifiers come from the session too
        // (see `Session.mods`).
        if (self.session) |session| {
            const route = session.routeKey(key, p.pressed);
            switch (route) {
                .swallow => return .{},
                .manager => {
                    const body = try rpc.windowKeyNotification(alloc, key, p.pressed, session.mods);
                    return .{ .broadcast = .{
                        .event = if (p.pressed) .window_key_down else .window_key_up,
                        .body = body,
                    } };
                },
                .pass => {},
            }
        }
        if (!changed) return .{};

        const notif_body = try rpc.keyNotification(alloc, key, p.pressed, self.currentMods());
        return .{ .broadcast = .{ .event = .key, .body = notif_body } };
    }

    /// A committed-text notification from an input-capturing client (see
    /// `handleReportKey`). Unlike a key event there's no authoritative
    /// down-set to update -- text is transient -- so this only fans a
    /// `text` broadcast out to `"text"` subscribers. An empty string is
    /// dropped.
    fn handleReportText(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.ReportTextParams, alloc, req.params);
        defer parsed.deinit();
        const p = parsed.value;

        if (p.text.len == 0) return .{};

        // See `handleReportKey`: injected text routes like typed text.
        if (self.session) |session| {
            if (session.routeText() == .manager) {
                const body = try rpc.windowTextNotification(alloc, p.text);
                return .{ .broadcast = .{ .event = .window_text, .body = body } };
            }
        }

        const notif_body = try rpc.textNotification(alloc, p.text);
        return .{ .broadcast = .{ .event = .text, .body = notif_body } };
    }

    fn handleReportMouseButton(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.ReportMouseButtonParams, alloc, req.params);
        defer parsed.deinit();
        const p = parsed.value;

        self.ctx.pointer.cursor_px = .{ .x = p.px.x, .y = p.px.y };
        self.ctx.pointer.cursor_cell = .{ .row = p.cell.row, .col = p.cell.col };
        const button = core.MouseButton.fromName(p.button);
        const changed = if (self.inputState()) |in| in.setMouseButton(button, p.pressed) else true;
        if (!changed) return .{};

        const notif_body = try rpc.mouseButtonNotification(alloc, button, p.pressed, p.px, p.cell, p.view_offset, self.currentMods(), p.clicks);
        return .{ .broadcast = .{ .event = .mouse_button, .body = notif_body } };
    }

    /// Keeps `get_input_state`'s cursor fields current, and -- only when
    /// the pointer crossed into a new cell -- broadcasts a `mouse_move`
    /// notification to `"mouse_move"` subscribers. Per-pixel motion
    /// within one cell is dropped (the host already coalesces most of it,
    /// and an xterm mouse report is cell-granular anyway).
    fn handleReportMouseMove(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.ReportMouseMoveParams, alloc, req.params);
        defer parsed.deinit();
        const p = parsed.value;

        const cell_changed = self.ctx.pointer.cursor_cell.row != p.cell.row or
            self.ctx.pointer.cursor_cell.col != p.cell.col;
        self.ctx.pointer.cursor_px = .{ .x = p.px.x, .y = p.px.y };
        self.ctx.pointer.cursor_cell = .{ .row = p.cell.row, .col = p.cell.col };
        if (!cell_changed) return .{};

        const notif_body = try rpc.mouseMoveNotification(alloc, p.px, p.cell, self.currentMods());
        return .{ .broadcast = .{ .event = .mouse_move, .body = notif_body } };
    }

    fn handleSubscribe(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.SubscribeParams, alloc, req.params);
        defer parsed.deinit();

        // Atomically with arming the fan-out -- see `protocol.SubscribeParams`.
        // An unknown pane is ignored rather than failing the subscribe: the
        // pane may have been destroyed between the spawn and the connect,
        // and an unattached connection is sent nothing anyway. A refused
        // token or role is not ignored: it is the caller's to hear about.
        if (self.session) |session| {
            if (parsed.value.context) |context| {
                try self.bindContext(session, context, parsed.value.token);
            } else if (parsed.value.pane) |pane_handle| {
                self.bindPane(pane_handle) catch |err| switch (err) {
                    DispatchError.UnknownPane => {},
                    else => |e| return e,
                };
            }
        }
        self.subscriptions = Subscriptions.fromNames(parsed.value.events);

        return self.reply(alloc, req, protocol.SubscribeResult{ .subscribed = parsed.value.events });
    }

    fn handleGetInputState(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        var keys = std.ArrayList([]const u8).empty;
        defer keys.deinit(alloc);
        var buttons = std.ArrayList([]const u8).empty;
        defer buttons.deinit(alloc);
        if (self.inputState()) |in| {
            var kit = in.keys_down.iterator();
            while (kit.next()) |k| try keys.append(alloc, k.name());
            var bit = in.mouse_buttons_down.iterator();
            while (bit.next()) |b| try buttons.append(alloc, b.name());
        }

        return self.reply(alloc, req, protocol.InputStateResult{
            .keys_down = keys.items,
            .mouse_buttons_down = buttons.items,
            .cursor_px = .{ .x = self.ctx.pointer.cursor_px.x, .y = self.ctx.pointer.cursor_px.y },
            .cursor_cell = .{ .row = self.ctx.pointer.cursor_cell.row, .col = self.ctx.pointer.cursor_cell.col },
        });
    }

    fn handleGetImageInfo(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.ImageInfoParams, alloc, req.params);
        defer parsed.deinit();

        const info = self.ctx.imageInfo(parsed.value.handle) orelse return DispatchError.UnknownImage;
        return self.reply(alloc, req, protocol.ImageInfoResult{ .width = info.width, .height = info.height });
    }

    /// Resolves an optional `row`/`col` pair against `layer`'s current
    /// cursor -- shared by `draw_image`/`draw_icon`, matching
    /// `write_text`'s documented (if not yet wired in there) convention:
    /// omitted means "at the cursor," same as it would for text. Doesn't
    /// itself scroll or otherwise validate -- `Layer.resolveRow` (called
    /// downstream by `drawImage`/`drawIcon` themselves) still
    /// handles a resulting row that's out of bounds.
    fn resolveAnchor(layer: *const core.Layer, row: ?usize, col: ?usize) struct { row: usize, col: usize } {
        return .{ .row = row orelse layer.cursor.row, .col = col orelse layer.cursor.col };
    }

    fn handleDrawImage(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.DrawImageParams, alloc, req.params);
        defer parsed.deinit();
        const p = parsed.value;
        const layer = try self.resolveLayer(p.layer);

        const info = self.ctx.imageInfo(p.handle) orelse return DispatchError.UnknownImage;
        const orientation = core.ImageOrientation.fromExif(p.orientation) orelse return DispatchError.InvalidImageOrientation;
        const anchor = resolveAnchor(layer, p.row, p.col);
        layer.drawImageOriented(
            p.handle,
            anchor.row,
            anchor.col,
            @min(p.row_span, max_layout_cells),
            @min(p.col_span, max_layout_cells),
            info.width,
            info.height,
            self.ctx.cell_px_w,
            self.ctx.cell_px_h,
            p.scale,
            .{ .x = p.src_x, .y = p.src_y, .w = p.src_w, .h = p.src_h },
            orientation,
        );
        return .{};
    }

    /// `draw_icon`: resolves `name` against the icon catalog
    /// (`Context.iconHandle`, populated by `glyphwire-host` scanning
    /// `assets/icons/`) and draws it into exactly one cell -- an icon is
    /// scoped to a single cell for now.
    /// `Layer.drawIcon` just needs the handle -- no dimensions/cell
    /// metrics to look up, unlike `handleDrawImage`, since an icon always
    /// scales the whole source image into the whole cell.
    fn handleDrawIcon(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.DrawIconParams, alloc, req.params);
        defer parsed.deinit();
        const p = parsed.value;
        const layer = try self.resolveLayer(p.layer);

        const icon_handle = self.ctx.iconHandle(p.name) orelse return DispatchError.UnknownIcon;
        const anchor = resolveAnchor(layer, p.row, p.col);
        const metadata_id = try self.resolveMetadata(p.metadata_id);
        const opts: core.Layer.IconDrawOpts = .{
            .scale = try parseIconOption(core.IconScale, p.scale, .fit),
            .h_align = try parseIconOption(core.HAlign, p.h_align, .center),
            .v_align = try parseIconOption(core.VAlign, p.v_align, .center),
            .max_w = p.max_w,
            .max_h = p.max_h,
            .metadata_id = metadata_id,
        };
        if (p.foreground) {
            layer.drawIconOver(icon_handle, anchor.row, anchor.col, opts);
        } else {
            layer.drawIcon(icon_handle, anchor.row, anchor.col, opts);
        }
        return .{};
    }

    /// `tag_metadata`: sets exactly one cell's `metadata_id`, nothing else
    /// -- see `Layer.tagMetadata`'s doc comment. `metadata_id` is
    /// validated the same way `write_text`/`draw_icon`'s is
    /// (`resolveMetadata`), erroring `UnknownMetadata` on a bad handle.
    fn handleTagMetadata(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.TagMetadataParams, alloc, req.params);
        defer parsed.deinit();
        const p = parsed.value;
        const layer = try self.resolveLayer(p.layer);
        const metadata_id = try self.resolveMetadata(p.metadata_id);
        layer.tagMetadata(p.row, p.col, metadata_id, p.focus);
        return .{};
    }

    /// `clear`: resets a region of the given layer's (default: root's)
    /// cells to blank. `rows`/`cols` default to "the rest of the layer
    /// from `row`/`col`" (clamped to 0 if `row`/`col` is already past the
    /// edge), so an all-defaulted `clear()` wipes everything.
    fn handleClear(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.ClearParams, alloc, req.params);
        defer parsed.deinit();
        const p = parsed.value;

        const layer = try self.resolveLayer(p.layer);
        const rows = p.rows orelse (if (p.row < layer.height) layer.height - p.row else 0);
        const cols = p.cols orelse (if (p.col < layer.width) layer.width - p.col else 0);
        const bg = try optColorFromJson(p.bg);
        layer.clearFill(p.row, p.col, rows, cols, bg);
        if (p.history) layer.clearHistory();
        return .{};
    }

    /// `set_bg`: `clear`'s region with only the background repainted, so
    /// moving a highlight costs a message instead of a row of text. Same
    /// region defaulting `handleClear` does.
    fn handleSetBg(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.SetBgParams, alloc, req.params);
        defer parsed.deinit();
        const p = parsed.value;

        const layer = try self.resolveLayer(p.layer);
        const rows = p.rows orelse (if (p.row < layer.height) layer.height - p.row else 0);
        const cols = p.cols orelse (if (p.col < layer.width) layer.width - p.col else 0);
        layer.fillBg(p.row, p.col, rows, cols, try colorFromJson(p.bg));
        return .{};
    }

    /// `set_fg`: `set_bg` for the text colour -- see `core.Layer.fillFg`.
    fn handleSetFg(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.SetFgParams, alloc, req.params);
        defer parsed.deinit();
        const p = parsed.value;

        const layer = try self.resolveLayer(p.layer);
        const rows = p.rows orelse (if (p.row < layer.height) layer.height - p.row else 0);
        const cols = p.cols orelse (if (p.col < layer.width) layer.width - p.col else 0);
        layer.fillFg(p.row, p.col, rows, cols, try colorFromJson(p.fg));
        return .{};
    }

    /// `set_underline`: `set_bg` for the underline channel -- a mark applied
    /// over text already on the grid, without the caller having to know what
    /// colours are under it. See `core.Layer.fillUnderline` for why an
    /// editor needs this rather than threading the underline through every
    /// write that touches the row.
    fn handleSetUnderline(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.SetUnderlineParams, alloc, req.params);
        defer parsed.deinit();
        const p = parsed.value;

        const ul = try parseUnderline(p.underline, p.underline_color);
        const layer = try self.resolveLayer(p.layer);
        const rows = p.rows orelse (if (p.row < layer.height) layer.height - p.row else 0);
        const cols = p.cols orelse (if (p.col < layer.width) layer.width - p.col else 0);
        layer.fillUnderline(p.row, p.col, rows, cols, ul);
        return .{};
    }

    /// A client-side convenience for aspect-ratio-aware placement (the
    /// client's job, not the server's) — lets a
    /// client compute how many cells an image needs without hardcoding the
    /// session's cell pixel metrics, which otherwise live only in
    /// `Context.cell_px_w`/`cell_px_h` and glyphwire-host's matching
    /// constants.
    fn handleGetCellMetrics(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        return self.reply(alloc, req, protocol.CellMetricsResult{
            .cell_px_w = self.ctx.cell_px_w,
            .cell_px_h = self.ctx.cell_px_h,
        });
    }

    fn handleGetDisplayOptions(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const names: core.NameEllipsis = if (self.session) |s| s.name_ellipsis else .middle;
        return self.reply(alloc, req, protocol.DisplayOptionsResult{ .name_ellipsis = @tagName(names) });
    }

    /// Builds an owned `core.TableStyle` from wire JSON -- `box_style`
    /// always ends up an owned copy (defaulted to a duped `"box"` when
    /// omitted) so `TableStyle.deinit` can always safely free it. Shared
    /// by `handleCreateTable` and `handleTableSetStyle`.
    fn resolveTableStyle(alloc: std.mem.Allocator, s: protocol.TableStyle) !core.TableStyle {
        const box_style = try alloc.dupe(u8, s.box_style orelse "box");
        errdefer alloc.free(box_style);
        const wire_bgs: []const ?protocol.Color = s.column_header_bg orelse &.{};
        const column_header_bg = try alloc.alloc(?core.Color, wire_bgs.len);
        errdefer alloc.free(column_header_bg);
        for (wire_bgs, column_header_bg) |src, *dst| dst.* = if (src) |c| try colorFromJson(c) else null;
        return .{
            .borders = s.borders,
            .header_separator = s.header_separator,
            .box_style = box_style,
            .alt_row_bg = if (s.alt_row_bg) |c| try colorFromJson(c) else null,
            .header_fg = if (s.header_fg) |c| try colorFromJson(c) else null,
            .header_bg = if (s.header_bg) |c| try colorFromJson(c) else null,
            .column_header_bg = column_header_bg,
            .row_height = std.math.clamp(s.row_height, 1, max_layout_cells),
            .max_icon_px = s.max_icon_px,
        };
    }

    /// `create_table`: builds the table's columns and style, then
    /// `Context.createTable` stores it on the resolved layer (root when
    /// omitted) at the resolved anchor (cursor-defaulted, same convention
    /// `draw_icon` already uses). No rows yet -- nothing to
    /// paint until `table_set_rows`.
    fn handleCreateTable(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.CreateTableParams, alloc, req.params);
        defer parsed.deinit();
        const p = parsed.value;
        const layer = try self.resolveLayer(p.layer);
        const anchor = resolveAnchor(layer, p.row, p.col);

        const talloc = self.ctx.alloc;
        const columns = try talloc.alloc(core.TableColumn, p.columns.len);
        var built: usize = 0;
        errdefer {
            for (columns[0..built]) |c| c.deinit(talloc);
            talloc.free(columns);
        }
        for (p.columns, 0..) |cj, i| {
            columns[i] = .{
                .kind = try parseTableOption(core.ColumnKind, cj.kind, .text),
                .sortable = cj.sortable,
                .case_insensitive = cj.case_insensitive,
                .focus = cj.focus,
                .width = @min(cj.width, max_layout_cells),
                .min_width = @min(cj.min_width, max_layout_cells),
                .h_align = try parseTableOption(core.HAlign, cj.h_align, .start),
                .overflow = try parseTableOption(core.TableOverflow, cj.overflow, .ellipsis),
                // Last, so an option that doesn't parse can't leak it.
                .name = try talloc.dupe(u8, cj.name),
            };
            built = i + 1;
        }

        const style = try resolveTableStyle(talloc, p.style);
        const table_handle = try self.ctx.createTable(self.surfaceOr(p.layer), anchor.row, anchor.col, columns, style);

        return self.reply(alloc, req, protocol.CreateTableResult{ .handle = table_handle });
    }

    /// `destroy_table`: blanks the table's painted region and frees it
    /// (`Context.destroyTable`).
    fn handleDestroyTable(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.DestroyTableParams, alloc, req.params);
        defer parsed.deinit();
        const p = parsed.value;
        self.ctx.destroyTable(p.table) catch |err| switch (err) {
            error.UnknownTable => return DispatchError.UnknownTable,
            else => return err,
        };
        return .{};
    }

    /// Builds a `core.OutlineStyle`, duping the marker glyphs so the
    /// outline owns them (same treatment `resolveTableStyle` gives
    /// `box_style`). Omitted markers default to the pointing triangles.
    fn resolveOutlineStyle(talloc: std.mem.Allocator, js: protocol.OutlineStyle) !core.OutlineStyle {
        const collapsed = try talloc.dupe(u8, js.marker_collapsed orelse "\u{25B8}");
        errdefer talloc.free(collapsed);
        const expanded = try talloc.dupe(u8, js.marker_expanded orelse "\u{25BE}");
        errdefer talloc.free(expanded);
        return .{
            .indent = js.indent,
            .marker_collapsed = collapsed,
            .marker_expanded = expanded,
            .marker_fg = if (js.marker_fg) |c| try colorFromJson(c) else null,
            .alt_row_bg = if (js.alt_row_bg) |c| try colorFromJson(c) else null,
            .tag_row = js.tag_row,
        };
    }

    fn handleCreateOutline(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.CreateOutlineParams, alloc, req.params);
        defer parsed.deinit();
        const p = parsed.value;
        const layer = try self.resolveLayer(p.layer);
        const anchor = resolveAnchor(layer, p.row, p.col);
        const width = @min(p.width orelse (layer.width -| anchor.col), max_layout_cells);

        const style = try resolveOutlineStyle(self.ctx.alloc, p.style);
        errdefer style.deinit(self.ctx.alloc);
        const outline_handle = try self.ctx.createOutline(self.surfaceOr(p.layer), anchor.row, anchor.col, width, style);

        return self.reply(alloc, req, protocol.CreateOutlineResult{ .handle = outline_handle });
    }

    fn handleDestroyOutline(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.DestroyOutlineParams, alloc, req.params);
        defer parsed.deinit();
        const p = parsed.value;
        self.ctx.destroyOutline(p.outline) catch |err| switch (err) {
            error.UnknownOutline => return DispatchError.UnknownOutline,
            else => return err,
        };
        return .{};
    }

    /// Builds the owned `core.OutlineNode` list from the wire shape,
    /// resolving each node's icon name against the catalog at this point
    /// (the "fail loud on an unknown name where it's used" rule
    /// `draw_icon` and `table_set_rows` already follow). Everything lands
    /// in one fresh arena (`core.OutlineNodes`), dropped whole if a later
    /// node fails, so a bad node can't leave a half-built list behind.
    fn buildOutlineNodes(self: *Dispatcher, in: []const protocol.OutlineNode) !core.OutlineNodes {
        var storage = std.heap.ArenaAllocator.init(self.ctx.alloc);
        errdefer storage.deinit();
        const talloc = storage.allocator();

        const nodes = try talloc.alloc(core.OutlineNode, in.len);
        for (in, 0..) |nj, i| {
            const runs = try talloc.alloc(core.Layer.TextRun, nj.runs.len);
            for (nj.runs, 0..) |rj, ri| {
                runs[ri] = .{
                    .text = try talloc.dupe(u8, rj.text),
                    .fg = if (rj.fg) |c| try colorFromJson(c) else core.default_style.fg,
                    .bg = if (rj.bg) |c| core.Background{ .color = try colorFromJson(c) } else null,
                    .metadata_id = rj.metadata_id,
                };
            }
            const icon: ?core.ImageHandle = if (nj.icon) |name|
                self.ctx.iconHandle(name) orelse return DispatchError.UnknownIcon
            else
                null;
            nodes[i] = .{
                .depth = nj.depth,
                .runs = runs,
                .icon = icon,
                .metadata_id = nj.metadata_id,
                .collapsible = nj.collapsible,
                .collapsed = nj.collapsed,
            };
        }
        return .{ .storage = storage, .nodes = nodes };
    }

    /// `outline_set_nodes`: replaces the node list wholesale and draws
    /// fresh at the anchor, scrolling the layer terminal-style -- the
    /// `render` path, same as `table_set_rows`.
    fn handleOutlineSetNodes(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.OutlineSetNodesParams, alloc, req.params);
        defer parsed.deinit();
        const p = parsed.value;
        const ref = self.ctx.findOutline(p.outline) orelse return DispatchError.UnknownOutline;
        const layer = ref.layer;
        const outline = ref.object;

        const nodes = try self.buildOutlineNodes(p.nodes);
        outline.setNodes(nodes);
        try outline.render(layer, self.ctx);
        return .{};
    }

    /// `outline_set_collapsed`: the height-changing mutation. Reflows the
    /// layer around the outline (`core.Layer.reflowAt`) and redraws it --
    /// see `core.Outline.setNodeCollapsed` for why this can't be the
    /// in-place repaint a table re-sort gets.
    fn handleOutlineSetCollapsed(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.OutlineSetCollapsedParams, alloc, req.params);
        defer parsed.deinit();
        const p = parsed.value;
        const ref = self.ctx.findOutline(p.outline) orelse return DispatchError.UnknownOutline;
        const layer = ref.layer;
        const outline = ref.object;

        outline.setNodeCollapsed(layer, self.ctx, p.node, p.collapsed) catch |err| switch (err) {
            error.OutlineNodeOutOfRange => return DispatchError.OutlineNodeOutOfRange,
            else => return err,
        };
        return outlineViewFollow(alloc, ref.layer_handle, layer, outline, p.node);
    }

    /// Scrolls the layer's view back to the toggled node if it landed off
    /// screen, and reports the move as a `scroll` broadcast so a
    /// subscriber (glyphwire-shell tracks this) stays in step -- the same
    /// notification `scroll_view` itself emits. `focus` is the node that
    /// was toggled, or null for a whole-list change with no one node to
    /// point at. No move, no broadcast. `layer_handle` is the layer the
    /// outline is on; the root goes out as a null `layer`, the way every
    /// root `scroll` does. See `core.Outline.desiredViewScroll`.
    fn outlineViewFollow(
        alloc: std.mem.Allocator,
        layer_handle: core.LayerHandle,
        layer: *core.Layer,
        outline: *core.Outline,
        focus: ?usize,
    ) !HandleResult {
        const want = outline.desiredViewScroll(layer, focus) orelse return .{};
        const now = layer.scrollView(want, null);
        const wire_layer: ?core.LayerHandle = if (layer_handle == core.root_layer_handle) null else layer_handle;
        const body = try rpc.scrollNotification(alloc, wire_layer, now, layer.history_len);
        return .{ .broadcast = .{ .event = .scroll, .body = body } };
    }

    /// `outline_set_all_collapsed`: one reflow and one repaint for the
    /// whole list, rather than the N a client would pay sending one
    /// `outline_set_collapsed` per node.
    fn handleOutlineSetAllCollapsed(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.OutlineSetAllCollapsedParams, alloc, req.params);
        defer parsed.deinit();
        const p = parsed.value;
        const ref = self.ctx.findOutline(p.outline) orelse return DispatchError.UnknownOutline;
        const layer = ref.layer;
        const outline = ref.object;

        try outline.setAllCollapsed(layer, self.ctx, p.collapsed, p.depth);
        return outlineViewFollow(alloc, ref.layer_handle, layer, outline, null);
    }

    fn handleOutlineSetStyle(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.OutlineSetStyleParams, alloc, req.params);
        defer parsed.deinit();
        const p = parsed.value;
        const ref = self.ctx.findOutline(p.outline) orelse return DispatchError.UnknownOutline;
        const layer = ref.layer;
        const outline = ref.object;

        const style = try resolveOutlineStyle(self.ctx.alloc, p.style);
        outline.setStyle(style);
        try outline.render(layer, self.ctx);
        return .{};
    }

    /// `outline_get_state`: structured config, not rendered cells -- those
    /// are already readable through the layer's `get_cells`, exactly as
    /// for a table. `visible` per node saves a client re-deriving the
    /// collapse walk to find out what is actually on screen.
    fn handleOutlineGetState(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.OutlineGetStateParams, alloc, req.params);
        defer parsed.deinit();
        const p = parsed.value;
        const outline = (self.ctx.findOutline(p.outline) orelse return DispatchError.UnknownOutline).object;

        const nodes = try alloc.alloc(protocol.OutlineNodeState, outline.nodes.len);
        defer alloc.free(nodes);
        for (outline.nodes, 0..) |n, i| {
            nodes[i] = .{
                .depth = n.depth,
                .collapsible = n.collapsible,
                .collapsed = n.collapsed,
                .visible = false,
            };
        }
        var it = outline.visibleIter();
        while (it.next()) |v| nodes[v.index].visible = true;

        return self.reply(alloc, req, protocol.OutlineStateResult{
            .nodes = nodes,
            .node_count = outline.nodes.len,
            .visible_rows = outline.visibleRows(),
            .style = .{
                .indent = outline.style.indent,
                .marker_collapsed = outline.style.marker_collapsed,
                .marker_expanded = outline.style.marker_expanded,
                .marker_fg = if (outline.style.marker_fg) |c| colorToJson(c) else null,
                .alt_row_bg = if (outline.style.alt_row_bg) |c| colorToJson(c) else null,
                .tag_row = outline.style.tag_row,
            },
            .painted = .{
                .row = outline.painted.row,
                .col = outline.painted.col,
                .rows = outline.painted.rows,
                .cols = outline.painted.cols,
            },
            .revision = outline.revision,
        });
    }

    fn handleCreateRect(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.CreateRectParams, alloc, req.params);
        defer parsed.deinit();
        const p = parsed.value;
        const rect_handle = self.ctx.createRect(self.surfaceOr(p.layer), .{
            .x = p.x,
            .y = p.y,
            .w = p.w,
            .h = p.h,
            .color = try colorFromJson(p.color),
            .line_width = p.line_width,
            .filled = p.filled,
        }) catch |err| switch (err) {
            error.UnknownLayer => return DispatchError.UnknownLayer,
            else => |e| return e,
        };
        return .{ .response = try self.responseBody(alloc, req, protocol.CreateRectResult{ .handle = rect_handle }) };
    }

    fn handleUpdateRect(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.UpdateRectParams, alloc, req.params);
        defer parsed.deinit();
        const p = parsed.value;
        self.ctx.updateRect(p.rect, .{
            .x = p.x,
            .y = p.y,
            .w = p.w,
            .h = p.h,
            .color = if (p.color) |c| try colorFromJson(c) else null,
            .line_width = p.line_width,
            .filled = p.filled,
        }) catch |err| switch (err) {
            error.UnknownRect => return DispatchError.UnknownRect,
        };
        return .{};
    }

    fn handleDestroyRect(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.DestroyRectParams, alloc, req.params);
        defer parsed.deinit();
        const p = parsed.value;
        self.ctx.destroyRect(p.rect) catch |err| switch (err) {
            error.UnknownRect => return DispatchError.UnknownRect,
        };
        return .{};
    }

    /// `set_drop_target`: shows, moves or (`mode: "none"`) clears the
    /// layer's drop-target highlight. See `core.DropTarget`.
    fn handleSetDropTarget(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.SetDropTargetParams, alloc, req.params);
        defer parsed.deinit();
        const p = parsed.value;
        const Mode = enum { none, layer, cells, insert };
        const mode = std.meta.stringToEnum(Mode, p.mode) orelse return DispatchError.InvalidDropTarget;
        const target: ?core.DropTarget = switch (mode) {
            .none => null,
            .layer => .layer,
            .cells => .{ .cells = .{
                .row = p.row orelse return DispatchError.InvalidDropTarget,
                .col = p.col orelse return DispatchError.InvalidDropTarget,
                .rows = p.rows orelse 1,
                .cols = p.cols orelse 1,
            } },
            .insert => .{ .insert = .{
                .row = p.row orelse return DispatchError.InvalidDropTarget,
                .col = p.col orelse return DispatchError.InvalidDropTarget,
                .rows = p.rows orelse 1,
            } },
        };
        self.ctx.setDropTarget(self.surfaceOr(p.layer), target) catch |err| switch (err) {
            error.UnknownLayer => return DispatchError.UnknownLayer,
        };
        return .{};
    }

    /// `start_drag`: queues the drag for glyphwire-host, which begins it
    /// on its main thread if the press that asked for it is still down.
    /// See `Context.requestDrag`.
    fn handleStartDrag(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.StartDragParams, alloc, req.params);
        defer parsed.deinit();
        self.ctx.requestDrag(parsed.value) catch |err| switch (err) {
            error.EmptyDrag => return DispatchError.EmptyDrag,
            else => |e| return e,
        };
        return .{};
    }

    fn handleCreateNinePatch(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.CreateNinePatchParams, alloc, req.params);
        defer parsed.deinit();
        const p = parsed.value;
        const style = self.ctx.ninePatchStyle(p.style) orelse return DispatchError.UnknownNinePatchStyle;
        const np_handle = self.ctx.createNinePatch(self.surfaceOr(p.layer), .{
            .style = style,
            .row = p.row,
            .col = p.col,
            .rows = p.rows,
            .cols = p.cols,
        }) catch |err| switch (err) {
            error.UnknownLayer => return DispatchError.UnknownLayer,
            else => |e| return e,
        };
        return .{ .response = try self.responseBody(alloc, req, protocol.CreateNinePatchResult{ .handle = np_handle }) };
    }

    fn handleUpdateNinePatch(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.UpdateNinePatchParams, alloc, req.params);
        defer parsed.deinit();
        const p = parsed.value;
        const style: ?core.NinePatchStyle = if (p.style) |name|
            self.ctx.ninePatchStyle(name) orelse return DispatchError.UnknownNinePatchStyle
        else
            null;
        self.ctx.updateNinePatch(p.nine_patch, .{
            .style = style,
            .row = p.row,
            .col = p.col,
            .rows = p.rows,
            .cols = p.cols,
        }) catch |err| switch (err) {
            error.UnknownNinePatch => return DispatchError.UnknownNinePatch,
        };
        return .{};
    }

    fn handleDestroyNinePatch(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.DestroyNinePatchParams, alloc, req.params);
        defer parsed.deinit();
        const p = parsed.value;
        self.ctx.destroyNinePatch(p.nine_patch) catch |err| switch (err) {
            error.UnknownNinePatch => return DispatchError.UnknownNinePatch,
        };
        return .{};
    }

    /// One `table_set_rows` cell: dupes `display` (or joins `spans`'
    /// texts into it, one `CellRun` per span -- exactly one of the two,
    /// else `InvalidSpans`), resolves `sort_key`
    /// (a raw JSON number/string -- see `protocol.TableCell`'s doc comment,
    /// falling back to a copy of `display` for anything else or when
    /// omitted), resolves `icon`'s name against the icon catalog (erroring
    /// `UnknownIcon` immediately, same "fail loud at the point of use"
    /// treatment `draw_icon`'s `name` already gets), and validates
    /// `metadata_id` the same way `write_text`/`draw_icon`'s already is.
    fn buildTableCell(self: *Dispatcher, alloc: std.mem.Allocator, cj: protocol.TableCell) !core.TableCell {
        var display: []u8 = undefined;
        var runs: []core.CellRun = &.{};
        if (cj.display) |d| {
            if (cj.spans != null) return DispatchError.InvalidSpans;
            display = try alloc.dupe(u8, d);
        } else if (cj.spans) |spans| {
            var text: std.ArrayList(u8) = .empty;
            errdefer text.deinit(alloc);
            runs = try alloc.alloc(core.CellRun, spans.len);
            errdefer alloc.free(runs);
            for (spans, runs) |s, *r| {
                try text.appendSlice(alloc, s.text);
                r.* = .{
                    .end = text.items.len,
                    .fg = try optColorFromJson(s.fg),
                    .bg = try optColorFromJson(s.bg),
                    .metadata_id = try self.resolveMetadata(s.metadata_id),
                    .deco = .{
                        .underline = try parseUnderline(s.underline, s.underline_color),
                        .strike = s.strikethrough orelse false,
                    },
                };
            }
            display = try text.toOwnedSlice(alloc);
        } else return DispatchError.InvalidSpans;
        errdefer alloc.free(display);
        errdefer alloc.free(runs);

        const sort_key: core.SortKey = if (cj.sort_key) |v| switch (v) {
            .integer => |n| .{ .number = @floatFromInt(n) },
            .float => |n| .{ .number = n },
            .string => |s| .{ .text = try alloc.dupe(u8, s) },
            else => .{ .text = try alloc.dupe(u8, display) },
        } else .{ .text = try alloc.dupe(u8, display) };
        errdefer sort_key.deinit(alloc);

        const icon_handle: ?core.ImageHandle = if (cj.icon) |name|
            self.ctx.iconHandle(name) orelse return DispatchError.UnknownIcon
        else
            null;

        const metadata_id = try self.resolveMetadata(cj.metadata_id);

        return .{
            .display = display,
            .sort_key = sort_key,
            .icon = icon_handle,
            .fg = if (cj.fg) |c| try colorFromJson(c) else null,
            .metadata_id = metadata_id,
            .runs = runs,
        };
    }

    fn buildTableRow(self: *Dispatcher, alloc: std.mem.Allocator, row_json: []const protocol.TableCell) !core.TableRow {
        const cells = try alloc.alloc(core.TableCell, row_json.len);
        var built: usize = 0;
        errdefer {
            for (cells[0..built]) |c| c.deinit(alloc);
            alloc.free(cells);
        }
        for (row_json, 0..) |cj, ci| {
            cells[ci] = try self.buildTableCell(alloc, cj);
            built = ci + 1;
        }
        return .{ .cells = cells };
    }

    /// Builds every row `table_set_rows` sent, fully independent of
    /// `core.Table.setRows` (which takes ownership of the result and
    /// handles a shape mismatch itself) -- kept as its own self-contained
    /// `errdefer` scope so a failure partway through building doesn't
    /// leave a dangling `errdefer` active around the later `setRows` call
    /// in `handleTableSetRows`, which already frees `rows` itself on its
    /// own error path.
    fn buildTableRows(self: *Dispatcher, alloc: std.mem.Allocator, rows_json: []const []const protocol.TableCell) ![]core.TableRow {
        const rows = try alloc.alloc(core.TableRow, rows_json.len);
        var built: usize = 0;
        errdefer {
            for (rows[0..built]) |r| r.deinit(alloc);
            alloc.free(rows);
        }
        for (rows_json, 0..) |row_json, ri| {
            rows[ri] = try self.buildTableRow(alloc, row_json);
            built = ri + 1;
        }
        return rows;
    }

    /// `table_set_rows`: replaces every row, re-sorts per the table's
    /// current sort state, and repaints (`Table.render`) -- see
    /// table.zig's header on why this needs no host/main.zig
    /// changes to actually show up.
    fn handleTableSetRows(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.TableSetRowsParams, alloc, req.params);
        defer parsed.deinit();
        const p = parsed.value;
        const ref = self.ctx.findTable(p.table) orelse return DispatchError.UnknownTable;
        const layer = ref.layer;
        const table = ref.object;

        const rows = try self.buildTableRows(self.ctx.alloc, p.rows);
        table.setRows(rows) catch |err| switch (err) {
            error.TableRowShapeMismatch => return DispatchError.TableRowShapeMismatch,
        };
        try table.render(layer, self.ctx);
        return .{};
    }

    /// `table_set_sort`: `column`/`direction` both defaulted (`null`/
    /// `"none"`) mean "back to insertion order" -- see
    /// `core.Table.sortedIndices`. Repaints immediately, same as
    /// `table_set_rows` -- this is the message a future sort-aware
    /// `glyphwire-shell` click handler would call.
    fn handleTableSetSort(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.TableSetSortParams, alloc, req.params);
        defer parsed.deinit();
        const p = parsed.value;
        const ref = self.ctx.findTable(p.table) orelse return DispatchError.UnknownTable;
        const layer = ref.layer;
        const table = ref.object;

        const dir = try parseTableOption(core.SortDirection, p.direction, .none);
        table.setSort(p.column, dir);
        // `repaint`, not `render`: a re-sort keeps the same rows and
        // footprint, so it redraws in place at the table's current
        // position instead of scrolling the layer terminal-style a
        // second time (which, for a table already scrolled once on its
        // first `render`, drops all but its last rows). See
        // `core.Table.repaint`.
        try table.repaint(layer, self.ctx);
        return .{};
    }

    /// `table_set_style`: replaces the table's whole style (e.g. toggling
    /// `alt_row_bg` on/off) and repaints.
    fn handleTableSetStyle(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.TableSetStyleParams, alloc, req.params);
        defer parsed.deinit();
        const p = parsed.value;
        const ref = self.ctx.findTable(p.table) orelse return DispatchError.UnknownTable;
        const layer = ref.layer;
        const table = ref.object;

        const style = try resolveTableStyle(self.ctx.alloc, p.style);
        table.setStyle(style);
        try table.render(layer, self.ctx);
        return .{};
    }

    /// `table_get_state`: reads back a table's structured config (columns,
    /// sort, style, row count, revision) -- not its rendered cells, which
    /// are already readable through the owning layer's normal `get_cells`
    /// (a table paints into ordinary cells, see table.zig's
    /// header), so there's no separate "get rendered table" message.
    /// For a future client that needs to know e.g. which columns are
    /// sortable before deciding what a header click should do.
    fn handleTableGetState(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.TableGetStateParams, alloc, req.params);
        defer parsed.deinit();
        const p = parsed.value;
        const table = (self.ctx.findTable(p.table) orelse return DispatchError.UnknownTable).object;

        const columns = try alloc.alloc(protocol.ColumnState, table.columns.len);
        defer alloc.free(columns);
        for (table.columns, 0..) |c, i| {
            columns[i] = .{
                .name = c.name,
                .kind = @tagName(c.kind),
                .sortable = c.sortable,
                .case_insensitive = c.case_insensitive,
                .focus = c.focus,
                .width = c.width,
                .min_width = c.min_width,
                .h_align = @tagName(c.h_align),
                .overflow = @tagName(c.overflow),
            };
        }

        const header_bgs = try alloc.alloc(?protocol.Color, table.style.column_header_bg.len);
        defer alloc.free(header_bgs);
        for (table.style.column_header_bg, header_bgs) |src, *dst| dst.* = if (src) |c| colorToJson(c) else null;

        return self.reply(alloc, req, protocol.TableStateResult{
            .columns = columns,
            .row_count = table.rows.len,
            .sort_column = table.sort_column,
            .sort_direction = @tagName(table.sort_dir),
            .style = .{
                .borders = table.style.borders,
                .header_separator = table.style.header_separator,
                .box_style = table.style.box_style,
                .alt_row_bg = if (table.style.alt_row_bg) |c| colorToJson(c) else null,
                .header_fg = if (table.style.header_fg) |c| colorToJson(c) else null,
                .header_bg = if (table.style.header_bg) |c| colorToJson(c) else null,
                .column_header_bg = if (header_bgs.len > 0) header_bgs else null,
                .row_height = table.style.row_height,
                .max_icon_px = table.style.max_icon_px,
            },
            .painted = .{
                .row = table.painted.row,
                .col = table.painted.col,
                .rows = table.painted.rows,
                .cols = table.painted.cols,
            },
            .revision = table.revision,
        });
    }

    // ── Selection & clipboard ──────────────────────────────────────────

    fn pointFromWire(p: protocol.SelectionPointWire) core.SelectionPoint {
        return .{ .above = p.above, .col = p.col };
    }

    /// Broadcasts the resolved layer's current selection as a `selection`
    /// notification -- shared tail of `set_selection` / `update_selection`
    /// / `clear_selection`, so all three fan out the same shape.
    fn selectionBroadcast(alloc: std.mem.Allocator, layer: *const core.Layer) !HandleResult {
        const body = try rpc.selectionNotification(alloc, layer.sel.range);
        return .{ .broadcast = .{ .event = .selection, .body = body } };
    }

    fn handleSetSelection(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.SetSelectionParams, alloc, req.params);
        defer parsed.deinit();
        const layer = try self.resolveLayer(parsed.value.layer);
        layer.sel.set(pointFromWire(parsed.value.anchor), pointFromWire(parsed.value.active));
        return selectionBroadcast(alloc, layer);
    }

    fn handleUpdateSelection(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.UpdateSelectionParams, alloc, req.params);
        defer parsed.deinit();
        const layer = try self.resolveLayer(parsed.value.layer);
        layer.sel.updateActive(pointFromWire(parsed.value.active));
        return selectionBroadcast(alloc, layer);
    }

    fn handleClearSelection(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.LayerOnlyParams, alloc, req.params);
        defer parsed.deinit();
        const layer = try self.resolveLayer(parsed.value.layer);
        layer.sel.clear();
        return selectionBroadcast(alloc, layer);
    }

    fn handleGetSelection(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.LayerOnlyParams, alloc, req.params);
        defer parsed.deinit();
        const layer = try self.resolveLayer(parsed.value.layer);
        const state: protocol.SelectionState = if (layer.sel.range) |s| .{
            .active = true,
            .anchor = .{ .above = s.anchor.above, .col = s.anchor.col },
            .active_end = .{ .above = s.active.above, .col = s.active.col },
        } else .{ .active = false };
        return self.reply(alloc, req, state);
    }

    fn handleGetSelectionText(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.LayerOnlyParams, alloc, req.params);
        defer parsed.deinit();
        const layer = try self.resolveLayer(parsed.value.layer);
        const text = (try layer.sel.text(alloc)) orelse try alloc.dupe(u8, "");
        defer alloc.free(text);
        return self.reply(alloc, req, protocol.SelectionTextResult{ .text = text });
    }

    /// Builds the `HighlightState` response for `layer`: every currently
    /// highlighted id with its stored JSON blob (null for a dangling id).
    fn highlightStateResponse(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope, layer: *const core.Layer) !HandleResult {
        const ids = layer.sel.highlighted_ids.items;
        const entries = try alloc.alloc(protocol.HighlightEntry, ids.len);
        defer alloc.free(entries);
        for (ids, entries) |mid, *e| e.* = .{ .id = mid, .json = self.ctx.metadataJson(mid) };
        return self.reply(alloc, req, protocol.HighlightState{ .entries = entries });
    }

    fn handleToggleHighlight(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.ToggleHighlightParams, alloc, req.params);
        defer parsed.deinit();
        const p = parsed.value;
        const layer = try self.resolveLayer(p.layer);

        // Resolve the cell to a metadata id the same way `get_metadata`
        // does, honouring `view_offset` for a click made while scrolled
        // back. A cell with no tag is a no-op (the set is unchanged).
        const metadata_id = if (p.row < layer.height and p.col < layer.width)
            (if (p.view_offset > 0)
                layer.viewRow(p.view_offset, p.row)[p.col].metadata_id
            else
                layer.cell(p.row, p.col).metadata_id)
        else
            null;
        if (metadata_id) |mid| try layer.sel.toggleHighlight(mid);

        return self.highlightStateResponse(alloc, req, layer);
    }

    /// `activate_at`: the keyboard twin of glyphwire-host's table header
    /// and outline marker clicks. A sortable header under the cell cycles
    /// its sort; otherwise an outline node picked by
    /// `core.Outline.activateAt` toggles (with the same view-follow and
    /// `scroll` broadcast as `outline_set_collapsed`). Reports which, or
    /// `"none"` so the caller can fall back to its own action. Server-side
    /// so glyphwire-shell never scans the grid to find a header or node.
    fn handleActivateAt(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.ActivateAtParams, alloc, req.params);
        defer parsed.deinit();
        const p = parsed.value;
        const layer = try self.resolveLayer(p.layer);

        if (layer.sortableHeaderAt(p.row, p.col, p.view_offset)) |hit| {
            hit.table.cycleSortOnColumn(hit.col);
            try hit.table.repaint(layer, self.ctx);
            return .{ .response = try self.responseBody(alloc, req, protocol.ActivateAtResult{
                .action = "sorted",
                .offset = layer.view_scroll,
            }) };
        }

        if (layer.outlineNodeAt(p.row, p.col, p.view_offset, .activate)) |hit| {
            try hit.outline.setNodeCollapsed(layer, self.ctx, hit.node, null);
            var result = try outlineViewFollow(alloc, self.surfaceOr(p.layer) orelse core.root_layer_handle, layer, hit.outline, hit.node);
            errdefer if (result.broadcast) |b| alloc.free(b.body);

            // Where the node landed after the reflow and any view follow:
            // live row `top_live + span.row`, shown at that plus the
            // view offset.
            var node_row: ?usize = null;
            if (hit.outline.visibleSpan(hit.node)) |span| {
                const screen = hit.outline.top_live + @as(i64, @intCast(span.row)) + @as(i64, @intCast(layer.view_scroll));
                if (screen >= 0 and screen < @as(i64, @intCast(layer.height))) node_row = @intCast(screen);
            }
            result.response = try self.responseBody(alloc, req, protocol.ActivateAtResult{
                .action = "toggled",
                .offset = layer.view_scroll,
                .row = node_row,
            });
            return result;
        }

        return .{ .response = try self.responseBody(alloc, req, protocol.ActivateAtResult{
            .action = "none",
            .offset = layer.view_scroll,
        }) };
    }

    fn handleSetHighlight(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.SetHighlightParams, alloc, req.params);
        defer parsed.deinit();
        const layer = try self.resolveLayer(parsed.value.layer);
        try layer.sel.setHighlights(parsed.value.ids);
        return self.highlightStateResponse(alloc, req, layer);
    }

    fn handleClearHighlight(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.LayerOnlyParams, alloc, req.params);
        defer parsed.deinit();
        const layer = try self.resolveLayer(parsed.value.layer);
        layer.sel.clearHighlights();
        return self.highlightStateResponse(alloc, req, layer);
    }

    fn handleGetHighlight(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.LayerOnlyParams, alloc, req.params);
        defer parsed.deinit();
        const layer = try self.resolveLayer(parsed.value.layer);
        return self.highlightStateResponse(alloc, req, layer);
    }

    fn handleSetClipboard(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const parsed = try parseParams(protocol.SetClipboardParams, alloc, req.params);
        defer parsed.deinit();
        const session = self.session orelse return DispatchError.NoContextSession;
        const files = parsed.value.files orelse &.{};
        for (files) |f| {
            if (!std.fs.path.isAbsolute(f)) return DispatchError.InvalidClipboardFiles;
        }
        try session.setClipboardFiles(parsed.value.text, files, parsed.value.cut);
        return .{};
    }

    fn handleGetClipboard(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        const session = self.session orelse return DispatchError.NoContextSession;
        // On for remote programs by default: remote zoe's `p` and
        // salacommander's paste read it. A host that would rather not let
        // the remote box see this machine's clipboard turns
        // `remote_clipboard_read` off. Writing it (`set_clipboard`) stays
        // open either way, as OSC 52 writes are in a plain terminal.
        if (self.origin != .local and !session.remote_clipboard_read) return DispatchError.RemoteNotAllowed;
        return self.reply(alloc, req, protocol.ClipboardResult{
            .text = session.clipboardText(),
            .files = session.clipboardFiles(),
            .cut = session.clipboard_cut,
        });
    }

    /// `get_errors`: returns this connection's buffered failed-notification
    /// records (oldest first) plus `dropped` -- how many were lost to a
    /// full ring since the last call -- then drains the ring. Empty and
    /// `dropped: 0` for a connection that never subscribed to `"error"`,
    /// since nothing gets recorded in that case. See
    /// `Dispatcher.recordError`.
    /// `sync`: changes nothing and answers `{}`. Messages on a connection
    /// are applied in order, so the reply means everything the client sent
    /// before it has been applied. A client ending each frame's batch with
    /// one (`Client.Batch.sendSynced`) keeps at most one frame in flight:
    /// it can't send the next until the server has caught up with this
    /// one, so input that arrives meanwhile queues on the client and folds
    /// into one frame instead of the server falling behind frame by frame.
    fn handleSync(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        return self.reply(alloc, req, struct {}{});
    }

    fn handleGetErrors(self: *Dispatcher, alloc: std.mem.Allocator, req: Envelope) anyerror!HandleResult {
        var entries: std.ArrayList(protocol.DispatchErrorEntry) = .empty;
        defer entries.deinit(alloc);
        var i: usize = 0;
        while (i < self.error_ring_len) : (i += 1) {
            const e = &self.error_ring[(self.error_ring_start + i) % error_ring_capacity];
            try entries.append(alloc, .{ .method = e.method(), .code = e.code, .seq = e.seq });
        }

        const body = try self.responseBody(alloc, req, protocol.ErrorsResult{ .errors = entries.items, .dropped = self.error_dropped });

        // Drain: the reply is built, so these are now delivered.
        self.error_ring_start = 0;
        self.error_ring_len = 0;
        self.error_dropped = 0;
        return .{ .response = body };
    }
};
