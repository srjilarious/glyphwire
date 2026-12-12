// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! Bookmarks: bubbles the reader wants to come back to, each with the
//! word that was looked up in it (if any), in `read.bookmarks.sqlite3`
//! in the config directory, through gw-yomi's `sqlite`.
//!
//! **The table is wns-reader's**, column for column (`word_start` in
//! codepoints, as it counts them), so the two apps' bookmarks can be
//! merged by copying rows.
//!
//! **Keyed by the book's file name**, not its path: `Vol1.cbz` keeps its
//! bookmarks when it moves to another folder. Two books with the same
//! name in different folders share them, which is the price of that.
//! (`read.state.json`'s page memory is by path; it is rewritten every
//! close, so a move costs a page, not a list of marks.)
//!
//! **One bookmark per bubble.** Saving a bubble that already has one
//! updates its word instead of adding a second.
//!
//! A bookmark keeps the bubble's text as well as its index, so the list
//! can show it and the reader can still find the bubble if the book's
//! `.mokuro` is regenerated and the indices shift (`bookmarkview.jumpToMark`).

const std = @import("std");
const sqlite = @import("gw_yomi").sqlite;

pub const file_name = "read.bookmarks.sqlite3";

/// The key a book's bookmarks are stored under: its file (or folder) name.
pub fn bookKey(path: []const u8) []const u8 {
    const trimmed = std.mem.trimEnd(u8, path, "/");
    return std.fs.path.basename(trimmed);
}

/// One row. `page` and `block` are 0-based, as gw-read and wns-reader
/// both index them; `word` is empty when none was looked up.
pub const Mark = struct {
    id: i64,
    page: usize,
    block: usize,
    text: []const u8,
    word: []const u8,
    /// Codepoints into `text` where the word's lookup started.
    word_start: usize,
};

/// A book's bookmarks, in page order. One arena owns the strings.
pub const List = struct {
    arena: std.heap.ArenaAllocator,
    marks: []Mark,

    pub fn deinit(self: *List) void {
        self.arena.deinit();
    }
};

pub const Save = struct {
    book: []const u8,
    page: usize,
    block: usize,
    text: []const u8,
    word: []const u8 = "",
    word_start: usize = 0,
};

pub const Store = struct {
    db: sqlite.Db,

    /// Opens (creating if needed) the database at `path`.
    pub fn open(alloc: std.mem.Allocator, path: []const u8) !Store {
        const z = try alloc.dupeSentinel(u8, path, 0);
        defer alloc.free(z);
        var db = try sqlite.Db.open(z, sqlite.OPEN_READWRITE | sqlite.OPEN_CREATE);
        errdefer db.close();
        try db.exec(
            \\CREATE TABLE IF NOT EXISTS bookmarks (
            \\  id INTEGER PRIMARY KEY,
            \\  book TEXT NOT NULL,
            \\  page INTEGER NOT NULL,
            \\  block INTEGER NOT NULL,
            \\  text TEXT NOT NULL,
            \\  word TEXT NOT NULL DEFAULT '',
            \\  word_start INTEGER NOT NULL DEFAULT 0,
            \\  created INTEGER NOT NULL,
            \\  UNIQUE (book, page, block)
            \\);
        );
        return .{ .db = db };
    }

    pub fn close(self: *Store) void {
        self.db.close();
    }

    /// The book's bookmarks, in page order.
    pub fn list(self: *Store, alloc: std.mem.Allocator, book_path: []const u8) !List {
        var arena: std.heap.ArenaAllocator = .init(alloc);
        errdefer arena.deinit();
        const a = arena.allocator();
        const stmt = try self.db.prepare(
            "SELECT id, page, block, text, word, word_start FROM bookmarks WHERE book = ?1 ORDER BY page, block, id",
        );
        defer stmt.finalize();
        try stmt.bindText(1, bookKey(book_path));

        var marks: std.ArrayList(Mark) = .empty;
        while (try stmt.step()) {
            try marks.append(a, .{
                .id = stmt.columnInt64(0),
                .page = toIndex(stmt.columnInt64(1)),
                .block = toIndex(stmt.columnInt64(2)),
                .text = try a.dupe(u8, stmt.columnText(3)),
                .word = try a.dupe(u8, stmt.columnText(4)),
                .word_start = toIndex(stmt.columnInt64(5)),
            });
        }
        return .{ .arena = arena, .marks = marks.items };
    }

    /// The id of the bubble's bookmark, if it has one.
    pub fn find(self: *Store, book_path: []const u8, page: usize, block: usize) !?i64 {
        const stmt = try self.db.prepare("SELECT id FROM bookmarks WHERE book = ?1 AND page = ?2 AND block = ?3");
        defer stmt.finalize();
        try stmt.bindText(1, bookKey(book_path));
        try stmt.bindInt64(2, @intCast(page));
        try stmt.bindInt64(3, @intCast(block));
        if (!try stmt.step()) return null;
        return stmt.columnInt64(0);
    }

    /// Adds the bookmark, or updates the bubble's existing one. Its id.
    pub fn save(self: *Store, b: Save) !i64 {
        const stmt = try self.db.prepare(
            "INSERT INTO bookmarks (book, page, block, text, word, word_start, created) " ++
                "VALUES (?1, ?2, ?3, ?4, ?5, ?6, strftime('%s','now')) " ++
                "ON CONFLICT (book, page, block) DO UPDATE SET " ++
                "text = excluded.text, word = excluded.word, word_start = excluded.word_start " ++
                "RETURNING id",
        );
        defer stmt.finalize();
        try stmt.bindText(1, bookKey(b.book));
        try stmt.bindInt64(2, @intCast(b.page));
        try stmt.bindInt64(3, @intCast(b.block));
        try stmt.bindText(4, b.text);
        try stmt.bindText(5, b.word);
        try stmt.bindInt64(6, @intCast(b.word_start));
        if (!try stmt.step()) return error.Sqlite;
        const id = stmt.columnInt64(0);
        // RETURNING rows come before the write is done; finish it.
        _ = try stmt.step();
        return id;
    }

    /// Removes a bookmark; no error when there was none.
    pub fn delete(self: *Store, id: i64) !void {
        const stmt = try self.db.prepare("DELETE FROM bookmarks WHERE id = ?1");
        defer stmt.finalize();
        try stmt.bindInt64(1, id);
        _ = try stmt.step();
    }
};

fn toIndex(v: i64) usize {
    return if (v < 0) 0 else @intCast(v);
}

/// The codepoint index of byte `offset` in `text`, for `word_start`.
pub fn codepointsBefore(text: []const u8, offset: usize) usize {
    var n: usize = 0;
    var i: usize = 0;
    const end = @min(offset, text.len);
    while (i < end) : (n += 1) {
        i += std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
    }
    return n;
}

/// The byte offset of codepoint `index` in `text`, clamped to its end.
pub fn byteOfCodepoint(text: []const u8, index: usize) usize {
    var i: usize = 0;
    var n: usize = 0;
    while (i < text.len and n < index) : (n += 1) {
        i += std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
    }
    return @min(i, text.len);
}
