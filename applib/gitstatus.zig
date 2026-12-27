// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: MPL-2.0

//! The git state of a listing's entries: ignored names draw dimmed, and
//! modified / staged / renamed / untracked / conflicted ones get a mark
//! by the name (gw-ls, see `ls/main.zig`; salacommander, see
//! `salacommander/gitmarks.zig`).
//!
//! The state comes from `git status --porcelain=v2 -z --ignored=matching`,
//! one process per listed directory, pathspec-limited to that directory
//! so a listing deep in a big repository only pays for its own subtree.
//! Parsing git's own index format was the other option; a process is
//! far less code and always agrees with what `git status` says.
//!
//! The run is time-boxed (`ls.conf.lua` `git_timeout_ms`): gw-ls runs on
//! every `cd` the shell lists, so a slow repository must cost a missing
//! decoration, never a slow prompt. Past the deadline git is killed and
//! that listing draws without marks. gw-ls waits for it (`finish`); a
//! program with a run loop of its own reads it a bit at a time without
//! blocking (`step`) and draws the marks when they come. A directory that isn't in a working
//! tree is found by walking up for `.git` first, so outside a repository
//! no process starts at all.
//!
//! A directory entry rolls up the worst state below it (conflict, then
//! modified, then staged, then untracked), since `ls` shows the
//! directory and not what's in it. Ignored doesn't roll up: a tracked
//! directory with a build output inside it isn't itself ignored.
//!
//! **Deleted entries.** A tracked file deleted from the working tree (or
//! by `git rm`) isn't on disk, so a directory scan can't list it; git is
//! the only one that still knows it. `Marks` keeps such names apart
//! (`deletedState`, `deletedEntries`), and a lister adds them as
//! entries of their own (`FileEntry.deleted`), struck through with ✗,
//! so the path can still be copied -- and later viewed or restored. A
//! deletion further down names the child directory it's in; when that
//! directory is gone too, the directory itself is the deleted entry.
//! When it's still there, the deletion counts as a change inside it
//! (`get`): modified, or staged for a `git rm`.
//!
//! **A listed repository is not trusted** (review S8). Its own
//! `.git/config` can name commands that `git status` runs: `core.fsmonitor`
//! on every run, and a `filter.<name>.clean` / `process` for each tracked
//! file whose stat data is stale, which is every file of a repository
//! just unpacked from a tarball. Listing such a directory must not run
//! them, so `start`:
//!
//! - passes `-c core.fsmonitor=false`;
//! - reads the repository's config files itself (`repoFilters`) and blanks
//!   each filter they define with `-c filter.<name>.clean=` and friends
//!   (git treats an empty command as no filter). Filters from the user's
//!   own `~/.gitconfig`, such as git-lfs, are left alone;
//! - draws no marks for a repository whose config `include`s another file,
//!   since the filters that file defines can't be seen from here;
//! - names `--git-dir` and `--work-tree`, so git can't discover a different
//!   repository (a bare one planted in a subdirectory) than the one whose
//!   config was read;
//! - passes `--ignore-submodules=all`: a submodule's status runs in its own
//!   repository, with config not read here. A submodule with changes
//!   inside it draws no mark.
//!
//! These flags are the point of `statusArgv`: don't drop them as noise.

const std = @import("std");
const entries_mod = @import("entries.zig");
const FileEntry = entries_mod.FileEntry;
const Color = @import("glyphwire").Color;

/// One entry's git state, ordered so `@max` picks the one to show: a
/// direct state, or what a directory rolls up from below.
pub const State = enum(u8) {
    none,
    ignored,
    untracked,
    /// Renamed in the index, nothing more since.
    renamed,
    /// Staged changes and a clean working tree.
    staged,
    /// Deleted in the index (`git rm`), and so gone from disk too.
    deleted_staged,
    /// Working-tree changes, staged or not.
    modified,
    /// Deleted from the working tree, not staged.
    deleted,
    /// An unmerged path.
    conflict,

    pub fn worse(a: State, b: State) State {
        return if (@intFromEnum(b) > @intFromEnum(a)) b else a;
    }

    /// What `self`, somewhere below a directory, makes the directory
    /// show. See the module doc on why ignored is dropped.
    pub fn rollup(self: State) State {
        return switch (self) {
            .ignored => .none,
            .renamed => .staged,
            else => self.onDisk(),
        };
    }

    /// What a deletion means for an entry that is on disk after all: a
    /// directory with some tracked files gone from it has changes
    /// inside, and a file `git rm --cached` dropped is a staged change.
    pub fn onDisk(self: State) State {
        return switch (self) {
            .deleted => .modified,
            .deleted_staged => .staged,
            else => self,
        };
    }

    pub fn isDeleted(self: State) bool {
        return self == .deleted or self == .deleted_staged;
    }

    /// The one-cell mark drawn after a name, or null for none.
    /// Ignored has none: it dims the name instead.
    pub fn mark(self: State) ?[]const u8 {
        return switch (self) {
            .none, .ignored => null,
            .untracked => "?",
            .renamed => "»",
            .deleted, .deleted_staged => "✗",
            .staged => "✚",
            .modified => "●",
            .conflict => "✖",
        };
    }
};

/// The colour of a state's mark, by how much it wants attention: a
/// conflict red, unstaged work (a deletion too) yellow, staged work
/// green, an untracked file the quiet cyan of something git doesn't know
/// yet. Shared by gw-ls and salacommander so the two agree.
pub fn markColor(state: State) Color {
    return switch (state) {
        .conflict => Color.ansi(.bright, .red),
        .modified, .deleted => Color.ansi(.normal, .yellow),
        .staged, .renamed, .deleted_staged => Color.ansi(.normal, .green),
        .untracked => Color.ansi(.normal, .cyan),
        .none, .ignored => Color.role(.file),
    };
}

/// The states of one directory's direct children, by name.
pub const Marks = struct {
    /// Keys owned.
    map: std.StringHashMapUnmanaged(State) = .empty,
    /// Set when the directory itself sits in an untracked or ignored
    /// directory: git reports only that ancestor, and every child
    /// shares its state.
    all: State = .none,
    /// Names in `map` that a deletion further down came through: what a
    /// deleted name is, if it turns out to be gone, is a directory.
    /// Keys owned.
    dirs: std.StringHashMapUnmanaged(void) = .empty,

    /// The state of `name`, an entry on disk. A deletion recorded under
    /// it is a change inside it (`State.onDisk`).
    pub fn get(self: *const Marks, name: []const u8) State {
        if (self.all != .none) return self.all;
        const state = self.map.get(name) orelse return .none;
        return state.onDisk();
    }

    /// The state of `name`, an entry the disk no longer has
    /// (`FileEntry.deleted`): `.deleted` or `.deleted_staged`.
    pub fn deletedState(self: *const Marks, name: []const u8) State {
        return self.map.get(name) orelse .none;
    }

    /// The entries git reports deleted that `existing` (the directory as
    /// listed from disk) doesn't have, as `FileEntry`s with `deleted`
    /// set, each `abs_path` under `dir_abs`. Dotfiles only with
    /// `show_hidden`. Unsorted; the caller owns them (`freeEntries`).
    pub fn deletedEntries(
        self: *const Marks,
        alloc: std.mem.Allocator,
        existing: []const FileEntry,
        dir_abs: []const u8,
        show_hidden: bool,
    ) ![]FileEntry {
        var out: std.ArrayList(FileEntry) = .empty;
        errdefer {
            for (out.items) |e| entries_mod.freeEntry(alloc, e);
            out.deinit(alloc);
        }
        var it = self.map.iterator();
        next: while (it.next()) |kv| {
            if (!kv.value_ptr.isDeleted()) continue;
            const name = kv.key_ptr.*;
            if (!show_hidden and name.len > 0 and name[0] == '.') continue;
            for (existing) |e| {
                if (std.mem.eql(u8, e.name, name)) continue :next;
            }
            const name_copy = try alloc.dupe(u8, name);
            errdefer alloc.free(name_copy);
            const abs_path = try std.fs.path.join(alloc, &.{ dir_abs, name });
            errdefer alloc.free(abs_path);
            try out.append(alloc, .{
                .name = name_copy,
                .kind = if (self.dirs.contains(name)) .directory else .file,
                .link_target = null,
                .abs_path = abs_path,
                .deleted = true,
            });
        }
        return out.toOwnedSlice(alloc);
    }

    pub fn deinit(self: *Marks, alloc: std.mem.Allocator) void {
        var it = self.map.keyIterator();
        while (it.next()) |k| alloc.free(k.*);
        self.map.deinit(alloc);
        var dit = self.dirs.keyIterator();
        while (dit.next()) |k| alloc.free(k.*);
        self.dirs.deinit(alloc);
    }

    fn putDir(self: *Marks, alloc: std.mem.Allocator, name: []const u8) !void {
        const gop = try self.dirs.getOrPut(alloc, name);
        if (gop.found_existing) return;
        gop.key_ptr.* = alloc.dupe(u8, name) catch |err| {
            self.dirs.removeByPtr(gop.key_ptr);
            return err;
        };
    }

    fn put(self: *Marks, alloc: std.mem.Allocator, name: []const u8, state: State) !void {
        if (state == .none) return;
        const gop = try self.map.getOrPut(alloc, name);
        if (gop.found_existing) {
            gop.value_ptr.* = gop.value_ptr.worse(state);
        } else {
            gop.key_ptr.* = alloc.dupe(u8, name) catch |err| {
                self.map.removeByPtr(gop.key_ptr);
                return err;
            };
            gop.value_ptr.* = state;
        }
    }
};

/// Parses `git status --porcelain=v2 -z` output (paths relative to the
/// working tree's top) into the states of the children of the directory
/// at `prefix` -- its path from the top with a trailing `/`, or empty for
/// the top itself. Records outside `prefix` are skipped. Malformed
/// records are skipped too, rather than failing the whole listing.
pub fn parse(alloc: std.mem.Allocator, output: []const u8, prefix: []const u8) !Marks {
    var marks: Marks = .{};
    errdefer marks.deinit(alloc);

    var records: Records = .{ .fields = std.mem.splitScalar(u8, output, 0) };
    while (records.next()) |r| try place(&marks, alloc, r.path, r.state, prefix);
    return marks;
}

/// The path records of a porcelain v2 `-z` output, malformed ones skipped.
const Records = struct {
    fields: std.mem.SplitIterator(u8, .scalar),

    const Record = struct { state: State, path: []const u8 };

    fn next(self: *Records) ?Record {
        while (self.fields.next()) |record| {
            if (record.len < 2) continue;
            switch (record[0]) {
                '1' => return .{ .state = changed(record, false), .path = afterSpaces(record, 8) orelse continue },
                '2' => {
                    // A rename or copy carries its original path as the next
                    // NUL-separated field; it says nothing about this listing.
                    _ = self.fields.next();
                    return .{ .state = changed(record, true), .path = afterSpaces(record, 9) orelse continue };
                },
                'u' => return .{ .state = .conflict, .path = afterSpaces(record, 10) orelse continue },
                '?' => return .{ .state = .untracked, .path = afterSpaces(record, 1) orelse continue },
                '!' => return .{ .state = .ignored, .path = afterSpaces(record, 1) orelse continue },
                else => continue, // `#` headers, anything newer than v2
            }
        }
        return null;
    }
};

/// The states of paths at any depth, by their path from the working
/// tree's top: `Marks` for a listing that isn't one directory (`gw-ls`'s
/// loose files and `--tree`), read with one git however many directories
/// the paths are in.
pub const PathMarks = struct {
    arena: std.heap.ArenaAllocator,
    map: std.StringHashMapUnmanaged(State) = .empty,
    /// Directories git reported whole, untracked or ignored: everything
    /// below shares the state.
    whole: std.StringHashMapUnmanaged(State) = .empty,

    pub fn parse(alloc: std.mem.Allocator, output: []const u8) !PathMarks {
        var self: PathMarks = .{ .arena = .init(alloc) };
        errdefer self.deinit();
        const arena = self.arena.allocator();
        // The keys are slices of this one copy.
        var records: Records = .{ .fields = std.mem.splitScalar(u8, try arena.dupe(u8, output), 0) };
        while (records.next()) |r| {
            const path = std.mem.trimEnd(u8, r.path, "/");
            if (path.len < r.path.len) try self.whole.put(arena, path, r.state);
            try self.put(path, r.state);
            var dir = std.fs.path.dirnamePosix(path);
            while (dir) |d| : (dir = std.fs.path.dirnamePosix(d)) try self.put(d, r.state.rollup());
        }
        return self;
    }

    fn put(self: *PathMarks, path: []const u8, state: State) !void {
        if (state == .none) return;
        const gop = try self.map.getOrPut(self.arena.allocator(), path);
        gop.value_ptr.* = if (gop.found_existing) gop.value_ptr.worse(state) else state;
    }

    /// The state of `path`, an entry on disk (see `Marks.get`).
    pub fn get(self: *const PathMarks, path: []const u8) State {
        var at: ?[]const u8 = path;
        while (at) |p| : (at = std.fs.path.dirnamePosix(p)) {
            if (self.whole.get(p)) |state| return state;
        }
        const state = self.map.get(path) orelse return .none;
        return state.onDisk();
    }

    pub fn deinit(self: *PathMarks) void {
        self.arena.deinit();
    }
};

/// The state of an ordinary (`1`) or renamed/copied (`2`) record from its
/// `XY` field: X the index, Y the working tree, `.` for unchanged.
fn changed(record: []const u8, rename: bool) State {
    if (record.len < 4) return .none;
    const x = record[2];
    const y = record[3];
    if (y == 'D') return .deleted;
    if (y != '.') return .modified;
    if (rename and x == 'R') return .renamed;
    if (x == 'D') return .deleted_staged;
    if (x != '.') return .staged;
    return .none;
}

/// What follows the `n`th space in `record`: the path, which may itself
/// hold spaces, so it is everything after the fixed fields.
fn afterSpaces(record: []const u8, n: usize) ?[]const u8 {
    var seen: usize = 0;
    for (record, 0..) |c, i| {
        if (c != ' ') continue;
        seen += 1;
        if (seen == n) return if (i + 1 < record.len) record[i + 1 ..] else null;
    }
    return null;
}

fn place(marks: *Marks, alloc: std.mem.Allocator, raw_path: []const u8, state: State, prefix: []const u8) !void {
    // Untracked and ignored directories come with a trailing `/`.
    const is_dir = std.mem.endsWith(u8, raw_path, "/");
    const path = if (is_dir) raw_path[0 .. raw_path.len - 1] else raw_path;

    if (!std.mem.startsWith(u8, path, prefix)) {
        // An untracked or ignored directory at or above the listed one:
        // everything listed shares its state.
        if (is_dir and (state == .untracked or state == .ignored) and
            std.mem.startsWith(u8, prefix, raw_path))
        {
            marks.all = marks.all.worse(state);
        }
        return;
    }
    const rest = path[prefix.len..];
    if (std.mem.indexOfScalar(u8, rest, '/')) |slash| {
        // A deletion keeps its state on the child directory it's under,
        // in case that directory is gone too (see the module doc); `get`
        // folds it for one that's still there.
        if (state.isDeleted()) {
            try marks.put(alloc, rest[0..slash], state);
            try marks.putDir(alloc, rest[0..slash]);
        } else {
            try marks.put(alloc, rest[0..slash], state.rollup());
        }
    } else {
        try marks.put(alloc, rest, state);
    }
}

/// The working tree `dir_real` (an absolute, resolved path) sits in: the
/// nearest ancestor-or-self holding a `.git` file or directory. Null
/// outside a repository, and inside a `.git` directory, where `git
/// status` has nothing to say about the entries.
pub fn findTop(io: std.Io, dir_real: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, dir_real, '/');
    while (it.next()) |part| if (std.mem.eql(u8, part, ".git")) return null;

    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var cand: []const u8 = dir_real;
    while (true) {
        const probe = std.fmt.bufPrint(&buf, "{s}/.git", .{if (std.mem.eql(u8, cand, "/")) "" else cand}) catch return null;
        if (std.Io.Dir.cwd().statFile(io, probe, .{ .follow_symlinks = false })) |_| {
            return cand;
        } else |_| {}
        const parent = std.fs.path.dirname(cand) orelse return null;
        if (parent.len == cand.len) return null;
        cand = parent;
    }
}

/// `dir_real`'s path below `top` with a trailing `/`, or empty when they
/// are the same directory, into `buf`. What `parse` takes as `prefix`.
pub fn prefixOf(buf: []u8, top: []const u8, dir_real: []const u8) ?[]const u8 {
    if (dir_real.len == top.len) return buf[0..0];
    // `top` is "/" only for a repository at the filesystem root.
    const from = if (std.mem.eql(u8, top, "/")) 1 else top.len + 1;
    if (from > dir_real.len) return null;
    return std.fmt.bufPrint(buf, "{s}/", .{dir_real[from..]}) catch null;
}

/// A `git status` started by `start` and not yet read.
pub const Pending = struct {
    child: std.process.Child,
    /// `prefixOf` the listed directory, owned.
    prefix: []u8,
    /// The repository's git directory (`GitDirs.git_dir`), owned: where
    /// `index` and `HEAD` live, for a caller that wants to know when the
    /// state may have changed without the listing changing (a `git add`
    /// elsewhere).
    git_dir: []u8,
    /// What `step` has read so far.
    out: std.ArrayList(u8) = .empty,

    fn free(self: *Pending, alloc: std.mem.Allocator) void {
        alloc.free(self.prefix);
        alloc.free(self.git_dir);
        self.out.deinit(alloc);
    }
};

/// Starts `git status` in `dir` limited to `pathspecs` (names relative
/// to `dir`, taken literally), or returns null when `dir` isn't in a
/// working tree, the repository's config can't be read or `include`s
/// another file, or git can't be started. `finish` it, or `cancel` it.
pub fn start(io: std.Io, alloc: std.mem.Allocator, dir: []const u8, pathspecs: []const []const u8) !?Pending {
    const real = std.Io.Dir.cwd().realPathFileAlloc(io, dir, alloc) catch return null;
    defer alloc.free(real);
    const top = findTop(io, real) orelse return null;
    var prefix_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const prefix_view = prefixOf(&prefix_buf, top, real) orelse return null;

    var arena_state: std.heap.ArenaAllocator = .init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const dirs = gitDirs(io, arena, top) orelse return null;
    const filters = repoFilters(io, arena, dirs) orelse return null;
    const argv = try statusArgv(arena, .{
        .git_dir = dirs.git_dir,
        .work_tree = top,
        .dir = dir,
        .filters = filters,
        .pathspecs = pathspecs,
    });

    const prefix = try alloc.dupe(u8, prefix_view);
    errdefer alloc.free(prefix);
    const git_dir = try alloc.dupe(u8, dirs.git_dir);
    const child = std.process.spawn(io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    }) catch {
        alloc.free(prefix);
        alloc.free(git_dir);
        return null;
    };
    return .{ .child = child, .prefix = prefix, .git_dir = git_dir };
}

/// What `statusArgv` builds a command line from.
pub const StatusArgs = struct {
    /// The repository's git directory, absolute (`GitDirs.git_dir`).
    git_dir: []const u8,
    /// The working tree's top, absolute.
    work_tree: []const u8,
    /// The listed directory, as given.
    dir: []const u8,
    /// Filter driver names the repository's own config defines
    /// (`repoFilters`), each blanked.
    filters: []const []const u8,
    pathspecs: []const []const u8,
};

/// The `git status` command line `start` runs. Pure, so the tests can
/// hold it to the module doc's list. Allocates from `arena`.
pub fn statusArgv(arena: std.mem.Allocator, a: StatusArgs) ![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{
        "git",
        // A listing must not take `index.lock` from under a running git
        // command: the same flag shell prompts use.
        "--no-optional-locks",
        "--literal-pathspecs",
        try std.fmt.allocPrint(arena, "--git-dir={s}", .{a.git_dir}),
        try std.fmt.allocPrint(arena, "--work-tree={s}", .{a.work_tree}),
        "-c",
        "core.fsmonitor=false",
    });
    for (a.filters) |name| {
        for ([_][]const u8{ "clean", "smudge", "process" }) |key| {
            try argv.appendSlice(arena, &.{ "-c", try std.fmt.allocPrint(arena, "filter.{s}.{s}=", .{ name, key }) });
        }
        // A `required` filter that does nothing is an error, which would
        // only cost the marks; saying it isn't keeps them.
        try argv.appendSlice(arena, &.{ "-c", try std.fmt.allocPrint(arena, "filter.{s}.required=false", .{name}) });
    }
    try argv.appendSlice(arena, &.{
        "-C",
        a.dir,
        "status",
        "--porcelain=v2",
        "-z",
        "--ignored=matching",
        "--untracked-files=normal",
        "--ignore-submodules=all",
        "--",
    });
    try argv.appendSlice(arena, a.pathspecs);
    return argv.items;
}

/// Where a working tree's repository keeps its config.
pub const GitDirs = struct {
    /// `<top>/.git`, or where a `.git` file (a linked worktree, a
    /// submodule) points. Holds `config.worktree`.
    git_dir: []const u8,
    /// The directory holding the shared `config`: `git_dir` itself, or
    /// what its `commondir` file names in a linked worktree.
    common_dir: []const u8,
};

/// `top`'s git and common directories, absolute, from `arena`. Null when
/// `.git` is a file that isn't a `gitdir:` line.
pub fn gitDirs(io: std.Io, arena: std.mem.Allocator, top: []const u8) ?GitDirs {
    const cwd = std.Io.Dir.cwd();
    const dot_git = std.fs.path.join(arena, &.{ top, ".git" }) catch return null;
    // Reading a directory fails, which is the common case: `.git` is the
    // repository itself.
    const git_dir = if (cwd.readFileAlloc(io, dot_git, arena, .limited(4096))) |text|
        resolveRelative(arena, top, parseGitFile(text) orelse return null) catch return null
    else |_|
        dot_git;
    const commondir_file = std.fs.path.join(arena, &.{ git_dir, "commondir" }) catch return null;
    const common_dir = if (cwd.readFileAlloc(io, commondir_file, arena, .limited(4096))) |text|
        resolveRelative(arena, git_dir, std.mem.trim(u8, text, " \t\r\n")) catch return null
    else |_|
        git_dir;
    return .{ .git_dir = git_dir, .common_dir = common_dir };
}

/// The path a `.git` file names (`gitdir: <path>`), or null when `text`
/// isn't one.
pub fn parseGitFile(text: []const u8) ?[]const u8 {
    const line = std.mem.trim(u8, text, " \t\r\n");
    const tag = "gitdir:";
    if (!std.mem.startsWith(u8, line, tag)) return null;
    const path = std.mem.trim(u8, line[tag.len..], " \t");
    return if (path.len == 0) null else path;
}

fn resolveRelative(arena: std.mem.Allocator, base: []const u8, path: []const u8) ![]const u8 {
    if (std.fs.path.isAbsolute(path)) return path;
    return std.fs.path.resolve(arena, &.{ base, path });
}

/// The filter drivers the repository's own config files define
/// (`<common dir>/config`, then `<git dir>/config.worktree`), or null
/// when one of them can't be judged: it `include`s another file, names a
/// filter `-c` couldn't pass, or exists and can't be read. A missing file
/// defines nothing.
pub fn repoFilters(io: std.Io, arena: std.mem.Allocator, dirs: GitDirs) ?[]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    const files = [_][]const u8{
        std.fs.path.join(arena, &.{ dirs.common_dir, "config" }) catch return null,
        std.fs.path.join(arena, &.{ dirs.git_dir, "config.worktree" }) catch return null,
    };
    for (files) |path| {
        const text = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 20)) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return null,
        };
        if (!(scanConfig(arena, text, &names) catch return null)) return null;
    }
    return names.items;
}

/// Adds each filter driver `text` (a git config file) defines to `names`.
/// False when the file can't be judged from its own text: an `[include]`
/// or `[includeIf ...]` section, or a filter name holding `=` or a
/// control byte (`-c` splits at the first `=`), or a header that doesn't
/// parse. Only section headers matter here, so values are never parsed:
/// a header is a line whose first non-blank byte is `[`. A value
/// continued onto a line starting with `[` reads as a header too, which
/// can only add a name to blank or refuse the repository, never miss a
/// filter.
pub fn scanConfig(arena: std.mem.Allocator, text: []const u8, names: *std.ArrayList([]const u8)) !bool {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimStart(u8, raw, " \t");
        if (line.len == 0 or line[0] != '[') continue;
        const h = (try parseHeader(arena, line)) orelse return false;
        if (std.ascii.eqlIgnoreCase(h.section, "include") or std.ascii.eqlIgnoreCase(h.section, "includeif")) return false;
        if (!std.ascii.eqlIgnoreCase(h.section, "filter")) continue;
        const sub = h.subsection orelse continue;
        for (sub) |c| if (c == '=' or c < 0x20 or c == 0x7f) return false;
        try names.append(arena, sub);
    }
    return true;
}

const Header = struct { section: []const u8, subsection: ?[]const u8 };

/// A section header the way git reads one (`config.c`'s
/// `get_base_var`): `[name]`, `[name "sub"]` with `\` escaping the next
/// byte inside the quotes, or the old `[name.sub]`, whose subsection git
/// lowercases. Null when git wouldn't accept it either.
fn parseHeader(arena: std.mem.Allocator, line: []const u8) !?Header {
    var i: usize = 1;
    const name_start = i;
    while (i < line.len and (std.ascii.isAlphanumeric(line[i]) or line[i] == '-' or line[i] == '.')) i += 1;
    const name = line[name_start..i];
    if (i >= line.len) return null;
    if (line[i] == ']') {
        if (std.mem.indexOfScalar(u8, name, '.')) |dot| {
            return .{ .section = name[0..dot], .subsection = try std.ascii.allocLowerString(arena, name[dot + 1 ..]) };
        }
        return .{ .section = name, .subsection = null };
    }
    if (line[i] != ' ' and line[i] != '\t') return null;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
    if (i >= line.len or line[i] != '"') return null;
    i += 1;
    var sub: std.ArrayList(u8) = .empty;
    while (true) : (i += 1) {
        if (i >= line.len) return null;
        switch (line[i]) {
            '"' => break,
            '\\' => {
                i += 1;
                if (i >= line.len) return null;
                try sub.append(arena, line[i]);
            },
            else => |c| try sub.append(arena, c),
        }
    }
    if (i + 1 >= line.len or line[i + 1] != ']') return null;
    return .{ .section = name, .subsection = sub.items };
}

/// Reads `p`'s output until git exits or the clock passes `deadline_ms`
/// (`std.Io.Timestamp.now(io, .awake).toMilliseconds()` units), and
/// parses it. Null past the deadline, when git fails (not a repository
/// after all, an old git), or on a read error. Always reaps git and
/// frees `p`.
pub fn finish(io: std.Io, alloc: std.mem.Allocator, p: *Pending, deadline_ms: i64) ?Marks {
    defer p.free(alloc);
    const output = collect(io, alloc, p, deadline_ms) orelse return null;
    defer alloc.free(output);
    return parse(alloc, output, p.prefix) catch null;
}

/// `finish`, keeping the states of every path rather than of one
/// directory's children.
pub fn finishPaths(io: std.Io, alloc: std.mem.Allocator, p: *Pending, deadline_ms: i64) ?PathMarks {
    defer p.free(alloc);
    const output = collect(io, alloc, p, deadline_ms) orelse return null;
    defer alloc.free(output);
    return PathMarks.parse(alloc, output) catch null;
}

/// Everything `p`'s git writes, or null as `finish` describes. Reaps git;
/// `p` is still the caller's to free.
fn collect(io: std.Io, alloc: std.mem.Allocator, p: *Pending, deadline_ms: i64) ?[]u8 {
    const output = readUntil(io, alloc, p.child.stdout.?.handle, deadline_ms) orelse {
        p.child.kill(io);
        return null;
    };
    const term = p.child.wait(io) catch {
        alloc.free(output);
        return null;
    };
    if (!term.success()) {
        alloc.free(output);
        return null;
    }
    return output;
}

/// What a `step` found.
pub const Step = union(enum) {
    /// git is still writing: `step` again later.
    running,
    /// git is done and reaped, and `p` freed: its marks, or null when it
    /// failed (as `finish`'s null).
    done: ?Marks,
};

/// Reads whatever `p`'s git has written so far, without blocking, and
/// finishes when it reaches end of file. For a run loop that can't wait:
/// call it each turn while git runs, and `cancel` past its own deadline.
/// After `.done`, `p` is freed and must not be used again.
pub fn step(io: std.Io, alloc: std.mem.Allocator, p: *Pending) Step {
    const fd = p.child.stdout.?.handle;
    var chunk: [16 * 1024]u8 = undefined;
    while (true) {
        var pfd = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
        const ready = std.posix.poll(&pfd, 0) catch return failed(io, alloc, p);
        if (ready == 0) return .running;
        const n = std.posix.read(fd, &chunk) catch return failed(io, alloc, p);
        if (n == 0) break;
        p.out.appendSlice(alloc, chunk[0..n]) catch return failed(io, alloc, p);
    }
    defer p.free(alloc);
    const term = p.child.wait(io) catch return .{ .done = null };
    if (!term.success()) return .{ .done = null };
    return .{ .done = parse(alloc, p.out.items, p.prefix) catch null };
}

fn failed(io: std.Io, alloc: std.mem.Allocator, p: *Pending) Step {
    cancel(io, alloc, p);
    return .{ .done = null };
}

/// Kills and reaps a `start`ed git without reading it.
pub fn cancel(io: std.Io, alloc: std.mem.Allocator, p: *Pending) void {
    p.free(alloc);
    p.child.kill(io);
}

/// Everything on `fd` up to end of file, or null if `deadline_ms` comes
/// first or the read fails. Polls so a stuck git can't hold the listing.
fn readUntil(io: std.Io, alloc: std.mem.Allocator, fd: std.posix.fd_t, deadline_ms: i64) ?[]u8 {
    var out: std.ArrayList(u8) = .empty;
    var chunk: [16 * 1024]u8 = undefined;
    while (true) {
        const left = deadline_ms - std.Io.Timestamp.now(io, .awake).toMilliseconds();
        if (left <= 0) {
            out.deinit(alloc);
            return null;
        }
        var pfd = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
        const ready = std.posix.poll(&pfd, @intCast(@min(left, std.math.maxInt(i32)))) catch {
            out.deinit(alloc);
            return null;
        };
        if (ready == 0) continue; // timed out: the loop's check ends it
        const n = std.posix.read(fd, &chunk) catch {
            out.deinit(alloc);
            return null;
        };
        if (n == 0) return out.toOwnedSlice(alloc) catch {
            out.deinit(alloc);
            return null;
        };
        out.appendSlice(alloc, chunk[0..n]) catch {
            out.deinit(alloc);
            return null;
        };
    }
}
