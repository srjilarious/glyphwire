// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! Find in files, the popup (Ctrl+Shift+F): a pattern line over a list of
//! hits on the left and the highlighted file around the selected hit on
//! the right, Telescope-style. The searching is `zoe/grepsearch.zig`'s
//! and the wiring into `Ui` is `zoe/grepglue.zig`'s; this is the view and
//! its state.
//!
//! The frame, the pattern line and the list are `applib/popupframe.zig`'s
//! `Chrome`, as for the finder and the palette. The list layer is then
//! narrowed to the left part of the popup and a fourth layer, the
//! preview, takes the rest: one more layer than the other list popups,
//! rather than a second popup beside the first, so the two move, resize
//! and close as one.
//!
//! The preview reads the hit's file once per file, CRLF stripped like a
//! buffer's (`fileformat.stripCr`), and parses it with a highlighter of
//! its own, so moving between hits in one file only repaints. Its rows
//! are cut by `previewRuns`, which is pure and tested.

const std = @import("std");
const names = @import("applib").names;
const glyphwire = @import("glyphwire");
const applib = @import("applib");
const popupframe = applib.popupframe;
const lineedit = applib.lineedit;
const syntax = applib.syntax;
const fileformat = @import("fileformat.zig");
const grepsearch = @import("grepsearch.zig");
const rg = grepsearch.rg;

const Color = glyphwire.Color;
const role = Color.role;
const Batch = glyphwire.Client.Batch;
const ClientSpan = glyphwire.client.Client.Span;

pub const Rect = popupframe.Rect;
pub const Outcome = popupframe.Outcome;

/// The pattern line.
pub const header_rows: usize = 1;

/// A file bigger than this isn't previewed: reading and parsing it on
/// every selection change would be felt.
const max_preview_bytes: usize = 4 << 20;

/// Cells a tab takes in the preview: the editor's default stop.
const preview_tab_width: usize = 4;

/// Larger than the other list popups -- it has a file to show beside
/// the list -- and shrunk to fit by `popupframe.placeRect` like them.
pub fn style(base: popupframe.Style) popupframe.Style {
    var s = base;
    s.anchor = .center;
    s.max_cols = 220;
    s.max_rows = 48;
    s.min_cols = 48;
    s.min_rows = 8;
    s.empty_text = "No matches";
    return s;
}

/// What the right end of the pattern line says.
pub const State = enum {
    /// No pattern yet.
    idle,
    /// The pattern changed and the debounce hasn't run it yet, or ripgrep
    /// is still going.
    searching,
    done,
    /// Stopped at `grepsearch.max_hits`.
    truncated,
    /// `rg` isn't installed (or couldn't be started).
    missing,
};

/// What the popup needs from zoe to highlight a preview, handed to
/// `render` rather than kept: the registry and the theme can change
/// while the popup is up.
pub const Highlighting = struct {
    registry: ?*syntax.Registry,
    langs: []const syntax.LangDef,
    theme: syntax.Theme,
};

pub const Popup = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    client: *glyphwire.Client,
    chrome: popupframe.Chrome,
    preview_layer: glyphwire.LayerHandle,

    is_open: bool = false,
    dirty: bool = false,
    query: lineedit.LineEdit,
    opts: grepsearch.Options = .{},
    results: grepsearch.Results = .{},
    state: State = .idle,
    selected: usize = 0,
    /// The list's top visible row.
    top: usize = 0,
    /// Where ripgrep ran, owned: what list paths are shown relative to.
    cwd: []u8 = &.{},
    /// The list's width at the last render, for clicks.
    list_cols: usize = 0,

    /// The previewed file: its path (owned, as the list has it), its text
    /// with `\n` line breaks (owned), and where each line starts.
    pv_path: ?[]u8 = null,
    pv_text: []u8 = &.{},
    pv_starts: std.ArrayList(usize) = .empty,
    /// The file couldn't be read, or is too big or binary: the preview
    /// says so instead.
    pv_note: ?[]const u8 = null,
    /// The preview's highlighter, made on first use and dropped on a theme
    /// change; `pv_parsed` is whether it holds `pv_text`'s tree.
    pv_hl: ?syntax.Highlighter = null,
    pv_parsed: bool = false,
    pv_spans: std.ArrayList(syntax.Span) = .empty,

    pub fn init(alloc: std.mem.Allocator, io: std.Io, client: *glyphwire.Client, s: popupframe.Style) !Popup {
        var chrome = try popupframe.Chrome.init(client, style(s), header_rows);
        errdefer chrome.hide();
        // After the chrome, so it stacks over the frame.
        const preview = try client.createLayer(s.min_cols, 1, 0);
        try client.setLayerVisible(preview, false);
        try client.setLayerBackground(preview, role(.bg));
        return .{
            .alloc = alloc,
            .io = io,
            .client = client,
            .chrome = chrome,
            .preview_layer = preview,
            .query = try lineedit.LineEdit.init(alloc, ""),
        };
    }

    pub fn deinit(self: *Popup) void {
        self.query.deinit(self.alloc);
        self.results.deinit(self.alloc);
        if (self.cwd.len > 0) self.alloc.free(self.cwd);
        self.dropPreview();
        self.pv_starts.deinit(self.alloc);
        self.pv_spans.deinit(self.alloc);
        if (self.pv_hl) |*h| h.deinit();
    }

    pub fn setStyle(self: *Popup, s: popupframe.Style) !void {
        try self.chrome.setStyle(style(s));
        // The highlighter's colours are the old theme's.
        if (self.pv_hl) |*h| h.deinit();
        self.pv_hl = null;
        self.pv_parsed = false;
        self.dirty = self.is_open;
    }

    pub fn isOpen(self: *const Popup) bool {
        return self.is_open;
    }

    /// Shows the popup, searching from `cwd` (copied). The last pattern,
    /// its results and its options are kept from the time before, the way
    /// VS Code's search view keeps them; Ctrl+U clears the pattern.
    pub fn open(self: *Popup, cwd: []const u8) !void {
        const owned = try self.alloc.dupe(u8, cwd);
        if (self.cwd.len > 0) self.alloc.free(self.cwd);
        self.cwd = owned;
        self.is_open = true;
        self.dirty = true;
    }

    pub fn close(self: *Popup) void {
        self.is_open = false;
        self.dirty = false;
        self.chrome.hide();
        self.client.setLayerVisible(self.preview_layer, false) catch {};
        // The file can change before the next open; the list can wait.
        self.dropPreview();
    }

    /// A fresh run for the current pattern is about to start: the old
    /// results go.
    pub fn reset(self: *Popup) void {
        self.results.clear(self.alloc);
        self.selected = 0;
        self.top = 0;
        self.state = if (self.query.isEmpty()) .idle else .searching;
        self.dirty = true;
    }

    /// Adds what a run published. The selection stays where it was.
    pub fn addResults(self: *Popup, files: []const rg.FileHits) !void {
        try self.results.append(self.alloc, files);
        self.dirty = true;
    }

    /// The selected hit's path and 0-based line and byte column, for
    /// opening it. Borrowed until the results change.
    pub const Target = struct { path: []const u8, line: u32, column: u32 };

    pub fn target(self: *const Popup) ?Target {
        const h = self.results.hit(self.selected) orelse return null;
        const col: u32 = if (h.line.submatches.len > 0) @intCast(h.line.submatches[0].start) else 0;
        return .{ .path = h.path, .line = @intCast(h.line.number -| 1), .column = col };
    }

    // ── Input ──────────────────────────────────────────────────────

    /// What a key did, beyond redrawing.
    pub const KeyResult = enum {
        none,
        cancel,
        accept,
        /// The pattern changed: search again after the debounce.
        edited,
        /// An option changed: search again now.
        options,
    };

    /// Escape / Ctrl+C close, Enter opens the hit, Up/Down (Ctrl+P /
    /// Ctrl+N) and the page keys move, Alt+R toggles regex / literal and
    /// Alt+C steps the case mode; everything else edits the pattern.
    pub fn key(self: *Popup, k: glyphwire.KeyEvent) KeyResult {
        const rows = @max(self.chrome.list_rows, 1);
        if (k.key == .escape or (k.mods.ctrl and k.key == .c)) return .cancel;
        if (k.key == .enter or k.key == .kp_enter) return if (self.results.count() > 0) .accept else .none;
        if (k.mods.alt and !k.mods.ctrl) {
            if (k.key == .r) {
                self.opts.fixed = !self.opts.fixed;
                self.dirty = true;
                return .options;
            }
            if (k.key == .c) {
                self.opts.case = self.opts.case.next();
                self.dirty = true;
                return .options;
            }
        }
        const step: ?isize = if (k.key == .up or (k.mods.ctrl and k.key == .p))
            -1
        else if (k.key == .down or (k.mods.ctrl and k.key == .n))
            1
        else if (k.key == .page_up)
            -@as(isize, @intCast(rows))
        else if (k.key == .page_down)
            @as(isize, @intCast(rows))
        else
            null;
        if (step) |d| {
            self.moveCursor(d);
            return .none;
        }
        return switch (self.query.handleKey(k.key, k.mods)) {
            .edited => blk: {
                self.dirty = true;
                break :blk .edited;
            },
            .moved => blk: {
                self.dirty = true;
                break :blk .none;
            },
            .ignored, .submit, .cancel => .none,
        };
    }

    /// Typed text goes into the pattern. True when it changed.
    pub fn text(self: *Popup, t: []const u8) !bool {
        if (!try self.query.insert(self.alloc, t)) return false;
        self.dirty = true;
        return true;
    }

    pub fn moveCursor(self: *Popup, delta: isize) void {
        const n = self.results.count();
        if (n == 0) return;
        const cur: isize = @intCast(self.selected);
        self.selected = @intCast(std.math.clamp(cur + delta, 0, @as(isize, @intCast(n - 1))));
        self.follow();
        self.dirty = true;
    }

    /// Scrolls the list so the selection is on it.
    fn follow(self: *Popup) void {
        const rows = @max(self.chrome.list_rows, 1);
        if (self.selected < self.top) self.top = self.selected;
        if (self.selected >= self.top + rows) self.top = self.selected + 1 - rows;
    }

    /// A left press: a list row selects and opens it, the pattern line
    /// and the preview do nothing, and outside closes the popup.
    pub fn click(self: *Popup, cell: glyphwire.CellPos) Outcome {
        switch (self.chrome.hit(cell)) {
            .outside => return .closed,
            .chrome => return .handled,
            .row => |i| {
                const r = self.chrome.rect;
                // Right of the list is the preview.
                if (cell.col >= r.col + self.list_cols) return .handled;
                const row = self.top + i;
                if (row >= self.results.count()) return .handled;
                self.selected = row;
                self.dirty = true;
                return .accept;
            },
        }
    }

    /// A wheel or a scrollbar drag over the list. True when it was this
    /// popup's.
    pub fn scrolled(self: *Popup, so: glyphwire.ScrollOffsetEvent) bool {
        if (!self.chrome.isList(so.layer)) return false;
        const rows = @max(self.chrome.list_rows, 1);
        self.top = @min(so.row, self.results.count() -| rows);
        self.dirty = true;
        return true;
    }

    // ── Drawing ────────────────────────────────────────────────────

    pub fn render(self: *Popup, b: *Batch, area: Rect, hl: Highlighting) !void {
        self.dirty = false;
        if (!self.is_open) return;
        if (!try self.chrome.place(b, area, null)) {
            try b.setLayerVisible(self.preview_layer, false);
            return;
        }
        const r = self.chrome.rect;
        const list_rows = self.chrome.list_rows;
        // Two fifths for the list, the rest for the file; the list keeps
        // room for a path and a few words, the preview for some code.
        self.list_cols = std.math.clamp(r.cols * 2 / 5, @min(28, r.cols), r.cols -| 20);
        const pv_cols = r.cols - self.list_cols;
        try b.setLayerSize(self.chrome.list_layer, self.list_cols, list_rows);
        try b.setLayerSize(self.preview_layer, pv_cols, list_rows);
        try b.setLayerCellPosition(self.preview_layer, r.row + header_rows, r.col + self.list_cols);
        try b.setLayerVisible(self.preview_layer, pv_cols > 0);

        try self.renderHeader(b);
        try self.renderList(b, list_rows);
        if (pv_cols > 0) try self.renderPreview(b, pv_cols, list_rows, hl);
    }

    fn renderHeader(self: *Popup, b: *Batch) !void {
        const s = self.chrome.style;
        try b.clear(.{ .layer = self.chrome.header_layer });
        var buf: [96]u8 = undefined;
        const mode = if (self.opts.fixed) "literal" else "regex";
        const note = switch (self.state) {
            .idle => std.fmt.bufPrint(&buf, " {s} · {s}  Alt+R Alt+C ", .{ mode, self.opts.case.label() }),
            .searching => std.fmt.bufPrint(&buf, " searching… {d} · {s} · {s} ", .{ self.results.count(), mode, self.opts.case.label() }),
            .done => std.fmt.bufPrint(&buf, " {d} match{s} · {s} · {s} ", .{ self.results.count(), if (self.results.count() == 1) "" else "es", mode, self.opts.case.label() }),
            .truncated => std.fmt.bufPrint(&buf, " first {d} matches · {s} · {s} ", .{ self.results.count(), mode, self.opts.case.label() }),
            .missing => std.fmt.bufPrint(&buf, " rg not found: install ripgrep ", .{}),
        } catch "";
        const fg = if (self.state == .missing) role(.message_error) else s.dim_fg;
        const used = try self.chrome.drawRight(b, 0, note, fg, null);
        try self.chrome.drawQuery(b, 0, &self.query, self.chrome.rect.cols -| used);
    }

    fn renderList(self: *Popup, b: *Batch, rows: usize) !void {
        const s = self.chrome.style;
        const layer = self.chrome.list_layer;
        const n = self.results.count();
        try b.setLayerContentExtent(layer, self.list_cols, n);
        try b.setLayerScrollOffset(layer, self.top, 0);
        if (n == 0) {
            if (self.state == .idle or self.state == .searching) {
                try b.clear(.{ .layer = layer });
                return;
            }
            return self.chrome.drawEmpty(b);
        }
        try b.clear(.{ .layer = layer });

        var runs: std.ArrayList(ClientSpan) = .empty;
        defer runs.deinit(self.alloc);
        var label: std.ArrayList(u8) = .empty;
        defer label.deinit(self.alloc);
        var row: usize = 0;
        while (row < rows and self.top + row < n) : (row += 1) {
            const i = self.top + row;
            const h = self.results.hit(i).?;
            const selected = i == self.selected;
            const bg: ?Color = if (selected) s.selected_bg else null;
            const fg = if (selected) s.selected_fg else s.text_fg;

            label.clearRetainingCapacity();
            // At most half the row, so the matched line always shows.
            var fit_buf: [std.fs.max_path_bytes]u8 = undefined;
            const path = names.fit(&fit_buf, displayPath(h.path, self.cwd), self.list_cols / 2);
            try label.print(self.alloc, "{s}:{d} ", .{ path, h.line.number });
            runs.clearRetainingCapacity();
            try runs.append(self.alloc, .{ .text = label.items, .fg = s.dim_fg });
            // The line without its indentation, its matches marked.
            const t = h.line.text;
            var lead: usize = 0;
            while (lead < t.len and t[lead] == ' ') lead += 1;
            var at = lead;
            for (h.line.submatches) |m| {
                if (m.end <= at) continue;
                const start = @max(m.start, at);
                if (start > at) try runs.append(self.alloc, .{ .text = t[at..start], .fg = fg });
                try runs.append(self.alloc, .{ .text = t[start..m.end], .fg = role(.match), .bg = role(.match_bg) });
                at = m.end;
            }
            if (at < t.len) try runs.append(self.alloc, .{ .text = t[at..], .fg = fg });
            // On screen row `row`, not `top + row`: the list layer scrolls
            // in `client` mode, where the host only reports the offset and
            // the grid itself never moves.
            try b.writeSpans(runs.items, .{
                .layer = layer,
                .row = row,
                .col = 0,
                .fg = fg,
                .bg = bg,
                .max_cols = self.list_cols,
                .pad = true,
            });
        }
    }

    fn renderPreview(self: *Popup, b: *Batch, cols: usize, rows: usize, hl: Highlighting) !void {
        const layer = self.preview_layer;
        try b.clear(.{ .layer = layer });
        // The divider down the left edge.
        for (0..rows) |y| {
            try b.writeText("│", .{ .layer = layer, .row = y, .col = 0, .fg = role(.border) });
        }
        const h = self.results.hit(self.selected) orelse return;
        self.loadPreview(h.path, hl);
        if (self.pv_note) |note| {
            try b.writeText(note, .{ .layer = layer, .row = 0, .col = 2, .fg = role(.fg_dim), .max_cols = cols -| 2 });
            return;
        }
        const lines = self.pv_starts.items.len;
        if (lines == 0) return;
        const hit_line: usize = @min(@as(usize, @intCast(h.line.number -| 1)), lines - 1);
        // The hit a third of the way down: more of what follows it than
        // of what led up to it.
        const first = @min(hit_line -| rows / 3, lines -| rows);
        // The gutter is as wide as the last number on screen.
        const digits = std.fmt.count("{d}", .{@min(first + rows, lines)});

        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        var runs: std.ArrayList(ClientSpan) = .empty;
        defer runs.deinit(self.alloc);
        for (0..rows) |y| {
            const ln = first + y;
            if (ln >= lines) break;
            _ = arena.reset(.retain_capacity);
            const a = arena.allocator();
            const start = self.pv_starts.items[ln];
            const end = if (ln + 1 < lines) self.pv_starts.items[ln + 1] - 1 else self.pv_text.len;
            const line = self.pv_text[start..end];
            const is_hit = ln == hit_line;

            runs.clearRetainingCapacity();
            const gutter = try std.fmt.allocPrint(a, " {[n]d: >[w]} ", .{ .n = ln + 1, .w = digits });
            try runs.append(self.alloc, .{ .text = gutter, .fg = if (is_hit) role(.fg_strong) else role(.fg_dim) });
            const spans = self.previewSpans(start, end);
            try previewRuns(self.alloc, a, line, spans, if (is_hit) h.line.submatches else &.{}, preview_tab_width, role(.fg), role(.match_bg), &runs);
            try b.writeSpans(runs.items, .{
                .layer = layer,
                .row = y,
                .col = 1,
                .fg = role(.fg),
                .bg = if (is_hit) role(.selection_bg) else null,
                .max_cols = cols -| 1,
                .pad = true,
            });
        }
    }

    // ── The previewed file ─────────────────────────────────────────

    fn dropPreview(self: *Popup) void {
        if (self.pv_path) |p| self.alloc.free(p);
        self.pv_path = null;
        if (self.pv_text.len > 0) self.alloc.free(self.pv_text);
        self.pv_text = &.{};
        self.pv_starts.clearRetainingCapacity();
        self.pv_note = null;
        // The tree points into the text just freed.
        if (self.pv_hl) |*h| h.clearLanguage();
        self.pv_parsed = false;
    }

    /// Reads and parses `path` unless it is the file already shown.
    fn loadPreview(self: *Popup, path: []const u8, hl: Highlighting) void {
        if (self.pv_path) |p| if (std.mem.eql(u8, p, path)) return;
        self.dropPreview();
        self.pv_path = self.alloc.dupe(u8, path) catch return;

        const full = std.fs.path.resolve(self.alloc, &.{ self.cwd, path }) catch return;
        defer self.alloc.free(full);
        const raw = std.Io.Dir.cwd().readFileAlloc(self.io, full, self.alloc, .limited(max_preview_bytes)) catch |err| {
            self.pv_note = if (err == error.StreamTooLong) "(too big to preview)" else "(can't read the file)";
            return;
        };
        if (applib.filetype.looksBinary(raw)) {
            self.alloc.free(raw);
            self.pv_note = "(not a text file)";
            return;
        }
        const stripped = fileformat.stripCr(self.alloc, raw) catch null;
        if (stripped) |s| {
            self.alloc.free(raw);
            self.pv_text = s;
        } else {
            self.pv_text = raw;
        }
        self.pv_starts.append(self.alloc, 0) catch return;
        for (self.pv_text, 0..) |c, i| {
            if (c == '\n' and i + 1 < self.pv_text.len) self.pv_starts.append(self.alloc, i + 1) catch return;
        }

        const lang = syntax.languageFor(hl.langs, full) orelse return;
        const reg = hl.registry orelse return;
        const grammar = reg.get(lang) orelse return;
        if (self.pv_hl == null) {
            self.pv_hl = syntax.Highlighter.init(self.alloc, hl.theme) catch return;
            // A preview is a glance; an embedded language's second
            // parse isn't worth it.
            self.pv_hl.?.configureInjections(reg, false);
        }
        const h = &self.pv_hl.?;
        h.setLanguage(lang, grammar) catch return;
        h.reparse(self.pv_text) catch return;
        self.pv_parsed = true;
    }

    /// The colour spans of bytes `[start, end)` of the previewed text,
    /// relative to `start`; none without a parse.
    fn previewSpans(self: *Popup, start: usize, end: usize) []const syntax.Span {
        if (!self.pv_parsed) return &.{};
        const h = &(self.pv_hl orelse return &.{});
        h.lineSpans(start, end, &self.pv_spans) catch return &.{};
        return self.pv_spans.items;
    }
};

/// `path` as the list shows it: relative to `cwd` when under it.
pub fn displayPath(path: []const u8, cwd: []const u8) []const u8 {
    if (cwd.len > 0 and path.len > cwd.len + 1 and std.mem.startsWith(u8, path, cwd) and path[cwd.len] == '/') {
        return path[cwd.len + 1 ..];
    }
    return path;
}

/// One preview row's text as client spans: `line` coloured by `spans`
/// (line-relative, sorted, what `Highlighter.lineSpans` gives) with
/// `default_fg` between them, the bytes in `matches` on `match_bg`,
/// tabs expanded to `tab_width` stops and other control bytes drawn as
/// spaces -- the grid would show them as cells of their own. `out` grows
/// with `gpa`; the text its spans point at is allocated from `arena`,
/// which must outlive them.
pub fn previewRuns(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    line: []const u8,
    spans: []const syntax.Span,
    matches: []const rg.Range,
    tab_width: usize,
    default_fg: Color,
    match_bg: Color,
    out: *std.ArrayList(ClientSpan),
) !void {
    var col: usize = 0;
    var at: usize = 0;
    while (at < line.len) {
        // The next boundary: a span's edge or a match's.
        var stop = line.len;
        for (spans) |s| {
            if (s.start > at) stop = @min(stop, s.start);
            if (s.end > at) stop = @min(stop, s.end);
        }
        for (matches) |m| {
            if (m.start > at) stop = @min(stop, m.start);
            if (m.end > at) stop = @min(stop, m.end);
        }
        const fg = colorAt(spans, at) orelse default_fg;
        const in_match = for (matches) |m| {
            if (at >= m.start and at < m.end) break true;
        } else false;

        var piece: std.ArrayList(u8) = .empty;
        for (line[at..stop]) |c| {
            if (c == '\t') {
                const n = tab_width - (col % tab_width);
                try piece.appendNTimes(arena, ' ', n);
                col += n;
            } else {
                try piece.append(arena, if (c < 0x20 or c == 0x7f) ' ' else c);
                // A UTF-8 continuation byte takes no cell of its own.
                if (c & 0xC0 != 0x80) col += 1;
            }
        }
        try out.append(gpa, .{ .text = piece.items, .fg = fg, .bg = if (in_match) match_bg else null });
        at = stop;
    }
}

fn colorAt(spans: []const syntax.Span, off: usize) ?Color {
    for (spans) |s| {
        if (off < s.start) return null;
        if (off < s.end) return s.color;
    }
    return null;
}
