// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! `gw-view --interactive`: the image on a context of its own, sized,
//! zoomed and panned until you quit, instead of drawn once at the
//! shell's cursor and left there.
//!
//! Two layers, the shape `gw-read` established for a page (see its
//! module comment, and `glyphwire.zoom` for the geometry both share):
//!
//!   - `page_layer` -- exactly as big as the scaled image, which is
//!     bigger than the window whenever you're zoomed in. `draw_image`
//!     has no source offset, so showing the middle of a zoomed image
//!     means drawing all of it on an oversized layer and moving the
//!     window over it with `scroll_offset`. That also buys the host's
//!     wheel handling and scrollbars for nothing.
//!   - `status_layer` -- one row across the bottom: the file, its
//!     pixels, and the size it's being shown at.
//!
//! The keys are `gw-read`'s, minus everything about pages: `f`/`w`/`t`
//! fit the screen, the width or the height, `1` is one image pixel per
//! screen pixel, `+`/`-` step the zoom, `hjkl` and the arrows pan, Space
//! and Shift+Space pan a screenful, and `q` or Escape quits. A drag pans
//! too.
//!
//! The other images in the file's folder (`applib.imagefolder`, natural
//! name order) are a keystroke away. PageDown/PageUp step to the next or
//! previous one and stop at either end, so holding the key can't spin
//! you round the folder past where you started; `]`/`n` and `[`/`p` do
//! the same but wrap from the last image to the first and back. Each
//! image keeps the size and pan you left it at for as long as the viewer
//! is open (`Ui.remembered`); one you haven't seen yet opens at the
//! startup size, top-left, like the first. Only the image on screen is
//! loaded on the server: the one you leave is destroyed, and coming back
//! reads the file again.

const std = @import("std");
const glyphwire = @import("glyphwire");
const applib = @import("applib");
const fullscreen = applib.fullscreen;
const imagefolder = applib.imagefolder;
const zoom = glyphwire.zoom;

const Color = glyphwire.Color;

fn rgb(r: u8, g: u8, b: u8) Color {
    return .{ .r = r, .g = g, .b = b, .a = 255 };
}

/// Near-black, so a photograph's own edges are what the eye finds.
const bg_page = rgb(16, 17, 20);
const bg_status = rgb(30, 33, 39);
const fg_detail = rgb(120, 126, 138);
const fg_name = rgb(229, 192, 123);

/// Cells one pan keystroke moves. `gw-read` makes this configurable;
/// there's no gw-view config file to put it in yet.
const pan_step: i64 = 3;

/// The same cap `main.zig` reads the first file with.
const max_image_bytes = 64 * 1024 * 1024;

pub const Options = struct {
    /// The file being shown. Borrowed; its folder is listed from it.
    path: []const u8,
    /// Its container format, as `load_image` names it ("png", ...).
    format: []const u8,
    /// The file's bytes, borrowed for the length of `init`.
    bytes: []const u8,
    mode: zoom.Mode = .fit_screen,
};

/// How one image was being looked at, kept when you step away from it so
/// coming back puts you where you were.
const ImageView = struct {
    mode: zoom.Mode,
    free_scale: f32,
    pan_row: usize,
    pan_col: usize,
};

pub const Ui = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    client: *glyphwire.Client,
    listener: *glyphwire.InputListener,

    context: glyphwire.ContextHandle,
    page_layer: glyphwire.LayerHandle,
    status_layer: glyphwire.LayerHandle,

    win: struct { cols: usize, rows: usize },
    cell: zoom.Size,

    /// The images in the shown file's folder; `folder.index` is the one
    /// on screen.
    folder: imagefolder.Folder,
    /// Every image stepped away from this session, by base name (owned
    /// keys). Names rather than indexes, since `Folder.remove` shifts
    /// indexes when a file turns out to be unloadable.
    remembered: std.StringHashMapUnmanaged(ImageView) = .empty,
    /// The size an image not in `remembered` opens at: the one the
    /// viewer started with (`--size`), not whatever the last image had.
    start_mode: zoom.Mode,
    /// A one-off message for the status row ("last image"), cleared by
    /// the next key.
    notice: ?[]const u8 = null,

    handle: glyphwire.ImageHandle,
    image: zoom.Size,

    mode: zoom.Mode,
    /// The `.free` scale, kept tracking what's on screen while a fit mode
    /// is on so the first `+` continues from the size you're looking at.
    free_scale: f32 = 1.0,
    limits: zoom.Limits = .{},
    /// The page layer's `scroll_offset`, in cells.
    pan: struct { row: usize = 0, col: usize = 0 } = .{},
    layout: zoom.Layout = .{ .scale = 1, .cols = 1, .rows = 1, .col = 0, .row = 0, .max_pan_col = 0, .max_pan_row = 0 },

    /// A button held over the image: where it went down, and the pan it
    /// started from.
    drag: ?struct { cell: glyphwire.CellPos, pan_row: usize, pan_col: usize } = null,

    page_dirty: bool = true,
    status_dirty: bool = true,
    quit: bool = false,

    pub fn init(
        alloc: std.mem.Allocator,
        io: std.Io,
        client: *glyphwire.Client,
        listener: *glyphwire.InputListener,
        opts: Options,
    ) !*Ui {
        const self = try alloc.create(Ui);
        errdefer alloc.destroy(self);

        // Nothing here takes typed text at a caret (`caret`'s default).
        const opened = try fullscreen.open(client, listener, .{
            .title = "gw-view",
            .root_background = bg_page,
        });
        errdefer opened.close(client);
        const context = opened.grant.context;

        // Load *after* the context exists. Images (and the icon catalog)
        // are per-context and handles restart at 1 in a new one, so a
        // handle loaded into whatever context was visible at connect time
        // names a different image here -- in practice one of the catalog
        // icons, which is what an image loaded too early looks like.
        const handle = try client.loadImage(opts.format, opts.bytes);
        const info = try client.getImageInfo(handle);

        var folder = try imagefolder.Folder.open(io, alloc, opts.path);
        errdefer folder.deinit();

        const size = opened.size;
        const metrics = opened.metrics;

        const page_layer = try client.createLayer(size.cols, size.rows, 0);
        const status_layer = try client.createLayer(size.cols, 1, 0);
        try client.setLayerBackground(page_layer, bg_page);
        try client.setLayerBackground(status_layer, bg_status);
        try client.setLayerCellPosition(status_layer, size.rows -| 1, 0);

        self.* = .{
            .alloc = alloc,
            .io = io,
            .client = client,
            .listener = listener,
            .context = context,
            .page_layer = page_layer,
            .status_layer = status_layer,
            .win = .{ .cols = size.cols, .rows = size.rows },
            .cell = .{ .w = metrics.w, .h = metrics.h },
            .folder = folder,
            .start_mode = opts.mode,
            .handle = handle,
            .image = .{ .w = info.width, .h = info.height },
            .mode = opts.mode,
        };
        return self;
    }

    pub fn deinit(self: *Ui) void {
        self.client.destroyContext(self.context) catch {};
        var it = self.remembered.keyIterator();
        while (it.next()) |k| self.alloc.free(k.*);
        self.remembered.deinit(self.alloc);
        self.folder.deinit();
        self.alloc.destroy(self);
    }

    pub fn run(self: *Ui) !void {
        while (!self.quit) {
            try self.flush();
            var batch = self.listener.batch(.none);
            while (!self.quit) {
                const ev = try batch.next() orelse break;
                try self.handleEvent(ev);
            }
        }
    }

    fn handleEvent(self: *Ui, ev: glyphwire.Event) !void {
        defer ev.deinit(self.alloc);
        switch (ev) {
            .resize => |r| {
                self.win = .{ .cols = r.cols, .rows = r.rows };
                // A font-size step arrives as a resize and carries the
                // new cell metrics with it.
                self.cell = .{ .w = r.cell.w, .h = r.cell.h };
                try self.client.setLayerSize(self.status_layer, r.cols, 1);
                try self.client.setLayerCellPosition(self.status_layer, r.rows -| 1, 0);
                self.page_dirty = true;
                self.status_dirty = true;
            },
            .scroll_offset => |so| if (so.layer == self.page_layer) {
                // The wheel or a scrollbar drag: the host has already
                // moved the viewport and is saying where it landed.
                self.pan = .{ .row = so.row, .col = so.col };
                self.status_dirty = true;
            },
            .mouse_button => |m| try self.handleMouseButton(m),
            .mouse_move => |m| try self.handleMouseMove(m),
            .key => |k| if (k.pressed) try self.handleKey(k),
            .text => |t| try self.handleText(t.text),
            .shutdown => self.quit = true,
            else => {},
        }
    }

    fn handleKey(self: *Ui, k: glyphwire.KeyEvent) !void {
        const key = k.key;
        if (key == .q or key == .escape) {
            self.quit = true;
            return;
        }
        if (self.notice != null) {
            self.notice = null;
            self.status_dirty = true;
        }

        // Through the folder: PgUp/PgDn stop at the ends, the bracket and
        // letter pairs wrap round.
        if (key == .page_down) return self.stepImage(.next, false);
        if (key == .page_up) return self.stepImage(.prev, false);
        if (key == .right_bracket or key == .n) return self.stepImage(.next, true);
        if (key == .left_bracket or key == .p) return self.stepImage(.prev, true);

        if (key == .h or key == .left) return self.panBy(0, -pan_step);
        if (key == .l or key == .right) return self.panBy(0, pan_step);
        if (key == .k or key == .up) return self.panBy(-pan_step, 0);
        if (key == .j or key == .down) return self.panBy(pan_step, 0);
        // A screenful at a time (PgUp/PgDn did this too before they moved
        // between images).
        const screenful: i64 = @intCast(self.win.rows -| 2);
        if (key == .space) return self.panBy(if (k.shift()) -screenful else screenful, 0);
        if (key == .home) return self.setPan(0, 0);
        if (key == .end) return self.setPan(self.layout.max_pan_row, self.pan.col);

        if (key == .f) return self.setMode(.fit_screen);
        if (key == .w) return self.setMode(.fit_width);
        if (key == .t) return self.setMode(.fit_height);
        if (key == .one) return self.setMode(.natural);
    }

    fn handleText(self: *Ui, text: []const u8) !void {
        const eq = std.mem.eql;
        // `=` as well as `+`, as in gw-read: the unshifted key is just as
        // good a "zoom in" and saves the reach.
        if (eq(u8, text, "+") or eq(u8, text, "=")) return self.zoomBy(.in);
        if (eq(u8, text, "-")) return self.zoomBy(.out);
    }

    fn handleMouseButton(self: *Ui, m: glyphwire.MouseButtonEvent) !void {
        if (m.button != .left) return;
        if (!m.pressed) {
            self.drag = null;
            return;
        }
        self.drag = .{ .cell = m.cell, .pan_row = self.pan.row, .pan_col = self.pan.col };
    }

    fn handleMouseMove(self: *Ui, ev: glyphwire.MouseMoveEvent) !void {
        const started = self.drag orelse return;
        // Cell-granular, because the pan offset is; the host coalesces
        // motion to cell changes anyway.
        const d_col = @as(i64, @intCast(started.cell.col)) - @as(i64, @intCast(ev.cell.col));
        const d_row = @as(i64, @intCast(started.cell.row)) - @as(i64, @intCast(ev.cell.row));
        if (d_col == 0 and d_row == 0) return;
        // Drag *the image*: pulling the pointer left moves the image
        // left, so the window moves right.
        self.setPan(
            zoom.clampPan(@as(i64, @intCast(started.pan_row)) + d_row, self.layout.max_pan_row),
            zoom.clampPan(@as(i64, @intCast(started.pan_col)) + d_col, self.layout.max_pan_col),
        );
    }

    // ── Sizing and panning ──────────────────────────────────────────────

    fn setMode(self: *Ui, mode: zoom.Mode) void {
        if (self.mode == mode) return;
        self.mode = mode;
        // A named size starts from the top-left corner; a `+`/`-` step
        // deliberately doesn't, so magnifying doesn't also jump you
        // across the image you were looking at.
        self.pan = .{};
        self.page_dirty = true;
    }

    fn zoomBy(self: *Ui, dir: enum { in, out }) void {
        self.free_scale = zoom.step(self.free_scale, switch (dir) {
            .in => .in,
            .out => .out,
        }, self.limits);
        self.mode = .free;
        self.page_dirty = true;
    }

    fn panBy(self: *Ui, d_row: i64, d_col: i64) void {
        self.setPan(
            zoom.clampPan(@as(i64, @intCast(self.pan.row)) + d_row, self.layout.max_pan_row),
            zoom.clampPan(@as(i64, @intCast(self.pan.col)) + d_col, self.layout.max_pan_col),
        );
    }

    fn setPan(self: *Ui, row: usize, col: usize) void {
        if (row == self.pan.row and col == self.pan.col) return;
        self.pan = .{ .row = row, .col = col };
        // Straight to the wire: the image hasn't changed, only which part
        // of it the window is over.
        self.client.setLayerScrollOffset(self.page_layer, row, col) catch {};
        self.status_dirty = true;
    }

    // ── The folder ──────────────────────────────────────────────────────

    /// Shows the image one step away in `dir`. At an end without `wrap`
    /// it stays put and says so. A file that won't load (gone since the
    /// folder was listed, or not really an image) is dropped from the
    /// list and the step carries on past it.
    fn stepImage(self: *Ui, dir: imagefolder.Direction, wrap: bool) !void {
        while (self.folder.neighbor(dir, wrap)) |i| {
            if (self.showImage(i)) |_| {
                return;
            } else |err| switch (err) {
                // Anything else is about this file (unreadable, not an
                // image, refused by `load_image`). A dead connection
                // lands here too and costs one entry, but the event loop
                // fails on it next anyway.
                error.OutOfMemory => return err,
                else => self.folder.remove(i),
            }
        }
        self.notice = if (self.folder.count() < 2)
            "only image"
        else switch (dir) {
            .next => "last image",
            .prev => "first image",
        };
        self.status_dirty = true;
    }

    /// Loads folder entry `i` and puts it on screen, keeping the outgoing
    /// image's view in `remembered`. On error nothing has changed: the
    /// old image is still loaded and showing.
    fn showImage(self: *Ui, i: usize) !void {
        const path = try self.folder.pathAt(self.alloc, i);
        defer self.alloc.free(path);
        const bytes = try std.Io.Dir.cwd().readFileAlloc(self.io, path, self.alloc, .limited(max_image_bytes));
        defer self.alloc.free(bytes);
        const format = glyphwire.detectImageFormat(bytes) orelse return error.NotAnImage;

        const c = self.client;
        const handle = try c.loadImage(format.name(), bytes);
        errdefer c.destroyImage(handle) catch {};
        const info = try c.getImageInfo(handle);

        try self.rememberCurrent();
        c.destroyImage(self.handle) catch {};
        self.handle = handle;
        self.image = .{ .w = info.width, .h = info.height };
        self.folder.index = i;

        if (self.remembered.get(self.folder.currentName())) |v| {
            self.mode = v.mode;
            self.free_scale = v.free_scale;
            // `renderPage` clamps these to the new layout, so a window
            // resized since then can't leave the pan past the edge.
            self.pan = .{ .row = v.pan_row, .col = v.pan_col };
        } else {
            self.mode = self.start_mode;
            self.free_scale = 1.0;
            self.pan = .{};
        }
        self.drag = null;
        self.page_dirty = true;
    }

    /// Records the image on screen's size and pan under its name.
    fn rememberCurrent(self: *Ui) !void {
        const name = self.folder.currentName();
        const gop = try self.remembered.getOrPut(self.alloc, name);
        if (!gop.found_existing) {
            gop.key_ptr.* = self.alloc.dupe(u8, name) catch |err| {
                self.remembered.removeByPtr(gop.key_ptr);
                return err;
            };
        }
        gop.value_ptr.* = .{
            .mode = self.mode,
            .free_scale = self.free_scale,
            .pan_row = self.pan.row,
            .pan_col = self.pan.col,
        };
    }

    // ── Rendering ───────────────────────────────────────────────────────

    fn flush(self: *Ui) !void {
        if (self.page_dirty) try self.renderPage();
        if (self.status_dirty) try self.renderStatus();
    }

    /// The image area, in cells: the window less the status row.
    fn pageView(self: *const Ui) zoom.View {
        return .{ .cols = self.win.cols, .rows = self.win.rows -| 1 };
    }

    fn renderPage(self: *Ui) !void {
        self.page_dirty = false;
        const view = self.pageView();
        self.layout = zoom.layout(self.mode, self.free_scale, self.image, view, self.cell, self.limits);
        if (self.mode != .free) self.free_scale = self.layout.scale;
        self.pan = .{
            .row = @min(self.pan.row, self.layout.max_pan_row),
            .col = @min(self.pan.col, self.layout.max_pan_col),
        };

        const c = self.client;
        try c.setLayerSize(self.page_layer, self.layout.cols, self.layout.rows);
        // The window is this layer's window onto its own, larger grid --
        // the layer stays in the default `host` scroll mode, so a grid
        // bigger than the viewport is all the host needs to route the
        // wheel and draw the bars.
        try c.setLayerViewport(self.page_layer, @min(self.layout.cols, view.cols), @min(self.layout.rows, view.rows));
        try c.setLayerScrollbars(self.page_layer, self.layout.max_pan_row > 0, self.layout.max_pan_col > 0);
        try c.setLayerCellPosition(self.page_layer, self.layout.row, self.layout.col);
        // Wipe first: a smaller image would otherwise leave the last
        // size's right-hand columns behind.
        try c.clear(.{ .layer = self.page_layer });
        try c.drawImage(self.handle, .{ .layer = self.page_layer, .row = 0, .col = 0, .row_span = self.layout.rows, .col_span = self.layout.cols, .scale = self.layout.scale });
        try c.setLayerScrollOffset(self.page_layer, self.pan.row, self.pan.col);
        self.status_dirty = true;
    }

    fn renderStatus(self: *Ui) !void {
        self.status_dirty = false;
        const layer = self.status_layer;
        var b = self.client.batch();
        defer b.deinit();
        try b.clear(.{ .layer = layer, .bg = bg_status });

        const name = self.folder.currentName();
        try b.writeText(name, .{ .layer = layer, .row = 0, .col = 1, .fg = fg_name, .bg = bg_status, .max_cols = self.win.cols -| 2 });

        // Where in the folder, the size, then the notice or the key hints.
        var buf: [160]u8 = undefined;
        const detail = std.fmt.bufPrint(&buf, "{d}/{d}  {d}x{d}  {s} {d}%  {s}", .{
            self.folder.index + 1,
            self.folder.count(),
            self.image.w,
            self.image.h,
            self.mode.label(),
            @as(u32, @intFromFloat(@round(self.layout.scale * 100))),
            self.notice orelse "q quit  f/w/t/1 size  +/- zoom  PgUp/PgDn [/] image",
        }) catch "";
        const detail_w = glyphwire.stringWidth(detail);
        if (detail_w > 0 and self.win.cols >= detail_w + glyphwire.stringWidth(name) + 4) {
            try b.writeText(detail, .{ .layer = layer, .row = 0, .col = self.win.cols - 1 - detail_w, .fg = fg_detail, .bg = bg_status });
        }
        var sent = try b.send();
        sent.deinit();
    }
};
