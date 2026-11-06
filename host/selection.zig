// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: MPL-2.0

const std = @import("std");
const glyphwire = @import("glyphwire");
const host_eng = @import("host_eng");

const app_mod = @import("app.zig");
const clipboard_files = @import("clipboard_files.zig");
const geometry = @import("geometry.zig");
const scroll_mod = @import("scroll.zig");

const App = app_mod.App;
const Engine = app_mod.Engine;

/// A translucent tint drawn over the selected cells in the `color_bg`
/// render pass, so text painted afterward stays readable on top of it.
pub const selection_highlight_color = host_eng.Color.from(80, 130, 220, 90);

/// Text selection (keyboard mode + mouse drag) and the OS-clipboard
/// bridge. Mirrors the selection's two ends here so a move can be computed
/// without a `get_selection` round trip against the in-process `Context`.
pub const Selection = struct {
    app: *App,

    /// Last `session.clipboard_serial` this host pushed to the OS clipboard.
    /// `syncClipboardToOs` compares it each frame so a `set_clipboard`
    /// from a client (or the host's own selection copy) reaches the OS
    /// without diffing bytes every frame.
    clipboard_serial_pushed: u64 = 0,

    /// Keyboard selection mode (toggled by Ctrl+Shift+Space). While set,
    /// the host swallows the arrows / Home / End / Escape / Enter keys
    /// and uses them to move the selection's active end instead of
    /// forwarding them to glyphwire-shell. See `handleKeys`.
    mode: bool = false,
    /// The selection's fixed and moving ends while the host drives it
    /// (keyboard mode or a mouse drag), mirrored here so a move can be
    /// computed without a `get_selection` round trip. In
    /// `glyphwire.SelectionPoint` coordinates.
    anchor: glyphwire.SelectionPoint = .{ .above = 0, .col = 0 },
    active: glyphwire.SelectionPoint = .{ .above = 0, .col = 0 },

    /// Mouse drag-selection state. `mouse_selecting` is set on a
    /// non-scrollbar left press; `mouse_moved` flips true once the
    /// pointer leaves the anchor cell, which is when a real selection is
    /// created -- a press+release with no move stays a plain click and is
    /// forwarded to glyphwire-shell. `mouse_anchor` is where the press
    /// landed, `mouse_last_cell` the cell the pointer was last seen in.
    mouse_selecting: bool = false,
    mouse_moved: bool = false,
    mouse_anchor: glyphwire.SelectionPoint = .{ .above = 0, .col = 0 },
    mouse_last_cell: glyphwire.CellPos = .{},
    /// Set while a drag began as a double-click (`.word`) or triple-click
    /// (`.line`): the selection is made at press time and every later
    /// move grows it a whole unit at a time. `unit_anchor` is the word or
    /// line the press landed on, which always stays selected.
    mouse_unit: ?glyphwire.SelectUnit = null,
    /// Set while a Shift-drag selects on a `mouse_report` layer. Its plain
    /// click is then not forwarded either: the program asked for the
    /// mouse, and a Shift+click that reached it anyway would be a click
    /// the user meant for the host.
    over_report: bool = false,
    unit_anchor: glyphwire.UnitSpan = .{ .start = .{ .above = 0, .col = 0 }, .end = .{ .above = 0, .col = 0 } },

    /// Which layer of the visible context the current selection lives on
    /// -- null is the root layer, which is what keyboard mode and a drag
    /// over bare scrollback both use. A drag that starts inside a
    /// `create_layer` layer's viewport selects *that* layer's text
    /// instead, so a popup, a sidebar or a reader's text panel is
    /// selectable without the client having to run its own drag loop.
    /// Resolved once at press time and held for the whole drag: a layer
    /// that moves or resizes mid-drag would otherwise switch the
    /// selection to a different grid halfway through.
    layer: ?glyphwire.LayerHandle = null,

    /// Whether `input.KeyInput.reportKeyEvents` should hold this key back
    /// from the wire because `handleKeys` owns it this frame: Ctrl+Shift+
    /// C/V/Space always, and the motion/commit keys while keyboard
    /// selection mode is active.
    pub fn swallows(self: *const Selection, key: app_mod.Key, kb: anytype) bool {
        const cs = kb.ctrl() and kb.shift();
        switch (key) {
            .c, .v, .space => if (cs) return true,
            else => {},
        }
        if (self.mode) switch (key) {
            .left, .right, .up, .down, .home, .end, .escape, .enter, .kp_enter => return true,
            else => {},
        };
        return false;
    }

    /// Root layer's current scrollback view offset -- a short locked read,
    /// used to convert a screen row to a scroll-stable `SelectionPoint`.
    fn rootViewScroll(self: *Selection) usize {
        const server = self.app.server;
        const session_lock = server.lockSession();
        defer session_lock.unlock();
        return shownViewScroll(&server.ctx.root);
    }

    /// The scrollback offset the root layer is actually *drawn* at: zero
    /// while a full-screen program owns it, whatever `view_scroll` holds,
    /// the same rule `render` applies (`scroll.rootOwned`). A selection
    /// point built from the raw `view_scroll` there named rows the
    /// renderer never shows, so once anything had nudged it (a drag's
    /// edge auto-scroll in vim) no selection in that pane was visible.
    fn shownViewScroll(root: *const glyphwire.Layer) usize {
        return if (scroll_mod.rootOwned(root)) 0 else root.view_scroll;
    }

    /// Where a pixel falls on the focused pane's root grid, for a drag
    /// over bare root.
    const RootCell = struct {
        /// In the pane's own frame, clamped into it.
        cell: glyphwire.CellPos,
        rows: usize,
        /// `shownViewScroll`'s.
        view_scroll: usize,
        /// A full-screen program owns the grid (`scroll.rootOwned`):
        /// there is no scrollback view to drag into sight.
        owned: bool,
    };

    /// `RootCell` for the pixel `(px, py)`, or null when no pane has
    /// focus.
    ///
    /// In the pane's frame, not the window's: the root grid of a pane's
    /// context numbers its rows and columns from the pane's top-left
    /// corner. Using the window cell (as this once did) put a drag in
    /// any gmux pane but the top-left one rows and columns away from the
    /// pointer, so the tint and the copied text were someone else's;
    /// only a zoomed pane, sitting at the window origin, came out right.
    /// Clamped so a drag that wanders over a divider or a neighbour pins
    /// to this pane's edge cell rather than leaving its grid.
    fn rootCellAt(self: *Selection, px: f32, py: f32) ?RootCell {
        const server = self.app.server;
        const cell = server.focusedCellClamped(geometry.cellFromPixel(px, py)) orelse return null;
        const session_lock = server.lockSession();
        defer session_lock.unlock();
        const root = &server.ctx.root;
        return .{ .cell = cell, .rows = root.height, .view_scroll = shownViewScroll(root), .owned = scroll_mod.rootOwned(root) };
    }

    /// A `create_layer` layer's placement and scroll position, snapshotted
    /// under the lock so the pixel maths below runs without holding it.
    const LayerHit = struct {
        handle: glyphwire.LayerHandle,
        rect: geometry.RectPx,
        /// The layer's viewport offset into its own content grid: a
        /// selection point is a *content* coordinate, so this goes back in
        /// on the way from a screen pixel to a point.
        scroll_off: glyphwire.CellPos,
        view_cols: usize,
        view_rows: usize,
    };

    /// The topmost visible `create_layer` layer of the visible context
    /// whose viewport contains `(px, py)`, or null for a point over bare
    /// root. Backwards through `layer_order` because later entries
    /// composite on top, the same walk `panes.scrollablePaneAt` does.
    ///
    /// A zero-sized or scrollbar-only layer is still a hit: unlike the
    /// wheel, which should fall through a layer with nothing to scroll,
    /// a drag over a layer's text is unambiguously about *that* text.
    fn layerAt(self: *Selection, px: f32, py: f32) ?LayerHit {
        const server = self.app.server;
        const session_lock = server.lockSession();
        defer session_lock.unlock();

        const ctx = server.ctx;
        const origin = geometry.contextOrigin(ctx);
        var i = ctx.layer_order.items.len;
        while (i > 0) {
            i -= 1;
            const handle = ctx.layer_order.items[i];
            const layer = ctx.layers.getPtr(handle) orelse continue;
            if (!layer.visible) continue;
            const cols = layer.viewportCols();
            const rows = layer.viewportRows();
            const rect = geometry.layerRectIn(origin, layer.pos, cols, rows);
            if (!rect.contains(px, py)) continue;
            return .{
                .handle = handle,
                .rect = rect,
                .scroll_off = layer.scroll_off,
                .view_cols = cols,
                .view_rows = rows,
            };
        }
        return null;
    }

    /// The `SelectionPoint` for the pixel `(px, py)` on whichever layer
    /// the current drag owns (`self.layer`).
    ///
    /// For root that is the scrollback-anchored form (`above =
    /// view_scroll - row`, see `glyphwire.SelectionPoint`), with the row
    /// counted in the focused pane (`rootCellAt`). A
    /// `create_layer` layer has no scrollback ring, so its `above` is
    /// simply the negated *content* row -- the viewport row plus the
    /// layer's own `scroll_off`, which is exactly the coordinate the
    /// renderer's selection-tint pass asks `LayerSelection.colRange` for.
    fn pointAtPixel(self: *Selection, px: f32, py: f32) glyphwire.SelectionPoint {
        const handle = self.layer orelse {
            const rc = self.rootCellAt(px, py) orelse return self.active;
            return .{ .above = @as(i64, @intCast(rc.view_scroll)) - @as(i64, @intCast(rc.cell.row)), .col = rc.cell.col };
        };
        const hit = self.layerFor(handle) orelse return self.active;
        return pointInLayer(hit, px, py);
    }

    /// `layerAt`, but for a handle already chosen -- re-read each call
    /// rather than cached with the drag for the same reason
    /// `Scroll.paneBarsFor` re-reads its track: the layer can move, resize
    /// or scroll mid-drag, and stale geometry would land the active end on
    /// the wrong cell.
    fn layerFor(self: *Selection, handle: glyphwire.LayerHandle) ?LayerHit {
        const server = self.app.server;
        const session_lock = server.lockSession();
        defer session_lock.unlock();

        const ctx = server.ctx;
        const layer = ctx.layers.getPtr(handle) orelse return null;
        const cols = layer.viewportCols();
        const rows = layer.viewportRows();
        return .{
            .handle = handle,
            .rect = geometry.layerRectIn(geometry.contextOrigin(ctx), layer.pos, cols, rows),
            .scroll_off = layer.scroll_off,
            .view_cols = cols,
            .view_rows = rows,
        };
    }

    /// A word/line drag: widens `active` (the pointer's raw point) to the
    /// whole unit under it, and keeps the unit the press landed on
    /// selected by pinning `anchor` to its far end -- its end when the
    /// pointer is past it, its start when the pointer has gone back
    /// before it.
    fn growByUnit(self: *Selection, unit: glyphwire.SelectUnit) void {
        const p = self.active;
        const span = self.app.server.selectionUnitAt(self.layer, p, unit) orelse return;
        const a = self.unit_anchor;
        const before = p.above > a.start.above or (p.above == a.start.above and p.col < a.start.col);
        if (before) {
            self.anchor = a.end;
            self.active = span.start;
        } else {
            self.anchor = a.start;
            self.active = span.end;
        }
    }

    /// Pixel -> content-cell point within one layer, clamped to its
    /// viewport so a pointer dragged off the edge pins to the last cell
    /// rather than selecting cells that aren't on screen.
    fn pointInLayer(hit: LayerHit, px: f32, py: f32) glyphwire.SelectionPoint {
        const cw: f32 = @floatFromInt(geometry.cell_w);
        const ch: f32 = @floatFromInt(geometry.cell_h);
        const col_f = (px - hit.rect.x) / cw;
        const row_f = (py - hit.rect.y) / ch;
        const max_col: f32 = @floatFromInt(hit.view_cols -| 1);
        const max_row: f32 = @floatFromInt(hit.view_rows -| 1);
        const col: usize = @intFromFloat(std.math.clamp(col_f, 0, max_col));
        const row: usize = @intFromFloat(std.math.clamp(row_f, 0, max_row));
        const content_row = hit.scroll_off.row + row;
        return .{ .above = -@as(i64, @intCast(content_row)), .col = hit.scroll_off.col + col };
    }

    /// Ctrl+Shift+C / +V / +Space, plus the keyboard-selection-mode
    /// motion keys. Runs before `input.KeyInput.reportKeyEvents` (which
    /// swallows the same keys).
    pub fn handleKeys(self: *Selection, eng: *Engine) void {
        const kb = &eng.inputs.keyboard;
        const cs = kb.ctrl() and kb.shift();

        if (cs and kb.pressed(.c)) {
            self.copyShortcut();
            return;
        }
        if (cs and kb.pressed(.v)) {
            self.pasteShortcut();
            return;
        }
        if (cs and kb.pressed(.space)) {
            self.toggleMode();
            return;
        }
        if (!self.mode) return;

        if (kb.pressed(.escape)) {
            self.endMode(true);
            return;
        }
        if (kb.pressed(.enter) or kb.pressed(.kp_enter)) {
            self.copyShortcut();
            return;
        }

        // Home / End jump to the line edge -- edge-triggered, no repeat
        // (holding them past the edge does nothing anyway).
        if (kb.pressed(.home)) {
            self.moveActive(0, 0, -1);
            return;
        }
        if (kb.pressed(.end)) {
            self.moveActive(0, 0, 1);
            return;
        }

        // Arrows extend on the initial press and then repeat while held,
        // off the engine's own hold timers -- so selection motion runs at
        // whatever cadence the focused program set, same as every other
        // repeating key.
        self.selectArrowRepeat(eng, .left, -1, 0);
        self.selectArrowRepeat(eng, .right, 1, 0);
        self.selectArrowRepeat(eng, .up, 0, -1);
        self.selectArrowRepeat(eng, .down, 0, 1);
    }

    /// One selection-mode arrow: move the active end on the press edge
    /// and on each typematic repeat (`Keyboard.repeated`), driving the
    /// selection instead of the root cursor / a shell key broadcast the
    /// way `input.KeyInput.handleRepeatKeys` does.
    fn selectArrowRepeat(
        self: *Selection,
        eng: *Engine,
        key: app_mod.Key,
        dcol: i64,
        drow: i64,
    ) void {
        const kb = &eng.inputs.keyboard;
        if (kb.pressed(key) or kb.repeated(key)) self.moveActive(dcol, drow, 0);
    }

    /// Enters keyboard selection mode with a zero-width selection at the
    /// root cursor, or leaves it (clearing the selection) if already on.
    fn toggleMode(self: *Selection) void {
        if (self.mode) {
            self.endMode(true);
            return;
        }
        const server = self.app.server;
        var vs: usize = undefined;
        var crow: usize = undefined;
        var ccol: usize = undefined;
        {
            const session_lock = server.lockSession();
            defer session_lock.unlock();
            const root = &server.ctx.root;
            vs = shownViewScroll(root);
            crow = root.cursor.row;
            ccol = root.cursor.col;
        }
        const p: glyphwire.SelectionPoint = .{
            .above = @as(i64, @intCast(vs)) - @as(i64, @intCast(crow)),
            .col = ccol,
        };
        self.anchor = p;
        self.active = p;
        self.mode = true;
        // Keyboard mode starts at the root cursor and walks the root
        // grid, so it is always a root-layer selection -- a drag is the
        // only gesture that can land on a `create_layer` layer.
        self.layer = null;
        server.clearOtherSelections(self.app.alloc, null) catch |err| {
            std.log.err("glyphwire-host: clearOtherSelections (enter select mode) failed: {t}", .{err});
        };
        server.setSelection(self.app.alloc, null, p, p) catch |err| {
            std.log.err("glyphwire-host: setSelection (enter select mode) failed: {t}", .{err});
        };
    }

    fn endMode(self: *Selection, clear: bool) void {
        self.mode = false;
        if (clear) self.app.server.clearSelection(self.app.alloc, self.layer) catch |err| {
            std.log.err("glyphwire-host: clearSelection failed: {t}", .{err});
        };
    }

    /// Moves the selection's active end by `drow`/`dcol` cells (or to the
    /// line's start/end when `to_edge` is -1/+1), scrolling the view when
    /// the end walks past the top or bottom of the viewport.
    ///
    /// Root-layer only -- it is reached from keyboard mode, which
    /// `toggleMode` pins to root.
    fn moveActive(self: *Selection, dcol: i64, drow: i64, to_edge: i8) void {
        const server = self.app.server;
        var width: usize = undefined;
        var height: usize = undefined;
        var hist: usize = undefined;
        var vs: usize = undefined;
        {
            const session_lock = server.lockSession();
            defer session_lock.unlock();
            const root = &server.ctx.root;
            width = root.width;
            height = root.height;
            // No scrollback to walk into while a program owns the screen.
            hist = if (scroll_mod.rootOwned(root)) 0 else root.history_len;
            vs = shownViewScroll(root);
        }
        if (width == 0 or height == 0) return;

        // Current active end -> screen row, moved by drow, then re-clamped
        // into the viewport by scrolling.
        var srow: i64 = @as(i64, @intCast(vs)) - self.active.above + drow;
        var new_vs: i64 = @intCast(vs);
        if (srow < 0) {
            new_vs += -srow;
            srow = 0;
        } else if (srow >= @as(i64, @intCast(height))) {
            new_vs -= srow - @as(i64, @intCast(height)) + 1;
            srow = @as(i64, @intCast(height)) - 1;
        }
        new_vs = std.math.clamp(new_vs, 0, @as(i64, @intCast(hist)));

        var col: i64 = @intCast(self.active.col);
        if (to_edge < 0) {
            col = 0;
        } else if (to_edge > 0) {
            col = @as(i64, @intCast(width)) - 1;
        } else {
            col = std.math.clamp(col + dcol, 0, @as(i64, @intCast(width)) - 1);
        }

        self.active = .{ .above = new_vs - srow, .col = @intCast(col) };
        if (new_vs != @as(i64, @intCast(vs))) {
            server.reportScroll(self.app.alloc, @intCast(new_vs), null) catch {};
        }
        server.setSelection(self.app.alloc, null, self.anchor, self.active) catch |err| {
            std.log.err("glyphwire-host: setSelection (move) failed: {t}", .{err});
        };
    }

    /// Ctrl+Shift+C / select-mode Enter: copy the selection to the OS
    /// clipboard, or -- with nothing (or a zero-width selection) --
    /// broadcast `copy_request` so glyphwire-shell answers with its
    /// prompt.
    fn copyShortcut(self: *Selection) void {
        const server = self.app.server;
        // Not `self.layer`: a *client* can set a selection on one of its
        // own layers too (`set_selection` takes a handle), and the copy
        // shortcut has to find that one as well -- a reader that drives
        // its own drag over a text panel would otherwise copy nothing.
        // Nor only the visible context: a selection made in one gmux pane
        // is still on screen after the keyboard moves focus to another.
        const maybe_text = server.anySelectionText(self.app.alloc) catch |err| {
            std.log.err("glyphwire-host: anySelectionText failed: {t}", .{err});
            return;
        };
        if (maybe_text) |text| {
            defer self.app.alloc.free(text);
            self.mode = false;
            self.layer = null;
            server.clearAllSelections(self.app.alloc) catch |err| {
                std.log.err("glyphwire-host: clearAllSelections (copy) failed: {t}", .{err});
            };
            if (text.len > 0) {
                server.setClipboard(text) catch |err| {
                    std.log.err("glyphwire-host: setClipboard (copy) failed: {t}", .{err});
                };
                return;
            }
            // A zero-width selection: fall through to the prompt copy.
        }
        server.requestCopy(self.app.alloc) catch |err| {
            std.log.err("glyphwire-host: requestCopy failed: {t}", .{err});
        };
    }

    /// Ctrl+Shift+V: read the OS clipboard (main thread) and broadcast it
    /// as a `paste` notification. Also refreshes `session.clipboard` so a
    /// later `get_clipboard` sees it.
    fn pasteShortcut(self: *Selection) void {
        const server = self.app.server;
        const s = self.app.window.getClipboardString() orelse return;
        if (s.len == 0) return;
        // `s` is engine-owned and only valid until the next clipboard
        // call; both calls below copy it right away.
        server.setClipboard(s) catch |err| {
            std.log.err("glyphwire-host: setClipboard (paste) failed: {t}", .{err});
            return;
        };
        // The bytes already match the OS clipboard -- don't push them
        // straight back out in `syncClipboardToOs`.
        self.clipboard_serial_pushed = server.clipboardSerial();
        server.broadcastPaste(self.app.alloc, s) catch |err| {
            std.log.err("glyphwire-host: broadcastPaste failed: {t}", .{err});
        };
    }

    /// Pushes `session.clipboard` to the OS clipboard when its serial has
    /// moved since the last push -- called once per frame on the main
    /// thread (SDL clipboard writes are main-thread-only). A clipboard
    /// holding files goes out in the file managers' formats as well as
    /// text (`offerFiles`).
    pub fn syncClipboardToOs(self: *Selection) void {
        const server = self.app.server;
        const alloc = self.app.alloc;
        const serial = server.clipboardSerial();
        if (serial == self.clipboard_serial_pushed) return;
        const text = server.clipboardText(alloc) catch return;
        defer alloc.free(text);
        const files = server.clipboardFiles(alloc) catch return;
        defer files.deinit(alloc);
        self.clipboard_serial_pushed = serial;

        if (files.paths.len > 0) {
            self.offerFiles(text, files.paths, files.cut) catch |err| {
                std.log.err("glyphwire-host: clipboard file offer failed: {t}", .{err});
            };
            return;
        }
        const z = std.mem.concatWithSentinel(alloc, u8, &.{text}, 0) catch return;
        defer alloc.free(z);
        self.app.window.setClipboardString(z);
    }

    /// Takes the OS clipboard with `paths` as files: `text/uri-list` and
    /// the GNOME/KDE verb formats (see `clipboard_files`), and `text`
    /// under the plain-text types for anything that only takes text.
    fn offerFiles(self: *Selection, text: []const u8, paths: []const []const u8, cut: bool) !void {
        const alloc = self.app.alloc;
        const uris = try clipboard_files.uriList(alloc, paths);
        defer alloc.free(uris);
        const gnome = try clipboard_files.gnomeCopiedFiles(alloc, paths, cut);
        defer alloc.free(gnome);

        const MimeData = host_eng.input.Window.MimeData;
        var entries: [clipboard_files.text_mimes.len + 3]MimeData = undefined;
        var n: usize = 0;
        entries[n] = .{ .mime = clipboard_files.mime_uri_list, .data = uris };
        n += 1;
        entries[n] = .{ .mime = clipboard_files.mime_gnome, .data = gnome };
        n += 1;
        if (cut) {
            entries[n] = .{ .mime = clipboard_files.mime_kde_cut, .data = "1" };
            n += 1;
        }
        for (clipboard_files.text_mimes) |m| {
            entries[n] = .{ .mime = m, .data = text };
            n += 1;
        }
        self.app.window.setClipboardOffer(entries[0..n]);
    }

    /// Reads the OS clipboard into the session once another program has
    /// taken it (`WindowState.clipboard_changed`), so `get_clipboard`
    /// answers with what is really there: a file manager's copied files
    /// included, which a program pastes with its own key (salacommander's
    /// Ctrl+V) rather than through the host's Ctrl+Shift+V. Main thread,
    /// once per frame, before key events go out, so a paste key pressed
    /// in the same frame already sees the new contents.
    pub fn syncClipboardFromOs(self: *Selection, eng: *Engine) void {
        if (!eng.window_state.clipboard_changed) return;
        eng.window_state.clipboard_changed = false;
        const alloc = self.app.alloc;
        const window = self.app.window;
        const server = self.app.server;

        // SDL's own text read, which knows each backend's text types
        // (X11's UTF8_STRING among them). Borrowed from the window until
        // its next text read, so copied.
        const text: ?[]u8 = if (window.getClipboardString()) |s| alloc.dupe(u8, s) catch null else null;
        defer if (text) |t| alloc.free(t);

        var paths: [][]u8 = &.{};
        defer if (paths.len > 0) clipboard_files.freePaths(alloc, paths);
        var cut = false;
        if (window.getClipboardMime(alloc, clipboard_files.mime_uri_list)) |uris| {
            defer alloc.free(uris);
            paths = clipboard_files.parseUriList(alloc, uris) catch &.{};
            const gnome = window.getClipboardMime(alloc, clipboard_files.mime_gnome);
            defer if (gnome) |g| alloc.free(g);
            const kde = window.getClipboardMime(alloc, clipboard_files.mime_kde_cut);
            defer if (kde) |k| alloc.free(k);
            cut = clipboard_files.isCut(gnome, kde);
        }

        const const_paths: []const []const u8 = @ptrCast(paths);
        // Already what the OS holds: recorded as pushed, so it isn't
        // written straight back out (which would also take the clipboard
        // away from the program that owns it).
        self.clipboard_serial_pushed = server.setClipboardFiles(text orelse "", const_paths, cut) catch |err| {
            std.log.err("glyphwire-host: clipboard read failed: {t}", .{err});
            return;
        };
    }

    /// Mouse drag-selection. Returns true when the left button this frame
    /// belongs to a selection drag, so `input.KeyInput.reportMouseEvents`
    /// drops it (the shell only ever sees a plain click -- press+release
    /// with no move -- which this forwards synthetically). Given second
    /// refusal after the scrollbar (`skip_left`).
    pub fn handleMouseSelection(self: *Selection, eng: *Engine, skip_left: bool) bool {
        if (!eng.inputs.mouse_enabled) return false;
        const server = self.app.server;
        const m = &eng.inputs.mouse;
        const pos = m.pos();
        const fb = eng.window_state.framebuffer_size;
        const on_scrollbar = pos.x >= @as(f32, @floatFromInt(fb.x - geometry.scrollbar_width_px));
        const cell = geometry.cellFromPixel(pos.x, pos.y);

        if (!self.mouse_selecting) {
            if (skip_left or on_scrollbar) return false;
            if (m.pressed(.left)) {
                // Click-to-focus first, so everything below -- which
                // grid, whether the program wants the mouse -- is asked
                // of the pane the press landed in. `reportMouseEvents`
                // does this too, but only after this has run: a drag
                // started in an unfocused pane was resolved against the
                // pane being left, and then written into the new one
                // once focus moved under it.
                _ = server.focusPaneAt(self.app.alloc, cell) catch |err| {
                    std.log.err("glyphwire-host: focusPaneAt (selection) failed: {t}", .{err});
                };
                // Which grid this drag is over, decided once at press
                // time; null falls through to root, exactly as before.
                const handle: ?glyphwire.LayerHandle =
                    if (self.layerAt(pos.x, pos.y)) |hit| hit.handle else null;
                // Bare root outside the focused pane (a gap no pane
                // claimed) has no grid to select on.
                if (handle == null and server.focusedCell(cell) == null) return false;
                // A client that owns the visible context (zoe,
                // salacommander) draws its own panes and is listening for
                // `mouse_button`, so a press into its content goes to the
                // wire rather than starting a host selection that would
                // fight it. The exception is a layer the client opted in
                // with `set_property "mouse_select"` -- salacommander's
                // embedded shell panel, whose content is terminal output
                // the user wants to copy. Chrome (dividers, scrollbars)
                // already got first refusal via `skip_left`. An in-flight
                // drag is never re-checked: the visible context can't
                // change mid-drag without the button coming up first.
                if (!server.mouseSelectAllowed(handle)) return false;
                // A mouse-mode program (vim, htop) on this layer gets the
                // press raw, so its own clicks and drags work -- unless
                // Shift is held, xterm's way of selecting text out of one
                // anyway. See `core.Layer.mouse_report`.
                const report = server.mouseReportOn(handle);
                if (report and !eng.inputs.keyboard.shift()) return false;
                // One selection on screen at a time: whatever another
                // pane or layer had goes now. This layer's own is left
                // for the release (a plain click clears it) or the drag
                // (which replaces it).
                server.clearOtherSelections(self.app.alloc, handle) catch |err| {
                    std.log.err("glyphwire-host: clearOtherSelections failed: {t}", .{err});
                };
                self.over_report = report;
                self.mouse_selecting = true;
                self.mouse_moved = false;
                self.mouse_last_cell = cell;
                self.layer = handle;
                self.mouse_anchor = self.pointAtPixel(pos.x, pos.y);
                self.mouse_unit = switch (self.app.keys.press_clicks[@intFromEnum(app_mod.MouseButton.left)]) {
                    2 => .word,
                    3 => .line,
                    else => null,
                };
                if (self.mouse_unit) |unit| {
                    // A double/triple-click selects on the press, not
                    // the release, and counts as a drag already: the
                    // release must neither forward a click to the shell
                    // nor clear what was just selected.
                    const p = self.mouse_anchor;
                    self.unit_anchor = server.selectionUnitAt(handle, p, unit) orelse .{ .start = p, .end = p };
                    self.mouse_moved = true;
                    self.mode = false;
                    self.anchor = self.unit_anchor.start;
                    self.active = self.unit_anchor.end;
                    server.setSelection(self.app.alloc, self.layer, self.anchor, self.active) catch |err| {
                        std.log.err("glyphwire-host: setSelection (multi-click) failed: {t}", .{err});
                    };
                }
                return true;
            }
            return false;
        }

        if (m.down(.left)) {
            // Slow auto-scroll while the pointer rests at the top/bottom
            // edge -- this moves content under a stationary pointer, so it
            // also forces a selection update below.
            var edge_scrolled = false;
            // Root only: this drags the *scrollback ring* into view, which
            // a `create_layer` layer doesn't have. A drag off the edge of
            // a popup just pins to its last cell (`pointInLayer` clamps).
            //
            // The edges are the focused pane's top and bottom rows, not
            // the window's: in a split, the window's edge rows can belong
            // to another pane entirely, or be out of a drag's reach. The
            // pointer being past an edge (over a pane above or below)
            // clamps onto it, so that scrolls too.
            //
            // Not while a full-screen program owns the pane: it has no
            // scrollback view, and bumping `view_scroll` there anyway
            // only threw every later selection off the rows on screen.
            if (self.layer == null) if (self.rootCellAt(pos.x, pos.y)) |rc| if (!rc.owned) {
                if (rc.cell.row == 0) {
                    server.reportScroll(self.app.alloc, null, 1) catch {};
                    edge_scrolled = true;
                } else if (rc.cell.row + 1 >= rc.rows) {
                    server.reportScroll(self.app.alloc, null, -1) catch {};
                    edge_scrolled = true;
                }
            };

            const moved_cell = cell.row != self.mouse_last_cell.row or cell.col != self.mouse_last_cell.col;
            if (moved_cell or (self.mouse_moved and edge_scrolled)) {
                self.mouse_last_cell = cell;
                if (!self.mouse_moved) {
                    self.mouse_moved = true;
                    // A drag supersedes any keyboard selection mode.
                    self.mode = false;
                    self.anchor = self.mouse_anchor;
                }
                self.active = self.pointAtPixel(pos.x, pos.y);
                if (self.mouse_unit) |unit| self.growByUnit(unit);
                server.setSelection(self.app.alloc, self.layer, self.anchor, self.active) catch |err| {
                    std.log.err("glyphwire-host: setSelection (drag) failed: {t}", .{err});
                };
            }
            return true;
        }

        // Button released.
        self.mouse_selecting = false;
        self.mouse_unit = null;
        if (!self.mouse_moved) {
            // A plain click: hand the shell the press+release it activates
            // on, and clear any leftover selection (standard behaviour).
            // Not for a Shift+click over a mouse-mode program (see
            // `over_report`).
            //
            // In the *focused pane's* frame, not the window's: `cell` here
            // came straight off `cellFromPixel`, and a client seated in a
            // pane (a `gmux` split, a `gwssh` session) numbers its rows
            // and columns from its own top-left corner. Reporting the
            // window cell put the synthesized click rows and columns away
            // from where the user actually clicked -- and, past the pane's
            // far edge, outside the client's grid entirely, where it was
            // simply dropped. Sent as a matched pair, so `Session.input`
            // stays balanced without `input.KeyInput.mouse_down`.
            const vo = self.rootViewScroll();
            if (!self.over_report) {
                if (server.focusedCell(cell)) |pane_cell| {
                    server.reportMouseButton(self.app.alloc, .left, true, .{ .x = pos.x, .y = pos.y }, pane_cell, vo, 1) catch {};
                    server.reportMouseButton(self.app.alloc, .left, false, .{ .x = pos.x, .y = pos.y }, pane_cell, vo, 1) catch {};
                }
            }
            // Whatever was selected, wherever it was: a plain click
            // clears it, which for a click on a different layer than the
            // last selection means clearing that one, not this one.
            server.clearSelection(self.app.alloc, server.selectedLayer()) catch {};
            self.layer = null;
            self.mode = false;
        }
        return true;
    }
};
