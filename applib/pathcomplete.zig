// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: MPL-2.0

//! Filename completion for a typed line: gw-shell's Tab, zoe's `:`
//! line and salacommander's Alt+D path field. The string helpers are
//! pure; `scanDir` is the one directory read, kept here so all of them
//! agree on which entries a prefix matches (a dotfile only once the
//! prefix starts with `.`).
//!
//! zoe's `:` line and salacommander's Alt+D field share the rest too:
//! `Completer` is what Tab, Enter and typing do to a `LineEdit` and its
//! dropdown (`Menu`), and `paintMenu` draws that dropdown's rows. Each
//! program still decides what the segment under the caret is (zoe's
//! depends on the command, salacommander's field is one path), where
//! the dropdown hangs, and what else repaints after an edit.

const std = @import("std");
const wordsplit = @import("wordsplit.zig");
const ListCursor = @import("listcursor").ListCursor;
const glyphwire = @import("glyphwire");
const LineEdit = @import("lineedit.zig").LineEdit;

/// One directory entry that matched a completion prefix.
pub const Match = struct {
    /// The entry's name (no directory part), owned.
    name: []u8,
    is_dir: bool,
};

/// The entries of `dir` whose names start with `prefix`, sorted by name.
/// Dotfiles are left out unless `prefix` itself starts with `.`; an
/// unreadable `dir` is simply no matches. Free with `freeMatches`.
pub fn scanDir(alloc: std.mem.Allocator, io: std.Io, dir: []const u8, prefix: []const u8) ![]Match {
    var out: std.ArrayList(Match) = .empty;
    errdefer {
        for (out.items) |m| alloc.free(m.name);
        out.deinit(alloc);
    }

    const scan_dir = if (dir.len == 0) "." else dir;
    var d = std.Io.Dir.cwd().openDir(io, scan_dir, .{ .iterate = true }) catch return out.toOwnedSlice(alloc);
    defer d.close(io);

    const want_hidden = prefix.len > 0 and prefix[0] == '.';
    var it = d.iterate();
    while (it.next(io) catch null) |entry| {
        if (!std.mem.startsWith(u8, entry.name, prefix)) continue;
        if (!want_hidden and std.mem.startsWith(u8, entry.name, ".")) continue;
        const name = try alloc.dupe(u8, entry.name);
        errdefer alloc.free(name);
        try out.append(alloc, .{ .name = name, .is_dir = entry.kind == .directory });
    }

    std.mem.sort(Match, out.items, {}, struct {
        fn lessThan(_: void, a: Match, b: Match) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.lessThan);
    return out.toOwnedSlice(alloc);
}

pub fn freeMatches(alloc: std.mem.Allocator, matches: []Match) void {
    for (matches) |m| alloc.free(m.name);
    alloc.free(matches);
}

/// The `[start, end)` byte range of the "word" the cursor sits in, used
/// to decide what a Tab press should complete. A word boundary is an
/// unescaped space or tab; a `\` immediately before a space keeps that
/// space part of the word (so `my\ file` is one word).
///
/// Quoting is deliberately NOT interpreted here -- a Tab inside `'...'`
/// treats the quote as an ordinary word character. That matches the
/// shell's overall minimal-quoting stance and keeps this function pure
/// string math; revisit if/when completion needs to be quote-aware.
pub const WordRange = struct { start: usize, end: usize };

pub fn wordRange(line: []const u8, cursor: usize) WordRange {
    std.debug.assert(cursor <= line.len);

    var start = cursor;
    while (start > 0) {
        const ch = line[start - 1];
        if (ch == ' ' or ch == '\t') {
            if (start >= 2 and line[start - 2] == '\\') {
                start -= 2;
                continue;
            }
            break;
        }
        start -= 1;
    }

    var end = cursor;
    while (end < line.len and line[end] != ' ' and line[end] != '\t') end += 1;

    return .{ .start = start, .end = end };
}

/// Splits a completion word into its directory portion (keeping the
/// trailing slash, or empty if there is none) and the final-segment
/// prefix to match directory entries against.
///
///   `src/co`  -> { "src/", "co" }
///   `co`      -> { "",     "co" }
///   `/etc/pa` -> { "/etc/", "pa" }
///   `build/`  -> { "build/", "" }
pub const DirPrefix = struct { dir: []const u8, prefix: []const u8 };

pub fn dirPrefix(word: []const u8) DirPrefix {
    if (std.mem.lastIndexOfScalar(u8, word, '/')) |slash| {
        return .{ .dir = word[0 .. slash + 1], .prefix = word[slash + 1 ..] };
    }
    return .{ .dir = "", .prefix = word };
}

/// Byte length of the longest prefix shared by every string in `names`.
/// 0 for an empty list; `names[0].len` for a single-element list.
pub fn commonPrefixLen(names: []const []const u8) usize {
    if (names.len == 0) return 0;
    var n: usize = names[0].len;
    for (names[1..]) |name| {
        var i: usize = 0;
        while (i < n and i < name.len and name[i] == names[0][i]) : (i += 1) {}
        n = i;
    }
    return n;
}

/// The text a fish-style inline hint should draw after a typed completion
/// prefix for one candidate, and the same text Tab completion inserts
/// into the buffer. Returns `null` if `name` is not actually a completion
/// of `prefix`; otherwise the result is owned by `alloc` and includes the
/// same terminator Tab completion would insert (`/` for a directory, a
/// space for anything else).
///
/// The filename portion is backslash-escaped (`wordsplit.escapeSpecial`)
/// so a name with a space or shell metacharacter still parses back as one
/// argument -- `prefix` is text the user already typed (and is trusted to
/// already be escaped how they want), so only the new suffix is touched.
pub fn candidateSuffix(alloc: std.mem.Allocator, prefix: []const u8, name: []const u8, is_dir: bool) !?[]u8 {
    if (!std.mem.startsWith(u8, name, prefix)) return null;

    const rest = try wordsplit.escapeSpecial(alloc, name[prefix.len..]);
    defer alloc.free(rest);

    const out = try alloc.alloc(u8, rest.len + 1);
    @memcpy(out[0..rest.len], rest);
    out[rest.len] = if (is_dir) '/' else ' ';
    return out;
}

/// The directories among `matches`, for a field that only goes to one
/// (zoe's `:cd`, salacommander's path field). Consumes `matches` (the
/// files' names are freed with it) and returns a new slice the caller
/// frees with `freeMatches`.
pub fn keepDirs(alloc: std.mem.Allocator, matches: []Match) ![]Match {
    var dirs: std.ArrayList(Match) = .empty;
    errdefer dirs.deinit(alloc);
    for (matches) |m| {
        if (m.is_dir) try dirs.append(alloc, m);
    }
    const out = try dirs.toOwnedSlice(alloc);
    for (matches) |m| {
        if (!m.is_dir) alloc.free(m.name);
    }
    alloc.free(matches);
    return out;
}

/// The text a pick puts in place of the segment: the name, plus `/` for a
/// directory so the next Tab goes straight into it. Unescaped, unlike
/// `candidateSuffix`: the fields that use it take a path as-is, spaces
/// and all. Caller owns it.
pub fn insertion(alloc: std.mem.Allocator, m: Match) ![]u8 {
    return std.mem.concat(alloc, u8, &.{ m.name, if (m.is_dir) "/" else "" });
}

/// An open completion dropdown: the candidates and which one is picked.
pub const Menu = struct {
    alloc: std.mem.Allocator,
    /// Sorted by name. Owned.
    matches: []Match,
    /// Where on the caller's line the segment being completed starts.
    seg_start: usize,
    /// The pick and the first match shown, for a list longer than the
    /// popup.
    list: ListCursor = .{},

    /// Takes ownership of `matches`.
    pub fn init(alloc: std.mem.Allocator, matches: []Match, seg_start: usize) Menu {
        return .{ .alloc = alloc, .matches = matches, .seg_start = seg_start };
    }

    pub fn deinit(self: *Menu) void {
        freeMatches(self.alloc, self.matches);
    }

    pub fn count(self: *const Menu) usize {
        return self.matches.len;
    }

    pub fn current(self: *const Menu) ?Match {
        if (self.list.selected >= self.matches.len) return null;
        return self.matches[self.list.selected];
    }

    /// The match `row` places down from the top of the visible window.
    pub fn visible(self: *const Menu, row: usize) ?Match {
        const idx = self.list.top + row;
        if (idx >= self.matches.len) return null;
        return self.matches[idx];
    }

    /// Moves the pick, wrapping at both ends, and keeps it within `rows`.
    pub fn move(self: *Menu, delta: i64, rows: usize) void {
        if (self.matches.len == 0) return;
        self.list.step(@intCast(delta), self.matches.len, .wrap);
        self.list.follow(rows);
    }
};

/// The segment Tab completes, as the caller found it on its line.
pub const Segment = struct {
    /// Byte offset of the segment's start: the text a pick replaces, up
    /// to the caret.
    seg_start: usize,
    /// The directory to list, ready to read (`~` expanded, made absolute
    /// or left relative to the cwd as the caller wants).
    dir: []const u8,
    /// What entries must start with.
    prefix: []const u8,
    /// Only directories are candidates.
    dirs_only: bool,
};

/// Tab completion on one `LineEdit`, and its dropdown while it is open.
/// Never draws: `changed` says the dropdown opened, closed or moved to
/// another list, and the caller repaints it with `paintMenu`.
pub const Completer = struct {
    menu: ?Menu = null,
    /// Set by anything that changes what the dropdown shows. The caller
    /// clears it when it draws.
    changed: bool = false,

    pub fn deinit(self: *Completer) void {
        self.close();
    }

    pub fn isOpen(self: *const Completer) bool {
        return self.menu != null;
    }

    pub fn close(self: *Completer) void {
        if (self.menu) |*m| {
            m.deinit();
            self.menu = null;
            self.changed = true;
        }
    }

    /// Tab with no dropdown open. One match is filled in outright (a
    /// directory with its `/`, ready for the next Tab); several fill in
    /// what they share and open the dropdown. Nothing with no match.
    /// True when `line`'s text changed.
    pub fn complete(self: *Completer, alloc: std.mem.Allocator, io: std.Io, line: *LineEdit, seg: Segment) !bool {
        const matches = try scan(alloc, io, seg);
        if (matches.len == 0) {
            freeMatches(alloc, matches);
            return false;
        }
        const caret = line.caret;
        if (matches.len == 1) {
            defer freeMatches(alloc, matches);
            const ins = try insertion(alloc, matches[0]);
            defer alloc.free(ins);
            try replaceRange(alloc, line, seg.seg_start, caret, ins);
            return true;
        }

        var names: std.ArrayList([]const u8) = .empty;
        defer names.deinit(alloc);
        for (matches) |m| try names.append(alloc, m.name);
        const lcp = commonPrefixLen(names.items);
        // The dropdown owns `matches` from here on, so the shared part is
        // copied out before the line changes.
        const shared: ?[]u8 = if (lcp > seg.prefix.len) try alloc.dupe(u8, matches[0].name[0..lcp]) else null;
        defer if (shared) |x| alloc.free(x);
        self.close();
        self.menu = Menu.init(alloc, matches, seg.seg_start);
        self.changed = true;
        if (shared) |x| try replaceRange(alloc, line, seg.seg_start, caret, x);
        return shared != null;
    }

    /// Enter in the dropdown: the pick replaces the segment and the
    /// dropdown closes. Null when nothing was picked (it closes anyway);
    /// otherwise whether the pick was a directory, which zoe goes on to
    /// list straight away.
    pub fn accept(self: *Completer, alloc: std.mem.Allocator, line: *LineEdit) !?bool {
        const m = self.menu orelse return null;
        const pick = m.current() orelse {
            self.close();
            return null;
        };
        const ins = try insertion(alloc, pick);
        defer alloc.free(ins);
        const is_dir = pick.is_dir;
        const start = m.seg_start;
        self.close();
        try replaceRange(alloc, line, start, line.caret, ins);
        return is_dir;
    }

    /// After the line changed under an open dropdown (typing, Backspace, a
    /// caret move): re-list for `seg`, closing once nothing matches or
    /// there is no segment (null) any more.
    pub fn resync(self: *Completer, alloc: std.mem.Allocator, io: std.Io, seg: ?Segment) !void {
        if (self.menu == null) return;
        const s = seg orelse return self.close();
        const matches = try scan(alloc, io, s);
        self.close();
        if (matches.len == 0) return freeMatches(alloc, matches);
        self.menu = Menu.init(alloc, matches, s.seg_start);
        self.changed = true;
    }

    fn scan(alloc: std.mem.Allocator, io: std.Io, seg: Segment) ![]Match {
        const all = try scanDir(alloc, io, seg.dir, seg.prefix);
        return if (seg.dirs_only) keepDirs(alloc, all) else all;
    }
};

/// Replaces bytes `[start, end)` of `line` with `text`, the caret just
/// after it.
pub fn replaceRange(alloc: std.mem.Allocator, line: *LineEdit, start: usize, end: usize, text: []const u8) !void {
    const old = line.text();
    const joined = try std.mem.concat(alloc, u8, &.{ old[0..start], text, old[end..] });
    defer alloc.free(joined);
    try line.setText(alloc, joined);
    _ = line.moveTo(start + text.len);
}

/// The dropdown's colours.
pub const MenuColors = struct {
    file: glyphwire.Color,
    dir: glyphwire.Color,
    bg: glyphwire.Color,
    selected_bg: glyphwire.Color,
};

/// How wide the dropdown wants to be to show its first `rows` visible
/// names (one cell of margin, the name, its `/`), at least 12 and at
/// most `max_cols`.
pub fn menuCols(menu: *const Menu, rows: usize, max_cols: usize) usize {
    var want: usize = 12;
    for (0..rows) |r| {
        const it = menu.visible(r) orelse break;
        want = @max(want, 1 + glyphwire.stringWidth(it.name) + 2);
    }
    return @min(want, max_cols);
}

/// Writes the dropdown's `rows` rows into `layer`, already placed and
/// sized `cols` wide: one name per row, a directory with its `/`, the
/// pick highlighted.
pub fn paintMenu(batch: *glyphwire.client.Client.Batch, layer: glyphwire.LayerHandle, menu: *const Menu, rows: usize, cols: usize, colors: MenuColors) !void {
    for (0..rows) |r| {
        const it = menu.visible(r) orelse break;
        const selected = menu.list.top + r == menu.list.selected;
        try batch.writeSpans(&.{
            .{ .text = " " },
            .{ .text = it.name, .fg = if (it.is_dir) colors.dir else colors.file },
            .{ .text = if (it.is_dir) "/" else "", .fg = colors.dir },
        }, .{
            .layer = layer,
            .row = r,
            .col = 0,
            .fg = colors.file,
            .bg = if (selected) colors.selected_bg else colors.bg,
            .max_cols = cols,
            .pad = true,
            .selectable = false,
        });
    }
}
