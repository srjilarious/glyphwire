// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! Deciding what command runs when an `ls` entry is activated -- the
//! policy glyphwire-ls deliberately leaves out of its metadata blob.
//!
//! An entry carries a `kind` ("file" / "directory" / "symlink" / "other",
//! or "deleted" for one git reports deleted, which no default opens)
//! and, for regular files only, a real `mimetype`. `shell.conf.lua`'s
//! `open_actions{}` table (parsed by `shell/config.zig`) maps a lookup
//! key to a command template; those entries are checked ahead of the
//! built-in `default_actions` below. `resolve` tries three key forms, in
//! this order of specificity:
//!
//!   1. the full mimetype     ("image/png")   -- regular files only
//!   2. the mimetype group    ("image/*")     -- regular files only
//!   3. the kind keyword      ("directory")
//!
//! and returns the first `Action` that matches. The three forms are tried
//! most-specific first; within one form a user `open_actions` entry beats
//! a default, and a later user entry beats an earlier one for the same
//! key. So a user rule overrides the default for the *same* key, while a
//! broad user `image/*` still yields to the built-in `image/png` for a
//! PNG (exact beats group). `expand` then fills the chosen template's
//! placeholders:
//!
//!   {sel}         exactly one shell-quoted path (errors on 0 or >1)
//!   {selections}  one or more shell-quoted paths, space-joined
//!   {line}        the first entry's line number (`gw-grep` hits carry
//!                 one), or 1 when it has none
//!
//! A template with no placeholder is returned unchanged -- the command
//! just ignores the selection.

const std = @import("std");
const wordsplit = @import("applib").wordsplit;

/// The metadata a single activated entry contributes -- the fields
/// glyphwire-ls's `entryMetadataJson` writes. `mimetype` is null for
/// anything that isn't a regular file. `line` is only set by producers
/// that point *into* a file (`gw-grep`); it fills `{line}`.
pub const Entry = struct {
    kind: []const u8,
    path: []const u8,
    mimetype: ?[]const u8 = null,
    line: ?u64 = null,
};

/// One `open_actions` mapping. `commands` is a list so a later feature --
/// a context menu offering several actions for one type -- is not
/// designed out; today `resolve`'s caller runs `commands[0]`.
pub const Action = struct {
    key: []const u8,
    commands: []const []const u8,
};

/// Shipped defaults, overridable per key by a `shell.conf.lua` `open_actions`
/// entry. Kept intentionally small: auto-`cd` into a directory, hand
/// an image to gw-view (only the formats it actually decodes --
/// PNG / JPEG / GIF / BMP, not svg or webp), and open text in zoe at the
/// entry's line, so a `gw-grep` hit lands on the match.
pub const default_actions = [_]Action{
    .{ .key = "directory", .commands = &.{"cd {sel}"} },
    .{ .key = "image/png", .commands = &.{"gw-view {selections}"} },
    .{ .key = "image/jpeg", .commands = &.{"gw-view {selections}"} },
    .{ .key = "image/gif", .commands = &.{"gw-view {selections}"} },
    .{ .key = "image/bmp", .commands = &.{"gw-view {selections}"} },
    .{ .key = "text/*", .commands = &.{"zoe --line {line} {sel}"} },
};

fn matchExact(key: []const u8, entry: Entry) bool {
    const mime = entry.mimetype orelse return false;
    return std.mem.eql(u8, key, mime);
}

fn matchGroup(key: []const u8, entry: Entry) bool {
    const mime = entry.mimetype orelse return false;
    if (!std.mem.endsWith(u8, key, "/*")) return false;
    // "image/*" matches "image/png" -- compare including the slash so
    // "image/*" doesn't also match "imagexy/...".
    return std.mem.startsWith(u8, mime, key[0 .. key.len - 1]);
}

fn matchKind(key: []const u8, entry: Entry) bool {
    return std.mem.eql(u8, key, entry.kind);
}

/// Last user entry matching `pred` wins; a user match beats any default.
fn pick(user: []const Action, entry: Entry, pred: *const fn ([]const u8, Entry) bool) ?Action {
    var found: ?Action = null;
    for (user) |a| {
        if (pred(a.key, entry)) found = a;
    }
    if (found) |a| return a;
    for (default_actions) |a| {
        if (pred(a.key, entry)) return a;
    }
    return null;
}

/// The command template(s) for `entry`, or null when nothing -- user
/// table or defaults -- matches (the caller then does nothing, per the
/// "don't guess" policy).
pub fn resolve(user: []const Action, entry: Entry) ?Action {
    return pick(user, entry, matchExact) orelse
        pick(user, entry, matchGroup) orelse
        pick(user, entry, matchKind);
}

pub const ExpandError = error{ NeedsSingle, OutOfMemory };

const sel_token = "{sel}";
const selections_token = "{selections}";
const line_token = "{line}";

/// Fills `{sel}` / `{selections}` in `template` with the shell-quoted
/// `paths`, and `{line}` with `line` (1 when null, so a template written
/// for `gw-grep` hits still works on a plain `gw-ls` entry). `{sel}`
/// requires `paths.len == 1` (else `error.NeedsSingle`); `{selections}`
/// accepts any non-empty count, joined with a single space. Returns an
/// owned string; free it with `alloc`.
pub fn expand(alloc: std.mem.Allocator, template: []const u8, paths: []const []const u8, line: ?u64) ExpandError![]u8 {
    std.debug.assert(paths.len >= 1);

    const wants_single = std.mem.indexOf(u8, template, sel_token) != null;
    if (wants_single and paths.len != 1) return error.NeedsSingle;

    // Quote every path once; both tokens draw from these.
    const quoted = try alloc.alloc([]u8, paths.len);
    var filled: usize = 0;
    defer {
        for (quoted[0..filled]) |q| alloc.free(q);
        alloc.free(quoted);
    }
    for (paths) |p| {
        quoted[filled] = try wordsplit.quoteArg(alloc, p);
        filled += 1;
    }

    const joined = try std.mem.join(alloc, " ", quoted);
    defer alloc.free(joined);

    // `{selections}` first: it contains `{sel}` as a prefix, so replacing
    // `{sel}` earlier would corrupt it.
    const step1 = try replaceOwned(alloc, template, selections_token, joined);
    defer alloc.free(step1);
    const step2 = try replaceOwned(alloc, step1, sel_token, quoted[0]);
    defer alloc.free(step2);

    var line_buf: [20]u8 = undefined;
    const line_text = std.fmt.bufPrint(&line_buf, "{d}", .{line orelse 1}) catch unreachable;
    return try replaceOwned(alloc, step2, line_token, line_text);
}

/// Every non-overlapping occurrence of `needle` in `haystack` replaced by
/// `repl`. Owned result; `needle` must be non-empty.
fn replaceOwned(alloc: std.mem.Allocator, haystack: []const u8, needle: []const u8, repl: []const u8) error{OutOfMemory}![]u8 {
    std.debug.assert(needle.len > 0);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    var i: usize = 0;
    while (i < haystack.len) {
        if (std.mem.startsWith(u8, haystack[i..], needle)) {
            try out.appendSlice(alloc, repl);
            i += needle.len;
        } else {
            try out.append(alloc, haystack[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice(alloc);
}

/// The listing line for a directory picked in gw-ls output that carried
/// `list_args` (the flags its listing was drawn with -- see
/// `ls/listargs.zig`): `gw-ls` and those flags, so the next listing looks
/// like the one clicked in. Owned result.
///
/// Null when any argument isn't a plain flag (a `-`, then letters,
/// digits, `-` and `=`, as in `--depth=3`). Any program can tag cells, and this line runs as
/// typed, so nothing that could be a word of shell syntax gets through;
/// the caller falls back to `on{ chdir = { command } }`.
pub fn carriedListLine(alloc: std.mem.Allocator, args: []const []const u8) !?[]u8 {
    for (args) |a| if (!isPlainFlag(a)) return null;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, "gw-ls");
    for (args) |a| {
        try out.append(alloc, ' ');
        try out.appendSlice(alloc, a);
    }
    return try out.toOwnedSlice(alloc);
}

fn isPlainFlag(arg: []const u8) bool {
    if (arg.len < 2 or arg[0] != '-') return false;
    for (arg[1..]) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '=') return false;
    }
    return true;
}
