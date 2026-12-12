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

pub const line_px_default: f32 = 2;
pub const line_px_min: f32 = 1;
pub const line_px_max: f32 = 8;

/// About how thick a box-drawing divider glyph's stroke is, for a glow
/// drawn against glyph dividers rather than lines.
pub const glyph_stroke_px: f32 = 1;

pub const glow_px_default: f32 = 9;
pub const glow_px_min: f32 = 1;
pub const glow_px_max: f32 = 128;

/// The glow's default opacity against the line, before the fade
/// (`pane_focus_glow_alpha`), and the range that is clamped to.
pub const glow_alpha_default: f32 = 0.55;
pub const glow_alpha_min: f32 = 0.05;
pub const glow_alpha_max: f32 = 1;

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

/// How opaque the strip `i` pixels from the line is: `peak` against it,
/// easing to nothing at `glow_px`.
pub fn falloff(i: f32, glow_px: f32, peak: f32) f32 {
    const t = std.math.clamp((i + 0.5) / glow_px, 0, 1);
    return peak * (1 - t) * (1 - t);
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
/// The strips form concentric frames, so where two glowing sides meet
/// at a corner the glow turns the corner with them, mitred, and no
/// pixel is painted twice.
pub fn glow(
    alloc: std.mem.Allocator,
    bands: []const dividers.Line,
    pane: CellRect,
    grid: Grid,
    line_px: f32,
    dir: Glow,
    glow_px: f32,
    glow_alpha: f32,
    out: *std.ArrayList(Strip),
) !void {
    out.clearRetainingCapacity();
    if (dir == .none) return;
    // The rect inside the lines: each side's line lies just outside it.
    const r = ring(pane, grid, line_px);
    const in_l = r.x + line_px;
    const in_t = r.y + line_px;
    const in_r = r.x + r.w - line_px;
    const in_b = r.y + r.h - line_px;

    // Which sides glow up to each pane corner, so the strips there can
    // run into the corner and meet: `tl.v` is the left side reaching
    // the top-left corner, `tl.h` the top side reaching it.
    const Corner = struct { h: bool = false, v: bool = false };
    var tl: Corner = .{};
    var tr: Corner = .{};
    var bl: Corner = .{};
    var br: Corner = .{};
    for (bands) |b| {
        const s = segment(b, pane) orelse continue;
        switch (s.side) {
            .left, .right => {
                const at_top = s.start == pane.row;
                const at_bottom = s.end == pane.row + pane.rows;
                if (s.side == .left) {
                    tl.v = tl.v or at_top;
                    bl.v = bl.v or at_bottom;
                } else {
                    tr.v = tr.v or at_top;
                    br.v = br.v or at_bottom;
                }
            },
            .top, .bottom => {
                const at_left = s.start == pane.col;
                const at_right = s.end == pane.col + pane.cols;
                if (s.side == .top) {
                    tl.h = tl.h or at_left;
                    tr.h = tr.h or at_right;
                } else {
                    bl.h = bl.h or at_left;
                    br.h = br.h or at_right;
                }
            },
        }
    }

    // Inward stops halfway across the pane, where the strips from
    // opposite sides would meet.
    const depth_max: f32 = switch (dir) {
        .outward => @ceil(glow_px),
        .inward => @min(@ceil(glow_px), @floor(@min(in_r - in_l, in_b - in_t) / 2)),
        .none => unreachable,
    };
    const depth: usize = @intFromFloat(@max(0, depth_max));

    // Each depth is one 1px frame round the pane: outward ones grow past
    // the lines, inward ones shrink inside them. A side's strip lies on
    // its edge of the frame. Where the side next to it glows into the
    // same corner, the two strips run on into that corner and meet
    // there, mitred: the left/right strip owns the corner pixel and the
    // top/bottom one stops a pixel short of it. Where it doesn't, the
    // strip stops at its segment's end.
    for (0..depth) |i_usize| {
        const i: f32 = @floatFromInt(i_usize);
        const a = falloff(i, glow_px, glow_alpha);
        if (a <= 0) break;
        const frame: RectPx = switch (dir) {
            .outward => blk: {
                const o = line_px + i + 1;
                break :blk .{ .x = in_l - o, .y = in_t - o, .w = in_r - in_l + 2 * o, .h = in_b - in_t + 2 * o };
            },
            .inward => .{ .x = in_l + i, .y = in_t + i, .w = in_r - in_l - 2 * i, .h = in_b - in_t - 2 * i },
            .none => unreachable,
        };
        const f_r = frame.x + frame.w;
        const f_b = frame.y + frame.h;

        for (bands) |b| {
            const s = segment(b, pane) orelse continue;
            const start: f32 = @floatFromInt(s.start);
            const end: f32 = @floatFromInt(s.end);
            const rect: RectPx = switch (s.side) {
                .left, .right => blk: {
                    const lo_c = if (s.side == .left) tl else tr;
                    const hi_c = if (s.side == .left) bl else br;
                    const at_top = s.start == pane.row;
                    const at_bottom = s.end == pane.row + pane.rows;
                    const lo = if (at_top and lo_c.h) frame.y else grid.y + start * grid.cell_h;
                    const hi = if (at_bottom and hi_c.h) f_b else grid.y + end * grid.cell_h;
                    const x = if (s.side == .left) frame.x else f_r - 1;
                    break :blk .{ .x = x, .y = lo, .w = 1, .h = hi - lo };
                },
                .top, .bottom => blk: {
                    const lo_c = if (s.side == .top) tl else bl;
                    const hi_c = if (s.side == .top) tr else br;
                    const at_left = s.start == pane.col;
                    const at_right = s.end == pane.col + pane.cols;
                    const lo = if (at_left and lo_c.v) frame.x + 1 else grid.x + start * grid.cell_w;
                    const hi = if (at_right and hi_c.v) f_r - 1 else grid.x + end * grid.cell_w;
                    const y = if (s.side == .top) frame.y else f_b - 1;
                    break :blk .{ .x = lo, .y = y, .w = hi - lo, .h = 1 };
                },
            };
            if (rect.w <= 0 or rect.h <= 0) continue;
            try out.append(alloc, .{ .rect = rect, .alpha = a });
        }
    }
}
