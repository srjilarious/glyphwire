// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! Opening `dictionary` / `frequency_dictionary` whether it names an
//! unzipped Yomitan directory or the `.zip` as downloaded.
//!
//! **A directory** is gw-yomi's `dict.openOrBeginBuild`, unchanged: the
//! index is built beside the JSON, inside the directory.
//!
//! **A zip is installed once** into `<config>/read-dicts/<zip name>/`,
//! the way wns-reader installs one: its bank files are unpacked into a
//! staging directory beside that, indexed there, and only
//! `index.sqlite3` is kept. Jitendex's term banks are several hundred MB
//! that nothing reads again once indexed, and the zip stays where the
//! user put it. A `source.json` beside the index records which zip it was
//! built from (path, size, mtime), so dropping a newer download over the
//! old one rebuilds it on the next open and an unchanged one opens
//! straight from the index.
//!
//! **Both are stepped** (`Job`), so `Ui.run` keeps doing one small unit a
//! tick behind the progress panel: a few zip entries while unpacking,
//! then one bank file at a time through `dict.Builder`.
//!
//! **An index from an older gw-yomi** is brought up to date in place when
//! gw-yomi can (`dict.Migration`, stepped the same way: a slice of rows a
//! tick). One too old for that is rebuilt: from the bank files beside it
//! in a directory, from the zip for an installed one. A directory with no
//! bank files left is `error.IndexOutdated`, untouched.

const std = @import("std");
const dict = @import("gw_yomi").dict;

/// Under the config directory: one directory per installed zip.
pub const dir_name = "read-dicts";
/// Beside `index.sqlite3`: the zip it was built from.
pub const source_file_name = "source.json";
/// Zip entries unpacked per `Job.step`. Jitendex's banks are a few MB
/// each, so this keeps a tick well under a frame or two.
const entries_per_step = 4;

pub fn isZip(path: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(path, ".zip");
}

/// `<config_dir>/read-dicts/<zip file name without .zip>`. Owned.
pub fn installDir(alloc: std.mem.Allocator, config_dir: []const u8, zip_path: []const u8) ![]u8 {
    const base = std.fs.path.basename(zip_path);
    const stem = if (isZip(base)) base[0 .. base.len - ".zip".len] else base;
    return std.fs.path.join(alloc, &.{ config_dir, dir_name, stem });
}

/// What `source.json` holds: enough to tell the same download from a new
/// one without reading it.
pub const Source = struct {
    path: []const u8,
    size: u64,
    mtime_ns: i96,

    pub fn eql(a: Source, b: Source) bool {
        return a.size == b.size and a.mtime_ns == b.mtime_ns and std.mem.eql(u8, a.path, b.path);
    }
};

pub fn sourceOf(io: std.Io, zip_path: []const u8) !Source {
    const st = try std.Io.Dir.cwd().statFile(io, zip_path, .{});
    return .{ .path = zip_path, .size = st.size, .mtime_ns = st.mtime.nanoseconds };
}

pub fn writeSource(alloc: std.mem.Allocator, src: Source) ![]u8 {
    // `mtime_ns` as a string: JSON numbers past 2^53 lose digits in most
    // readers, and an i96 is past that.
    var buf: [32]u8 = undefined;
    const mtime = try std.fmt.bufPrint(&buf, "{d}", .{src.mtime_ns});
    return std.json.Stringify.valueAlloc(alloc, .{ .path = src.path, .size = src.size, .mtime_ns = mtime }, .{});
}

/// Whether `json` (a `source.json`) names `want`. Anything unreadable is
/// a mismatch, which only costs a rebuild.
pub fn sourceMatches(alloc: std.mem.Allocator, json: []const u8, want: Source) bool {
    const Raw = struct { path: []const u8 = "", size: u64 = 0, mtime_ns: []const u8 = "" };
    const parsed = std.json.parseFromSlice(Raw, alloc, json, .{ .ignore_unknown_fields = true }) catch return false;
    defer parsed.deinit();
    const mtime = std.fmt.parseInt(i96, parsed.value.mtime_ns, 10) catch return false;
    return want.eql(.{ .path = parsed.value.path, .size = parsed.value.size, .mtime_ns = mtime });
}

/// A dictionary being made ready: built in place (a directory) or
/// unpacked and built (a zip).
pub const Job = union(enum) {
    build: dict.Builder,
    install: *Install,
    upgrade: dict.Migration,

    pub fn isDone(self: *const Job) bool {
        return switch (self.*) {
            .build => |*b| b.isDone(),
            .install => |i| i.phase == .done,
            .upgrade => |*m| m.isDone(),
        };
    }

    pub fn step(self: *Job) !void {
        switch (self.*) {
            .build => |*b| try b.step(),
            .install => |i| try i.step(),
            .upgrade => |*m| try m.step(),
        }
    }

    /// The opened dictionary; consumes the job, on failure too.
    pub fn finish(self: *Job) !dict.Dict {
        switch (self.*) {
            .build => |*b| return b.finish(),
            .install => |i| {
                defer i.destroy();
                return i.open();
            },
            .upgrade => |*m| return m.finish(),
        }
    }

    /// Abandons the job. Not after `finish`.
    pub fn deinit(self: *Job) void {
        switch (self.*) {
            .build => |*b| b.deinit(),
            .install => |i| i.destroy(),
            .upgrade => |*m| m.deinit(),
        }
    }

    /// The progress panel's second line: what it's on, out of how many.
    pub fn progress(self: *const Job) Progress {
        return switch (self.*) {
            .build => |*b| .{ .phase = .indexing, .done = b.file_idx, .total = b.totalFiles(), .terms = b.terms_indexed, .freqs = b.freqs_indexed },
            .install => |i| i.progress(),
            .upgrade => |*m| .{ .phase = .upgrading, .done = m.done, .total = m.total },
        };
    }
};

pub const Progress = struct {
    /// `upgrading` counts rows, the others files.
    phase: enum { unpacking, indexing, upgrading, done },
    done: usize,
    total: usize,
    terms: usize = 0,
    freqs: usize = 0,
};

pub const Load = union(enum) {
    ready: dict.Dict,
    building: Job,
};

/// Opens `path`, a dictionary directory or a Yomitan zip. A zip needs
/// `config_dir` to install into; without one it is `error.NoConfigDir`.
pub fn open(alloc: std.mem.Allocator, io: std.Io, path: []const u8, config_dir: ?[]const u8) !Load {
    if (!isZip(path)) return switch (try dict.openOrBeginBuild(alloc, io, path)) {
        .ready => |d| .{ .ready = d },
        .upgrading => |m| .{ .building = .{ .upgrade = m } },
        .building => |b| .{ .building = .{ .build = b } },
    };

    const root = config_dir orelse return error.NoConfigDir;
    const target = try installDir(alloc, root, path);
    defer alloc.free(target);
    const src = try sourceOf(io, path);
    if (installed(alloc, io, target, src)) {
        if (dict.openOrBeginBuild(alloc, io, target)) |load| switch (load) {
            .ready => |d| return .{ .ready = d },
            .upgrading => |m| return .{ .building = .{ .upgrade = m } },
            // An index whose build never completed: start over from the zip.
            .building => |b| {
                var builder = b;
                builder.deinit();
            },
        } else |err| switch (err) {
            // Too old to upgrade in place: installed again from the zip.
            error.IndexOutdated => {},
            else => return err,
        }
    }
    return .{ .building = .{ .install = try Install.begin(alloc, io, path, target, src) } };
}

/// Whether `target` holds an index built from `src`.
fn installed(alloc: std.mem.Allocator, io: std.Io, target: []const u8, src: Source) bool {
    var dir = std.Io.Dir.cwd().openDir(io, target, .{}) catch return false;
    defer dir.close(io);
    _ = dir.statFile(io, dict.db_file_name, .{}) catch return false;
    const bytes = dir.readFileAlloc(io, source_file_name, alloc, .limited(64 * 1024)) catch return false;
    defer alloc.free(bytes);
    return sourceMatches(alloc, bytes, src);
}

/// A zip being installed: unpack its bank files into `staging`, index
/// them there, then move `index.sqlite3` into `target` with a
/// `source.json`. Heap-allocated because `reader` points into `read_buf`
/// and the zip entries are read through it.
pub const Install = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    /// Owned: the zip's path, the install directory and the staging one.
    zip_path: []u8,
    target: []u8,
    staging: []u8,
    /// Its size and mtime when the install began; `path` is `zip_path`.
    source: Source,
    zip_file: std.Io.File,
    read_buf: []u8,
    reader: std.Io.File.Reader,
    entries: std.ArrayList(std.zip.Iterator.Entry) = .empty,
    extracted: usize = 0,
    builder: ?dict.Builder = null,
    phase: Phase = .unpacking,

    pub const Phase = enum { unpacking, indexing, done };

    pub fn begin(alloc: std.mem.Allocator, io: std.Io, zip_path: []const u8, target: []const u8, src: Source) !*Install {
        const self = try alloc.create(Install);
        errdefer alloc.destroy(self);
        const zip_file = try std.Io.Dir.cwd().openFile(io, zip_path, .{ .mode = .read_only });
        errdefer zip_file.close(io);
        const read_buf = try alloc.alloc(u8, 64 * 1024);
        errdefer alloc.free(read_buf);
        const owned_zip = try alloc.dupe(u8, zip_path);
        errdefer alloc.free(owned_zip);
        const owned_target = try alloc.dupe(u8, target);
        errdefer alloc.free(owned_target);
        const staging = try std.mem.concat(alloc, u8, &.{ target, ".staging" });
        errdefer alloc.free(staging);

        self.* = .{
            .alloc = alloc,
            .io = io,
            .zip_path = owned_zip,
            .target = owned_target,
            .staging = staging,
            .source = .{ .path = owned_zip, .size = src.size, .mtime_ns = src.mtime_ns },
            .zip_file = zip_file,
            .read_buf = read_buf,
            .reader = zip_file.reader(io, read_buf),
        };
        errdefer self.entries.deinit(alloc);

        var it = try std.zip.Iterator.init(&self.reader);
        var name_buf: [std.fs.max_path_bytes]u8 = undefined;
        var banks: usize = 0;
        while (try it.next()) |entry| {
            const name = entry.getFilename(&self.reader, &name_buf, .{}) catch continue;
            // Yomitan zips are flat; a nested file is someone's extra.
            if (std.mem.indexOfScalar(u8, name, '/') != null) continue;
            if (isBank(name)) {
                banks += 1;
            } else if (!std.ascii.eqlIgnoreCase(name, "index.json")) {
                continue;
            }
            try self.entries.append(alloc, entry);
        }
        if (banks == 0) return error.NotAYomitanDictionary;

        // A staging tree left by an interrupted install is stale.
        const cwd = std.Io.Dir.cwd();
        cwd.deleteTree(io, staging) catch {};
        try cwd.createDirPath(io, staging);
        return self;
    }

    pub fn destroy(self: *Install) void {
        const alloc = self.alloc;
        if (self.builder) |*b| b.deinit();
        self.entries.deinit(alloc);
        self.zip_file.close(self.io);
        alloc.free(self.read_buf);
        std.Io.Dir.cwd().deleteTree(self.io, self.staging) catch {};
        alloc.free(self.staging);
        alloc.free(self.target);
        alloc.free(self.zip_path);
        alloc.destroy(self);
    }

    /// One unit of work. Call until `phase` is `.done`.
    pub fn step(self: *Install) !void {
        switch (self.phase) {
            .unpacking => try self.unpackSome(),
            .indexing => {
                const b = &self.builder.?;
                if (!b.isDone()) return b.step();
                // `finish` consumes the builder and opens the result; only
                // the file is wanted, from where it is about to go.
                var built = try b.finish();
                self.builder = null;
                built.deinit();
                try self.keep();
                self.phase = .done;
            },
            .done => {},
        }
    }

    fn unpackSome(self: *Install) !void {
        var staging = try std.Io.Dir.cwd().openDir(self.io, self.staging, .{});
        defer staging.close(self.io);
        var name_buf: [std.fs.max_path_bytes]u8 = undefined;
        const end = @min(self.extracted + entries_per_step, self.entries.items.len);
        for (self.entries.items[self.extracted..end]) |entry| {
            try entry.extract(&self.reader, .{}, &name_buf, staging);
        }
        self.extracted = end;
        if (self.extracted < self.entries.items.len) return;

        switch (try dict.openOrBeginBuild(self.alloc, self.io, self.staging)) {
            .building => |b| self.builder = b,
            // A fresh staging directory is never already built.
            .ready => |d| {
                var opened = d;
                opened.deinit();
                return error.UnexpectedBuiltIndex;
            },
            .upgrading => |m| {
                var migration = m;
                migration.deinit();
                return error.UnexpectedBuiltIndex;
            },
        }
        self.phase = .indexing;
    }

    /// Moves the finished index into `target`, replacing whatever was
    /// there, and records the zip it came from.
    fn keep(self: *Install) !void {
        const cwd = std.Io.Dir.cwd();
        cwd.deleteTree(self.io, self.target) catch {};
        try cwd.createDirPath(self.io, self.target);
        const from = try std.fs.path.join(self.alloc, &.{ self.staging, dict.db_file_name });
        defer self.alloc.free(from);
        const to = try std.fs.path.join(self.alloc, &.{ self.target, dict.db_file_name });
        defer self.alloc.free(to);
        try std.Io.Dir.rename(cwd, from, cwd, to, self.io);

        const json = try writeSource(self.alloc, self.source);
        defer self.alloc.free(json);
        var dir = try cwd.openDir(self.io, self.target, .{});
        defer dir.close(self.io);
        try dir.writeFile(self.io, .{ .sub_path = source_file_name, .data = json });
    }

    /// The installed dictionary. Only once `phase` is `.done`.
    fn open(self: *Install) !dict.Dict {
        return switch (try dict.openOrBeginBuild(self.alloc, self.io, self.target)) {
            .ready => |d| d,
            // Just built at the current schema: never.
            .upgrading => |m| {
                var migration = m;
                migration.deinit();
                return error.IndexNotBuilt;
            },
            .building => |b| {
                var builder = b;
                builder.deinit();
                return error.IndexNotBuilt;
            },
        };
    }

    fn progress(self: *const Install) Progress {
        return switch (self.phase) {
            .unpacking => .{ .phase = .unpacking, .done = self.extracted, .total = self.entries.items.len },
            .indexing => blk: {
                const b = &self.builder.?;
                break :blk .{ .phase = .indexing, .done = b.file_idx, .total = b.totalFiles(), .terms = b.terms_indexed, .freqs = b.freqs_indexed };
            },
            .done => .{ .phase = .done, .done = 0, .total = 0 },
        };
    }
};

fn isBank(name: []const u8) bool {
    if (!std.ascii.endsWithIgnoreCase(name, ".json")) return false;
    return std.mem.startsWith(u8, name, "term_bank_") or
        std.mem.startsWith(u8, name, "term_meta_bank_") or
        std.mem.startsWith(u8, name, "tag_bank_");
}
