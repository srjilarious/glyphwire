// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: MPL-2.0

//! Rewrapping a layer's text on a width change: `Layer.resize`'s path for
//! a layer with `reflow` on (`core.PropertyName.reflow`).
//!
//! The plain resize clips every row to the new width, so narrowing a
//! shell throws away the right-hand side of everything on screen and in
//! scrollback. Here the ring is instead read back as **logical lines** --
//! a row VT autowrap marked soft-wrapped (`core.LineJoin.wrap`) joined to
//! the row below it -- and each line is laid out again at the new width:
//! narrowing wraps a long line onto more rows, widening joins the rows
//! back up. Nothing is lost but what overflows the scrollback.
//!
//! Some rows aren't text that can be rewrapped, and are kept as one row
//! each, clipped or padded exactly as the plain resize would:
//!
//! - rows under a table or an outline -- all of them, scrollback
//!   included -- which are placed by row and hit-tested by column (a
//!   header click, a fold marker). Clipping them would lose what's past
//!   the new edge for good, so the context repaints each one from its own
//!   data after the rewrap (`Context.resizeLayer`): narrowed it's cut at
//!   the edge, widened again it's whole;
//! - rows holding scaled text, an image or an icon background, which
//!   span cells (and rows) as one picture;
//! - the reflow floor and everything below it (`core.Reflow.floor`): the
//!   region a client redraws itself after a resize.
//!
//! Placement starts from the plain resize's bottom-anchored model: the
//! last row of content (the cursor's, or anything written below it)
//! moves by the height change. Rows the rewrap *adds* then push it
//! further down, into the blank rows below it, and only once it reaches
//! the bottom does the top go into history -- so a half-empty screen
//! grows downward as text wraps. Rows it *removes* leave it where it is
//! and pull history down to fill the top, until history runs out and the
//! content has to move up instead. Blank rows below the content aren't
//! carried over as rows; they're just what's left.

const std = @import("std");
const core = @import("core.zig");

const Layer = core.Layer;
const Cell = core.Cell;

/// A run of old logical rows `first..last` (inclusive) laid out as one
/// line: a soft-wrapped chain, or a single `hard` row that is only
/// clipped. `new_first`/`new_rows` are where it landed.
const Line = struct {
    first: usize,
    last: usize,
    hard: bool,
    new_first: usize = 0,
    new_rows: usize = 0,
};

/// The old ring read by logical row: 0 is the oldest retained history
/// row, `history_len` the viewport's top.
const OldRows = struct {
    layer: *const Layer,
    oldest: usize,
    cap: usize,
    w: usize,

    fn at(self: OldRows, logical: usize) []const Cell {
        const phys = (self.oldest + logical) % self.cap;
        return self.layer.buf[phys * self.w ..][0..self.w];
    }
};

/// Rebuilds `layer`'s ring at `new_width` x `new_height`, rewrapping as
/// the file comment describes, and re-pins everything that tracks rows:
/// tables, outlines, the reflow floor and the primary cursor. Leaves the
/// rest of a resize (the alt screen, tab stops, the alt cursor's clamp,
/// the scroll offset) to `Layer.resize`. Only the new allocations can
/// fail, and on failure the layer is untouched.
pub fn rewrap(layer: *Layer, new_width: usize, new_height: usize) !void {
    const alloc = layer.alloc;
    const old_w = layer.width;
    const old_cap = layer.capacity();
    const hist: usize = layer.history_len;
    const meaningful = hist + layer.height;
    const oldest_phys = (layer.viewport_start + old_cap - hist) % old_cap;

    const row = OldRows{ .layer = layer, .oldest = oldest_phys, .cap = old_cap, .w = old_w };

    // The primary cursor -- the one that indexes the ring. While the alt
    // screen is up that's the stashed one.
    const primary: *core.Cursor = if (layer.vt.on_alt) &layer.vt.stashed_cursor else &layer.cursor;
    const cur_l: usize = hist + @min(primary.row, layer.height - 1);
    const cur_col: usize = @min(primary.col, old_w);

    const hard = try alloc.alloc(bool, meaningful);
    defer alloc.free(hard);
    markHardRows(layer, hard, row);

    // Content ends at the cursor's row or the last row with anything on
    // it, whichever is lower; a table or outline counts even where it
    // painted blanks.
    var content_end: usize = cur_l;
    {
        var l = meaningful;
        while (l > content_end + 1) {
            l -= 1;
            if (!rowIsBlank(row.at(l))) {
                content_end = l;
                break;
            }
        }
        const pinned_end = pinnedEnd(layer, hist);
        if (pinned_end) |e| content_end = @max(content_end, @min(e, meaningful - 1));
    }

    // Group the rows into lines.
    var lines: std.ArrayList(Line) = .empty;
    defer lines.deinit(alloc);
    const line_of = try alloc.alloc(u32, content_end + 1);
    defer alloc.free(line_of);
    {
        var l: usize = 0;
        while (l <= content_end) {
            const idx: u32 = @intCast(lines.items.len);
            if (hard[l]) {
                try lines.append(alloc, .{ .first = l, .last = l, .hard = true });
                line_of[l] = idx;
                l += 1;
                continue;
            }
            var last = l;
            while (last < content_end and !hard[last + 1] and isSoftWrapped(row.at(last))) last += 1;
            try lines.append(alloc, .{ .first = l, .last = last, .hard = false });
            for (l..last + 1) |k| line_of[k] = idx;
            l = last + 1;
        }
    }

    // Lay every line out at the new width.
    var out: std.ArrayList(Cell) = .empty;
    defer out.deinit(alloc);
    var cur_new: ?core.Cursor = null;
    for (lines.items) |*line| {
        line.new_first = out.items.len / new_width;
        const has_cursor = cur_l >= line.first and cur_l <= line.last;
        if (line.hard) {
            const dst = try appendRow(alloc, &out, new_width);
            const n = @min(old_w, new_width);
            @memcpy(dst[0..n], row.at(line.first)[0..n]);
            if (has_cursor) cur_new = .{ .row = line.new_first, .col = cur_col };
        } else {
            const pos = try layoutLine(alloc, &out, row, line.*, new_width, if (has_cursor) (cur_l - line.first) * old_w + cur_col else null);
            if (pos) |p| cur_new = p;
        }
        line.new_rows = out.items.len / new_width - line.new_first;
    }
    const n_new = out.items.len / new_width;

    // Where the content's last row lands in the new viewport (see the
    // file comment), and from it how many rows sit above the viewport.
    const dh = @as(i64, @intCast(new_height)) - @as(i64, @intCast(layer.height));
    const end_live_old = @as(i64, @intCast(content_end)) - @as(i64, @intCast(hist));
    const grown = @as(i64, @intCast(n_new)) - @as(i64, @intCast(content_end + 1));
    // Where the plain resize would put it, then: rows gained push it down
    // (into the blank rows below, before anything scrolls off the top);
    // rows lost leave it there and pull history down to fill in, until
    // history runs out and it has to follow the content up.
    const plain = end_live_old + dh;
    const end_live_new = std.math.clamp(
        @max(plain + grown, @min(plain, @as(i64, @intCast(n_new)) - 1)),
        0,
        @as(i64, @intCast(new_height - 1)),
    );
    // New logical row `j` sits at live row `j - above`. Negative when the
    // content doesn't reach the top: blank rows above it.
    const above = @as(i64, @intCast(n_new)) - 1 - end_live_new;

    const sb: i64 = @intCast(layer.scrollback_rows);
    const new_cap = new_height + layer.scrollback_rows;
    const new_buf = try alloc.alloc(Cell, new_width * new_cap);
    for (new_buf) |*c| c.* = .{};
    for (0..n_new) |j| {
        const live = @as(i64, @intCast(j)) - above;
        if (live < -sb) continue; // overflowed the scrollback
        const phys: usize = @intCast(sb + live);
        @memcpy(new_buf[phys * new_width ..][0..new_width], out.items[j * new_width ..][0..new_width]);
    }

    // Re-pin by row. A pin's old live row is logical `live + hist`; it
    // comes out at `mapRow(...) - above`.
    const map = RowMap{ .lines = lines.items, .line_of = line_of, .old_w = old_w, .new_w = new_width, .n_new = n_new };
    const hist_i: i64 = @intCast(hist);
    if (layer.tables.count() > 0) {
        var it = layer.tables.valueIterator();
        while (it.next()) |t| t.top_live = map.map(t.top_live + hist_i) - above;
    }
    if (layer.outlines.count() > 0) {
        var it = layer.outlines.valueIterator();
        while (it.next()) |o| o.top_live = map.map(o.top_live + hist_i) - above;
    }
    if (layer.reflow_floor) |f| layer.reflow_floor = map.map(f + hist_i) - above;
    // A view scrolled back into history stays on what it was showing: the
    // row at its top (live row `-view_scroll`) is re-pinned like a table,
    // so the rewrap doesn't jump the reader somewhere else. At the tail
    // (0) it stays at the tail.
    var new_view: i64 = 0;
    if (layer.view_scroll > 0) {
        const top_old = hist_i - @as(i64, @intCast(layer.view_scroll));
        new_view = above - map.map(top_old);
    }

    const c = cur_new orelse core.Cursor{ .row = 0, .col = 0 };
    const cur_live = @as(i64, @intCast(c.row)) - above;
    primary.row = if (cur_live < 0) 0 else @intCast(cur_live);
    primary.col = c.col;

    alloc.free(layer.buf);
    layer.buf = new_buf;
    layer.width = new_width;
    layer.height = new_height;
    layer.viewport_start = layer.scrollback_rows;
    layer.history_len = @intCast(std.math.clamp(above, 0, sb));
    layer.view_scroll = @intCast(std.math.clamp(new_view, 0, @as(i64, @intCast(layer.history_len))));
}

/// Old logical row -> new logical row. Inside a soft line, the row its
/// first cell lands on (ignoring the odd row a wide glyph's padding adds);
/// past the content, the same distance past the new content; before the
/// oldest retained row (a pin already scrolled out), unchanged.
const RowMap = struct {
    lines: []const Line,
    line_of: []const u32,
    old_w: usize,
    new_w: usize,
    n_new: usize,

    fn map(self: RowMap, l: i64) i64 {
        if (l < 0) return l;
        const lu: usize = @intCast(l);
        if (lu >= self.line_of.len) return @as(i64, @intCast(self.n_new)) + (l - @as(i64, @intCast(self.line_of.len)));
        const line = self.lines[self.line_of[lu]];
        if (line.hard) return @intCast(line.new_first);
        const off = (lu - line.first) * self.old_w / self.new_w;
        return @intCast(line.new_first + @min(off, line.new_rows - 1));
    }
};

/// Lays one soft line out at `new_w`, appending its rows to `out`, and
/// returns where the cell at `cursor_off` (its index in the line's old
/// cells, laid end to end) went, if asked.
///
/// The line's cells are copied through to the end of its last glyph (or
/// the cursor, if that's further), then on to the end of whatever row
/// that leaves us on, so a coloured row's background still reaches the
/// edge; trailing blanks never make a row of their own. A wide glyph that
/// would straddle the new edge moves to the next row and leaves a blank,
/// as autowrap does. Every row but the last is marked soft-wrapped.
fn layoutLine(
    alloc: std.mem.Allocator,
    out: *std.ArrayList(Cell),
    row: OldRows,
    line: Line,
    new_w: usize,
    cursor_off: ?usize,
) !?core.Cursor {
    const old_w = row.w;
    const src_len = (line.last - line.first + 1) * old_w;
    const tail = row.at(line.last);
    var limit = (line.last - line.first) * old_w + glyphEnd(tail);
    // Far enough to reach the cursor too. Not one past it: a cursor that
    // ends up exactly at a row's end stays there, in the pending-wrap
    // spot, rather than opening a row of its own.
    if (cursor_off) |c| limit = @max(limit, c);
    limit = @min(limit, src_len);

    var dst = try appendRow(alloc, out, new_w);
    var dst_row = out.items.len / new_w - 1;
    var col: usize = 0;
    var cur: ?core.Cursor = null;
    var i: usize = 0;
    while (i < src_len) {
        if (col >= new_w) {
            if (i >= limit) break;
            dst[new_w - 1].line_join = .wrap;
            dst = try appendRow(alloc, out, new_w);
            dst_row += 1;
            col = 0;
        }
        var c = row.at(line.first + i / old_w)[i % old_w];
        if (c.wide == .wide_lead and col + 2 > new_w and new_w >= 2) {
            col = new_w; // leave the blank, wrap at the top of the loop
            continue;
        }
        if (cursor_off != null and i == cursor_off.?) cur = .{ .row = dst_row, .col = col };
        // The old wrap marks are recomputed from the new layout.
        if (c.line_join == .wrap) c.line_join = .newline;
        dst[col] = c;
        col += 1;
        i += 1;
    }
    // The cursor sat at or past the end of what was laid out: right after
    // it, which is `new_w` (the pending-wrap spot) when that row is full.
    if (cursor_off != null and cur == null) cur = .{ .row = dst_row, .col = col };
    return cur;
}

fn appendRow(alloc: std.mem.Allocator, out: *std.ArrayList(Cell), w: usize) ![]Cell {
    const start = out.items.len;
    try out.appendNTimes(alloc, .{}, w);
    return out.items[start..][0..w];
}

/// One past the row's last visible glyph (its spacer included for a wide
/// one), 0 for a row of blanks.
fn glyphEnd(cells: []const Cell) usize {
    var i = cells.len;
    while (i > 0) {
        i -= 1;
        const c = cells[i];
        if (c.wide == .wide_spacer) return i + 1;
        const g = c.grapheme();
        if (g.len == 0 or (g.len == 1 and g[0] == ' ')) continue;
        return if (c.wide == .wide_lead) @min(i + 2, cells.len) else i + 1;
    }
    return 0;
}

fn isSoftWrapped(cells: []const Cell) bool {
    return cells.len > 0 and cells[cells.len - 1].line_join == .wrap;
}

/// Nothing written: no glyph, the default background, no metadata.
fn rowIsBlank(cells: []const Cell) bool {
    for (cells) |c| {
        if (c.grapheme_len != 0 or c.wide != .narrow or c.metadata_id != null or c.fg_icon != null) return false;
        if (!std.meta.eql(c.style.bg, core.default_style.bg)) return false;
    }
    return true;
}

/// Whether a row holds something drawn across cells as one piece --
/// scaled text, an image or icon background -- that rewrapping would cut.
fn rowIsPicture(cells: []const Cell) bool {
    for (cells) |c| {
        if (c.text_scale != .x1 or c.under_scaled != 0) return true;
        switch (c.style.bg) {
            .color => {},
            .image, .icon => return true,
        }
    }
    return false;
}

/// Fills `hard[l]` for every logical row: see the file comment's list.
fn markHardRows(layer: *const Layer, hard: []bool, row: OldRows) void {
    const hist: i64 = @intCast(layer.history_len);
    for (hard, 0..) |*h, l| h.* = rowIsPicture(row.at(l));
    if (layer.reflow_floor) |f| markRange(hard, f + hist, @intCast(hard.len));
    if (layer.tables.count() > 0) {
        var it = layer.tables.valueIterator();
        while (it.next()) |t| markRange(hard, t.top_live + hist, t.top_live + hist + @as(i64, @intCast(t.span_rows)));
    }
    if (layer.outlines.count() > 0) {
        var it = layer.outlines.valueIterator();
        while (it.next()) |o| markRange(hard, o.top_live + hist, o.top_live + hist + @as(i64, @intCast(o.visibleRows())));
    }
}

/// Marks logical rows `from..to` (exclusive), clamped to the ring.
fn markRange(hard: []bool, from: i64, to: i64) void {
    const lo: usize = @intCast(std.math.clamp(from, 0, @as(i64, @intCast(hard.len))));
    const hi: usize = @intCast(std.math.clamp(to, 0, @as(i64, @intCast(hard.len))));
    if (lo < hi) @memset(hard[lo..hi], true);
}

/// The last logical row any table or outline paints, or null for none.
fn pinnedEnd(layer: *const Layer, hist: usize) ?usize {
    const hist_i: i64 = @intCast(hist);
    var end: ?i64 = null;
    if (layer.tables.count() > 0) {
        var it = layer.tables.valueIterator();
        while (it.next()) |t| if (t.span_rows > 0) {
            const e = t.top_live + hist_i + @as(i64, @intCast(t.span_rows)) - 1;
            end = if (end) |x| @max(x, e) else e;
        };
    }
    if (layer.outlines.count() > 0) {
        var it = layer.outlines.valueIterator();
        while (it.next()) |o| {
            const n = o.visibleRows();
            if (n > 0) {
                const e = o.top_live + hist_i + @as(i64, @intCast(n)) - 1;
                end = if (end) |x| @max(x, e) else e;
            }
        }
    }
    const e = end orelse return null;
    return if (e < 0) null else @intCast(e);
}
