// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! The page's searchable lines: what `/` and the find bar hand
//! `search.Results.run`, built from a `Layout`. Pure, so which text is
//! searched and where each hit is drawn are tested without a window.
//!
//! A searchable line is made of **parts**, each one place on the page the
//! line's text was drawn:
//!
//! - A paragraph's rendered lines are one searchable line, so a phrase
//!   word wrap split is still found. Each rendered line (a `TextOp`) is a
//!   part; a line wrap broke at a space joins the next with one space, a
//!   split word joins it directly (the op's `join`, the same rule a copy
//!   follows). Decoration in between (a quote's bar) is skipped.
//! - A table body cell is a line of one part; its spans already hold the
//!   whole cell, however the host wraps it.
//! - A table header cell is a line of one part. The host draws headers
//!   from plain names, so a hit there lights the whole cell
//!   (`table_set_style`'s `column_header_bg`) rather than its letters.
//! - A displayed image's alt text is a line of one part. Nothing of it is
//!   drawn; landing on it scrolls to the picture and names it.
//!
//! A hit's ranges are into its line's text; `search.clipRanges` cuts them
//! to one part's piece of it for drawing.

const std = @import("std");
const layout_mod = @import("layout.zig");
const Layout = layout_mod.Layout;
const search = @import("search.zig");

/// Which op (and which cell of it) a part was drawn as. Text ops and
/// images use `op` alone; a body cell is `.cell` at `r`, `c`; a header
/// cell `.header` at `c`.
pub const PartKey = struct {
    op: usize,
    kind: Kind = .op,
    r: usize = 0,
    c: usize = 0,

    pub const Kind = enum { op, cell, header };
};

/// One drawn piece of a searchable line: bytes `start..start + len` of
/// the line's text.
pub const Part = struct {
    key: PartKey,
    /// The searchable line it belongs to.
    line: usize,
    start: usize,
    len: usize,
    /// Where it sits on the page layer, for ordering and for scrolling
    /// to a hit.
    row: usize,
    col: usize,
};

/// One searchable line: its parts are `Lines.parts[first..][0..count]`.
pub const Line = struct {
    /// What is searched. Owned.
    text: []u8,
    first: usize,
    count: usize,
};

pub const Lines = struct {
    lines: std.ArrayList(Line) = .empty,
    parts: std.ArrayList(Part) = .empty,
    /// `lines`' texts, the view `search.Results.run` takes.
    texts: std.ArrayList([]const u8) = .empty,
    part_of: std.AutoHashMapUnmanaged(PartKey, usize) = .empty,

    pub fn deinit(self: *Lines, alloc: std.mem.Allocator) void {
        self.clear(alloc);
        self.lines.deinit(alloc);
        self.parts.deinit(alloc);
        self.texts.deinit(alloc);
        self.part_of.deinit(alloc);
    }

    pub fn clear(self: *Lines, alloc: std.mem.Allocator) void {
        for (self.lines.items) |ln| alloc.free(ln.text);
        self.lines.clearRetainingCapacity();
        self.parts.clearRetainingCapacity();
        self.texts.clearRetainingCapacity();
        self.part_of.clearRetainingCapacity();
    }

    pub fn partsOf(self: *const Lines, line: usize) []const Part {
        const ln = self.lines.items[line];
        return self.parts.items[ln.first..][0..ln.count];
    }

    /// The part drawn as `key`, if it is searched.
    pub fn partOf(self: *const Lines, key: PartKey) ?usize {
        return self.part_of.get(key);
    }

    /// The part a hit starts in: where to scroll to land on it.
    pub fn partOfHit(self: *const Lines, results: *const search.Results, hit: search.Hit) *const Part {
        const parts = self.partsOf(hit.line);
        const at = results.rangesOf(hit)[0].start;
        for (parts) |*p| {
            if (at < p.start + p.len) return p;
        }
        return &parts[parts.len - 1];
    }

    /// Each hit's row (`partOfHit`'s), for `search.firstFrom`.
    pub fn hitRows(self: *const Lines, alloc: std.mem.Allocator, results: *const search.Results, out: *std.ArrayList(usize)) !void {
        out.clearRetainingCapacity();
        for (results.hits.items) |h| try out.append(alloc, self.partOfHit(results, h).row);
    }

    /// Rebuilds the lines from `l`, in reading order.
    pub fn build(self: *Lines, alloc: std.mem.Allocator, l: *const Layout) !void {
        self.clear(alloc);
        var pending: std.ArrayList(Pending) = .empty;
        defer {
            for (pending.items) |*p| p.deinit(alloc);
            pending.deinit(alloc);
        }
        var cur: ?Pending = null;
        errdefer if (cur) |*c| c.deinit(alloc);

        for (l.ops, 0..) |op, op_i| switch (op) {
            .text => |t| if (t.selectable) {
                if (cur == null) cur = .{ .row = t.row, .col = t.col };
                const c = &cur.?;
                const start = c.text.items.len;
                for (t.spans) |s| try c.text.appendSlice(alloc, s.text);
                try c.parts.append(alloc, .{ .key = .{ .op = op_i }, .line = 0, .start = start, .len = c.text.items.len - start, .row = t.row, .col = t.col });
                switch (t.join) {
                    .space => try c.text.append(alloc, ' '),
                    .direct, .wrap, .newline => {},
                }
                if (t.join == .newline) {
                    try pending.append(alloc, c.*);
                    cur = null;
                }
            },
            .table => |t| {
                // Top border, header, separator, then the body's rows.
                var col = t.col;
                for (t.columns, 0..) |column, ci| {
                    try appendOne(alloc, &pending, .{ .op = op_i, .kind = .header, .c = ci }, t.row + 1, col, &.{column.name});
                    col += column.width + 1;
                }
                var row = t.row + 3;
                for (t.rows, 0..) |cells, ri| {
                    col = t.col;
                    for (cells, t.columns, 0..) |cell, column, ci| {
                        const texts = try alloc.alloc([]const u8, cell.spans.len);
                        defer alloc.free(texts);
                        for (cell.spans, texts) |s, *tx| tx.* = s.text;
                        try appendOne(alloc, &pending, .{ .op = op_i, .kind = .cell, .r = ri, .c = ci }, row, col, texts);
                        col += column.width + 1;
                    }
                    row += layout_mod.tableRowHeight(t.columns, cells);
                }
            },
            .image => |im| if (im.alt.len > 0) {
                try appendOne(alloc, &pending, .{ .op = op_i }, im.row, im.col, &.{im.alt});
            },
            else => {},
        };
        // A paragraph's last line always ends `.newline`; this only
        // catches a layout that stops mid-paragraph.
        if (cur) |c| {
            try pending.append(alloc, c);
            cur = null;
        }

        std.mem.sort(Pending, pending.items, {}, struct {
            fn lessThan(_: void, a: Pending, b: Pending) bool {
                return if (a.row != b.row) a.row < b.row else a.col < b.col;
            }
        }.lessThan);
        for (pending.items) |*p| {
            const li = self.lines.items.len;
            const first = self.parts.items.len;
            for (p.parts.items) |part| {
                var pt = part;
                pt.line = li;
                try self.part_of.put(alloc, pt.key, self.parts.items.len);
                try self.parts.append(alloc, pt);
            }
            try self.lines.ensureUnusedCapacity(alloc, 1);
            try self.texts.ensureUnusedCapacity(alloc, 1);
            // The text moves into the line; `p.deinit` then frees nothing.
            const text = try p.text.toOwnedSlice(alloc);
            self.lines.appendAssumeCapacity(.{ .text = text, .first = first, .count = p.parts.items.len });
            self.texts.appendAssumeCapacity(text);
        }
    }
};

/// A line being collected, before sorting gives it its index.
const Pending = struct {
    row: usize,
    col: usize,
    text: std.ArrayList(u8) = .empty,
    parts: std.ArrayList(Part) = .empty,

    fn deinit(self: *Pending, alloc: std.mem.Allocator) void {
        self.text.deinit(alloc);
        self.parts.deinit(alloc);
    }
};

fn appendOne(alloc: std.mem.Allocator, pending: *std.ArrayList(Pending), key: PartKey, row: usize, col: usize, texts: []const []const u8) !void {
    var p: Pending = .{ .row = row, .col = col };
    errdefer p.deinit(alloc);
    for (texts) |t| try p.text.appendSlice(alloc, t);
    try p.parts.append(alloc, .{ .key = key, .line = 0, .start = 0, .len = p.text.items.len, .row = row, .col = col });
    try pending.append(alloc, p);
}
