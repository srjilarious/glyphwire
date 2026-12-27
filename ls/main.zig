// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

const std = @import("std");
const builtin = @import("builtin");
const glyphwire = @import("glyphwire");
const build_info = @import("build_info");
const zargs = @import("zargunaught");
const cli = @import("applib").cli;
const names = @import("applib").names;
const gridlayout = @import("applib").gridlayout;
const lsfmt = @import("applib").format;
const lsicons = @import("applib").icons;
const lsconfig = @import("ls_support").config;
const listargs = @import("ls_support").listargs;
const gitstatus = @import("ls_support").gitstatus;
const pathgit = @import("ls_support").pathgit;
const tree = @import("ls_support").tree;
const GitState = gitstatus.State;
const lsentries = @import("applib").entries;

const EntryKind = lsentries.EntryKind;
const FileEntry = lsentries.FileEntry;
const homepath = @import("applib").homepath;
const sortEntries = lsentries.sortEntries;
const freeEntries = lsentries.freeEntries;
const iconForEntry = lsentries.iconForEntry;
const entryMetadataJson = lsentries.entryMetadataJson;
const ownerGroupText = lsentries.ownerGroupText;
const userName = lsentries.userName;
const groupName = lsentries.groupName;

/// glyphwire-ls: a directory listing built on `lsz`'s core scanning logic
/// (see /home/jeffdw/code/lsz/src/main.zig) but re-targeted to draw over a
/// glyphwire connection instead of ANSI escapes -- the first real-world
/// client meant to be launched from glyphwire-shell's prompt (see
/// shell/main.zig's `runCommand`), to exercise the shell/client path
/// against something more than the styled-text demo. Falls back to a
/// plain newline-per-entry stdout listing (the same content a
/// non-glyphwire `ls` would produce) when no session is available,
/// never partially assuming the grid is present.
///
/// The `-l` listing follows exa's column order: permission bits, size,
/// `owner:group`, modified time, then the icon + name (the name last, and
/// its column stretched so the table fills the layer's width). Size,
/// mtime and the permission bits come from `std.Io.Dir.statFile`'s
/// cross-platform `Stat`; uid/gid need a raw `statx(2)` (Zig's reduced
/// std dropped the libc-independent Linux `stat` wrappers, and
/// `std.Io.File.Stat` omits uid/gid on purpose), and the names come from
/// libc `getpwuid`/`getgrgid` (`glyphwire-ls` already links libc) with a
/// decimal-id fallback. On a non-Linux target the Owner column is `0:0`.
/// lsz itself stays the terminal tool; this is a demonstration client,
/// not a replacement.
///
/// The plain (non `-l`) listing *does* now pack into columns like a
/// terminal `ls`: `get_property("size")` exposes the layer's width in
/// cells (it didn't when this was first written), so `writeGrid` fits as
/// many entry columns across it as the longest name allows and fills
/// them column-major (see `applib/gridlayout.zig`). The `-l`
/// listing stays a single server-side `Table`.
///
/// Each entry does get a per-type icon (`draw_icon`, see `iconForEntry`):
/// a real Nerd-Font-style per-extension glyph set was ruled out for lsz's
/// terminal output (the bundled JetBrainsMono-Regular.ttf isn't
/// Nerd-Font-patched, so those glyphs would render as tofu), but that
/// limitation doesn't apply here -- glyphwire's icons are small bitmap
/// images, not font glyphs, so no font patching is needed. Source files
/// and project directories resolve to the Devicon language/tool logos
/// under `assets/icons/dev/`; everything else falls back to the coarser file-type set (`file/*`,
/// themed host-side -- see `ls/icons.zig`). Requires
/// whatever's serving the connection to have actually loaded that catalog
/// (glyphwire-host does, at startup); run against a
/// bare `gw-server` with nothing registered, `draw_icon` would
/// error server-side and drop the connection -- not handled specially
/// here since glyphwire-ls is meant to run under glyphwire-host anyway.
///
/// Arg parsing is zargunaught, the same library and pattern lsz itself
/// uses (`zargs.ArgParser` + `hasOption`/`positional`), ported over
/// rather than hand-rolling another arg loop.
pub fn main(init: std.process.Init) !void {
    const alloc = init.gpa;
    const io = init.io;

    var parser = try zargs.ArgParser.init(alloc, .{
        .name = "gw-ls",
        .description = "Lists the contents of a directory, drawn over a glyphwire connection.",
        .positionals = &.{
            .{ .name = "path", .description = "Files or directories to list", .optional = true, .repeat = true },
        },
        .defaultPositionalArgs = zargs.DefaultValue.param("."),
        .opts = &.{
            .{ .longName = "hidden", .shortName = "a", .description = "Show hidden files and directories", .maxNumParams = 0 },
            .{ .longName = "long", .shortName = "l", .description = "Long listing: adds permission bits, size, owner:group, and modified time", .maxNumParams = 0 },
            .{ .longName = "large", .shortName = "L", .description = "Large format (the default): bigger icons (ls.conf.lua large_icon_px, 32 by default; taller rows in a long listing to fit). Wins over -S if both are given", .maxNumParams = 0 },
            .{ .longName = "small", .shortName = "S", .description = "Small format: smaller icons (ls.conf.lua small_icon_px, 16 by default) in both the normal and long (-l) listing", .maxNumParams = 0 },
            .{ .longName = "human", .shortName = "h", .description = "Human-readable sizes (KB/MB/GB) -- the default; the explicit opposite of --bytes", .maxNumParams = 0 },
            .{ .longName = "bytes", .description = "Show sizes as a raw byte count instead of KB/MB/GB (wins unless -h is also given)", .maxNumParams = 0 },
            .{ .longName = "git", .description = "Show git status: ignored entries dimmed, a mark after changed ones (on by default; ls.conf.lua git). Wins over --no-git if both are given", .maxNumParams = 0 },
            .{ .longName = "no-git", .description = "Don't show git status", .maxNumParams = 0 },
            .{ .longName = "tree", .description = "Show directories with everything below them, and named files under their directories, as a tree. What git ignores is left out and counted at the end unless -g is given. With -l, size and time follow the name", .maxNumParams = 0 },
            .{ .longName = "ignored", .shortName = "g", .description = "Show what git ignores, dimmed: the default without --tree (ls.conf.lua show_ignored, tree_show_ignored). -a does too", .maxNumParams = 0 },
            .{ .longName = "no-ignored", .shortName = "G", .description = "Leave out what git ignores and count it at the end. The last of -g and -G wins, so either can go in an alias", .maxNumParams = 0 },
            .{ .longName = "depth", .description = "With --tree, how many levels to show below each directory (default all)", .minNumParams = 1, .maxNumParams = 1, .valueName = "n" },
            .{ .longName = "help", .description = "Print this help and exit", .skipsPositionalChecks = true },
            .{ .longName = "version", .shortName = "V", .description = "Print the version and exit", .maxNumParams = 0, .skipsPositionalChecks = true },
        },
    });
    defer parser.deinit();

    var args = cli.parseArgsOrFail(io, "gw-ls", &parser, init.minimal.args);
    defer args.deinit();

    if (args.hasOption("version")) glyphwire.version.printAndExit(io, .of(build_info));
    if (args.hasOption("help")) {
        cli.printHelp(alloc, "gw-ls", &parser, &args);
        return;
    }

    const show_hidden = args.hasOption("hidden");
    const long_list = args.hasOption("long");
    const large_flag = args.hasOption("large");
    const small_flag = args.hasOption("small");
    // `--bytes` shows raw byte counts; `-h`/`--human` is the explicit
    // opposite and wins if both are passed (so `ls -h` under an aliased
    // `--bytes` still gets the readable format).
    const raw_bytes = args.hasOption("bytes") and !args.hasOption("human");

    // `--git` / `--no-git` as given (`--git` wins, so it can force marks
    // back on under an aliased `--no-git`), null for neither.
    const git_flag: ?bool = if (args.hasOption("git"))
        true
    else if (args.hasOption("no-git"))
        false
    else
        null;

    const as_tree = args.hasOption("tree");
    // `-g` / `-G` as given, the last one winning: an alias comes first on
    // the command line, so what's typed after it can undo it either way.
    var ignored_flag: ?bool = null;
    for (args.options.items) |option| {
        if (std.mem.eql(u8, option.name, "ignored")) ignored_flag = true;
        if (std.mem.eql(u8, option.name, "no-ignored")) ignored_flag = false;
    }
    const depth: ?usize = if (args.optionVal("depth")) |text| depth: {
        if (!as_tree) cli.fail(io, "gw-ls: --depth needs --tree\n", .{});
        const n = std.fmt.parseInt(usize, text, 10) catch 0;
        if (n == 0) cli.fail(io, "gw-ls: --depth needs a number from 1 up, not {s}\n", .{text});
        break :depth n;
    } else null;

    // Never empty: defaultPositionalArgs fills in "." when none are given.
    const operands = args.positionals();

    // Icon sizes and git settings from `~/.config/glyphwire/ls.conf.lua`
    // (see `ls/config.zig`), or the built-in defaults if there's no file.
    // Read once here and passed to `writeGrid` / `writeLongTable`.
    const cfg = cfg: {
        const dir = glyphwire.configDirPath(alloc, init.environ_map) catch break :cfg lsconfig.LsConfig{};
        defer alloc.free(dir);
        break :cfg lsconfig.loadFromDir(alloc, io, dir);
    };
    const show_ignored = ignored_flag orelse
        (show_hidden or if (as_tree) cfg.tree_show_ignored else cfg.show_ignored);

    // Operands that couldn't be read. Reported only after connecting:
    // gw-shell runs a job on a pty, which merges stderr into stdout, so
    // a message written before `connectFromEnv` sends the handshake
    // marker would make the shell take gw-ls for a plain program and
    // mirror the marker onto the grid as text.
    var problems: Problems = .{};
    defer problems.deinit(alloc);

    // Large icons by default in both views; `-S` opts into small ones
    // (also in both); `-L` wins if both are given, so it can force
    // large back on even under an inherited/aliased `-S`. Resolved
    // here rather than threaded through as three-way state, so
    // `writeGrid`/`writeLongTable` only ever see a plain `large: bool`.
    const large = large_flag or !small_flag;
    // What a directory entry carries for the shell to list it the
    // same way once picked. See `ls/listargs.zig`.
    var depth_buf: [32]u8 = undefined;
    var args_buf: [listargs.max][]const u8 = undefined;
    const list_args = listargs.args(.{
        .hidden = show_hidden,
        .long = long_list,
        .large = large,
        .raw_bytes = raw_bytes,
        .git = git_flag,
        .tree = as_tree,
        .ignored = ignored_flag,
        .depth_flag = if (depth) |n| try std.fmt.bufPrint(&depth_buf, "--depth={d}", .{n}) else null,
    }, &args_buf);

    if (as_tree) {
        try runTree(init, operands, &problems, .{
            .show_hidden = show_hidden,
            .show_ignored = show_ignored,
            .stat = long_list,
            .depth = depth,
        }, .{
            .git_timeout_ms = if (git_flag orelse cfg.git) cfg.git_timeout_ms else null,
            .raw_bytes = raw_bytes,
            .list_args = list_args,
            .name_ellipsis = cfg.name_ellipsis,
        });
        if (problems.lines.items.len > 0) std.process.exit(2);
        return;
    }

    var listings = try classifyAndList(io, alloc, operands, show_hidden, long_list, &problems);
    defer freeListings(alloc, listings);
    const git_timeout: ?u32 = if (git_flag orelse cfg.git) cfg.git_timeout_ms else null;
    var hidden: Hidden = .{};
    if (git_timeout != null or !show_ignored) {
        var git_arena: std.heap.ArenaAllocator = .init(alloc);
        defer git_arena.deinit();
        var paths: pathgit.PathGit = .init(io, alloc, git_arena.allocator());
        defer paths.deinit();
        try addGitStates(io, alloc, listings, &paths, git_timeout, show_hidden, show_ignored);
        if (!show_ignored) hidden = try dropIgnored(alloc, &listings, &paths, operands.len == 1);
    }
    var note_arena: std.heap.ArenaAllocator = .init(alloc);
    defer note_arena.deinit();
    const note = try hiddenNote(note_arena.allocator(), hidden);

    if (glyphwire.Client.connectFromEnv(io, alloc, init.environ_map)) |connected| {
        var client = connected;
        defer client.deinit();
        names.load(&client, cfg.name_ellipsis);
        try problems.draw(&client);
        for (listings, 0..) |listing, i| {
            // A blank separator row between blocks (only when there's more
            // than one).
            if (i > 0) {
                const c = try client.getCursor(.{});
                try client.setCursor(c.row + 1, 0, .{});
            }
            if (listing.header) |h| {
                const c = try client.getCursor(.{});
                try client.setCursor(c.row, 0, .{});
                try client.writeText(h, .{ .fg = header_color });
                const c2 = try client.getCursor(.{});
                try client.setCursor(c2.row + 1, 0, .{});
            }
            if (long_list) {
                try writeLongTable(&client, listing.entries, listing.git, large, raw_bytes, cfg, list_args);
            } else {
                try writeGrid(&client, listing.entries, listing.git, large, cfg, list_args);
            }
        }
        if (note) |text| try drawNote(&client, text);
    } else |_| {
        problems.printToStderr(io);
        try ignoreClosedPipe(writePlain(io, listings, long_list, raw_bytes));
        printNote(note);
    }
    // Like coreutils `ls`: an operand that couldn't be listed is exit 2.
    if (problems.lines.items.len > 0) std.process.exit(2);
}

/// The "cannot access/open" messages for operands gw-ls couldn't read,
/// collected while listing and reported once the output path is known
/// (see where `main` declares it).
const Problems = struct {
    lines: std.ArrayList([]u8) = .empty,

    fn add(self: *Problems, alloc: std.mem.Allocator, comptime fmt: []const u8, args: anytype) !void {
        const line = try std.fmt.allocPrint(alloc, fmt, args);
        errdefer alloc.free(line);
        try self.lines.append(alloc, line);
    }

    fn printToStderr(self: *const Problems, io: std.Io) void {
        var buf: [1024]u8 = undefined;
        var w = std.Io.File.stderr().writer(io, &buf);
        for (self.lines.items) |line| w.interface.print("{s}\n", .{line}) catch return;
        w.interface.flush() catch {};
    }

    /// After the handshake, stderr goes to the shell's own stdout rather
    /// than the grid, so the messages are drawn instead.
    fn draw(self: *const Problems, client: *glyphwire.Client) !void {
        for (self.lines.items) |line| {
            const c = try client.getCursor(.{});
            try client.setCursor(c.row, 0, .{});
            try client.writeText(line, .{ .fg = error_color });
            const c2 = try client.getCursor(.{});
            try client.setCursor(c2.row + 1, 0, .{});
        }
    }

    fn deinit(self: *Problems, alloc: std.mem.Allocator) void {
        for (self.lines.items) |line| alloc.free(line);
        self.lines.deinit(alloc);
    }
};

/// Words for the errors an operand commonly fails with; anything else
/// keeps its error name.
fn describeError(err: anyerror) []const u8 {
    return switch (err) {
        error.CurrentDirUnlinked => "the current directory has been deleted",
        error.FileNotFound => "no such file or directory",
        error.AccessDenied, error.PermissionDenied => "permission denied",
        error.NotDir => "not a directory",
        else => @errorName(err),
    };
}

/// One rendered block: a group of entries under an optional header. A
/// single-operand run produces exactly one (headerless) `Listing`;
/// multiple operands produce the coreutils layout -- one headerless block
/// for all the non-directory operands, then one headed block per
/// directory operand (see `classifyAndList`).
const Listing = struct {
    /// `"<operand>:"` printed above the entries, or null for a lone
    /// unlabeled block.
    header: ?[]const u8,
    entries: []FileEntry,
    /// The directory operand whose contents `entries` are, or null for the
    /// loose-files block. Borrowed from the command line.
    dir: ?[]const u8,
    /// Each entry's git state, parallel to `entries`, or empty when git
    /// status is off or unavailable (`addGitStates`). Owned.
    git: []GitState = &.{},
    /// Left out by `dropIgnored`, which frees it.
    dropped: bool = false,
};

/// The `FileEntry` for a path named on the command line that isn't a
/// directory (a file, a symlink, a device node), see `entries.statPath`.
/// Null, noted in `problems`, if the path can't be stat'd.
fn statOperand(io: std.Io, alloc: std.mem.Allocator, path: []const u8, long_list: bool, problems: *Problems) !?FileEntry {
    return lsentries.statPath(io, alloc, path, long_list) catch |err| {
        try problems.add(alloc, "gw-ls: cannot access {s}: {s}", .{ path, describeError(err) });
        return null;
    };
}

/// Split the command-line operands (default `["."]`) into the coreutils
/// render layout: one headerless `Listing` for every non-directory
/// operand (collected together, name-sorted), followed by one `Listing`
/// per directory operand holding that directory's contents. Headers
/// (`"<operand>:"`) are attached only when there's more than one block to
/// draw -- a lone directory (the common `ls` / `ls somedir` case) stays
/// unlabeled. Directory operands are listed in the order given.
fn classifyAndList(io: std.Io, alloc: std.mem.Allocator, operands: []const []const u8, show_hidden: bool, long_list: bool, problems: *Problems) ![]Listing {
    var listings: std.ArrayList(Listing) = .empty;
    errdefer {
        for (listings.items) |l| {
            if (l.header) |h| alloc.free(h);
            freeEntries(alloc, l.entries);
        }
        listings.deinit(alloc);
    }

    var loose: std.ArrayList(FileEntry) = .empty;
    errdefer freeEntries(alloc, loose.items);
    var dir_ops: std.ArrayList([]const u8) = .empty;
    defer dir_ops.deinit(alloc);

    for (operands) |op| {
        if (isDirOperand(io, op)) {
            try dir_ops.append(alloc, op);
        } else if (try statOperand(io, alloc, op, long_list, problems)) |entry| {
            try loose.append(alloc, entry);
        }
    }
    sortEntries(loose.items);

    const block_count = dir_ops.items.len + @as(usize, if (loose.items.len > 0) 1 else 0);
    const need_headers = block_count > 1;

    if (loose.items.len > 0) {
        const owned = try loose.toOwnedSlice(alloc); // `loose` is now empty
        listings.append(alloc, .{ .header = null, .entries = owned, .dir = null }) catch |err| {
            freeEntries(alloc, owned);
            return err;
        };
    } else {
        loose.clearAndFree(alloc); // leaves `loose` in the empty state
    }

    for (dir_ops.items) |dir_op| {
        // A directory that can't be read gets no block at all, not an
        // empty one (which `-l` would draw as a bare table header).
        const entries = lsentries.listDir(io, alloc, dir_op, .{ .show_hidden = show_hidden, .stat = long_list }) catch |err| {
            try problems.add(alloc, "gw-ls: cannot open {s}: {s}", .{ dir_op, describeError(err) });
            continue;
        };
        const header: ?[]const u8 = if (need_headers)
            std.fmt.allocPrint(alloc, "{s}:", .{dir_op}) catch |err| {
                freeEntries(alloc, entries);
                return err;
            }
        else
            null;
        listings.append(alloc, .{ .header = header, .entries = entries, .dir = dir_op }) catch |err| {
            if (header) |h| alloc.free(h);
            freeEntries(alloc, entries);
            return err;
        };
    }

    return listings.toOwnedSlice(alloc);
}

/// Whether an operand is listed as a directory. A symlink to one isn't,
/// unless typed with a trailing `/`, which the stat resolves.
fn isDirOperand(io: std.Io, op: []const u8) bool {
    const st = std.Io.Dir.cwd().statFile(io, op, .{ .follow_symlinks = false }) catch return false;
    return st.kind == .directory;
}

fn freeListings(alloc: std.mem.Allocator, listings: []Listing) void {
    for (listings) |l| freeListing(alloc, l);
    alloc.free(listings);
}

fn freeListing(alloc: std.mem.Allocator, l: Listing) void {
    if (l.header) |h| alloc.free(h);
    freeEntries(alloc, l.entries);
    alloc.free(l.git);
}

/// One `git status` run feeding a directory operand's listing.
const GitRun = struct {
    pending: gitstatus.Pending,
    listing: usize,
};

/// Fills each listing's `git` from `git status` (see `applib/gitstatus.zig`).
/// Every run is started before any is read, so they overlap, and all of
/// them share one `timeout_ms` budget: a listing whose git misses it is
/// drawn without marks, the others keep theirs.
///
/// A directory listing also gains the entries git reports deleted
/// (`addDeleted`), so it runs even for a directory that's empty on disk.
/// The loose files take one run per repository (`pathgit`), not one per
/// file or per directory: `gw-ls **/*.zig` names files in hundreds.
///
/// Unless `show_ignored`, `loose` covers the listed directories too, for
/// `dropIgnored`. That needs no git: with a null `timeout_ms` none runs,
/// and `loose` goes by the `.gitignore` files.
fn addGitStates(io: std.Io, alloc: std.mem.Allocator, listings: []Listing, loose: *pathgit.PathGit, timeout_ms: ?u32, show_hidden: bool, show_ignored: bool) !void {
    for (listings) |listing| {
        if (listing.dir) |dir| {
            if (!show_ignored) try loose.add(dir, true);
        } else {
            for (listing.entries) |entry| try loose.add(entry.name, false);
        }
    }
    const deadline = std.Io.Timestamp.now(io, .awake).toMilliseconds() + (timeout_ms orelse return);

    var runs: std.ArrayList(GitRun) = .empty;
    defer runs.deinit(alloc);
    // Whatever's still pending on an error: reaped, not leaked as zombies.
    errdefer for (runs.items) |*r| gitstatus.cancel(io, alloc, &r.pending);

    for (listings, 0..) |listing, li| {
        if (listing.dir) |dir| {
            try runs.ensureUnusedCapacity(alloc, 1);
            if (try gitstatus.start(io, alloc, dir, &.{"."})) |p| {
                runs.appendAssumeCapacity(.{ .pending = p, .listing = li });
            }
        }
    }
    try loose.start();

    // From here on every run is finished (reaped) whatever happens, so
    // the errdefer above has nothing left to cancel.
    const all = try runs.toOwnedSlice(alloc);
    defer alloc.free(all);
    for (all, 0..) |*run, ri| {
        var marks = gitstatus.finish(io, alloc, &run.pending, deadline) orelse continue;
        defer marks.deinit(alloc);
        const listing = &listings[run.listing];
        fillGitStates(io, alloc, listing, &marks, show_hidden) catch |err| {
            for (all[ri + 1 ..]) |*rest| gitstatus.cancel(io, alloc, &rest.pending);
            return err;
        };
    }

    loose.finish(deadline);
    for (listings) |*listing| {
        if (listing.dir != null) continue;
        listing.git = try alloc.alloc(GitState, listing.entries.len);
        for (listing.entries, listing.git) |entry, *state| {
            const real = try loose.realPath(entry.name, false);
            state.* = (if (real) |r| loose.state(r) else null) orelse .none;
        }
    }
}

/// How many ignored entries a listing left out.
const Hidden = struct { files: usize = 0, dirs: usize = 0 };

/// Takes what git ignores out of `listings`, and counts it. Operands go
/// too, since the shell expands `**/*.md` without looking at `.gitignore`,
/// but not a lone one (`ls/tree.zig` has the same rule): that was asked
/// for, with everything in it if it is itself ignored.
fn dropIgnored(alloc: std.mem.Allocator, listings: *[]Listing, git: *pathgit.PathGit, lone_operand: bool) !Hidden {
    var hidden: Hidden = .{};
    var kept: usize = 0;
    for (listings.*) |*listing| {
        // A directory that couldn't be resolved keeps all its entries.
        const dir_real = if (listing.dir) |dir| try git.realPath(dir, true) else null;
        const dir_ignored = if (dir_real) |real| try git.isIgnored(real, true) else false;
        if (dir_ignored and !lone_operand) {
            hidden.dirs += 1;
            listing.dropped = true;
            continue;
        }
        const asked_for = dir_ignored or listing.dir != null and dir_real == null or listing.dir == null and lone_operand;
        if (!asked_for) try dropIgnoredEntries(alloc, listing, git, dir_real, &hidden);
        // Loose files that all went leave no block behind.
        if (listing.dir == null and listing.entries.len == 0) listing.dropped = true;
        if (!listing.dropped) kept += 1;
    }

    const left = try alloc.alloc(Listing, kept);
    var n: usize = 0;
    for (listings.*) |listing| {
        if (listing.dropped) {
            freeListing(alloc, listing);
        } else {
            left[n] = listing;
            n += 1;
        }
    }
    alloc.free(listings.*);
    listings.* = left;
    return hidden;
}

/// `dropIgnored` for one block's entries; `dir_real` is null for the loose
/// files.
fn dropIgnoredEntries(alloc: std.mem.Allocator, listing: *Listing, git: *pathgit.PathGit, dir_real: ?[]const u8, hidden: *Hidden) !void {
    const drop = try alloc.alloc(bool, listing.entries.len);
    defer alloc.free(drop);
    var kept: usize = 0;
    for (listing.entries, drop) |entry, *gone| {
        const is_dir = entry.kind == .directory;
        const real: ?[]const u8 = if (dir_real) |dir|
            try std.fs.path.join(git.arena, &.{ dir, entry.name })
        else
            try git.realPath(entry.name, false);
        // A deleted entry is there because git tracks it.
        gone.* = !entry.deleted and real != null and try git.isIgnored(real.?, is_dir);
        if (!gone.*) kept += 1;
    }
    if (kept == listing.entries.len) return;

    const entries = try alloc.alloc(FileEntry, kept);
    errdefer alloc.free(entries);
    const states = try alloc.alloc(GitState, if (listing.git.len > 0) kept else 0);
    var n: usize = 0;
    for (listing.entries, drop, 0..) |entry, gone, i| {
        if (gone) {
            if (entry.kind == .directory) hidden.dirs += 1 else hidden.files += 1;
            lsentries.freeEntry(alloc, entry);
            continue;
        }
        entries[n] = entry;
        if (states.len > 0) states[n] = listing.git[i];
        n += 1;
    }
    alloc.free(listing.entries);
    alloc.free(listing.git);
    listing.entries = entries;
    listing.git = states;
}

/// `addGitStates` for one directory listing whose git has finished.
fn fillGitStates(io: std.Io, alloc: std.mem.Allocator, listing: *Listing, marks: *const gitstatus.Marks, show_hidden: bool) !void {
    try addDeleted(io, alloc, listing, listing.dir.?, marks, show_hidden);
    listing.git = try alloc.alloc(GitState, listing.entries.len);
    for (listing.entries, listing.git) |entry, *state| {
        state.* = if (entry.deleted) marks.deletedState(entry.name) else marks.get(entry.name);
    }
}

/// Adds the entries `marks` reports deleted to `listing` (the contents
/// of `dir`), in name order with the rest. Runs before `listing.git` is
/// filled, which is parallel to the entries.
fn addDeleted(io: std.Io, alloc: std.mem.Allocator, listing: *Listing, dir: []const u8, marks: *const gitstatus.Marks, show_hidden: bool) !void {
    const dir_abs = try homepath.absolute(io, alloc, dir);
    defer alloc.free(dir_abs);
    const gone = try marks.deletedEntries(alloc, listing.entries, dir_abs, show_hidden);
    if (gone.len == 0) {
        alloc.free(gone);
        return;
    }
    defer alloc.free(gone);
    const merged = alloc.alloc(FileEntry, listing.entries.len + gone.len) catch |err| {
        for (gone) |e| lsentries.freeEntry(alloc, e);
        return err;
    };
    @memcpy(merged[0..listing.entries.len], listing.entries);
    @memcpy(merged[listing.entries.len..], gone);
    alloc.free(listing.entries);
    listing.entries = merged;
    sortEntries(listing.entries);
}

/// `git[i]`, or `.none` when the listing carries no git states.
fn gitStateAt(git: []const GitState, i: usize) GitState {
    return if (i < git.len) git[i] else .none;
}

/// Whether any entry gets a mark after its name: what decides if the
/// grid reserves columns for one.
fn anyGitMark(git: []const GitState) bool {
    for (git) |g| if (g.mark() != null) return true;
    return false;
}

// ── Styling ────────────────────────────────────────────────────────────────
//
// Every colour is a theme role or palette slot the host resolves (see
// `glyphwire.theme`), so a listing already in the scrollback follows a
// theme switch along with everything else in the window.

const role = glyphwire.Color.role;
const ansi = glyphwire.Color.ansi;

const dir_color = role(.dir);
const symlink_color = role(.symlink);
const file_color = role(.file);
const detail_color = role(.fg_dim);
/// The `<operand>:` header printed above each block in a multi-operand
/// listing, and the `total ...` summary line (`-l`).
const header_color = role(.fg_strong);
/// A "cannot access/open" line for an operand that couldn't be read.
const error_color = role(.message_error);

// ── `-l` table cell colors (lsd-inspired) ────────────────────────────────
//
// The server-side table gives each cell one foreground color for its
// whole text -- no per-character styling, no bold -- so lsd's per-bit
// permission coloring is approximated by splitting the mode into four
// separately-colored cells (type char + three rwx triads) and coloring
// each triad as a unit by how open it is. Owner and group get their own
// name columns so the "brighter for owner, dimmer for group" pair lsd
// uses (it leans on bold there, which a cell can't do) still reads.
// These are palette slots rather than roles: "how open" is a traffic
// light, and the slots are exactly that set of hues at three weights.

/// rwx triad cell, colored as a unit by access level -- `permTriadColor`.
const perm_none = ansi(.bright, .black); // `---`  grey
const perm_read = ansi(.dim, .green); //    `r--`
const perm_rwx = ansi(.bright, .green); //  `rwx`
const perm_write = ansi(.normal, .yellow); // `rw-`
const perm_exec = ansi(.normal, .red); //  `--x`/`r-x`

/// Owner-name column: yellow, standing in for lsd's bold user color.
const owner_color = ansi(.normal, .yellow);
/// Group-name column: the dim weight of the same yellow -- lsd's
/// non-bold group tone.
const group_color = ansi(.dim, .yellow);
/// Time column: a muted blue, deliberately not the one directories use.
const time_color = ansi(.dim, .cyan);

/// Foreground for one `formatPermTriad` cell, by how much access it
/// grants -- see the color block above on why this is per-triad and not
/// per-bit.
fn permTriadColor(triad: []const u8) glyphwire.Color {
    const has_r = triad.len > 0 and triad[0] == 'r';
    const has_w = triad.len > 1 and triad[1] == 'w';
    const has_x = triad.len > 2 and triad[2] == 'x';
    if (!has_r and !has_w and !has_x) return perm_none;
    if (has_w and has_x) return perm_rwx;
    if (has_w) return perm_write;
    if (has_x) return perm_exec;
    return perm_read;
}

/// Foreground for the permission string's leading type-character cell:
/// reuses the name colors so a `d`/`l` reads the same hue as the entry's
/// own name, and a regular file's `-` stays quietly dim.
fn permTypeColor(kind: EntryKind) glyphwire.Color {
    return switch (kind) {
        .directory => dir_color,
        .sym_link => symlink_color,
        .other => role(.special), // device/socket/fifo
        .file => perm_none,
    };
}

/// The name colour for an entry, dimmed to the `hidden` roles (what
/// zoe's tree uses for an ignored file shown anyway) when git ignores it.
fn nameColor(kind: EntryKind, git: GitState) glyphwire.Color {
    if (git == .ignored) return if (kind == .directory) role(.hidden_dir) else role(.hidden);
    return switch (kind) {
        .directory => dir_color,
        .sym_link => symlink_color,
        else => file_color,
    };
}

const gitMarkColor = gitstatus.markColor;

/// Foreground color for a `-l` Size cell, ramped by magnitude so a large
/// file stands out without reading the digits: sub-KB stays the same dim
/// gray the other detail columns use, KB-range is green, MB-range amber,
/// GB-and-up red. A table cell carries one foreground color for its whole
/// text (see `writeLongTable`'s `TableCellInput`), so this is chosen once
/// per entry, not per digit -- the same reason `formatPermBits` doesn't
/// color its flags individually.
fn sizeColor(size: u64) glyphwire.Color {
    if (size < lsfmt.KBytes) return detail_color;
    if (size < lsfmt.MBytes) return ansi(.normal, .green);
    if (size < lsfmt.GBytes) return ansi(.normal, .yellow);
    return ansi(.normal, .red);
}

// ── Long-listing formatting ─────────────────────────────────────────────────
//
// The size / permission-bit / timestamp / owner:group formatters live in
// the pure `applib` module (`applib/format.zig`, re-exported here as
// `lsfmt`) so `tests/ls_tests.zig` can exercise them directly. What can't
// move there is the uid/gid *lookup* below: it needs a raw `statx(2)` and
// libc's `getpwuid`/`getgrgid`, neither of which belongs in a pure module.

// ── glyphwire output ──────────────────────────────────────────────────────

/// Floor the stretched Name column (`writeLongTable`) is clamped to when
/// the layer is too narrow to give it its leftover-width share -- the
/// table then clips the longest names with a trailing `…`, same as a
/// terminal `ls` in a cramped window. There's no ceiling: Name is the
/// last column and deliberately absorbs whatever width the fixed columns
/// leave so the table fills the layer (exa's layout). Still also the
/// floor `maxDisplayLen` is clamped up to for `writeGrid`'s per-column
/// name area, so an all-short-names listing doesn't squeeze its header.
const min_name_width = 8;

/// The widest an entry's Name content (filename plus its `/`/` -> target`
/// suffix) actually is, in **display cells** -- East Asian wide
/// codepoints count 2, matching how `core.writeText` advances the cursor
/// and `gridlayout.truncateToCols` trims, so this agrees with the
/// truncation math that eventually runs against it. `writeGrid` uses it
/// to size each column's name area to the *real* data instead of a blind
/// constant.
fn maxDisplayLen(entries: []const FileEntry) usize {
    var max_len: usize = 0;
    for (entries) |entry| {
        var len = gridlayout.displayWidth(entry.name);
        switch (entry.kind) {
            .directory => len += 1, // trailing "/"
            .sym_link => if (entry.link_target) |tgt| {
                len += 4 + gridlayout.displayWidth(tgt); // " -> "
            },
            else => {},
        }
        max_len = @max(max_len, len);
    }
    return max_len;
}

/// The plain (non `-l`) listing: packs entries into columns across the
/// layer's width like a terminal `ls -C`, starting at the layer's current
/// cursor row and leaving the cursor at the start of the row after the
/// last band -- glyphwire-shell resyncs from `get_property(cursor)` after
/// this process exits (see `Prompt.submitLine`), so there's no fixed row
/// count it needs to guess. Each entry gets a leading icon (`iconForEntry`)
/// before its (possibly truncated) name. See `writeLongTable` for `-l`,
/// which renders as a server-side `Table` instead.
///
/// **Column packing.** `get_property("size")` gives the layer width in
/// cells; `gridlayout.compute` (in `applib`) turns that
/// plus the longest entry's display width into a `Grid` -- how many entry
/// columns fit, how many rows per column, and the cell stride between
/// blocks. Fill is **column-major**: entry 0,1,2... run down the first
/// column, then continue in the second, matching `ls -C`. A listing whose
/// longest name doesn't leave room for a second column just comes out
/// single-column, same as before this packing existed (and in that case
/// names are left un-truncated, long symlink targets included).
///
/// The icon renders `.natural` (aspect-preserving, shrink-only) capped to
/// `max_icon_h` pixels tall -- `cfg.small_icon_px` (default 16) or, with
/// `-L`, `cfg.large_icon_px` (default 32), both from `ls.conf.lua`. The block
/// height (`Grid.block_rows`) is `ceil(max_icon_h / cell_h)`, floored at 1
/// (small) or 2 (large, so a blank row sits between bands and one band's
/// icon doesn't overlap the next's text) and capped at 6. `h_align =
/// .start` / `v_align = .center` place the icon flush against the block's
/// left edge, vertically centered; `icon_col_width` reserves the columns
/// its width covers plus a gap. This needs the session's cell pixel size
/// (`get_cell_metrics`); a host that doesn't answer leaves `max_icon_h ==
/// 0` and every mode falls back to a one-cell `.fit`.
///
/// Sends the whole listing as two batches rather than a call per entry: pass 1 is one `batch` request
/// that creates every entry's metadata tag at once (nothing is drawn, so
/// no half-painted grid is ever visible -- this just collapses N
/// `create_metadata` round trips into one); pass 2 is one `batch`
/// notification carrying every `draw_icon`/`set_property`/`write_text`
/// call, so glyphwire-host composites the finished grid in a single
/// frame instead of visibly painting it a band at a time.
///
/// Because pass 2 can't read the cursor back mid-batch (the old
/// per-band `getCursor`), the draw row is tracked locally:
/// `set_property(cursor)` resolves an out-of-bounds row by scrolling and
/// clamping to the last row (`Layer.resolveRow`), so once a band reaches
/// the bottom every later band draws on that same last row while its
/// trailing cursor move scrolls the listing up --
/// `@min(draw_row + block_rows, rows - 1)` reproduces that clamp exactly.
/// Within a band every column's entry is drawn at that one row, so no
/// scroll happens until the band's trailing `setCursor` advances past it.
///
/// Every entry's metadata tag (below) embeds its `abs_path` -- resolved
/// once when the entry was scanned (see `FileEntry.abs_path`) -- so
/// whatever reads it back (glyphwire-shell's `browseEnter`, eventually
/// other tools) doesn't have to share this process's cwd, and a listing
/// that mixes directories (the multi-operand loose-files block) still
/// tags each entry with its own real path.
fn writeGrid(client: *glyphwire.Client, entries: []const FileEntry, git: []const GitState, large: bool, cfg: lsconfig.LsConfig, list_args: []const []const u8) !void {
    if (entries.len == 0) return;
    const alloc = client.alloc;
    var buf: [std.Io.Dir.max_path_bytes + 8]u8 = undefined;
    var name_buf: [std.Io.Dir.max_path_bytes + 8]u8 = undefined;

    // The icon renders `.natural` (aspect-preserving, shrink-only) capped
    // to `max_icon_h` pixels tall -- `cfg.large_icon_px` / `small_icon_px`
    // from `ls.conf.lua` (32 / 16 by default). `block_rows` is how many
    // physical rows one band spans, derived from that height and the cell
    // size so the icon has room without a fixed 2-vs-1 assumption;
    // `icon_col_width` reserves the leading columns before the name and
    // `icon_cols_spanned` is how many the icon's width actually covers (so
    // every one gets metadata-tagged, not just the anchor). Without cell
    // metrics the server falls back to a one-cell `.fit` (`max_icon_h ==
    // 0`) and `block_rows` / reserve stay at their `.fit` values.
    var icon_col_width: usize = 2;
    var max_icon_h: u32 = 0;
    var icon_cols_spanned: usize = 1;
    var block_rows: usize = 1;

    const metrics = metrics_blk: {
        const m = client.getCellMetrics() catch |err| {
            if (large) return err;
            break :metrics_blk null;
        };
        break :metrics_blk m;
    };

    if (metrics) |m| {
        const cell_w: usize = m.w;
        const cell_h: usize = m.h;
        max_icon_h = if (large) cfg.large_icon_px else cfg.small_icon_px;
        // A band is as many rows tall as the icon needs, floored so large
        // mode keeps its "blank row between bands" and small mode stays a
        // single row when the icon fits one, capped so a huge configured
        // size can't make one entry swallow the window.
        const rows_for_icon = (@as(usize, max_icon_h) + cell_h - 1) / cell_h;
        block_rows = std.math.clamp(rows_for_icon, if (large) @as(usize, 2) else 1, 6);
        icon_cols_spanned = (@as(usize, max_icon_h) + cell_w - 1) / cell_w;
        icon_col_width = icon_cols_spanned + 1;
    }

    // Fit as many entry columns across the layer as the longest name
    // allows (single-column if it doesn't fit two), then fill them
    // column-major.
    const layer = try client.getSize();
    // A git mark is a space and one cell after the name; every name area
    // makes room for it when any entry has one, so marks never get cut.
    const mark_cols: usize = if (anyGitMark(git)) 2 else 0;
    const grid = gridlayout.compute(entries.len, maxDisplayLen(entries) + mark_cols, layer.cols, .{
        .icon_cols = icon_col_width,
        .block_rows = block_rows,
    });

    // A blank row between whatever's above (the shell's prompt line, or a
    // multi-operand block's `<operand>:` header) and the first band, so the
    // icons aren't crammed right against it. The `-l` table has no
    // equivalent -- it sits directly under its own `total` line, matching a
    // terminal `ls -l`. `set_property(cursor)` past the bottom row just
    // scrolls one line, same as any other output.
    {
        const before = try client.getCursor(.{});
        try client.setCursor(before.row + 1, 0, .{});
    }

    const start = try client.getCursor(.{});

    // Pass 1: one batch request creating every entry's metadata tag.
    // Each cell an entry's block touches (icon and name) shares one
    // metadata id: a whole run is tagged once rather than the same blob
    // copied per cell. The blob's
    // `kind` / `path` (and `mimetype`, for files) are what
    // glyphwire-shell's `activateSelectionAt` and any future context-menu
    // client read -- see `entryMetadataJson`.
    const metas = try alloc.alloc(glyphwire.MetadataHandle, entries.len);
    defer alloc.free(metas);
    {
        var meta_batch = client.batch();
        defer meta_batch.deinit();
        const slots = try alloc.alloc(glyphwire.Client.Batch.Slot, entries.len);
        defer alloc.free(slots);
        for (entries, 0..) |entry, i| {
            const json = try entryMetadataJson(alloc, entry, list_args);
            defer alloc.free(json);
            slots[i] = try createEntryMetadata(alloc, &meta_batch, entry, json);
        }
        var results = try meta_batch.send();
        defer results.deinit();
        for (0..entries.len) |i| metas[i] = try results.metadataHandle(slots[i]);
    }

    // Pass 2: one batch notification with every draw call for the whole
    // listing.
    var draw_batch = client.batch();
    defer draw_batch.deinit();

    var draw_row: usize = start.row;
    var band: usize = 0;
    while (band < grid.rows) : (band += 1) {
        var gcol: usize = 0;
        while (gcol < grid.cols) : (gcol += 1) {
            const index = gcol * grid.rows + band; // column-major
            if (index >= entries.len) break;
            const entry = entries[index];
            const base_col = gcol * grid.block_cols;
            const metadata_id = metas[index];

            if (max_icon_h > 0) {
                try draw_batch.drawIcon(draw_row, base_col, iconForEntry(entry), .{
                    .scale = .natural,
                    .h_align = .start,
                    .v_align = .center,
                    .max_h = max_icon_h,
                    .metadata_id = metadata_id,
                });
                // draw_icon only ever tags its own anchor cell -- see
                // core.IconScale's doc comment on why overflow has no
                // automatic data-model footprint. Tag the rest of the
                // icon's row here so browsing resolves correctly anywhere
                // the icon actually renders, not just its leftmost cell.
                var icon_col: usize = 1;
                while (icon_col < icon_cols_spanned) : (icon_col += 1) {
                    try draw_batch.tagMetadata(null, draw_row, base_col + icon_col, metadata_id, false);
                }
            } else {
                try draw_batch.drawIcon(draw_row, base_col, iconForEntry(entry), .{ .metadata_id = metadata_id });
            }

            try draw_batch.setCursor(draw_row, base_col + icon_col_width, .{});
            const raw_name = switch (entry.kind) {
                .directory => std.fmt.bufPrint(&buf, "{s}/", .{entry.name}) catch entry.name,
                .sym_link => if (entry.link_target) |tgt|
                    std.fmt.bufPrint(&buf, "{s} -> {s}", .{ entry.name, tgt }) catch entry.name
                else
                    entry.name,
                else => entry.name,
            };
            // A multi-column grid cuts names to the column's name area
            // (`names.fit`) so a long name doesn't spill
            // into the next column. A single-column listing keeps the
            // full name -- nothing to collide with.
            const name_text = if (grid.cols > 1)
                names.fit(&name_buf, raw_name, grid.name_cols -| mark_cols)
            else
                raw_name;
            const git_state = gitStateAt(git, index);
            // A deleted entry is struck through: there, but not on disk.
            try draw_batch.writeText(name_text, .{ .fg = nameColor(entry.kind, git_state), .metadata_id = metadata_id, .strikethrough = entry.deleted });
            if (git_state.mark()) |mark| {
                // Right after the name rather than in a column of its
                // own, so it reads as part of the entry; tagged with the
                // entry's id so a click on it picks the entry too.
                var mark_buf: [8]u8 = undefined;
                const mark_text = std.fmt.bufPrint(&mark_buf, " {s}", .{mark}) catch mark;
                try draw_batch.writeText(mark_text, .{ .fg = gitMarkColor(git_state), .metadata_id = metadata_id });
            }
            // Mark the name's first cell as the entry's focus cell, the
            // same landing point the `-l` table gets from its `focus`
            // Name column. The icon cells ahead of it are blank, so
            // `find_metadata`'s first-visible-character fallback already
            // lands here -- but that's an accident of the icon carrying
            // no grapheme, and this says it outright.
            try draw_batch.tagMetadata(null, draw_row, base_col + icon_col_width, metadata_id, true);
        }

        // Advance past this band. `block_rows` is 2 in large mode: the
        // blank row keeps this band's icons off the next band's text.
        // See this function's doc comment on why the local `draw_row`
        // clamp mirrors `set_property(cursor)`'s server-side scroll.
        try draw_batch.setCursor(draw_row + grid.block_rows, 0, .{});
        draw_row = @min(draw_row + grid.block_rows, layer.rows - 1);
    }

    var draw_results = try draw_batch.send();
    draw_results.deinit();
}

/// Queues `entry`'s metadata tag on `b`. The drag payload makes it
/// Alt+draggable out of the window, for as long as the listing stays in
/// scrollback; a deleted entry has no file to drag.
fn createEntryMetadata(alloc: std.mem.Allocator, b: *glyphwire.Client.Batch, entry: FileEntry, json: []const u8) !glyphwire.Client.Batch.Slot {
    if (entry.deleted) return b.createMetadata(json);
    var uri: [1][]const u8 = undefined;
    const drag = try lsentries.entryDrag(alloc, entry, &uri);
    defer alloc.free(uri[0]);
    return b.createMetadataDrag(json, drag);
}

/// Body row height, in cells, for `writeLongTable`'s `large` mode when the
/// session's cell size is unknown -- normally it's computed from
/// `ls.conf.lua`'s `large_icon_px` and the real cell height
/// (`largeTableRowHeight`), so a `large_icon_px`-tall icon has room. Same "give a `.natural`-scaled
/// icon room to read as a picture" idea `writeGrid`'s `max_icon_h` gives
/// its icons, as a real fixed-height table row.
const large_table_row_height_fallback = 3;

/// Rows a `-l -L` body row block spans: enough for a `large_icon_px`-tall
/// icon at this cell height. **Always odd** (rounded up: 2 -> 3, 4 -> 5,
/// ...), so `core.Table.writeBodyRow`'s `top_row + row_height / 2` anchor
/// row is the block's true centre -- with an even height the anchor lands
/// half a row low, and the icon (`v_align: .center` on that cell) and the
/// text both sit a row lower than the alternating-row-background stripe.
/// Floored at 3 (the old fixed value, room for a blank line under the
/// text), capped at 7.
fn largeTableRowHeight(large_icon_px: u32, cell_h: usize) usize {
    const rows_for_icon = (@as(usize, large_icon_px) + cell_h - 1) / cell_h;
    return std.math.clamp(rows_for_icon | 1, 3, 7);
}

/// Clamp for the User / Group name columns' widths: each is sized to the
/// widest name the listing actually holds, but never so narrow its
/// header is squeezed nor so wide one long name from an unusual id
/// stretches every row (`writeCellRun` clips past this with `…`).
const id_name_col_min = 5;
const id_name_col_max = 16;

/// The `-l` listing: a real server-side table (`Client.createTable`/
/// `tableSetRows`) instead of `writeGrid`'s per-row `write_text`/`draw_icon`
/// layout. Columns follow exa's order, with lsd-style coloring (VSCode
/// Dark+ palette) worked around the table's "one fg per cell" limit by
/// splitting the mode into four cells:
///
/// - **type / usr / grp / oth** -- the permission string as four
///   separately-colored cells: the 1-wide type char (`permTypeColor`,
///   hued like the entry's name) then three 3-wide `rwx` triads, each
///   colored as a unit by access level (`permTriadColor`: green/gold/red/
///   dim). The individual r/w/x bits within a triad still share a color.
/// - **Size** -- typed numerically via `sort_key`, so a future
///   sort-by-size orders by byte count, not lexically on `"1.2 KB"`;
///   colored by magnitude (see `sizeColor`), right-aligned.
/// - **User** / **Group** -- separate name columns (`userName`/
///   `groupName`), each sized to the widest name this listing holds
///   (clamped `id_name_col_min`..`id_name_col_max`). User is drawn in a
///   brighter pale yellow (`owner_color`), Group a dimmer wash
///   (`group_color`) -- lsd leans on bold there, which a cell can't do.
/// - **Time** -- `formatTimestamp` (`YYYY-MM-DD HH:MM`) in a muted steel
///   blue (`time_color`), `sort_key` the raw mtime so a future
///   sort-by-time is chronological.
/// - **Name** -- icon plus colored filename in one cell (per `TableCell`'s
///   doc comment -- no separate icon column). Last, and **stretched**:
///   its width is whatever's left after the fixed columns so the table's
///   total width fills the layer (`client.getSize().cols`), clamped up to
///   `min_name_width` (+ the large-mode icon reserve) when the layer is
///   too narrow to spare it -- the table then clips the longest names
///   with `…`, same as a terminal `ls` in a cramped window.
///
/// Every cell in an entry's row shares one metadata tag, the same
/// `entryMetadataJson` blob `writeGrid`'s tags carry.
///
/// `large` (`-L`, see `main`) sets the table's `row_height` to
/// `largeTableRowHeight(cfg.large_icon_px, cell_h)` and passes
/// `style.max_icon_px = cfg.large_icon_px`: `core.Table.render` then draws
/// each row's icon `.natural`-scaled and centered across that whole row
/// block, capped to `large_icon_px`, instead of `.fit`-scaled into one
/// cell -- the same size `writeGrid`'s large mode gives its icons. The
/// stretched Name column gets a `min_name_width + icon_reserve` floor so
/// that icon has room even in the narrow-layer clip case, `icon_reserve`
/// being `large_icon_px` in cells plus a gap.
///
/// Unlike the client-composited prototype's streaming `row`/`cell`/
/// `endRow` calls (each sent over the wire immediately), every row here
/// is built into one in-memory matrix and sent in a single
/// `tableSetRows` call. The table itself is real server state rather
/// than client-composited cells because it stays visible, and re-sortable, after this process exits,
/// which a series of one-shot draw calls could never do. `scratch`
/// tracks every heap-allocated display string built along the way
/// (unlike the old streaming API, a batched `tableSetRows` call means
/// those strings have to outlive the whole loop, not just one iteration)
/// and is freed right after that call returns -- `tableSetRows` itself
/// copies everything it needs into the outgoing JSON before returning.
///
/// Anchored explicitly at the layer's current cursor (`client.getCursor(.{})`,
/// read once up front and passed as `create_table`'s `row`/`col`) rather
/// than relying on that call's own cursor-implicit defaulting (omitted
/// `row`/`col` -- see dispatch.zig's `resolveAnchor`) -- functionally the
/// same anchor either way, but explicit here to match `writeGrid`'s own
/// style (which always reads the cursor back itself rather than leaning
/// on server-side defaults) and to make it visually obvious at the call
/// site that this table starts wherever glyphwire-shell's prompt left
/// off, not at the layer's origin.
///
/// Leaves the cursor a row below whatever the table actually painted
/// (`tableGetState`'s `painted` extent, not a size this client computed
/// itself -- see that field's doc comment on why: recomputing the same
/// layout math `Table.render` already did would drift the moment that
/// layout changes), so glyphwire-shell's next prompt doesn't land on the
/// table's own last row and overwrite it -- the same "leave the cursor
/// after the last thing drawn" contract `writeGrid` honors. When the
/// table was taller than the window its `painted` footprint fills the
/// whole viewport (it scrolled the layer as it drew, terminal-style), so
/// there's no spare on-screen row: the cursor lands on the last line and
/// one newline is emitted to scroll a blank gap in before the prompt.
fn writeLongTable(client: *glyphwire.Client, entries: []const FileEntry, git: []const GitState, large: bool, raw_bytes: bool, cfg: lsconfig.LsConfig, list_args: []const []const u8) !void {
    const alloc = client.alloc;
    const cur = try client.getCursor(.{});

    // coreutils prints a `total` line above a `-l` listing (there, a
    // count of 512-byte disk blocks). No cross-platform block count is
    // available here -- `std.Io.File.Stat` only gives byte size -- so
    // this sums the entries' byte sizes instead and formats them the
    // same way the Size column does (`--bytes` included). Written at the
    // prompt's cursor; the table starts one row below it.
    var total_bytes: u64 = 0;
    for (entries) |e| total_bytes +|= e.size;
    var total_num_buf: [24]u8 = undefined;
    var total_line_buf: [40]u8 = undefined;
    const total_line = std.fmt.bufPrint(&total_line_buf, "total {s}", .{
        std.mem.trim(u8, lsfmt.formatSize(&total_num_buf, total_bytes, raw_bytes), " "),
    }) catch "total ?";
    try client.setCursor(cur.row, cur.col, .{});
    try client.writeText(total_line, .{ .fg = header_color });
    const table_row = cur.row + 1;

    // Every heap-allocated display string built below (name, size, owner,
    // time) goes in here -- a batched `tableSetRows` needs them all to
    // outlive the build loop, and they're freed once it returns (it
    // copies what it needs into the outgoing JSON first).
    var scratch: std.ArrayList([]u8) = .empty;
    defer {
        for (scratch.items) |s| alloc.free(s);
        scratch.deinit(alloc);
    }
    // The two-span Name cells of entries with a git mark, same lifetime.
    var span_scratch: std.ArrayList([]glyphwire.Client.TableSpanInput) = .empty;
    defer {
        for (span_scratch.items) |s| alloc.free(s);
        span_scratch.deinit(alloc);
    }

    // Resolve owner / group *names* for every entry up front: the User
    // and Group columns are each sized to the widest name this listing
    // holds (clamped), and the strings are reused when the rows are built.
    const user_texts = try alloc.alloc([]u8, entries.len);
    const group_texts = try alloc.alloc([]u8, entries.len);
    defer alloc.free(user_texts);
    defer alloc.free(group_texts);
    var max_user_disp: usize = 0;
    var max_group_disp: usize = 0;
    {
        var num_buf: [16]u8 = undefined;
        for (entries, 0..) |entry, i| {
            // A deleted entry has no owner to show (its 0 ids would say root).
            const u = try alloc.dupe(u8, if (entry.deleted) "" else userName(entry.uid, &num_buf));
            const g = try alloc.dupe(u8, if (entry.deleted) "" else groupName(entry.gid, &num_buf));
            user_texts[i] = u;
            group_texts[i] = g;
            try scratch.append(alloc, u);
            try scratch.append(alloc, g);
            max_user_disp = @max(max_user_disp, gridlayout.displayWidth(u));
            max_group_disp = @max(max_group_disp, gridlayout.displayWidth(g));
        }
    }

    // The permission string is drawn as four cells so each can be colored
    // apart: a 1-wide type char then three 3-wide `rwx` triads. The table
    // forces a 1-col gap between cells, so this renders as
    // `d rwx r-x r-x` -- 13 cells, a touch wider than the old single
    // 10-char column but readably grouped.
    const type_width: usize = 1;
    const triad_width: usize = 3;
    // Raw byte counts run to 10+ digits; the human form never past ~8.
    const size_width: usize = if (raw_bytes) 14 else 8;
    const user_width = std.math.clamp(max_user_disp, id_name_col_min, id_name_col_max);
    const group_width = std.math.clamp(max_group_disp, id_name_col_min, id_name_col_max);
    // "YYYY-MM-DD HH:MM" is 16 chars; +1 for a gap before Name.
    const time_width: usize = 17;

    // The stretched Name column reserves leading columns in its cell for a
    // `.natural`-scaled row icon. The icon renders at `large_icon_px` /
    // `small_icon_px` (from `ls.conf.lua`, passed to the table as
    // `style.max_icon_px`), so the reserve is that many cells wide plus a
    // gap. `row_height` follows `large_icon_px` in large mode
    // (`largeTableRowHeight`), stays 1 otherwise. Without cell metrics the
    // server keeps a one-cell `.fit` and `icon_reserve` stays 1 to match.
    const icon_px: u32 = if (large) cfg.large_icon_px else cfg.small_icon_px;
    var icon_reserve: usize = 1;
    var row_height: usize = if (large) large_table_row_height_fallback else 1;
    if (client.getCellMetrics() catch null) |metrics| {
        if (large) row_height = largeTableRowHeight(cfg.large_icon_px, metrics.h);
        // Cap the reserve estimate at what actually fits the row block so
        // a big `large_icon_px` doesn't reserve half the line.
        const render_px = @min(@as(usize, icon_px), row_height * metrics.h);
        icon_reserve = (render_px + metrics.w - 1) / metrics.w + 1;
    } else if (large) {
        // Large mode needs metrics for the natural-icon path; without them
        // the request below will surface the error like it used to.
        _ = try client.getCellMetrics();
    }
    const name_floor = icon_reserve + min_name_width;

    // Stretch the last (Name) column so the table's total width fills the
    // layer. `core.Table.render` with `borders = false` lays a table out
    // as `sum(widths) + (n - 1)` cells wide from `cur.col`, so Name takes
    // whatever's left once the eight fixed columns and their eight
    // inter-column separators are subtracted from that span.
    const layer = try client.getSize();
    const span = if (layer.cols > cur.col) layer.cols - cur.col else 0;
    const fixed = type_width + triad_width * 3 + size_width + user_width + group_width + time_width + 8;
    const name_width = if (span > fixed + name_floor) span - fixed else name_floor;

    const table = try client.createTable(null, table_row, cur.col, &.{
        .{ .name = "", .width = type_width },
        .{ .name = "usr", .width = triad_width },
        .{ .name = "grp", .width = triad_width },
        .{ .name = "oth", .width = triad_width },
        .{ .name = "Size", .width = size_width, .kind = .number, .h_align = .end, .sortable = true },
        .{ .name = "User", .width = user_width, .sortable = true },
        .{ .name = "Group", .width = group_width, .sortable = true },
        .{ .name = "Time", .width = time_width, .kind = .number, .sortable = true },
        // `focus`: every cell in a row shares one metadata id, so without
        // it Ctrl+PgUp would stop on the permissions column at the far
        // left. The filename is what you actually want the cursor on.
        .{ .name = "Name", .width = name_width, .sortable = true, .case_insensitive = true, .focus = true, .overflow = names.tableOverflow() },
    }, .{
        .borders = false,
        .alt_row_bg = role(.table_alt_row_bg),
        .row_height = row_height,
        .max_icon_px = icon_px,
    });

    const rows = try alloc.alloc([]glyphwire.Client.TableCellInput, entries.len);
    defer {
        for (rows) |r| alloc.free(r);
        alloc.free(rows);
    }

    // Create every entry's metadata tag in one batch request rather than
    // one round trip per entry. Unlike
    // `writeGrid`, the drawing here is already a single `tableSetRows`
    // call, so only the `create_metadata` fan-out needed collapsing.
    const metas = try alloc.alloc(glyphwire.MetadataHandle, entries.len);
    defer alloc.free(metas);
    {
        var meta_batch = client.batch();
        defer meta_batch.deinit();
        const slots = try alloc.alloc(glyphwire.Client.Batch.Slot, entries.len);
        defer alloc.free(slots);
        for (entries, 0..) |entry, i| {
            const json = try entryMetadataJson(alloc, entry, list_args);
            defer alloc.free(json);
            slots[i] = try createEntryMetadata(alloc, &meta_batch, entry, json);
        }
        var results = try meta_batch.send();
        defer results.deinit();
        for (0..entries.len) |i| metas[i] = try results.metadataHandle(slots[i]);
    }

    for (entries, 0..) |entry, i| {
        const metadata_id = metas[i];

        const name_text: []u8 = switch (entry.kind) {
            .directory => try std.fmt.allocPrint(alloc, "{s}/", .{entry.name}),
            .sym_link => if (entry.link_target) |tgt|
                try std.fmt.allocPrint(alloc, "{s} -> {s}", .{ entry.name, tgt })
            else
                try alloc.dupe(u8, entry.name),
            else => try alloc.dupe(u8, entry.name),
        };
        try scratch.append(alloc, name_text);
        const git_state = gitStateAt(git, i);
        const name_fg = nameColor(entry.kind, git_state);

        // A deleted entry has nothing on disk to describe: its detail
        // cells stay blank, only the name is drawn (struck through).
        const gone = entry.deleted;

        var size_buf: [24]u8 = undefined;
        const size_text = try alloc.dupe(u8, if (gone) "" else lsfmt.formatSize(&size_buf, entry.size, raw_bytes));
        try scratch.append(alloc, size_text);

        // The permission string split into its four separately-colored
        // cells: type char, then the user / group / other `rwx` triads.
        var triad_bufs: [3][3]u8 = undefined;
        const type_text = try alloc.dupe(u8, if (gone) "" else &[_]u8{lsfmt.permTypeChar(entry.mode)});
        const usr_triad = try alloc.dupe(u8, if (gone) "" else lsfmt.formatPermTriad(&triad_bufs[0], entry.mode, .user));
        const grp_triad = try alloc.dupe(u8, if (gone) "" else lsfmt.formatPermTriad(&triad_bufs[1], entry.mode, .group));
        const oth_triad = try alloc.dupe(u8, if (gone) "" else lsfmt.formatPermTriad(&triad_bufs[2], entry.mode, .other));
        try scratch.append(alloc, type_text);
        try scratch.append(alloc, usr_triad);
        try scratch.append(alloc, grp_triad);
        try scratch.append(alloc, oth_triad);

        var time_buf: [20]u8 = undefined;
        const time_text = try alloc.dupe(u8, if (gone) "" else lsfmt.formatTimestamp(&time_buf, entry.mtime_sec));
        try scratch.append(alloc, time_text);

        // exa's column order: type + rwx triads, Size, User, Group, Time,
        // then icon + Name. `user_texts[i]`/`group_texts[i]` are already
        // in `scratch` from the pre-pass.
        const row = try alloc.alloc(glyphwire.Client.TableCellInput, 9);
        row[0] = .{ .display = type_text, .fg = permTypeColor(entry.kind), .metadata_id = metadata_id };
        row[1] = .{ .display = usr_triad, .fg = permTriadColor(usr_triad), .metadata_id = metadata_id };
        row[2] = .{ .display = grp_triad, .fg = permTriadColor(grp_triad), .metadata_id = metadata_id };
        row[3] = .{ .display = oth_triad, .fg = permTriadColor(oth_triad), .metadata_id = metadata_id };
        row[4] = .{ .display = size_text, .sort_key = .{ .number = @floatFromInt(entry.size) }, .fg = sizeColor(entry.size), .metadata_id = metadata_id };
        row[5] = .{ .display = user_texts[i], .fg = owner_color, .metadata_id = metadata_id };
        row[6] = .{ .display = group_texts[i], .fg = group_color, .metadata_id = metadata_id };
        row[7] = .{ .display = time_text, .sort_key = .{ .number = @floatFromInt(entry.mtime_sec) }, .fg = time_color, .metadata_id = metadata_id };
        // Sort on the bare name, not `name_text` (which for a symlink is
        // `"name -> target"`), so the table's Name sort matches
        // `sortEntries` and a plain `ls` exactly.
        row[8] = .{ .display = name_text, .sort_key = .{ .text = entry.name }, .icon = iconForEntry(entry), .fg = name_fg, .metadata_id = metadata_id };
        if (git_state.mark()) |mark| {
            // The git mark follows the name inside the same cell, as a
            // second span in its own colour: same place the grid puts it,
            // and no extra column to size. A deleted name is struck.
            const mark_text = try std.fmt.allocPrint(alloc, " {s}", .{mark});
            try scratch.append(alloc, mark_text);
            const spans = try alloc.alloc(glyphwire.Client.TableSpanInput, 2);
            try span_scratch.append(alloc, spans);
            spans[0] = .{ .text = name_text, .strikethrough = gone };
            spans[1] = .{ .text = mark_text, .fg = gitMarkColor(git_state) };
            row[8].display = "";
            row[8].spans = spans;
        }
        rows[i] = row;
    }

    try client.tableSetRows(table, rows);

    // No default sort: the listing opens in `sortEntries` (name) order
    // and no header shows an arrow until the user clicks one. A header
    // click in glyphwire-host then cycles that column asc -> desc -> back
    // to this order. The Name column carries a `sort_key` of the bare
    // filename (set on the row cells above) so a click-sort on it matches
    // `sortEntries` exactly; the fixed permission columns aren't
    // `sortable`.

    const state = try client.tableGetState(table);
    // `painted.row + painted.rows` is the row just past the table's whole
    // footprint. In `large` mode each body row block is `row_height` cells
    // tall with its text on the *middle* line (`core.Table.writeBodyRow`'s
    // `top_row + row_height / 2`), so the last block carries
    // `row_height - 1 - row_height/2` blank lines below its text -- landing
    // the next shell prompt there leaves a visible gap under the listing
    // (worse the taller the row). Pull the cursor up by exactly those
    // trailing blanks so the prompt sits one line under the last entry's
    // text, same as the non-large listing.
    const trailing_blank: usize = if (large) row_height - 1 - row_height / 2 else 0;
    const past_table = state.painted.row + state.painted.rows;
    const layer_bottom = layer.rows -| 1;
    if (past_table <= layer_bottom) {
        // The whole table fits with at least one row to spare below it:
        // park the cursor on that row so glyphwire-shell's `+1` leaves one
        // blank line between the listing and the next prompt.
        try client.setCursor(past_table - trailing_blank, 0, .{});
    } else {
        // The table was taller than the window, so `Table.render` scrolled
        // the layer as it drew (terminal-style) and its footprint now fills
        // the viewport -- there's no on-screen row left for the gap. Land
        // on the last row and emit one newline: that scrolls a blank line
        // in, and the shell's own `+1` then puts the prompt below it, the
        // same one-line gap the fits-in-window case leaves.
        try client.setCursor(layer_bottom, 0, .{});
        try client.writeText("\n", .{});
    }
}

/// `gw-ls --tree | head` stops reading early; that isn't a failure.
fn ignoreClosedPipe(result: anyerror!void) !void {
    result catch |err| if (err != error.WriteFailed) return err;
}

/// The no-session fallback: the same content a non-glyphwire `ls` would
/// print to stdout, one entry per line. Mirrors the glyphwire path's
/// block layout -- a blank line between blocks, an `<operand>:` header
/// before a block that has one, and a `total <size>` line before each
/// `-l` block (see `writeLongTable` on why it's a summed byte size, not
/// 512-byte blocks).
fn writePlain(io: std.Io, listings: []const Listing, long_list: bool, raw_bytes: bool) !void {
    var buf: [4096]u8 = undefined;
    var w = std.Io.File.stdout().writer(io, &buf);
    for (listings, 0..) |listing, li| {
        if (li > 0) try w.interface.print("\n", .{});
        if (listing.header) |h| try w.interface.print("{s}\n", .{h});
        if (long_list) {
            var total_bytes: u64 = 0;
            for (listing.entries) |e| total_bytes +|= e.size;
            var total_buf: [24]u8 = undefined;
            try w.interface.print("total {s}\n", .{std.mem.trim(u8, lsfmt.formatSize(&total_buf, total_bytes, raw_bytes), " ")});
        }
        for (listing.entries, 0..) |entry, ei| {
            // Same exa-style column order the glyphwire `-l` table uses:
            // perms, size, owner:group, time, then the name.
            if (long_list and entry.deleted) {
                // Nothing on disk to describe; the name and its ✗ say it.
            } else if (long_list) {
                var perm_buf: [10]u8 = undefined;
                var size_buf: [24]u8 = undefined;
                var owner_buf: [160]u8 = undefined;
                var time_buf: [20]u8 = undefined;
                try w.interface.print("{s}  {s}  {s}  {s}  ", .{
                    lsfmt.formatPermBits(&perm_buf, entry.mode),
                    lsfmt.formatSize(&size_buf, entry.size, raw_bytes),
                    ownerGroupText(&owner_buf, entry.uid, entry.gid),
                    lsfmt.formatTimestamp(&time_buf, entry.mtime_sec),
                });
            }
            switch (entry.kind) {
                .directory => try w.interface.print("{s}/", .{entry.name}),
                .sym_link => if (entry.link_target) |tgt|
                    try w.interface.print("{s} -> {s}", .{ entry.name, tgt })
                else
                    try w.interface.print("{s}", .{entry.name}),
                else => try w.interface.print("{s}", .{entry.name}),
            }
            // The mark, uncoloured; ignored entries can't dim in plain
            // text, so they go unmarked.
            if (gitStateAt(listing.git, ei).mark()) |mark| try w.interface.print(" {s}", .{mark});
            try w.interface.print("\n", .{});
        }
    }
    try w.interface.flush();
}

// ── --tree ────────────────────────────────────────────────────────────────

/// The most entries a tree in a window shows. Each is a row and a metadata
/// tag the session keeps for as long as the tree is in the scrollback, so
/// `gw-ls --tree /` has to end somewhere. Plain output has no limit.
const max_tree_rows = 20_000;

/// How `runTree` shows what it found.
const TreeStyle = struct {
    /// How long to wait for git, or null for no git status.
    git_timeout_ms: ?u32,
    raw_bytes: bool,
    list_args: []const []const u8,
    /// `ls.conf.lua`'s own setting.
    name_ellipsis: ?names.Ellipsis,
};

/// `--tree`: builds the tree (`ls/tree.zig`) and draws it, as an outline
/// in a window or as lines on stdout.
fn runTree(init: std.process.Init, operands: []const []const u8, problems: *Problems, options: tree.Options, style: TreeStyle) !void {
    const alloc = init.gpa;
    const io = init.io;
    var arena_state: std.heap.ArenaAllocator = .init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var kept: std.ArrayList(tree.Operand) = .empty;
    for (operands) |path| {
        const is_dir = isDirOperand(io, path);
        if (!is_dir) {
            const entry = try statOperand(io, alloc, path, false, problems) orelse continue;
            lsentries.freeEntry(alloc, entry);
        }
        try kept.append(arena, .{ .path = path, .is_dir = is_dir });
    }

    var git: pathgit.PathGit = .init(io, alloc, arena);
    defer git.deinit();
    // Added even with git status off: what's ignored is then read from the
    // `.gitignore` files of the same repositories.
    for (kept.items) |op| try git.add(op.path, op.is_dir);
    if (style.git_timeout_ms) |timeout_ms| {
        const deadline = std.Io.Timestamp.now(io, .awake).toMilliseconds() + timeout_ms;
        try git.start();
        git.finish(deadline);
    }
    var opts = options;
    opts.git = &git;

    // Connected before the walk, so the row limit is only for a window.
    var client = glyphwire.Client.connectFromEnv(io, alloc, init.environ_map) catch {
        const built = try tree.build(io, arena, kept.items, opts);
        try treeProblems(alloc, built, problems);
        problems.printToStderr(io);
        try ignoreClosedPipe(writePlainTree(io, arena, built, options.stat, style.raw_bytes));
        printNote(try hiddenNote(arena, .{ .files = built.hidden_files, .dirs = built.hidden_dirs }));
        return;
    };
    defer client.deinit();
    names.load(&client, style.name_ellipsis);
    opts.max_entries = max_tree_rows;
    const built = try tree.build(io, arena, kept.items, opts);
    try treeProblems(alloc, built, problems);
    try problems.draw(&client);
    try writeTree(&client, arena, built, options.stat, style);
    if (try hiddenNote(arena, .{ .files = built.hidden_files, .dirs = built.hidden_dirs })) |note| try drawNote(&client, note);
}

/// Draws `hiddenNote`'s line at the cursor, below the listing.
fn drawNote(client: *glyphwire.Client, note: []const u8) !void {
    try client.writeText(note, .{ .fg = detail_color });
    try client.writeText("\n", .{});
}

/// The same without a window: on stderr, so `| wc -l` and the like only
/// get the listing.
fn printNote(note: ?[]const u8) void {
    if (note) |text| std.debug.print("{s}\n", .{text});
}

/// The closing line saying how much git ignores was left out, or null for
/// nothing.
fn hiddenNote(arena: std.mem.Allocator, hidden: Hidden) !?[]const u8 {
    const files = hidden.files;
    const dirs = hidden.dirs;
    if (files + dirs == 0) return null;
    const file_text = try std.fmt.allocPrint(arena, "{d} ignored {s}", .{ files, if (files == 1) "file" else "files" });
    const dir_text = try std.fmt.allocPrint(arena, "{d} ignored {s}", .{ dirs, if (dirs == 1) "directory" else "directories" });
    const what = if (dirs == 0)
        file_text
    else if (files == 0)
        dir_text
    else
        try std.fmt.allocPrint(arena, "{s} and {s}", .{ file_text, dir_text });
    return try std.fmt.allocPrint(arena, "{s} not shown (-g shows them)", .{what});
}

/// Notes the directory operands that couldn't be read. One further down
/// only says so on its own row.
fn treeProblems(alloc: std.mem.Allocator, built: tree.Tree, problems: *Problems) !void {
    for (built.roots) |root| try nodeProblems(alloc, root, problems);
}

fn nodeProblems(alloc: std.mem.Allocator, node: *const tree.Node, problems: *Problems) !void {
    if (node.listed) if (node.problem) |err| {
        try problems.add(alloc, "gw-ls: cannot open {s}: {s}", .{ node.path, describeError(err) });
    };
    for (node.children.values()) |child| try nodeProblems(alloc, child, problems);
}

/// Draws the tree as a server-side outline: the ▾ beside a directory still
/// folds it after gw-ls has exited, and a row's icon and name carry the same
/// metadata as a grid entry (open action, path copy, drag). Rows are one
/// cell tall, so `-L` and `-S` make no difference here. Leaves the cursor
/// on the row below.
fn writeTree(client: *glyphwire.Client, arena: std.mem.Allocator, built: tree.Tree, long_list: bool, style: TreeStyle) !void {
    if (built.roots.len == 0) return;
    var rows: std.ArrayList(TreeRow) = .empty;
    for (built.roots) |root| try flattenTree(arena, &rows, root, 0);

    const layer = try client.getSize();
    const indent = 2;
    // Tagged in batches: a round trip each would take seconds.
    const batch_size = 1000;
    const nodes = try arena.alloc(glyphwire.Client.OutlineNodeInput, rows.items.len);
    var start: usize = 0;
    while (start < rows.items.len) : (start += batch_size) {
        const chunk = rows.items[start..@min(start + batch_size, rows.items.len)];
        var slots: [batch_size]glyphwire.Client.Batch.Slot = undefined;
        var batch = client.batch();
        defer batch.deinit();
        for (chunk, 0..) |row, i| {
            const json = try entryMetadataJson(arena, row.node.entry, style.list_args);
            slots[i] = try createEntryMetadata(arena, &batch, row.node.entry, json);
        }
        var results = try batch.send();
        defer results.deinit();
        for (chunk, 0..) |row, i| {
            // What the outline puts before the text: the indent, the ▾ and
            // the icon with a space after it.
            const row_cols = layer.cols -| (@as(usize, row.depth) * indent + glyphwire.outline_marker_cols + 2);
            const metadata_id = try results.metadataHandle(slots[i]);
            const runs = try treeRuns(arena, row.node, long_list, style.raw_bytes, row_cols);
            // The first run is the name. With the icon, that is all of
            // the row a click or a selection picks the entry by.
            runs[0].metadata_id = metadata_id;
            nodes[start + i] = .{
                .depth = row.depth,
                .runs = runs,
                .icon = iconForEntry(row.node.entry),
                .metadata_id = metadata_id,
                .collapsible = row.node.children.count() > 0,
            };
        }
    }

    const cursor = try client.getCursor(.{});
    const outline = try client.createOutline(null, cursor.row, 0, layer.cols, .{ .indent = indent, .tag_row = false });
    try client.outlineSetNodes(outline, nodes);

    const state = try client.outlineGetState(outline);
    defer state.deinit(client.alloc);
    const past = state.painted.row + state.painted.rows;
    const bottom = layer.rows -| 1;
    if (past <= bottom) {
        try client.setCursor(past, 0, .{});
    } else {
        // Taller than the window: scroll one blank row in, as
        // `writeLongTable` does.
        try client.setCursor(bottom, 0, .{});
        try client.writeText("\n", .{});
    }
    if (built.truncated) {
        try client.writeText(std.fmt.comptimePrint("gw-ls: stopped at {d} entries; --depth N shows fewer levels\n", .{max_tree_rows}), .{ .fg = role(.message) });
    }
}

const TreeRow = struct { depth: u8, node: *const tree.Node };

fn flattenTree(arena: std.mem.Allocator, rows: *std.ArrayList(TreeRow), node: *const tree.Node, depth: u8) !void {
    try rows.append(arena, .{ .depth = depth, .node = node });
    for (node.children.values()) |child| try flattenTree(arena, rows, child, depth +| 1);
}

/// One row's text: name, git mark, then dimmed what `-l` adds. The name is
/// cut so all of it fits in `cols`, if given.
fn treeRuns(arena: std.mem.Allocator, node: *const tree.Node, long_list: bool, raw_bytes: bool, cols: ?usize) ![]glyphwire.Client.OutlineRunInput {
    var runs: std.ArrayList(glyphwire.Client.OutlineRunInput) = .empty;
    try runs.append(arena, .{ .text = try treeName(arena, node), .fg = nameColor(node.entry.kind, node.git) });
    if (node.git.mark()) |mark| {
        try runs.append(arena, .{ .text = try std.fmt.allocPrint(arena, " {s}", .{mark}), .fg = gitMarkColor(node.git) });
    }
    if (long_list) {
        const details = try treeDetails(arena, node.entry, raw_bytes);
        if (details.len > 0) try runs.append(arena, .{ .text = details, .fg = detail_color });
    }
    if (node.problem) |err| {
        try runs.append(arena, .{ .text = try std.fmt.allocPrint(arena, "  ({s})", .{describeError(err)}), .fg = error_color });
    }
    if (cols) |limit| {
        var rest: usize = 0;
        for (runs.items[1..]) |run| rest += gridlayout.displayWidth(run.text);
        const name = &runs.items[0].text;
        const buf = try arena.alloc(u8, name.len + 3);
        // In a very narrow window it's the details that go off the edge.
        name.* = names.fit(buf, name.*, @max(limit -| rest, min_name_width));
    }
    return runs.items;
}

fn treeName(arena: std.mem.Allocator, node: *const tree.Node) ![]const u8 {
    if (node.entry.link_target) |target| return std.fmt.allocPrint(arena, "{s} -> {s}", .{ node.label, target });
    if (!node.isDir() or std.mem.endsWith(u8, node.label, "/")) return node.label;
    return std.fmt.allocPrint(arena, "{s}/", .{node.label});
}

/// What `-l` puts after a name: size and modified time. A directory's own
/// size says nothing about what's in it, so it only gets the time.
fn treeDetails(arena: std.mem.Allocator, entry: FileEntry, raw_bytes: bool) ![]const u8 {
    var time_buf: [20]u8 = undefined;
    const time = lsfmt.formatTimestamp(&time_buf, entry.mtime_sec);
    if (entry.kind == .directory) return std.fmt.allocPrint(arena, "  {s}", .{time});
    var size_buf: [24]u8 = undefined;
    const size = std.mem.trim(u8, lsfmt.formatSize(&size_buf, entry.size, raw_bytes), " ");
    return std.fmt.allocPrint(arena, "  {s}  {s}", .{ size, time });
}

/// The tree without a window: `tree`'s box-drawing lines on stdout.
fn writePlainTree(io: std.Io, arena: std.mem.Allocator, built: tree.Tree, long_list: bool, raw_bytes: bool) !void {
    var buf: [4096]u8 = undefined;
    var w = std.Io.File.stdout().writer(io, &buf);
    var prefix: std.ArrayList(u8) = .empty;
    for (built.roots) |root| {
        try writePlainNode(&w.interface, arena, root, long_list, raw_bytes);
        try writePlainChildren(&w.interface, arena, root, &prefix, long_list, raw_bytes);
    }
    try w.interface.flush();
}

fn writePlainNode(w: *std.Io.Writer, arena: std.mem.Allocator, node: *const tree.Node, long_list: bool, raw_bytes: bool) !void {
    for (try treeRuns(arena, node, long_list, raw_bytes, null)) |run| try w.writeAll(run.text);
    try w.writeByte('\n');
}

fn writePlainChildren(w: *std.Io.Writer, arena: std.mem.Allocator, node: *const tree.Node, prefix: *std.ArrayList(u8), long_list: bool, raw_bytes: bool) !void {
    const children = node.children.values();
    for (children, 1..) |child, n| {
        const last = n == children.len;
        try w.writeAll(prefix.items);
        try w.writeAll(if (last) "└── " else "├── ");
        try writePlainNode(w, arena, child, long_list, raw_bytes);
        const len = prefix.items.len;
        try prefix.appendSlice(arena, if (last) "    " else "│   ");
        defer prefix.shrinkRetainingCapacity(len);
        try writePlainChildren(w, arena, child, prefix, long_list, raw_bytes);
    }
}
