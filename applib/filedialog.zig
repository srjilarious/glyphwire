// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: MPL-2.0

//! A file dialog: navigate folders to open a file, pick a folder, or
//! name a file to save. The model is `filepicker.Picker`; this is the
//! window drawn around it and the keys and clicks that drive it.
//!
//!     ┌───────────────────────────────────────────────────────┐
//!     │ Open File                                    42 items │  title
//!     │ ~/code/glyphwire/zoe                                  │  crumbs
//!     │ Places      │ Name                  Size  Modified    │  headings
//!     │ Home        │ ..                                      │
//!     │ glyphwire   │ extensions/                             │  body
//!     │ /           │ actions.zig        24.1 KB  2026-11-07  │
//!     │ Name [buf                         ] [ All files ▾ ]   │  footer
//!     │ Enter open · Backspace up · Tab places · Esc cancel   │
//!     └───────────────────────────────────────────────────────┘
//!
//! Five layers, created together so they stack: the frame (nine-patch
//! and shadow, as `popupframe.Chrome` does it), the three header rows,
//! the places column, the listing (client scroll, for the host's
//! scrollbar and wheel), and the two footer rows. The places column
//! goes away when the window is too narrow for both.
//!
//! **What stays with the caller**, as with the finder popup: what the
//! dialog is for (the title, the mode, the filters and places it is
//! opened with) and what a picked path means. `key`, `text` and `click`
//! return `.accept` with the path, after which the dialog is closed;
//! the caller routes every key, typed text and click to it while
//! `isOpen()` and calls `render` whenever `dirty`.
//!
//! **Keys.** Typed text goes to the name field (`filepicker.zig` says
//! what it does there). Up/Down and the page keys move whichever column
//! has focus; Tab / Shift+Tab move focus between the list, the places
//! and the filter. Enter acts on the focused column, Ctrl+Enter picks a
//! highlighted folder outright when picking folders, Backspace on an
//! empty field and Alt+Up go up a level, Alt+H (or Ctrl+H) shows hidden
//! files, Ctrl+L puts the folder's path in the field to edit, and Escape
//! cancels. The replace question takes `y` / `n` (Enter / Escape).

const std = @import("std");
const glyphwire = @import("glyphwire");
const popupframe = @import("popupframe.zig");
const lineedit = @import("lineedit.zig");
const homepath = @import("homepath.zig");
const names = @import("names.zig");
const format = @import("format.zig");
const filepicker = @import("filepicker.zig");

pub const Picker = filepicker.Picker;
pub const Options = filepicker.Options;
pub const Filter = filepicker.Filter;
pub const Place = filepicker.Place;
pub const Mode = filepicker.Mode;
pub const Rect = popupframe.Rect;

const Color = glyphwire.Color;
const Batch = glyphwire.Client.Batch;
const TextOpts = glyphwire.Client.TextOpts;

pub const header_rows: usize = 3;
pub const footer_rows: usize = 2;

pub const Style = struct {
    frame_style: []const u8 = "panel",
    /// The flat background when the host has no `frame_style`.
    bg: Color = .role(.popup_bg),
    title_bg: Color = .role(.finder_header_bg),
    title_fg: Color = .role(.finder_header_fg),
    text_fg: Color = .role(.fg),
    dim_fg: Color = .role(.fg_dim),
    dir_fg: Color = .role(.dir),
    selected_bg: Color = .role(.finder_selected_bg),
    selected_fg: Color = .role(.finder_selected_fg),
    /// The highlight in a column without focus.
    inactive_bg: Color = .role(.list_cursor_inactive_bg),
    inactive_fg: Color = .role(.list_cursor_inactive_fg),
    input_bg: Color = .role(.input_bg),
    button_bg: Color = .role(.button_bg),
    button_focus_bg: Color = .role(.button_focus_bg),
    divider_fg: Color = .role(.divider),
    error_fg: Color = .role(.message_error),
    max_cols: usize = 110,
    max_rows: usize = 30,
    min_cols: usize = 40,
    min_rows: usize = 10,
};

/// Where each part of the dialog goes inside its content rect.
pub const Layout = struct {
    rect: Rect,
    body_rows: usize,
    /// 0 when the window is too narrow for a places column; else its
    /// width, divider included.
    places_cols: usize,
    list_cols: usize,
    /// Which of the listing's right-hand columns fit.
    show_size: bool,
    show_date: bool,
};

/// Below this the places column is dropped, so the names keep room.
pub const places_min_total: usize = 60;
const size_cols: usize = 10;
const date_cols: usize = 16;

/// The parts of a content rect `r`, or null when it has no room for a
/// single row of listing.
pub fn layout(r: Rect) ?Layout {
    if (r.rows < header_rows + footer_rows + 1 or r.cols < 20) return null;
    const places: usize = if (r.cols >= places_min_total) std.math.clamp(r.cols / 5, 14, 24) else 0;
    const list_cols = r.cols - places;
    return .{
        .rect = r,
        .body_rows = r.rows - header_rows - footer_rows,
        .places_cols = places,
        .list_cols = list_cols,
        .show_size = list_cols >= 34,
        .show_date = list_cols >= 34 + date_cols + 2,
    };
}

/// The style's sizes in `popupframe.Style`'s terms, for `placeRect`.
fn frameStyle(s: Style) popupframe.Style {
    return .{ .anchor = .center, .max_cols = s.max_cols, .max_rows = s.max_rows, .min_cols = s.min_cols, .min_rows = s.min_rows };
}

/// What a key, typed text or click came to.
pub const Result = union(enum) {
    handled,
    /// Cancelled; the dialog has closed itself.
    closed,
    /// The path picked, absolute and owned by the caller. The dialog
    /// has closed.
    accept: []u8,
};

/// One click target on the crumbs row: the folder the crumb names is
/// `dir[0..path_len]`.
const Crumb = struct { start: usize, end: usize, path_len: usize };
const max_crumbs = 64;

pub const Dialog = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    client: *glyphwire.Client,
    style: Style,
    frame_layer: glyphwire.LayerHandle,
    header_layer: glyphwire.LayerHandle,
    places_layer: glyphwire.LayerHandle,
    list_layer: glyphwire.LayerHandle,
    footer_layer: glyphwire.LayerHandle,
    frame_patch: ?glyphwire.NinePatchHandle,
    /// The name `frame_patch` was made from, copied (see
    /// `popupframe.Chrome.frame_name_buf`).
    frame_name_buf: [glyphwire.theme.Stored.max_name_len]u8 = undefined,
    frame_name_len: usize = 0,

    /// Non-null exactly while open.
    picker: ?Picker = null,
    title: []u8 = &.{},
    dirty: bool = false,

    /// Where it was last drawn, for clicks.
    placed: ?Layout = null,
    crumbs: [max_crumbs]Crumb = undefined,
    crumb_count: usize = 0,
    /// The filter box's columns on the footer's first row, when shown.
    filter_cols: ?struct { start: usize, end: usize } = null,

    /// Creates the layers, hidden. Call it where the dialog should
    /// stack: after everything it floats over.
    pub fn init(alloc: std.mem.Allocator, io: std.Io, client: *glyphwire.Client, style: Style) !Dialog {
        const frame_layer = try client.createLayer(style.min_cols + 2, style.min_rows + 2, 0);
        const frame_patch = createFrame(client, frame_layer, style);
        const header_layer = try client.createLayer(style.min_cols, header_rows, 0);
        const places_layer = try client.createLayer(1, 1, 0);
        const list_layer = try client.createLayer(style.min_cols, 1, 0);
        const footer_layer = try client.createLayer(style.min_cols, footer_rows, 0);
        const all_layers = [_]glyphwire.LayerHandle{ frame_layer, header_layer, places_layer, list_layer, footer_layer };
        for (all_layers) |l| try client.setLayerVisible(l, false);
        if (frame_patch != null) {
            try client.setLayerShadow(frame_layer, glyphwire.Shadow.dialog);
        } else {
            for (all_layers[1..]) |l| try client.setLayerBackground(l, style.bg);
        }
        try client.setLayerScrollMode(list_layer, .client);
        try client.setLayerScrollbars(list_layer, true, false);

        var d: Dialog = .{
            .alloc = alloc,
            .io = io,
            .client = client,
            .style = style,
            .frame_layer = frame_layer,
            .header_layer = header_layer,
            .places_layer = places_layer,
            .list_layer = list_layer,
            .footer_layer = footer_layer,
            .frame_patch = frame_patch,
        };
        d.rememberFrameName(style.frame_style);
        return d;
    }

    fn createFrame(client: *glyphwire.Client, layer: glyphwire.LayerHandle, style: Style) ?glyphwire.NinePatchHandle {
        return client.createNinePatch(layer, 0, 0, style.min_rows + 2, style.min_cols + 2, style.frame_style) catch |err| {
            std.log.warn("file dialog: no '{s}' nine-patch ({t}); drawing it flat", .{ style.frame_style, err });
            return null;
        };
    }

    fn rememberFrameName(self: *Dialog, name: []const u8) void {
        self.frame_name_len = @min(name.len, self.frame_name_buf.len);
        @memcpy(self.frame_name_buf[0..self.frame_name_len], name[0..self.frame_name_len]);
    }

    fn layers(self: *const Dialog) [5]glyphwire.LayerHandle {
        return .{ self.frame_layer, self.header_layer, self.places_layer, self.list_layer, self.footer_layer };
    }

    /// Restyles in place (a theme change); see `popupframe.Chrome.setStyle`.
    pub fn setStyle(self: *Dialog, style: Style) !void {
        const frame_changed = !std.mem.eql(u8, style.frame_style, self.frame_name_buf[0..self.frame_name_len]);
        self.style = style;
        if (frame_changed) {
            self.rememberFrameName(style.frame_style);
            if (self.frame_patch) |p| try self.client.destroyNinePatch(p);
            self.frame_patch = createFrame(self.client, self.frame_layer, style);
            try self.client.setLayerShadow(self.frame_layer, if (self.frame_patch != null) glyphwire.Shadow.dialog else null);
        }
        const flat_bg: ?Color = if (self.frame_patch == null) style.bg else null;
        for (self.layers()[1..]) |l| try self.client.setLayerBackground(l, flat_bg);
        self.dirty = self.isOpen();
    }

    pub fn deinit(self: *Dialog) void {
        if (self.picker) |*p| p.deinit();
        self.picker = null;
        self.alloc.free(self.title);
        self.title = &.{};
    }

    pub fn isOpen(self: *const Dialog) bool {
        return self.picker != null;
    }

    /// Opens on `opts` under `title`, replacing a dialog already open.
    pub fn open(self: *Dialog, title: []const u8, opts: Options) !void {
        var p = try Picker.init(self.alloc, self.io, opts);
        errdefer p.deinit();
        const owned = try self.alloc.dupe(u8, title);
        self.deinit();
        self.picker = p;
        self.title = owned;
        self.dirty = true;
    }

    /// The folder shown, borrowed; null when closed.
    pub fn dir(self: *const Dialog) ?[]const u8 {
        const p = if (self.picker) |*open_p| open_p else return null;
        return p.dir;
    }

    pub fn close(self: *Dialog) void {
        self.deinit();
        self.dirty = false;
        self.placed = null;
        for (self.layers()) |l| self.client.setLayerVisible(l, false) catch {};
    }

    fn finish(self: *Dialog, a: filepicker.Activation) Result {
        self.dirty = true;
        switch (a) {
            .accept => |path| {
                self.close();
                return .{ .accept = path };
            },
            .none, .confirm => return .handled,
        }
    }

    fn listRows(self: *const Dialog) usize {
        const l = self.placed orelse return 1;
        return @max(l.body_rows, 1);
    }

    pub fn key(self: *Dialog, k: glyphwire.KeyEvent) !Result {
        const p = if (self.picker) |*open_p| open_p else return .handled;
        const m = k.mods;
        const rows = self.listRows();
        self.dirty = true;

        // The replace question takes Enter and Escape here; `y` and `n`
        // come as text (so neither types into whatever is behind once
        // the dialog has closed).
        if (p.pending_replace != null) {
            if (k.key == .enter or k.key == .kp_enter) {
                return if (p.confirmReplace()) |path| self.finish(.{ .accept = path }) else .handled;
            }
            if (k.key == .escape or (m.ctrl and k.key == .c)) p.cancelReplace();
            return .handled;
        }
        if (k.key == .escape or (m.ctrl and k.key == .c)) {
            self.close();
            return .closed;
        }
        p.clearMessage();

        if (k.key == .tab) {
            p.cycleFocus(!m.shift);
            return .handled;
        }
        if ((m.alt or m.ctrl) and k.key == .h) {
            p.toggleHidden();
            return .handled;
        }
        if (m.alt and k.key == .up) {
            _ = p.goUp();
            return .handled;
        }
        if (m.ctrl and k.key == .l) {
            const with_slash = try std.fmt.allocPrint(self.alloc, "{s}{s}", .{ p.dir, if (std.mem.endsWith(u8, p.dir, "/")) "" else "/" });
            defer self.alloc.free(with_slash);
            try p.name.setText(self.alloc, with_slash);
            p.nameEdited();
            return .handled;
        }

        const enter = k.key == .enter or k.key == .kp_enter;
        const step: ?isize = if (k.key == .up or (m.ctrl and k.key == .p))
            -1
        else if (k.key == .down or (m.ctrl and k.key == .n))
            1
        else if (k.key == .page_up)
            -@as(isize, @intCast(rows))
        else if (k.key == .page_down)
            @as(isize, @intCast(rows))
        else
            null;

        switch (p.focus) {
            .places => {
                if (step) |d| {
                    p.movePlace(d);
                    return .handled;
                }
                if (enter) {
                    _ = p.goToPlace(p.place_cursor);
                    p.focus = .list;
                    return .handled;
                }
            },
            .filter => {
                if (step) |d| {
                    p.cycleFilter(if (d < 0) -1 else 1);
                    return .handled;
                }
                // Not Space: it comes as typed text too, and would land
                // in the name field.
                if (enter) {
                    p.focus = .list;
                    return .handled;
                }
            },
            .list => {
                if (step) |d| {
                    p.moveCursor(d);
                    p.follow(rows);
                    return .handled;
                }
                if (enter) {
                    const a = try p.activate(m.ctrl);
                    p.follow(rows);
                    return self.finish(a);
                }
                // The ends of the list when the field has nothing to
                // move through.
                if (p.name.isEmpty() and (k.key == .home or k.key == .end)) {
                    p.moveCursor(if (k.key == .home) -@as(isize, @intCast(p.shownCount())) else @as(isize, @intCast(p.shownCount())));
                    p.follow(rows);
                    return .handled;
                }
            },
        }
        if (k.key == .backspace and !m.ctrl and p.name.isEmpty()) {
            _ = p.goUp();
            p.follow(rows);
            return .handled;
        }
        switch (p.name.handleKey(k.key, m)) {
            .edited => {
                p.nameEdited();
                p.follow(rows);
            },
            .moved, .ignored, .submit, .cancel => {},
        }
        return .handled;
    }

    /// Typed characters and a paste: the name field, or the answer to
    /// the replace question.
    pub fn text(self: *Dialog, t: []const u8) !Result {
        const p = if (self.picker) |*open_p| open_p else return .handled;
        self.dirty = true;
        if (p.pending_replace != null) {
            if (std.ascii.eqlIgnoreCase(t, "y")) {
                return if (p.confirmReplace()) |path| self.finish(.{ .accept = path }) else .handled;
            }
            if (std.ascii.eqlIgnoreCase(t, "n")) p.cancelReplace();
            return .handled;
        }
        p.clearMessage();
        if (try p.name.insert(self.alloc, t)) {
            p.nameEdited();
            p.follow(self.listRows());
        }
        return .handled;
    }

    /// A left press, `clicks` from the host's click count: a crumb goes
    /// to that folder, a place to its folder, a row is highlighted (and
    /// opened on a double click), the filter box steps to the next
    /// filter, and outside the dialog cancels it.
    pub fn click(self: *Dialog, cell: glyphwire.CellPos, clicks: u8) !Result {
        const p = if (self.picker) |*open_p| open_p else return .handled;
        const l = self.placed orelse return .handled;
        const r = l.rect;
        const outline = if (self.frame_patch != null) popupframe.frameRect(r) orelse r else r;
        if (!outline.contains(cell)) {
            self.close();
            return .closed;
        }
        if (!r.contains(cell)) return .handled;
        self.dirty = true;
        if (p.pending_replace != null) return .handled;
        p.clearMessage();
        const row = cell.row - r.row;
        const col = cell.col - r.col;

        if (row == 1) {
            for (self.crumbs[0..self.crumb_count]) |c| {
                if (col >= c.start and col < c.end) {
                    const target = try self.alloc.dupe(u8, p.dir[0..c.path_len]);
                    defer self.alloc.free(target);
                    _ = p.setDir(target);
                    break;
                }
            }
            return .handled;
        }
        const body0 = header_rows;
        if (row >= body0 and row < body0 + l.body_rows) {
            const i = row - body0;
            if (col < l.places_cols) {
                if (i < p.places.len) {
                    _ = p.goToPlace(i);
                    p.focus = .list;
                }
                return .handled;
            }
            const index = p.list.top + i;
            if (index >= p.shownCount()) return .handled;
            p.focus = .list;
            p.setCursor(index);
            if (clicks >= 2) {
                const a = try p.activate(false);
                p.follow(l.body_rows);
                return self.finish(a);
            }
            return .handled;
        }
        if (row == body0 + l.body_rows) {
            if (self.filter_cols) |fc| {
                if (col >= fc.start and col < fc.end) p.cycleFilter(1);
            }
        }
        return .handled;
    }

    /// A `scroll_offset` event. True when it was the listing's.
    pub fn scrolled(self: *Dialog, so: glyphwire.ScrollOffsetEvent) bool {
        if (so.layer != self.list_layer) return false;
        if (self.picker) |*p| {
            p.list.scrollTo(so.row, self.listRows(), p.shownCount());
            self.dirty = true;
        }
        return true;
    }

    // ── Drawing ─────────────────────────────────────────────────────────

    /// Places and draws the dialog centred in `area`, into `b`. With no
    /// room for it everything is hidden and it stays open, so a bigger
    /// window brings it back.
    pub fn render(self: *Dialog, b: *Batch, area: Rect) !void {
        self.dirty = false;
        const p = if (self.picker) |*open_p| open_p else return;
        const r = popupframe.placeRect(area, frameStyle(self.style));
        const l = layout(r) orelse {
            self.placed = null;
            for (self.layers()) |ly| try b.setLayerVisible(ly, false);
            return;
        };
        self.placed = l;

        try b.setLayerSize(self.header_layer, r.cols, header_rows);
        try b.setLayerCellPosition(self.header_layer, r.row, r.col);
        try b.setLayerSize(self.places_layer, @max(l.places_cols, 1), l.body_rows);
        try b.setLayerCellPosition(self.places_layer, r.row + header_rows, r.col);
        try b.setLayerSize(self.list_layer, l.list_cols, l.body_rows);
        try b.setLayerCellPosition(self.list_layer, r.row + header_rows, r.col + l.places_cols);
        try b.setLayerSize(self.footer_layer, r.cols, footer_rows);
        try b.setLayerCellPosition(self.footer_layer, r.row + header_rows + l.body_rows, r.col);
        const frame = if (self.frame_patch != null) popupframe.frameRect(r) else null;
        if (frame) |fr| {
            try b.setLayerSize(self.frame_layer, fr.cols, fr.rows);
            try b.setLayerCellPosition(self.frame_layer, fr.row, fr.col);
            try b.updateNinePatch(self.frame_patch.?, .{ .rows = fr.rows, .cols = fr.cols });
        }
        try b.setLayerVisible(self.frame_layer, frame != null);
        try b.setLayerVisible(self.header_layer, true);
        try b.setLayerVisible(self.places_layer, l.places_cols > 0);
        try b.setLayerVisible(self.list_layer, true);
        try b.setLayerVisible(self.footer_layer, true);

        p.clampScroll(l.body_rows);
        try self.renderHeader(b, p, l);
        if (l.places_cols > 0) try self.renderPlaces(b, p, l);
        try self.renderList(b, p, l);
        try self.renderFooter(b, p, l);
        try b.setLayerContentExtent(self.list_layer, l.list_cols, p.shownCount());
        try b.setLayerScrollOffset(self.list_layer, p.list.top, 0);
    }

    fn renderHeader(self: *Dialog, b: *Batch, p: *const Picker, l: Layout) !void {
        const s = self.style;
        const cols = l.rect.cols;
        const opts: TextOpts = .{ .layer = self.header_layer, .col = 0, .max_cols = cols, .pad = true };

        // Title bar: the caller's title, and the count and the hidden
        // state on the right.
        var right_buf: [64]u8 = undefined;
        const real = p.shownCount() - syntheticCount(p);
        const right = std.fmt.bufPrint(&right_buf, "{s}{d} item{s} ", .{
            if (p.show_hidden) "hidden shown · " else "",
            real,
            if (real == 1) "" else "s",
        }) catch "";
        const right_w = @min(glyphwire.stringWidth(right), cols);
        try b.writeSpans(&.{ .{ .text = " " }, .{ .text = self.title } }, withRow(withColors(opts, s.title_fg, s.title_bg), 0, cols - right_w));
        try b.writeText(right, .{ .layer = self.header_layer, .row = 0, .col = cols - right_w, .fg = s.title_fg, .bg = s.title_bg, .max_cols = right_w });

        try self.renderCrumbs(b, p, cols);

        // Column headings.
        if (l.places_cols > 0) {
            try b.writeText(" Places", withRow(withFg(opts, s.dim_fg), 2, l.places_cols - 1));
            try b.writeText("\u{2502}", .{ .layer = self.header_layer, .row = 2, .col = l.places_cols - 1, .fg = s.divider_fg });
        }
        try self.writeColumns(b, .{ .layer = self.header_layer, .row = 2, .col = l.places_cols, .fg = s.dim_fg, .max_cols = l.list_cols, .pad = true }, l, " Name", "Size", "Modified", s.dim_fg, s.dim_fg);
    }

    /// The folder as clickable crumbs: `~` or `/` first, then each name,
    /// the last one bright. Cut from the left behind a `…/` when it
    /// doesn't fit.
    fn renderCrumbs(self: *Dialog, b: *Batch, p: *const Picker, cols: usize) !void {
        const s = self.style;
        self.crumb_count = 0;
        // The crumbs' text and the folder each names, before placing.
        var crumb_names: [max_crumbs][]const u8 = undefined;
        var lens: [max_crumbs]usize = undefined;
        var n: usize = 0;
        var rest_start: usize = 1;
        if (p.home) |h| {
            if (h.len > 1 and std.mem.startsWith(u8, p.dir, h) and (p.dir.len == h.len or p.dir[h.len] == '/')) {
                crumb_names[0] = "~";
                lens[0] = h.len;
                n = 1;
                rest_start = h.len + 1;
            }
        }
        if (n == 0) {
            crumb_names[0] = "/";
            lens[0] = 1;
            n = 1;
        }
        if (rest_start < p.dir.len) {
            var it = std.mem.tokenizeScalar(u8, p.dir[rest_start..], '/');
            while (it.next()) |part| {
                if (n == max_crumbs) break;
                crumb_names[n] = part;
                lens[n] = @intFromPtr(part.ptr) - @intFromPtr(p.dir.ptr) + part.len;
                n += 1;
            }
        }
        // `/` is its own separator; every other crumb is followed by one.
        const sepAfter = struct {
            fn f(name: []const u8) []const u8 {
                return if (std.mem.eql(u8, name, "/")) "" else "/";
            }
        }.f;
        var first: usize = 0;
        const room = cols -| 2;
        while (first + 1 < n) {
            var w: usize = if (first > 0) 2 else 0; // `…/`
            for (crumb_names[first..n], first..) |name, i| {
                w += glyphwire.stringWidth(name);
                if (i + 1 < n) w += sepAfter(name).len;
            }
            if (w <= room) break;
            first += 1;
        }

        try b.clear(.{ .layer = self.header_layer, .row = 1, .rows = 1 });
        var col: usize = 1;
        if (first > 0) {
            try b.writeText("\u{2026}/", .{ .layer = self.header_layer, .row = 1, .col = col, .fg = s.dim_fg });
            col += 2;
        }
        for (crumb_names[first..n], first..) |name, i| {
            if (col >= cols) break;
            const last = i + 1 == n;
            const w = glyphwire.stringWidth(name);
            try b.writeText(name, .{ .layer = self.header_layer, .row = 1, .col = col, .fg = if (last) s.text_fg else s.dir_fg, .max_cols = cols - col });
            self.crumbs[self.crumb_count] = .{ .start = col, .end = col + w, .path_len = lens[i] };
            self.crumb_count += 1;
            col += w;
            if (!last and col < cols) {
                const sep = sepAfter(name);
                if (sep.len > 0) try b.writeText(sep, .{ .layer = self.header_layer, .row = 1, .col = col, .fg = s.dim_fg });
                col += sep.len;
            }
        }
    }

    fn renderPlaces(self: *Dialog, b: *Batch, p: *const Picker, l: Layout) !void {
        const s = self.style;
        const w = l.places_cols - 1;
        try b.clear(.{ .layer = self.places_layer });
        const current = p.currentPlace();
        for (0..l.body_rows) |i| {
            if (i < p.places.len) {
                const focused = p.focus == .places and i == p.place_cursor;
                const here = current != null and current.? == i;
                const fg = if (focused) s.selected_fg else if (here) s.inactive_fg else s.text_fg;
                const bg: ?Color = if (focused) s.selected_bg else if (here) s.inactive_bg else null;
                var fit_buf: [std.fs.max_path_bytes]u8 = undefined;
                try b.writeSpans(&.{ .{ .text = " " }, .{ .text = names.fit(&fit_buf, p.places[i].label, w -| 1) } }, .{ .layer = self.places_layer, .row = i, .col = 0, .fg = fg, .bg = bg, .max_cols = w, .pad = true });
            }
            try b.writeText("\u{2502}", .{ .layer = self.places_layer, .row = i, .col = w, .fg = s.divider_fg });
        }
    }

    fn renderList(self: *Dialog, b: *Batch, p: *const Picker, l: Layout) !void {
        const s = self.style;
        try b.clear(.{ .layer = self.list_layer });
        if (p.shownCount() == syntheticCount(p) and l.body_rows > p.shownCount()) {
            const note = if (p.name.isEmpty() or p.mode == .save_file) "  (nothing here)" else "  (no matches)";
            try b.writeText(note, .{ .layer = self.list_layer, .row = p.shownCount(), .col = 0, .fg = s.dim_fg, .max_cols = l.list_cols });
        }
        for (0..l.body_rows) |i| {
            const index = p.list.top + i;
            const e = p.shownAt(index) orelse break;
            const is_sel = index == p.list.selected;
            const focused = p.focus == .list;
            const name_fg: Color = if (is_sel and focused) s.selected_fg else if (is_sel) s.inactive_fg else switch (e.kind) {
                .dir, .up, .here => s.dir_fg,
                .file => s.text_fg,
            };
            const bg: ?Color = if (is_sel) (if (focused) s.selected_bg else s.inactive_bg) else null;
            const detail_fg = if (is_sel and focused) s.selected_fg else s.dim_fg;

            var name_buf: [std.fs.max_name_bytes + 32]u8 = undefined;
            const shown_name = switch (e.kind) {
                .here => " .  (this folder)",
                .up => " ..",
                .dir => std.fmt.bufPrint(&name_buf, " {s}/", .{e.name}) catch e.name,
                .file => std.fmt.bufPrint(&name_buf, " {s}", .{e.name}) catch e.name,
            };
            var size_buf: [24]u8 = undefined;
            var date_buf: [24]u8 = undefined;
            const size = if (e.kind == .file) format.formatSize(&size_buf, e.size, false) else "";
            const date = if (e.isSynthetic()) "" else format.formatTimestamp(&date_buf, e.mtime_sec);
            try self.writeColumns(b, .{ .layer = self.list_layer, .row = i, .col = 0, .fg = name_fg, .bg = bg, .max_cols = l.list_cols, .pad = true }, l, shown_name, size, date, name_fg, detail_fg);
        }
    }

    /// A listing row (or the headings): the name, then the size and the
    /// date right-aligned in their columns when they fit.
    fn writeColumns(self: *Dialog, b: *Batch, opts: TextOpts, l: Layout, name: []const u8, size: []const u8, date: []const u8, name_fg: Color, detail_fg: Color) !void {
        _ = self;
        const right_w: usize = (if (l.show_size) size_cols + 1 else 0) + (if (l.show_date) date_cols + 2 else 0);
        const name_w = l.list_cols -| right_w;
        var fit_buf: [std.fs.max_name_bytes + 40]u8 = undefined;
        try b.writeText(names.fit(&fit_buf, name, name_w), withFg(withMax(opts, name_w), name_fg));
        var col = opts.col.? + name_w;
        if (l.show_size) {
            const w = @min(glyphwire.stringWidth(size), size_cols);
            try b.writeText(size, .{ .layer = opts.layer, .row = opts.row, .col = col + size_cols - w, .fg = detail_fg, .bg = opts.bg, .max_cols = w });
            try padCells(b, opts, col, size_cols - w);
            try padCells(b, opts, col + size_cols, 1);
            col += size_cols + 1;
        }
        if (l.show_date) {
            try padCells(b, opts, col, 1);
            try b.writeText(date, .{ .layer = opts.layer, .row = opts.row, .col = col + 1, .fg = detail_fg, .bg = opts.bg, .max_cols = date_cols + 1, .pad = true });
        }
    }

    fn renderFooter(self: *Dialog, b: *Batch, p: *const Picker, l: Layout) !void {
        const s = self.style;
        const cols = l.rect.cols;
        try b.clear(.{ .layer = self.footer_layer });

        // Row 0: the label, the field and the filter box.
        const label = if (p.mode == .pick_dir) " Folder " else " Name ";
        var filter_w: usize = 0;
        self.filter_cols = null;
        var filter_buf: [128]u8 = undefined;
        if (p.filters.len >= 2) {
            const f = p.filter();
            const box = std.fmt.bufPrint(&filter_buf, " {s} \u{25be} ", .{f.label}) catch " \u{25be} ";
            filter_w = @min(glyphwire.stringWidth(box), cols / 2);
            const start = cols - filter_w - 1;
            self.filter_cols = .{ .start = start, .end = start + filter_w };
            const fbg = if (p.focus == .filter) s.button_focus_bg else s.button_bg;
            try b.writeText(box, .{ .layer = self.footer_layer, .row = 0, .col = start, .fg = s.text_fg, .bg = fbg, .max_cols = filter_w, .pad = true });
        }
        try b.writeText(label, .{ .layer = self.footer_layer, .row = 0, .col = 0, .fg = s.dim_fg });
        const field_col = label.len;
        const field_w = (cols -| field_col) -| (if (filter_w > 0) filter_w + 2 else 1);
        try self.drawField(b, &p.name, field_col, field_w);

        // Row 1: the question, a message, or what the keys do.
        if (p.pending_replace) |path| {
            try b.writeSpans(&.{
                .{ .text = " Replace " },
                .{ .text = std.fs.path.basename(path), .fg = s.text_fg },
                .{ .text = "? y/n" },
            }, .{ .layer = self.footer_layer, .row = 1, .col = 0, .fg = s.error_fg, .max_cols = cols, .pad = true });
        } else if (p.message.text()) |msg| {
            try b.writeSpans(&.{ .{ .text = " " }, .{ .text = msg } }, .{ .layer = self.footer_layer, .row = 1, .col = 0, .fg = s.error_fg, .max_cols = cols, .pad = true });
        } else {
            const hint = switch (p.mode) {
                .open_file => " Enter open \u{00b7} Backspace up \u{00b7} Tab places/filter \u{00b7} Alt+H hidden \u{00b7} Esc cancel",
                .save_file => " Enter save \u{00b7} Backspace up \u{00b7} Tab places/filter \u{00b7} Alt+H hidden \u{00b7} Esc cancel",
                .pick_dir => " Enter go in \u{00b7} Enter on . or Ctrl+Enter picks \u{00b7} Backspace up \u{00b7} Tab places \u{00b7} Esc cancel",
            };
            try b.writeText(hint, .{ .layer = self.footer_layer, .row = 1, .col = 0, .fg = s.dim_fg, .max_cols = cols, .pad = true });
        }
    }

    /// The name field on the footer's first row, scrolled so the caret
    /// shows, with a drawn caret (as `popupframe.Chrome.drawQuery`).
    fn drawField(self: *Dialog, b: *Batch, field: *const lineedit.LineEdit, col: usize, w: usize) !void {
        const s = self.style;
        if (w == 0) return;
        const t = field.text();
        const caret_col = field.caretCol();
        const skip = if (caret_col + 1 > w) caret_col + 1 - w else 0;
        const start = lineedit.offsetAtCol(t, 0, skip);
        const shown_skip = lineedit.displayCol(t, start);
        try b.writeText(t[start..], .{ .layer = self.footer_layer, .row = 0, .col = col, .fg = s.text_fg, .bg = s.input_bg, .max_cols = w, .pad = true });
        const at = col + caret_col - shown_skip;
        if (at < col + w) {
            const under = if (field.caret < t.len) t[field.caret..lineedit.nextBoundary(t, field.caret)] else " ";
            try b.writeText(under, .{ .layer = self.footer_layer, .row = 0, .col = at, .fg = s.input_bg, .bg = s.text_fg });
        }
    }
};

/// The `.` and `..` rows among those shown.
fn syntheticCount(p: *const Picker) usize {
    var n: usize = 0;
    for (0..p.shownCount()) |i| {
        if (p.shownAt(i).?.isSynthetic()) n += 1 else break;
    }
    return n;
}

fn padCells(b: *Batch, opts: TextOpts, col: usize, n: usize) !void {
    if (n == 0) return;
    try b.writeText("", .{ .layer = opts.layer, .row = opts.row, .col = col, .bg = opts.bg, .max_cols = n, .pad = true });
}

fn withFg(opts: TextOpts, fg: Color) TextOpts {
    var o = opts;
    o.fg = fg;
    return o;
}

fn withColors(opts: TextOpts, fg: Color, bg: Color) TextOpts {
    var o = opts;
    o.fg = fg;
    o.bg = bg;
    return o;
}

fn withRow(opts: TextOpts, row: usize, max_cols: usize) TextOpts {
    var o = opts;
    o.row = row;
    o.max_cols = max_cols;
    return o;
}

fn withMax(opts: TextOpts, max_cols: usize) TextOpts {
    var o = opts;
    o.max_cols = max_cols;
    return o;
}
