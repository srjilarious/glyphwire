// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: MPL-2.0

//! Files on the OS clipboard: how glyphwire-host writes a file copy so
//! desktop file managers can paste it, and reads theirs back.
//!
//! There is no one format, so a copy is offered in three at once:
//!
//!   * `text/uri-list` (RFC 2483): one `file://` URI per line, CRLF
//!     separated. What every toolkit reads.
//!   * `x-special/gnome-copied-files`: `copy` or `cut`, then the URIs one
//!     per line. Nautilus and the GTK file managers read the verb here.
//!   * `application/x-kde-cutselection`: `1` for a cut. Dolphin's verb;
//!     offered only for a cut, as Dolphin does.
//!
//! Reading takes the list from `text/uri-list` and the verb from either
//! of the other two, whichever the copying program offered.

const std = @import("std");

pub const mime_uri_list = "text/uri-list";
pub const mime_gnome = "x-special/gnome-copied-files";
pub const mime_kde_cut = "application/x-kde-cutselection";

/// The MIME types SDL offers plain text under on X11 and Wayland, so a
/// file copy still pastes as text into a terminal or editor. The same
/// list `SDL_SetClipboardText` uses.
pub const text_mimes = [_][:0]const u8{ "text/plain;charset=utf-8", "text/plain", "UTF8_STRING", "TEXT", "STRING" };

/// `path` (absolute) as a `file://` URI: every byte outside RFC 3986's
/// unreserved set and `/` is percent-encoded, so a space or `#` in a
/// name survives the round trip.
pub fn appendFileUri(alloc: std.mem.Allocator, out: *std.ArrayList(u8), path: []const u8) !void {
    try out.appendSlice(alloc, "file://");
    for (path) |c| {
        const keep = std.ascii.isAlphanumeric(c) or switch (c) {
            '-', '.', '_', '~', '/' => true,
            else => false,
        };
        if (keep) {
            try out.append(alloc, c);
        } else {
            var buf: [3]u8 = undefined;
            try out.appendSlice(alloc, std.fmt.bufPrint(&buf, "%{X:0>2}", .{c}) catch unreachable);
        }
    }
}

/// `text/uri-list` for `paths`: one URI per line, each ended by CRLF as
/// RFC 2483 asks. Caller owns the result.
pub fn uriList(alloc: std.mem.Allocator, paths: []const []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    for (paths) |p| {
        try appendFileUri(alloc, &out, p);
        try out.appendSlice(alloc, "\r\n");
    }
    return out.toOwnedSlice(alloc);
}

/// `x-special/gnome-copied-files` for `paths`: the verb, then one URI
/// per line, with no newline after the last (as Nautilus writes it).
/// Caller owns the result.
pub fn gnomeCopiedFiles(alloc: std.mem.Allocator, paths: []const []const u8, cut: bool) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, if (cut) "cut" else "copy");
    for (paths) |p| {
        try out.append(alloc, '\n');
        try appendFileUri(alloc, &out, p);
    }
    return out.toOwnedSlice(alloc);
}

/// The local paths in a `text/uri-list` (or the URI lines of a
/// `gnome-copied-files`), percent-decoded. Comment lines (`#`), blank
/// lines, the verb line and any URI that isn't a local `file://` one
/// (another host, `smb://`, `trash:/`) are skipped: nothing here could
/// copy them. Caller frees with `freePaths`.
pub fn parseUriList(alloc: std.mem.Allocator, data: []const u8) ![][]u8 {
    var out: std.ArrayList([]u8) = .empty;
    errdefer freePathList(alloc, &out);
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        const path = localPath(line) orelse continue;
        const decoded = try percentDecode(alloc, path) orelse continue;
        out.append(alloc, decoded) catch |err| {
            alloc.free(decoded);
            return err;
        };
    }
    return out.toOwnedSlice(alloc);
}

pub fn freePaths(alloc: std.mem.Allocator, paths: [][]u8) void {
    for (paths) |p| alloc.free(p);
    alloc.free(paths);
}

fn freePathList(alloc: std.mem.Allocator, list: *std.ArrayList([]u8)) void {
    for (list.items) |p| alloc.free(p);
    list.deinit(alloc);
}

/// The still-encoded path of a local `file://` URI: `file:///x` or
/// `file://localhost/x`. Null for anything else.
fn localPath(uri: []const u8) ?[]const u8 {
    const scheme = "file://";
    if (!std.ascii.startsWithIgnoreCase(uri, scheme)) return null;
    const rest = uri[scheme.len..];
    if (std.mem.startsWith(u8, rest, "/")) return rest;
    const localhost = "localhost/";
    if (std.ascii.startsWithIgnoreCase(rest, localhost)) return rest[localhost.len - 1 ..];
    return null;
}

/// `%XX` decoded. Null for a malformed escape, or one that decodes to
/// a NUL, which no path can hold.
fn percentDecode(alloc: std.mem.Allocator, s: []const u8) !?[]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] != '%') {
            try out.append(alloc, s[i]);
            continue;
        }
        // Two hex digits must follow.
        if (i + 2 >= s.len) {
            out.deinit(alloc);
            return null;
        }
        const byte = std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16) catch {
            out.deinit(alloc);
            return null;
        };
        if (byte == 0) {
            out.deinit(alloc);
            return null;
        }
        try out.append(alloc, byte);
        i += 2;
    }
    return try out.toOwnedSlice(alloc);
}

/// Whether the copying program marked its files as cut: `cut` as the
/// first line of `gnome-copied-files`, or `1` in Dolphin's
/// `x-kde-cutselection`. Either may be null (not offered).
pub fn isCut(gnome: ?[]const u8, kde: ?[]const u8) bool {
    if (gnome) |g| {
        const first = std.mem.trim(u8, g[0 .. std.mem.indexOfScalar(u8, g, '\n') orelse g.len], " \t\r");
        if (std.mem.eql(u8, first, "cut")) return true;
    }
    if (kde) |k| {
        if (std.mem.eql(u8, std.mem.trim(u8, k, " \t\r\n\x00"), "1")) return true;
    }
    return false;
}
