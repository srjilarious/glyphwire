// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: MPL-2.0

//! Handing a link or a path to the desktop's opener (`xdg-open`): gwmd's
//! links, `openSystem` in salacommander (Alt+double-click) and in zoe's
//! sidebar (Super+click).
//!
//! The opener runs whatever the desktop has registered for a target, and
//! a target can come from a document someone else wrote. So the policy
//! (`classify`) sits in front of the spawn, the same for every caller:
//!
//!  - `http`, `https` and `mailto` open straight away: a browser or a
//!    mail client, which is what a reader expects a link to do.
//!  - Any other scheme (`vscode:`, `steam:`, a handler some package
//!    installed) is `.ask`: the caller puts the question to the user in
//!    its own way and calls `spawn` only on a yes. A scheme handler can
//!    do whatever its program does with the rest of the URL.
//!  - A target starting with `-` is refused outright. `xdg-open` takes no
//!    `--`, so it would read the target as one of its own options.
//!  - A path (no scheme) is `.open`. Whether a local file is safe to hand
//!    over is a second question, `localNeedsAsk`, which only a caller
//!    following someone else's link needs to put: a `.desktop` file or an
//!    executable is a program the opener may start.
//!
//! The spawn is detached (`setsid -f`): some `xdg-open` backends block
//! until the browser exits, and no caller wants to wait on that.

const std = @import("std");

pub const Verdict = enum {
    /// Open it.
    open,
    /// Ask the user first; open on a yes.
    ask,
    /// Never open it.
    refuse,
};

/// What to do with `target`: see the module doc.
pub fn classify(target: []const u8) Verdict {
    if (target.len == 0 or target[0] == '-') return .refuse;
    const s = scheme(target) orelse return .open;
    const direct = [_][]const u8{ "http", "https", "mailto" };
    for (direct) |d| {
        if (std.ascii.eqlIgnoreCase(s, d)) return .open;
    }
    return .ask;
}

/// `target`'s URL scheme (`https` of `https://...`), or null for a path.
/// RFC 3986: a letter, then letters, digits, `+`, `-` and `.`, then a
/// colon. A slash before the colon makes it a path (`docs/a:b.md`).
pub fn scheme(target: []const u8) ?[]const u8 {
    const colon = std.mem.indexOfScalar(u8, target, ':') orelse return null;
    if (colon == 0 or !std.ascii.isAlphabetic(target[0])) return null;
    for (target[0..colon]) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '+' or c == '-' or c == '.')) return null;
    }
    return target[0..colon];
}

/// Whether a local file reached by someone else's link should be asked
/// about before the opener gets it: a `.desktop` launcher, or a regular
/// file with any execute bit, either of which the opener may run rather
/// than show. A directory is not (it opens a file manager), and a file
/// that can't be stat'ed is left to the opener to fail on.
pub fn localNeedsAsk(io: std.Io, path: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(std.fs.path.extension(path), ".desktop")) return true;
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    if (st.kind != .file) return false;
    return st.permissions.toMode() & 0o111 != 0;
}

/// Starts the opener on `target`, detached, and reaps the `setsid` that
/// forked it. `target` must have passed `classify` (and been asked about
/// on `.ask`); this refuses a leading `-` again rather than trust that.
pub fn spawn(io: std.Io, target: []const u8) !void {
    if (classify(target) == .refuse) return error.RefusedTarget;
    var child = try std.process.spawn(io, .{
        .argv = &.{ "setsid", "-f", "xdg-open", target },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    _ = child.wait(io) catch {};
}
