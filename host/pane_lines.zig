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
//! side of the focused pane that has a divider: `outward` into the band,
//! stopping at the line, or `inward` over the pane's own edge. It is
//! built from 1px strips, each a little fainter than the one before.
//!
//! Pure: `overlays.zig` hands in the band rects and the cell size and
//! draws what comes back, so the geometry has unit tests.

const std = @import("std");
const glyphwire = @import("glyphwire");
const geometry = @import("geometry.zig");
const dividers = @import("dividers.zig");

const CellRect = glyphwire.CellRect;
const RectPx = geometry.RectPx;

/// Which way the focused pane's glow fades.
pub const Glow = enum { none, outward, inward };

pub const line_px_default: f32 = 1;
pub const line_px_min: f32 = 1;
pub const line_px_max: f32 = 8;

pub const glow_px_default: f32 = 6;
pub const glow_px_min: f32 = 1;
pub const glow_px_max: f32 = 32;

/// The glow's opacity at the pane's edge, before the fade.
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

/// The rect running through the centre of the lines all round `pane`
/// (as if every side had one). A line clipped to it is the part that
/// borders the pane: the focus highlight's stretch of it.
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

/// `line` clipped to `ring`, or null when they don't meet.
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
    /// How deep an outward glow may go before it reaches the line.
    room_px: f32,
};

/// How opaque the strip `i` pixels from the pane's edge is: full at the
/// edge, easing to nothing at `glow_px`.
pub fn falloff(i: f32, glow_px: f32) f32 {
    const t = std.math.clamp((i + 0.5) / glow_px, 0, 1);
    return glow_peak_alpha * (1 - t) * (1 - t);
}

/// Which side of `pane` the band `b` lies along, and the stretch of that
/// side it covers, or null for a band that doesn't border the pane.
fn segment(b: dividers.Line, pane: CellRect, grid: Grid, line_px: f32) ?Segment {
    const r = b.rect;
    const band = grid.rectPx(r);
    if (b.vertical) {
        const start = @max(r.row, pane.row);
        const end = @min(r.row + r.rows, pane.row + pane.rows);
        if (start >= end) return null;
        const into = centred(band.w, line_px);
        if (r.col == pane.col + pane.cols)
            return .{ .side = .right, .start = start, .end = end, .room_px = into };
        if (r.col + r.cols == pane.col)
            return .{ .side = .left, .start = start, .end = end, .room_px = band.w - into - line_px };
    } else {
        const start = @max(r.col, pane.col);
        const end = @min(r.col + r.cols, pane.col + pane.cols);
        if (start >= end) return null;
        const into = centred(band.h, line_px);
        if (r.row == pane.row + pane.rows)
            return .{ .side = .bottom, .start = start, .end = end, .room_px = into };
        if (r.row + r.rows == pane.row)
            return .{ .side = .top, .start = start, .end = end, .room_px = band.h - into - line_px };
    }
    return null;
}

/// The glow round `pane`, as 1px strips, on each side that has a
/// divider in `bands`. `outward` stops at the line (it never crosses
/// into the next pane); `inward` stops halfway across the pane. Inward
/// strips along the top and bottom are mitred where a glowing side
/// meets them, so a corner isn't painted twice.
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

    // Whether a glowing left/right side reaches the pane's top or bottom
    // corner, for the mitre.
    var corner = struct { tl: bool = false, tr: bool = false, bl: bool = false, br: bool = false }{};
    for (bands) |b| {
        const s = segment(b, pane, grid, line_px) orelse continue;
        const at_top = s.start == pane.row;
        const at_bottom = s.end == pane.row + pane.rows;
        switch (s.side) {
            .left => {
                corner.tl = corner.tl or at_top;
                corner.bl = corner.bl or at_bottom;
            },
            .right => {
                corner.tr = corner.tr or at_top;
                corner.br = corner.br or at_bottom;
            },
            else => {},
        }
    }

    for (bands) |b| {
        const s = segment(b, pane, grid, line_px) orelse continue;
        const depth_limit: f32 = switch (dir) {
            .outward => s.room_px,
            .inward => switch (s.side) {
                .left, .right => @floor(p.w / 2),
                .top, .bottom => @floor(p.h / 2),
            },
            .none => unreachable,
        };
        const depth: usize = @intFromFloat(@max(0, @min(@ceil(glow_px), depth_limit)));
        const vertical_side = s.side == .left or s.side == .right;
        const cell = if (vertical_side) grid.cell_h else grid.cell_w;
        const along0 = (if (vertical_side) grid.y else grid.x) + @as(f32, @floatFromInt(s.start)) * cell;
        const along1 = (if (vertical_side) grid.y else grid.x) + @as(f32, @floatFromInt(s.end)) * cell;

        for (0..depth) |i_usize| {
            const i: f32 = @floatFromInt(i_usize);
            const a = falloff(i, glow_px);
            if (a <= 0) break;
            // Mitre only the inward top/bottom strips, at a corner
            // where the side next to it glows too.
            var lo = along0;
            var hi = along1;
            if (dir == .inward and !vertical_side) {
                const at_left = s.start == pane.col;
                const at_right = s.end == pane.col + pane.cols;
                const left_glows = if (s.side == .top) corner.tl else corner.bl;
                const right_glows = if (s.side == .top) corner.tr else corner.br;
                if (at_left and left_glows) lo += i + 1;
                if (at_right and right_glows) hi -= i + 1;
                if (hi <= lo) continue;
            }
            const rect: RectPx = switch (s.side) {
                .right => .{ .x = if (dir == .outward) p.x + p.w + i else p.x + p.w - 1 - i, .y = lo, .w = 1, .h = hi - lo },
                .left => .{ .x = if (dir == .outward) p.x - 1 - i else p.x + i, .y = lo, .w = 1, .h = hi - lo },
                .bottom => .{ .x = lo, .y = if (dir == .outward) p.y + p.h + i else p.y + p.h - 1 - i, .w = hi - lo, .h = 1 },
                .top => .{ .x = lo, .y = if (dir == .outward) p.y - 1 - i else p.y + i, .w = hi - lo, .h = 1 },
            };
            try out.append(alloc, .{ .rect = rect, .alpha = a });
        }
    }
}
