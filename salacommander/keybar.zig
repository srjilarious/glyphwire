// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! The one-row bar along the bottom. It shows, in order of precedence:
//!
//!   * with the Ctrl+` panel holding the keyboard, that the keys are the
//!     terminal's, and the one chord that gives them back;
//!   * with modifiers held, what each F-key does under them (Far
//!     Manager's and Total Commander's bar), root ones in the warning
//!     colour;
//!   * a message, if there is one;
//!   * the function keys with their current bindings (`F5 Copy`, ...), so
//!     a rebinding in the config shows up here too.
//!
//! Background jobs take its right end whatever else it says (but not
//! over the terminal's): a question waiting must not hide behind a
//! message.
//!
//! Everything it draws from is in `State`, gathered by `ui.zig`.

const std = @import("std");
const glyphwire = @import("glyphwire");
const actions = @import("actions.zig");
const opqueue = @import("opqueue.zig");
const opspane = @import("opspane.zig");
const style = @import("style.zig");

const Batch = glyphwire.Client.Batch;
const Action = actions.Action;

/// What the bar shows, as the rest of the program has it now.
pub const State = struct {
    layer: glyphwire.LayerHandle,
    /// The window's width: the bar's.
    cols: usize,
    /// Session cell height in px, for the job icon.
    cell_h: u32,
    keymap: *const actions.Keymap,
    /// The modifiers down right now.
    held: glyphwire.Mods,
    message: ?[]const u8,
    /// The Ctrl+` panel has the keyboard.
    terminal: bool,
    ops: *opqueue.Queue,
};

/// Draws the whole bar.
pub fn render(client: *glyphwire.Client, st: State) !void {
    const layer = st.layer;
    var b = client.batch();
    defer b.deinit();
    try b.clear(.{ .layer = layer, .bg = style.bg_bar });

    const ops_w = if (st.terminal) 0 else try writeOpsStatus(&b, st);
    const room = st.cols -| ops_w;
    if (st.terminal) {
        try writeTerminalBar(&b, st);
    } else if (!std.meta.eql(st.held, glyphwire.Mods{})) {
        try writeModifiedBar(&b, st);
    } else if (st.message) |m| {
        try b.writeText(m, .{ .layer = layer, .row = 0, .col = 1, .fg = style.fg_message, .bg = style.bg_bar, .max_cols = room -| 2 });
    } else {
        var col: usize = 0;
        for (actions.bar_actions) |a| {
            const chord = st.keymap.chordFor(a) orelse continue;
            var kbuf: [48]u8 = undefined;
            const key = chord.format(&kbuf);
            const label = actions.barLabel(a);
            const need = key.len + label.len + 2;
            if (col + need > room) break;
            try b.writeText(key, .{ .layer = layer, .row = 0, .col = col, .fg = style.fg_bar_key, .bg = style.bg_bar });
            col += key.len;
            var lbuf: [32]u8 = undefined;
            const padded = std.fmt.bufPrint(&lbuf, "{s} ", .{label}) catch label;
            try b.writeText(padded, .{ .layer = layer, .row = 0, .col = col, .fg = style.fg_bar_label, .bg = style.bg_bar_label });
            col += padded.len + 1;
        }
    }
    var sent = try b.send();
    sent.deinit();
}

/// While the Ctrl+` panel has the keyboard none of this program's chords
/// reach it (every key is the shell's but the one that closes the
/// panel), so the bar says where the keys go and names that one way
/// back, whatever it is bound to. Held modifiers don't change it.
fn writeTerminalBar(b: *Batch, st: State) !void {
    const layer = st.layer;
    const focus = " Focus: terminal ";
    try b.writeText(focus, .{ .layer = layer, .row = 0, .col = 0, .fg = style.fg_bar_label, .bg = style.bg_bar_label });
    var col: usize = focus.len + 2;
    const chord = st.keymap.chordFor(.toggleShell) orelse return;
    var kbuf: [48]u8 = undefined;
    const key = chord.format(&kbuf);
    const label = " Files ";
    if (col + key.len + label.len > st.cols) return;
    try b.writeText(key, .{ .layer = layer, .row = 0, .col = col, .fg = style.fg_bar_key, .bg = style.bg_bar });
    col += key.len;
    try b.writeText(label, .{ .layer = layer, .row = 0, .col = col, .fg = style.fg_bar_label, .bg = style.bg_bar_label });
}

/// With modifiers held: `Ctrl+` (whatever is down), then `F1`..`F12`
/// each with the action the keymap gives it under those modifiers,
/// skipping keys that have none, then every other key bound with exactly
/// those modifiers (`H Hidden`, `R Reread`), in binding order, each
/// action once.
fn writeModifiedBar(b: *Batch, st: State) !void {
    const m = st.held;
    var pbuf: [32]u8 = undefined;
    const prefix = std.fmt.bufPrint(&pbuf, "{s}{s}{s}{s}", .{
        if (m.ctrl) "Ctrl+" else "",
        if (m.alt) "Alt+" else "",
        if (m.shift) "Shift+" else "",
        if (m.super) "Super+" else "",
    }) catch "";
    try b.writeText(prefix, .{ .layer = st.layer, .row = 0, .col = 0, .fg = style.fg_bar_key, .bg = style.bg_bar });
    var col: usize = prefix.len + 1;
    var shown: std.EnumSet(Action) = .empty;
    for (0..12) |n| {
        const fkey: glyphwire.Key = @fromBackingInt(@intCast(@backingInt(glyphwire.Key.F1) + n));
        const action = st.keymap.lookup(fkey, m) orelse continue;
        if (!try writeBarEntry(b, st, &col, fkey.name(), action)) return;
        shown.insert(action);
    }
    for (st.keymap.bindings.items) |bnd| {
        if (bnd.chord.text or !std.meta.eql(bnd.chord.mods, m) or shown.contains(bnd.action)) continue;
        var kbuf: [24]u8 = undefined;
        if (!try writeBarEntry(b, st, &col, barKeyText(&kbuf, bnd.chord.key), bnd.action)) return;
        shown.insert(bnd.action);
    }
}

/// One `key label` pair of the modified bar at `col`, moving it on.
/// False when it doesn't fit, which ends the bar.
fn writeBarEntry(b: *Batch, st: State, col: *usize, key: []const u8, action: Action) !bool {
    const layer = st.layer;
    const label = actions.barLabel(action);
    const need = key.len + label.len + 2;
    if (col.* + need > st.cols) return false;
    try b.writeText(key, .{ .layer = layer, .row = 0, .col = col.*, .fg = style.fg_bar_key, .bg = style.bg_bar });
    col.* += key.len;
    var lbuf: [32]u8 = undefined;
    const padded = std.fmt.bufPrint(&lbuf, "{s} ", .{label}) catch label;
    const bg = if (actions.isRoot(action)) style.bg_dialog_danger else style.bg_bar_label;
    try b.writeText(padded, .{ .layer = layer, .row = 0, .col = col.*, .fg = style.fg_bar_label, .bg = bg });
    col.* += padded.len + 1;
    return true;
}

/// The right end while there are jobs: the one running (its progress),
/// how many wait, and the `ops/ask` icon with the key that answers when
/// a job has a question. Drawn before the F-keys, which stop short of
/// it. Returns the columns it took (0 with no jobs to show).
fn writeOpsStatus(b: *Batch, st: State) !usize {
    const c = st.ops.counts();
    if (c.unfinished() == 0) return 0;
    const layer = st.layer;
    var views_buf: [opqueue.keep_finished + 64]opqueue.Queue.View = undefined;
    const vs = st.ops.views(&views_buf);

    var buf: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var kbuf: [48]u8 = undefined;
    const key = if (st.keymap.chordFor(.operations)) |chord| chord.format(&kbuf) else "";
    var icon: []const u8 = opspane.icon_running;
    if (c.asking > 0) {
        icon = opspane.icon_ask;
        w.print("{d} need{s} an answer · {s}", .{ c.asking, if (c.asking == 1) "s" else "", key }) catch {};
    } else {
        for (vs) |v| {
            if (v.status != .running) continue;
            icon = opspane.iconFor(v);
            w.writeAll(v.job.kind.label()) catch {};
            if (v.job.control.fraction()) |f| w.print(" {d}%", .{opspane.percent(f)}) catch {};
            if (v.paused) w.writeAll(" paused") catch {};
            break;
        }
        if (c.queued > 0) w.print("{s}{d} queued", .{ if (w.end > 0) " · " else "", c.queued }) catch {};
        w.print(" · {s}", .{key}) catch {};
    }
    const text = w.buffered();
    const text_w = glyphwire.stringWidth(text);
    const need = text_w + 5;
    if (need + 10 > st.cols) return 0;
    const col = st.cols - need;
    const fg = if (c.asking > 0) style.fg_warn else style.fg_bar_key;
    try b.writeText(text, .{ .layer = layer, .row = 0, .col = col + 3, .fg = fg, .bg = style.bg_bar });
    try b.drawIcon(0, col, icon, .{
        .layer = layer,
        .scale = .natural,
        .h_align = .start,
        .max_h = st.cell_h,
        .foreground = true,
    });
    return need;
}

/// A key name as the modified bar shows it, the modifiers already said
/// once in front: `one` is `1`, `grave_accent` is the backtick, and
/// anything else is spelled the way `Chord.format` does (`H`, `Up`,
/// `Page down`). Borrows `buf`.
pub fn barKeyText(buf: []u8, key: glyphwire.Key) []const u8 {
    if (key.digit()) |d| return std.fmt.bufPrint(buf, "{d}", .{d}) catch key.name();
    if (key == .grave_accent) return "`";
    const name = key.name();
    const n = @min(name.len, buf.len);
    for (name[0..n], buf[0..n], 0..) |c, *out, i| {
        out.* = if (c == '_') ' ' else if (i == 0) std.ascii.toUpper(c) else c;
    }
    return buf[0..n];
}
