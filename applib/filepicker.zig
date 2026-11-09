// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: MPL-2.0

//! The model behind the file dialog (`filedialog.zig`): one directory's
//! listing, the places beside it, the file-type filters, the name field
//! and what Enter means. No client: `tests/filedialog_tests.zig` drives
//! it over a scratch directory.
//!
//! **Three modes.** `open_file` lists folders and the files the current
//! filter lets through, and Enter on a file picks it. `pick_dir` lists
//! folders only, with a `.` row on top that picks the folder being
//! shown. `save_file` lists like `open_file`, but the name field is the
//! name to write rather than a filter; an existing file is not picked
//! straight away but reported as `.confirm`, and the dialog asks.
//!
//! **The name field.** In `open_file` and `pick_dir` what is typed
//! narrows the listing (`fuzzy.matches`) and the highlight jumps to the
//! first name that starts with it. Anything with a `/` in it, or a
//! leading `~`, is a path instead: the listing stops narrowing, and
//! Enter goes there (a folder) or picks it (a file). That is how a
//! person who knows where they're going gets there without clicking.
//!
//! **Which Enter wins in `save_file`.** The field and the list both
//! have a claim on it there. Whichever was touched last does: typing a
//! name and pressing Enter writes that name even with a folder
//! highlighted, while moving onto a folder and pressing Enter goes into
//! it. Moving onto a file copies its name into the field, so Enter then
//! writes over it (after the question).

const std = @import("std");
const ListCursor = @import("listcursor").ListCursor;
const LineEdit = @import("lineedit.zig").LineEdit;
const entries_mod = @import("entries.zig");
const homepath = @import("homepath.zig");
const fuzzy = @import("fuzzy.zig");

pub const Mode = enum { open_file, pick_dir, save_file };

/// A named set of file-name patterns: `*` for any run of characters,
/// `?` for one, matched without regard to ASCII case (`*.jpg` takes
/// `IMG.JPG`). No patterns lets every file through.
pub const Filter = struct {
    label: []const u8,
    patterns: []const []const u8 = &.{},

    pub fn matches(self: Filter, name: []const u8) bool {
        if (self.patterns.len == 0) return true;
        for (self.patterns) |p| {
            if (globMatch(p, name)) return true;
        }
        return false;
    }
};

pub const all_files: Filter = .{ .label = "All files" };

/// A shortcut in the places column: home, a workspace folder, `/`.
pub const Place = struct {
    label: []const u8,
    path: []const u8,
};

pub const Kind = enum {
    /// `pick_dir`'s `.` row: the folder being shown.
    here,
    /// `..`.
    up,
    dir,
    file,
};

pub const Entry = struct {
    /// Owned; `.` and `..` for the two synthetic rows.
    name: []u8,
    kind: Kind,
    size: u64 = 0,
    mtime_sec: i64 = 0,
    /// A symlink, listed as what it points at.
    link: bool = false,

    pub fn isSynthetic(self: *const Entry) bool {
        return self.kind == .here or self.kind == .up;
    }
};

/// Which part of the dialog the arrow keys move. Typed text always goes
/// to the name field.
pub const Focus = enum { list, places, filter };

pub const Options = struct {
    mode: Mode = .open_file,
    /// Absolute. A folder that can't be read falls back to `home`, then
    /// `/`.
    start_dir: []const u8,
    /// The name field's starting text (`save_file`'s suggested name).
    name: []const u8 = "",
    /// Copied. `all_files` is added at the end unless one of these
    /// already lets everything through; ignored in `pick_dir`.
    filters: []const Filter = &.{},
    places: []const Place = &.{},
    show_hidden: bool = false,
    home: ?[]const u8 = null,
};

/// What Enter (or a double click) came to.
pub const Activation = union(enum) {
    /// Nothing to report: it moved into a folder, or said why not on
    /// `message`.
    none,
    /// The path picked, absolute and owned by the caller.
    accept: []u8,
    /// `save_file` named a file that exists: `pending_replace` holds it
    /// until `confirmReplace` or `cancelReplace`.
    confirm,
};

pub const Picker = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    mode: Mode,
    /// The folder shown, absolute and normalized. Owned.
    dir: []u8,
    home: ?[]u8 = null,
    places: []Place = &.{},
    filters: []Filter = &.{},
    filter_index: usize = 0,
    show_hidden: bool,
    /// The folder's rows after the hidden, mode and type filters, sorted
    /// folders first. The synthetic rows lead.
    all: std.ArrayList(Entry) = .empty,
    /// Indices into `all` that the name field lets through.
    shown: std.ArrayList(usize) = .empty,
    list: ListCursor = .{},
    place_cursor: usize = 0,
    name: LineEdit = .empty,
    focus: Focus = .list,
    /// The name field was edited after the list last moved; see the top.
    typed: bool = false,
    /// `save_file`'s existing file, waiting on yes or no. Owned.
    pending_replace: ?[]u8 = null,
    /// The last thing that went wrong (an unreadable folder, a typed
    /// path that isn't there), shown until the next key. Owned.
    message: ?[]u8 = null,

    pub fn init(alloc: std.mem.Allocator, io: std.Io, opts: Options) !Picker {
        var p: Picker = .{
            .alloc = alloc,
            .io = io,
            .mode = opts.mode,
            .dir = try alloc.dupe(u8, "/"),
            .show_hidden = opts.show_hidden,
        };
        errdefer p.deinit();
        if (opts.home) |h| p.home = try alloc.dupe(u8, h);
        try p.copyPlaces(opts.places);
        if (opts.mode != .pick_dir) try p.copyFilters(opts.filters);
        try p.name.setText(alloc, opts.name);
        p.typed = opts.name.len > 0;

        // The first of these that can be listed.
        const candidates = [_]?[]const u8{ opts.start_dir, opts.home, "/" };
        for (candidates) |c| {
            const d = c orelse continue;
            if (p.setDir(d)) break;
        }
        p.clearMessage();
        return p;
    }

    pub fn deinit(self: *Picker) void {
        self.freeEntries();
        self.all.deinit(self.alloc);
        self.shown.deinit(self.alloc);
        for (self.places) |pl| {
            self.alloc.free(pl.label);
            self.alloc.free(pl.path);
        }
        self.alloc.free(self.places);
        for (self.filters) |f| freeFilter(self.alloc, f);
        self.alloc.free(self.filters);
        self.name.deinit(self.alloc);
        self.alloc.free(self.dir);
        if (self.home) |h| self.alloc.free(h);
        if (self.pending_replace) |r| self.alloc.free(r);
        if (self.message) |m| self.alloc.free(m);
        self.* = undefined;
    }

    fn copyPlaces(self: *Picker, places: []const Place) !void {
        var out: std.ArrayList(Place) = .empty;
        errdefer {
            for (out.items) |pl| {
                self.alloc.free(pl.label);
                self.alloc.free(pl.path);
            }
            out.deinit(self.alloc);
        }
        for (places) |pl| {
            const label = try self.alloc.dupe(u8, pl.label);
            errdefer self.alloc.free(label);
            const path = try self.alloc.dupe(u8, pl.path);
            errdefer self.alloc.free(path);
            try out.append(self.alloc, .{ .label = label, .path = path });
        }
        self.places = try out.toOwnedSlice(self.alloc);
    }

    fn copyFilters(self: *Picker, filters: []const Filter) !void {
        var out: std.ArrayList(Filter) = .empty;
        errdefer {
            for (out.items) |f| freeFilter(self.alloc, f);
            out.deinit(self.alloc);
        }
        var has_all = false;
        for (filters) |f| {
            if (f.patterns.len == 0) has_all = true;
            const copy = try dupeFilter(self.alloc, f);
            errdefer freeFilter(self.alloc, copy);
            try out.append(self.alloc, copy);
        }
        if (!has_all) {
            const copy = try dupeFilter(self.alloc, all_files);
            errdefer freeFilter(self.alloc, copy);
            try out.append(self.alloc, copy);
        }
        self.filters = try out.toOwnedSlice(self.alloc);
    }

    fn freeEntries(self: *Picker) void {
        for (self.all.items) |e| self.alloc.free(e.name);
        self.all.clearRetainingCapacity();
        self.shown.clearRetainingCapacity();
    }

    pub fn clearMessage(self: *Picker) void {
        if (self.message) |m| self.alloc.free(m);
        self.message = null;
    }

    /// Replaces `message`. Allocation failure just leaves it empty: a
    /// note that can't be shown is no reason to fail the key.
    pub fn setMessage(self: *Picker, comptime fmt: []const u8, args: anytype) void {
        self.clearMessage();
        self.message = std.fmt.allocPrint(self.alloc, fmt, args) catch null;
    }

    /// The filter in force, or `all_files` when there are none.
    pub fn filter(self: *const Picker) Filter {
        if (self.filters.len == 0) return all_files;
        return self.filters[self.filter_index];
    }

    /// Shows `path` (absolute, or relative to the folder shown). False,
    /// with the folder unchanged and the reason on `message`, when it
    /// can't be listed.
    pub fn setDir(self: *Picker, path: []const u8) bool {
        const abs = std.fs.path.resolve(self.alloc, &.{ self.dir, path }) catch {
            self.setMessage("out of memory", .{});
            return false;
        };
        const listing = entries_mod.listDir(self.io, self.alloc, abs, .{ .show_hidden = self.show_hidden, .stat = true }) catch |err| {
            self.setMessage("can't open {s}: {t}", .{ abs, err });
            self.alloc.free(abs);
            return false;
        };
        defer entries_mod.freeEntries(self.alloc, listing);
        self.fill(abs, listing) catch {
            self.setMessage("out of memory", .{});
            self.alloc.free(abs);
            return false;
        };
        self.alloc.free(self.dir);
        self.dir = abs;
        self.list.reset();
        self.clearMessage();
        // A filter typed for the old folder means nothing in the new one,
        // but a path being typed still does.
        if (!self.nameIsPath() and self.mode != .save_file) self.name.clear();
        if (self.mode != .save_file) self.typed = false;
        self.refilter();
        return true;
    }

    /// Re-reads the folder shown, keeping the highlight on the same name
    /// if it is still there.
    pub fn rescan(self: *Picker) void {
        const keep: ?[]u8 = if (self.selected()) |e| self.alloc.dupe(u8, e.name) catch null else null;
        defer if (keep) |k| self.alloc.free(k);
        const dir = self.alloc.dupe(u8, self.dir) catch return;
        defer self.alloc.free(dir);
        const name = self.alloc.dupe(u8, self.name.text()) catch return;
        defer self.alloc.free(name);
        const typed = self.typed;
        if (!self.setDir(dir)) return;
        self.name.setText(self.alloc, name) catch {};
        self.typed = typed;
        self.refilter();
        if (keep) |k| _ = self.selectName(k);
    }

    /// `dir`'s listing turned into rows: `.` (picking a folder) and `..`
    /// (anywhere but `/`) first, then the folders and files sorted
    /// folders first. Hidden files were already left out by `listDir`;
    /// this drops what the mode and the filter don't want.
    fn fill(self: *Picker, dir: []const u8, listing: []const entries_mod.FileEntry) !void {
        self.freeEntries();
        if (self.mode == .pick_dir) try self.appendSynthetic(".", .here);
        if (std.fs.path.dirname(dir) != null) try self.appendSynthetic("..", .up);
        const first_real = self.all.items.len;
        const f = self.filter();
        for (listing) |le| {
            const kind: Kind = switch (le.kind) {
                .directory => .dir,
                .file => .file,
                .sym_link => if (le.link_target_kind == .directory) .dir else .file,
                .other => continue,
            };
            if (kind == .file and (self.mode == .pick_dir or !f.matches(le.name))) continue;
            const name = try self.alloc.dupe(u8, le.name);
            errdefer self.alloc.free(name);
            try self.all.append(self.alloc, .{
                .name = name,
                .kind = kind,
                .size = le.size,
                .mtime_sec = le.mtime_sec,
                .link = le.kind == .sym_link,
            });
        }
        std.mem.sort(Entry, self.all.items[first_real..], {}, entryLessThan);
    }

    fn appendSynthetic(self: *Picker, name: []const u8, kind: Kind) !void {
        const owned = try self.alloc.dupe(u8, name);
        errdefer self.alloc.free(owned);
        try self.all.append(self.alloc, .{ .name = owned, .kind = kind });
    }

    /// Whether the name field holds a path to go to rather than a name
    /// in this folder: a `/` anywhere, a leading `~`, or `..`.
    pub fn nameIsPath(self: *const Picker) bool {
        const t = self.name.text();
        return std.mem.indexOfScalar(u8, t, '/') != null or
            homepath.isHomeRelative(t) or std.mem.eql(u8, t, "..");
    }

    /// `shown` from `all` and the name field, and the highlight moved
    /// onto the best match for what was typed.
    pub fn refilter(self: *Picker) void {
        self.shown.clearRetainingCapacity();
        const narrow = self.mode != .save_file and !self.nameIsPath();
        const q = if (narrow) self.name.text() else "";
        for (self.all.items, 0..) |*e, i| {
            if (e.isSynthetic() or fuzzy.matches(e.name, q)) {
                self.shown.append(self.alloc, i) catch return;
            }
        }
        self.list.clamp(self.shown.items.len);
        if (q.len > 0) self.selectBestMatch(q);
    }

    /// The first shown name starting with `q` (ASCII case aside), else
    /// the first one that isn't `.` or `..`.
    fn selectBestMatch(self: *Picker, q: []const u8) void {
        var first_real: ?usize = null;
        for (self.shown.items, 0..) |ai, row| {
            const e = &self.all.items[ai];
            if (e.isSynthetic()) continue;
            if (first_real == null) first_real = row;
            if (startsWithIgnoreCase(e.name, q)) {
                self.list.selected = row;
                return;
            }
        }
        if (first_real) |r| self.list.selected = r;
    }

    /// Highlights the row called `name`. False when it isn't shown.
    pub fn selectName(self: *Picker, name: []const u8) bool {
        for (self.shown.items, 0..) |ai, row| {
            if (std.mem.eql(u8, self.all.items[ai].name, name)) {
                self.list.selected = row;
                return true;
            }
        }
        return false;
    }

    pub fn shownCount(self: *const Picker) usize {
        return self.shown.items.len;
    }

    pub fn shownAt(self: *const Picker, row: usize) ?*const Entry {
        if (row >= self.shown.items.len) return null;
        return &self.all.items[self.shown.items[row]];
    }

    pub fn selected(self: *const Picker) ?*const Entry {
        return self.shownAt(self.list.selected);
    }

    // ── Moving ──────────────────────────────────────────────────────────

    /// The list highlight moved by `delta` rows (the keyboard).
    pub fn moveCursor(self: *Picker, delta: isize) void {
        self.list.step(delta, self.shown.items.len, .clamp);
        self.listMoved();
    }

    /// The list highlight put on `row` (a click).
    pub fn setCursor(self: *Picker, row: usize) void {
        self.list.set(row, self.shown.items.len);
        self.listMoved();
    }

    /// The list now has the last word over the field, and in
    /// `save_file` a file's name is the name to write.
    fn listMoved(self: *Picker) void {
        self.typed = false;
        if (self.mode != .save_file) return;
        const e = self.selected() orelse return;
        if (e.kind == .file) self.name.setText(self.alloc, e.name) catch {};
    }

    pub fn follow(self: *Picker, rows: usize) void {
        self.list.followClamped(rows, self.shown.items.len);
    }

    pub fn clampScroll(self: *Picker, rows: usize) void {
        self.list.clampTop(rows, self.shown.items.len);
    }

    /// The name field was edited.
    pub fn nameEdited(self: *Picker) void {
        self.typed = true;
        self.refilter();
    }

    /// Up a level, with the folder just left highlighted. False at `/`.
    pub fn goUp(self: *Picker) bool {
        const parent = std.fs.path.dirname(self.dir) orelse return false;
        const child = self.alloc.dupe(u8, std.fs.path.basename(self.dir)) catch return false;
        defer self.alloc.free(child);
        const parent_copy = self.alloc.dupe(u8, parent) catch return false;
        defer self.alloc.free(parent_copy);
        if (!self.setDir(parent_copy)) return false;
        _ = self.selectName(child);
        return true;
    }

    pub fn goToPlace(self: *Picker, index: usize) bool {
        if (index >= self.places.len) return false;
        self.place_cursor = index;
        return self.setDir(self.places[index].path);
    }

    /// The place whose folder is the one shown, for the places column to
    /// mark.
    pub fn currentPlace(self: *const Picker) ?usize {
        for (self.places, 0..) |pl, i| {
            if (std.mem.eql(u8, pl.path, self.dir)) return i;
        }
        return null;
    }

    pub fn movePlace(self: *Picker, delta: isize) void {
        if (self.places.len == 0) return;
        var c: ListCursor = .{ .selected = self.place_cursor };
        c.step(delta, self.places.len, .clamp);
        self.place_cursor = c.selected;
    }

    /// The next (or previous) filter, wrapping, and the listing redone
    /// for it.
    pub fn cycleFilter(self: *Picker, delta: isize) void {
        if (self.filters.len < 2) return;
        var c: ListCursor = .{ .selected = self.filter_index };
        c.step(delta, self.filters.len, .wrap);
        self.filter_index = c.selected;
        self.rescan();
    }

    pub fn toggleHidden(self: *Picker) void {
        self.show_hidden = !self.show_hidden;
        self.rescan();
    }

    /// The next focus stop: list, places (when there are any), filter
    /// (when there is a choice), and round.
    pub fn cycleFocus(self: *Picker, forward: bool) void {
        const order = [_]Focus{ .list, .places, .filter };
        var i: usize = @intFromEnum(self.focus);
        for (0..order.len) |_| {
            i = if (forward) (i + 1) % order.len else (i + order.len - 1) % order.len;
            const f = order[i];
            if (f == .places and self.places.len == 0) continue;
            if (f == .filter and self.filters.len < 2) continue;
            self.focus = f;
            return;
        }
    }

    // ── Picking ─────────────────────────────────────────────────────────

    /// The name field as an absolute path: `~` expanded, relative to the
    /// folder shown. Caller owns it.
    pub fn typedPath(self: *const Picker) ![]u8 {
        const t = self.name.text();
        const expanded = try homepath.expandHomeAlloc(self.alloc, t, self.home);
        defer self.alloc.free(expanded);
        return std.fs.path.resolve(self.alloc, &.{ self.dir, expanded });
    }

    /// Enter. `pick_highlighted` (Ctrl+Enter) picks a highlighted folder
    /// in `pick_dir` rather than going into it.
    pub fn activate(self: *Picker, pick_highlighted: bool) !Activation {
        self.clearMessage();
        const t = self.name.text();
        if (t.len > 0 and self.nameIsPath()) return self.activatePath();
        if (self.mode == .save_file and t.len > 0 and (self.typed or self.selectedIs(.file) or self.selected() == null)) {
            const path = try std.fs.path.join(self.alloc, &.{ self.dir, t });
            errdefer self.alloc.free(path);
            return self.pickPath(path);
        }
        const e = self.selected() orelse {
            if (self.mode == .pick_dir) return .{ .accept = try self.alloc.dupe(u8, self.dir) };
            return .none;
        };
        switch (e.kind) {
            .here => return .{ .accept = try self.alloc.dupe(u8, self.dir) },
            .up => {
                if (pick_highlighted and self.mode == .pick_dir) {
                    const parent = std.fs.path.dirname(self.dir) orelse self.dir;
                    return .{ .accept = try self.alloc.dupe(u8, parent) };
                }
                _ = self.goUp();
                return .none;
            },
            .dir => {
                const path = try std.fs.path.join(self.alloc, &.{ self.dir, e.name });
                if (pick_highlighted and self.mode == .pick_dir) return .{ .accept = path };
                defer self.alloc.free(path);
                _ = self.setDir(path);
                return .none;
            },
            .file => {
                const path = try std.fs.path.join(self.alloc, &.{ self.dir, e.name });
                errdefer self.alloc.free(path);
                return self.pickPath(path);
            },
        }
    }

    fn selectedIs(self: *const Picker, kind: Kind) bool {
        const e = self.selected() orelse return false;
        return e.kind == kind;
    }

    /// Enter with a path in the field: a folder is gone to, a file is
    /// picked (or, saving, asked about), and a name that isn't there is
    /// picked only when saving into a folder that is.
    fn activatePath(self: *Picker) !Activation {
        const path = try self.typedPath();
        errdefer self.alloc.free(path);
        const st = std.Io.Dir.cwd().statFile(self.io, path, .{}) catch null;
        if (st) |s| {
            if (s.kind == .directory) {
                defer self.alloc.free(path);
                self.name.clear();
                _ = self.setDir(path);
                return .none;
            }
            if (self.mode == .pick_dir) {
                self.setMessage("not a folder: {s}", .{path});
                self.alloc.free(path);
                return .none;
            }
            return self.pickPath(path);
        }
        if (self.mode == .save_file) return self.pickPath(path);
        self.setMessage("no such file or folder: {s}", .{path});
        self.alloc.free(path);
        return .none;
    }

    /// `path` (owned, handed on) as the answer -- unless saving over a
    /// file that exists, which waits for a yes, or into a folder that
    /// doesn't, which can't happen. A folder named in `save_file` is gone
    /// into instead.
    fn pickPath(self: *Picker, path: []u8) !Activation {
        if (self.mode != .save_file) return .{ .accept = path };
        const st = std.Io.Dir.cwd().statFile(self.io, path, .{}) catch null;
        if (st) |s| {
            if (s.kind == .directory) {
                defer self.alloc.free(path);
                self.name.clear();
                _ = self.setDir(path);
                return .none;
            }
            if (self.pending_replace) |old| self.alloc.free(old);
            self.pending_replace = path;
            return .confirm;
        }
        const parent = std.fs.path.dirname(path) orelse "/";
        const parent_st = std.Io.Dir.cwd().statFile(self.io, parent, .{}) catch null;
        if (parent_st == null or parent_st.?.kind != .directory) {
            self.setMessage("no such folder: {s}", .{parent});
            self.alloc.free(path);
            return .none;
        }
        return .{ .accept = path };
    }

    /// Yes to the replace question: the waiting path, now the caller's.
    pub fn confirmReplace(self: *Picker) ?[]u8 {
        const p = self.pending_replace orelse return null;
        self.pending_replace = null;
        return p;
    }

    pub fn cancelReplace(self: *Picker) void {
        if (self.pending_replace) |p| self.alloc.free(p);
        self.pending_replace = null;
    }
};

fn dupeFilter(alloc: std.mem.Allocator, f: Filter) !Filter {
    const label = try alloc.dupe(u8, f.label);
    errdefer alloc.free(label);
    const pats = try alloc.alloc([]const u8, f.patterns.len);
    var n: usize = 0;
    errdefer {
        for (pats[0..n]) |p| alloc.free(p);
        alloc.free(pats);
    }
    for (f.patterns) |p| {
        pats[n] = try alloc.dupe(u8, p);
        n += 1;
    }
    return .{ .label = label, .patterns = pats };
}

fn freeFilter(alloc: std.mem.Allocator, f: Filter) void {
    alloc.free(f.label);
    for (f.patterns) |p| alloc.free(p);
    alloc.free(f.patterns);
}

/// Folders before files, then `entries.nameLessThan` (case-insensitive).
fn entryLessThan(_: void, a: Entry, b: Entry) bool {
    if ((a.kind == .dir) != (b.kind == .dir)) return a.kind == .dir;
    return entries_mod.nameLessThan(a.name, b.name);
}

fn startsWithIgnoreCase(s: []const u8, prefix: []const u8) bool {
    if (prefix.len > s.len) return false;
    return std.ascii.eqlIgnoreCase(s[0..prefix.len], prefix);
}

/// `name` against a pattern of `*` (any run, the empty one included),
/// `?` (one byte) and literal bytes, ASCII case aside. The classic
/// backtrack-to-the-last-star walk: linear for patterns with one `*`,
/// which is every file-type filter.
pub fn globMatch(pattern: []const u8, name: []const u8) bool {
    var p: usize = 0;
    var n: usize = 0;
    var star: ?usize = null;
    var star_n: usize = 0;
    while (n < name.len) {
        if (p < pattern.len and (pattern[p] == '?' or std.ascii.toLower(pattern[p]) == std.ascii.toLower(name[n]))) {
            p += 1;
            n += 1;
        } else if (p < pattern.len and pattern[p] == '*') {
            star = p;
            star_n = n;
            p += 1;
        } else if (star) |s| {
            p = s + 1;
            star_n += 1;
            n = star_n;
        } else {
            return false;
        }
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}
