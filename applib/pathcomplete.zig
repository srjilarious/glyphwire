// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: MPL-2.0

//! Filename completion for a typed line: gw-shell's Tab, zoe's `:`
//! line and salacommander's Alt+D path field. The string helpers are
//! pure; `scanDir` is the one directory read, kept here so all of them
//! agree on which entries a prefix matches (a dotfile only once the
//! prefix starts with `.`). `Menu` is the dropdown's list -- the
//! candidates and the pick -- shared by zoe and salacommander; drawing it
//! and the edits to the caller's own line stay with the caller.

const std = @import("std");
const wordsplit = @import("wordsplit.zig");
const ListCursor = @import("listcursor").ListCursor;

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
