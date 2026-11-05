// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: MPL-2.0

//! Pixel geometry for the pane dividers' `"line"` style and the focused
//! pane's glow (`host.conf.lua`'s `pane_divider_style = "line"` and
//! `pane_focus_glow`).
//!
//! A `"line"` divider is a thin filled rect centred in its one-cell band,
//! rather than a box-drawing glyph. Where a band ends against a band
//! running the other way, its line is stretched to meet the other line,
//! so a `├` junction is drawn by the two lines overlapping instead of by
//! a glyph.
//!
//! The glow is a soft fade in the focus highlight's colour along each
//! side of the focused pane that has a divider, starting right against
//! that side's line: `outward` away from the pane, `inward` toward it.
//! It is built from 1px strips, each a little fainter than the one
//! before.
//!
//! Pure: `overlays.zig` hands in the band rects and the cell size and
//! draws what comes back, so the geometry has unit tests.

const std = @import("std");
const glyphwire = @import("glyphwire");
const geometry = @import("geometry.zig");
const dividers = @import("dividers.zig");

const CellRect = glyphwire.CellRect;
const RectPx = geometry.RectPx;

/// Which way the focused pane's glow fades from the line.
pub const Glow = enum { none, outward, inward };

pub const line_px_default: f32 = 1;
pub const line_px_min: f32 = 1;
pub const line_px_max: f32 = 8;

pub const glow_px_default: f32 = 6;
pub const glow_px_min: f32 = 1;
pub const glow_px_max: f32 = 32;

/// The glow's opacity against the line, before the fade.
pub const glow_peak_alpha: f32 = 0.55;

/// Cell size and window offset: what turns a `CellRect` into pixels.
/// `geometry.cellRectPx` reads the same from globals; this keeps the
/// module testable.
pub const Grid = struct {
    cell_w: f32,
    cell_h: f32,
    x: f32 = 0,
    y: f32 = 0,

    pub fn rectPx(self: Grid, r: CellRect) RectPx {
        return .{
            .x = self.x + @as(f32, @floatFromInt(r.col)) * self.cell_w,
            .y = self.y + @as(f32, @floatFromInt(r.row)) * self.cell_h,
            .w = @as(f32, @floatFromInt(r.cols)) * self.cell_w,
            .h = @as(f32, @floatFromInt(r.rows)) * self.cell_h,
        };
    }
};

/// Where a line `px` thick starts inside a span of `span` pixels to sit
/// centred in it, floored to a whole pixel so it stays crisp.
pub fn centred(span: f32, px: f32) f32 {
    return @floor((span - px) / 2);
}

/// The line drawn for one band, not yet stretched to meet its neighbours.
fn bareLine(band: dividers.Line, grid: Grid, px: f32) RectPx {
    const r = grid.rectPx(band.rect);
    return if (band.vertical)
        .{ .x = r.x + centred(r.w, px), .y = r.y, .w = px, .h = r.h }
    else
        .{ .x = r.x, .y = r.y + centred(r.h, px), .w = r.w, .h = px };
}

/// The band in `bands` covering cell `row`/`col`, or null.
fn bandAt(bands: []const dividers.Line, row: usize, col: usize) ?dividers.Line {
    for (bands) |b| {
        if (row >= b.rect.row and row < b.rect.row + b.rect.rows and
            col >= b.rect.col and col < b.rect.col + b.rect.cols) return b;
    }
    return null;
}

/// One line per band in `bands`, in the same order. A line whose end
/// touches a band running the other way is stretched across to the far
/// side of that band's line, so the two meet without a gap.
pub fn lines(
    alloc: std.mem.Allocator,
    bands: []const dividers.Line,
    grid: Grid,
    px: f32,
    out: *std.ArrayList(RectPx),
) !void {
    out.clearRetainingCapacity();
    for (bands) |b| {
        var l = bareLine(b, grid, px);
        const r = b.rect;
        if (b.vertical) {
            if (r.row > 0) {
                if (bandAt(bands, r.row - 1, r.col)) |n| if (!n.vertical) {
                    const top = bareLine(n, grid, px).y;
                    l.h += l.y - top;
                    l.y = top;
                };
            }
            if (bandAt(bands, r.row + r.rows, r.col)) |n| if (!n.vertical) {
                const nl = bareLine(n, grid, px);
                l.h = nl.y + nl.h - l.y;
            };
        } else {
            if (r.col > 0) {
                if (bandAt(bands, r.row, r.col - 1)) |n| if (n.vertical) {
                    const left = bareLine(n, grid, px).x;
                    l.w += l.x - left;
                    l.x = left;
                };
            }
            if (bandAt(bands, r.row, r.col + r.cols)) |n| if (n.vertical) {
                const nl = bareLine(n, grid, px);
                l.w = nl.x + nl.w - l.x;
            };
        }
        try out.append(alloc, l);
    }
}

/// The rect running along the outer edge of the lines all round `pane`
/// (as if every side had one): each side's line is its innermost
/// `px`. A line clipped to it is the part that borders the pane, the
/// focus highlight's stretch of it.
pub fn ring(pane: CellRect, grid: Grid, px: f32) RectPx {
    const p = grid.rectPx(pane);
    const in_w = centred(grid.cell_w, px);
    const in_h = centred(grid.cell_h, px);
    const left = p.x - grid.cell_w + in_w;
    const top = p.y - grid.cell_h + in_h;
    const right = p.x + p.w + in_w + px;
    const bottom = p.y + p.h + in_h + px;
    return .{ .x = left, .y = top, .w = right - left, .h = bottom - top };
}

/// `line` clipped to `area`, or null when they don't meet.
pub fn clip(line: RectPx, area: RectPx) ?RectPx {
    const c = geometry.intersect(line, area);
    if (c.w <= 0 or c.h <= 0) return null;
    return c;
}

/// One strip of the glow: a 1px-deep rect and how opaque it is, as a
/// fraction of the highlight colour's own alpha.
pub const Strip = struct {
    rect: RectPx,
    alpha: f32,
};

const Side = enum { top, bottom, left, right };

/// A stretch of one side of the pane that has a divider beside it, in
/// cells along that side.
const Segment = struct {
    side: Side,
    start: usize,
    end: usize,
};

/// How opaque the strip `i` pixels from the line is: full against it,
/// easing to nothing at `glow_px`.
pub fn falloff(i: f32, glow_px: f32) f32 {
    const t = std.math.clamp((i + 0.5) / glow_px, 0, 1);
    return glow_peak_alpha * (1 - t) * (1 - t);
}

/// Which side of `pane` the band `b` lies along, and the stretch of that
/// side it covers, or null for a band that doesn't border the pane.
fn segment(b: dividers.Line, pane: CellRect) ?Segment {
    const r = b.rect;
    if (b.vertical) {
        const start = @max(r.row, pane.row);
        const end = @min(r.row + r.rows, pane.row + pane.rows);
        if (start >= end) return null;
        if (r.col == pane.col + pane.cols) return .{ .side = .right, .start = start, .end = end };
        if (r.col + r.cols == pane.col) return .{ .side = .left, .start = start, .end = end };
    } else {
        const start = @max(r.col, pane.col);
        const end = @min(r.col + r.cols, pane.col + pane.cols);
        if (start >= end) return null;
        if (r.row == pane.row + pane.rows) return .{ .side = .bottom, .start = start, .end = end };
        if (r.row + r.rows == pane.row) return .{ .side = .top, .start = start, .end = end };
    }
    return null;
}

/// The glow round `pane`, as 1px strips, on each side that has a
/// divider in `bands`. It starts right against that side's line (see
/// `ring`), at its strongest, and fades away from it: `inward` toward
/// the pane, across the rest of the band and over the pane's edge,
/// `outward` past the line, over the band's far half and into the
/// neighbouring pane. Inward stops halfway across the pane.
///
/// Along its side a strip runs out to the lines of the neighbouring
/// sides where those glow too, so the glow follows the lines into the
/// corners. Inward strips along the top and bottom are mitred there, so
/// a corner isn't painted twice.
pub fn glow(
    alloc: std.mem.Allocator,
    bands: []const dividers.Line,
    pane: CellRect,
    grid: Grid,
    line_px: f32,
    dir: Glow,
    glow_px: f32,
    out: *std.ArrayList(Strip),
) !void {
    out.clearRetainingCapacity();
    if (dir == .none) return;
    const p = grid.rectPx(pane);
    // The rect inside the lines: each side's line lies just outside it.
    const r = ring(pane, grid, line_px);
    const in_l = r.x + line_px;
    const in_t = r.y + line_px;
    const in_r = r.x + r.w - line_px;
    const in_b = r.y + r.h - line_px;

    // Which sides glow at all, and whether a glowing left/right side
    // reaches the pane's top or bottom corner, for the mitre.
    var glows = struct { top: bool = false, bottom: bool = false, left: bool = false, right: bool = false }{};
    var corner = struct { tl: bool = false, tr: bool = false, bl: bool = false, br: bool = false }{};
    for (bands) |b| {
        const s = segment(b, pane) orelse continue;
        const at_top = s.start == pane.row;
        const at_bottom = s.end == pane.row + pane.rows;
        switch (s.side) {
            .top => glows.top = true,
            .bottom => glows.bottom = true,
            .left => {
                glows.left = true;
                corner.tl = corner.tl or at_top;
                corner.bl = corner.bl or at_bottom;
            },
            .right => {
                glows.right = true;
                corner.tr = corner.tr or at_top;
                corner.br = corner.br or at_bottom;
            },
        }
    }

    for (bands) |b| {
        const s = segment(b, pane) orelse continue;
        const vertical_side = s.side == .left or s.side == .right;
        const depth_limit: f32 = switch (dir) {
            .outward => glow_px,
            .inward => if (vertical_side) @floor((in_r - in_l) / 2) else @floor((in_b - in_t) / 2),
            .none => unreachable,
        };
        const depth: usize = @intFromFloat(@max(0, @min(@ceil(glow_px), depth_limit)));

        // The strip's extent along its side: the segment's cells, out to
        // the neighbouring sides' lines at a pane corner they glow along,
        // or to the pane's own edge where they don't.
        const at_lo = if (vertical_side) s.start == pane.row else s.start == pane.col;
        const at_hi = if (vertical_side) s.end == pane.row + pane.rows else s.end == pane.col + pane.cols;
        const lo_glows = if (vertical_side) glows.top else glows.left;
        const hi_glows = if (vertical_side) glows.bottom else glows.right;
        const cell = if (vertical_side) grid.cell_h else grid.cell_w;
        const base = if (vertical_side) grid.y else grid.x;
        var along0 = base + @as(f32, @floatFromInt(s.start)) * cell;
        var along1 = base + @as(f32, @floatFromInt(s.end)) * cell;
        if (at_lo) along0 = if (lo_glows) (if (vertical_side) in_t else in_l) else (if (vertical_side) p.y else p.x);
        if (at_hi) along1 = if (hi_glows) (if (vertical_side) in_b else in_r) else (if (vertical_side) p.y + p.h else p.x + p.w);

        for (0..depth) |i_usize| {
            const i: f32 = @floatFromInt(i_usize);
            const a = falloff(i, glow_px);
            if (a <= 0) break;
            var lo = along0;
            var hi = along1;
            if (dir == .inward and !vertical_side) {
                const left_glows = if (s.side == .top) corner.tl else corner.bl;
                const right_glows = if (s.side == .top) corner.tr else corner.br;
                if (at_lo and left_glows) lo += i + 1;
                if (at_hi and right_glows) hi -= i + 1;
            }
            if (hi <= lo) continue;
            const rect: RectPx = switch (s.side) {
                .right => .{ .x = if (dir == .outward) in_r + line_px + i else in_r - 1 - i, .y = lo, .w = 1, .h = hi - lo },
                .left => .{ .x = if (dir == .outward) in_l - line_px - 1 - i else in_l + i, .y = lo, .w = 1, .h = hi - lo },
                .bottom => .{ .x = lo, .y = if (dir == .outward) in_b + line_px + i else in_b - 1 - i, .w = hi - lo, .h = 1 },
                .top => .{ .x = lo, .y = if (dir == .outward) in_t - line_px - 1 - i else in_t + i, .w = hi - lo, .h = 1 },
            };
            try out.append(alloc, .{ .rect = rect, .alpha = a });
        }
    }
}
