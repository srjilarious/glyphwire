// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! `:set`: one row per option (`options`), so every option of a kind is
//! read the same way. `apply` takes what followed `:set`:
//!
//!  - `name=value`  set it (spaces round the `=` are fine:
//!                  `:set lineno = relative`)
//!  - `name`        a switch on; any other option shows its value
//!  - `noname`      a switch off
//!  - `name!`       a switch flipped
//!  - `name?`       show the value
//!
//! The options, by kind:
//!
//!  - switches (`on`/`off`, also `true`/`false`, `yes`/`no`, `1`/`0`):
//!    `expandtab` (Tab inserts spaces), `wrap` (soft-wrap long lines),
//!    `whitespace` (mark spaces and tabs), `autoindent`, `autoclose`
//!    (close brackets and quotes), `foldcolumn` (the fold markers'
//!    column), `readonly` / `ro` (this buffer's)
//!  - `tabwidth=N`: cells between tab stops, 1..`max_tab_width`
//!  - `lineno=off|absolute|relative`: the line-number gutter
//!  - `trim`, `finalnewline` / `fixeol` (on save, this buffer's):
//!    `on`, `off`, or `default` to hand the choice back to the language's
//!    and the global setting
//!  - `ff` / `fileformat=lf|crlf` (vim's `unix` / `dos` too): this
//!    buffer's line ending; bare, it reports the format
//!
//! An unknown option or value leaves the setting as it was and reports
//! vim's error (E518, E474). `zoe/ui.zig` pushes whatever changed to every
//! open buffer, so the session options read as session-wide; the
//! buffer's own (`readonly`, `trim`, `finalnewline`, `ff`) live on
//! `Buffer.format` and are not pushed.
//!
//! `syntax=<name>` is not here: the language is the UI's, so
//! `excommands.zig` hands it on as `Outcome.set_syntax` (`syntaxValue`).

const std = @import("std");
const editor = @import("editor.zig");
const fileformat = @import("fileformat.zig");
const Editor = editor.Editor;

/// One `:set` option.
pub const Option = struct {
    /// Every spelling, the first the one errors and reports use.
    names: []const []const u8,
    value: Value,

    pub fn name(self: Option) []const u8 {
        return self.names[0];
    }
};

/// What an option holds, and so how its value is read.
pub const Value = union(enum) {
    /// A switch: on or off; takes `no<name>` and `<name>!`.
    flag: *const fn (*Editor) *bool,
    /// On, off, or `default` (null): a per-buffer override.
    override: *const fn (*Editor) *?bool,
    /// A whole number in `min..max`.
    count: struct { field: *const fn (*Editor) *usize, min: usize, max: usize },
    /// One of an enum's names.
    line_numbers: *const fn (*Editor) *editor.LineNumbers,
    /// The buffer's line ending: set through `Buffer.setLineEnding`,
    /// which marks the buffer changed, and reported after.
    file_format,
};

pub const options = [_]Option{
    .{ .names = &.{"expandtab"}, .value = .{ .flag = struct {
        fn f(e: *Editor) *bool {
            return &e.expand_tab;
        }
    }.f } },
    .{ .names = &.{"wrap"}, .value = .{ .flag = struct {
        fn f(e: *Editor) *bool {
            return &e.wrap;
        }
    }.f } },
    .{ .names = &.{"whitespace"}, .value = .{ .flag = struct {
        fn f(e: *Editor) *bool {
            return &e.show_whitespace;
        }
    }.f } },
    .{ .names = &.{"autoindent"}, .value = .{ .flag = struct {
        fn f(e: *Editor) *bool {
            return &e.auto_indent;
        }
    }.f } },
    .{ .names = &.{"autoclose"}, .value = .{ .flag = struct {
        fn f(e: *Editor) *bool {
            return &e.auto_close;
        }
    }.f } },
    .{ .names = &.{"foldcolumn"}, .value = .{ .flag = struct {
        fn f(e: *Editor) *bool {
            return &e.fold_column;
        }
    }.f } },
    .{ .names = &.{ "readonly", "ro" }, .value = .{ .flag = struct {
        fn f(e: *Editor) *bool {
            return &e.buf.format.read_only;
        }
    }.f } },
    .{ .names = &.{"tabwidth"}, .value = .{ .count = .{ .field = struct {
        fn f(e: *Editor) *usize {
            return &e.tab_width;
        }
    }.f, .min = 1, .max = editor.max_tab_width } } },
    .{ .names = &.{"lineno"}, .value = .{ .line_numbers = struct {
        fn f(e: *Editor) *editor.LineNumbers {
            return &e.line_numbers;
        }
    }.f } },
    .{ .names = &.{"trim"}, .value = .{ .override = struct {
        fn f(e: *Editor) *?bool {
            return &e.buf.format.trim_trailing_whitespace;
        }
    }.f } },
    .{ .names = &.{ "finalnewline", "fixeol" }, .value = .{ .override = struct {
        fn f(e: *Editor) *?bool {
            return &e.buf.format.insert_final_newline;
        }
    }.f } },
    .{ .names = &.{ "ff", "fileformat" }, .value = .file_format },
};

/// The option one of whose names is `name`.
pub fn find(name: []const u8) ?*const Option {
    for (&options) |*o| {
        for (o.names) |n| {
            if (std.mem.eql(u8, n, name)) return o;
        }
    }
    return null;
}

/// The value of a `:set syntax=<name>` argument (vim's `filetype=` and
/// `ft=` too), possibly empty; null for any other option.
pub fn syntaxValue(arg: ?[]const u8) ?[]const u8 {
    const a = arg orelse return null;
    const eq_at = std.mem.indexOfScalar(u8, a, '=') orelse return null;
    const opt = std.mem.trim(u8, a[0..eq_at], " \t");
    for ([_][]const u8{ "syntax", "filetype", "ft" }) |n| {
        if (std.mem.eql(u8, opt, n)) return std.mem.trim(u8, a[eq_at + 1 ..], " \t");
    }
    return null;
}

/// Runs `:set <arg>`: see the module doc.
pub fn apply(ed: *Editor, arg: ?[]const u8) void {
    const a = std.mem.trim(u8, arg orelse "", " \t");
    if (a.len == 0) {
        ed.setStatus("E518: Unknown option: {s}", .{""});
        return;
    }
    if (std.mem.indexOfScalar(u8, a, '=')) |eq_at| {
        const opt_name = std.mem.trim(u8, a[0..eq_at], " \t");
        const val = std.mem.trim(u8, a[eq_at + 1 ..], " \t");
        const opt = find(opt_name) orelse {
            ed.setStatus("E518: Unknown option: {s}", .{opt_name});
            return;
        };
        if (!assign(ed, opt, val)) ed.setStatus("E474: Invalid argument: {s}={s}", .{ opt.name(), val });
        return;
    }

    // `name?` shows, `name!` flips a switch.
    const last = a[a.len - 1];
    if (last == '?' or last == '!') {
        const opt = find(a[0 .. a.len - 1]) orelse {
            ed.setStatus("E518: Unknown option: {s}", .{a});
            return;
        };
        if (last == '?') return show(ed, opt);
        switch (opt.value) {
            .flag => |field| field(ed).* = !field(ed).*,
            else => ed.setStatus("E474: Invalid argument: {s}", .{a}),
        }
        return;
    }
    // `name`: a switch on, anything else shown.
    if (find(a)) |opt| {
        switch (opt.value) {
            .flag => |field| field(ed).* = true,
            else => show(ed, opt),
        }
        return;
    }
    // `noname`: a switch off.
    if (std.mem.startsWith(u8, a, "no")) {
        if (find(a[2..])) |opt| {
            switch (opt.value) {
                .flag => |field| field(ed).* = false,
                else => ed.setStatus("E474: Invalid argument: {s}", .{a}),
            }
            return;
        }
    }
    ed.setStatus("E518: Unknown option: {s}", .{a});
}

/// `opt=val`. False for a value the option doesn't take, which leaves it
/// as it was.
fn assign(ed: *Editor, opt: *const Option, val: []const u8) bool {
    switch (opt.value) {
        .flag => |field| field(ed).* = parseSwitch(val) orelse return false,
        .override => |field| field(ed).* = parseOverride(val) orelse return false,
        .count => |c| {
            const n = std.fmt.parseInt(usize, val, 10) catch return false;
            if (n < c.min or n > c.max) return false;
            c.field(ed).* = n;
        },
        .line_numbers => |field| field(ed).* = std.meta.stringToEnum(editor.LineNumbers, val) orelse return false,
        .file_format => {
            const ending = fileformat.LineEnding.parse(val) orelse return false;
            ed.buf.setLineEnding(ending);
            reportFormat(ed);
        },
    }
    return true;
}

/// The option's value on the status line, vim's way: `wrap` / `nowrap`
/// for a switch, `name=value` for the rest.
fn show(ed: *Editor, opt: *const Option) void {
    switch (opt.value) {
        .flag => |field| ed.setStatus("{s}{s}", .{ if (field(ed).*) "" else "no", opt.name() }),
        .override => |field| ed.setStatus("{s}={s}", .{
            opt.name(),
            if (field(ed).*) |on| (if (on) "on" else "off") else "default",
        }),
        .count => |c| ed.setStatus("{s}={d}", .{ opt.name(), c.field(ed).* }),
        .line_numbers => |field| ed.setStatus("{s}={t}", .{ opt.name(), field(ed).* }),
        .file_format => reportFormat(ed),
    }
}

/// `on` / `off` (and `true` / `false`, `yes` / `no`, `1` / `0`), any
/// case.
pub fn parseSwitch(val: []const u8) ?bool {
    const yes = [_][]const u8{ "on", "true", "yes", "1" };
    const no = [_][]const u8{ "off", "false", "no", "0" };
    for (yes) |v| if (std.ascii.eqlIgnoreCase(val, v)) return true;
    for (no) |v| if (std.ascii.eqlIgnoreCase(val, v)) return false;
    return null;
}

/// `on` / `off` as a per-buffer override, `default` as none. The outer
/// null is a value that is none of those.
fn parseOverride(val: []const u8) ??bool {
    if (std.mem.eql(u8, val, "default")) return @as(?bool, null);
    const f = parseSwitch(val) orelse return null;
    return @as(?bool, f);
}

/// `fileformat=crlf` on the status line, `[RO]` after it when the buffer
/// is read-only.
pub fn reportFormat(ed: *Editor) void {
    ed.setStatus("fileformat={s}{s}", .{
        ed.buf.format.line_ending.name(),
        if (ed.buf.format.read_only) " [RO]" else "",
    });
}
