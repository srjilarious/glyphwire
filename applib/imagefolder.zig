// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! The images next to the one being viewed, in the order a person
//! expects to flip through them: `gw-view --interactive`'s
//! PageUp/PageDown and `[`/`]`.
//!
//! The list is taken once, when the viewer opens. A file added later
//! isn't picked up and a file removed later fails to load when you reach
//! it (the viewer drops it then, see `Folder.remove`); rescanning on
//! every step would cost a directory read per keystroke for a case that
//! rarely matters while looking at pictures.
//!
//! Membership is by extension, not by sniffing the bytes the way
//! `glyphwire.detectImageFormat` does for the file actually shown:
//! sniffing would mean opening every file in a folder of, say, a camera
//! dump just to build the list. A misnamed file is caught when it's
//! loaded and skipped like a removed one.

const std = @import("std");

/// Extensions, lower-case, of the formats glyphwire decodes.
const image_exts = [_][]const u8{ ".png", ".jpg", ".jpeg", ".bmp", ".gif" };

/// Whether `name` looks like an image this viewer can show: one of
/// `image_exts`, in any case, and not a dotfile.
pub fn isImageName(name: []const u8) bool {
    if (name.len == 0 or name[0] == '.') return false;
    const ext = std.fs.path.extension(name);
    for (image_exts) |want| {
        if (std.ascii.eqlIgnoreCase(ext, want)) return true;
    }
    return false;
}

/// "Natural" order: letters compare without regard to case and a run of
/// digits compares as the number it spells, so `img2.png` comes before
/// `img10.png` the way a file manager lists them. Equal numbers with
/// different zero padding (`01` vs `1`) and names equal but for case
/// fall back to plain byte order, so the order is total and stable
/// across runs.
pub fn naturalLessThan(a: []const u8, b: []const u8) bool {
    return naturalOrder(a, b) == .lt;
}

pub fn naturalOrder(a: []const u8, b: []const u8) std.math.Order {
    var i: usize = 0;
    var j: usize = 0;
    while (i < a.len and j < b.len) {
        if (std.ascii.isDigit(a[i]) and std.ascii.isDigit(b[j])) {
            const ra = digitRun(a, i);
            const rb = digitRun(b, j);
            const ord = compareNumbers(a[ra.start..ra.end], b[rb.start..rb.end]);
            if (ord != .eq) return ord;
            i = ra.end;
            j = rb.end;
            continue;
        }
        const ca = std.ascii.toLower(a[i]);
        const cb = std.ascii.toLower(b[j]);
        if (ca != cb) return std.math.order(ca, cb);
        i += 1;
        j += 1;
    }
    // One name is a prefix of the other (in natural terms): the shorter
    // goes first.
    const rest = std.math.order(a.len - i, b.len - j);
    if (rest != .eq) return rest;
    return std.mem.order(u8, a, b);
}

const Run = struct { start: usize, end: usize };

/// The digits starting at `from`, with leading zeros skipped in `start`
/// so the comparison below can go by length first.
fn digitRun(s: []const u8, from: usize) Run {
    var end = from;
    while (end < s.len and std.ascii.isDigit(s[end])) end += 1;
    var start = from;
    while (start + 1 < end and s[start] == '0') start += 1;
    return .{ .start = start, .end = end };
}

/// Two digit strings without leading zeros, by value: a longer one is
/// bigger, equal lengths compare digit by digit. No integer parse, so a
/// 30-digit timestamp can't overflow.
fn compareNumbers(a: []const u8, b: []const u8) std.math.Order {
    if (a.len != b.len) return std.math.order(a.len, b.len);
    return std.mem.order(u8, a, b);
}

pub const Direction = enum { next, prev };

/// One folder's images by name, naturally sorted, and which one is
/// showing.
pub const Folder = struct {
    alloc: std.mem.Allocator,
    /// The directory as given (`.` for a bare file name), owned. File
    /// paths are this joined with a name.
    dir: []u8,
    /// Base names, owned, in `naturalLessThan` order.
    names: std.ArrayList([]u8) = .empty,
    /// The one showing. Always a valid index while `names` isn't empty.
    index: usize = 0,

    /// The images in `path`'s directory, positioned on `path` itself.
    /// `path`'s own name is listed even when `isImageName` would leave
    /// it out (a PNG called `logo`), so what you opened is always in the
    /// list. A directory that can't be read gives a folder of just that
    /// one file.
    pub fn open(io: std.Io, alloc: std.mem.Allocator, path: []const u8) !Folder {
        const dir_name = std.fs.path.dirname(path) orelse ".";
        const base = std.fs.path.basename(path);

        var self: Folder = .{ .alloc = alloc, .dir = try alloc.dupe(u8, dir_name) };
        errdefer self.deinit();

        var listed_self = false;
        if (std.Io.Dir.cwd().openDir(io, dir_name, .{ .iterate = true })) |opened| {
            var dir = opened;
            defer dir.close(io);
            var it = dir.iterate();
            while (it.next(io) catch null) |entry| {
                switch (entry.kind) {
                    .file, .sym_link, .unknown => {},
                    else => continue,
                }
                const is_self = std.mem.eql(u8, entry.name, base);
                if (!is_self and !isImageName(entry.name)) continue;
                if (is_self) listed_self = true;
                try self.append(entry.name);
            }
        } else |_| {}
        if (!listed_self) try self.append(base);

        std.mem.sort([]u8, self.names.items, {}, struct {
            fn lessThan(_: void, a: []u8, b: []u8) bool {
                return naturalLessThan(a, b);
            }
        }.lessThan);
        self.index = self.find(base) orelse 0;
        return self;
    }

    fn append(self: *Folder, name: []const u8) !void {
        const owned = try self.alloc.dupe(u8, name);
        errdefer self.alloc.free(owned);
        try self.names.append(self.alloc, owned);
    }

    pub fn deinit(self: *Folder) void {
        for (self.names.items) |n| self.alloc.free(n);
        self.names.deinit(self.alloc);
        self.alloc.free(self.dir);
    }

    fn find(self: *const Folder, name: []const u8) ?usize {
        for (self.names.items, 0..) |n, i| {
            if (std.mem.eql(u8, n, name)) return i;
        }
        return null;
    }

    pub fn count(self: *const Folder) usize {
        return self.names.items.len;
    }

    pub fn currentName(self: *const Folder) []const u8 {
        return self.names.items[self.index];
    }

    /// The index one step from the current one in `dir`, or null at
    /// either end when not wrapping. A one-image folder has nowhere to
    /// go either way: wrapping back onto the same image would reload it
    /// for nothing.
    pub fn neighbor(self: *const Folder, dir: Direction, wrap: bool) ?usize {
        const n = self.count();
        if (n < 2) return null;
        return switch (dir) {
            .next => if (self.index + 1 < n) self.index + 1 else if (wrap) 0 else null,
            .prev => if (self.index > 0) self.index - 1 else if (wrap) n - 1 else null,
        };
    }

    /// `dir/name` for entry `i`, allocated.
    pub fn pathAt(self: *const Folder, alloc: std.mem.Allocator, i: usize) ![]u8 {
        return std.fs.path.join(alloc, &.{ self.dir, self.names.items[i] });
    }

    /// Drops entry `i` (a file that has gone or won't load) and keeps
    /// `index` on the same image, or on the one that took `i`'s place
    /// when `i` was the current one. Never empties the list: the last
    /// entry stays, since something is still on screen.
    pub fn remove(self: *Folder, i: usize) void {
        if (self.count() <= 1) return;
        self.alloc.free(self.names.orderedRemove(i));
        if (i < self.index) self.index -= 1;
        if (self.index >= self.count()) self.index = self.count() - 1;
    }
};
