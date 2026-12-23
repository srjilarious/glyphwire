// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: MPL-2.0

//! Which program opens a file: salacommander's Enter, and zoe's
//! `openAssociated` in the sidebar. The shell has its own answer to this
//! question (`shell/openaction.zig`), keyed by the mimetype `gw-ls`
//! reports; a file pane has no such metadata to hand and several of the
//! types worth opening in-session can't be told apart by mimetype anyway
//! -- a `.cbz` is an `application/zip` like any other -- so the key here
//! is the file's extension:
//!
//!     lowercased, no leading dot:  "md", "cbz", "png"
//!
//! `defaults` covers the glyphwire readers; each program's own
//! `open_actions` table (read by `openactionconf`) overrides any of them
//! per extension, or maps one to `false` to get the desktop opener back.
//! `resolve` returns the command template for a path, or null when
//! nothing matches -- the caller then falls back to `xdg-open`.
//!
//! A template is a plain command, split into words with gw-shell's
//! quoting rules (there is no shell here, so no pipes and no `$`): the
//! word `{sel}` becomes the opened file's absolute path, and a
//! template without one gets the path appended as its last argument.
//!
//! A glyphwire client opens its own context when it connects, so it
//! needs nothing from us but a start (one that only prints inline, like
//! `gw-ls`, is refused our screen and fails: `Panel.openedEnv`). A plain terminal program (vim,
//! less, htop) needs a terminal, which a full-screen client doesn't have
//! to give -- its stdout is the shell's screen underneath it. Such an
//! action is marked `terminal`, and runs on a fresh PTY-backed context
//! the host makes in this pane (`spawn_terminal`), which goes away when
//! the program exits. There is no telling the two apart before running
//! one, hence the flag.

const std = @import("std");
const wordsplit = @import("wordsplit.zig");

/// One `open_actions` mapping.
pub const Action = struct {
    /// Lowercased, no leading dot.
    ext: []const u8,
    /// The command template, or null to hand the file to the desktop
    /// opener (how a config switches a built-in back off).
    command: ?[]const u8,
    /// Run on a terminal context of its own (see the module doc) rather
    /// than started bare as a glyphwire client.
    terminal: bool = false,
};

/// What runs for a path: a command template, and whether it wants a
/// terminal.
pub const Resolved = struct {
    command: []const u8,
    terminal: bool,
};

/// Shipped defaults, each overridable by a config's
/// `open_actions` entry for the same extension. Kept to the glyphwire
/// clients: these open in the session, next to the program that opened them, where
/// `xdg-open` would put them in some other window entirely.
pub const defaults = [_]Action{
    .{ .ext = "md", .command = "gwmd {sel}" },
    .{ .ext = "cbz", .command = "gw-read {sel}" },
    .{ .ext = "cbr", .command = "gw-read {sel}" },
    .{ .ext = "png", .command = "gw-view --interactive {sel}" },
    .{ .ext = "jpg", .command = "gw-view --interactive {sel}" },
    .{ .ext = "jpeg", .command = "gw-view --interactive {sel}" },
};

/// The most an expanded template may have. A template is a command line,
/// not a script; this is only here so `buildArgv` can work in the
/// caller's buffer.
pub const max_args = 16;

/// `path`'s extension as a lookup key -- lowercased, without the dot --
/// or null when it has none. Borrows `buf`, which must hold the
/// extension; a longer one is simply not a key we have an action for.
/// A leading-dot name (`.bashrc`) has no extension, the way `ls` sees it.
pub fn extensionKey(buf: []u8, path: []const u8) ?[]const u8 {
    const name = std.fs.path.basename(path);
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return null;
    if (dot == 0 or dot + 1 == name.len) return null;
    const ext = name[dot + 1 ..];
    if (ext.len > buf.len) return null;
    for (ext, 0..) |c, i| buf[i] = std.ascii.toLower(c);
    return buf[0..ext.len];
}

/// The command template for `path`: the last matching `user` entry, else
/// a default, else null (nothing claims it). A user entry mapped to
/// `false` matches and yields null, so it shadows the default.
pub fn resolve(user: []const Action, path: []const u8) ?[]const u8 {
    const r = resolveAction(user, path) orelse return null;
    return r.command;
}

/// `resolve`, with the matching entry's `terminal` flag.
pub fn resolveAction(user: []const Action, path: []const u8) ?Resolved {
    var buf: [32]u8 = undefined;
    const ext = extensionKey(&buf, path) orelse return null;
    var found: ?Action = null;
    for (user) |a| {
        if (std.mem.eql(u8, a.ext, ext)) found = a;
    }
    if (found == null) for (defaults) |a| {
        if (std.mem.eql(u8, a.ext, ext)) found = a;
    };
    const a = found orelse return null;
    return .{ .command = a.command orelse return null, .terminal = a.terminal };
}

pub const ArgvError = error{ TooManyArgs, EmptyCommand, OutOfMemory };

/// What a terminal action runs in front of its own command: gw-shell's
/// one-shot mode, which gives it a PTY-backed context of its own and
/// exits with its status (see `shell/main.zig`'s `runOnce`).
pub const terminal_prefix = [_][]const u8{ "gw-shell", "--run", "--" };

/// `buildArgv`, behind `terminal_prefix` when `terminal` is set.
pub fn buildCommand(arena: std.mem.Allocator, out: *[max_args][]const u8, template: []const u8, path: []const u8, terminal: bool) ArgvError![]const []const u8 {
    if (!terminal) return buildArgv(arena, out, template, path);
    var inner: [max_args][]const u8 = undefined;
    const argv = try buildArgv(arena, &inner, template, path);
    if (argv.len + terminal_prefix.len > max_args) return error.TooManyArgs;
    @memcpy(out[0..terminal_prefix.len], &terminal_prefix);
    @memcpy(out[terminal_prefix.len..][0..argv.len], argv);
    return out[0 .. terminal_prefix.len + argv.len];
}

/// Splits `template` into an argv in `out`, with the word `{sel}`
/// replaced by `path`. A template that never mentions `{sel}` gets the
/// path appended, so `open_actions = { pdf = "zathura" }` does the
/// obvious thing. Words split the way gw-shell splits a line
/// (`applib.wordsplit`, no `$` or `~` expansion), so a quoted
/// `"my viewer"` is one word. Only a whole, unquoted word is a
/// placeholder: there is no substitution inside `--file={sel}`, and
/// `'{sel}'` is the literal text. The words are allocated in `arena`.
pub fn buildArgv(arena: std.mem.Allocator, out: *[max_args][]const u8, template: []const u8, path: []const u8) ArgvError![]const []const u8 {
    const words = try wordsplit.splitArgs(arena, template);
    var n: usize = 0;
    var saw_sel = false;
    for (words) |word| {
        if (n == max_args) return error.TooManyArgs;
        if (!word.quoted and std.mem.eql(u8, word.text, "{sel}")) {
            out[n] = path;
            saw_sel = true;
        } else {
            out[n] = word.text;
        }
        n += 1;
    }
    if (n == 0) return error.EmptyCommand;
    if (!saw_sel) {
        if (n == max_args) return error.TooManyArgs;
        out[n] = path;
        n += 1;
    }
    return out[0..n];
}
