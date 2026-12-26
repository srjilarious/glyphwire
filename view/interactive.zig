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
//! too. `r` and Shift+R turn the image a quarter clockwise and
//! counter-clockwise. Every key is an action in `actions.zig` and can be
//! rebound in `view.conf.lua` (`view/config.zig`).
//!
//! An image comes up the way its EXIF `Orientation` tag says
//! (`glyphwire.imageOrientation`, unless `auto_orient = false`), and `r`
//! turns it from there. The turn is `draw_image`'s `orientation`: the
//! renderer samples the stored pixels turned, so nothing is decoded or
//! re-encoded here, and `image` below is always the size as shown.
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
const names = applib.names;
const zoom = glyphwire.zoom;
const view_support = @import("view_support");
const actions = view_support.actions;
const Config = view_support.config.Config;
const ImageOrientation = glyphwire.ImageOrientation;

const Color = glyphwire.Color;

fn rgb(r: u8, g: u8, b: u8) Color {
    return .{ .r = r, .g = g, .b = b, .a = 255 };
}

/// Near-black, so a photograph's own edges are what the eye finds.
const bg_page = rgb(16, 17, 20);
const bg_status = rgb(30, 33, 39);
const fg_detail = rgb(120, 126, 138);
const fg_name = rgb(229, 192, 123);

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
    /// `view.conf.lua`: the key bindings, the pan step, and whether to
    /// honour EXIF orientation. Borrowed for the length of `init`.
    config: *const Config,
};

/// How one image was being looked at, kept when you step away from it so
/// coming back puts you where you were.
const ImageView = struct {
    mode: zoom.Mode,
    free_scale: f32,
    pan_row: usize,
    pan_col: usize,
    /// Including any turns made with `r`, so coming back shows it the way
    /// you left it rather than the way the file asks.
    orientation: ImageOrientation,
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

    keymap: actions.Keymap,
    /// Cells one pan keystroke moves (`pan_step`).
    pan_step: i64,
    /// Whether a newly shown image starts at its EXIF orientation.
    auto_orient: bool,

    handle: glyphwire.ImageHandle,
    /// The image as stored, in pixels.
    stored: zoom.Size,
    /// How it's turned on screen: the file's EXIF orientation, then any
    /// `r` / Shift+R turns.
    orientation: ImageOrientation,
    /// The image as shown: `stored`, with the axes swapped when
    /// `orientation` puts it on its side. What every layout works from.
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
        const orientation = fileOrientation(opts.config.auto_orient, opts.format, opts.bytes);

        var keymap = try actions.Keymap.initDefaults(alloc, &actions.defaults);
        errdefer keymap.deinit(alloc);
        try keymap.apply(alloc, opts.config.keys);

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
            .keymap = keymap,
            .pan_step = @intCast(opts.config.pan_step),
            .auto_orient = opts.config.auto_orient,
            .handle = handle,
            .stored = .{ .w = info.width, .h = info.height },
            .orientation = orientation,
            .image = shownSize(.{ .w = info.width, .h = info.height }, orientation),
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
        self.keymap.deinit(self.alloc);
        self.alloc.destroy(self);
    }

    pub fn run(self: *Ui) !void {
        while (!self.quit) {
            try self.flush();
            var events = self.listener.drain(.none);
            while (!self.quit) {
                const ev = try events.next() orelse break;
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
        const action = self.keymap.lookup(k.key, k.mods) orelse return;
        return self.perform(action);
    }

    /// A typed character: `+`, `]` and the like are bound as the
    /// character, so they work whichever key the layout puts them on.
    fn handleText(self: *Ui, text: []const u8) !void {
        const action = self.keymap.lookupText(text) orelse return;
        return self.perform(action);
    }

    fn perform(self: *Ui, action: actions.Action) !void {
        if (action == .quit) {
            self.quit = true;
            return;
        }
        if (self.notice != null) {
            self.notice = null;
            self.status_dirty = true;
        }
        // A screenful at a time, less a row so something stays in view.
        const screenful: i64 = @intCast(self.win.rows -| 2);
        switch (action) {
            .quit => unreachable,
            // Through the folder: PgUp/PgDn stop at the ends, the bracket
            // and letter pairs wrap round.
            .nextImage => try self.stepImage(.next, false),
            .prevImage => try self.stepImage(.prev, false),
            .nextImageWrap => try self.stepImage(.next, true),
            .prevImageWrap => try self.stepImage(.prev, true),
            .panLeft => self.panBy(0, -self.pan_step),
            .panRight => self.panBy(0, self.pan_step),
            .panUp => self.panBy(-self.pan_step, 0),
            .panDown => self.panBy(self.pan_step, 0),
            .screenDown => self.panBy(screenful, 0),
            .screenUp => self.panBy(-screenful, 0),
            .panTop => self.setPan(0, 0),
            .panBottom => self.setPan(self.layout.max_pan_row, self.pan.col),
            .fitScreen => self.setMode(.fit_screen),
            .fitWidth => self.setMode(.fit_width),
            .fitHeight => self.setMode(.fit_height),
            .naturalSize => self.setMode(.natural),
            .zoomIn => self.zoomBy(.in),
            .zoomOut => self.zoomBy(.out),
            .rotateClockwise => self.rotate(.cw),
            .rotateCounterClockwise => self.rotate(.ccw),
        }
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

    /// A quarter turn on top of whatever the image is at now. The size
    /// mode stays, so a fitted image refits the other way round; the pan
    /// goes back to the top-left, since the old offsets point at a
    /// different part of the picture once it has turned.
    fn rotate(self: *Ui, dir: ImageOrientation.Turn) void {
        self.orientation = self.orientation.rotated(dir);
        self.image = shownSize(self.stored, self.orientation);
        self.pan = .{};
        self.drag = null;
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
        self.stored = .{ .w = info.width, .h = info.height };
        self.folder.index = i;

        if (self.remembered.get(self.folder.currentName())) |v| {
            self.mode = v.mode;
            self.free_scale = v.free_scale;
            // `renderPage` clamps these to the new layout, so a window
            // resized since then can't leave the pan past the edge.
            self.pan = .{ .row = v.pan_row, .col = v.pan_col };
            self.orientation = v.orientation;
        } else {
            self.mode = self.start_mode;
            self.free_scale = 1.0;
            self.pan = .{};
            self.orientation = fileOrientation(self.auto_orient, format.name(), bytes);
        }
        self.image = shownSize(self.stored, self.orientation);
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
            .orientation = self.orientation,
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
        try c.drawImage(self.handle, .{ .layer = self.page_layer, .row = 0, .col = 0, .row_span = self.layout.rows, .col_span = self.layout.cols, .scale = self.layout.scale, .orientation = self.orientation });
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
        var fit_buf: [std.fs.max_path_bytes]u8 = undefined;
        try b.writeText(names.fit(&fit_buf, name, self.win.cols -| 2), .{ .layer = layer, .row = 0, .col = 1, .fg = fg_name, .bg = bg_status, .max_cols = self.win.cols -| 2 });

        // Where in the folder, the size, then the notice or the key hints.
        var buf: [160]u8 = undefined;
        const detail = std.fmt.bufPrint(&buf, "{d}/{d}  {d}x{d}  {s} {d}%  {s}", .{
            self.folder.index + 1,
            self.folder.count(),
            self.image.w,
            self.image.h,
            self.mode.label(),
            @as(u32, @intFromFloat(@round(self.layout.scale * 100))),
            self.notice orelse "q quit  f/w/t/1 size  +/- zoom  r rotate  PgUp/PgDn [/] image",
        }) catch "";
        const detail_w = glyphwire.stringWidth(detail);
        if (detail_w > 0 and self.win.cols >= detail_w + glyphwire.stringWidth(name) + 4) {
            try b.writeText(detail, .{ .layer = layer, .row = 0, .col = self.win.cols - 1 - detail_w, .fg = fg_detail, .bg = bg_status });
        }
        var sent = try b.send();
        sent.deinit();
    }
};

/// The orientation a file asks to be shown at, or `.normal` when it asks
/// for none or `auto_orient` is off.
fn fileOrientation(auto_orient: bool, format_name: []const u8, bytes: []const u8) ImageOrientation {
    if (!auto_orient) return .normal;
    const format = glyphwire.ImageFormat.fromName(format_name) orelse return .normal;
    return glyphwire.imageOrientation(format, bytes) orelse .normal;
}

/// `stored` as it appears turned by `orientation`.
fn shownSize(stored: zoom.Size, orientation: ImageOrientation) zoom.Size {
    return if (orientation.swapsAxes()) .{ .w = stored.h, .h = stored.w } else stored;
}
