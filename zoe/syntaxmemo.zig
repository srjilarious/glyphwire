// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! The languages picked by hand (`:syntax`, `:setsyntax`), remembered per
//! file so it reopens in the one picked: `syntax` in zoe's state
//! directory (`$XDG_STATE_HOME/glyphwire/zoe`, else
//! `~/.local/state/glyphwire/zoe`), one `<language>\t<absolute path>` per
//! line, oldest first.
//!
//! The language goes first so a path may hold a tab. A path with a
//! newline in it can't be written in this format and is never
//! remembered; it keeps its pick for the session only.
//!
//! Several zoe windows share the file, so `Ui` never writes its own copy
//! back over it: each change re-reads the file, applies the one change
//! (`set`) and writes the result atomically. The last writer of one path
//! wins, and nobody's other entries are lost.
//!
//! A config's `filenames` rules are the way to claim many files at once;
//! this is for the one-off file. It keeps the newest `max_entries` and
//! drops the oldest past that, which a file picked by hand that long ago
//! can stand to lose.
//!
//! Pure apart from `filePath` -- `Ui` does the reading and writing, so
//! `tests/zoe_commands_tests.zig` covers the format without a filesystem.

const std = @import("std");

pub const file_name = "syntax";

/// How many paths are remembered before the oldest go.
pub const max_entries: usize = 2000;

/// Where the file lives, owned: the state directory (`dir`) and the
/// name within it are kept apart for `backup.writeFile`'s atomic write.
/// Null with neither `XDG_STATE_HOME` nor `HOME` set.
pub fn dirPath(alloc: std.mem.Allocator, environ: *const std.process.Environ.Map) !?[]u8 {
    if (environ.get("XDG_STATE_HOME")) |xdg| {
        if (xdg.len > 0) return try std.fs.path.join(alloc, &.{ xdg, "glyphwire", "zoe" });
    }
    const home = environ.get("HOME") orelse return null;
    return try std.fs.path.join(alloc, &.{ home, ".local", "state", "glyphwire", "zoe" });
}

pub const Entry = struct {
    /// Absolute. Owned.
    path: []u8,
    /// Owned.
    lang: []u8,
};

pub const Memo = struct {
    alloc: std.mem.Allocator,
    /// Oldest first; each path at most once.
    entries: std.ArrayList(Entry) = .empty,

    pub fn init(alloc: std.mem.Allocator) Memo {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *Memo) void {
        for (self.entries.items) |e| freeEntry(self.alloc, e);
        self.entries.deinit(self.alloc);
    }

    /// The file's contents as a memo. A malformed line (no tab, an empty
    /// side) is skipped, not an error: the file is a cache. A path listed
    /// twice keeps its later line.
    pub fn parse(alloc: std.mem.Allocator, bytes: []const u8) !Memo {
        var m = Memo.init(alloc);
        errdefer m.deinit();
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            const tab = std.mem.indexOfScalar(u8, line, '\t') orelse continue;
            const lang = line[0..tab];
            const path = line[tab + 1 ..];
            if (lang.len == 0 or path.len == 0) continue;
            try m.set(path, lang);
        }
        return m;
    }

    /// The language remembered for `path`, if any. Borrowed until the
    /// next `set` or `deinit`.
    pub fn get(self: *const Memo, path: []const u8) ?[]const u8 {
        const i = self.indexOf(path) orelse return null;
        return self.entries.items[i].lang;
    }

    /// Remembers `lang` for `path` as the newest entry, or forgets the
    /// path when `lang` is null. A path with a newline is refused
    /// silently, since the format can't hold it.
    pub fn set(self: *Memo, path: []const u8, lang: ?[]const u8) !void {
        if (self.indexOf(path)) |i| freeEntry(self.alloc, self.entries.orderedRemove(i));
        const l = lang orelse return;
        if (std.mem.indexOfScalar(u8, path, '\n') != null) return;
        if (std.mem.indexOfAny(u8, l, "\t\n") != null) return;

        const owned_path = try self.alloc.dupe(u8, path);
        errdefer self.alloc.free(owned_path);
        const owned_lang = try self.alloc.dupe(u8, l);
        errdefer self.alloc.free(owned_lang);
        try self.entries.append(self.alloc, .{ .path = owned_path, .lang = owned_lang });

        while (self.entries.items.len > max_entries) freeEntry(self.alloc, self.entries.orderedRemove(0));
    }

    /// The file's contents for this memo, owned.
    pub fn serialize(self: *const Memo, alloc: std.mem.Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(alloc);
        for (self.entries.items) |e| {
            try out.appendSlice(alloc, e.lang);
            try out.append(alloc, '\t');
            try out.appendSlice(alloc, e.path);
            try out.append(alloc, '\n');
        }
        return out.toOwnedSlice(alloc);
    }

    fn indexOf(self: *const Memo, path: []const u8) ?usize {
        for (self.entries.items, 0..) |e, i| {
            if (std.mem.eql(u8, e.path, path)) return i;
        }
        return null;
    }
};

fn freeEntry(alloc: std.mem.Allocator, e: Entry) void {
    alloc.free(e.path);
    alloc.free(e.lang);
}
