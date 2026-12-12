// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! One side of the commander: a directory listing with a cursor, a scroll
//! position and a set of marked entries. No drawing happens here --
//! `ui.zig` reads a `Pane` and paints it -- so everything about moving
//! around, marking and navigating can be tested against a real temporary
//! directory without a window.
//!
//! Rows are the listing as shown: a `..` row first (except at `/`), then
//! directories, then everything else, each group ordered by the pane's
//! own `Sort` -- by name the way `gw-ls` sorts, to start with.
//! `list` (the cursor and the scroll) indexes rows, not `entries`; the
//! `..` row has no entry and can't be marked.
//!
//! Marks follow Total Commander: Space toggles the mark on the cursor row,
//! Insert toggles it and steps down. An operation acts on the marked
//! entries, or on the cursor's entry when nothing is marked
//! (`selection`).
//!
//! Each pane keeps its own `DirHistory` (`dirhistory.zig`): every
//! directory change comes through `load`, which records it, and
//! `back`/`forward` walk it without recording.

const std = @import("std");

const lsentries = @import("applib").entries;
const homepath = @import("applib").homepath;
const ListCursor = @import("applib").listcursor.ListCursor;
const DirHistory = @import("dirhistory.zig").DirHistory;
pub const FileEntry = lsentries.FileEntry;
pub const EntryKind = lsentries.EntryKind;

pub const ViewMode = enum {
    /// One row per entry, a one-row icon.
    small,
    /// Two rows per entry: a tall icon, the name on the first row and
    /// permissions/owner on the second.
    large,

    pub fn rowHeight(self: ViewMode) usize {
        return switch (self) {
            .small => 1,
            .large => 2,
        };
    }
};

pub const Options = struct {
    show_hidden: bool = false,
    view: ViewMode = .small,
};

/// What a pane orders its listing by. `ext` has no column of its own --
/// it is the Total Commander Ctrl+F4 order, and it falls back to the name
/// for two files sharing an extension.
pub const SortKey = enum { name, ext, size, time };

pub const SortDir = enum {
    ascending,
    descending,

    pub fn flipped(self: SortDir) SortDir {
        return switch (self) {
            .ascending => .descending,
            .descending => .ascending,
        };
    }
};

/// A pane's ordering. Directories come first whatever this says -- that
/// is the file-manager convention, and it is what makes a listing
/// navigable rather than merely ordered -- so this only ever orders
/// within the two groups.
pub const Sort = struct {
    key: SortKey = .name,
    dir: SortDir = .ascending,

    /// Clicking a header: the same column flips direction, a different
    /// one starts ascending. Deliberately no "unsorted" third state the
    /// way `core.Table` has -- a directory listing has no meaningful
    /// natural order to fall back to.
    pub fn cycled(self: Sort, key: SortKey) Sort {
        if (self.key == key) return .{ .key = key, .dir = self.dir.flipped() };
        return .{ .key = key, .dir = .ascending };
    }
};

/// What activating the cursor row did.
pub const EnterResult = union(enum) {
    /// Nothing to do (an empty listing).
    none,
    /// The pane now shows another directory.
    changed_dir,
    /// The cursor is on a file; its absolute path, borrowed from the pane.
    file: []const u8,
    /// The cursor is on an entry git reports deleted (`FileEntry.deleted`):
    /// nothing to open or enter. Its name, borrowed from the pane.
    deleted: []const u8,
};

pub const Pane = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    /// Absolute, normalized. Owned.
    path: []u8,
    entries: []FileEntry = &.{},
    /// Parallel to `entries`.
    marked: []bool = &.{},
    /// The cursor row and the first row shown, as rows (see the module doc).
    list: ListCursor = .{},
    view: ViewMode = .small,
    show_hidden: bool = false,
    sort: Sort = .{},
    /// Where this pane has been, carried across runs by `session.zig`
    /// (see the module doc).
    history: DirHistory,
    /// Bumped each time the pane shows a directory -- a `load`, Back or
    /// Forward, never a `reload` -- so something that waits can tell
    /// whether the pane went anywhere meanwhile, even back to where it
    /// was (Shift+F4's landing, `Ui.Landing`).
    visits: u64 = 0,
    /// Bumped each time `entries` is read from disk -- a `load`, Back,
    /// Forward or a `reload` -- so something keyed to the listing (the
    /// git marks, `gitmarks.zig`) can tell it was read again.
    reads: u64 = 0,

    /// Opens `path` (absolute or relative to the cwd). Fails if it can't
    /// be listed.
    pub fn init(alloc: std.mem.Allocator, io: std.Io, path: []const u8, opts: Options) !Pane {
        var self: Pane = .{
            .alloc = alloc,
            .io = io,
            .path = try alloc.dupe(u8, ""),
            .view = opts.view,
            .show_hidden = opts.show_hidden,
            .history = .init(alloc),
        };
        errdefer self.deinit();
        try self.load(path);
        return self;
    }

    pub fn deinit(self: *Pane) void {
        self.freeListing();
        self.alloc.free(self.path);
        self.history.deinit();
    }

    fn freeListing(self: *Pane) void {
        lsentries.freeEntries(self.alloc, self.entries);
        self.alloc.free(self.marked);
        self.entries = &.{};
        self.marked = &.{};
    }

    // ── Rows ────────────────────────────────────────────────────────────

    pub fn hasParentRow(self: *const Pane) bool {
        return !std.mem.eql(u8, self.path, "/");
    }

    fn firstEntryRow(self: *const Pane) usize {
        return @intFromBool(self.hasParentRow());
    }

    pub fn rowCount(self: *const Pane) usize {
        return self.entries.len + self.firstEntryRow();
    }

    pub fn isParentRow(self: *const Pane, row: usize) bool {
        return self.hasParentRow() and row == 0;
    }

    /// The entry shown on `row`, or null for the `..` row or past the end.
    pub fn entryAt(self: *const Pane, row: usize) ?*const FileEntry {
        const first = self.firstEntryRow();
        if (row < first) return null;
        const i = row - first;
        if (i >= self.entries.len) return null;
        return &self.entries[i];
    }

    pub fn isMarked(self: *const Pane, row: usize) bool {
        const first = self.firstEntryRow();
        if (row < first) return false;
        const i = row - first;
        return i < self.marked.len and self.marked[i];
    }

    pub fn current(self: *const Pane) ?*const FileEntry {
        return self.entryAt(self.list.selected);
    }

    /// The row showing an entry named `name`, if there is one.
    pub fn rowOf(self: *const Pane, name: []const u8) ?usize {
        for (self.entries, 0..) |e, i| {
            if (std.mem.eql(u8, e.name, name)) return i + self.firstEntryRow();
        }
        return null;
    }

    /// The first row whose name starts with `prefix`, for type-to-find.
    /// ASCII case is ignored -- typing `r` should land on `README` --
    /// while anything above ASCII compares byte for byte, which is what
    /// prefix-matching an unnormalized filename can honestly promise.
    /// The `..` row never matches: it has no name to type.
    pub fn rowStartingWith(self: *const Pane, prefix: []const u8) ?usize {
        if (prefix.len == 0) return null;
        for (self.entries, 0..) |e, i| {
            if (e.name.len < prefix.len) continue;
            if (std.ascii.eqlIgnoreCase(e.name[0..prefix.len], prefix)) return i + self.firstEntryRow();
        }
        return null;
    }

    // ── Loading ─────────────────────────────────────────────────────────

    /// Replaces the listing with `path`'s. On failure the pane is left as
    /// it was, so a directory that can't be opened doesn't blank the side.
    /// The cursor goes to the top and all marks are dropped. Recorded in
    /// `history` as a new visit.
    pub fn load(self: *Pane, path: []const u8) !void {
        try self.showDir(path);
        try self.history.visit(self.path);
    }

    /// `load` without the history: what Back and Forward use.
    fn showDir(self: *Pane, path: []const u8) !void {
        const abs = try homepath.absolute(self.io, self.alloc, path);
        errdefer self.alloc.free(abs);
        const entries = try self.readSorted(abs);
        errdefer lsentries.freeEntries(self.alloc, entries);
        const marked = try self.alloc.alloc(bool, entries.len);
        errdefer self.alloc.free(marked);
        @memset(marked, false);

        // Before the listing goes: Back to here should land on it again.
        try self.history.leave(if (self.current()) |e| e.name else null);
        self.freeListing();
        self.alloc.free(self.path);
        self.path = abs;
        self.entries = entries;
        self.marked = marked;
        self.list.selected = 0;
        self.list.top = 0;
        self.visits += 1;
        self.reads += 1;
    }

    /// Re-reads the current directory, keeping the cursor on the entry it
    /// was on (or as near that row as the new listing allows) and the
    /// marks on entries that still exist.
    ///
    /// Entries git reported deleted (`setDeleted`) stay while the disk
    /// still lacks them, so the marks don't blink out between this read
    /// and git's next answer, which replaces them.
    pub fn reload(self: *Pane) !void {
        const on_disk = try self.readSorted(self.path);
        const entries = self.withDeletedKept(on_disk) catch |err| {
            lsentries.freeEntries(self.alloc, on_disk);
            return err;
        };
        errdefer lsentries.freeEntries(self.alloc, entries);
        const marked = try self.alloc.alloc(bool, entries.len);
        errdefer self.alloc.free(marked);

        for (entries, marked) |e, *m| {
            m.* = if (self.rowOf(e.name)) |row| self.isMarked(row) else false;
        }
        const old_name: ?[]u8 = if (self.current()) |e| try self.alloc.dupe(u8, e.name) else null;
        defer if (old_name) |n| self.alloc.free(n);
        const old_cursor = self.list.selected;

        self.freeListing();
        self.entries = entries;
        self.marked = marked;
        self.list.selected = if (old_name) |n| self.rowOf(n) orelse old_cursor else old_cursor;
        self.clampCursor();
        self.reads += 1;
    }

    /// `on_disk` (owned, freed on success) plus a copy of each deleted
    /// entry this listing has whose name `on_disk` lacks, sorted.
    fn withDeletedKept(self: *Pane, on_disk: []FileEntry) ![]FileEntry {
        var kept: usize = 0;
        for (self.entries) |e| {
            if (e.deleted and !hasName(on_disk, e.name)) kept += 1;
        }
        if (kept == 0) return on_disk;
        const out = try self.alloc.alloc(FileEntry, on_disk.len + kept);
        var n: usize = 0;
        errdefer {
            for (out[on_disk.len..][0..n]) |e| lsentries.freeEntry(self.alloc, e);
            self.alloc.free(out);
        }
        for (self.entries) |e| {
            if (!e.deleted or hasName(on_disk, e.name)) continue;
            out[on_disk.len + n] = try copyEntry(self.alloc, e);
            n += 1;
        }
        @memcpy(out[0..on_disk.len], on_disk);
        self.alloc.free(on_disk);
        sortEntries(out, self.sort);
        return out;
    }

    /// Replaces the listing's deleted entries with `gone` (owned, taken
    /// even on error): what git says is deleted here now. Cursor and
    /// marks stay on the entries they were on. Not a read of the
    /// directory, so `reads` stays put -- the git marks key their runs to
    /// it, and this is their answer.
    pub fn setDeleted(self: *Pane, gone: []FileEntry) !void {
        var keep: usize = 0;
        for (self.entries) |e| {
            if (!e.deleted) keep += 1;
        }
        if (keep == self.entries.len and gone.len == 0) {
            self.alloc.free(gone);
            return;
        }
        const entries = self.alloc.alloc(FileEntry, keep + gone.len) catch |err| {
            lsentries.freeEntries(self.alloc, gone);
            return err;
        };
        const marked = self.alloc.alloc(bool, entries.len) catch |err| {
            self.alloc.free(entries);
            lsentries.freeEntries(self.alloc, gone);
            return err;
        };
        const old_name: ?[]u8 = if (self.current()) |e| self.alloc.dupe(u8, e.name) catch null else null;
        defer if (old_name) |n| self.alloc.free(n);

        var n: usize = 0;
        for (self.entries, self.marked) |e, m| {
            if (e.deleted) {
                lsentries.freeEntry(self.alloc, e);
                continue;
            }
            entries[n] = e;
            marked[n] = m;
            n += 1;
        }
        @memcpy(entries[keep..], gone);
        @memset(marked[keep..], false);
        self.alloc.free(gone);
        self.alloc.free(self.entries);
        self.alloc.free(self.marked);
        self.entries = entries;
        self.marked = marked;
        sortMarkedEntries(self.entries, self.marked, self.sort);
        if (old_name) |name| {
            if (self.rowOf(name)) |row| self.list.selected = row;
        }
        self.clampCursor();
    }

    fn readSorted(self: *Pane, path: []const u8) ![]FileEntry {
        const entries = try lsentries.listDir(self.io, self.alloc, path, .{
            .show_hidden = self.show_hidden,
            .stat = true,
        });
        sortEntries(entries, self.sort);
        return entries;
    }

    pub fn setShowHidden(self: *Pane, show: bool) !void {
        if (self.show_hidden == show) return;
        self.show_hidden = show;
        try self.reload();
    }

    /// Re-orders the listing in place and leaves the cursor on the entry
    /// it was on -- the point of a sort is to find something, and having
    /// the cursor jump to whatever slid under its row index is the
    /// opposite of that. Marks travel with their entries (they are
    /// reordered alongside), so a half-built selection survives a sort.
    /// No re-read: nothing on disk changed.
    pub fn setSort(self: *Pane, sort: Sort) void {
        if (std.meta.eql(self.sort, sort)) return;
        self.sort = sort;
        const name: ?[]const u8 = if (self.current()) |e| e.name else null;
        sortMarkedEntries(self.entries, self.marked, sort);
        if (name) |n| {
            if (self.rowOf(n)) |row| self.list.selected = row;
        }
        self.clampCursor();
    }

    // ── Cursor ──────────────────────────────────────────────────────────

    fn clampCursor(self: *Pane) void {
        self.list.clamp(self.rowCount());
    }

    pub fn setCursor(self: *Pane, row: usize) void {
        self.list.set(row, self.rowCount());
    }

    pub fn moveCursor(self: *Pane, delta: i64) void {
        self.list.step(@intCast(delta), self.rowCount(), .clamp);
    }

    pub fn cursorHome(self: *Pane) void {
        self.list.selected = 0;
    }

    pub fn cursorEnd(self: *Pane) void {
        self.list.selected = self.rowCount() -| 1;
    }

    /// Scrolls just far enough that the cursor is within the `visible`
    /// rows starting at `top`, and keeps `top` from leaving blank rows at
    /// the bottom when the listing is long enough to fill them.
    pub fn scrollIntoView(self: *Pane, visible: usize) void {
        self.list.followClamped(@max(visible, 1), self.rowCount());
    }

    /// Scrolls to `top` (a wheel or scrollbar drag) and drags the cursor
    /// along so it stays on screen -- unlike the finder's list, where
    /// scrolling and picking are separate gestures.
    pub fn scrollTo(self: *Pane, top: usize, visible: usize) void {
        const v = @max(visible, 1);
        self.list.scrollTo(top, v, self.rowCount());
        self.list.pullOnScreen(v);
        self.clampCursor();
    }

    // ── Marks ───────────────────────────────────────────────────────────

    pub fn toggleMark(self: *Pane, row: usize) void {
        const first = self.firstEntryRow();
        if (row < first) return;
        const i = row - first;
        if (i < self.marked.len) self.marked[i] = !self.marked[i];
    }

    /// Marks every row from `a` to `b`, both ends included, in either
    /// order: a Shift+click's range. Adds to the marks already there and
    /// never clears one, and the `..` row is skipped like `toggleMark`
    /// skips it.
    pub fn markRange(self: *Pane, a: usize, b: usize) void {
        const first = self.firstEntryRow();
        const lo = @max(@min(a, b), first);
        const hi = @max(a, b);
        if (hi < first) return;
        var i = lo - first;
        while (i <= hi - first and i < self.marked.len) : (i += 1) self.marked[i] = true;
    }

    pub fn markAll(self: *Pane) void {
        @memset(self.marked, true);
    }

    pub fn unmarkAll(self: *Pane) void {
        @memset(self.marked, false);
    }

    pub fn invertMarks(self: *Pane) void {
        for (self.marked) |*m| m.* = !m.*;
    }

    pub fn markedCount(self: *const Pane) usize {
        var n: usize = 0;
        for (self.marked) |m| n += @intFromBool(m);
        return n;
    }

    /// Total size of the marked entries. Directories count as their own
    /// inode size, not their contents -- summing a tree is a later feature.
    pub fn markedBytes(self: *const Pane) u64 {
        var total: u64 = 0;
        for (self.entries, self.marked) |e, m| {
            if (m) total +|= e.size;
        }
        return total;
    }

    /// Total size of everything listed, for the footer. Directories are
    /// left out: their own inode size says nothing about what they hold,
    /// and walking the tree would stall the pane on every directory
    /// change. Hidden entries count only when they're shown, since this
    /// is the size of the listing, not of the directory on disk.
    pub fn totalBytes(self: *const Pane) u64 {
        var total: u64 = 0;
        for (self.entries) |e| {
            if ((e.link_target_kind orelse e.kind) == .directory) continue;
            total +|= e.size;
        }
        return total;
    }

    /// What an operation should act on: the marked entries, or else the
    /// cursor's entry. Empty when nothing is marked and the cursor is on
    /// `..`. The paths are borrowed from the pane; the caller frees only
    /// the returned slice.
    ///
    /// Deleted entries (`FileEntry.deleted`) are left out: there's no
    /// file to act on. `pathSelection` has them, for copying paths.
    pub fn selection(self: *const Pane, alloc: std.mem.Allocator) ![][]const u8 {
        return self.selectionPaths(alloc, false);
    }

    /// `selection` with the deleted entries too: what Ctrl+Shift+C copies.
    pub fn pathSelection(self: *const Pane, alloc: std.mem.Allocator) ![][]const u8 {
        return self.selectionPaths(alloc, true);
    }

    fn selectionPaths(self: *const Pane, alloc: std.mem.Allocator, with_deleted: bool) ![][]const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        errdefer out.deinit(alloc);
        var any_marked = false;
        for (self.entries, self.marked) |e, m| {
            if (!m) continue;
            any_marked = true;
            if (with_deleted or !e.deleted) try out.append(alloc, e.abs_path);
        }
        if (!any_marked) {
            if (self.current()) |e| {
                if (with_deleted or !e.deleted) try out.append(alloc, e.abs_path);
            }
        }
        return out.toOwnedSlice(alloc);
    }

    /// Whether what an operation would act on is all deleted entries
    /// (and there's at least one): the marked ones, or else the cursor's.
    /// What lets the UI say why an operation does nothing.
    pub fn selectionAllDeleted(self: *const Pane) bool {
        var any_marked = false;
        for (self.entries, self.marked) |e, m| {
            if (!m) continue;
            any_marked = true;
            if (!e.deleted) return false;
        }
        if (any_marked) return true;
        const e = self.current() orelse return false;
        return e.deleted;
    }

    /// The first entry `selection` would return: the first marked one,
    /// else the cursor's. What F1's chmod and chown dialogs start from.
    pub fn firstSelected(self: *const Pane) ?*const FileEntry {
        var any_marked = false;
        for (self.entries, self.marked) |*e, m| {
            if (!m) continue;
            any_marked = true;
            if (!e.deleted) return e;
        }
        if (any_marked) return null;
        const e = self.current() orelse return null;
        return if (e.deleted) null else e;
    }

    /// Whether `selection` holds a directory (not a link to one: the
    /// attribute walk doesn't follow links).
    pub fn selectionHasDir(self: *const Pane) bool {
        var any_marked = false;
        for (self.entries, self.marked) |e, m| {
            if (!m or e.deleted) continue;
            any_marked = true;
            if (e.kind == .directory) return true;
        }
        if (any_marked) return false;
        const e = self.current() orelse return false;
        return e.kind == .directory;
    }

    // ── Navigation ──────────────────────────────────────────────────────

    /// Activates the cursor row: `..` goes up, a directory (or a link to
    /// one) is entered, a file is handed back for the caller to open.
    pub fn enter(self: *Pane) !EnterResult {
        if (self.isParentRow(self.list.selected)) {
            _ = try self.upToParentDir();
            return .changed_dir;
        }
        const e = self.current() orelse return .none;
        if (e.deleted) return .{ .deleted = e.name };
        if ((e.link_target_kind orelse e.kind) == .directory) {
            const target = try self.alloc.dupe(u8, e.abs_path);
            defer self.alloc.free(target);
            try self.load(target);
            return .changed_dir;
        }
        return .{ .file = e.abs_path };
    }

    /// Lists `dir` with the cursor on the entry called `name` -- where F3
    /// lands on a file it found. A name the listing doesn't have (it went
    /// away since the search walked) leaves the cursor at the top.
    pub fn reveal(self: *Pane, dir: []const u8, name: []const u8) !void {
        try self.load(dir);
        if (self.rowOf(name)) |row| self.list.selected = row;
    }

    /// Goes to the parent directory with the cursor on the directory just
    /// left, the way every two-pane commander does. False at `/`.
    pub fn upToParentDir(self: *Pane) !bool {
        if (!self.hasParentRow()) return false;
        const left = try self.alloc.dupe(u8, std.fs.path.basename(self.path));
        defer self.alloc.free(left);
        const parent = try self.alloc.dupe(u8, std.fs.path.dirname(self.path) orelse "/");
        defer self.alloc.free(parent);
        try self.load(parent);
        if (self.rowOf(left)) |row| self.list.selected = row;
        return true;
    }

    /// The pane's directory is gone (deleted, or moved away): shows the
    /// nearest ancestor that still lists, the cursor at the top: the
    /// entry that led back toward the old directory is the one that went,
    /// so there's nothing to put it on. A visit like any `load`. False,
    /// and the pane left alone, when not even `/` lists; an error other
    /// than a missing directory stops the climb and is returned.
    pub fn climbToExisting(self: *Pane) !bool {
        const start = try self.alloc.dupe(u8, self.path);
        defer self.alloc.free(start);
        // Each step only shortens a slice of `start`, so nothing below
        // allocates or frees.
        var dir: []const u8 = start;
        while (std.fs.path.dirname(dir)) |parent| {
            self.load(parent) catch |err| switch (err) {
                error.FileNotFound, error.NotDir => {
                    dir = parent;
                    continue;
                },
                else => return err,
            };
            return true;
        }
        return false;
    }

    /// Alt+Left: the directory shown before this one, with the cursor on
    /// the entry it was on when the pane left. False when there's
    /// nothing further back. A directory that's gone since is an error,
    /// and the pane (and its history) stays where it is.
    pub fn back(self: *Pane) !bool {
        return self.step(-1);
    }

    /// Alt+Right: undoes a `back`. False when there's nothing ahead.
    pub fn forward(self: *Pane) !bool {
        return self.step(1);
    }

    fn step(self: *Pane, delta: isize) !bool {
        const target = (if (delta < 0) self.history.backTarget() else self.history.forwardTarget()) orelse return false;
        // `showDir` changes only the current spot's cursor and appends
        // nothing, so `target` stays valid through it.
        try self.showDir(target.path);
        try self.history.stepped(delta);
        if (target.cursor) |name| {
            if (self.rowOf(name)) |row| self.list.selected = row;
        }
        return true;
    }
};

/// Directories (and links to them) first, then everything else; each
/// group ordered by `sort`.
pub fn sortEntries(entries: []FileEntry, sort: Sort) void {
    std.mem.sort(FileEntry, entries, sort, lessThan);
}

/// `sortEntries`, keeping a parallel `marked` array in step so a mark
/// stays on the entry it was put on rather than on a row index.
/// `std.mem.sort` can't carry a second slice, so this sorts an index
/// permutation and permutes both through it.
fn sortMarkedEntries(entries: []FileEntry, marked: []bool, sort: Sort) void {
    std.debug.assert(entries.len == marked.len);
    // Insertion sort over the (already near-ordered) slices, moving both
    // together. A directory listing is small and this runs on a header
    // click, so the simple form beats allocating a permutation.
    var i: usize = 1;
    while (i < entries.len) : (i += 1) {
        const e = entries[i];
        const m = marked[i];
        var j = i;
        while (j > 0 and lessThan(sort, e, entries[j - 1])) : (j -= 1) {
            entries[j] = entries[j - 1];
            marked[j] = marked[j - 1];
        }
        entries[j] = e;
        marked[j] = m;
    }
}

fn isDir(e: FileEntry) bool {
    return (e.link_target_kind orelse e.kind) == .directory;
}

/// The extension of `name`: what follows its last dot, empty when there
/// isn't one or the name is a dotfile with nothing after the dot (a
/// leading dot is the hidden marker, not an extension).
fn extOf(name: []const u8) []const u8 {
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return "";
    if (dot == 0) return "";
    return name[dot + 1 ..];
}

/// Directories always lead, whichever way the rest is pointing; past
/// that, descending is simply the ascending comparison with the pair
/// swapped, which keeps the comparator consistent for free (two entries
/// that tie compare `false` both ways, as `std.mem.sort` requires).
fn lessThan(sort: Sort, a: FileEntry, b: FileEntry) bool {
    const ad = isDir(a);
    const bd = isDir(b);
    if (ad != bd) return ad;
    return switch (sort.dir) {
        .ascending => orderedBefore(sort.key, a, b),
        .descending => orderedBefore(sort.key, b, a),
    };
}

fn orderedBefore(key: SortKey, a: FileEntry, b: FileEntry) bool {
    return switch (key) {
        .name => lsentries.nameLessThan(a.name, b.name),
        .ext => blk: {
            const ae = extOf(a.name);
            const be = extOf(b.name);
            if (!std.ascii.eqlIgnoreCase(ae, be)) break :blk lsentries.nameLessThan(ae, be);
            break :blk lsentries.nameLessThan(a.name, b.name);
        },
        // Size and time tie constantly -- every directory reports the
        // same size, a build writes a hundred files in the same second --
        // so both fall back to the name, or the order within a tie would
        // depend on the sort's internals.
        .size => if (a.size != b.size) a.size < b.size else lsentries.nameLessThan(a.name, b.name),
        .time => if (a.mtime_sec != b.mtime_sec) a.mtime_sec < b.mtime_sec else lsentries.nameLessThan(a.name, b.name),
    };
}

fn hasName(entries: []const FileEntry, name: []const u8) bool {
    for (entries) |e| {
        if (std.mem.eql(u8, e.name, name)) return true;
    }
    return false;
}

/// A deep copy of `e`, owned by `alloc` (`lsentries.freeEntry`).
fn copyEntry(alloc: std.mem.Allocator, e: FileEntry) !FileEntry {
    var out = e;
    out.name = try alloc.dupe(u8, e.name);
    errdefer alloc.free(out.name);
    out.abs_path = try alloc.dupe(u8, e.abs_path);
    errdefer alloc.free(out.abs_path);
    out.link_target = if (e.link_target) |t| try alloc.dupe(u8, t) else null;
    return out;
}
