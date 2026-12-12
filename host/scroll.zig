// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: MPL-2.0

const std = @import("std");
const glyphwire = @import("glyphwire");

const app_mod = @import("app.zig");
const geometry = @import("geometry.zig");
const config = @import("config.zig");
const panes_mod = @import("panes.zig");

const App = app_mod.App;
const Engine = app_mod.Engine;

/// True while a full-screen program owns the root layer's display --
/// it's on the alternate screen, has set a DECSTBM scroll region, or
/// has set DECCKM application cursor keys (`less -X` / `bat` / git's
/// pager, and `vim` / `htop` / `nano` / `fzf`, all set DECCKM;
/// `ls` / `cat` / `grep` don't). In that state the host's scrollback
/// view is meaningless: scrolling it drags the program's own fixed
/// rows (a status line) out of place and reveals stale scrollback
/// underneath. The wheel is redirected to the program instead (see
/// `Scroll.handleScroll`), the scrollbar goes inert, and `render` pins the
/// view to the live tail.
///
/// This is the `Scroll.screenOwnedByProgram` predicate on an
/// already-locked root layer -- for `render.zig`, which holds `ctx_mutex`
/// itself (the mutex isn't reentrant).
pub fn rootOwned(root: *const glyphwire.Layer) bool {
    return root.vt.on_alt or root.regionActive() or root.vt.app_cursor_keys;
}

/// Whether a context's root layer gets its own `scrollbars` bar, drawn
/// inside the context's rect like any layer's. Only when the window's
/// bar isn't showing that root already: under a pane tree (`pane_tree`),
/// where there is no window bar, or in a context with
/// `Context.window_scrollbar` off. So the two never double up. Not while
/// a full-screen program owns the screen (`rootOwned`), where the
/// scrollback has nothing to say. The flags themselves are the client's
/// to set: gw-shell turns the vertical one on for its surface.
pub fn rootBarShown(ctx: *const glyphwire.Context, pane_tree: bool) bool {
    return (pane_tree or !ctx.window_scrollbar) and !rootOwned(&ctx.root);
}

/// Mouse-wheel and scrollbar interaction against the root layer's
/// scrollback view. Holds only the drag state the scrollbar thumb needs;
/// the drawing lives in `render.zig`.
pub const Scroll = struct {
    app: *App,

    /// True while the left button is held on the scrollbar thumb after
    /// grabbing it -- see `handleScrollbar`. `scrollbar_grab_dy` is the
    /// pixel offset between the pointer and the thumb's top edge at grab
    /// time, so the thumb tracks the pointer without jumping.
    scrollbar_drag: bool = false,
    scrollbar_grab_dy: f32 = 0,

    /// One wheel tick's distance, plain and with Alt (`host.conf.lua`'s
    /// `wheel_lines` / `alt_wheel_lines`).
    wheel: config.WheelConfig = .{},

    /// The pane scrollbar thumb currently being dragged, if any -- the
    /// per-layer counterpart of `scrollbar_drag`. `grab` is the pixel
    /// offset between the pointer and the thumb's leading edge at grab
    /// time, on the bar's own axis, so the thumb tracks the pointer
    /// without jumping.
    pane_drag: ?PaneDrag = null,

    pub const PaneDrag = struct {
        /// Layer handles are per-context, so a drag has to remember which
        /// context's layer it grabbed.
        context: glyphwire.ContextHandle,
        layer: glyphwire.LayerHandle,
        vertical: bool,
        grab: f32,
    };

    /// One pane's bar geometry, resolved under `ctx_mutex` so the
    /// interaction code below can work from a snapshot instead of holding
    /// the lock across a whole drag.
    const PaneBars = struct {
        context: glyphwire.ContextHandle,
        layer: glyphwire.LayerHandle,
        state: glyphwire.ScrollbarState,
        bars: geometry.PaneScrollbars,
        /// Which scroll model the bar drives: a viewport over a larger
        /// content grid, or -- for a terminal-style layer whose bar shows
        /// its scrollback (`Layer.scrollbarState`) -- the ring. Same
        /// split the wheel already makes in `handleScroll`.
        scrolls_viewport: bool,
    };

    /// The pane whose scrollbar (either axis) contains `(px, py)`.
    /// Topmost first, same reason as `panes.scrollablePaneAt`.
    fn paneBarAt(self: *Scroll, px: f32, py: f32) ?PaneBars {
        const server = self.app.server;
        const session_lock = server.lockSession();
        defer session_lock.unlock();

        // Only the pane under the pointer can own a bar there, so resolve
        // the pane first instead of searching every context's layers.
        const cell = geometry.cellFromPixel(px, py);
        const hit = server.paneAtCell(cell.row, cell.col) orelse return null;
        const origin = geometry.contextOrigin(hit.ctx);

        var i = hit.ctx.layer_order.items.len;
        while (i > 0) {
            i -= 1;
            const handle = hit.ctx.layer_order.items[i];
            const layer = hit.ctx.layers.getPtr(handle) orelse continue;
            if (!layer.visible) continue;
            const state = layer.scrollbarState();
            if (!state.vertical and !state.horizontal) continue;

            const rect = geometry.layerRectIn(origin, layer.pos, layer.viewportCols(), layer.viewportRows());
            const bars = geometry.paneScrollbars(
                rect,
                state,
                layer.viewportCols(),
                layer.viewportRows(),
            );
            const scrolls_viewport = layer.scrollsAnywhere();
            if (bars.vertical) |v| {
                if (v.track.contains(px, py)) return .{ .context = hit.context, .layer = handle, .state = state, .bars = bars, .scrolls_viewport = scrolls_viewport };
            }
            if (bars.horizontal) |h| {
                if (h.track.contains(px, py)) return .{ .context = hit.context, .layer = handle, .state = state, .bars = bars, .scrolls_viewport = scrolls_viewport };
            }
        }
        // Under every layer: the root's own bar (see `rootBarShown`).
        if (rootBarShown(hit.ctx, server.session.hasPaneLayout(self.app.view.tree))) {
            const root = &hit.ctx.root;
            const state = root.scrollbarState();
            if (!state.vertical and !state.horizontal) return null;
            const rect = geometry.layerRectIn(origin, root.pos, root.viewportCols(), root.viewportRows());
            const bars = geometry.paneScrollbars(rect, state, root.viewportCols(), root.viewportRows());
            const in_bar = if (bars.vertical) |v| v.track.contains(px, py) else false;
            if (in_bar) return .{
                .context = hit.context,
                .layer = glyphwire.root_layer_handle,
                .state = state,
                .bars = bars,
                .scrolls_viewport = root.scrollsAnywhere(),
            };
        }
        return null;
    }

    /// The bar geometry for a pane currently being dragged. Re-read each
    /// frame rather than cached with the drag: the pane can be resized
    /// (or the font zoomed) mid-drag, and a stale track would send the
    /// thumb somewhere the content isn't.
    fn paneBarsFor(self: *Scroll, context: glyphwire.ContextHandle, handle: glyphwire.LayerHandle) ?PaneBars {
        const server = self.app.server;
        const session_lock = server.lockSession();
        defer session_lock.unlock();

        const ctx = server.session.contextPtr(context) orelse return null;
        const layer = ctx.layerPtr(handle) orelse return null;
        const state = layer.scrollbarState();
        const rect = geometry.layerRectIn(geometry.contextOrigin(ctx), layer.pos, layer.viewportCols(), layer.viewportRows());
        return .{
            .context = context,
            .layer = handle,
            .state = state,
            .bars = geometry.paneScrollbars(
                rect,
                state,
                layer.viewportCols(),
                layer.viewportRows(),
            ),
            .scrolls_viewport = layer.scrollsAnywhere(),
        };
    }

    /// Maps a thumb's leading edge to a scroll offset: how far along its
    /// travel the thumb sits, times how far the content can go.
    fn offsetFromThumb(lead: f32, track_start: f32, track_len: f32, thumb_len: f32, max: usize) usize {
        const travel = @max(track_len - thumb_len, 0);
        if (travel <= 0 or max == 0) return 0;
        const frac = std.math.clamp((lead - track_start) / travel, 0, 1);
        return @intFromFloat(@round(frac * @as(f32, @floatFromInt(max))));
    }

    /// Pane scrollbars get the left button before the window's own bar
    /// does, since they sit inside the panes that cover it. Same
    /// true-means-consumed contract as `handleScrollbar`.
    pub fn handlePaneScrollbar(self: *Scroll, eng: *app_mod.Engine) bool {
        if (!eng.inputs.mouse_enabled) return false;
        const pos = eng.inputs.mouse.pos();

        if (eng.inputs.mouse.pressed(.left)) {
            const hit = self.paneBarAt(pos.x, pos.y) orelse return false;
            // Vertical wins a corner overlap; it is the axis a pointer in
            // the bottom-right corner of a pane is far more likely to
            // have been reaching for.
            if (hit.bars.vertical) |v| {
                if (v.track.contains(pos.x, pos.y)) {
                    if (v.thumb.contains(pos.x, pos.y)) {
                        self.pane_drag = .{ .context = hit.context, .layer = hit.layer, .vertical = true, .grab = pos.y - v.thumb.y };
                    } else {
                        // One viewport-height page toward the click.
                        self.pagePane(hit, true, pos.y < v.thumb.y);
                    }
                    return true;
                }
            }
            if (hit.bars.horizontal) |h| {
                if (h.track.contains(pos.x, pos.y)) {
                    if (h.thumb.contains(pos.x, pos.y)) {
                        self.pane_drag = .{ .context = hit.context, .layer = hit.layer, .vertical = false, .grab = pos.x - h.thumb.x };
                    } else {
                        self.pagePane(hit, false, pos.x < h.thumb.x);
                    }
                    return true;
                }
            }
            return false;
        }

        const drag = self.pane_drag orelse return false;
        if (!eng.inputs.mouse.down(.left)) {
            self.pane_drag = null;
            return true;
        }

        const live = self.paneBarsFor(drag.context, drag.layer) orelse {
            self.pane_drag = null;
            return true;
        };
        if (drag.vertical) {
            const v = live.bars.vertical orelse return true;
            const offset = offsetFromThumb(pos.y - drag.grab, v.track.y, v.track.h, v.thumb.h, live.state.max_row);
            if (!live.scrolls_viewport) {
                // The bar is showing the ring, so the thumb's position is
                // how far *forward* the view is; the scrollback offset is
                // the history left behind it.
                self.moveRing(drag.context, drag.layer, live.state.max_row - @min(offset, live.state.max_row));
                return true;
            }
            self.movePane(drag.context, drag.layer, .{ .row = offset, .col = live.state.col });
        } else {
            const h = live.bars.horizontal orelse return true;
            const offset = offsetFromThumb(pos.x - drag.grab, h.track.x, h.track.w, h.thumb.w, live.state.max_col);
            self.movePane(drag.context, drag.layer, .{ .row = live.state.row, .col = offset });
        }
        return true;
    }

    /// A track click: one viewport-worth toward the pointer.
    fn pagePane(self: *Scroll, hit: PaneBars, vertical: bool, backward: bool) void {
        const server = self.app.server;
        const page: i64 = page: {
            const session_lock = server.lockSession();
            defer session_lock.unlock();
            const ctx = server.session.contextPtr(hit.context) orelse break :page 1;
            const layer = ctx.layerPtr(hit.layer) orelse break :page 1;
            const n = if (vertical) layer.viewportRows() else layer.viewportCols();
            break :page @intCast(@max(n, 2) - 1);
        };
        const step: i64 = if (backward) -page else page;
        if (vertical and !hit.scrolls_viewport) {
            // A ring's sense is the opposite of a viewport's: paging
            // *back* is a bigger scrollback offset.
            self.scrollRing(hit.context, hit.layer, null, -step);
            return;
        }
        const delta: glyphwire.CellPos.Delta = if (vertical) .{ .row = step } else .{ .col = step };
        server.reportScrollOffsetIn(self.app.alloc, hit.context, hit.layer, null, delta) catch {};
    }

    fn movePane(self: *Scroll, context: glyphwire.ContextHandle, handle: glyphwire.LayerHandle, off: glyphwire.CellPos) void {
        self.app.server.reportScrollOffsetIn(self.app.alloc, context, handle, off, null) catch {};
    }

    /// The scrollback counterpart of `movePane`, for a bar showing a
    /// terminal-style layer's ring.
    fn moveRing(self: *Scroll, context: glyphwire.ContextHandle, handle: glyphwire.LayerHandle, offset: usize) void {
        self.scrollRing(context, handle, offset, null);
    }

    /// Moves a ring's view: a pane's root (its own bar, `rootBarShown`)
    /// through the root path, which tells gw-shell with the root's `null`
    /// layer the way the window's bar does, any other layer by handle.
    fn scrollRing(self: *Scroll, context: glyphwire.ContextHandle, handle: glyphwire.LayerHandle, offset: ?usize, delta: ?i64) void {
        const server = self.app.server;
        if (handle == glyphwire.root_layer_handle) {
            server.reportScrollIn(self.app.alloc, context, offset, delta) catch {};
        } else {
            server.reportLayerScrollIn(self.app.alloc, context, handle, offset, delta) catch {};
        }
    }

    /// True while a full-screen program owns the root layer's display.

    /// Takes a short `ctx_mutex` snapshot; see `rootOwned` for the
    /// predicate and why it's separated out.
    pub fn screenOwnedByProgram(self: *Scroll) bool {
        const server = self.app.server;
        const session_lock = server.lockSession();
        defer session_lock.unlock();
        return rootOwned(&server.ctx.root);
    }

    /// Scrolls the root layer's view back into its scrollback on wheel-up,
    /// forward toward the live tail on wheel-down -- the missing piece
    /// that made `cat`ing anything longer than the window blast straight
    /// past with no way to look back at it (the ring buffer already
    /// retained the history via `Context.createLayer`'s `scrollback_rows`;
    /// nothing ever read it for display). Goes through
    /// `Server.reportScroll`, which owns the clamp to `history_len` and
    /// broadcasts a `scroll` notification so glyphwire-shell stays in sync
    /// -- the wheel, the scrollbar, and glyphwire-shell's browse cursor
    /// all move the same `root.view_scroll` field, which `render` reads
    /// directly each frame.
    ///
    /// While a full-screen program owns the screen
    /// (`screenOwnedByProgram`), the wheel instead sends arrow-key events
    /// -- xterm's `alternateScroll` -- so a wheel over `less`/`bat` pages
    /// the program rather than uselessly scrolling a frozen scrollback.
    pub fn handleScroll(self: *Scroll, eng: *Engine) void {
        if (!eng.inputs.mouse_enabled) return;
        const wheel = eng.inputs.mouse.scroll();
        if (wheel.y == 0 and wheel.x == 0) return;

        // Shift+wheel is horizontal, the convention every browser and
        // editor uses -- and the only horizontal scroll available on a
        // mouse with no tilt wheel.
        const shifted = eng.inputs.keyboard.shift();
        const wheel_y: f32 = if (shifted) 0 else wheel.y;
        const wheel_x: f32 = if (shifted) -wheel.y else wheel.x;

        // The wheel belongs to whatever is under the pointer, which with
        // panes is not necessarily what has focus -- pointing at a pane
        // and scrolling it shouldn't first require clicking it. Resolve the
        // pane once here and use its context for every path below.
        const target = target: {
            const server = self.app.server;
            const pos = eng.inputs.mouse.pos();
            const session_lock = server.lockSession();
            defer session_lock.unlock();
            const cell = geometry.cellFromPixel(pos.x, pos.y);
            const at = server.paneAtCell(cell.row, cell.col) orelse break :target null;
            const pane = panes_mod.scrollablePaneAt(at.context, at.ctx, pos.x, pos.y);
            // The layer whose program would get the wheel: the terminal
            // layer under the pointer, else the root.
            const report_layer: ?*const glyphwire.Layer = if (pane) |p| at.ctx.layers.getPtr(p.layer) else &at.ctx.root;
            break :target .{
                .context = at.context,
                .layer = pane,
                .root_owned = rootOwned(&at.ctx.root),
                .report = if (report_layer) |l| l.mouse_report else false,
                // In the hovered pane's own frame, which is what its
                // program's mouse coordinates are relative to.
                .local = glyphwire.CellPos{ .row = cell.row - at.rect.row, .col = cell.col - at.rect.col },
                // What a wheel step in pages is a page of: the layer
                // under the pointer, else the whole pane.
                .extent = if (pane) |p| p.viewport else panes_mod.Extent{ .rows = at.rect.rows, .cols = at.rect.cols },
            };
        };
        // In a divider band between panes there is nothing to scroll.
        const hit_target = target orelse return;

        // Alt+wheel takes the long step (`alt_wheel_lines`), 0.8 of a
        // page by default; a step in pages is measured on the pane under the
        // pointer, down for the wheel and across for Shift+wheel.
        const step = if (eng.inputs.keyboard.alt()) self.wheel.alt else self.wheel.plain;
        const delta: i64 = @intFromFloat(@round(wheel_y * step.cells(hit_target.extent.rows)));
        const delta_x: i64 = @intFromFloat(@round(wheel_x * step.cells(hit_target.extent.cols)));

        // A mouse-mode program under the pointer gets the wheel itself,
        // as xterm wheel buttons, rather than having its screen scrolled
        // away into scrollback (see `core.Layer.mouse_report`). In
        // whichever pane is under the pointer, focused or not -- the wheel
        // is addressed to that pane's program (`reportWheelTapIn`), not
        // broadcast to the focused one like a click. Shift+wheel is left
        // to the host, the same override Shift gives a drag.
        if (hit_target.report and wheel_y != 0) {
            self.reportWheel(eng, hit_target.context, hit_target.local, wheel_y, eng.inputs.keyboard.alt());
            return;
        }

        // A scrollable layer under the pointer takes the wheel first: in a
        // TUI the layers cover the context's root, and a wheel over a file
        // tree means the tree, not the shell's scrollback behind it. A
        // layer with nothing to scroll doesn't match, so the wheel falls
        // through to the root exactly as it did before splits existed.
        if (hit_target.layer) |hit| {
            if (hit.scrolls_viewport) {
                // Wheel *up* shows earlier content, which is a *smaller*
                // offset -- the opposite sign from the root layer's
                // scrollback, where a bigger offset means further back.
                //
                // A layer that only scrolls sideways (a tab strip) takes
                // a plain wheel as horizontal too: wheel down moves right,
                // the way shift+wheel does, rather than doing nothing.
                const sideways = hit.sideways_only and delta_x == 0;
                self.app.server.reportScrollOffsetIn(self.app.alloc, hit.context, hit.layer, null, .{
                    .row = if (sideways) 0 else -delta,
                    .col = if (sideways) -delta else delta_x,
                }) catch |err| {
                    std.log.err("glyphwire-host: reportScrollOffset(wheel) failed: {t}", .{err});
                };
            } else {
                // A ring-only layer (a terminal-style pane): same sense as
                // the root layer's own scrollback, bigger offset further
                // back.
                self.app.server.reportLayerScrollIn(self.app.alloc, hit.context, hit.layer, null, delta) catch |err| {
                    std.log.err("glyphwire-host: reportLayerScroll(wheel) failed: {t}", .{err});
                };
            }
            return;
        }

        if (delta == 0) return;

        if (hit_target.root_owned) {
            // Addressed to the pane under the pointer, same as every other
            // wheel path here -- not to whichever pane has focus.
            const key: glyphwire.Key = if (delta > 0) .up else .down;
            var n: i64 = @intCast(@abs(delta));
            while (n > 0) : (n -= 1) {
                self.app.server.reportKeyTapIn(self.app.alloc, hit_target.context, key) catch break;
            }
            return;
        }

        // Freeze the caret at its current buffer cell for the duration of
        // this mouse-driven scroll (see `caret.Caret.pin`).
        self.app.caret.pinIfUnpinned();
        self.app.server.reportScrollIn(self.app.alloc, hit_target.context, null, delta) catch |err| {
            std.log.err("glyphwire-host: reportScroll(wheel) failed: {t}", .{err});
        };
    }

    /// Sends `wheel_y` notches as `wheel_up` / `wheel_down` button
    /// press+release pairs, one per notch (at least one), at the pointer's
    /// cell in the focused pane. glyphwire-shell encodes the presses as
    /// xterm wheel reports (buttons 64/65) and drops the releases, which
    /// xterm never sends for a wheel; they are here only so
    /// `Session.input` never sees a wheel "button" stuck down.
    ///
    /// With Alt held (`alt`), each notch goes out `terminal_alt_wheel_multiplier`
    /// times and without Alt: such a program scrolls its own step per
    /// report, so sending more reports is the only way to make it go
    /// faster. A multiplier of 1 sends Alt+wheel through unchanged.
    fn reportWheel(self: *Scroll, eng: *Engine, context: glyphwire.ContextHandle, cell: glyphwire.CellPos, wheel_y: f32, alt: bool) void {
        const server = self.app.server;
        const pos = eng.inputs.mouse.pos();
        const button: glyphwire.MouseButton = if (wheel_y > 0) .wheel_up else .wheel_down;
        const notches: usize = @max(1, @as(usize, @intFromFloat(@round(@abs(wheel_y)))));
        const fast = alt and self.wheel.terminal_alt_multiplier > 1;
        const reports = if (fast) notches * self.wheel.terminal_alt_multiplier else notches;
        for (0..reports) |_| {
            server.reportWheelTapInOpts(self.app.alloc, context, button, .{ .x = pos.x, .y = pos.y }, cell, .{ .drop_alt = fast }) catch return;
        }
    }

    /// Handles the scrollbar's own mouse interaction, before the grid sees
    /// the click. Returns true when the left button this frame belongs to
    /// the scrollbar (a press that landed on the bar, or an in-progress
    /// thumb drag, or the release ending one) -- the caller then tells
    /// `reportMouseEvents` to drop the left button so it isn't also
    /// delivered to glyphwire-shell as a grid click.
    ///
    /// - Press on the thumb: start dragging it (records the grab offset).
    /// - Press on the track above/below the thumb: page the view one
    ///   screenful toward the click.
    /// - Drag: map the pointer to a row offset and push it through
    ///   `Server.reportScroll`.
    pub fn handleScrollbar(self: *Scroll, eng: *Engine) bool {
        if (!eng.inputs.mouse_enabled) return false;
        // No scrollback to drive while a full-screen program owns the
        // screen -- leave the left button for the program (mouse
        // reporting) / selection.
        if (self.screenOwnedByProgram()) {
            self.scrollbar_drag = false;
            return false;
        }

        const server = self.app.server;
        const pos = eng.inputs.mouse.pos();
        const fb = eng.window_state.framebuffer_size;

        var history_len: usize = undefined;
        var height: usize = undefined;
        var view_scroll: usize = undefined;
        var enabled: bool = undefined;
        {
            const session_lock = server.lockSession();
            defer session_lock.unlock();
            history_len = server.ctx.root.history_len;
            height = server.ctx.root.height;
            view_scroll = server.ctx.root.view_scroll;
            enabled = server.ctx.window_scrollbar and !server.session.hasPaneLayout(self.app.view.tree);
        }
        // The bar isn't drawn for this context (or under a pane tree) (`core.Context.window_scrollbar`),
        // so a click in its gutter falls through to selection / the grid.
        if (!enabled) {
            self.scrollbar_drag = false;
            return false;
        }
        const geom = geometry.scrollbarGeom(fb.x, fb.y, history_len, height, view_scroll);
        const on_bar = pos.x >= geom.left;

        if (eng.inputs.mouse.pressed(.left)) {
            if (!on_bar) return false;
            if (pos.y >= geom.thumb_top and pos.y <= geom.thumb_top + geom.thumb_h) {
                self.scrollbar_drag = true;
                self.scrollbar_grab_dy = pos.y - geom.thumb_top;
            } else {
                // One screenful per track click, toward the pointer.
                const page: i64 = @intCast(@max(height, 2) - 1);
                const delta: i64 = if (pos.y < geom.thumb_top) page else -page;
                self.app.caret.pinIfUnpinned();
                server.reportScroll(self.app.alloc, null, delta) catch {};
            }
            return true;
        }

        if (self.scrollbar_drag) {
            if (eng.inputs.mouse.down(.left)) {
                const total: f32 = @floatFromInt(history_len + height);
                const max_top = @max(geom.track_h - geom.thumb_h, 0);
                const thumb_top = std.math.clamp(pos.y - self.scrollbar_grab_dy, 0, max_top);
                const top_frac: f32 = if (geom.track_h > 0) thumb_top / geom.track_h else 0;
                const rows_above_top: i64 = @intFromFloat(@round(top_frac * total));
                const target: i64 = std.math.clamp(
                    @as(i64, @intCast(history_len)) - rows_above_top,
                    0,
                    @as(i64, @intCast(history_len)),
                );
                self.app.caret.pinIfUnpinned();
                server.reportScroll(self.app.alloc, @intCast(target), null) catch {};
                return true;
            }
            // Button released -- end the drag and swallow this release.
            self.scrollbar_drag = false;
            return true;
        }

        return false;
    }
};
