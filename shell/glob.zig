// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

const std = @import("std");

/// Shell glob matching for glyphwire-shell's wildcard expansion.
///
/// Supports `*` (any run, including empty), `?` (exactly one character),
/// and `[...]` character classes (`[abc]`, ranges `[a-z]`, negation with
/// a leading `!` or `^`). `match` works on one path segment, so a pattern
/// reaching it never contains a slash; `expand` walks a whole path,
/// segment by segment, and gives a segment that is exactly `**` any
/// number of directories, none included. A malformed class (`[` with no
/// closing `]`) is treated as a literal `[`, same as bash.
///
/// The "don't match a leading dot" rule is `expand`'s (dot entries are
/// skipped unless the segment itself starts with a `.`), not `match`'s.

/// Whether `s` contains an unescaped glob metacharacter worth trying to
/// expand: `*`, `?`, or a `[` that has a later `]` to close it.
pub fn hasWildcard(s: []const u8) bool {
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        switch (s[i]) {
            '\\' => i += 1, // skip the escaped byte
            '*', '?' => return true,
            '[' => if (std.mem.indexOfScalarPos(u8, s, i + 1, ']') != null) return true,
            else => {},
        }
    }
    return false;
}

/// Whether `name` matches glob `pattern` (whole-string match).
pub fn match(pattern: []const u8, name: []const u8) bool {
    var p: usize = 0;
    var n: usize = 0;
    // Backtrack point for the most recent `*`: where it is in the
    // pattern, and how much of `name` we've let it consume so far.
    var star_p: ?usize = null;
    var star_n: usize = 0;

    while (n < name.len) {
        if (p < pattern.len) {
            switch (pattern[p]) {
                '*' => {
                    star_p = p;
                    star_n = n;
                    p += 1;
                    continue;
                },
                '?' => {
                    p += 1;
                    n += 1;
                    continue;
                },
                '[' => {
                    var pp = p;
                    if (matchClass(pattern, &pp, name[n])) {
                        p = pp;
                        n += 1;
                        continue;
                    }
                },
                else => {
                    if (pattern[p] == name[n]) {
                        p += 1;
                        n += 1;
                        continue;
                    }
                },
            }
        }

        // Fell through: current pattern position doesn't match `name[n]`.
        // Retry from the last `*`, letting it swallow one more character.
        if (star_p) |sp| {
            p = sp + 1;
            star_n += 1;
            n = star_n;
        } else {
            return false;
        }
    }

    // `name` exhausted -- the rest of the pattern must be all `*`.
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

/// `p.*` points at a `[`. If it names a well-formed class, advances
/// `p.*` past the closing `]` and returns whether `ch` is in the class
/// (honouring a leading `!`/`^` negation). If malformed (no `]`),
/// advances `p.*` by one and returns `ch == '['`.
fn matchClass(pattern: []const u8, p: *usize, ch: u8) bool {
    const close = std.mem.indexOfScalarPos(u8, pattern, p.* + 1, ']') orelse {
        p.* += 1;
        return ch == '[';
    };

    var i = p.* + 1;
    var negate = false;
    if (i < close and (pattern[i] == '!' or pattern[i] == '^')) {
        negate = true;
        i += 1;
    }

    var found = false;
    while (i < close) {
        // `a-z` range (but a `-` at either edge is a literal `-`).
        if (i + 2 < close and pattern[i + 1] == '-') {
            if (ch >= pattern[i] and ch <= pattern[i + 2]) found = true;
            i += 3;
        } else {
            if (ch == pattern[i]) found = true;
            i += 1;
        }
    }

    p.* = close + 1;
    return found != negate;
}

/// Every path `pattern` matches, in byte order without duplicates, each
/// spelled the way the pattern is (`src/*.zig` gives `src/a.zig`, a
/// trailing `/` stays and matches directories only). Empty when nothing
/// matches. A directory that can't be read matches nothing. The caller
/// owns the slice and its strings (`freePaths`).
///
/// `**` steps into real directories only, never through a symlink, so a
/// link back up the tree can't loop it. A plain wildcard segment does
/// follow a symlink to a directory (`*/x`), as bash does. As the last
/// segment `**` matches every file and directory at any depth.
pub fn expand(alloc: std.mem.Allocator, io: std.Io, pattern: []const u8) ![][]const u8 {
    var arena_state: std.heap.ArenaAllocator = .init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // The literal text up to the first wildcard segment is kept as typed.
    var lead: usize = 0;
    while (std.mem.indexOfScalarPos(u8, pattern, lead, '/')) |slash| {
        if (hasWildcard(pattern[lead..slash])) break;
        lead = slash + 1;
    }

    var segments: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, pattern[lead..], '/');
    while (it.next()) |seg| {
        // `**/**` is `**`: walking it twice would only repeat matches.
        if (isDeep(seg) and segments.items.len > 0 and isDeep(segments.getLast())) continue;
        try segments.append(arena, seg);
    }

    var walk: Expansion = .{
        .arena = arena,
        .io = io,
        .dirs_only = std.mem.endsWith(u8, pattern, "/"),
    };
    try walk.step(pattern[0..lead], segments.items);

    std.mem.sort([]const u8, walk.found.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);

    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |path| alloc.free(path);
        out.deinit(alloc);
    }
    for (walk.found.items, 0..) |path, i| {
        // `**/a/**/b` can reach one path two ways.
        if (i > 0 and std.mem.eql(u8, walk.found.items[i - 1], path)) continue;
        try out.ensureUnusedCapacity(alloc, 1);
        out.appendAssumeCapacity(try alloc.dupe(u8, path));
    }
    return out.toOwnedSlice(alloc);
}

pub fn freePaths(alloc: std.mem.Allocator, paths: []const []const u8) void {
    for (paths) |p| alloc.free(p);
    alloc.free(paths);
}

fn isDeep(segment: []const u8) bool {
    return std.mem.eql(u8, segment, "**");
}

/// One `expand` run. Everything it makes comes from `arena`.
const Expansion = struct {
    arena: std.mem.Allocator,
    io: std.Io,
    /// The pattern ended in `/`: directories only, spelled with the `/`.
    dirs_only: bool,
    found: std.ArrayList([]const u8) = .empty,

    const Entry = struct { name: []const u8, kind: std.Io.File.Kind };

    /// Matches `segments` under `base`, which is empty (the cwd) or ends
    /// in `/`.
    fn step(self: *Expansion, base: []const u8, segments: []const []const u8) anyerror!void {
        if (segments.len == 0) return;
        const seg = segments[0];
        const rest = segments[1..];

        if (isDeep(seg)) {
            // No directory at all, then the same from each one below.
            if (rest.len > 0) try self.step(base, rest);
            for (try self.entries(base)) |e| {
                if (e.name[0] == '.') continue;
                const path = try self.join(base, e.name);
                const is_dir = self.isDir(path, e.kind, false);
                if (rest.len == 0) try self.add(path, e.kind);
                if (is_dir) try self.step(try self.join(path, "/"), segments);
            }
            return;
        }

        if (!hasWildcard(seg)) {
            const path = try self.join(base, seg);
            if (rest.len > 0) return self.step(try self.join(path, "/"), rest);
            // Not from a directory scan, so check that it's there.
            const st = std.Io.Dir.cwd().statFile(self.io, path, .{ .follow_symlinks = false }) catch return;
            return self.add(path, st.kind);
        }

        const want_hidden = seg[0] == '.';
        for (try self.entries(base)) |e| {
            if (!want_hidden and e.name[0] == '.') continue;
            if (!match(seg, e.name)) continue;
            const path = try self.join(base, e.name);
            if (rest.len == 0) {
                try self.add(path, e.kind);
            } else if (self.isDir(path, e.kind, true)) {
                try self.step(try self.join(path, "/"), rest);
            }
        }
    }

    fn add(self: *Expansion, path: []const u8, kind: std.Io.File.Kind) !void {
        if (!self.dirs_only) return self.found.append(self.arena, path);
        if (self.isDir(path, kind, true)) try self.found.append(self.arena, try self.join(path, "/"));
    }

    /// `base`'s entries, read whole so no directory stays open while the
    /// walk goes deeper.
    fn entries(self: *Expansion, base: []const u8) ![]const Entry {
        var list: std.ArrayList(Entry) = .empty;
        var dir = std.Io.Dir.cwd().openDir(self.io, if (base.len == 0) "." else base, .{ .iterate = true }) catch return &.{};
        defer dir.close(self.io);
        var it = dir.iterate();
        while (it.next(self.io) catch null) |e| {
            try list.append(self.arena, .{ .name = try self.arena.dupe(u8, e.name), .kind = e.kind });
        }
        return list.items;
    }

    /// Whether `path` is a directory, or with `follow` a symlink to one.
    /// Some filesystems don't say what an entry is, so an unknown kind is
    /// looked up.
    fn isDir(self: *Expansion, path: []const u8, kind: std.Io.File.Kind, follow: bool) bool {
        switch (kind) {
            .directory => return true,
            .sym_link => if (!follow) return false,
            .unknown => {},
            else => return false,
        }
        const st = std.Io.Dir.cwd().statFile(self.io, path, .{ .follow_symlinks = follow }) catch return false;
        return st.kind == .directory;
    }

    fn join(self: *Expansion, a: []const u8, b: []const u8) ![]const u8 {
        return std.mem.concat(self.arena, u8, &.{ a, b });
    }
};
