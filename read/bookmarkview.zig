// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! gw-read's bookmarks on screen: `b` marks or unmarks the open bubble
//! (`toggleBookmark`), `B` lists the book's bookmarks in a popup
//! (`showBookmarks`, `MarkList`) where Enter jumps to one and Delete
//! removes it. Where they are stored is `bookmarks.zig`'s.

const std = @import("std");
const glyphwire = @import("glyphwire");
const mokuro = @import("mokuro.zig");
const bookmarks_mod = @import("bookmarks.zig");
const role = glyphwire.Color.role;
const fg_dim = ui_mod.fg_dim;
const bg_dialog = ui_mod.bg_dialog;
const fg_dialog = ui_mod.fg_dialog;
const fg_dialog_border = ui_mod.fg_dialog_border;
const fg_lookup_term = ui_mod.fg_lookup_term;

const ui_mod = @import("ui.zig");
const Ui = ui_mod.Ui;
const box_br = Ui.box_br;
const box_bl = Ui.box_bl;
const writePanelRow = Ui.writePanelRow;
const box_tr = Ui.box_tr;
const chromeOn = Ui.chromeOn;
const box_tl = Ui.box_tl;
const chromeAt = Ui.chromeAt;
const box_h = Ui.box_h;
const repeatAlloc = Ui.repeatAlloc;
const marks_cols_max = Ui.marks_cols_max;

/// The bookmark store, opened on first use. Null (and the status line
/// says why) with no config directory or a file that won't open.
pub fn marksStore(self: *Ui) ?*bookmarks_mod.Store {
    if (self.marks_store) |*s| return s;
    const dir = self.config_dir orelse {
        self.setMessage("no config directory to keep bookmarks in", .{});
        self.status_dirty = true;
        return null;
    };
    const path = std.fs.path.join(self.alloc, &.{ dir, bookmarks_mod.file_name }) catch return null;
    defer self.alloc.free(path);
    self.marks_store = bookmarks_mod.Store.open(self.alloc, path) catch |err| {
        self.setMessage("couldn't open {s} ({t})", .{ bookmarks_mod.file_name, err });
        self.status_dirty = true;
        return null;
    };
    return &self.marks_store.?;
}

/// `b`: bookmarks the open bubble, with the word looked up in it if
/// there is one, or takes the bubble's bookmark away.
pub fn toggleBookmark(self: *Ui) void {
    self.status_dirty = true;
    const o = &(self.ocr orelse return self.setMessage("bookmarks need a book with mokuro OCR", .{}));
    const at = o.at orelse return self.setMessage("open a bubble to bookmark it (tab, or click it)", .{});
    if (at >= o.order.items.len or o.text.joined.len == 0) return;
    const block = o.order.items[at];
    const store = marksStore(self) orelse return;

    const existing = store.find(self.book.path, self.page, block) catch |err|
        return self.setMessage("couldn't read the bookmarks ({t})", .{err});
    if (existing) |id| {
        store.delete(id) catch |err| return self.setMessage("couldn't remove the bookmark ({t})", .{err});
        return self.setMessage("bookmark removed", .{});
    }

    const text = o.text.joined;
    var word: []const u8 = "";
    var word_start: usize = 0;
    if (self.lookup) |lk| {
        const start = @min(lk.source_start, text.len);
        word = text[start..@min(start + lk.current().source_len, text.len)];
        word_start = bookmarks_mod.codepointsBefore(text, start);
    }
    _ = store.save(.{
        .book = self.book.path,
        .page = self.page,
        .block = block,
        .text = text,
        .word = word,
        .word_start = word_start,
    }) catch |err| return self.setMessage("couldn't save the bookmark ({t})", .{err});
    if (word.len > 0) self.setMessage("bookmarked, with {s}", .{word}) else self.setMessage("bookmarked", .{});
}

/// `B`: the book's bookmarks in a popup.
pub fn showBookmarks(self: *Ui) void {
    self.status_dirty = true;
    const store = marksStore(self) orelse return;
    var list = store.list(self.alloc, self.book.path) catch |err|
        return self.setMessage("couldn't read the bookmarks ({t})", .{err});
    if (list.marks.len == 0) {
        list.deinit();
        return self.setMessage("no bookmarks in this book: b on an open bubble adds one", .{});
    }
    if (self.marks) |*m| m.list.deinit();
    // The cursor starts on the first bookmark at or after this page.
    var cursor: usize = list.marks.len - 1;
    for (list.marks, 0..) |m, i| if (m.page >= self.page) {
        cursor = i;
        break;
    };
    self.marks = .{ .list = list, .cursor = cursor };
    self.marks_dirty = true;
}

pub fn closeMarks(self: *Ui) void {
    const m = &(self.marks orelse return);
    m.list.deinit();
    self.marks = null;
    self.marks_dirty = true;
}

pub fn moveMarkCursor(self: *Ui, delta: i64) void {
    const m = &(self.marks orelse return);
    const last = m.list.marks.len - 1;
    m.cursor = if (delta < 0) m.cursor -| 1 else @min(m.cursor + 1, last);
    self.marks_dirty = true;
}

/// `d` in the list: deletes the bookmark under the cursor, closing
/// the list when it was the last.
pub fn deleteMarkAtCursor(self: *Ui) void {
    const m = &(self.marks orelse return);
    const store = marksStore(self) orelse return;
    store.delete(m.list.marks[m.cursor].id) catch |err| {
        self.setMessage("couldn't delete the bookmark ({t})", .{err});
        self.status_dirty = true;
        return;
    };
    const cursor = m.cursor;
    // Re-listed rather than spliced: the list is a few dozen rows.
    closeMarks(self);
    showBookmarks(self);
    if (self.marks) |*again| again.cursor = @min(cursor, again.list.marks.len - 1);
    self.clearMessage();
    self.setMessage("bookmark deleted", .{});
}

/// Enter in the list: to the bookmark's page, its bubble open and its
/// word looked up again. The bubble is found by its text when the
/// `.mokuro` was regenerated and the stored index no longer holds it.
pub fn jumpToMark(self: *Ui) void {
    const m = &(self.marks orelse return);
    const mark = m.list.marks[m.cursor];
    // Copied out before the list (which owns it) is freed.
    const word_start = mark.word_start;
    const has_word = mark.word.len > 0;
    const block = findMarkBlock(self, mark);
    closeMarks(self);

    if (mark.page >= self.book.count()) return self.setMessage("the book has no page {d} now", .{mark.page + 1});
    self.goToPage(mark.page);
    const b = block orelse return self.setMessage("the bubble's text has changed; opened its page", .{});
    const o = &(self.ocr orelse return);
    const at = std.mem.indexOfScalar(usize, o.order.items, b) orelse return;
    self.showBlock(at);
    if (!has_word) return;
    const page = o.page orelse return;
    const joined = mokuro.joinLines(self.alloc, page.blocks[b].lines) catch return;
    defer self.alloc.free(joined);
    self.mark_lookup = bookmarks_mod.byteOfCodepoint(joined, word_start);
}

/// The block on the mark's page holding the mark's text: its stored
/// index when that still matches, else the first block that does.
pub fn findMarkBlock(self: *Ui, mark: bookmarks_mod.Mark) ?usize {
    const o = &(self.ocr orelse return null);
    const name = self.book.pages.items[@min(mark.page, self.book.count() -| 1)].name;
    const page = o.volume.pageFor(name) orelse return null;
    if (mark.block < page.blocks.len and blockHasText(self, &page.blocks[mark.block], mark.text)) return mark.block;
    for (page.blocks, 0..) |*blk, i| if (blockHasText(self, blk, mark.text)) return i;
    return null;
}

pub fn blockHasText(self: *Ui, block: *const mokuro.Block, text: []const u8) bool {
    const joined = mokuro.joinLines(self.alloc, block.lines) catch return false;
    defer self.alloc.free(joined);
    return std.mem.eql(u8, joined, text);
}

/// Draws the bookmark list centred over the page, or hides it.
pub fn renderMarks(self: *Ui) !void {
    self.marks_dirty = false;
    const c = self.client;
    const m = &(self.marks orelse {
        try c.setLayerVisible(self.marks_layer, false);
        return;
    });

    var arena = std.heap.ArenaAllocator.init(self.alloc);
    defer arena.deinit();
    const a = arena.allocator();

    const inner = std.math.clamp(self.win.cols -| 8, 20, marks_cols_max);
    // Border, title, blank, rows, blank, keys, border.
    const room = @max(self.win.rows -| 10, 3);
    const shown = @min(m.list.marks.len, room);
    if (m.cursor < m.top) m.top = m.cursor;
    if (m.cursor >= m.top + shown) m.top = m.cursor + 1 - shown;
    const box_rows = shown + 6;
    const box_cols = inner + 4;

    var b = c.batch();
    defer b.deinit();
    try b.setLayerSize(self.marks_layer, box_cols, box_rows);
    try b.setLayerCellPosition(self.marks_layer, (self.win.rows -| box_rows) / 2, (self.win.cols -| box_cols) / 2);
    try b.clear(.{ .layer = self.marks_layer });

    const h_line = try repeatAlloc(a, box_h, inner + 2);
    try chromeAt(&b, self.marks_layer, 0, 0, box_tl, fg_dialog_border, bg_dialog);
    try chromeOn(&b, self.marks_layer, h_line, fg_dialog_border, bg_dialog);
    try chromeOn(&b, self.marks_layer, box_tr, fg_dialog_border, bg_dialog);

    const title = try std.fmt.allocPrint(a, "Bookmarks: {s} ({d})", .{ bookmarks_mod.bookKey(self.book.path), m.list.marks.len });
    try writePanelRow(&b, self.marks_layer, 1, .{ .text = title, .fg = fg_lookup_term }, inner);
    try writePanelRow(&b, self.marks_layer, 2, .{ .text = "" }, inner);
    for (m.list.marks[m.top .. m.top + shown], m.top..) |mark, i| {
        const here = i == m.cursor;
        const line = try std.fmt.allocPrint(a, "{s}p.{d:<4} {s}  {s}", .{
            if (here) "> " else "  ",
            mark.page + 1,
            if (mark.word.len > 0) mark.word else "-",
            mark.text,
        });
        try writePanelRow(&b, self.marks_layer, 3 + i - m.top, .{ .text = line, .fg = if (here) fg_lookup_term else fg_dialog }, inner);
    }
    try writePanelRow(&b, self.marks_layer, 3 + shown, .{ .text = "" }, inner);
    try writePanelRow(&b, self.marks_layer, 4 + shown, .{ .text = "enter  jump   d  delete   esc  close", .fg = fg_dim }, inner);

    try chromeAt(&b, self.marks_layer, box_rows - 1, 0, box_bl, fg_dialog_border, bg_dialog);
    try chromeOn(&b, self.marks_layer, h_line, fg_dialog_border, bg_dialog);
    try chromeOn(&b, self.marks_layer, box_br, fg_dialog_border, bg_dialog);
    try b.setLayerVisible(self.marks_layer, true);

    var results = try b.send();
    results.deinit();
}

/// The bookmark list popup: the book's bookmarks and the row the cursor
/// is on. `top` is the first row shown when there are more than fit.
pub const MarkList = struct {
    list: bookmarks_mod.List,
    cursor: usize = 0,
    top: usize = 0,
};
