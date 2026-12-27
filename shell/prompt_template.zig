// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! Pure template engine for glyphwire-shell's configurable prompt.
//!
//! `shell.conf.lua` (see `shell/config.zig`) can set `prompt.left` /
//! `prompt.right` strings; this module turns one of those, plus the live
//! shell state (`Data`), into an ordered list of draw ops (`Op`): literal
//! text runs and icon placements. `shell/main.zig`'s `writePromptPrefix`
//! walks that list, emitting `write_text` for text and `draw_icon` for icons.
//!
//! No libc, no IO -- it's string math, unit-tested in
//! `tests/prompt_template_tests.zig`. Column widths are the grid's own
//! (`glyphwire.stringWidth`), so a prompt in a Japanese directory still
//! ends where it should.
//!
//! ## Token syntax
//!
//! `{name}` interpolates a field. `{{` is a literal `{`. `\n` `\t` `\\` in
//! the template are unescaped. An unrecognized `{name}` is left verbatim so
//! a typo is visible rather than silently dropped.
//!
//! Fields:
//!   - `{cwd}`       working directory, `$HOME` collapsed to `~`
//!   - `{cwd_full}`  working directory, absolute
//!   - `{user}`      `$USER`
//!   - `{host}`      hostname
//!   - `{icon:NAME}` a bundled icon by registry name (e.g. `distro/arch`)
//!   - `{icon:distro}` this machine's distro logo (`Data.distro_icon`,
//!                   see `distroIcon`)
//!   - `{exit}`      expands to the `exit` sub-template, but only when the
//!                   last external command exited non-zero; empty otherwise
//!   - `{dur}`       expands to the `dur` sub-template, but only when the
//!                   last external command ran for at least `dur_min_ms`
//!   - `{exit_code}` the numeric last exit status -- meant for use inside
//!                   the `exit` sub-template
//!   - `{duration}`  the humanized last-command wall time -- meant for use
//!                   inside the `dur` sub-template
//!   - `{remote}`    expands to the `remote` sub-template, but only in a
//!                   shell reached over `gwssh` / `glyphwire --ssh`; empty
//!                   in a local one
//!   - `{remote_dest}` the ssh destination this shell was reached through
//!                   -- meant for use inside the `remote` sub-template

const std = @import("std");
const glyphwire = @import("glyphwire");

/// One thing to draw, in order. `text` runs are already unescaped and have
/// their fields interpolated; `icon` carries an icon-registry name. Both
/// slices are owned by the enclosing `Rendered.arena`.
pub const Op = union(enum) {
    text: []const u8,
    icon: []const u8,
};

/// An RGB colour parsed from a `#rgb` / `#rrggbb` string (see
/// `parseColor`). Structurally the same as `glyphwire.Color`; the caller
/// maps between them (this module stays free of the glyphwire import).
pub const Color = struct { r: u8, g: u8, b: u8 };

/// Resolver for `{name}` tokens that match no built-in field -- lets the
/// shell plug in `shell.conf.lua`'s on-demand command vars without this
/// module taking an IO/exec dependency. `render` calls `resolve(ctx,
/// name)` for such a token: a non-null return is interpolated verbatim,
/// a null return keeps the "unknown token stays literal" behaviour so a
/// typo is still visible. The returned slice only has to outlive the
/// `render` / `renderOps` call.
pub const VarResolver = struct {
    ctx: *anyopaque,
    resolve: *const fn (ctx: *anyopaque, name: []const u8) ?[]const u8,
};

/// The shell state a template renders against. All string fields default to
/// empty so a caller can fill in only what it has.
pub const Data = struct {
    cwd: []const u8 = "",
    cwd_full: []const u8 = "",
    user: []const u8 = "",
    host: []const u8 = "",
    /// The `ssh` destination this shell was reached through
    /// (`$GLYPHWIRE_REMOTE`, set by `gw-agent`), or empty in a local shell.
    /// Both the `{remote_dest}` value and the test `{remote}` applies.
    ///
    /// `{user}` / `{host}` need no remote counterpart: a remote shell reads
    /// them on the box it is actually running on, so they are already the
    /// remote ones. What a prompt cannot otherwise tell is that it *is*
    /// remote, which is what this answers.
    remote: []const u8 = "",
    /// What `{icon:distro}` draws: a bundled `distro/...` icon name, from
    /// `distroIcon` over `/etc/os-release`.
    distro_icon: []const u8 = distro_fallback,
    /// Preformatted local time for `{time}` (the caller runs `strftime`).
    time: []const u8 = "",
    /// Backing map for `{env:NAME}`. `null` -> `{env:...}` renders empty.
    environ: ?*const std.process.Environ.Map = null,

    /// The last external command's exit status, and whether one has run at
    /// all this session. `{exit}` stays empty until `have_status` is true.
    last_status: u8 = 0,
    have_status: bool = false,

    /// The last external command's wall-clock run time. `{dur}` renders its
    /// sub-template only when this is `>= dur_min_ms`.
    last_dur_ms: u64 = 0,
    dur_min_ms: u64 = 2000,

    /// Sub-template `{exit}` expands to, rendered only on a non-zero status.
    /// `null` (nothing set in shell.conf.lua) means `{exit}` is always empty.
    exit_section: ?[]const u8 = null,
    /// Sub-template `{dur}` expands to, rendered only past the threshold.
    /// `null` means `{dur}` is always empty.
    dur_section: ?[]const u8 = null,
    /// Sub-template `{remote}` expands to, rendered only in a remote
    /// shell. `null` means `{remote}` is always empty.
    remote_section: ?[]const u8 = null,

    /// Optional resolver for non-built-in `{name}` tokens -- the shell's
    /// on-demand command vars (see `VarResolver`). `null` -> an unknown
    /// token is left verbatim, as before.
    vars: ?VarResolver = null,
};

/// The result of `render`: an owned op list plus the arena backing every
/// slice in it. Call `deinit` when done.
pub const Rendered = struct {
    arena: std.heap.ArenaAllocator,
    ops: []const Op,

    pub fn deinit(self: *Rendered) void {
        self.arena.deinit();
    }
};

/// Guards `{exit}`/`{dur}` sub-template recursion -- a section that
/// references its own trigger token (`exit` containing `{exit}`) would
/// otherwise loop forever, since the data that made it fire is unchanged.
const max_depth = 4;

/// Renders `template` against `data` into an ordered op list, with its own
/// arena. Only fails on allocation failure; an unrecognized token is
/// emitted as literal text, not an error.
pub fn render(gpa: std.mem.Allocator, template: []const u8, data: Data) error{OutOfMemory}!Rendered {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const ops = try renderOps(arena.allocator(), template, data);
    return .{ .arena = arena, .ops = ops };
}

/// Like `render`, but appends into a caller-supplied arena and returns
/// just the op slice -- for when several templates share one arena (the
/// powerline segment chains).
pub fn renderOps(arena: std.mem.Allocator, template: []const u8, data: Data) error{OutOfMemory}![]const Op {
    var ops: std.ArrayList(Op) = .empty;
    var pending: std.ArrayList(u8) = .empty;
    try renderInto(arena, &ops, &pending, template, data, 0);
    try flushPending(arena, &ops, &pending);
    return ops.toOwnedSlice(arena);
}

/// Appends the accumulated literal text (if any) as one `text` op, then
/// clears the buffer. Adjacent text stays merged this way -- only an icon
/// breaks a run.
fn flushPending(a: std.mem.Allocator, ops: *std.ArrayList(Op), pending: *std.ArrayList(u8)) !void {
    if (pending.items.len == 0) return;
    try ops.append(a, .{ .text = try a.dupe(u8, pending.items) });
    pending.clearRetainingCapacity();
}

fn renderInto(
    a: std.mem.Allocator,
    ops: *std.ArrayList(Op),
    pending: *std.ArrayList(u8),
    template: []const u8,
    data: Data,
    depth: usize,
) error{OutOfMemory}!void {
    if (depth >= max_depth) return;

    var i: usize = 0;
    while (i < template.len) {
        const ch = template[i];

        if (ch == '\\' and i + 1 < template.len) {
            switch (template[i + 1]) {
                'n' => try pending.append(a, '\n'),
                't' => try pending.append(a, '\t'),
                '\\' => try pending.append(a, '\\'),
                else => {
                    // Not a recognized escape -- keep both bytes as typed.
                    try pending.append(a, '\\');
                    try pending.append(a, template[i + 1]);
                },
            }
            i += 2;
            continue;
        }

        if (ch == '{') {
            if (i + 1 < template.len and template[i + 1] == '{') {
                try pending.append(a, '{');
                i += 2;
                continue;
            }
            const close = std.mem.indexOfScalarPos(u8, template, i + 1, '}') orelse {
                // No closing brace -- treat the `{` as an ordinary byte.
                try pending.append(a, '{');
                i += 1;
                continue;
            };
            const token = template[i + 1 .. close];
            try expandToken(a, ops, pending, token, data, depth);
            i = close + 1;
            continue;
        }

        if (ch == '}' and i + 1 < template.len and template[i + 1] == '}') {
            try pending.append(a, '}');
            i += 2;
            continue;
        }

        try pending.append(a, ch);
        i += 1;
    }
}

fn expandToken(
    a: std.mem.Allocator,
    ops: *std.ArrayList(Op),
    pending: *std.ArrayList(u8),
    token: []const u8,
    data: Data,
    depth: usize,
) error{OutOfMemory}!void {
    if (std.mem.startsWith(u8, token, "icon:")) {
        const name = token["icon:".len..];
        if (name.len == 0) {
            try appendLiteralToken(a, pending, token);
            return;
        }
        try flushPending(a, ops, pending);
        const resolved = if (std.mem.eql(u8, name, "distro")) data.distro_icon else name;
        try ops.append(a, .{ .icon = try a.dupe(u8, resolved) });
        return;
    }

    if (std.mem.startsWith(u8, token, "env:")) {
        const name = token["env:".len..];
        if (name.len == 0) {
            try appendLiteralToken(a, pending, token);
            return;
        }
        if (data.environ) |m| {
            if (m.get(name)) |v| try pending.appendSlice(a, v);
        }
        return;
    }

    if (std.mem.eql(u8, token, "cwd")) {
        try pending.appendSlice(a, data.cwd);
    } else if (std.mem.eql(u8, token, "cwd_full")) {
        try pending.appendSlice(a, data.cwd_full);
    } else if (std.mem.eql(u8, token, "user")) {
        try pending.appendSlice(a, data.user);
    } else if (std.mem.eql(u8, token, "host")) {
        try pending.appendSlice(a, data.host);
    } else if (std.mem.eql(u8, token, "time")) {
        try pending.appendSlice(a, data.time);
    } else if (std.mem.eql(u8, token, "exit_code")) {
        var buf: [8]u8 = undefined;
        try pending.appendSlice(a, std.fmt.bufPrint(&buf, "{d}", .{data.last_status}) catch "");
    } else if (std.mem.eql(u8, token, "duration")) {
        var buf: [24]u8 = undefined;
        try pending.appendSlice(a, formatDuration(&buf, data.last_dur_ms));
    } else if (std.mem.eql(u8, token, "exit")) {
        if (data.have_status and data.last_status != 0) {
            if (data.exit_section) |section| {
                try renderInto(a, ops, pending, section, data, depth + 1);
            }
        }
    } else if (std.mem.eql(u8, token, "dur")) {
        if (data.dur_min_ms > 0 and data.last_dur_ms >= data.dur_min_ms) {
            if (data.dur_section) |section| {
                try renderInto(a, ops, pending, section, data, depth + 1);
            }
        }
    } else if (std.mem.eql(u8, token, "remote_dest")) {
        try pending.appendSlice(a, data.remote);
    } else if (std.mem.eql(u8, token, "remote")) {
        if (data.remote.len != 0) {
            if (data.remote_section) |section| {
                try renderInto(a, ops, pending, section, data, depth + 1);
            }
        }
    } else {
        // A command var (or similar caller-supplied token) before we give
        // up and pass it through verbatim.
        if (data.vars) |vr| {
            if (vr.resolve(vr.ctx, token)) |val| {
                try pending.appendSlice(a, val);
                return;
            }
        }
        // Unknown token -- pass it through verbatim so a typo is visible.
        try appendLiteralToken(a, pending, token);
    }
}

fn appendLiteralToken(a: std.mem.Allocator, pending: *std.ArrayList(u8), token: []const u8) !void {
    try pending.append(a, '{');
    try pending.appendSlice(a, token);
    try pending.append(a, '}');
}

/// Whether a rendered `when` expression counts as "true": non-empty once
/// trimmed, and not `0` / `false` (case-insensitive). The shell uses this
/// for `when = "{var}"` segment gating and for a command var's own
/// `when` -- a command whose output is non-empty reads as true.
pub fn whenTruthy(rendered: []const u8) bool {
    const t = std.mem.trim(u8, rendered, " \t\r\n");
    return t.len > 0 and !std.mem.eql(u8, t, "0") and !std.ascii.eqlIgnoreCase(t, "false");
}

/// Humanizes a millisecond duration: `450ms`, `1.5s`, `2m3s`, `1h4m`.
pub fn formatDuration(buf: []u8, ms: u64) []const u8 {
    if (ms < 1000) return std.fmt.bufPrint(buf, "{d}ms", .{ms}) catch "";
    const total_s = ms / 1000;
    if (total_s < 60) {
        const tenths = (ms % 1000) / 100;
        return std.fmt.bufPrint(buf, "{d}.{d}s", .{ total_s, tenths }) catch "";
    }
    const total_m = total_s / 60;
    if (total_m < 60) {
        return std.fmt.bufPrint(buf, "{d}m{d}s", .{ total_m, total_s % 60 }) catch "";
    }
    return std.fmt.bufPrint(buf, "{d}h{d}m", .{ total_m / 60, total_m % 60 }) catch "";
}

/// Display width of `text` in columns, as the grid draws it: a wide
/// character is two, a combining mark none. `\n` resets the count: the
/// result is the width of the final line only, which is what the
/// right-aligned prompt section needs.
pub fn displayWidth(text: []const u8) usize {
    const line = if (std.mem.lastIndexOfScalar(u8, text, '\n')) |nl| text[nl + 1 ..] else text;
    return glyphwire.stringWidth(line);
}

/// What `ellipsizeMiddle` puts in place of the cut: one column.
pub const ellipsis = "…";

/// `text` cut down to `max_cols` columns (as `displayWidth` counts them)
/// by replacing its middle with `ellipsis`, written into `buf`. Both ends
/// survive, so a long path keeps where it starts and the directory you
/// are actually in; the end gets the odd column. A wide character that
/// would straddle a cut is dropped whole, so the result can be a column
/// or two short. `text` itself when it
/// already fits, when `max_cols` leaves no room for anything but the
/// ellipsis, or when `buf` is too small. `buf` must not overlap `text`.
pub fn ellipsizeMiddle(text: []const u8, max_cols: usize, buf: []u8) []const u8 {
    const w = displayWidth(text);
    if (w <= max_cols or max_cols < 2) return text;
    const keep = max_cols - 1;
    const head = text[0..prefixEnd(text, keep / 2)];
    const tail = text[suffixStart(text, w, keep - keep / 2)..];
    const total = head.len + ellipsis.len + tail.len;
    if (total > buf.len) return text;
    @memcpy(buf[0..head.len], head);
    @memcpy(buf[head.len..][0..ellipsis.len], ellipsis);
    @memcpy(buf[head.len + ellipsis.len ..][0..tail.len], tail);
    return buf[0..total];
}

/// Where the longest start of `text` at most `cols` columns wide ends.
fn prefixEnd(text: []const u8, cols: usize) usize {
    var used: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const end = glyphwire.clusterEnd(text, i);
        used += glyphwire.stringWidth(text[i..end]);
        if (used > cols) break;
        i = end;
    }
    return i;
}

/// Where the longest end of `text` (`width` columns wide) at most `cols`
/// columns wide starts.
fn suffixStart(text: []const u8, width: usize, cols: usize) usize {
    var left = width;
    var i: usize = 0;
    while (i < text.len and left > cols) {
        const end = glyphwire.clusterEnd(text, i);
        left -|= glyphwire.stringWidth(text[i..end]);
        i = end;
    }
    return i;
}

/// Total column width an op list occupies on its final line -- text widths
/// (via `displayWidth`, so a `\n` in any run resets the running count) plus
/// `icon_cols` columns per icon (the caller derives that from the cell
/// metrics: a natural-scaled square icon capped to one cell-height is
/// `ceil(cell_h / cell_w)` cells wide, ~2). Used for segment widths and to
/// right-align the right chain.
pub fn opsWidth(ops: []const Op, icon_cols: usize) usize {
    var width: usize = 0;
    for (ops) |op| switch (op) {
        .text => |t| {
            if (std.mem.lastIndexOfScalar(u8, t, '\n')) |nl| {
                width = displayWidth(t[nl + 1 ..]);
            } else {
                width += displayWidth(t);
            }
        },
        .icon => width += icon_cols,
    };
    return width;
}

fn hexNibble(ch: u8) ?u8 {
    return switch (ch) {
        '0'...'9' => ch - '0',
        'a'...'f' => ch - 'a' + 10,
        'A'...'F' => ch - 'A' + 10,
        else => null,
    };
}

/// Parses `#rgb` / `#rrggbb` (the `#` optional). `#abc` expands each
/// nibble (`#aabbcc`). `null` for anything else.
pub fn parseColor(spec: []const u8) ?Color {
    var s = spec;
    if (s.len > 0 and s[0] == '#') s = s[1..];
    if (s.len == 3) {
        const r = hexNibble(s[0]) orelse return null;
        const g = hexNibble(s[1]) orelse return null;
        const b = hexNibble(s[2]) orelse return null;
        return .{ .r = r * 17, .g = g * 17, .b = b * 17 };
    }
    if (s.len == 6) {
        const rh = hexNibble(s[0]) orelse return null;
        const rl = hexNibble(s[1]) orelse return null;
        const gh = hexNibble(s[2]) orelse return null;
        const gl = hexNibble(s[3]) orelse return null;
        const bh = hexNibble(s[4]) orelse return null;
        const bl = hexNibble(s[5]) orelse return null;
        return .{ .r = rh * 16 + rl, .g = gh * 16 + gl, .b = bh * 16 + bl };
    }
    return null;
}

/// The bundled distro logo drawn when `/etc/os-release` names no distro
/// with one of its own.
pub const distro_fallback = "distro/tux";

/// os-release `ID` values with a bundled logo (`assets/icons/distro/`),
/// and the icon each draws. `raspbian` and `rhel` are the IDs those
/// distros actually report.
const distro_icons = [_]struct { id: []const u8, icon: []const u8 }{
    .{ .id = "arch", .icon = "distro/arch" },
    .{ .id = "centos", .icon = "distro/centos" },
    .{ .id = "debian", .icon = "distro/debian" },
    .{ .id = "fedora", .icon = "distro/fedora" },
    .{ .id = "gentoo", .icon = "distro/gentoo" },
    .{ .id = "nixos", .icon = "distro/nixos" },
    .{ .id = "raspbian", .icon = "distro/raspberrypi" },
    .{ .id = "rhel", .icon = "distro/redhat" },
    .{ .id = "ubuntu", .icon = "distro/ubuntu" },
};

/// The `{icon:distro}` icon name for an `/etc/os-release` file's
/// contents: its `ID` if that has a bundled logo, else the first
/// `ID_LIKE` entry that does (Manjaro is `ID_LIKE=arch`, Mint
/// `ID_LIKE="ubuntu debian"`), else `distro_fallback`. Values may be
/// quoted, as the os-release format allows.
pub fn distroIcon(os_release: []const u8) []const u8 {
    var id: []const u8 = "";
    var id_like: []const u8 = "";
    var lines = std.mem.splitScalar(u8, os_release, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = line[0..eq];
        const value = std.mem.trim(u8, line[eq + 1 ..], "\"'");
        if (std.mem.eql(u8, key, "ID")) id = value;
        if (std.mem.eql(u8, key, "ID_LIKE")) id_like = value;
    }
    if (iconForId(id)) |icon| return icon;
    var likes = std.mem.tokenizeScalar(u8, id_like, ' ');
    while (likes.next()) |like| {
        if (iconForId(like)) |icon| return icon;
    }
    return distro_fallback;
}

fn iconForId(id: []const u8) ?[]const u8 {
    for (distro_icons) |d| {
        if (std.mem.eql(u8, d.id, id)) return d.icon;
    }
    return null;
}
