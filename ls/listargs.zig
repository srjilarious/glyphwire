// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! The flags a listing was drawn with, as gw-ls arguments, for each
//! directory entry's `list_args` metadata (`entries.entryMetadataJson`).
//! The shell lists a picked directory with them, so `gw-ls -aS` output
//! leads to more `-aS` listings (`on{ chdir = { carry_args } }`).
//!
//! The flags are the resolved display, not the command line as typed:
//! `-L` or `-S` is always there, so an alias that adds `-S` to `gw-ls`
//! can't turn a large listing small on the way down, and the operands
//! never are, since the picked directory replaces them. `--depth` goes as
//! one `--depth=N` word, which the shell accepts as a plain flag. Git marks and
//! ignored entries are the exception: a flag only when one was given, so a
//! listing without one keeps following `ls.conf.lua`.

pub const Display = struct {
    hidden: bool,
    long: bool,
    large: bool,
    raw_bytes: bool,
    /// `--git` / `--no-git` as given, or null to leave it to `ls.conf.lua`.
    git: ?bool = null,
    tree: bool = false,
    /// `-g` / `-G` as given, or null to leave it to `ls.conf.lua`.
    ignored: ?bool = null,
    /// `--depth N` as given, already a flag (`--depth=N`), or null.
    depth_flag: ?[]const u8 = null,
};

/// The most `args` ever returns.
pub const max = 8;

/// `d` as gw-ls flags, in `buf`.
pub fn args(d: Display, buf: *[max][]const u8) []const []const u8 {
    var n: usize = 0;
    if (d.hidden) {
        buf[n] = "-a";
        n += 1;
    }
    if (d.long) {
        buf[n] = "-l";
        n += 1;
    }
    buf[n] = if (d.large) "-L" else "-S";
    n += 1;
    if (d.raw_bytes) {
        buf[n] = "--bytes";
        n += 1;
    }
    if (d.git) |g| {
        buf[n] = if (g) "--git" else "--no-git";
        n += 1;
    }
    if (d.tree) {
        buf[n] = "--tree";
        n += 1;
    }
    if (d.ignored) |g| {
        buf[n] = if (g) "-g" else "-G";
        n += 1;
    }
    if (d.depth_flag) |flag| {
        buf[n] = flag;
        n += 1;
    }
    return buf[0..n];
}
