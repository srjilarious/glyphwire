// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: MPL-2.0

const std = @import("std");
const builtin = @import("builtin");
const core = @import("core.zig");
const wire = @import("wire.zig");
const net_read = @import("net_read.zig");
const protocol = @import("protocol.zig");
const codec = @import("codec.zig");
const msgpack = @import("msgpack.zig");
const client_ops = @import("client_ops.zig");
const dispatch = @import("dispatch.zig");

pub const PxPos = core.PxPos;
pub const CellPos = core.CellPos;

/// Byte sequence `Client.connect` writes to the process's own real stdout
/// the moment it successfully connects, to tell a launcher that captures
/// its stdout/stderr by default (`glyphwire-shell`'s `Prompt.runCommand`,
/// which otherwise assumes any spawned command is a plain,
/// non-glyphwire-aware program echoing to a terminal) that this process
/// is drawing to the grid itself over its own wire connection instead --
/// see `connect`'s doc comment. A leading NUL byte makes it vanishingly unlikely a
/// plain program's real output would ever start with this exact sequence.
pub const handshake_marker = "\x00glyphwire-handshake-v1\x00";

/// Writes `handshake_marker` to the real process stdout and flushes it
/// immediately -- see its doc comment. Private: `Client.connect` is the
/// only caller, since folding the handshake into connecting itself is the
/// whole point (see `connect`'s doc comment).
fn signalHandshake(io: std.Io) !void {
    var buf: [handshake_marker.len]u8 = undefined;
    var w = std.Io.File.stdout().writer(io, &buf);
    try w.interface.writeAll(handshake_marker);
    try w.interface.flush();
}

/// Reads `GLYPHWIRE_PANE` from the process's own environment -- the pane a
/// `spawn_in_pane` child was seated in. Null when unset (the program has
/// the window to itself) or unparseable.
///
/// The pane this process was seated in (`GLYPHWIRE_PANE`), or null when it
/// has the window to itself.
///
/// Process-global rather than per-connection because a pane binding is a
/// property of the *process*: a program's drawing `Client` and its paired
/// `InputListener` are two separate connections that must land in the same
/// pane, and the listener never sees the caller's environment map. Set once
/// by `notePaneFromEnviron` and read by every `connect` afterwards, so a
/// program seated in a pane needs no pane-aware code of its own -- which is
/// what lets an unmodified `gw-shell` or `zoe` run inside one.
///
/// Not read from a global environment block, because this module is used by
/// binaries that don't link libc and this std provides no libc-free global
/// `environ`.
var process_pane: ?core.PaneHandle = null;

/// The encoding every connection this process opens speaks (see
/// `wire.Format`). MessagePack unless `GLYPHWIRE_WIRE=json` says
/// otherwise -- the escape hatch for watching a client's traffic with
/// `nc -U` / `jq`, or comparing the two encodings.
var process_wire_format: wire.Format = .msgpack;

/// Reads `GLYPHWIRE_WIRE` (`json` or `msgpack`) into
/// `process_wire_format`. An unknown value is ignored.
pub fn noteWireFormatFromEnviron(environ_map: *const std.process.Environ.Map) void {
    const raw = environ_map.get("GLYPHWIRE_WIRE") orelse return;
    process_wire_format = std.meta.stringToEnum(wire.Format, raw) orelse return;
}

/// The encoding `Client.connect` / `InputListener.connect` will use.
pub fn processWireFormat() wire.Format {
    return process_wire_format;
}

/// Records `GLYPHWIRE_PANE` from an environment map. `connectFromEnv`
/// calls this itself; a program that connects by explicit socket path
/// (`glyphwire-shell`) should call it once at startup, before connecting.
/// Harmless to call more than once, and a no-op when the variable is unset
/// or unparseable.
/// Also picks up `GLYPHWIRE_LAYER` (see `noteSurfaceFromEnviron`), which
/// is deliberately *not* nested behind the pane variable: the two are
/// independent, and a program in a panel usually has no pane at all --
/// `GLYPHWIRE_PANE` is set only by a multiplexer.
pub fn notePaneFromEnviron(environ_map: *const std.process.Environ.Map) void {
    noteSurfaceFromEnviron(environ_map);
    noteWireFormatFromEnviron(environ_map);
    noteContextFromEnviron(environ_map);
    const raw = environ_map.get("GLYPHWIRE_PANE") orelse return;
    process_pane = core.parseHandle(core.PaneHandle, raw);
}

/// The layer this process was told to draw on (`GLYPHWIRE_LAYER`), or
/// null when it has its context to itself.
///
/// Process-global for the same reason `process_pane` is: it describes
/// where the *program* lives, and every connection it opens has to agree.
/// What sets it is a shell that is itself embedded in someone else's
/// layer (`gw-shell --embed`, salacommander's Ctrl+` panel): its children
/// draw inline, and inline means "in the panel", not on the root layer
/// underneath it.
var process_surface: ?core.LayerHandle = null;

/// Records `GLYPHWIRE_LAYER` from an environment map -- called by
/// `notePaneFromEnviron`, so `connectFromEnv` picks it up too.
pub fn noteSurfaceFromEnviron(environ_map: *const std.process.Environ.Map) void {
    const raw = environ_map.get("GLYPHWIRE_LAYER") orelse return;
    noteSurface(core.parseHandle(core.LayerHandle, raw));
}

/// Sets the layer every later `connect` declares as its surface, for a
/// program that knows its layer without an environment variable -- and
/// for putting it back to null, which is what "I draw on the root layer"
/// means.
pub fn noteSurface(layer: ?core.LayerHandle) void {
    process_surface = layer;
}

/// The layer this process draws on by default, if it was given one.
pub fn processSurface() ?core.LayerHandle {
    return process_surface;
}

/// The pane this process is seated in, if any -- see `process_pane`.
pub fn processPane() ?core.PaneHandle {
    return process_pane;
}

fn paneFromEnv() ?core.PaneHandle {
    return process_pane;
}

/// The context this process was started on (`GLYPHWIRE_CTX`) and the
/// token that lets it in (`GLYPHWIRE_TOKEN`) -- see `core.AccessToken`.
/// Process-global for the reason `process_pane` is: a program's `Client`
/// and its `InputListener` both have to present them. Every connection
/// this process opens attaches to `process_context` as its first message;
/// without one it is attached to nothing, and the host refuses whatever
/// it sends until it `createContext`s a context of its own.
var process_context: ?core.ContextHandle = null;
var process_token: ?core.AccessToken = null;

/// Set by gw-shell for a plain terminal job: the job's terminal
/// (`/dev/pts/N`), whose output the shell is copying onto the context in
/// `GLYPHWIRE_CTX`. Every descendant inherits that context, which is
/// how a glyphwire program typed at a terminal draws inline. One whose
/// stdin, stdout and stderr are all elsewhere was not started on that
/// terminal (a build an agent ran in the job, its output on a pipe), and
/// drawing there would put two programs on one screen. `connect` moves
/// such a program onto a context of its own, behind the one on screen
/// (`leaveTerminal`).
pub const terminal_tty_env = "GLYPHWIRE_TERMINAL_TTY";

var process_terminal_tty_buf: [128]u8 = undefined;
var process_terminal_tty_len: usize = 0;

/// Records `GLYPHWIRE_CTX` / `GLYPHWIRE_TOKEN` (and
/// `GLYPHWIRE_TERMINAL_TTY`) from an environment map -- called by
/// `notePaneFromEnviron`, so `connectFromEnv` picks them up too. A token
/// of the wrong length is ignored, as if it were unset, and so is a
/// terminal name too long to keep.
pub fn noteContextFromEnviron(environ_map: *const std.process.Environ.Map) void {
    if (environ_map.get("GLYPHWIRE_CTX")) |raw| {
        process_context = core.parseHandle(core.ContextHandle, raw);
    }
    if (environ_map.get("GLYPHWIRE_TOKEN")) |raw| {
        if (raw.len == @sizeOf(core.AccessToken)) process_token = raw[0..@sizeOf(core.AccessToken)].*;
    }
    process_terminal_tty_len = 0;
    if (environ_map.get(terminal_tty_env)) |raw| {
        if (raw.len <= process_terminal_tty_buf.len) {
            @memcpy(process_terminal_tty_buf[0..raw.len], raw);
            process_terminal_tty_len = raw.len;
        }
    }
}

/// Whether any of fds 0, 1 and 2 is the terminal `tty` names. Linux
/// only (`/proc/self/fd`), as gw-shell's pty is; elsewhere nothing sets
/// `GLYPHWIRE_TERMINAL_TTY` to ask.
fn onTerminal(io: std.Io, tty: []const u8) bool {
    const links = [_][]const u8{ "/proc/self/fd/0", "/proc/self/fd/1", "/proc/self/fd/2" };
    for (links) |link| {
        var buf: [256]u8 = undefined;
        const n = std.Io.Dir.readLinkAbsolute(io, link, &buf) catch continue;
        if (std.mem.eql(u8, buf[0..n], tty)) return true;
    }
    return false;
}

/// libc's `setenv`, for a program linking libc -- every one that starts
/// others does (gw-shell, zoe, salacommander). One that doesn't has no
/// children to tell, and `setEnv` does nothing there.
const libc = struct {
    extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
};

fn setEnv(name: [*:0]const u8, value: [*:0]const u8) void {
    if (builtin.link_libc) _ = libc.setenv(name, value, 1);
}

/// Points this process's own environment at `grant`, for the programs it
/// starts: they draw where it does. `GLYPHWIRE_LAYER` is emptied rather
/// than unset (`unsetenv` would pull entries out from under the
/// environment array `std.Io` captured, see `pty.buildEnvWithout`); an
/// empty one parses as no layer.
///
/// Reaches only children started from libc's live environment (gw-shell's
/// jobs). `std.Io` spawns with the array it captured at startup, which
/// this stops editing once it adds a variable: a program spawning that
/// way passes an environment of its own (`applib`'s `Panel.openedEnv`).
pub fn exportSeat(grant: ContextGrant) void {
    var ctx_buf: [16]u8 = undefined;
    const ctx_z = std.fmt.bufPrintSentinel(&ctx_buf, "{d}", .{@intFromEnum(grant.context)}, 0) catch return;
    var token_z: [@sizeOf(core.AccessToken) + 1]u8 = undefined;
    @memcpy(token_z[0..@sizeOf(core.AccessToken)], &grant.token);
    token_z[@sizeOf(core.AccessToken)] = 0;
    setEnv("GLYPHWIRE_CTX", ctx_z.ptr);
    setEnv("GLYPHWIRE_TOKEN", @ptrCast(&token_z));
    setEnv("GLYPHWIRE_LAYER", "");
}

/// Sets the context and token every later `connect` attaches with, for a
/// program that has them without an environment variable: a test serving
/// its own `Server`, or `gw-shell` starting its own headless one. A null
/// `token` attaches without one, which only works for a connection the
/// host already granted access (a remote session's).
pub fn noteContext(context: ?core.ContextHandle, token: ?core.AccessToken) void {
    process_context = context;
    process_token = token;
    // A seat the program chose itself isn't the inherited one the
    // terminal check is about.
    process_terminal_tty_len = 0;
}

/// The context this process attaches to by default, and its token.
pub fn processContext() ?core.ContextHandle {
    return process_context;
}

pub fn processToken() ?core.AccessToken {
    return process_token;
}

/// Where a new connection binds itself first: a context (with the token
/// that lets it in), a pane, or nothing. `fromProcess` is what
/// `Client.connect` and `InputListener.connect` use.
pub const Seat = struct {
    context: ?core.ContextHandle = null,
    token: ?core.AccessToken = null,
    pane: ?core.PaneHandle = null,

    /// This process's own `GLYPHWIRE_CTX` / `GLYPHWIRE_TOKEN` /
    /// `GLYPHWIRE_PANE`. The context wins when there is one: it names
    /// exactly where the program was started, where a pane only says
    /// which rectangle.
    pub fn fromProcess() Seat {
        return .{ .context = process_context, .token = process_token, .pane = process_pane };
    }
};

/// What `createContext` hands back: the new context and the token a
/// second connection (the paired `InputListener`, a `gw-shell --embed`)
/// presents to `attachContext` to act on it too.
pub const ContextGrant = core.ContextGrant;

/// The most recent JSON-RPC error a request on this thread got back --
/// what `error.RemoteError` stands for. Thread-local because a `Client`
/// is used from one thread, and a caller that wants the detail reads it
/// right after the failing call.
pub const RemoteErrorInfo = struct {
    code: i64 = 0,
    name_buf: [64]u8 = undefined,
    name_len: u8 = 0,

    /// The host's name for the failure (`"ContextAccessDenied"`,
    /// `"UnknownLayer"`, ...).
    pub fn name(self: *const RemoteErrorInfo) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    fn set(self: *RemoteErrorInfo, code: i64, message: []const u8) void {
        self.code = code;
        const n = @min(message.len, self.name_buf.len);
        @memcpy(self.name_buf[0..n], message[0..n]);
        self.name_len = @intCast(n);
    }
};

threadlocal var last_remote_error: RemoteErrorInfo = .{};

/// The error behind the last `error.RemoteError` on this thread.
pub fn lastRemoteError() *const RemoteErrorInfo {
    return &last_remote_error;
}

/// Reads `body` as a response and fails with `error.RemoteError` when it
/// is an error response, recording which in `last_remote_error`.
fn checkRemoteError(format: wire.Format, alloc: std.mem.Allocator, body: []const u8) !void {
    const probe = codec.parseErrorProbe(format, alloc, body) catch return;
    defer probe.deinit();
    const e = probe.value.@"error" orelse return;
    last_remote_error.set(e.code, e.message);
    return error.RemoteError;
}

/// A glyphwire client: wraps connecting to `GLYPHWIRE_SOCK`, encoding and
/// framing (MessagePack by default, JSON on request -- see `format`), and
/// request/response correlation, so a program doesn't have to
/// hand-build JSON strings to speak the protocol (as the early test clients
/// did). One request in flight at a time -- every method here is a
/// synchronous send-then-wait-for-one-frame call, which is all any client
/// in this codebase needs so far.
///
/// Meant to grow a C ABI wrapper later (see docs) so non-Zig programs can
/// link against it too; kept as a plain struct with explicit alloc/io
/// rather than anything Zig-idiom-specific (comptime options, allocator-free
/// slices, etc.) to keep that translation straightforward when it happens.
pub const Client = struct {
    io: std.Io,
    alloc: std.mem.Allocator,
    stream: std.Io.net.Stream,
    /// This connection's encoding, fixed at `connect`. See `wire.Format`.
    format: wire.Format = .json,
    decoder: wire.FrameDecoder = .{},
    next_id: i64 = 1,
    /// Ceiling on how long a single `readFrame` (i.e. any `request`) will
    /// block waiting for the server's response frame before giving up with
    /// `error.Timeout`. Every method on this type is a synchronous
    /// send-then-wait-for-one-frame round trip against a mutex-guarded,
    /// strictly-in-order dispatcher, so a legitimate response is always a
    /// few milliseconds away -- a read that stalls for this long means the
    /// peer is wedged or gone, and blocking forever there just turns a
    /// dead server into a hung client (or, in the test suites that drive a
    /// library-bound `Server`, a hung test process). 30s is far past any
    /// real round trip while still bounded; a test that wants to *assert*
    /// the timeout fires can shorten this field after `connect`.
    read_timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(30_000), .clock = .awake } },
    /// The context `leaveTerminal` made for this program, while nothing
    /// has replaced it. A program that `createContext`s anyway gets that
    /// context made behind too, and this one goes: it only stood in for
    /// the terminal the program was turned away from.
    stand_in: ?core.ContextHandle = null,

    /// Wire volume written on this connection since it was opened: total
    /// JSON-RPC body bytes, and how many frames they were sent in. Two
    /// adds per flush, always on -- they are what tells a client whether
    /// a redraw that feels slow over `--ssh` is round trips (frames) or
    /// payload (bytes), and guessing between those two from the outside
    /// is exactly what made salacommander's remote pane lag hard to pin
    /// down. Read-only to callers; nothing here resets them.
    bytes_sent: u64 = 0,
    frames_sent: u64 = 0,

    pub const ConnectError = std.Io.net.UnixAddress.InitError || std.Io.net.UnixAddress.ConnectError;
    pub const NoSessionError = error{NoSession};

    /// Connects and signals the handshake (`handshake_marker`, see its doc
    /// comment) in the same step -- only a glyphwire-aware program ever
    /// calls `connect` in the first place, so there's no case where a
    /// caller would want one without the other; folding it in here means
    /// every current and future caller gets it automatically instead of
    /// having to remember a separate call. Also the natural place to grow
    /// an options-carrying variant later (e.g. requesting a dedicated
    /// fullscreen layer at connect time) without every call site needing
    /// to change again. Handshake failures are swallowed rather than
    /// propagated: a hiccup writing to stdout shouldn't take down the
    /// actual wire connection this call exists to establish.
    pub fn connect(io: std.Io, alloc: std.mem.Allocator, socket_path: []const u8) ConnectError!Client {
        return connectAs(io, alloc, socket_path, process_wire_format);
    }

    /// `connect`, speaking `format` rather than the process's default.
    pub fn connectAs(io: std.Io, alloc: std.mem.Allocator, socket_path: []const u8, format: wire.Format) ConnectError!Client {
        const addr = try std.Io.net.UnixAddress.init(socket_path);
        const stream = try addr.connect(io);
        signalHandshake(io) catch {};
        var client: Client = .{
            .io = io,
            .alloc = alloc,
            .stream = stream,
            .format = format,
            .decoder = .{ .format = format },
        };
        // A write that fails here means the connection is already gone;
        // the first real message will surface that.
        client.writePreamble() catch {};
        client.attachSeat(.fromProcess());
        client.attachSurfaceFromEnv();
        if (process_terminal_tty_len > 0) client.leaveTerminal();
        return client;
    }

    /// The check `terminal_tty_env` describes, made once per process by
    /// its first `connect` (every program here connects its `Client`
    /// before its `InputListener`, which then follows the seat this
    /// settles). A program on the job's terminal stays. Any other is put
    /// on a new context behind the one on screen in the same pane --
    /// `create_context` with `behind` and `default_scrollback` --
    /// and the process seat and environment follow it, so its listener
    /// and its children land there too. Either way the variable is
    /// emptied for the children, which are judged by their own shell.
    ///
    /// A program that then makes a context of its own (zoe) has that one
    /// made behind as well, in place of this one: see `stand_in`.
    ///
    /// A failure leaves the program where it was, drawing inline as it
    /// always did. An older host ignores both params and makes the
    /// context on top, with no scrollback: shown rather than behind, but
    /// still not drawn over the job.
    fn leaveTerminal(self: *Client) void {
        const tty = process_terminal_tty_buf[0..process_terminal_tty_len];
        process_terminal_tty_len = 0;
        setEnv(terminal_tty_env, "");
        if (onTerminal(self.io, tty)) return;

        const grant = self.createContextWith(.{ .default_scrollback = true, .behind = true }) catch |err| {
            std.log.warn("glyphwire: not on the terminal in {s}, but no context of its own: {t}", .{ terminal_tty_env, err });
            return;
        };
        self.stand_in = grant.context;
        noteContext(grant.context, grant.token);
        process_surface = null;
        exportSeat(grant);
    }

    /// Binds this connection to where the program was started: its
    /// `GLYPHWIRE_CTX` with `GLYPHWIRE_TOKEN`, or failing a context its
    /// `GLYPHWIRE_PANE` (what a window manager seated nowhere in
    /// particular has). A no-op with neither, which leaves the connection
    /// attached to nothing until it `createContext`s.
    ///
    /// Called from `connect`, so *every* client is pane- and context-
    /// correct with no code of its own -- the property that lets an
    /// unmodified `gw-shell` or `zoe` run inside a pane. It is
    /// deliberately the connection's first message: everything else this
    /// client sends is ordered behind it on the same stream, so there is
    /// no window during which the connection is bound to the wrong place.
    /// Failure is logged rather than propagated, because a write that
    /// fails here means the connection is already gone and the next call
    /// will surface it; a refused token shows up as the next request's
    /// `error.RemoteError`.
    pub fn attachSeat(self: *Client, seat: Seat) void {
        if (seat.context) |context| {
            const token: ?[]const u8 = if (seat.token) |*t| t else null;
            self.notify("attach_context", .{ .context = context, .token = token }) catch |err| {
                std.log.warn("glyphwire: attach_context({d}) failed: {t}", .{ context, err });
            };
            return;
        }
        const pane = seat.pane orelse return;
        self.attachPane(pane) catch |err| {
            std.log.warn("glyphwire: attach_pane({d}) failed: {t}", .{ pane, err });
        };
    }

    /// Declares this connection's surface from `GLYPHWIRE_LAYER`, if it is
    /// set -- the layer every later message that omits `layer` resolves
    /// to. A no-op otherwise, which is every program that has its context
    /// to itself.
    ///
    /// Sent from `connect`, right behind `attach_pane`, for the same
    /// reason: a program launched inside someone else's panel draws there
    /// without a line of layer-aware code, and nothing it sends can land
    /// on the wrong layer first.
    pub fn attachSurfaceFromEnv(self: *Client) void {
        const layer = process_surface orelse return;
        self.attachLayer(layer) catch |err| {
            std.log.warn("glyphwire: attach_layer({d}) failed: {t}", .{ layer, err });
        };
    }

    /// `attach_layer(layer?)` -- a notification. Points this connection's
    /// omitted-`layer` messages at `layer`; null restores the context's
    /// root layer. The layer-level counterpart of `attach_pane`: it says
    /// where this connection lives, and needs no role to say it.
    pub fn attachLayer(self: *Client, layer: ?core.LayerHandle) !void {
        try self.notify("attach_layer", .{ .layer = layer });
    }

    /// Discovery: connects using `GLYPHWIRE_SOCK` from
    /// `environ_map`, or returns `error.NoSession` if it isn't set. Callers
    /// that want to degrade gracefully (per "never partially assume the
    /// grid is present") should treat any error from this the same way.
    pub fn connectFromEnv(
        io: std.Io,
        alloc: std.mem.Allocator,
        environ_map: *const std.process.Environ.Map,
    ) (ConnectError || NoSessionError)!Client {
        const socket_path = environ_map.get("GLYPHWIRE_SOCK") orelse return error.NoSession;
        notePaneFromEnviron(environ_map);
        return connect(io, alloc, socket_path);
    }

    /// `connectFromEnv`, speaking `format` whatever `GLYPHWIRE_WIRE` says
    /// -- for a tool whose job is the bytes themselves (`gw-probe`
    /// sends and prints raw JSON).
    pub fn connectFromEnvAs(
        io: std.Io,
        alloc: std.mem.Allocator,
        environ_map: *const std.process.Environ.Map,
        format: wire.Format,
    ) (ConnectError || NoSessionError)!Client {
        const socket_path = environ_map.get("GLYPHWIRE_SOCK") orelse return error.NoSession;
        notePaneFromEnviron(environ_map);
        return connectAs(io, alloc, socket_path, format);
    }

    /// Closes the connection. First drains it: `write_text`/`set_property`
    /// and friends are notifications, so the server may still be
    /// processing ones already sent when a short-lived client (e.g.
    /// `glyphwire-ls`) reaches the end of its run -- a plain socket close
    /// says nothing about whether the *server* has caught up, only that
    /// this client is done *sending*. A caller like glyphwire-shell that
    /// waits for the child process to exit and then queries state on its
    /// *own* connection (see `Prompt.submitLine`) would otherwise race
    /// the server's dispatch of this connection's last few notifications,
    /// intermittently reading stale state. One final request-response
    /// round trip forces that: this connection's dispatch is strictly
    /// in-order and mutex-guarded, so the response can't arrive until
    /// every prior notification has been applied, and any later lock
    /// acquisition by another connection's dispatch thread is guaranteed
    /// (standard mutex acquire/release semantics) to observe them.
    /// The round trip is `sync`, which any connection may send, attached
    /// to a context or not.
    pub fn deinit(self: *Client) void {
        self.sync() catch {};
        self.decoder.deinit(self.alloc);
        self.stream.close(self.io);
    }

    // Every notification op, written once in client_ops.zig and aliased
    // here and on `Batch` with the same list. See `client_ops.Ops`.
    const ops = client_ops.Ops(Client);

    // -- Text, clearing and the cursor --
    pub const writeText = ops.writeText;
    pub const writeSpans = ops.writeSpans;
    pub const setBg = ops.setBg;
    pub const setFg = ops.setFg;
    pub const setUnderline = ops.setUnderline;
    pub const setCursor = ops.setCursor;
    pub const insertCells = ops.insertCells;
    pub const deleteCells = ops.deleteCells;
    pub const moveContent = ops.moveContent;
    pub const tagMetadata = ops.tagMetadata;
    pub const clear = ops.clear;

    // -- Images and icons --
    pub const destroyImage = ops.destroyImage;
    pub const drawImage = ops.drawImage;
    pub const drawIcon = ops.drawIcon;

    // -- Layers and contexts --
    pub const destroyLayer = ops.destroyLayer;
    pub const adoptLayer = ops.adoptLayer;
    pub const setContextTitle = ops.setContextTitle;
    pub const setTheme = ops.setTheme;
    pub const setDividerStyle = ops.setDividerStyle;
    pub const setThemeByName = ops.setThemeByName;
    pub const setWindowScrollbar = ops.setWindowScrollbar;
    pub const setCaretLayer = ops.setCaretLayer;
    pub const setCaretVisible = ops.setCaretVisible;
    pub const setCaretShape = ops.setCaretShape;
    pub const setKeyRepeat = ops.setKeyRepeat;
    pub const destroyContext = ops.destroyContext;
    pub const activateContext = ops.activateContext;
    pub const adoptContext = ops.adoptContext;

    // -- Panes --
    pub const setWindowPrefix = ops.setWindowPrefix;
    pub const sendWindowPrefix = ops.sendWindowPrefix;
    pub const setOverlayPane = ops.setOverlayPane;
    pub const destroyTree = ops.destroyTree;
    pub const moveContext = ops.moveContext;
    pub const destroyPane = ops.destroyPane;
    pub const focusPane = ops.focusPane;
    pub const stopRemote = ops.stopRemote;

    // -- Layer properties --
    pub const setLayerPosition = ops.setLayerPosition;
    pub const setLayerCellPosition = ops.setLayerCellPosition;
    pub const setLayerSize = ops.setLayerSize;
    pub const setLayerVisible = ops.setLayerVisible;
    pub const setLayerOpacity = ops.setLayerOpacity;
    pub const setLayerViewport = ops.setLayerViewport;
    pub const setLayerScrollOffset = ops.setLayerScrollOffset;
    pub const setLayerContentExtent = ops.setLayerContentExtent;
    pub const setLayerScrollMode = ops.setLayerScrollMode;
    pub const setLayerBackground = ops.setLayerBackground;
    pub const setLayerShadow = ops.setLayerShadow;
    pub const setLayerResizeEdge = ops.setLayerResizeEdge;
    pub const setLayerPtyMode = ops.setLayerPtyMode;
    pub const setLayerReflow = ops.setLayerReflow;
    pub const setLayerMouseSelect = ops.setLayerMouseSelect;
    pub const setLayerSelectionFlow = ops.setLayerSelectionFlow;
    pub const setLayerMouseReport = ops.setLayerMouseReport;
    pub const setLayerScrollbars = ops.setLayerScrollbars;

    // -- Splits and stacking --
    pub const destroySplit = ops.destroySplit;
    pub const setSplitChildren = ops.setSplitChildren;
    pub const replaceSplitChild = ops.replaceSplitChild;
    pub const setRootSplit = ops.setRootSplit;
    pub const moveDivider = ops.moveDivider;
    pub const raiseLayer = ops.raiseLayer;
    pub const lowerLayer = ops.lowerLayer;

    // -- Tables and outlines --
    pub const destroyTable = ops.destroyTable;
    pub const tableSetRows = ops.tableSetRows;
    pub const tableSetSort = ops.tableSetSort;
    pub const tableSetStyle = ops.tableSetStyle;
    pub const destroyOutline = ops.destroyOutline;
    pub const outlineSetNodes = ops.outlineSetNodes;
    pub const outlineSetCollapsed = ops.outlineSetCollapsed;
    pub const outlineSetAllCollapsed = ops.outlineSetAllCollapsed;
    pub const outlineSetStyle = ops.outlineSetStyle;

    // -- Rects, nine-patches and metadata --
    pub const updateRect = ops.updateRect;
    pub const destroyRect = ops.destroyRect;
    pub const setDropTarget = ops.setDropTarget;
    pub const startDrag = ops.startDrag;
    pub const updateNinePatch = ops.updateNinePatch;
    pub const destroyNinePatch = ops.destroyNinePatch;
    pub const destroyMetadata = ops.destroyMetadata;

    // -- Selection and clipboard --
    pub const setSelection = ops.setSelection;
    pub const updateSelection = ops.updateSelection;
    pub const clearSelection = ops.clearSelection;
    pub const setClipboard = ops.setClipboard;
    pub const setClipboardFiles = ops.setClipboardFiles;

    /// Everything `write_text` can take besides the text, as one options
    /// struct, so one write call covers placement, colours, metadata and
    /// scale without a separate cursor move. `.{}` writes at the root
    /// layer's cursor in the default style. Shared by `Client.writeText`
    /// and `Batch.writeText`.
    pub const TextOpts = struct {
        /// null = the root layer.
        layer: ?core.LayerHandle = null,
        /// Where to start; either omitted keeps the cursor's value on that
        /// axis. Saves the separate `set_property(cursor)` message.
        row: ?usize = null,
        col: ?usize = null,
        fg: ?core.Color = null,
        bg: ?core.Color = null,
        /// Leave each cell's existing background instead of setting `bg`.
        transparent_bg: bool = false,
        metadata_id: ?core.MetadataHandle = null,
        scale: core.TextScale = .x1,
        /// Clip to this many display columns (host-measured, CJK-correct,
        /// never splitting a character). See `core.Layer.WriteOpts`.
        max_cols: ?usize = null,
        /// With `max_cols`: fill the remainder with blank `bg` cells, so a
        /// full-width bar or list row is one write whatever the text.
        pad: bool = false,
        /// `false` keeps the written cells out of any selection's tint
        /// and copied text -- a panel's border and pad. See
        /// `core.Cell.selectable`.
        selectable: bool = true,
        /// A password field's ●s: the cells are never selected or
        /// copied and read back blank from `get_cells`. Draw the mask
        /// glyphs here, never the secret -- this hides the field, it
        /// doesn't hide what's written into it. See `core.Cell.masked`.
        masked: bool = false,
        /// What a selection copies for each glyph this write draws, in
        /// place of the glyph: a vertical presentation form (︒) drawn
        /// for the punctuation it stands for (。). See
        /// `core.Cell.copy_alt`.
        copy_text: ?[]const u8 = null,
        /// `.space` / `.direct` for a row the caller word-wrapped: a
        /// selection copies it joined to the next row instead of with a
        /// line break. See `core.LineJoin`.
        line_join: core.LineJoin = .newline,
        /// Underline the text (`core.Underline`): `.curly` for a
        /// diagnostic squiggle, `.single` for a link. Never applied to
        /// `pad`'s blanks -- see `core.Layer.WriteOpts.underline`.
        underline: core.Underline = .none,
        /// The underline's colour; null follows `fg`. Set it to keep a red
        /// squiggle red under syntax-coloured text.
        underline_color: ?core.Color = null,
        /// A line through the text, in its `fg` (`core.Style.strike`):
        /// Markdown's `~~struck~~`. Like `underline`, never on `pad`'s
        /// blanks.
        strikethrough: bool = false,
    };

    /// One styled piece of a `writeSpans` write. Every null field inherits
    /// the write's `TextOpts` value.
    pub const Span = struct {
        text: []const u8,
        fg: ?core.Color = null,
        bg: ?core.Color = null,
        metadata_id: ?core.MetadataHandle = null,
        transparent_bg: ?bool = null,
        scale: ?core.TextScale = null,
        /// See `TextOpts.underline`. Per span, so one write can underline
        /// part of a syntax-coloured row.
        underline: ?core.Underline = null,
        underline_color: ?core.Color = null,
        /// See `TextOpts.strikethrough`. Per span.
        strikethrough: ?bool = null,
    };

    /// `clear`'s options: the region (defaulting to the whole layer) and
    /// an optional fill colour. Shared by `Client.clear` and
    /// `Batch.clear`.
    /// The options of a call whose only option is where it lands. Kept
    /// a struct, like `TextOpts`, so every call spells its layer the same
    /// way (`.{}` or `.{ .layer = l }`) and an option can join later
    /// without touching the callers.
    pub const LayerOpts = struct {
        /// null = this connection's surface: the root layer, unless it sent
        /// `attach_layer`.
        layer: ?core.LayerHandle = null,
    };

    /// `draw_image`'s placement. The image is anchored at `(row, col)`
    /// (the layer's cursor when either is null, as for `write_text`) and
    /// clipped to `row_span` x `col_span` cells rather than stretched to
    /// fill them, so the image keeps its aspect ratio.
    pub const DrawImageOpts = struct {
        /// null = the surface.
        layer: ?core.LayerHandle = null,
        row: ?usize = null,
        col: ?usize = null,
        row_span: usize,
        col_span: usize,
        /// The uniform factor the image is drawn at: `1.0` is its natural
        /// pixel size, `< 1.0` shrinks it (glyphwire-view passes
        /// `target_width_px / image_width_px` for `--size fit-width`).
        /// Choosing spans that match the *scaled* shape is the caller's
        /// job; `getImageInfo`, `getCellMetrics` and `getSize` give it what
        /// it needs.
        scale: f32 = 1.0,
        /// A sub-rectangle of the image to sample (a sprite sheet); `.{}`
        /// is the whole image.
        src: core.ImageSrcRect = .{},
        /// How the image is turned for display (`glyphwire.imageOrientation`
        /// reads a file's EXIF value). Spans, `scale` and `src` are then
        /// in the turned image's frame: a sideways image fits by its
        /// height as its width.
        orientation: core.ImageOrientation = .normal,
    };

    /// `get_cells`' options.
    pub const CellsOpts = struct {
        /// null = the surface.
        layer: ?core.LayerHandle = null,
        /// Rows of history scrolled back (see `core.Layer.viewRow`); 0 is
        /// the live viewport.
        view_offset: usize = 0,
    };

    pub const ClearOpts = struct {
        /// null = the surface.
        layer: ?core.LayerHandle = null,
        row: usize = 0,
        col: usize = 0,
        /// null = to the layer's edge.
        rows: ?usize = null,
        cols: ?usize = null,
        /// Paint the cleared cells this colour instead of leaving them
        /// transparent -- a solid panel or bar without writing spaces.
        bg: ?core.Color = null,
        /// Drop the layer's scrollback as well (`ED 3`).
        history: bool = false,
    };

    /// `set_bg`'s options: `ClearOpts`' region, with `bg` required --
    /// the call is "paint this background". Shared by `Client.setBg` and
    /// `Batch.setBg`.
    pub const SetBgOpts = struct {
        /// null = the root layer.
        layer: ?core.LayerHandle = null,
        row: usize = 0,
        col: usize = 0,
        /// null = to the layer's edge.
        rows: ?usize = null,
        cols: ?usize = null,
        bg: core.Color,
    };

    /// `set_fg`'s options: `SetBgOpts`' region, with `fg` required.
    /// Shared by `Client.setFg` and `Batch.setFg`.
    pub const SetFgOpts = struct {
        /// null = the root layer.
        layer: ?core.LayerHandle = null,
        row: usize = 0,
        col: usize = 0,
        /// null = to the layer's edge.
        rows: ?usize = null,
        cols: ?usize = null,
        fg: core.Color,
    };

    /// `set_underline`'s options: `SetBgOpts`' region for the underline
    /// channel. Shared by `Client.setUnderline` and `Batch.setUnderline`.
    pub const SetUnderlineOpts = struct {
        /// null = the root layer.
        layer: ?core.LayerHandle = null,
        row: usize = 0,
        col: usize = 0,
        /// null = to the layer's edge.
        rows: ?usize = null,
        cols: ?usize = null,
        underline: core.Underline,
        /// null follows each cell's own `fg`.
        underline_color: ?core.Color = null,
    };

    /// `get_property(layer?, "cursor")` -- a request. The read half of
    /// `setCursor`.
    pub fn getCursor(self: *Client, opts: LayerOpts) !core.Cursor {
        var parsed = try self.request(protocol.CursorResult, "get_property", .{ .layer = opts.layer, .property = "cursor" });
        defer parsed.deinit();
        return .{ .row = parsed.value.result.row, .col = parsed.value.result.col };
    }

    /// `get_property(layer, "revision")` -- a request. Cheap: use this to
    /// decide whether `getCells` is worth calling again, rather than
    /// fetching the full grid every frame regardless of whether it changed.
    /// Waits until the host has applied everything sent before it on this
    /// connection: `sync`, a request with an empty answer.
    pub fn sync(self: *Client) !void {
        var parsed = try self.request(protocol.NoParams, "sync", protocol.NoParams{});
        parsed.deinit();
    }

    pub fn getRevision(self: *Client) !u64 {
        var parsed = try self.request(protocol.RevisionResult, "get_property", .{ .property = "revision" });
        defer parsed.deinit();
        return parsed.value.result.revision;
    }

    /// `get_property("size")` -- a request returning the root layer's
    /// viewport size in cells, i.e. the current window size.
    /// `InputListener` subscribed to `"resize"` is the live-updating
    /// counterpart for a client that wants to react to window resizes
    /// rather than poll; `getLayerSize` is the form for any other layer.
    pub fn getSize(self: *Client) !core.LayerSize {
        var parsed = try self.request(protocol.SizeResult, "get_property", .{ .property = "size" });
        defer parsed.deinit();
        return .{ .cols = parsed.value.result.cols, .rows = parsed.value.result.rows };
    }

    /// `get_cells(layer?, view_offset?)` -- a request returning a full
    /// row-major snapshot of a layer's visible viewport (`opts.layer`
    /// null is the surface), or of it scrolled back `opts.view_offset`
    /// rows into its history. Owns its own parsed JSON arena; caller must
    /// call `.deinit()` on the result.
    pub fn getCells(self: *Client, opts: CellsOpts) !CellsSnapshot {
        const parsed = try self.request(protocol.CellsResult, "get_cells", .{ .layer = opts.layer, .view_offset = opts.view_offset });
        return .{ .parsed = parsed };
    }

    /// `get_property(layer?, "scroll")` -- a request returning a layer's
    /// scrollback view state (`{offset, max}`): `offset` rows of history
    /// currently showing above the live viewport, out of `max` retained.
    /// `scrollView` is how a client moves it; `InputListener` subscribed
    /// to `"scroll"` is the live-updating counterpart.
    pub fn getScroll(self: *Client, opts: LayerOpts) !core.LayerScroll {
        var parsed = try self.request(protocol.ScrollResult, "get_property", .{ .layer = opts.layer, .property = "scroll" });
        defer parsed.deinit();
        return .{ .offset = parsed.value.result.offset, .max = parsed.value.result.max };
    }

    /// `scroll_view(layer?, offset?, delta?)` -- a request that moves a
    /// layer's scrollback view offset (see `core.Layer.scrollView`) and
    /// returns the resulting `{offset, max}`. `offset` is an absolute
    /// target in rows; `delta` is added after; the result is clamped to
    /// `0..max`. Passing neither is a pure query. The server also
    /// broadcasts a `scroll` notification to other `"scroll"` subscribers.
    pub fn scrollView(self: *Client, offset: ?usize, delta: ?i64, opts: LayerOpts) !core.LayerScroll {
        var parsed = try self.request(protocol.ScrollResult, "scroll_view", .{ .layer = opts.layer, .offset = offset, .delta = delta });
        defer parsed.deinit();
        return .{ .offset = parsed.value.result.offset, .max = parsed.value.result.max };
    }

    /// `report_key(key, pressed)` -- a notification, carrying the key's
    /// wire name (`core.Key.name`).
    pub fn reportKey(self: *Client, key: core.Key, pressed: bool) !void {
        try self.notify("report_key", .{ .key = key.name(), .pressed = pressed });
    }

    /// `report_text(text)` -- a notification. `text` is committed text
    /// input as a UTF-8 string of one or more codepoints (already resolved
    /// through the OS keyboard layout / dead keys / IME). Separate from
    /// `reportKey`: see `protocol.TextParams`. The server fans it out to
    /// `"text"` subscribers only; it doesn't update any input down-set.
    pub fn reportText(self: *Client, text: []const u8) !void {
        try self.notify("report_text", .{ .text = text });
    }

    /// `report_mouse_button(button, pressed, px, cell, view_offset, clicks)`
    /// -- a notification. `view_offset` is the root layer's scrollback view
    /// offset at click time (see `core.Layer.view_scroll`); pass 0 from a
    /// reporter that isn't tracking scrollback. `clicks` is the press's
    /// click count (1 = single, 2 = double, 3 = triple).
    pub fn reportMouseButton(self: *Client, button: core.MouseButton, pressed: bool, px: PxPos, cell: CellPos, view_offset: usize, clicks: u8) !void {
        try self.notify("report_mouse_button", .{
            .button = button.name(),
            .pressed = pressed,
            .px = px,
            .cell = cell,
            .view_offset = view_offset,
            .clicks = clicks,
        });
    }

    /// `report_mouse_move(px, cell)` -- a notification. Doesn't trigger a
    /// broadcast server-side (no live move-event stream yet), just keeps
    /// `get_input_state`'s cursor position current.
    pub fn reportMouseMove(self: *Client, px: PxPos, cell: CellPos) !void {
        try self.notify("report_mouse_move", .{ .px = px, .cell = cell });
    }

    /// `subscribe(streams)` -- a request, synchronous so the caller has a clear point after which it's
    /// guaranteed to start receiving notifications for `streams` (e.g.
    /// `.key`, `.mouse_button`) on this connection. See `InputListener`
    /// for a ready-made subscribed connection with a background reader.
    pub fn subscribe(self: *Client, streams: []const dispatch.Stream) !void {
        var names: [@typeInfo(dispatch.Stream).@"enum".field_names.len][]const u8 = undefined;
        var parsed = try self.request(protocol.SubscribeResult, "subscribe", .{ .events = streamNames(streams, &names) });
        defer parsed.deinit();
    }

    /// `load_image(format, bytes)` -- a request using the binary
    /// side-channel: the JSON header frame declares `bytes.len`, then
    /// `bytes` follows directly on the wire (not another framed message),
    /// so the bytes skip JSON's base64. `format` is now parsed
    /// server-side (`"png"`, `"jpeg"`/`"jpg"`, `"bmp"`, `"gif"`) to pick
    /// the header parser that measures the image; an unknown value or bytes
    /// that don't match the declared format fail the request. Returns a
    /// server-generated handle for `get_image_info`/`drawImage`.
    pub fn loadImage(self: *Client, format: []const u8, bytes: []const u8) !core.ImageHandle {
        return self.sendImagePayload("load_image", null, format, bytes);
    }

    /// `update_image(handle, format, bytes)` -- a request on the same
    /// binary side-channel `loadImage` uses, replacing the bytes behind an
    /// existing handle instead of allocating a new one. For a client that
    /// redraws the same slot repeatedly (a `.cbz` page reader stepping
    /// through pages, a refreshing plot), where a `loadImage` per step
    /// would leave one dead image behind each time.
    ///
    /// The replacement may have different natural dimensions than the
    /// image it replaces; cells already drawn from this handle keep the
    /// sampling offsets `drawImage` computed from the *old* size, so a
    /// caller that changes the size should `drawImage` again with a span
    /// sized for the new dimensions -- see `core.Context.updateImage`.
    /// Answers with `handle` itself, so an update loop reads like the
    /// first load.
    pub fn updateImage(self: *Client, handle: core.ImageHandle, format: []const u8, bytes: []const u8) !core.ImageHandle {
        return self.sendImagePayload("update_image", handle, format, bytes);
    }

    /// The shared body of `loadImage`/`updateImage`: a JSON header frame
    /// declaring `bytes.len` (plus the target `handle`, for an update),
    /// then `bytes` written directly to the socket, then the one response
    /// frame carrying the handle. `handle` is `null` for a load, where the
    /// server allocates one.
    fn sendImagePayload(
        self: *Client,
        method: []const u8,
        handle: ?core.ImageHandle,
        format: []const u8,
        bytes: []const u8,
    ) !core.ImageHandle {
        const id = self.next_id;
        self.next_id += 1;

        switch (self.format) {
            // The header declares the count; the bytes follow on their own.
            .json => {
                const body = try codec.request(.json, self.alloc, id, method, .{
                    .format = format,
                    .bytes = bytes.len,
                    .handle = handle,
                }, .{});
                defer self.alloc.free(body);
                try self.frameAndFlush(body);

                var write_buf: [4096]u8 = undefined;
                var w = self.stream.writer(self.io, &write_buf);
                try w.interface.writeAll(bytes);
                try w.interface.flush();
            },
            // MessagePack has a binary type, so the bytes ride inside the
            // message: `{id, method, params: {format, handle, data}}` with
            // `data` last, so everything up to its `bin` header is encoded
            // here and the bytes themselves go straight from the caller's
            // buffer to the socket behind it -- never copied into a body.
            .msgpack => {
                var enc: msgpack.Encoder = .init(self.alloc, .{});
                defer enc.deinit();
                try enc.writeMapLen(3);
                try enc.writeStr("id");
                try enc.writeInt(id);
                try enc.writeStr("method");
                try enc.writeStr(method);
                try enc.writeStr("params");
                try enc.writeMapLen(3);
                try enc.writeStr("format");
                try enc.writeStr(format);
                try enc.writeStr("handle");
                try enc.write(handle);
                try enc.writeStr("data");
                try enc.writeBinHeader(bytes.len);
                const head = enc.written();

                var write_buf: [4096]u8 = undefined;
                var w = self.stream.writer(self.io, &write_buf);
                var len: [4]u8 = undefined;
                std.mem.writeInt(u32, &len, @intCast(head.len + bytes.len), .big);
                try w.interface.writeAll(&len);
                try w.interface.writeAll(head);
                try w.interface.writeAll(bytes);
                try w.interface.flush();
                self.bytes_sent += head.len + bytes.len;
                self.frames_sent += 1;
            },
        }

        const resp_body = try self.readFrame();
        defer self.alloc.free(resp_body);
        const parsed = try codec.parseResult(struct { handle: core.ImageHandle }, self.format, self.alloc, resp_body);
        defer parsed.deinit();
        return parsed.value.result.handle;
    }

    /// `get_image_info(handle)` -- a request returning the image's natural
    /// pixel dimensions.
    pub fn getImageInfo(self: *Client, handle: core.ImageHandle) !core.ImageInfo {
        var parsed = try self.request(protocol.ImageInfoResult, "get_image_info", .{ .handle = handle });
        defer parsed.deinit();
        return .{ .width = parsed.value.result.width, .height = parsed.value.result.height };
    }

    /// `scale`/`h_align`/`v_align`/`max_w`/`max_h` for `drawIcon` --
    /// see `core.IconBg`'s doc comment. Defaults match `drawIcon`'s
    /// behavior. `max_w`/`max_h` only apply when `scale == .natural`.
    /// Shared by `Client` and `Batch`.
    pub const DrawIconOpts = struct {
        /// null = the root layer. Ignored by the `*On*` forms, whose
        /// explicit `layer` argument wins.
        layer: ?core.LayerHandle = null,
        scale: core.IconScale = .fit,
        h_align: core.HAlign = .center,
        v_align: core.VAlign = .center,
        max_w: ?u32 = null,
        max_h: ?u32 = null,
        /// See `core.Cell.metadata_id`'s doc comment.
        metadata_id: ?core.MetadataHandle = null,
        /// `true` draws into `core.Cell.fg_icon` instead of `style.bg` --
        /// see that field's doc comment. For content meant to sit over an
        /// already-drawn background (e.g. a table border tile) rather
        /// than replace it.
        foreground: bool = false,
    };

    /// `create_layer(width?, height?, scrollback_rows)` -- a request.
    /// Allocates a fresh layer parented to the root, defaulting to the
    /// context's base size when `width`/`height` is omitted. Returns its
    /// handle, for the
    /// `*On`/`*Layer` methods below.
    pub fn createLayer(self: *Client, width: ?usize, height: ?usize, scrollback_rows: usize) !core.LayerHandle {
        var parsed = try self.request(protocol.CreateLayerResult, "create_layer", .{
            .width = width,
            .height = height,
            .scrollback_rows = scrollback_rows,
        });
        defer parsed.deinit();
        return parsed.value.result.handle;
    }

    /// `create_context(width?, height?, scrollback_rows)` -- a request.
    /// Allocates a fresh, independent full-window context (its own root
    /// layer, split tree, layers -- see `core.Session`) and shows it immediately: an alt-screen-style
    /// model for a full-screen program that doesn't want to just layer
    /// panes over the shell's scrollback. `width`/`height` default to the
    /// visible context's current size. From here on every `layer?`-scoped
    /// call on *this* `Client` targets the new context. This connection
    /// owns it, so it's torn down (with everything in it) if the
    /// connection closes without `destroyContext`. Returns its handle,
    /// for `activateContext`.
    ///
    /// `window_scrollbar` false suppresses glyphwire-host's always-on
    /// right-edge scrollbar for this context -- what a pure-TUI client
    /// (zoe) wants, since its root has no scrollback and its panes carry
    /// their own bars. `setWindowScrollbar` toggles it later.
    pub fn createContext(
        self: *Client,
        width: ?usize,
        height: ?usize,
        scrollback_rows: usize,
        window_scrollbar: bool,
    ) !ContextGrant {
        const stand_in = self.stand_in orelse return self.createContextWith(.{
            .width = width,
            .height = height,
            .scrollback_rows = scrollback_rows,
            .window_scrollbar = window_scrollbar,
        });
        // Turned away from a terminal (`leaveTerminal`): this context
        // takes the stand-in's place behind the one on screen.
        const grant = try self.createContextWith(.{
            .width = width,
            .height = height,
            .scrollback_rows = scrollback_rows,
            .window_scrollbar = window_scrollbar,
            .behind = true,
        });
        self.stand_in = null;
        self.destroyContext(stand_in) catch {};
        noteContext(grant.context, grant.token);
        exportSeat(grant);
        return grant;
    }

    /// `create_context`'s params as `createContext` sends them, plus the
    /// two it has no argument for: `default_scrollback` (the host's own
    /// scrollback size, in place of `scrollback_rows`) and `behind`.
    pub const CreateContextOpts = struct {
        width: ?usize = null,
        height: ?usize = null,
        scrollback_rows: usize = 0,
        default_scrollback: bool = false,
        window_scrollbar: bool = true,
        behind: bool = false,
    };

    /// `create_context` with every param -- see `createContext`.
    pub fn createContextWith(self: *Client, opts: CreateContextOpts) !ContextGrant {
        var parsed = try self.request(protocol.CreateContextResult, "create_context", .{
            .width = opts.width,
            .height = opts.height,
            .scrollback_rows = opts.scrollback_rows,
            .default_scrollback = opts.default_scrollback,
            .window_scrollbar = opts.window_scrollbar,
            .behind = opts.behind,
        });
        defer parsed.deinit();
        const r = parsed.value.result;
        // A host older than protocol 0.11.0 sends no token and checks none.
        var token: core.AccessToken = @splat('0');
        if (r.token.len == token.len) @memcpy(&token, r.token);
        return .{ .context = r.context, .token = token };
    }

    /// `get_theme` -- a request. This connection's active context's
    /// theme as the host resolves it: the window's, or the one this
    /// context set. Roles and slots the reply leaves out (an older host)
    /// keep `default`'s.
    pub fn getTheme(self: *Client) !core.theme.Stored {
        const parsed = try self.request(protocol.ThemeWire, "get_theme", .{});
        defer parsed.deinit();
        var t = core.theme.initDefault();
        try parsed.value.result.applyTo(&t);
        return .init(t);
    }

    /// `join_pane` -- a request (window manager only). Every context
    /// above `pane`'s base moves onto `into`'s stack, the one on screen
    /// in `pane` ending on top; with `top_only`, just that one. Returns
    /// how many moved.
    pub fn joinPane(self: *Client, pane: core.PaneHandle, into: core.PaneHandle, opts: struct { top_only: bool = false }) !usize {
        const parsed = try self.request(protocol.JoinPaneResult, "join_pane", .{ .pane = pane, .into = into, .top_only = opts.top_only });
        defer parsed.deinit();
        return parsed.value.result.moved;
    }

    /// `list_contexts` -- a request. This connection's pane stack, top
    /// (on screen) first, and which of them is this connection's own
    /// active context. Caller `deinit`s the result.
    pub fn listContexts(self: *Client) !ContextList {
        const parsed = try self.request(protocol.ListContextsResult, "list_contexts", .{});
        return .{ .parsed = parsed };
    }

    /// `get_version` -- a request. The program serving this session, its
    /// version and build, and the protocol version. A host older than
    /// protocol 0.7.0 has no `get_version`, and an unknown request severs
    /// the connection (protocol.md section 10). Caller `deinit`s the
    /// result.
    pub fn getVersion(self: *Client) !HostVersion {
        const parsed = try self.request(protocol.VersionResult, "get_version", .{});
        return .{ .parsed = parsed };
    }

    /// `attach_context(context)` -- a notification. Retargets this
    /// connection onto an existing context without creating or owning it
    /// -- every later `layer?`-scoped call resolves against it. `create_context`
    /// already does this for the context it makes; use `attachContext`
    /// for a second connection that needs to act on the same context (a
    /// paired `InputListener` -- see `InputListener.attachContext`).
    /// `token` is the context's (`ContextGrant.token`, `GLYPHWIRE_TOKEN`);
    /// a wrong one leaves this connection where it was, and the next
    /// request it makes fails with `error.RemoteError`.
    pub fn attachContext(self: *Client, context: core.ContextHandle, token: *const core.AccessToken) !void {
        try self.notify("attach_context", .{ .context = context, .token = token });
    }

    // ── Panes ───────────────────────────────────────────────────────────
    //
    // Everything from `requestRole` down is the window-manager side of the
    // protocol: a program that merely *runs inside* a pane never calls any
    // of it, and doesn't need to know panes exist. See session.zig's Panes
    // section.

    /// `attach_pane`: binds this connection to a pane without a token --
    /// only the window manager may. Called at connect time when
    /// `GLYPHWIRE_PANE` is set and `GLYPHWIRE_CTX` isn't (see
    /// `attachSeat`); every program the host starts has both, and
    /// attaches to its context instead.
    pub fn attachPane(self: *Client, pane: core.PaneHandle) !void {
        try self.notify("attach_pane", .{ .pane = pane });
    }

    /// `request_role "window_manager"`: asks for permission to reshape the
    /// window. Answers null (rather than failing) when another program
    /// already holds it, so a second multiplexer can tell the user there is
    /// already one instead of dying on a wire error.
    ///
    /// The returned token is what this program's *other* connection passes
    /// to `InputListener.joinWindowManager` so it can receive the window
    /// command stream -- a manager is two connections, and both need the
    /// role for different halves of it (see `core.Session.managers`).
    pub fn requestWindowManager(self: *Client) !?u64 {
        var parsed = try self.request(
            protocol.RequestRoleResult,
            "request_role",
            .{ .role = "window_manager" },
        );
        defer parsed.deinit();
        if (!parsed.value.result.granted) return null;
        return parsed.value.result.token;
    }

    /// `create_pane`: a new pane and the context it displays. The pane is
    /// not on screen until it is placed in the tree
    /// (`setSplitChildren` / `setRootSplit` with `.scope = .window`).
    pub fn createPane(self: *Client, scrollback_rows: usize) !PaneCreated {
        var parsed = try self.request(
            protocol.CreatePaneResult,
            "create_pane",
            .{ .scrollback_rows = scrollback_rows },
        );
        defer parsed.deinit();
        return .{ .pane = parsed.value.result.pane, .context = parsed.value.result.context };
    }

    /// `create_tree`: a new top-level pane tree with `split` filling it
    /// (null: empty for now, filled with `setRootSplit(.., .{ .scope =
    /// .window, .tree = t })`). glyphwire-host shows it in a window of
    /// its own. Window manager only.
    pub fn createTree(self: *Client, split: ?core.SplitHandle) !core.TreeHandle {
        var parsed = try self.request(protocol.CreateTreeResult, "create_tree", .{ .split = split });
        defer parsed.deinit();
        return parsed.value.result.tree;
    }



    /// `spawnInPane`'s optional params, all defaulting to the host's
    /// choice.
    pub const SpawnOptions = struct {
        cols: ?usize = null,
        rows: ?usize = null,
        cwd: ?[]const u8 = null,
        cwd_from: ?core.PaneHandle = null,
    };

    /// `spawn_in_pane`: starts a program seated in a pane, and answers its
    /// pid. The host handles the fork, the PTY, the environment that lets
    /// the child find its pane, and the reaping -- see
    /// `dispatch.PaneSpawner` for why that isn't the manager's job.
    ///
    /// `opts.cols`/`opts.rows` default to the pane's own size, which is
    /// almost always what a program should get; `opts.cwd` and
    /// `opts.cwd_from` pick the directory it starts in (see
    /// `protocol.SpawnInPaneParams`).
    pub fn spawnInPane(
        self: *Client,
        pane: core.PaneHandle,
        argv: []const []const u8,
        opts: SpawnOptions,
    ) !i64 {
        var parsed = try self.request(
            protocol.SpawnInPaneResult,
            "spawn_in_pane",
            protocol.SpawnInPaneParams{
                .pane = pane,
                .argv = argv,
                .cols = opts.cols,
                .rows = opts.rows,
                .cwd = opts.cwd,
                .cwd_from = opts.cwd_from,
            },
        );
        defer parsed.deinit();
        return parsed.value.result.pid;
    }

    /// `start_remote`: brings up an `ssh` session to `dest` whose remote
    /// clients draw into *this connection's own* pane, and returns the
    /// session id. The caller is not replaced -- it stays bound to the
    /// pane and is back the moment the session ends, the way a shell is
    /// back when `ssh` exits.
    ///
    /// The caller learns about that end from a `remote_exit` notification
    /// carrying this id, which means waiting on an `InputListener`
    /// subscribed to `"remote"`, not on this connection.
    ///
    /// `ssh_args` are inserted before `dest` on the `ssh` command line;
    /// `remote_command` overrides the far-side agent (null: the host's
    /// default, the provisioned `gw-agent` or else one on the remote PATH).
    pub fn startRemote(
        self: *Client,
        dest: []const u8,
        ssh_args: []const []const u8,
        remote_command: ?[]const u8,
    ) !u64 {
        var parsed = try self.request(
            protocol.StartRemoteResult,
            "start_remote",
            .{ .dest = dest, .ssh_args = ssh_args, .remote_command = remote_command },
        );
        defer parsed.deinit();
        return parsed.value.result.session;
    }

    /// `get_property(layer?, "cell_position")` -- the cell a layer's
    /// top-left corner sits on.
    pub fn getLayerCellPosition(self: *Client, layer: ?core.LayerHandle) !CellPos {
        var parsed = try self.request(protocol.CellPositionResult, "get_property", .{ .layer = layer, .property = "cell_position" });
        defer parsed.deinit();
        return .{ .row = parsed.value.result.row, .col = parsed.value.result.col };
    }

    /// `get_property(layer, "size")` on a non-root layer -- see `getSize`
    /// for the root-layer (i.e. window-size) version.
    pub fn getLayerSize(self: *Client, layer: core.LayerHandle) !core.LayerSize {
        var parsed = try self.request(protocol.SizeResult, "get_property", .{ .layer = layer, .property = "size" });
        defer parsed.deinit();
        return .{ .cols = parsed.value.result.cols, .rows = parsed.value.result.rows };
    }

    /// `get_property(layer?, "visibility")`.
    pub fn getLayerVisible(self: *Client, layer: ?core.LayerHandle) !bool {
        var parsed = try self.request(protocol.VisibilityResult, "get_property", .{ .layer = layer, .property = "visibility" });
        defer parsed.deinit();
        return parsed.value.result.visible;
    }

    /// `get_property(layer?, "opacity")`.
    pub fn getLayerOpacity(self: *Client, layer: ?core.LayerHandle) !f32 {
        var parsed = try self.request(protocol.OpacityResult, "get_property", .{ .layer = layer, .property = "opacity" });
        defer parsed.deinit();
        return parsed.value.result.value;
    }

    /// `get_property(layer?, "viewport")`.
    pub fn getLayerViewport(self: *Client, layer: ?core.LayerHandle) !core.Viewport {
        var parsed = try self.request(protocol.SizeResult, "get_property", .{ .layer = layer, .property = "viewport" });
        defer parsed.deinit();
        return .{ .cols = parsed.value.result.cols, .rows = parsed.value.result.rows };
    }

    /// `get_property(layer?, "scroll_offset")` -- the offset plus each
    /// axis's maximum, so a caller can tell how much slack is left
    /// without a second request.
    pub fn getLayerScrollOffset(self: *Client, layer: ?core.LayerHandle) !ScrollOffsetState {
        var parsed = try self.request(ScrollOffsetState, "get_property", .{ .layer = layer, .property = "scroll_offset" });
        defer parsed.deinit();
        return parsed.value.result;
    }

    /// `get_property(layer?, "scroll_mode")`.
    pub fn getLayerScrollMode(self: *Client, layer: ?core.LayerHandle) !core.ScrollMode {
        var parsed = try self.request(protocol.ScrollModeResult, "get_property", .{ .layer = layer, .property = "scroll_mode" });
        defer parsed.deinit();
        return std.meta.stringToEnum(core.ScrollMode, parsed.value.result.mode) orelse error.InvalidScrollMode;
    }

    /// `get_property(layer?, "reflow")`: whether it's on, and the floor
    /// row where it is now (null for none). See `core.Reflow`.
    pub fn getLayerReflow(self: *Client, layer: ?core.LayerHandle) !core.Reflow {
        var parsed = try self.request(protocol.ReflowResult, "get_property", .{ .layer = layer, .property = "reflow" });
        defer parsed.deinit();
        return .{ .enabled = parsed.value.result.enabled, .floor = parsed.value.result.row };
    }

    /// `get_property(layer?, "pty_mode")`.
    pub fn getLayerPtyMode(self: *Client, layer: ?core.LayerHandle) !bool {
        var parsed = try self.request(protocol.PtyModeResult, "get_property", .{ .layer = layer, .property = "pty_mode" });
        defer parsed.deinit();
        return parsed.value.result.enabled;
    }

    /// `get_property(layer?, "selection_flow")`.
    pub fn getLayerSelectionFlow(self: *Client, layer: ?core.LayerHandle) !core.SelectionFlow {
        var parsed = try self.request(protocol.SelectionFlowResult, "get_property", .{ .layer = layer, .property = "selection_flow" });
        defer parsed.deinit();
        const r = parsed.value.result;
        return .{
            .mode = std.meta.stringToEnum(core.SelectionFlow.Mode, r.mode) orelse .horizontal,
            .column_cols = r.cols,
            .origin_col = r.col,
        };
    }

    /// `get_property(layer?, "mouse_report")`.
    pub fn getLayerMouseReport(self: *Client, layer: ?core.LayerHandle) !bool {
        var parsed = try self.request(protocol.PtyModeResult, "get_property", .{ .layer = layer, .property = "mouse_report" });
        defer parsed.deinit();
        return parsed.value.result.enabled;
    }

    /// `get_property(layer?, "mouse_select")`.
    pub fn getLayerMouseSelect(self: *Client, layer: ?core.LayerHandle) !bool {
        var parsed = try self.request(protocol.PtyModeResult, "get_property", .{ .layer = layer, .property = "mouse_select" });
        defer parsed.deinit();
        return parsed.value.result.enabled;
    }

    /// `get_property(layer?, "scrollbars")` -- the flags plus the current
    /// offset and maximum on each axis.
    pub fn getLayerScrollbars(self: *Client, layer: ?core.LayerHandle) !core.ScrollbarState {
        var parsed = try self.request(core.ScrollbarState, "get_property", .{ .layer = layer, .property = "scrollbars" });
        defer parsed.deinit();
        return parsed.value.result;
    }

    /// `create_split(axis)` -- a request. An empty container in the
    /// `opts.scope` tree; give it children with `setSplitChildren` and
    /// make it the layout with `setRootSplit`. `opts.resizable` false is
    /// for a structural split like buffer-area-over-command-line.
    pub fn createSplit(self: *Client, axis: core.SplitAxis, opts: CreateSplitOpts) !core.SplitHandle {
        var parsed = try self.request(protocol.CreateSplitResult, "create_split", .{
            .scope = @tagName(opts.scope),
            .axis = @tagName(axis),
            .resizable = opts.resizable,
        });
        defer parsed.deinit();
        return parsed.value.result.split;
    }

    /// Which split tree a split call edits: the connection's current
    /// context (the default) or, for the window manager, the window's
    /// pane tree. See `protocol.SplitScope`.
    pub const SplitScope = protocol.SplitScope;

    /// The trailing options of every split call but `createSplit`.
    pub const SplitOpts = struct {
        scope: SplitScope = .context,
        /// Window scope, `setRootSplit` only: which tree of the pane
        /// forest (`createTree`). Null is the root tree. Every other split
        /// call names a split, and split handles are unique across the
        /// forest, so they need no tree.
        tree: ?core.TreeHandle = null,
    };

    /// `createSplit`'s options.
    pub const CreateSplitOpts = struct {
        scope: SplitScope = .context,
        /// False leaves no gap between the children, draws no grab band
        /// and ignores `moveDivider`. See `core.Split.resizable`.
        resizable: bool = true,
    };

    /// `get_split` -- a request. The split as its tree holds it now:
    /// its axis, whether it is resizable, and each child's target,
    /// declared size (including weights a mouse drag has changed since)
    /// and laid-out extent. Caller `deinit`s the result.
    pub fn getSplit(self: *Client, split: core.SplitHandle, opts: SplitOpts) !SplitState {
        const parsed = try self.request(protocol.GetSplitResult, "get_split", .{ .scope = @tagName(opts.scope), .split = split });
        return .{ .parsed = parsed };
    }

    /// `get_cell_metrics` -- a request returning the session's fixed cell
    /// pixel size, for a client computing `draw_image`'s span from an
    /// image's natural pixel dimensions.
    pub fn getCellMetrics(self: *Client) !core.CellMetrics {
        var parsed = try self.request(protocol.CellMetricsResult, "get_cell_metrics", .{});
        defer parsed.deinit();
        return .{ .w = parsed.value.result.cell_px_w, .h = parsed.value.result.cell_px_h };
    }

    pub const DisplayOptions = struct { name_ellipsis: core.NameEllipsis };

    /// `get_display_options` -- a request: the user's display preferences
    /// that programs carry out themselves. `error.RemoteError` from a host
    /// older than protocol 0.30.0. A value this build doesn't know reads
    /// as the default.
    pub fn getDisplayOptions(self: *Client) !DisplayOptions {
        var parsed = try self.request(protocol.DisplayOptionsResult, "get_display_options", .{});
        defer parsed.deinit();
        const name = parsed.value.result.name_ellipsis;
        return .{ .name_ellipsis = std.meta.stringToEnum(core.NameEllipsis, name) orelse .middle };
    }

    // ─── Table ───────────────────────────────────────────────────────────
    //
    // Unlike every draw call above, a table is real server-side state
    // (`core.Table`, a component of the layer it's drawn on) that persists
    // after this client disconnects, so a listing stays sortable after
    // the program that drew it exits.
    // These methods are thin, ergonomic wrappers around the
    // `create_table`/`table_set_rows`/`table_set_sort`/`table_set_style`/
    // `destroy_table`/`table_get_state` wire messages: a caller (e.g.
    // glyphwire-ls's `-l`) builds `TableColumnInput`/`TableCellInput`
    // values with plain borrowed slices, no allocation or ownership
    // bookkeeping of its own -- these methods handle serializing them into
    // one request/notification and, for `tableSetRows`, freeing the small
    // temporary array built to shape that request.

    /// A column's shape for `createTable` -- see `core.TableColumn`'s doc
    /// comment for what each field means server-side. `name`/`width` are
    /// the only two fields the whole table.zig prototype's callers ever
    /// needed to think about; everything else defaults to the plain,
    /// unsorted, left-aligned original behavior.
    pub const TableColumnInput = struct {
        name: []const u8,
        kind: core.ColumnKind = .text,
        sortable: bool = false,
        /// Fold ASCII case when sorting a `.text` column -- see
        /// `core.TableColumn.case_insensitive`.
        case_insensitive: bool = false,
        /// Land Ctrl+PgUp/PgDn on this column's body cell rather than the
        /// row's leftmost -- see `core.TableColumn.focus`.
        focus: bool = false,
        width: usize,
        min_width: usize = 1,
        h_align: core.HAlign = .start,
        /// `.wrap` word-wraps a too-wide body cell onto extra lines
        /// instead of ending it in "…" -- see `core.TableOverflow`.
        overflow: core.TableOverflow = .ellipsis,
    };

    pub const TableStyleInput = struct {
        borders: bool = true,
        header_separator: bool = true,
        box_style: []const u8 = "box",
        alt_row_bg: ?core.Color = null,
        header_fg: ?core.Color = null,
        header_bg: ?core.Color = null,
        /// Per-column header backgrounds -- see
        /// `core.TableStyle.column_header_bg`.
        column_header_bg: []const ?core.Color = &.{},
        row_height: usize = 1,
        /// Upper bound in pixels on a body icon's rendered height -- see
        /// `core.TableStyle.max_icon_px`.
        max_icon_px: ?u32 = null,
    };

    /// A cell's sort value -- see `core.SortKey`'s doc comment on why a
    /// column needs one distinct from its display text (a Size column
    /// displays `"1.2 KB"` but should sort on the raw byte count).
    /// Omitted (`TableCellInput.sort_key: null`) falls back to a copy of
    /// `display` server-side.
    pub const SortKeyInput = union(enum) {
        text: []const u8,
        number: f64,
    };

    /// A cell's text: `display`, or `spans` for a cell styled in runs
    /// (struck, underlined, a link of its own), whose texts joined are
    /// its display text. Set `spans` and `display` is ignored.
    pub const TableCellInput = struct {
        display: []const u8 = "",
        spans: ?[]const TableSpanInput = null,
        sort_key: ?SortKeyInput = null,
        /// An icon-registry name (`draw_icon`'s `name` convention) --
        /// resolved server-side, same "fail loud on an unknown name"
        /// treatment `draw_icon` already gets.
        icon: ?[]const u8 = null,
        fg: ?core.Color = null,
        metadata_id: ?core.MetadataHandle = null,
    };

    /// One run of a `TableCellInput.spans` cell: `Span` without the
    /// fields a table lays out itself. Omitted `fg`/`metadata_id` are the
    /// cell's; an omitted `bg` is the row's.
    pub const TableSpanInput = struct {
        text: []const u8,
        fg: ?core.Color = null,
        bg: ?core.Color = null,
        metadata_id: ?core.MetadataHandle = null,
        underline: ?core.Underline = null,
        underline_color: ?core.Color = null,
        strikethrough: ?bool = null,
    };

    /// `create_table(layer?, row?, col?, columns, style?)` -- a request.
    /// `row`/`col` default to the layer's current cursor, same convention
    /// `drawIcon` already uses. Returns a fresh
    /// handle for `tableSetRows`/`tableSetSort`/`tableSetStyle`/
    /// `destroyTable`/`tableGetState` -- the table has no rows yet, so
    /// nothing is painted until `tableSetRows`.
    pub fn createTable(
        self: *Client,
        layer: ?core.LayerHandle,
        row: ?usize,
        col: ?usize,
        columns: []const TableColumnInput,
        style: TableStyleInput,
    ) !core.TableHandle {
        const wire_columns = try self.alloc.alloc(protocol.TableColumn, columns.len);
        defer self.alloc.free(wire_columns);
        for (columns, 0..) |c, i| {
            wire_columns[i] = .{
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

        const wire_style = try client_ops.tableStyleToJson(self.alloc, style);
        defer client_ops.freeTableStyle(self.alloc, wire_style);
        var parsed = try self.request(protocol.CreateTableResult, "create_table", .{
            .layer = layer,
            .row = row,
            .col = col,
            .columns = wire_columns,
            .style = wire_style,
        });
        defer parsed.deinit();
        return parsed.value.result.handle;
    }

    /// One styled run of an outline node's row, in renderer-friendly form
    /// (real `core.Color`s) -- flattened to `protocol.OutlineRun` on the
    /// way out, the same glue `TableStyleInput` gets.
    pub const OutlineRunInput = struct {
        text: []const u8,
        fg: ?core.Color = null,
        bg: ?core.Color = null,
        metadata_id: ?core.MetadataHandle = null,
    };

    pub const OutlineNodeInput = struct {
        depth: u8 = 0,
        runs: []const OutlineRunInput,
        /// An icon-registry name, resolved server-side like `draw_icon`'s.
        icon: ?[]const u8 = null,
        metadata_id: ?core.MetadataHandle = null,
        collapsible: bool = false,
        collapsed: bool = false,
    };

    pub const OutlineStyleInput = struct {
        indent: usize = 2,
        marker_collapsed: ?[]const u8 = null,
        marker_expanded: ?[]const u8 = null,
        marker_fg: ?core.Color = null,
        alt_row_bg: ?core.Color = null,
        /// See `core.OutlineStyle.tag_row`.
        tag_row: bool = true,
    };

    /// `create_outline(layer?, row?, col?, width?, style?)`. `row`/`col`
    /// default to the layer's cursor and `width` to the rest of the
    /// layer, so the common "draw a result list right here" call passes
    /// none of them.
    pub fn createOutline(
        self: *Client,
        layer: ?core.LayerHandle,
        row: ?usize,
        col: ?usize,
        width: ?usize,
        style: OutlineStyleInput,
    ) !core.OutlineHandle {
        var parsed = try self.request(protocol.CreateOutlineResult, "create_outline", .{
            .layer = layer,
            .row = row,
            .col = col,
            .width = width,
            .style = client_ops.outlineStyleToJson(style),
        });
        defer parsed.deinit();
        return parsed.value.result.handle;
    }

    pub const OutlineNodeState = struct {
        depth: u8,
        collapsible: bool,
        collapsed: bool,
        /// On screen right now, i.e. no collapsed node above it in the
        /// list is shallower.
        visible: bool,
    };

    /// `outlineGetState`'s result. `nodes` is owned by the caller --
    /// unlike `TableState`, which is all scalars, this carries a slice,
    /// so it has a `deinit`.
    pub const OutlineState = struct {
        nodes: []OutlineNodeState,
        node_count: usize,
        visible_rows: usize,
        painted: TablePainted,
        revision: u64,

        pub fn deinit(self: OutlineState, alloc: std.mem.Allocator) void {
            alloc.free(self.nodes);
        }
    };

    /// `outline_get_state(outline)` -- a request. Reads back each
    /// node's depth and collapse state plus the painted extent, not the
    /// rendered cells (already readable through the layer's `getCells`).
    /// Call `deinit` on the result.
    pub fn outlineGetState(self: *Client, outline: core.OutlineHandle) !OutlineState {
        var parsed = try self.request(protocol.OutlineStateResult, "outline_get_state", .{ .outline = outline });
        defer parsed.deinit();
        const r = parsed.value.result;
        const nodes = try self.alloc.alloc(OutlineNodeState, r.nodes.len);
        for (r.nodes, 0..) |n, i| {
            nodes[i] = .{
                .depth = n.depth,
                .collapsible = n.collapsible,
                .collapsed = n.collapsed,
                .visible = n.visible,
            };
        }
        return .{
            .nodes = nodes,
            .node_count = r.node_count,
            .visible_rows = r.visible_rows,
            .painted = .{ .row = r.painted.row, .col = r.painted.col, .rows = r.painted.rows, .cols = r.painted.cols },
            .revision = r.revision,
        };
    }

    /// Where a table last painted, relative to its own layer -- see
    /// `core.Table.painted`'s doc comment. `row + rows` is the first row
    /// below the whole table (border and all, if bordered), for a caller
    /// that wants to place its own next content there instead of
    /// overwriting the table -- e.g. `glyphwire-ls -l`'s next shell
    /// prompt.
    pub const TablePainted = struct {
        row: usize,
        col: usize,
        rows: usize,
        cols: usize,
    };

    pub const TableState = struct {
        row_count: usize,
        sort_column: ?usize,
        sort_direction: []const u8,
        row_height: usize,
        painted: TablePainted,
        revision: u64,
    };

    /// `table_get_state(table)` -- a request. Reads back a
    /// table's row count, sort state, `row_height`, painted extent, and
    /// revision -- not its rendered cells, already readable through the
    /// owning layer's normal `getCells` (a table paints into ordinary
    /// cells).
    pub fn tableGetState(self: *Client, table: core.TableHandle) !TableState {
        var parsed = try self.request(protocol.TableStateResult, "table_get_state", .{ .table = table });
        defer parsed.deinit();
        const r = parsed.value.result;
        return .{
            .row_count = r.row_count,
            .sort_column = r.sort_column,
            .sort_direction = r.sort_direction,
            .row_height = r.style.row_height,
            .painted = .{ .row = r.painted.row, .col = r.painted.col, .rows = r.painted.rows, .cols = r.painted.cols },
            .revision = r.revision,
        };
    }

    /// `create_rect(layer?, x, y, w, h, color, line_width?, filled?)` --
    /// a request. Adds a first-class pixel-space overlay rectangle to
    /// `layer` (null = root) and returns a fresh
    /// handle for `updateRect`/`destroyRect`. Position/size are in the
    /// layer's own content pixel space -- see `core.Rect`'s doc comment.
    pub fn createRect(self: *Client, layer: ?core.LayerHandle, rect: core.Rect) !core.RectHandle {
        var parsed = try self.request(protocol.CreateRectResult, "create_rect", rectParams(layer, rect));
        defer parsed.deinit();
        return parsed.value.result.handle;
    }

    /// `create_rect`'s wire params. Shared with `Batch.createRect`.
    fn rectParams(layer: ?core.LayerHandle, rect: core.Rect) protocol.CreateRectParams {
        return .{
            .layer = layer,
            .x = rect.x,
            .y = rect.y,
            .w = rect.w,
            .h = rect.h,
            .color = Client.colorToWire(rect.color),
            .line_width = rect.line_width,
            .filled = rect.filled,
        };
    }

    /// `create_nine_patch(layer?, row, col, rows, cols, style)` -- a
    /// request. Frames the `rows x cols` cell rect at `row`/`col` with the
    /// registered `.9.png` named `style` (corners at native pixel size,
    /// edges and center stretched) and returns a handle for
    /// `updateNinePatch`/`destroyNinePatch`. Drawn under every cell
    /// background on the layer -- see `core.NinePatch`.
    pub fn createNinePatch(self: *Client, layer: ?core.LayerHandle, row: usize, col: usize, rows: usize, cols: usize, style: []const u8) !core.NinePatchHandle {
        var parsed = try self.request(protocol.CreateNinePatchResult, "create_nine_patch", ninePatchParams(layer, row, col, rows, cols, style));
        defer parsed.deinit();
        return parsed.value.result.handle;
    }

    /// `create_nine_patch`'s wire params. Shared with
    /// `Batch.createNinePatch`.
    fn ninePatchParams(layer: ?core.LayerHandle, row: usize, col: usize, rows: usize, cols: usize, style: []const u8) protocol.CreateNinePatchParams {
        return .{ .layer = layer, .row = row, .col = col, .rows = rows, .cols = cols, .style = style };
    }

    /// `update_nine_patch`'s patch: a `null` field is left unchanged. The
    /// client-side twin of `core.NinePatchUpdate`, carrying the style's
    /// *name* (the server resolves it).
    pub const NinePatchUpdate = struct {
        row: ?usize = null,
        col: ?usize = null,
        rows: ?usize = null,
        cols: ?usize = null,
        style: ?[]const u8 = null,
    };

    /// `create_metadata(json)` -- a request. Stores `json` verbatim (the
    /// server never parses it, only stores/returns it, so a client can
    /// tag cells with whatever shape it likes) and returns a fresh handle that
    /// `writeText`/`drawIcon`'s `metadata_id`, `getMetadata`,
    /// or `destroyMetadata` can reference.
    pub fn createMetadata(self: *Client, json: []const u8) !core.MetadataHandle {
        var parsed = try self.request(protocol.CreateMetadataResult, "create_metadata", .{ .json = json });
        defer parsed.deinit();
        return parsed.value.result.handle;
    }

    /// `create_metadata(json, drag)` -- a request. `createMetadata`, plus
    /// a drag payload: a span tagged with the returned id can be Alt+dragged
    /// out of the window into another program, carrying `drag.uris`, and
    /// keeps working after this process exits. See `core.DragSpec`.
    pub fn createMetadataDrag(self: *Client, json: []const u8, drag: core.DragSpec) !core.MetadataHandle {
        var parsed = try self.request(protocol.CreateMetadataResult, "create_metadata", protocol.CreateMetadataParams{ .json = json, .drag = drag });
        defer parsed.deinit();
        return parsed.value.result.handle;
    }

    /// `get_metadata(layer?, row, col)` -- a request. Resolves `(row, col)`
    /// to a cell (root layer when `layer` is omitted) and returns its
    /// `metadata_id` plus that id's stored JSON -- the pair a mouse-click
    /// handler needs to both resolve "what's tagged here" and know the id
    /// for a later `destroyMetadata` or comparison. `json`, if non-null,
    /// is a fresh copy the caller owns (free with this Client's
    /// allocator) -- unlike `CellsSnapshot`, there's no borrowed-data
    /// wrapper to keep alive for a single scalar lookup like this.
    /// `view_offset` resolves `(row, col)` against that many rows of
    /// scrollback above the live viewport (see `core.Layer.viewRow`) --
    /// pass 0 for the live viewport, or the `view_offset` from a
    /// `mouse_button` event so a click made while scrolled back lands on
    /// the row actually under the pointer.
    /// `layer` null means the root layer -- same rule every
    /// layer-optional method on this type follows.
    pub fn getMetadata(self: *Client, layer: ?core.LayerHandle, row: usize, col: usize, view_offset: usize) !struct { id: ?core.MetadataHandle, json: ?[]u8 } {
        var parsed = try self.request(protocol.GetMetadataResult, "get_metadata", .{ .layer = layer, .row = row, .col = col, .view_offset = view_offset });
        defer parsed.deinit();
        const json = if (parsed.value.result.json) |j| try self.alloc.dupe(u8, j) else null;
        return .{ .id = parsed.value.result.id, .json = json };
    }

    /// `find_metadata(layer?, above, col, direction)` -- a request. Walks
    /// retained content from the cell `(above, col)` (in `core.SelectionPoint`'s
    /// scroll-stable coordinate) to the first visible character of the
    /// metadata-id span adjacent in `dir`, skipping the span the start
    /// cell is in and any untagged cells. Returns null when there's no
    /// further span that way. See `core.Layer.adjacentMetadataSpan`.
    pub fn findMetadata(
        self: *Client,
        layer: ?core.LayerHandle,
        above: i64,
        col: usize,
        dir: core.MetadataSpanDir,
    ) !?core.MetadataSpanHit {
        var parsed = try self.request(
            protocol.FindMetadataResult,
            "find_metadata",
            .{ .layer = layer, .above = above, .col = col, .direction = @tagName(dir) },
        );
        defer parsed.deinit();
        const r = parsed.value.result;
        if (!r.found) return null;
        return .{ .above = r.above, .col = r.col, .id = r.id orelse return null };
    }

    /// `get_input_state` -- a request returning which keys/mouse buttons
    /// are currently down and the last known cursor position. A one-time
    /// bootstrap query; `InputListener` is the live-updating counterpart.
    /// Owns its own parsed JSON arena; caller must call `.deinit()`.
    pub fn getInputState(self: *Client) !InputStateSnapshot {
        const parsed = try self.request(protocol.InputStateResult, "get_input_state", .{});
        return .{ .parsed = parsed };
    }

    // ── Selection & clipboard ──────────────────────────────────────────

    /// `get_selection(layer?)` -- a request. `active` false means nothing
    /// is selected (`anchor`/`active_end` null then).
    pub fn getSelection(self: *Client, layer: ?core.LayerHandle) !protocol.SelectionState {
        var parsed = try self.request(protocol.SelectionState, "get_selection", .{ .layer = layer });
        defer parsed.deinit();
        const r = parsed.value.result;
        return .{
            .active = r.active,
            .anchor = if (r.anchor) |a| .{ .above = a.above, .col = a.col } else null,
            .active_end = if (r.active_end) |a| .{ .above = a.above, .col = a.col } else null,
        };
    }

    /// `get_selection_text(layer?)` -- a request. Returns the selected
    /// text (empty string when nothing is selected); caller owns it, free
    /// with this Client's allocator.
    pub fn getSelectionText(self: *Client, layer: ?core.LayerHandle) ![]u8 {
        var parsed = try self.request(protocol.SelectionTextResult, "get_selection_text", .{ .layer = layer });
        defer parsed.deinit();
        return try self.alloc.dupe(u8, parsed.value.result.text);
    }

    /// `toggle_highlight(layer?, row, col, view_offset?)` -- a request.
    /// Resolves `(row, col)` to a cell (in the view scrolled back by
    /// `view_offset`), flips that cell's `metadata_id` in the layer's
    /// highlight set, and returns the resulting `HighlightState`. A cell
    /// with no tag leaves the set unchanged. Caller owns the snapshot --
    /// call `.deinit()`.
    pub fn toggleHighlight(self: *Client, layer: ?core.LayerHandle, row: usize, col: usize, view_offset: usize) !HighlightSnapshot {
        return .{ .parsed = try self.request(protocol.HighlightState, "toggle_highlight", .{
            .layer = layer,
            .row = row,
            .col = col,
            .view_offset = view_offset,
        }) };
    }

    pub const ActivateAction = enum { sorted, toggled, none };

    pub const ActivateResult = struct {
        action: ActivateAction,
        /// The layer's view offset after the call.
        offset: usize,
        /// `.toggled` only: the toggled node's screen row at `offset`, or
        /// null when it ended up off screen.
        row: ?usize,
    };

    /// `activate_at(layer?, row, col, view_offset)` -- a request. The
    /// keyboard form of glyphwire-host's table header / outline marker
    /// click: sorts a header or toggles an outline node under the cell,
    /// reporting which (`.none` when there was nothing to act on). See
    /// `Dispatcher.handleActivateAt`.
    pub fn activateAt(self: *Client, layer: ?core.LayerHandle, row: usize, col: usize, view_offset: usize) !ActivateResult {
        var parsed = try self.request(protocol.ActivateAtResult, "activate_at", .{
            .layer = layer,
            .row = row,
            .col = col,
            .view_offset = view_offset,
        });
        defer parsed.deinit();
        const r = parsed.value.result;
        return .{
            .action = std.meta.stringToEnum(ActivateAction, r.action) orelse .none,
            .offset = r.offset,
            .row = r.row,
        };
    }

    /// `set_highlight(layer?, ids)` -- a request. Replaces the layer's
    /// whole highlighted-id set with `ids` (empty clears it) and returns
    /// the resulting `HighlightState`. Caller owns the snapshot.
    pub fn setHighlight(self: *Client, layer: ?core.LayerHandle, ids: []const core.MetadataHandle) !HighlightSnapshot {
        return .{ .parsed = try self.request(protocol.HighlightState, "set_highlight", .{ .layer = layer, .ids = ids }) };
    }

    /// `clear_highlight(layer?)` -- a request. Drops every highlighted id
    /// and returns the (now empty) `HighlightState`. Caller owns the
    /// snapshot.
    pub fn clearHighlight(self: *Client, layer: ?core.LayerHandle) !HighlightSnapshot {
        return .{ .parsed = try self.request(protocol.HighlightState, "clear_highlight", .{ .layer = layer }) };
    }

    /// `get_highlight(layer?)` -- a request. The layer's current
    /// `HighlightState`, unchanged. Caller owns the snapshot.
    pub fn getHighlight(self: *Client, layer: ?core.LayerHandle) !HighlightSnapshot {
        return .{ .parsed = try self.request(protocol.HighlightState, "get_highlight", .{ .layer = layer }) };
    }

    /// `get_clipboard()` -- a request. Returns the session clipboard's
    /// text (see `core.Session.clipboard`); caller owns the result.
    pub fn getClipboard(self: *Client) ![]u8 {
        var parsed = try self.request(protocol.ClipboardResult, "get_clipboard", .{});
        defer parsed.deinit();
        return try self.alloc.dupe(u8, parsed.value.result.text);
    }

    /// `get_clipboard()` -- a request, for the files half: what a file
    /// manager's copy or cut put there, ours or another program's (on
    /// glyphwire-host, Dolphin's and Nautilus's too). `files` is empty
    /// for a plain-text clipboard. Caller `deinit`s the result.
    pub fn getClipboardFiles(self: *Client) !ClipboardContents {
        return .{ .parsed = try self.request(protocol.ClipboardResult, "get_clipboard", .{}) };
    }

    /// `get_errors()` -- a request. Returns, and drains, this connection's
    /// ring of recent failed notifications (see `ErrorReport`). Only
    /// meaningful after `subscribe(&.{"error"})` on this same connection --
    /// otherwise the server records nothing and this always comes back
    /// empty. A notification (`writeText`, `destroyLayer`, ...) that the
    /// server rejects is otherwise silent; poll this between batches of
    /// work to notice one, and check `dropped` to see if the ring
    /// overflowed since the last call.
    pub fn getErrors(self: *Client) !ErrorReport {
        return .{ .parsed = try self.request(protocol.ErrorsResult, "get_errors", .{}) };
    }

    /// A `core.Color` in the shape the wire wants. Public because a
    /// client hand-rolling a `Batch.notify` for something without a typed
    /// adder has to build the same `fg`/`bg` field itself.
    pub fn colorToJson(c: ?core.Color) ?protocol.Color {
        const v = c orelse return null;
        return colorToWire(v);
    }

    /// `colorToJson` for a colour that is always there. A palette slot
    /// or theme role goes out as the reference, for the host to resolve.
    pub const colorToWire = protocol.colorToWire;

    /// Sends `method` as a notification. `params` is the struct the
    /// server's handler parses (`protocol.ParamsOf`), so an anonymous
    /// literal here is checked field by field against it. Public because
    /// `client_ops.Ops` sends through it; `Batch.notify` is its twin.
    ///
    /// Null fields are left out rather than sent as `null`: every optional
    /// in `protocol`'s params defaults to null, so absent and null mean the
    /// same thing to the server, and on a syntax-coloured `write_text`
    /// frame the nulls were over half the bytes.
    pub fn notify(self: *Client, comptime method: []const u8, params: protocol.ParamsOf(method)) !void {
        const body = try codec.notification(self.format, self.alloc, method, params, .{ .omit_nulls = true });
        defer self.alloc.free(body);
        try self.frameAndFlush(body);
    }

    /// Sends `method` as a request and reads its response as `ResultT`.
    /// `params` as for `notify`.
    fn request(
        self: *Client,
        comptime ResultT: type,
        comptime method: []const u8,
        params: protocol.ParamsOf(method),
    ) !std.json.Parsed(codec.Result(ResultT)) {
        const id = self.next_id;
        self.next_id += 1;

        const body = try codec.request(self.format, self.alloc, id, method, params, .{ .omit_nulls = true });
        defer self.alloc.free(body);
        try self.frameAndFlush(body);

        const resp_body = try self.readFrame();
        defer self.alloc.free(resp_body);
        try checkRemoteError(self.format, self.alloc, resp_body);

        // Strings are copied: resp_body is freed right after this returns,
        // so string fields (including RenderCell.grapheme, read well after
        // this call for a getCells response) must live in the Parsed(T)'s
        // own arena rather than reference resp_body.
        return try codec.parseResult(ResultT, self.format, self.alloc, resp_body);
    }

    /// Writes the bytes that open a connection in `format` (see
    /// `wire.writePreamble`).
    fn writePreamble(self: *Client) !void {
        var write_buf: [16]u8 = undefined;
        var w = self.stream.writer(self.io, &write_buf);
        try wire.writePreamble(&w.interface, self.format);
        try w.interface.flush();
    }

    /// Frames one already-encoded body and flushes it to the socket.
    /// Separate from encoding so `Batch.send` can hand over a body it
    /// assembled itself (splicing pre-encoded sub-messages into one
    /// `batch` message) rather than encoding everything again.
    fn frameAndFlush(self: *Client, body: []const u8) !void {
        var write_buf: [4096]u8 = undefined;
        var w = self.stream.writer(self.io, &write_buf);
        try wire.writeFrameAs(&w.interface, self.format, body);
        try w.interface.flush();
        self.bytes_sent += body.len;
        self.frames_sent += 1;
    }

    /// Starts a `batch`: a set of sub-messages sent in one frame and
    /// applied server-side under a single lock hold, so nothing renders a
    /// half-updated grid partway through -- see `Batch` below for the builder API. The returned
    /// `Batch` borrows this `Client` (for the socket and `next_id`);
    /// add sub-messages, call `send` once, then `Batch.deinit`.
    pub fn batch(self: *Client) Batch {
        return .{
            .client = self,
            .arena = std.heap.ArenaAllocator.init(self.alloc),
            .msgs = .empty,
        };
    }

    /// Accumulates sub-messages for one `batch` frame. Notification
    /// adders (`notify`, and every typed op `Client` has, shared through
    /// `client_ops.Ops`) append fire-and-forget sub-messages; request
    /// adders (`request`, `createMetadata`, ...) append a sub-message
    /// carrying a batch-local id and hand back a `Slot` to pull that
    /// sub-message's result out of `send`'s `BatchResults`.
    ///
    /// Every adder serializes its sub-message immediately into the
    /// `Batch`'s own arena, so a caller may reuse the buffers backing
    /// `text`/`json`/etc. the moment the adder returns -- the bytes are
    /// already copied into the pending JSON. `send` splices the pending
    /// sub-message objects into one `batch` message; if any request
    /// adders were used it then reads and parses the one response frame,
    /// otherwise it sends notification-form and returns immediately.
    pub const Batch = struct {
        client: *Client,
        arena: std.heap.ArenaAllocator,
        msgs: std.ArrayList([]const u8),
        n_requests: u32 = 0,

        /// A handle to one request sub-message's eventual result -- see
        /// `BatchResults.get`/`metadataHandle`. `id` is the sub-message's
        /// batch-local id (1-based, in add order among request adders).
        pub const Slot = struct { id: u32 };

        pub fn deinit(self: *Batch) void {
            self.arena.deinit();
        }

        /// Encodes one sub-message, null fields left out as in
        /// `Client.notify`.
        fn append(self: *Batch, sub_id: ?u32, method: []const u8, params: anytype) !void {
            const a = self.arena.allocator();
            const format = self.client.format;
            const s = if (sub_id) |sid|
                try codec.encodeAlloc(format, a, .{ .method = method, .params = params, .id = sid }, .{ .omit_nulls = true })
            else
                try codec.encodeAlloc(format, a, .{ .method = method, .params = params }, .{ .omit_nulls = true });
            try self.msgs.append(a, s);
        }

        /// Appends a notification sub-message (no result). `method`/
        /// `params` are typed as for `Client.notify` (`protocol.ParamsOf`).
        /// Every typed op below sends through it.
        pub fn notify(self: *Batch, comptime method: []const u8, params: protocol.ParamsOf(method)) !void {
            try self.append(null, method, params);
        }

        /// Appends a request sub-message and returns its `Slot`. `method`/
        /// `params` mirror `Client.request`'s. The result comes back in
        /// `send`'s `BatchResults`, keyed by the returned slot.
        pub fn request(self: *Batch, comptime method: []const u8, params: protocol.ParamsOf(method)) !Slot {
            self.n_requests += 1;
            const sub_id = self.n_requests;
            try self.append(sub_id, method, params);
            return .{ .id = sub_id };
        }

        // The same notification ops as `Client`, from client_ops.zig, so
        // moving a sequence of draws into a batch is a mechanical
        // `client.` -> `b.` swap. Keep this list in step with `Client`'s.
        const batch_ops = client_ops.Ops(Batch);

        // An op added to client_ops.zig but left out of either alias list
        // fails the build here, rather than going missing on one of them.
        comptime {
            for (std.meta.declarations(batch_ops)) |name| {
                if (!@hasDecl(Batch, name) or !@hasDecl(Client, name))
                    @compileError("client_ops." ++ name ++ " is not aliased on both Client and Batch");
            }
        }

        // -- Text, clearing and the cursor --
        pub const writeText = batch_ops.writeText;
        pub const writeSpans = batch_ops.writeSpans;
        pub const setBg = batch_ops.setBg;
        pub const setFg = batch_ops.setFg;
        pub const setUnderline = batch_ops.setUnderline;
        pub const setCursor = batch_ops.setCursor;
        pub const insertCells = batch_ops.insertCells;
        pub const deleteCells = batch_ops.deleteCells;
        pub const moveContent = batch_ops.moveContent;
        pub const tagMetadata = batch_ops.tagMetadata;
        pub const clear = batch_ops.clear;

        // -- Images and icons --
        pub const destroyImage = batch_ops.destroyImage;
        pub const drawImage = batch_ops.drawImage;
        pub const drawIcon = batch_ops.drawIcon;

        // -- Layers and contexts --
        pub const destroyLayer = batch_ops.destroyLayer;
        pub const adoptLayer = batch_ops.adoptLayer;
        pub const setContextTitle = batch_ops.setContextTitle;
        pub const setTheme = batch_ops.setTheme;
        pub const setDividerStyle = batch_ops.setDividerStyle;
        pub const setThemeByName = batch_ops.setThemeByName;
        pub const setWindowScrollbar = batch_ops.setWindowScrollbar;
        pub const setCaretLayer = batch_ops.setCaretLayer;
        pub const setCaretVisible = batch_ops.setCaretVisible;
        pub const setCaretShape = batch_ops.setCaretShape;
        pub const setKeyRepeat = batch_ops.setKeyRepeat;
        pub const destroyContext = batch_ops.destroyContext;
        pub const activateContext = batch_ops.activateContext;
        pub const adoptContext = batch_ops.adoptContext;

        // -- Panes --
        pub const setWindowPrefix = batch_ops.setWindowPrefix;
        pub const sendWindowPrefix = batch_ops.sendWindowPrefix;
        pub const setOverlayPane = batch_ops.setOverlayPane;
        pub const destroyTree = batch_ops.destroyTree;
        pub const moveContext = batch_ops.moveContext;
        pub const destroyPane = batch_ops.destroyPane;
        pub const focusPane = batch_ops.focusPane;
        pub const stopRemote = batch_ops.stopRemote;

        // -- Layer properties --
        pub const setLayerPosition = batch_ops.setLayerPosition;
        pub const setLayerCellPosition = batch_ops.setLayerCellPosition;
        pub const setLayerSize = batch_ops.setLayerSize;
        pub const setLayerVisible = batch_ops.setLayerVisible;
        pub const setLayerOpacity = batch_ops.setLayerOpacity;
        pub const setLayerViewport = batch_ops.setLayerViewport;
        pub const setLayerScrollOffset = batch_ops.setLayerScrollOffset;
        pub const setLayerContentExtent = batch_ops.setLayerContentExtent;
        pub const setLayerScrollMode = batch_ops.setLayerScrollMode;
        pub const setLayerBackground = batch_ops.setLayerBackground;
        pub const setLayerShadow = batch_ops.setLayerShadow;
        pub const setLayerResizeEdge = batch_ops.setLayerResizeEdge;
        pub const setLayerPtyMode = batch_ops.setLayerPtyMode;
        pub const setLayerReflow = batch_ops.setLayerReflow;
        pub const setLayerMouseSelect = batch_ops.setLayerMouseSelect;
        pub const setLayerSelectionFlow = batch_ops.setLayerSelectionFlow;
        pub const setLayerMouseReport = batch_ops.setLayerMouseReport;
        pub const setLayerScrollbars = batch_ops.setLayerScrollbars;

        // -- Splits and stacking --
        pub const destroySplit = batch_ops.destroySplit;
        pub const setSplitChildren = batch_ops.setSplitChildren;
        pub const replaceSplitChild = batch_ops.replaceSplitChild;
        pub const setRootSplit = batch_ops.setRootSplit;
        pub const moveDivider = batch_ops.moveDivider;
        pub const raiseLayer = batch_ops.raiseLayer;
        pub const lowerLayer = batch_ops.lowerLayer;

        // -- Tables and outlines --
        pub const destroyTable = batch_ops.destroyTable;
        pub const tableSetRows = batch_ops.tableSetRows;
        pub const tableSetSort = batch_ops.tableSetSort;
        pub const tableSetStyle = batch_ops.tableSetStyle;
        pub const destroyOutline = batch_ops.destroyOutline;
        pub const outlineSetNodes = batch_ops.outlineSetNodes;
        pub const outlineSetCollapsed = batch_ops.outlineSetCollapsed;
        pub const outlineSetAllCollapsed = batch_ops.outlineSetAllCollapsed;
        pub const outlineSetStyle = batch_ops.outlineSetStyle;

        // -- Rects, nine-patches and metadata --
        pub const updateRect = batch_ops.updateRect;
        pub const destroyRect = batch_ops.destroyRect;
        pub const setDropTarget = batch_ops.setDropTarget;
        pub const startDrag = batch_ops.startDrag;
        pub const updateNinePatch = batch_ops.updateNinePatch;
        pub const destroyNinePatch = batch_ops.destroyNinePatch;
        pub const destroyMetadata = batch_ops.destroyMetadata;

        // -- Selection and clipboard --
        pub const setSelection = batch_ops.setSelection;
        pub const updateSelection = batch_ops.updateSelection;
        pub const clearSelection = batch_ops.clearSelection;
        pub const setClipboard = batch_ops.setClipboard;
        pub const setClipboardFiles = batch_ops.setClipboardFiles;

        // -- Requests --
        //
        // These differ from `Client`'s: each returns a `Slot` to resolve
        // from `send`'s `BatchResults` rather than the result itself.

        /// Batched `create_rect` -- see `Client.createRect`. Resolve the
        /// returned slot with `BatchResults.rectHandle`: a page's worth of
        /// rects is then one round trip rather than one per rect.
        pub fn createRect(self: *Batch, layer: ?core.LayerHandle, rect: core.Rect) !Slot {
            return self.request("create_rect", Client.rectParams(layer, rect));
        }

        /// Batched `create_nine_patch` -- see `Client.createNinePatch`.
        /// Resolve the returned slot with `BatchResults.ninePatchHandle`.
        pub fn createNinePatch(self: *Batch, layer: ?core.LayerHandle, row: usize, col: usize, rows: usize, cols: usize, style: []const u8) !Slot {
            return self.request("create_nine_patch", Client.ninePatchParams(layer, row, col, rows, cols, style));
        }

        /// Batched `create_outline` -- see `Client.createOutline`.
        /// Resolve the returned slot with `BatchResults.outlineHandle`.
        pub fn createOutline(
            self: *Batch,
            layer: ?core.LayerHandle,
            row: ?usize,
            col: ?usize,
            width: ?usize,
            style: Client.OutlineStyleInput,
        ) !Slot {
            return self.request("create_outline", .{
                .layer = layer,
                .row = row,
                .col = col,
                .width = width,
                .style = client_ops.outlineStyleToJson(style),
            });
        }

        /// Batched `create_metadata` -- see `Client.createMetadata`.
        /// Resolve the returned slot with `BatchResults.metadataHandle`.
        pub fn createMetadata(self: *Batch, json: []const u8) !Slot {
            return self.request("create_metadata", .{ .json = json });
        }

        /// Batched `create_metadata` with a drag payload -- see
        /// `Client.createMetadataDrag`.
        pub fn createMetadataDrag(self: *Batch, json: []const u8, drag: core.DragSpec) !Slot {
            return self.request("create_metadata", protocol.CreateMetadataParams{ .json = json, .drag = drag });
        }

        /// `send`, with a `sync` request appended so it returns only once
        /// the server has applied the whole batch. A client that sends
        /// every frame this way never has more than one frame in flight:
        /// input arriving meanwhile waits in its own queue and folds into
        /// the next frame, rather than each event becoming a frame the
        /// server falls behind on. See `sync` in docs/api.md. Caller frees
        /// the result with `BatchResults.deinit`, as with `send`.
        pub fn sendSynced(self: *Batch) !BatchResults {
            _ = try self.request("sync", .{});
            return self.send();
        }

        /// Sends the batch. With no request adders used, sends
        /// notification-form (no `id`, no reply) and returns an empty
        /// `BatchResults`. Otherwise sends request-form using the
        /// `Client`'s `next_id` for the outer id, then reads and parses
        /// the single response frame. Caller frees with
        /// `BatchResults.deinit`.
        pub fn send(self: *Batch) !BatchResults {
            const has_requests = self.n_requests > 0;
            const outer_id: ?i64 = if (has_requests) blk: {
                const id = self.client.next_id;
                self.client.next_id += 1;
                break :blk id;
            } else null;

            switch (self.client.format) {
                .json => {
                    var bw = std.Io.Writer.Allocating.init(self.arena.allocator());
                    try bw.writer.writeAll("{\"jsonrpc\":\"2.0\",");
                    if (outer_id) |id| try bw.writer.print("\"id\":{d},", .{id});
                    try bw.writer.writeAll("\"method\":\"batch\",\"params\":{\"messages\":[");
                    for (self.msgs.items, 0..) |m, i| {
                        if (i != 0) try bw.writer.writeAll(",");
                        try bw.writer.writeAll(m);
                    }
                    try bw.writer.writeAll("]}}");
                    try self.client.frameAndFlush(bw.written());
                },
                .msgpack => {
                    var enc: msgpack.Encoder = .init(self.arena.allocator(), .{});
                    try enc.writeMapLen(if (outer_id != null) 3 else 2);
                    if (outer_id) |id| {
                        try enc.writeStr("id");
                        try enc.writeInt(id);
                    }
                    try enc.writeStr("method");
                    try enc.writeStr("batch");
                    try enc.writeStr("params");
                    try enc.writeMapLen(1);
                    try enc.writeStr("messages");
                    try enc.writeArrayLen(self.msgs.items.len);
                    for (self.msgs.items) |m| try enc.writeRaw(m);
                    try self.client.frameAndFlush(enc.written());
                },
            }

            var results: BatchResults = .{ .format = self.client.format, .arena = std.heap.ArenaAllocator.init(self.client.alloc) };
            if (!has_requests) return results;
            errdefer results.deinit();

            const resp_body = try self.client.readFrame();
            defer self.client.alloc.free(resp_body);
            switch (self.client.format) {
                .json => results.json = try std.json.parseFromSlice(BatchResponseEnvelope, self.client.alloc, resp_body, .{
                    .ignore_unknown_fields = true,
                    .allocate = .alloc_always,
                }),
                .msgpack => {
                    // Kept as the body: each response is decoded only when
                    // its slot is read, straight into the caller's type.
                    results.msgpack_body = try results.arena.allocator().dupe(u8, resp_body);
                    const env = try msgpack.decodeLeaky(MsgpackBatchResponse, results.arena.allocator(), results.msgpack_body, .{});
                    results.msgpack_responses = env.result.responses;
                },
            }
            return results;
        }
    };

    /// Reads and returns exactly one complete frame's body (caller frees
    /// with `self.alloc`), blocking on the socket until one arrives or
    /// `read_timeout` elapses (`error.Timeout`) -- see that field. Routed
    /// through `io.operateTimeout` rather than `stream.read` so the
    /// deadline actually bounds the syscall; `stream.read` has no timeout
    /// form.
    fn readFrame(self: *Client) ![]u8 {
        while (true) {
            if (try self.decoder.next(self.alloc)) |body| return body;

            var read_buf: [4096]u8 = undefined;
            var data: [1][]u8 = .{&read_buf};
            const n = (try (try self.io.operateTimeout(.{ .net_read = .{
                .socket_handle = self.stream.socket.handle,
                .data = &data,
            } }, self.read_timeout)).net_read).data_len;
            if (n == 0) return error.ConnectionClosed;
            try self.decoder.feed(self.alloc, read_buf[0..n]);
        }
    }
};

fn ResponseOf(comptime ResultT: type) type {
    return codec.Result(ResultT);
}

/// The outer shape of a request-form `batch` response:
/// `{result: {responses: [<response object>, ...]}}`. Each element is a
/// whole JSON-RPC response object carrying a sub-message's batch-local
/// `id`; `BatchResults` scans them by id. Left loosely typed
/// (`std.json.Value` per element) since the element result types are
/// heterogeneous and only re-parsed on demand by `BatchResults.get`.
const BatchResponseEnvelope = struct {
    result: struct {
        responses: []const std.json.Value = &.{},
    } = .{},
};

/// `BatchResponseEnvelope` on MessagePack: each response stays encoded.
const MsgpackBatchResponse = struct {
    result: struct {
        responses: []const msgpack.Raw = &.{},
    } = .{},
};

/// The result side of `Client.Batch.send`. `deinit` frees it. For a
/// notification-form batch (no request adders) it's empty and every
/// lookup returns `error.BatchResultMissing`.
pub const BatchResults = struct {
    format: wire.Format,
    /// The parsed response on a JSON connection; null for a
    /// notification-form batch (or on MessagePack).
    json: ?std.json.Parsed(BatchResponseEnvelope) = null,
    /// On MessagePack, each response left encoded (slices of a copy of the
    /// response body held in `arena`), decoded only when `get` asks.
    msgpack_body: []const u8 = &.{},
    msgpack_responses: []const msgpack.Raw = &.{},
    /// Backs the on-demand decode in `get`, and the MessagePack body --
    /// kept separate from `json`'s own arena so this type owns a definite
    /// allocator even for a notification-form batch.
    arena: std.heap.ArenaAllocator,

    pub fn deinit(self: *BatchResults) void {
        if (self.json) |*p| p.deinit();
        self.arena.deinit();
    }

    fn count(self: *const BatchResults) usize {
        return switch (self.format) {
            .json => if (self.json) |p| p.value.result.responses.len else 0,
            .msgpack => self.msgpack_responses.len,
        };
    }

    /// The `id` of response `i`, or null when it has none.
    fn idAt(self: *const BatchResults, i: usize) ?i64 {
        switch (self.format) {
            .json => {
                const obj = switch (self.json.?.value.result.responses[i]) {
                    .object => |o| o,
                    else => return null,
                };
                return switch (obj.get("id") orelse return null) {
                    .integer => |n| n,
                    else => null,
                };
            },
            .msgpack => {
                var scratch: [256]u8 = undefined;
                var fba: std.heap.FixedBufferAllocator = .init(&scratch);
                const r = msgpack.decodeLeaky(struct { id: ?i64 = null }, fba.allocator(), self.msgpack_responses[i].bytes, .{}) catch return null;
                return r.id;
            },
        }
    }

    /// The index of the response for `slot`. The server answers in add
    /// order, so slot `n` is normally at index `n - 1`; that is checked
    /// first. A failed sub-message is dropped rather than left as a hole,
    /// which shifts every later response down, so a miss falls back to
    /// scanning for the id. Without the direct check, reading back every
    /// slot of an N-request batch was N^2 lookups -- most of `gw-grep`'s
    /// time on a large search, at 1000 `create_metadata`s per batch.
    fn element(self: *const BatchResults, slot: Client.Batch.Slot) ?usize {
        const n = self.count();
        const want: i64 = slot.id;
        if (slot.id >= 1 and slot.id <= n) {
            if (self.idAt(slot.id - 1) == want) return slot.id - 1;
        }
        for (0..n) |i| {
            if (self.idAt(i) == want) return i;
        }
        return null;
    }

    /// Decodes the response for `slot` as `{result: T}` and returns the
    /// `result`. A scalar or arena-owned value is safe to use until
    /// `deinit`. Errors `BatchResultMissing` if the slot produced no
    /// response (it failed server-side, or the batch was
    /// notification-form).
    pub fn get(self: *BatchResults, comptime T: type, slot: Client.Batch.Slot) !T {
        const i = self.element(slot) orelse return error.BatchResultMissing;
        const Wrapped = struct { result: T };
        const w = switch (self.format) {
            .json => try std.json.parseFromValueLeaky(Wrapped, self.arena.allocator(), self.json.?.value.result.responses[i], .{
                .ignore_unknown_fields = true,
                .allocate = .alloc_always,
            }),
            .msgpack => try msgpack.decodeLeaky(Wrapped, self.arena.allocator(), self.msgpack_responses[i].bytes, .{}),
        };
        return w.result;
    }

    /// Convenience for the common `create_metadata` slot: returns just
    /// the `MetadataHandle`.
    pub fn metadataHandle(self: *BatchResults, slot: Client.Batch.Slot) !core.MetadataHandle {
        const r = try self.get(struct { handle: core.MetadataHandle }, slot);
        return r.handle;
    }

    /// The rect handle a batched `create_rect` returned.
    pub fn rectHandle(self: *BatchResults, slot: Client.Batch.Slot) !core.RectHandle {
        const r = try self.get(struct { handle: core.RectHandle }, slot);
        return r.handle;
    }

    /// The nine-patch handle a batched `create_nine_patch` returned.
    pub fn ninePatchHandle(self: *BatchResults, slot: Client.Batch.Slot) !core.NinePatchHandle {
        const r = try self.get(struct { handle: core.NinePatchHandle }, slot);
        return r.handle;
    }

    pub fn outlineHandle(self: *BatchResults, slot: Client.Batch.Slot) !core.OutlineHandle {
        const r = try self.get(struct { handle: core.OutlineHandle }, slot);
        return r.handle;
    }
};

/// A cell in renderer-friendly form: `core.Color`/`core.ImageBg` fields
/// instead of raw JSON. Exactly one of `bg`/`bg_image`/`bg_icon` is
/// non-null, mirroring `core.Background`'s tagged union. `fg_icon` (an
/// icon composited over the background -- `draw_icon`'s `foreground: true`
/// and every table body icon) and `metadata_id` are siblings of that
/// union, not part of it -- see `core.Cell`'s doc comment.
pub const RenderCell = struct {
    grapheme: []const u8,
    fg: core.Color,
    bg: ?core.Color,
    bg_image: ?core.ImageBg = null,
    bg_icon: ?core.IconBg = null,
    fg_icon: ?core.IconBg = null,
    metadata_id: ?core.MetadataHandle = null,
    /// This cell is its span's focus cell -- see `core.Cell.meta_focus`.
    focus: bool = false,
    /// `.wide_lead` = left half of a 2-cell wide character (holds the
    /// grapheme), `.wide_spacer` = its blank right half, `.narrow` = an
    /// ordinary 1-cell character.
    wide: core.CellWidth = .narrow,
};

/// Owns the parsed JSON backing a `getCells` response; `deinit` frees it.
/// `cellAt` is a cheap view into that backing data, not a copy -- don't
/// hold onto a `RenderCell` past the snapshot's `deinit()`.
pub const CellsSnapshot = struct {
    parsed: std.json.Parsed(ResponseOf(protocol.CellsResult)),

    pub fn deinit(self: *CellsSnapshot) void {
        self.parsed.deinit();
    }

    pub fn cols(self: *const CellsSnapshot) usize {
        return self.parsed.value.result.cols;
    }

    pub fn rows(self: *const CellsSnapshot) usize {
        return self.parsed.value.result.rows;
    }

    pub fn revision(self: *const CellsSnapshot) u64 {
        return self.parsed.value.result.revision;
    }

    pub fn cellAt(self: *const CellsSnapshot, row: usize, col: usize) RenderCell {
        const c = self.parsed.value.result.cells[row * self.cols() + col];
        return .{
            .grapheme = c.g,
            .fg = .{ .r = c.fg.r, .g = c.fg.g, .b = c.fg.b, .a = c.fg.a },
            .bg = if (c.bg) |bg| .{ .r = bg.r, .g = bg.g, .b = bg.b, .a = bg.a } else null,
            .bg_image = if (c.bg_image) |img| .{
                .handle = img.handle,
                .offset_x = img.offset_x,
                .offset_y = img.offset_y,
                .scale = img.scale,
                .src_right = img.src_right,
                .src_bottom = img.src_bottom,
                .orientation = core.ImageOrientation.fromExif(img.orientation) orelse .normal,
            } else null,
            .bg_icon = if (c.bg_icon) |icon| .{
                .handle = icon.handle,
                .scale = std.meta.stringToEnum(core.IconScale, icon.scale) orelse .fit,
                .h_align = std.meta.stringToEnum(core.HAlign, icon.h_align) orelse .center,
                .v_align = std.meta.stringToEnum(core.VAlign, icon.v_align) orelse .center,
                .max_w = icon.max_w,
                .max_h = icon.max_h,
            } else null,
            .fg_icon = if (c.fg_icon) |icon| .{
                .handle = icon.handle,
                .scale = std.meta.stringToEnum(core.IconScale, icon.scale) orelse .fit,
                .h_align = std.meta.stringToEnum(core.HAlign, icon.h_align) orelse .center,
                .v_align = std.meta.stringToEnum(core.VAlign, icon.v_align) orelse .center,
                .max_w = icon.max_w,
                .max_h = icon.max_h,
            } else null,
            .metadata_id = c.metadata_id,
            .focus = c.focus,
            .wide = blk: {
                const w = c.wide orelse break :blk .narrow;
                if (std.mem.eql(u8, w, "lead")) break :blk .wide_lead;
                if (std.mem.eql(u8, w, "spacer")) break :blk .wide_spacer;
                break :blk .narrow;
            },
        };
    }
};

/// Owns the parsed JSON backing a `get_errors` response. `entries()` and
/// each entry's strings borrow that arena, so keep the report alive while
/// reading it; `deinit` frees it. See `Client.getErrors`.
pub const ErrorReport = struct {
    parsed: std.json.Parsed(ResponseOf(protocol.ErrorsResult)),

    pub fn deinit(self: *ErrorReport) void {
        self.parsed.deinit();
    }

    /// The buffered failed-notification records, oldest first.
    pub fn entries(self: *const ErrorReport) []const protocol.DispatchErrorEntry {
        return self.parsed.value.result.errors;
    }

    /// How many records were lost to a full ring since the previous
    /// `get_errors` on this connection.
    pub fn dropped(self: *const ErrorReport) u64 {
        return self.parsed.value.result.dropped;
    }
};

/// Owns the parsed JSON backing a `toggle_highlight` / `set_highlight` /
/// `clear_highlight` / `get_highlight` response. `entries()` borrows that
/// arena, so keep the snapshot alive while reading it; `deinit` frees it.
pub const HighlightSnapshot = struct {
    parsed: std.json.Parsed(ResponseOf(protocol.HighlightState)),

    pub fn deinit(self: *HighlightSnapshot) void {
        self.parsed.deinit();
    }

    /// Every currently highlighted metadata id on the layer, each with its
    /// stored JSON blob (`json` null for a dangling id).
    pub fn entries(self: *const HighlightSnapshot) []const protocol.HighlightEntry {
        return self.parsed.value.result.entries;
    }
};

/// Owns the parsed JSON backing a `listContexts` response; `deinit`
/// frees it.
/// `getVersion`'s answer. The strings live as long as this does.
pub const HostVersion = struct {
    parsed: std.json.Parsed(ResponseOf(protocol.VersionResult)),

    pub fn deinit(self: *HostVersion) void {
        self.parsed.deinit();
    }

    pub fn value(self: *const HostVersion) protocol.VersionResult {
        return self.parsed.value.result;
    }
};

/// `getSplit`'s answer. The child list lives as long as this does.
/// `getClipboardFiles`'s answer. The slices live as long as this does.
pub const ClipboardContents = struct {
    parsed: std.json.Parsed(ResponseOf(protocol.ClipboardResult)),

    pub fn deinit(self: *ClipboardContents) void {
        self.parsed.deinit();
    }

    pub fn text(self: *const ClipboardContents) []const u8 {
        return self.parsed.value.result.text;
    }

    pub fn files(self: *const ClipboardContents) []const []const u8 {
        return self.parsed.value.result.files;
    }

    pub fn cut(self: *const ClipboardContents) bool {
        return self.parsed.value.result.cut;
    }
};

pub const SplitState = struct {
    parsed: std.json.Parsed(ResponseOf(protocol.GetSplitResult)),

    pub fn deinit(self: *SplitState) void {
        self.parsed.deinit();
    }

    pub fn value(self: *const SplitState) protocol.GetSplitResult {
        return self.parsed.value.result;
    }
};

pub const ContextList = struct {
    parsed: std.json.Parsed(ResponseOf(protocol.ListContextsResult)),

    pub fn deinit(self: *ContextList) void {
        self.parsed.deinit();
    }

    /// This connection's own active context.
    pub fn current(self: *const ContextList) core.ContextHandle {
        return self.parsed.value.result.current;
    }

    /// The pane's stack, top (on screen) first.
    pub fn entries(self: *const ContextList) []const protocol.ContextEntry {
        return self.parsed.value.result.contexts;
    }

    /// Contexts the window manager moved out of this pane that still
    /// live elsewhere (`list_contexts`' `moved_out`).
    pub fn movedOut(self: *const ContextList) []const core.ContextHandle {
        return self.parsed.value.result.moved_out;
    }

    /// `handle`'s title, or null when it isn't in the pane any more.
    pub fn title(self: *const ContextList, handle: core.ContextHandle) ?[]const u8 {
        for (self.entries()) |e| {
            if (e.context == handle) return e.title;
        }
        return null;
    }
};

/// Owns the parsed JSON backing a `getInputState` response; `deinit`
/// frees it. A one-time snapshot -- see `InputListener` for a
/// live-updating equivalent.
pub const InputStateSnapshot = struct {
    parsed: std.json.Parsed(ResponseOf(protocol.InputStateResult)),

    pub fn deinit(self: *InputStateSnapshot) void {
        self.parsed.deinit();
    }

    pub fn keysDown(self: *const InputStateSnapshot) []const []const u8 {
        return self.parsed.value.result.keys_down;
    }

    pub fn mouseButtonsDown(self: *const InputStateSnapshot) []const []const u8 {
        return self.parsed.value.result.mouse_buttons_down;
    }

    pub fn isKeyDown(self: *const InputStateSnapshot, key: core.Key) bool {
        for (self.keysDown()) |k| {
            if (std.mem.eql(u8, k, key.name())) return true;
        }
        return false;
    }

    pub fn isMouseButtonDown(self: *const InputStateSnapshot, button: core.MouseButton) bool {
        for (self.mouseButtonsDown()) |b| {
            if (std.mem.eql(u8, b, button.name())) return true;
        }
        return false;
    }

    pub fn cursorPixel(self: *const InputStateSnapshot) PxPos {
        return self.parsed.value.result.cursor_px;
    }

    pub fn cursorCell(self: *const InputStateSnapshot) CellPos {
        return self.parsed.value.result.cursor_cell;
    }
};

/// One queued, discrete key press/release, in arrival order -- unlike
/// `InputState`'s down-set (a live cache, good for "is X held right
/// now"), this is what a line editor needs ("the user just pressed
/// enter", exactly once). Owns no memory.
///
/// `mods` is the modifier state *when the host generated the event*, not
/// when it is consumed -- use it rather than `InputListener.isKeyDown`
/// for chords, or a program that falls behind reads a quick Ctrl+W as a
/// plain `w` because Ctrl was released by the time it got there.
pub const KeyEvent = struct {
    /// Decoded from the wire name once; `.unknown` for a key this build
    /// doesn't have (a newer host's). Nothing to free.
    key: core.Key,
    pressed: bool,
    mods: core.Mods = .{},

    /// `mods.ctrl`, spelled the way a key handler reads.
    pub fn ctrl(self: KeyEvent) bool {
        return self.mods.ctrl;
    }
    pub fn alt(self: KeyEvent) bool {
        return self.mods.alt;
    }
    pub fn shift(self: KeyEvent) bool {
        return self.mods.shift;
    }
    pub fn super(self: KeyEvent) bool {
        return self.mods.super;
    }
};
/// One queued `text` notification: committed text input (`text` is a
/// UTF-8 string of one or more codepoints). `text` is owned -- free it
/// with the same allocator passed to `InputListener.connect`. Distinct
/// from `KeyEvent`: this is what the user typed, not which physical key
/// moved -- the only correct source for a non-US layout, an AltGr combo
/// or CJK IME composition.
pub const TextEvent = struct { text: []const u8 };
pub const MouseButtonEvent = struct {
    /// Decoded like `KeyEvent.key`; nothing to free.
    button: core.MouseButton,
    pressed: bool,
    px: PxPos,
    cell: CellPos,
    /// Root layer's scrollback view offset at click time (see
    /// `core.Layer.view_scroll`) -- feed this straight into
    /// `Client.getMetadata`'s `view_offset` so a click made while the host
    /// is scrolled back resolves to the row actually under the pointer.
    view_offset: usize = 0,
    /// Modifiers held when the click happened -- see `KeyEvent.mods`.
    mods: core.Mods = .{},
    /// 1 for a single click, 2 for a double, 3 for a triple (see
    /// `protocol.MouseButtonParams.clicks`). A release carries its press's.
    clicks: u8 = 1,
};
/// One `mouse_move` notification: the pointer's new pixel + cell
/// position. No owned memory -- handed back by value like `ResizeEvent`.
/// Only arrives on a cell change (the server coalesces per-pixel motion).
pub const MouseMoveEvent = struct { px: PxPos, cell: CellPos, mods: core.Mods = .{} };
/// One `resize` notification: the window's new size in cells, and one
/// cell's size in pixels (a font step arrives as a resize, so this is
/// where a pixel-aware program picks up the new metrics). No owned
/// memory: nothing for the caller to free.
pub const ResizeEvent = struct { cols: usize, rows: usize, cell: core.CellMetrics };

/// One `shutdown` notification: the host window is closing. `grace_ms` is
/// roughly how long the host waits for this process to exit before it
/// tears down anyway. No owned memory. Delivered on the same ordered
/// queue as key/text (`Event.shutdown`) so a consumer sees it in
/// line with the input it has already queued.
pub const ShutdownEvent = struct { grace_ms: u32 };

/// One `focus` notification: whether the host's window has the keyboard
/// (see `protocol.FocusParams`). No owned memory, and on the same ordered
/// queue as key/text, so a client that dims its own cursor does it in
/// line with the keystroke that came just before the window went away.
pub const FocusEvent = struct { focused: bool };

/// `get_property(layer, "scroll_offset")`'s result -- where the viewport
/// sits and how far it can go on each axis.
pub const ScrollOffsetState = protocol.ScrollOffsetResult;

/// One `set_split_children` entry -- see `protocol.SplitChildParams` and
/// its constructors.
pub const SplitChildInput = protocol.SplitChildParams;


/// What `create_pane` answers with: the pane, and the context it shows.
pub const PaneCreated = struct {
    pane: core.PaneHandle,
    context: core.ContextHandle,
};
/// A `scroll_offset` notification: a layer's viewport moved over its
/// content grid (the host's wheel or scrollbar, or another client's
/// `set_property`). Carries the handle, unlike `ScrollEvent`, which is
/// always the root layer's scrollback.
pub const ScrollOffsetEvent = struct {
    layer: core.LayerHandle,
    row: usize,
    col: usize,
    max_row: usize,
    max_col: usize,
};

/// A `layer_resize` notification: the user dragged `layer`'s
/// `resize_edge` and wants it `cols` x `rows` (`cols` is 0 from a host
/// that predates side edges). Nothing has been resized yet
/// -- the owning client applies it. Check `context` as well as `layer`:
/// handles are per-context and every `"layout"` subscriber hears it.
pub const LayerResizeEvent = struct {
    context: core.ContextHandle,
    layer: core.LayerHandle,
    rows: usize,
    cols: usize = 0,
};

/// One layer's bounds from a `layout` notification.
pub const LayoutBounds = struct {
    layer: core.LayerHandle,
    row: usize,
    col: usize,
    cols: usize,
    rows: usize,
};

/// One pane's rect, as carried by a `pane_layout` notification. The rect
/// is relative to `tree` (each tree is its own window).
pub const PaneBounds = struct {
    pane: core.PaneHandle,
    tree: core.TreeHandle = core.root_tree_handle,
    row: usize,
    col: usize,
    cols: usize,
    rows: usize,
};

/// A queued `pane_layout` notification: every mapped pane's window
/// rect. Owns `panes`, freed by `Event.deinit`. Only a window manager ever subscribes to this -- it is the one
/// message that exposes pane geometry.
pub const PaneLayoutEvent = struct {
    panes: []PaneBounds,

    pub fn deinit(self: PaneLayoutEvent, alloc: std.mem.Allocator) void {
        alloc.free(self.panes);
    }

    /// This event's bounds for `pane`, or null if it wasn't in it.
    pub fn boundsFor(self: PaneLayoutEvent, pane: core.PaneHandle) ?PaneBounds {
        for (self.panes) |b| {
            if (b.pane == pane) return b;
        }
        return null;
    }
};

/// A queued `split_context_request`: glyphwire-host's context switcher
/// asks the window manager to give `context`, now in `pane`'s stack, a
/// pane of its own beside that one, split along `axis` (`.row`: to the
/// right, `.column`: below). Owns no memory.
pub const SplitContextRequestEvent = struct {
    pane: core.PaneHandle,
    context: core.ContextHandle,
    axis: core.SplitAxis,
};

/// A queued `move_context_request`: glyphwire-host's context switcher
/// asks the window manager to move `context`, now in `pane`'s stack, to
/// another existing pane, which the manager has the user pick. Owns no
/// memory.
pub const MoveContextRequestEvent = struct {
    pane: core.PaneHandle,
    context: core.ContextHandle,
};

/// A queued `close_tree_request`: the user closed the glyphwire-host
/// window showing `tree`. With `merge` they chose to keep its programs
/// (move its panes into the root tree), otherwise to close them. Owns no
/// memory.
pub const CloseTreeRequestEvent = struct {
    tree: core.TreeHandle,
    merge: bool,
};

/// A queued `pane_exit` notification: the program `spawn_in_pane` started
/// in `pane` has finished. The pane itself is untouched -- it belongs to
/// the manager, which decides whether to respawn or tear down.
pub const PaneExitEvent = struct {
    pane: core.PaneHandle,
    status: i64,
};

/// A queued `pane_focus` notification: `pane` now has input focus,
/// however it got it -- including the host's click-to-focus, which no
/// manager command caused.
pub const PaneFocusEvent = struct {
    pane: core.PaneHandle,
};

/// A queued `remote_exit` notification: the remote session `session`
/// (`Client.startRemote`) has ended, with `ssh`'s wait status. Broadcast
/// to every `remote` subscriber, so a consumer waiting on one particular
/// session must check the id.
pub const RemoteExitEvent = struct {
    session: u64,
    status: i64,
    /// False when the session never came up at all -- see
    /// `protocol.RemoteExitParams.started`.
    started: bool,
    /// The user declined a nested session when the host asked -- see
    /// `protocol.RemoteExitParams.refused`.
    refused: bool = false,
};

/// A `layout` notification: every pane whose bounds changed after the
/// split tree was re-laid-out. Owns `layers`; the caller that takes it off
/// the queue must call `deinit`.
pub const LayoutEvent = struct {
    layers: []LayoutBounds,

    pub fn deinit(self: LayoutEvent, alloc: std.mem.Allocator) void {
        alloc.free(self.layers);
    }

    /// This event's bounds for `layer`, or null if it wasn't in it.
    pub fn boundsFor(self: LayoutEvent, layer: core.LayerHandle) ?LayoutBounds {
        for (self.layers) |b| {
            if (b.layer == layer) return b;
        }
        return null;
    }
};
/// One `scroll` notification: a layer's scrollback-ring view offset
/// (`offset` rows shown above the live viewport, out of `max` retained).
/// `layer` is `null` for the root layer's scrollback -- the common case,
/// the window wheel / right-edge bar and `glyphwire-shell`'s browse
/// cursor -- and a handle when a non-root layer's ring moved (a
/// `scroll_view` on it, or a `gmux` pane wheel). A root-only consumer
/// filters on `layer == null`. No owned memory -- handed back by value
/// like `ResizeEvent`.
pub const ScrollEvent = struct { layer: ?core.LayerHandle = null, offset: usize, max: usize };

/// One `context` notification: the now-visible context's handle and the
/// size of its root layer. A client that manages its own context
/// compares `context` against its own handle to tell "I'm on screen"
/// from "I've been backgrounded (or culled)". No owned memory.
pub const ContextEvent = struct { context: core.ContextHandle, cols: usize, rows: usize };

/// Every notification an `InputListener` can queue, in one tagged union
/// so a program handles them from a single ordered loop
/// (`InputListener.next`). `deinit` frees whatever the variant owns; a
/// variant with nothing owned makes it a no-op, so a consumer can always
/// `defer ev.deinit(alloc)` without caring which kind it got.
///
/// `key` and `text` share a timeline -- the host sends `key_down enter`
/// and the `text` for what preceded it on the same connection -- so a
/// line editor consumes them from this one ordered queue, not two, or
/// "type then Enter" races. `isInput` picks out the kinds a line editor
/// handles.
pub const Event = union(enum) {
    key: KeyEvent,
    text: TextEvent,
    /// One `paste` notification: committed clipboard text to insert
    /// (`text` owned, freed like `text`). Kept on the same ordered queue
    /// as `key`/`text` so it lands in the line at the caret position it
    /// was pasted at. Distinct from `text` so a consumer can treat it
    /// differently -- glyphwire-shell inserts it literally, newlines and
    /// all, without submitting.
    paste: TextEvent,
    /// One `copy_request` notification: the user pressed the copy
    /// shortcut with nothing selected. No payload -- the consumer answers
    /// by calling `Client.setClipboard` with whatever it wants copied
    /// (glyphwire-shell: the current prompt line).
    copy_request,
    /// One `shutdown` notification: the host window is closing. No owned
    /// memory. glyphwire-shell treats it like a typed `exit` -- flush
    /// persistent state, then return from its prompt loop.
    shutdown: ShutdownEvent,
    /// The host's window gained or lost the keyboard. Not input (see
    /// `isInput`): it is a fact about the window, like `resize`, and a
    /// client handles it apart from its key handling.
    focus: FocusEvent,
    /// One `window_key_down` / `window_key_up`: a named key that followed
    /// this connection's registered window prefix, so it is a window
    /// command rather than input for any program. Only a window manager
    /// ever receives these, and a window manager receives *nothing else* --
    /// it is never in the focused pane, so no program's keystrokes reach it
    /// at all. Owns no memory, like `key`.
    ///
    /// A separate variant from `key` on purpose: a manager must never be
    /// able to confuse a command for its own with input meant for a pane,
    /// and the type system is a better place to enforce that than a comment.
    window_key: KeyEvent,
    /// One `window_text`: committed text that followed the window prefix.
    /// How most prefix commands arrive, since a plain printable key with no
    /// modifiers is delivered as text. `text` owned.
    window_text: TextEvent,
    mouse_button: MouseButtonEvent,
    mouse_move: MouseMoveEvent,
    /// A `CSI 6n` / DA / DECRQM answer to write to a pty master. Owned.
    terminal_reply: []u8,
    resize: ResizeEvent,
    scroll: ScrollEvent,
    scroll_offset: ScrollOffsetEvent,
    layout: LayoutEvent,
    layer_resize: LayerResizeEvent,
    pane_layout: PaneLayoutEvent,
    pane_exit: PaneExitEvent,
    pane_focus: PaneFocusEvent,
    split_context_request: SplitContextRequestEvent,
    move_context_request: MoveContextRequestEvent,
    close_tree_request: CloseTreeRequestEvent,
    remote_exit: RemoteExitEvent,
    context: ContextEvent,
    /// The window theme changed, and this connection's context follows
    /// it. No payload kept: what a client needs from the new theme it
    /// reads with `Client.getTheme`.
    theme,

    pub fn deinit(self: Event, alloc: std.mem.Allocator) void {
        switch (self) {
            .text, .paste, .window_text => |t| alloc.free(t.text),
            .terminal_reply => |b| alloc.free(b),
            .layout => |l| l.deinit(alloc),
            .pane_layout => |l| l.deinit(alloc),
            .key, .window_key, .mouse_button, .copy_request, .shutdown, .focus, .mouse_move, .resize, .scroll, .scroll_offset, .layer_resize, .pane_exit, .pane_focus, .split_context_request, .move_context_request, .close_tree_request, .remote_exit, .context, .theme => {},
        }
    }

    /// Whether this is input a line editor handles: keys, typed and
    /// pasted text, the copy shortcut, the window's shutdown, and a window
    /// manager's own keys. The rest are facts about the window or the
    /// session (size, focus, scroll, layout, ...).
    pub fn isInput(self: Event) bool {
        return switch (self) {
            .key, .text, .paste, .copy_request, .shutdown, .window_key, .window_text => true,
            else => false,
        };
    }
};

/// The wire names of `streams`, for `subscribe`'s `events`, written into
/// `buf` (one slot per `Stream`, so any list without repeats fits).
fn streamNames(streams: []const dispatch.Stream, buf: *[@typeInfo(dispatch.Stream).@"enum".field_names.len][]const u8) []const []const u8 {
    std.debug.assert(streams.len <= buf.len);
    for (streams, 0..) |stream, i| buf[i] = @tagName(stream);
    return buf[0..streams.len];
}

/// A dedicated, subscribed connection: sends `subscribe(streams)` once,
/// then a background thread continuously reads pushed notifications and
/// appends each one to a **single arrival-ordered queue** of `Event`s,
/// while keeping mutex-guarded live caches (`isKeyDown`, `cursorCell`,
/// `size`, `scroll`, `visibleContext`) current.
///
/// The one loop a program needs is `next`:
///
/// ```zig
/// while (try listener.next(timeout)) |ev| {
///     defer ev.deinit(listener.alloc);
///     switch (ev) { .key => |k| ..., .resize => |r| ..., else => {} }
/// }
/// ```
///
/// Every notification wakes it -- resize, scroll, layout and context
/// included -- so there is no reason to poll on a fixed interval, and
/// events come out in the order the host sent them (a resize that arrived
/// after a keystroke is handled after it). There are no per-stream
/// pollers: a loop that only cares about one stream still takes every
/// event, so nothing it ignores piles up behind it.
///
/// Deliberately a separate connection from `Client`: interleaving
/// unsolicited push notifications with synchronous request/response
/// traffic on one connection would need demuxing this codebase doesn't
/// build yet (see `Client`'s doc comment -- one request in flight at a
/// time, assuming the next frame off the wire is always that request's
/// response).
pub const InputListener = struct {
    io: std.Io,
    alloc: std.mem.Allocator,
    stream: std.Io.net.Stream,
    /// This connection's encoding -- the process default (see
    /// `processWireFormat`), like `Client.connect`'s.
    format: wire.Format = .json,
    listen_thread: std.Thread,
    mutex: std.Io.Mutex = .init,
    state: core.InputState,
    /// Last reported pointer position, mirrored from `mouse_button` /
    /// `mouse_move` notifications.
    pointer: core.PointerState = .{},
    /// Every queued notification, oldest first. See `Event`.
    events: std.ArrayList(Event) = .empty,
    /// Posted once per appended event (not on a coalescing replace), so
    /// `next` blocks instead of polling. Not kept in exact sync with
    /// `events.items.len` -- `pollNext` pops without taking a permit -- so a
    /// waiter re-checks the queue after every wake and treats an empty one
    /// as a spurious wake.
    sem: std.Io.Semaphore = .{},
    /// Set by `wake` and cleared by whichever waiter observes it. See
    /// `wake` -- this is why a bare `sem.post` wouldn't do.
    woken: std.atomic.Value(bool) = .init(false),
    /// How many `.mouse_move` entries `events` holds, for the cap in
    /// `enqueue`.
    mouse_moves_queued: usize = 0,
    /// Live caches of the newest `resize` / `scroll` / `context`, readable
    /// whether or not the queued event has been consumed yet. Each stays
    /// null until its first notification arrives.
    last_size: ?ResizeEvent = null,
    last_scroll: ?ScrollEvent = null,
    last_context: ?ContextEvent = null,

    /// A queue that nobody drains `mouse_move` from (a prompt loop that
    /// only wants keys) must not grow without bound: past this many queued
    /// moves the oldest is dropped. A consumer that fell this far behind
    /// isn't tracking a gesture any more.
    const max_queued_mouse_moves = 512;

    /// Connects, subscribes to `streams`, and waits for the subscribe ack
    /// before spawning the background reader -- so by the time this
    /// returns, the subscription is guaranteed to be in effect and the
    /// only frames the reader thread will ever see on this connection are
    /// genuine pushed notifications. Heap-allocated (returns a pointer)
    /// since the background thread outlives this call's stack frame.
    pub fn connect(
        io: std.Io,
        alloc: std.mem.Allocator,
        socket_path: []const u8,
        streams: []const dispatch.Stream,
    ) !*InputListener {
        return connectAt(io, alloc, socket_path, streams, .fromProcess());
    }

    /// `connect`, but for a listener whose seat isn't the process's own
    /// -- glyphwire-host opening a connection on behalf of one particular
    /// pane (`host/remote.zig`'s `ssh` auth prompt), where the host
    /// process is seated in no pane at all.
    ///
    /// A parameter rather than a call after connecting, for the reason
    /// `sendSubscribeAndWaitForAck` spells out: the seat has to ride inside
    /// `subscribe`, or the connection is briefly subscribed somewhere else.
    pub fn connectAt(
        io: std.Io,
        alloc: std.mem.Allocator,
        socket_path: []const u8,
        streams: []const dispatch.Stream,
        seat: Seat,
    ) !*InputListener {
        const addr = try std.Io.net.UnixAddress.init(socket_path);
        const stream = try addr.connect(io);

        const self = try alloc.create(InputListener);
        errdefer alloc.destroy(self);
        self.* = .{
            .io = io,
            .alloc = alloc,
            .stream = stream,
            .format = process_wire_format,
            .listen_thread = undefined,
            .state = .{},
        };

        try self.sendSubscribeAndWaitForAck(streams, seat);

        // Joined by deinit, unlike most background threads in this
        // codebase: `state`/`mutex` must outlive the last access this
        // thread makes to them, so deinit needs to know the thread has
        // actually stopped before it frees `self`.
        self.listen_thread = try std.Thread.spawn(.{}, listenThread, .{self});

        return self;
    }

    /// Discovery, same as `Client.connectFromEnv`.
    pub fn connectFromEnv(
        io: std.Io,
        alloc: std.mem.Allocator,
        environ_map: *const std.process.Environ.Map,
        streams: []const dispatch.Stream,
    ) !*InputListener {
        const socket_path = environ_map.get("GLYPHWIRE_SOCK") orelse return error.NoSession;
        notePaneFromEnviron(environ_map);
        return connect(io, alloc, socket_path, streams);
    }

    /// Shuts the connection down (unblocking the reader thread's current
    /// or next read with an error/EOF -- unlike a bare `close`, this is
    /// well-defined to do from a thread other than the one blocked in the
    /// read, per POSIX shutdown(2)), waits for that thread to actually
    /// exit, then closes the socket and frees the listener.
    pub fn deinit(self: *InputListener) void {
        self.stream.shutdown(self.io, .both) catch {};
        self.listen_thread.join();
        self.stream.close(self.io);
        for (self.events.items) |ev| ev.deinit(self.alloc);
        self.events.deinit(self.alloc);
        self.alloc.destroy(self);
    }

    /// Pops the oldest queued event of any kind, blocking until one
    /// arrives or `timeout` elapses (`null` on timeout). The caller owns
    /// the result: `ev.deinit(listener.alloc)`.
    pub fn next(self: *InputListener, timeout: std.Io.Timeout) !?Event {
        return self.waitFirst(timeout, anyEvent);
    }

    /// `next` without blocking.
    pub fn pollNext(self: *InputListener) ?Event {
        return self.takeFirst(anyEvent);
    }

    /// One pass of a full-screen program's event loop: wait for the
    /// first event, then take whatever else is already queued, so the
    /// whole burst is handled before the next frame is drawn.
    ///
    ///     var events = listener.drain(timeout);
    ///     while (!self.quit) {
    ///         const ev = try events.next() orelse break;
    ///         try self.handleEvent(ev);
    ///     }
    ///
    /// The caller keeps its own stop condition (a `quit` set mid-burst
    /// leaves the rest queued) and owns each event as with `next`.
    /// (Not to be confused with `Client.Batch`, which sends messages.)
    pub fn drain(self: *InputListener, timeout: std.Io.Timeout) Drain {
        return .{ .listener = self, .timeout = timeout };
    }

    /// `drain` that doesn't wait for the first event either: for a loop
    /// that has work of its own pending (a parse step) and only wants
    /// what has already arrived.
    pub fn pollDrain(self: *InputListener) Drain {
        return .{ .listener = self, .timeout = .none, .waited = true };
    }

    /// The iterator `drain` / `pollDrain` return. `next` blocks (up to
    /// `timeout`) only on its first call; after that it polls, and null
    /// means the queue is empty. `taken` counts the events handed out,
    /// so a caller can tell a timeout (0) from a burst.
    pub const Drain = struct {
        listener: *InputListener,
        timeout: std.Io.Timeout,
        waited: bool = false,
        taken: usize = 0,

        pub fn next(self: *Drain) !?Event {
            const ev = if (self.waited)
                self.listener.pollNext()
            else blk: {
                self.waited = true;
                break :blk try self.listener.next(self.timeout);
            };
            if (ev != null) self.taken += 1;
            return ev;
        }
    };

    fn anyEvent(_: Event) bool {
        return true;
    }

    /// Removes and returns the oldest queued event `matches` accepts.
    fn takeFirst(self: *InputListener, comptime matches: fn (Event) bool) ?Event {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.events.items, 0..) |ev, i| {
            if (!matches(ev)) continue;
            if (ev == .mouse_move) self.mouse_moves_queued -= 1;
            return self.events.orderedRemove(i);
        }
        return null;
    }

    /// `takeFirst`, blocking on `sem` until a matching event is queued or
    /// `timeout` passes. Converts the timeout to a deadline once so a
    /// wake for some other stream doesn't restart the clock.
    fn waitFirst(self: *InputListener, timeout: std.Io.Timeout, comptime matches: fn (Event) bool) !?Event {
        const deadline = timeout.toDeadline(self.io);
        while (true) {
            if (self.takeFirst(matches)) |ev| return ev;
            // A `wake` while nothing was queued: return "no event" rather
            // than going back to sleep, so the caller's loop gets a turn.
            // Checked after the queue so a real event always wins the race.
            if (self.woken.swap(false, .acquire)) return null;
            self.sem.waitTimeout(self.io, deadline) catch |err| switch (err) {
                error.Timeout => return null,
                error.Canceled => |e| return e,
            };
        }
    }

    /// Wakes a blocked `next` from another thread, without
    /// queueing an event: the waiter returns `null` exactly as it would on
    /// a timeout, which every caller already handles by going round its
    /// loop again.
    ///
    /// This is what lets a program block on `next(.none)` -- no polling
    /// interval, no latency floor -- while *also* having work arrive from
    /// somewhere the display server knows nothing about: a language
    /// server's stdout (`zoe/lsp.zig`, the first caller), a build finishing,
    /// a file watcher. The thread doing that work parks its result wherever
    /// the UI will look and calls this.
    ///
    /// A flag rather than a bare `sem.post` because `waitFirst` loops on an
    /// empty queue: a permit with nothing behind it would be consumed and
    /// waited on again, and the caller would never get its turn. Coalescing
    /// is deliberate -- ten wakes before the waiter runs are one turn round
    /// the loop, which is what a drain-everything consumer wants.
    pub fn wake(self: *InputListener) void {
        self.woken.store(true, .release);
        self.sem.post(self.io);
    }

    /// Appends one parsed notification (the reader thread's only way into
    /// the queue). Coalesces a `resize` or `mouse_move` onto an identical
    /// kind at the tail -- only the newest value of a run matters, and
    /// replacing the tail never reorders anything.
    fn enqueue(self: *InputListener, ev: Event) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        switch (ev) {
            .resize => |r| self.last_size = r,
            .scroll => |s| self.last_scroll = s,
            .context => |c| self.last_context = c,
            else => {},
        }
        if (self.events.items.len > 0) {
            const tail = &self.events.items[self.events.items.len - 1];
            const coalesce = (ev == .resize and tail.* == .resize) or
                (ev == .mouse_move and tail.* == .mouse_move);
            if (coalesce) {
                tail.* = ev;
                return;
            }
        }
        if (ev == .mouse_move) {
            if (self.mouse_moves_queued >= max_queued_mouse_moves) {
                for (self.events.items, 0..) |old, i| {
                    if (old != .mouse_move) continue;
                    _ = self.events.orderedRemove(i);
                    self.mouse_moves_queued -= 1;
                    break;
                }
            }
            self.mouse_moves_queued += 1;
        }
        try self.events.append(self.alloc, ev);
        self.sem.post(self.io);
    }

    pub fn isKeyDown(self: *InputListener, key: core.Key) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.state.isKeyDown(key);
    }

    pub fn isMouseButtonDown(self: *InputListener, button: core.MouseButton) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.state.isMouseButtonDown(button);
    }

    /// The most recently pushed window size, or null if no `resize`
    /// notification has arrived on this listener yet -- a live-cache read
    /// (like `isKeyDown`), independent of whether the queued event has
    /// been consumed.
    pub fn size(self: *InputListener) ?ResizeEvent {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.last_size;
    }

    /// The most recently pushed scrollback view offset, or null if no
    /// `scroll` notification has arrived yet -- a live-cache read (like
    /// `size`).
    pub fn scroll(self: *InputListener) ?ScrollEvent {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.last_scroll;
    }

    /// The most recently pushed visible-context event, or null if none
    /// has arrived yet -- a live-cache read (like `size`).
    pub fn visibleContext(self: *InputListener) ?ContextEvent {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.last_context;
    }

    pub fn cursorPixel(self: *InputListener) PxPos {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return .{ .x = self.pointer.cursor_px.x, .y = self.pointer.cursor_px.y };
    }

    pub fn cursorCell(self: *InputListener) CellPos {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return .{ .row = self.pointer.cursor_cell.row, .col = self.pointer.cursor_cell.col };
    }

    /// Sends `attach_context(context)` on this listener's own connection
    /// so the raw input streams it's subscribed to (`key`/`text`/
    /// `mouse_*`) follow that context's visibility -- once its `Client`
    /// has `createContext`'d, its paired listener calls this with the
    /// same handle, and then a backgrounded context's listener stops
    /// receiving keystrokes meant for whatever is now on screen.
    /// Fire-and-forget (a notification, no ack); safe to call while the
    /// reader thread is running (nothing else writes this connection).
    pub fn attachContext(self: *InputListener, context: core.ContextHandle, token: *const core.AccessToken) !void {
        const body = try codec.notification(self.format, self.alloc, "attach_context", protocol.AttachContextParams{ .context = context, .token = token }, .{});
        defer self.alloc.free(body);
        try self.writeBody(body);
    }

    /// Sends `attach_pane(pane)` on this listener's own connection: the
    /// window-manager counterpart of `attachContext`, for a manager that
    /// draws on a pane of its own (`Client.setOverlayPane`) and wants the
    /// raw input streams it subscribed to while that pane has focus. A
    /// notification for the reason `joinWindowManager` is; send that first,
    /// since binding a pane needs the role.
    pub fn attachPane(self: *InputListener, pane: core.PaneHandle) !void {
        const body = try codec.notification(self.format, self.alloc, "attach_pane", protocol.AttachPaneParams{ .pane = pane }, .{});
        defer self.alloc.free(body);
        try self.writeBody(body);
    }

    /// Frames and flushes one body (plus, before the first, the format's
    /// preamble -- see `sendSubscribeAndWaitForAck`).
    fn writeBody(self: *InputListener, body: []const u8) !void {
        var write_buf: [1024]u8 = undefined;
        var w = self.stream.writer(self.io, &write_buf);
        try wire.writeFrameAs(&w.interface, self.format, body);
        try w.interface.flush();
    }

    /// Joins the window-manager role its paired `Client` already claimed,
    /// using the token that claim returned. Without this the role is held
    /// by the connection that issues pane calls while the window command
    /// stream arrives on this one, and the commands reach nobody.
    ///
    /// A notification for the same reason `attachContext` is: the reader
    /// thread is already running, so there is nowhere to read an ack.
    /// Ordering makes it safe anyway -- everything this connection receives
    /// afterwards is decided on the server, after this has been processed.
    pub fn joinWindowManager(self: *InputListener, token: u64) !void {
        const body = try codec.notification(self.format, self.alloc, "join_role", protocol.RequestRoleParams{ .role = "window_manager", .token = token }, .{});
        defer self.alloc.free(body);
        try self.writeBody(body);
    }

    /// `subscribe`, carrying this connection's pane when `GLYPHWIRE_PANE`
    /// is set.
    ///
    /// The pane rides *inside* `subscribe` rather than arriving as a
    /// separate `attach_pane` first, because `subscribe` is what arms the
    /// broadcast fan-out: a connection that were subscribed but not yet
    /// bound would, for that window, be gated against the wrong pane and
    /// could receive keystrokes meant for another program. Folding the two
    /// into one message makes that window impossible rather than merely
    /// small.
    fn sendSubscribeAndWaitForAck(self: *InputListener, streams: []const dispatch.Stream, seat: Seat) !void {
        const token: ?[]const u8 = if (seat.token) |*t| t else null;
        var names: [@typeInfo(dispatch.Stream).@"enum".field_names.len][]const u8 = undefined;
        const params: protocol.SubscribeParams = .{
            .events = streamNames(streams, &names),
            .context = seat.context,
            .pane = if (seat.context == null) seat.pane else null,
            .token = token,
        };
        const body = try codec.request(self.format, self.alloc, 1, "subscribe", params, .{ .omit_nulls = true });
        defer self.alloc.free(body);

        // The connection's first bytes: the preamble rides in front of
        // `subscribe`, its first frame.
        var write_buf: [1024]u8 = undefined;
        var w = self.stream.writer(self.io, &write_buf);
        try wire.writePreamble(&w.interface, self.format);
        try wire.writeFrameAs(&w.interface, self.format, body);
        try w.interface.flush();

        var decoder: wire.FrameDecoder = .{ .format = self.format };
        defer decoder.deinit(self.alloc);

        var read_buf: [4096]u8 = undefined;
        while (true) {
            var data: [1][]u8 = .{&read_buf};
            const n = try net_read.readSome(self.stream, self.io, &data);
            if (n == 0) return error.ConnectionClosed;
            try decoder.feed(self.alloc, read_buf[0..n]);
            if (try decoder.next(self.alloc)) |ack| {
                defer self.alloc.free(ack);
                try checkRemoteError(self.format, self.alloc, ack);
                return;
            }
        }
    }

    fn listenThread(self: *InputListener) void {
        self.listenLoop() catch |err| {
            std.log.err("glyphwire InputListener stopped: {t}", .{err});
        };
    }

    fn listenLoop(self: *InputListener) !void {
        var decoder: wire.FrameDecoder = .{ .format = self.format };
        defer decoder.deinit(self.alloc);

        var read_buf: [4096]u8 = undefined;
        while (true) {
            var data: [1][]u8 = .{&read_buf};
            const n = try net_read.readSome(self.stream, self.io, &data);
            if (n == 0) return;
            try decoder.feed(self.alloc, read_buf[0..n]);

            while (try decoder.next(self.alloc)) |body| {
                defer self.alloc.free(body);
                self.handleNotification(body) catch |err| {
                    std.log.err("glyphwire InputListener: bad notification: {t}", .{err});
                };
            }
        }
    }

    fn handleNotification(self: *InputListener, body: []const u8) !void {
        const parsed = try codec.parseEnvelope(self.format, self.alloc, body);
        defer parsed.deinit();
        const method = parsed.value.method;
        const params = parsed.value.params;

        // Every event the server can push is listed, so a new one fails to
        // compile here until the client decodes it or says why it doesn't.
        // A method this build doesn't know (a newer host's) is skipped.
        const event = dispatch.PushEvent.fromMethod(method) orelse return;
        switch (event) {
            .key, .window_key_down, .window_key_up => {
                const p = try self.parseParams(protocol.KeyParams, params);
                defer p.deinit();
                const window = event != .key;
                const pressed = std.mem.endsWith(u8, method, "_down");
                const key = core.Key.fromName(p.value.key);
                const ev: KeyEvent = .{ .key = key, .pressed = pressed, .mods = p.value.mods };
                if (window) {
                    // Deliberately *not* folded into `state`'s down-set: this
                    // key never reached any program, so reporting it as held
                    // would make a manager's own modifier checks disagree with
                    // the keyboard.
                    try self.enqueue(.{ .window_key = ev });
                } else {
                    {
                        self.mutex.lockUncancelable(self.io);
                        defer self.mutex.unlock(self.io);
                        _ = self.state.setKey(key, pressed);
                    }
                    try self.enqueue(.{ .key = ev });
                }
            },
            .text, .window_text, .paste => {
                const text = if (event == .paste) blk: {
                    const p = try self.parseParams(protocol.PasteParams, params);
                    defer p.deinit();
                    break :blk try self.alloc.dupe(u8, p.value.text);
                } else blk: {
                    const p = try self.parseParams(protocol.TextParams, params);
                    defer p.deinit();
                    break :blk try self.alloc.dupe(u8, p.value.text);
                };
                errdefer self.alloc.free(text);
                const ev: TextEvent = .{ .text = text };
                try self.enqueue(switch (event) {
                    .text => .{ .text = ev },
                    .paste => .{ .paste = ev },
                    else => .{ .window_text = ev },
                });
            },
            .mouse_button => {
                const p = try self.parseParams(protocol.MouseButtonParams, params);
                defer p.deinit();
                const button = core.MouseButton.fromName(p.value.button);
                {
                    self.mutex.lockUncancelable(self.io);
                    defer self.mutex.unlock(self.io);
                    self.pointer.cursor_px = .{ .x = p.value.px.x, .y = p.value.px.y };
                    self.pointer.cursor_cell = .{ .row = p.value.cell.row, .col = p.value.cell.col };
                    _ = self.state.setMouseButton(button, p.value.pressed);
                }
                try self.enqueue(.{ .mouse_button = .{
                    .button = button,
                    .pressed = p.value.pressed,
                    .px = p.value.px,
                    .cell = p.value.cell,
                    .view_offset = p.value.view_offset,
                    .mods = p.value.mods,
                    .clicks = p.value.clicks,
                } });
            },
            .mouse_move => {
                const p = try self.parseParams(protocol.MouseMoveParams, params);
                defer p.deinit();
                {
                    self.mutex.lockUncancelable(self.io);
                    defer self.mutex.unlock(self.io);
                    self.pointer.cursor_px = .{ .x = p.value.px.x, .y = p.value.px.y };
                    self.pointer.cursor_cell = .{ .row = p.value.cell.row, .col = p.value.cell.col };
                }
                try self.enqueue(.{ .mouse_move = .{ .px = p.value.px, .cell = p.value.cell, .mods = p.value.mods } });
            },
            .terminal_reply => {
                const p = try self.parseParams(protocol.TerminalReplyParams, params);
                defer p.deinit();
                const owned = try self.alloc.dupe(u8, p.value.bytes);
                errdefer self.alloc.free(owned);
                try self.enqueue(.{ .terminal_reply = owned });
            },
            .scroll => {
                const p = try self.parseParams(protocol.ScrollParams, params);
                defer p.deinit();
                try self.enqueue(.{ .scroll = .{ .layer = p.value.layer, .offset = p.value.offset, .max = p.value.max } });
            },
            .scroll_offset => {
                const p = try self.parseParams(protocol.ScrollOffsetParams, params);
                defer p.deinit();
                try self.enqueue(.{ .scroll_offset = .{
                    .layer = p.value.layer,
                    .row = p.value.row,
                    .col = p.value.col,
                    .max_row = p.value.max_row,
                    .max_col = p.value.max_col,
                } });
            },
            .layout => {
                const p = try self.parseParams(protocol.LayoutParams, params);
                defer p.deinit();
                // The parsed slice lives in `p`'s arena, so it's copied out
                // before that's freed -- the event outlives this frame.
                const owned = try self.alloc.alloc(LayoutBounds, p.value.layers.len);
                errdefer self.alloc.free(owned);
                for (p.value.layers, 0..) |b, i| {
                    owned[i] = .{ .layer = b.layer, .row = b.row, .col = b.col, .cols = b.cols, .rows = b.rows };
                }
                try self.enqueue(.{ .layout = .{ .layers = owned } });
            },
            .layer_resize => {
                const p = try self.parseParams(protocol.LayerResizeParams, params);
                defer p.deinit();
                try self.enqueue(.{ .layer_resize = .{ .context = p.value.context, .layer = p.value.layer, .rows = p.value.rows, .cols = p.value.cols } });
            },
            .pane_layout => {
                const p = try self.parseParams(protocol.PaneLayoutParams, params);
                defer p.deinit();
                const owned = try self.alloc.alloc(PaneBounds, p.value.panes.len);
                errdefer self.alloc.free(owned);
                for (p.value.panes, 0..) |b, i| {
                    owned[i] = .{ .pane = b.pane, .tree = b.tree, .row = b.row, .col = b.col, .cols = b.cols, .rows = b.rows };
                }
                try self.enqueue(.{ .pane_layout = .{ .panes = owned } });
            },
            .split_context_request => {
                const p = try self.parseParams(protocol.SplitContextRequestParams, params);
                defer p.deinit();
                // An axis this build doesn't know is a newer host's; skip it.
                const axis = std.meta.stringToEnum(core.SplitAxis, p.value.axis) orelse return;
                try self.enqueue(.{ .split_context_request = .{ .pane = p.value.pane, .context = p.value.context, .axis = axis } });
            },
            .move_context_request => {
                const p = try self.parseParams(protocol.MoveContextRequestParams, params);
                defer p.deinit();
                try self.enqueue(.{ .move_context_request = .{ .pane = p.value.pane, .context = p.value.context } });
            },
            .close_tree_request => {
                const p = try self.parseParams(protocol.CloseTreeRequestParams, params);
                defer p.deinit();
                try self.enqueue(.{ .close_tree_request = .{ .tree = p.value.tree, .merge = p.value.merge } });
            },
            .pane_exit => {
                const p = try self.parseParams(protocol.PaneExitParams, params);
                defer p.deinit();
                try self.enqueue(.{ .pane_exit = .{ .pane = p.value.pane, .status = p.value.status } });
            },
            .pane_focus => {
                const p = try self.parseParams(protocol.PaneFocusParams, params);
                defer p.deinit();
                try self.enqueue(.{ .pane_focus = .{ .pane = p.value.pane } });
            },
            .remote_exit => {
                const p = try self.parseParams(protocol.RemoteExitParams, params);
                defer p.deinit();
                try self.enqueue(.{ .remote_exit = .{
                    .session = p.value.session,
                    .status = p.value.status,
                    .started = p.value.started,
                    .refused = p.value.refused,
                } });
            },
            .resize => {
                const p = try self.parseParams(protocol.ResizeParams, params);
                defer p.deinit();
                try self.enqueue(.{ .resize = .{
                    .cols = p.value.cols,
                    .rows = p.value.rows,
                    .cell = .{ .w = p.value.cell_w, .h = p.value.cell_h },
                } });
            },
            .shutdown => {
                const p = try self.parseParams(protocol.ShutdownParams, params);
                defer p.deinit();
                try self.enqueue(.{ .shutdown = .{ .grace_ms = p.value.grace_ms } });
            },
            .focus => {
                const p = try self.parseParams(protocol.FocusParams, params);
                defer p.deinit();
                try self.enqueue(.{ .focus = .{ .focused = p.value.focused } });
            },
            .context => {
                const p = try self.parseParams(protocol.ContextParams, params);
                defer p.deinit();
                try self.enqueue(.{ .context = .{ .context = p.value.context, .cols = p.value.cols, .rows = p.value.rows } });
            },
            .copy_request => try self.enqueue(.copy_request),
            .theme => try self.enqueue(.theme),
            // Not surfaced as an `Event`: no client acts on another
            // connection's selection, and one that wants the current state
            // asks for it.
            .selection => {},
        }
    }

    fn parseParams(self: *InputListener, comptime T: type, params: codec.Params) !std.json.Parsed(T) {
        return codec.parseParams(T, self.alloc, params);
    }
};
