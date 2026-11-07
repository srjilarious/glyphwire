// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! The hover popup (`K`, or the `hover` action): asking the language
//! server about the word under the cursor, turning its markdown reply
//! into lines (`hover.zig`) with each code block coloured once, and
//! drawing it against the caret. A keystroke takes it down; Escape only
//! does that, so it doesn't also leave insert mode.

const std = @import("std");
const glyphwire = @import("glyphwire");
const syntax = @import("applib").syntax;
const hover_mod = @import("hover.zig");
const display = @import("display.zig");
const render_ui = @import("render.zig");
const buffer_mod = @import("buffer.zig");
const hover_max_cols = ui.hover_max_cols;
const hover_max_rows = ui.hover_max_rows;
const hover_shadow_rows = ui.hover_shadow_rows;
const role = glyphwire.Color.role;
const Color = glyphwire.Color;

const ui = @import("ui.zig");
const Ui = ui.Ui;
const Bounds = ui.Bounds;

/// An open hover popup: the reply cut into prose, rules and code lines
/// (`zoe/hover.zig`), with each code line's syntax colours worked out once
/// when the reply lands rather than on every redraw. `scroll` is the first
/// wrapped row shown, since a hover on a documented function easily runs
/// past the popup.
pub const Hover = struct {
    doc: hover_mod.Doc,
    /// One entry per `doc.lines`: the colour spans of a code line, empty for
    /// anything else (or for a block whose language has no grammar). In the
    /// doc's arena, so `doc.deinit` frees them.
    spans: []const []const syntax.Span,
    scroll: usize = 0,

    pub fn deinit(self: *Hover) void {
        self.doc.deinit();
    }
};

/// The popup's content while it is up, the request behind it, and the
/// highlighter its code blocks are coloured with.
pub const State = struct {
    /// The hover popup's content, non-null while it is up. Placed
    /// against the cursor like the finder is against the pane.
    content: ?Hover = null,
    /// The newest outstanding `hover` / `definition` request id. A reply
    /// carrying anything else is stale -- the user asked again, or moved on
    /// -- and is dropped rather than popping a popup for a cursor position
    /// that is two jumps old.
    request: ?i64 = null,
    /// The highlighter hover code blocks are coloured with: its own, since a
    /// buffer's is bound to that buffer's text and tree. Built on the first
    /// hover with a fenced block; its language is set per block and cleared
    /// again afterwards.
    hl: ?syntax.Highlighter = null,
};

/// A hover reply. A reply to a request that is no longer the newest is
/// dropped: the user asked again, or has moved on, and a popup for a
/// cursor position two jumps back is worse than none.
pub fn applyHover(self: *Ui, request_id: i64, text: ?[]const u8) void {
    const want = self.hover.request orelse return;
    if (request_id != want) return;
    self.hover.request = null;

    const t = text orelse {
        self.buf.ed.setStatus("No hover information", .{});
        self.status_dirty = true;
        return;
    };
    // Parsed into the doc's own arena, so nothing is borrowed from the
    // event, which frees `t` on return.
    var doc = hover_mod.parse(self.alloc, t) catch return;
    if (doc.lines.len == 0) {
        doc.deinit();
        self.buf.ed.setStatus("No hover information", .{});
        self.status_dirty = true;
        return;
    }
    const spans = highlightBlocks(self, &doc) catch {
        doc.deinit();
        return;
    };
    if (self.hover.content) |*h| h.deinit();
    self.hover.content = .{ .doc = doc, .spans = spans };
    self.popups.hover.dirty = true;
}

/// Colours every fenced block in a hover with the grammar its fence
/// names -- or, for a bare fence, the grammar of the buffer being
/// hovered, which is what a language server means by one. A block whose
/// language has no grammar installed stays plain; so does everything
/// when highlighting is off.
///
/// Each block is parsed on its own, as a tiny buffer, rather than as
/// part of the whole reply: a signature is a complete fragment in its
/// language, and the prose around it is not.
pub fn highlightBlocks(self: *Ui, doc: *hover_mod.Doc) ![]const []const syntax.Span {
    const a = doc.arena.allocator();
    const out = try a.alloc([]const syntax.Span, doc.lines.len);
    @memset(out, &.{});
    if (doc.blocks.len == 0) return out;

    const reg = if (self.langs.grammars) |*g| g else return out;
    const fallback: ?[]const u8 = if (self.buf.doc.hl) |*bh| bh.lang_name else null;
    if (self.hover.hl == null) {
        self.hover.hl = syntax.Highlighter.init(self.alloc, syntax.Theme.fromTheme(&self.th.theme)) catch return out;
        // No injections: a hover's code block is a signature, and a
        // grammar nested in one is not worth the second parse.
        self.hover.hl.?.configureInjections(reg, false);
    }
    const h = &self.hover.hl.?;
    // The language borrows the block's name out of the doc's arena, so
    // it must not outlive this call.
    defer h.clearLanguage();

    var scratch: std.ArrayList(syntax.Span) = .empty;
    defer scratch.deinit(self.alloc);
    for (doc.blocks) |b| {
        if (b.count == 0) continue;
        const lang = if (b.lang.len > 0) b.lang else fallback orelse continue;
        const grammar = reg.get(lang) orelse continue;
        h.setLanguage(lang, grammar) catch continue;

        const src = try doc.blockSource(self.alloc, b);
        defer self.alloc.free(src);
        var buf = try buffer_mod.Buffer.initFromText(self.alloc, src);
        defer buf.deinit();
        h.reparse(src) catch continue;

        for (b.first..b.first + b.count) |i| {
            const line = i - b.first;
            h.lineSpans(buf.lineStart(line), buf.lineEnd(line), &scratch) catch continue;
            out[i] = try a.dupe(syntax.Span, scratch.items);
        }
    }
    return out;
}

/// Where the hover popup goes: under the cursor when there is room
/// below it, above it otherwise -- so it never covers the identifier it
/// is describing. Clamped inside the buffer pane like `finderRect`.
/// `want_rows` counts the frame's two rows.
pub fn rect(self: *const Ui, want_rows: usize) Bounds {
    const b = self.grp.buffer_bounds;
    const cols = @min(hover_max_cols, b.cols);
    const rows = @min(@min(want_rows, hover_max_rows + 2), b.rows);

    // The caret's screen row as last drawn -- not `line - top_line`
    // once lines wrap.
    const cursor_row = b.row + self.paint.caret_at.row;
    // Below if it fits, else above; if neither fits (a two-row pane),
    // below and clipped by the clamp. Above leaves a row for the
    // shadow when there is one to spare, so it doesn't darken the very
    // line being described.
    const below = cursor_row + 1 + rows <= b.row + b.rows;
    const row = if (below)
        cursor_row + 1
    else if (cursor_row >= b.row + rows + hover_shadow_rows)
        cursor_row - rows - hover_shadow_rows
    else if (cursor_row >= b.row + rows)
        cursor_row - rows
    else
        b.row;

    // Left-aligned with the cursor's column, pulled back inside the
    // pane's right edge rather than hanging off it.
    const cursor_col = b.col + render_ui.gutterWidth(self);
    const col = @min(cursor_col, b.col + (b.cols -| cols));
    return .{ .row = row, .col = col, .cols = cols, .rows = rows };
}

/// Draws the hover popup, or hides its layer when there is none.
///
/// The reply arrives as markdown and is drawn as three kinds of row (see
/// `zoe/hover.zig`): fenced code in its grammar's colours on a darker
/// band, prose with the markdown punctuation taken off, and a `---` rule
/// as a line across. Headings, lists and emphasis are not styled -- that
/// is the `md/` renderer's job, and a bigger one than it looks, since it
/// draws into a layer of its own.
///
/// The panel is the `hover_panel_style` nine-patch over the whole layer:
/// its rounded border sits in the outer ring of cells, which nothing
/// writes to, and prose rows are transparent so its fill shows. The
/// layer's host-drawn shadow (set once in `init`) stands it off an
/// editor background of nearly its own colour. A `---` rule runs the
/// full width, so it meets the border on both sides.
pub fn render(self: *Ui, batch: *glyphwire.client.Client.Batch) !void {
    const h = if (self.hover.content) |*open| open else return hide(self, batch);

    // Wrapped to the popup's width first, so the height is the height of
    // what will actually be drawn rather than of the source text. Four
    // columns go to the frame and a one-cell margin inside it each side.
    const wrap_cols = @min(hover_max_cols, self.grp.buffer_bounds.cols) -| 4;
    if (wrap_cols == 0) return hide(self, batch);
    var rows: std.ArrayList(HoverRow) = .empty;
    defer rows.deinit(self.alloc);
    try wrapLines(self.alloc, &h.doc, wrap_cols, &rows);

    const r = rect(self, rows.items.len + 2);
    if (r.cols < 4 or r.rows < 3) return hide(self, batch);
    if (h.scroll >= rows.items.len) h.scroll = rows.items.len -| 1;

    try self.popups.hover.place(batch, .{ .row = r.row, .col = r.col, .rows = r.rows, .cols = r.cols });
    // A resize keeps whatever the old cells held, so the frame ring
    // (which is otherwise never written) is blanked every time.
    try batch.clear(.{ .layer = self.popups.hover.layer });

    // A rule's run: `cols` wide, so it crosses the frame cells and
    // meets the nine-patch's border at both edges.
    var hline: std.ArrayList(u8) = .empty;
    defer hline.deinit(self.alloc);
    for (0..r.cols) |_| try hline.appendSlice(self.alloc, "\u{2500}");

    var runs: std.ArrayList(glyphwire.client.Client.Span) = .empty;
    defer runs.deinit(self.alloc);
    const inner_rows = r.rows - 2;
    for (0..inner_rows) |i| {
        const row = i + 1;
        const idx = h.scroll + i;
        const hr: ?HoverRow = if (idx < rows.items.len) rows.items[idx] else null;
        const kind: hover_mod.Kind = if (hr) |x| h.doc.lines[x.line].kind else .prose;

        if (kind == .rule) {
            try batch.writeText(hline.items, .{
                .layer = self.popups.hover.layer,
                .row = row,
                .col = 0,
                .fg = role(.popup_border),
                .max_cols = r.cols,
                .selectable = false,
            });
            continue;
        }

        // Prose is transparent, so the panel is its background.
        const bg: ?Color = if (kind == .code) role(.popup_code_bg) else null;
        runs.clearRetainingCapacity();
        // The inner margin, in the row's own background so a code band
        // runs from frame to frame.
        try runs.append(self.alloc, .{ .text = " " });
        if (hr) |x| {
            const line = h.doc.lines[x.line];
            if (x.indent > 0) try runs.append(self.alloc, .{ .text = render_ui.spaces[0..@min(x.indent, render_ui.spaces.len)] });
            try render_ui.colorRuns(self.alloc, line.text, h.spans[x.line], x.start, x.end, role(.popup_fg), &runs);
        }
        // One padded write inside the frame: `pad` fills the rest,
        // right margin included, so a code band runs edge to edge
        // whatever the text length.
        try batch.writeSpans(runs.items, .{
            .layer = self.popups.hover.layer,
            .row = row,
            .col = 1,
            .fg = role(.popup_fg),
            .bg = bg,
            .max_cols = r.cols - 2,
            .pad = true,
        });
    }
    try self.popups.hover.show(batch);
}

pub fn hide(self: *Ui, batch: *glyphwire.client.Client.Batch) !void {
    try self.popups.hover.hide(batch);
}

/// Closes the popup. Returns whether there was one, so a key can be
/// swallowed by the closing (Escape) or fall through (anything else).
pub fn close(self: *Ui) bool {
    if (self.hover.content) |*h| {
        h.deinit();
        self.hover.content = null;
        self.popups.hover.dirty = true;
        return true;
    }
    return false;
}

/// One drawn row of the hover popup: bytes `[start, end)` of
/// `doc.lines[line]`, shown after `indent` blank cells.
pub const HoverRow = struct {
    line: usize,
    start: usize = 0,
    end: usize = 0,
    indent: usize = 0,
};

/// Cuts a hover doc into rows `cols` wide. A line keeps its leading
/// indentation on its first row, and its continuation rows are indented to
/// match, so wrapped code still lines up under the line it came from.
/// Wrapping is on render_ui.spaces (`WrapIterator`), code included: a long signature
/// is a list of parameters, and breaking between them reads better than
/// clipping it.
pub fn wrapLines(
    alloc: std.mem.Allocator,
    doc: *const hover_mod.Doc,
    cols: usize,
    out: *std.ArrayList(HoverRow),
) !void {
    for (doc.lines, 0..) |line, i| {
        if (line.kind == .rule or line.text.len == 0) {
            try out.append(alloc, .{ .line = i });
            continue;
        }
        var indent: usize = 0;
        while (indent < line.text.len and line.text[indent] == ' ') indent += 1;
        // Deep indentation gives up its alignment rather than the text.
        if (indent > cols / 2) indent = 0;
        const body = line.text[indent..];
        var wrap = glyphwire.WrapIterator.init(body, cols - indent);
        var first = true;
        while (wrap.next()) |piece| {
            const start = indent + (@intFromPtr(piece.ptr) - @intFromPtr(body.ptr));
            try out.append(alloc, .{
                .line = i,
                // The first row carries its own indentation in its bytes.
                .start = if (first) 0 else start,
                .end = start + piece.len,
                .indent = if (first) 0 else indent,
            });
            first = false;
        }
        // All render_ui.spaces: still a row.
        if (first) try out.append(alloc, .{ .line = i });
    }
}
