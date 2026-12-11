// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! Finding text in a laid-out page: what `/` and the find bar search
//! with. Pure -- the UI hands in the page's lines as plain strings and
//! gets back where the hits are, as byte ranges, so the matching rules
//! are tested without a window.
//!
//! A "line" is whatever `searchlines.zig` hands in: a whole paragraph
//! (its rendered lines joined the way a copy joins them), a table cell or
//! header, or an image's alt text. Each line is drawn in one or more
//! parts; `clipRanges` cuts a hit's ranges to one part. Two ways to
//! match:
//!
//! - **Literal**: every non-overlapping occurrence of the query is a hit
//!   of its own, so a line holding the word twice is two stops for
//!   next/previous.
//! - **Fuzzy**: the query's characters in order, anything between them
//!   (`applib/fuzzy.zig`'s rule). A line is one hit at most, with each
//!   matched character highlighted; of the ways the line could match, the
//!   tightest span is the one shown. Hits stay in document order rather
//!   than best-first, so next/previous still walk down the page.
//!
//! Case follows `CaseMode`. Smart case (the default) is case-insensitive
//! until the query has an uppercase letter in it, the way vim's
//! `smartcase` and ripgrep's `-S` read it. Only ASCII letters fold; any
//! other character must match exactly.

const std = @import("std");

pub const CaseMode = enum {
    smart,
    sensitive,
    insensitive,

    /// The next mode in the find bar's Alt+C cycle.
    pub fn next(self: CaseMode) CaseMode {
        return switch (self) {
            .smart => .sensitive,
            .sensitive => .insensitive,
            .insensitive => .smart,
        };
    }
};

pub const Options = struct {
    case: CaseMode = .smart,
    fuzzy: bool = false,
};

/// Whether `query` is matched case-sensitively under `mode`.
pub fn isSensitive(mode: CaseMode, query: []const u8) bool {
    return switch (mode) {
        .sensitive => true,
        .insensitive => false,
        .smart => for (query) |c| {
            if (std.ascii.isUpper(c)) break true;
        } else false,
    };
}

/// A byte range of a line: `[start, end)`.
pub const Range = struct {
    start: usize,
    end: usize,
};

/// One stop for next/previous: line `line`, highlighted over
/// `Results.ranges[first..][0..len]`.
pub const Hit = struct {
    line: usize,
    first: usize,
    len: usize,
};

pub const Results = struct {
    hits: std.ArrayList(Hit) = .empty,
    /// Every hit's ranges, back to back.
    ranges: std.ArrayList(Range) = .empty,

    pub fn deinit(self: *Results, alloc: std.mem.Allocator) void {
        self.hits.deinit(alloc);
        self.ranges.deinit(alloc);
    }

    pub fn clear(self: *Results) void {
        self.hits.clearRetainingCapacity();
        self.ranges.clearRetainingCapacity();
    }

    pub fn rangesOf(self: *const Results, h: Hit) []const Range {
        return self.ranges.items[h.first..][0..h.len];
    }

    /// Searches `lines` (in document order) for `query`, replacing what
    /// was found before. An empty query finds nothing.
    pub fn run(self: *Results, alloc: std.mem.Allocator, lines: []const []const u8, query: []const u8, opts: Options) !void {
        self.clear();
        if (query.len == 0) return;
        const sensitive = isSensitive(opts.case, query);
        for (lines, 0..) |text, li| {
            if (opts.fuzzy) {
                const first = self.ranges.items.len;
                if (try fuzzyRanges(alloc, text, query, sensitive, &self.ranges)) {
                    try self.hits.append(alloc, .{ .line = li, .first = first, .len = self.ranges.items.len - first });
                }
            } else {
                var from: usize = 0;
                while (indexOf(text, from, query, sensitive)) |at| {
                    try self.hits.append(alloc, .{ .line = li, .first = self.ranges.items.len, .len = 1 });
                    try self.ranges.append(alloc, .{ .start = at, .end = at + query.len });
                    from = at + query.len;
                }
            }
        }
    }
};

fn eqlByte(a: u8, b: u8, sensitive: bool) bool {
    return if (sensitive) a == b else std.ascii.toLower(a) == std.ascii.toLower(b);
}

/// The first occurrence of `query` in `text` at or after byte `from`.
pub fn indexOf(text: []const u8, from: usize, query: []const u8, sensitive: bool) ?usize {
    if (query.len == 0 or text.len < query.len) return null;
    var i = from;
    while (i + query.len <= text.len) : (i += 1) {
        for (query, 0..) |qc, k| {
            if (!eqlByte(text[i + k], qc, sensitive)) break;
        } else return i;
    }
    return null;
}

/// The byte length of the UTF-8 character starting `s`; 1 for a stray
/// byte, so a malformed line still moves forward.
fn charLen(s: []const u8) usize {
    const n = std.unicode.utf8ByteSequenceLength(s[0]) catch return 1;
    return if (n <= s.len) n else 1;
}

/// Whether `text` at byte `at` starts with the character `ch` (one whole
/// UTF-8 sequence): whole characters only, so a query's `é` never matches
/// the lead byte of one character and the tail of another.
fn charAt(text: []const u8, at: usize, ch: []const u8, sensitive: bool) bool {
    if (at + ch.len > text.len) return false;
    if (charLen(text[at..]) != ch.len) return false;
    if (ch.len == 1) return eqlByte(text[at], ch[0], sensitive);
    return std.mem.eql(u8, text[at..][0..ch.len], ch);
}

/// Where each of `query`'s characters lands when taken greedily from
/// byte `from` of `text`, or null if they don't all fit. `out` gets one
/// byte offset per query character.
fn greedyFrom(text: []const u8, from: usize, query: []const u8, sensitive: bool, out: []usize) ?void {
    var ti = from;
    var qi: usize = 0;
    var n: usize = 0;
    while (qi < query.len) {
        const ql = charLen(query[qi..]);
        const ch = query[qi..][0..ql];
        while (ti < text.len and !charAt(text, ti, ch, sensitive)) ti += charLen(text[ti..]);
        if (ti >= text.len) return null;
        out[n] = ti;
        n += 1;
        ti += ch.len;
        qi += ql;
    }
}

fn charCount(s: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (i += charLen(s[i..])) n += 1;
    return n;
}

/// The fuzzy match of `query` in `text`, as ranges appended to `out`
/// (adjacent matched characters merged into one range). Picks the
/// tightest span: of every start the greedy walk can begin from, the one
/// whose last character lands soonest after it. False, with `out`
/// untouched, when `query` isn't a subsequence of `text`.
pub fn fuzzyRanges(alloc: std.mem.Allocator, text: []const u8, query: []const u8, sensitive: bool, out: *std.ArrayList(Range)) !bool {
    const n = charCount(query);
    if (n == 0) return false;
    const pos = try alloc.alloc(usize, n);
    defer alloc.free(pos);
    const best = try alloc.alloc(usize, n);
    defer alloc.free(best);

    var best_len: ?usize = null;
    const first_len = charLen(query);
    var start: usize = 0;
    while (start < text.len) : (start += charLen(text[start..])) {
        // Only a start on the query's first character can be the
        // tightest one.
        if (!charAt(text, start, query[0..first_len], sensitive)) continue;
        greedyFrom(text, start, query, sensitive, pos) orelse break;
        const last = pos[n - 1];
        const span = last + charLen(text[last..]) - start;
        if (best_len == null or span < best_len.?) {
            best_len = span;
            @memcpy(best, pos);
        }
    }
    if (best_len == null) return false;

    var i: usize = 0;
    while (i < n) {
        const s = best[i];
        var e = s + charLen(text[s..]);
        i += 1;
        while (i < n and best[i] == e) : (i += 1) e += charLen(text[e..]);
        try out.append(alloc, .{ .start = s, .end = e });
    }
    return true;
}

/// The pieces of `ranges` (sorted, into a whole line) that fall inside
/// bytes `start..start + len` -- one part of the line -- shifted to the
/// part's own offsets and appended to `out`. A range straddling the edge
/// is cut at it, and one that misses the part (or only touches its edge)
/// gives nothing. Returns how many were appended.
pub fn clipRanges(alloc: std.mem.Allocator, ranges: []const Range, start: usize, len: usize, out: *std.ArrayList(Range)) !usize {
    const end = start + len;
    var n: usize = 0;
    for (ranges) |r| {
        const s = @max(r.start, start);
        const e = @min(r.end, end);
        if (s >= e) continue;
        try out.append(alloc, .{ .start = s - start, .end = e - start });
        n += 1;
    }
    return n;
}

/// A piece of one of a line's spans, for drawing it with or without a
/// highlight: `span`'s text from `start` to `end`.
pub const Piece = struct {
    span: usize,
    start: usize,
    end: usize,
    /// Inside one of the ranges.
    lit: bool,
    /// Inside one of the current hit's ranges.
    current: bool = false,
};

/// Cuts a line drawn as `spans` (texts that join to the searched line)
/// where `ranges` (sorted, not overlapping, into the joined line) start
/// and end, appending the pieces to `out` in order. `ranges[current_lo..
/// current_hi]` are the current hit's. Empty spans give no piece. With no
/// ranges, every span comes back whole and unlit.
pub fn splitSpans(
    alloc: std.mem.Allocator,
    spans: []const []const u8,
    ranges: []const Range,
    current_lo: usize,
    current_hi: usize,
    out: *std.ArrayList(Piece),
) !void {
    var base: usize = 0;
    var ri: usize = 0;
    for (spans, 0..) |text, si| {
        const end = base + text.len;
        var at = base;
        while (at < end) {
            while (ri < ranges.len and ranges[ri].end <= at) ri += 1;
            const lit = ri < ranges.len and ranges[ri].start <= at;
            const stop = if (ri >= ranges.len) end else if (lit) @min(ranges[ri].end, end) else @min(ranges[ri].start, end);
            try out.append(alloc, .{
                .span = si,
                .start = at - base,
                .end = stop - base,
                .lit = lit,
                .current = lit and ri >= current_lo and ri < current_hi,
            });
            at = stop;
        }
        base = end;
    }
}

/// The hit to land on when a search starts or changes: the first one at
/// or below page row `from_row`, wrapping round to the first hit.
/// `hit_rows` is each hit's row (a paragraph's hit is on the row it
/// starts on, not the paragraph's first). Null with no hits.
pub fn firstFrom(hit_rows: []const usize, from_row: usize) ?usize {
    if (hit_rows.len == 0) return null;
    for (hit_rows, 0..) |row, i| {
        if (row >= from_row) return i;
    }
    return 0;
}

/// `current` stepped `delta` hits along, wrapping at either end.
pub fn step(current: usize, count: usize, delta: i64) usize {
    const n: i64 = @intCast(count);
    return @intCast(@mod(@as(i64, @intCast(current)) + delta, n));
}
