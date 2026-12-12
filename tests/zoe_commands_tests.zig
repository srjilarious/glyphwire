// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! zoe's `:` line: the commands (`excommands.zig`) and their palette
//! rows, `:set` (`setoptions.zig`), hand-set syntax, `:s` with its
//! ranges, and the all-buffer `:wa` / `:qa` / `:wqa`. Written as key
//! scripts, like the editor's own tests (`zoe_tests.zig`).

const std = @import("std");
const testz = @import("testz");
const zoe = @import("zoe_support");
const Editor = zoe.Editor;
const search = zoe.search;
const keys = zoe.keys;
const tabs = zoe.tabs;
const syntax = @import("applib").syntax;
const actions = zoe.actions;

const helpers = @import("zoe_helpers.zig");
const expectEdit = helpers.expectEdit;
const expectText = helpers.expectText;
const numberedLines = helpers.numberedLines;
const parseConf = helpers.parseConf;

// ─── Editor: command line ───────────────────────────────────────────────

pub fn commandLineWriteReturnsAnOutcomeTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "x", null);
    defer ed.deinit();
    const outcome = try keys.feed(&ed, ":w<cr>");
    switch (outcome) {
        .write => |w| {
            try testz.expectTrue(w.path == null);
            try testz.expectFalse(w.force);
        },
        else => try testz.fail(),
    }
    try testz.expectEqual(ed.mode, .normal);
}

pub fn commandLineWriteCarriesItsArgumentTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "x", null);
    defer ed.deinit();
    const outcome = try keys.feed(&ed, ":w out.txt<cr>");
    switch (outcome) {
        .write => |w| try testz.expectEqualStr(w.path.?, "out.txt"),
        else => try testz.fail(),
    }
}

pub fn commandLineQuitRefusesADirtyBufferTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "x", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "iy<esc>");

    const refused = try keys.feed(&ed, ":q<cr>");
    switch (refused) {
        .none => {},
        else => try testz.fail(),
    }
    try testz.expectTrue(std.mem.startsWith(u8, ed.status.items, "E37:"));

    // `!` overrides.
    const forced = try keys.feed(&ed, ":q!<cr>");
    switch (forced) {
        .quit => |q| try testz.expectTrue(q.force),
        else => try testz.fail(),
    }
}

pub fn commandLineBufferStepReturnsADirectionTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "x", null);
    defer ed.deinit();

    switch (try keys.feed(&ed, ":bn<cr>")) {
        .buffer_step => |b| try testz.expectTrue(b.forward),
        else => try testz.fail(),
    }
    switch (try keys.feed(&ed, ":bp<cr>")) {
        .buffer_step => |b| try testz.expectFalse(b.forward),
        else => try testz.fail(),
    }
    // The spelled-out forms are the same commands.
    switch (try keys.feed(&ed, ":bnext<cr>")) {
        .buffer_step => |b| try testz.expectTrue(b.forward),
        else => try testz.fail(),
    }
    switch (try keys.feed(&ed, ":bprevious<cr>")) {
        .buffer_step => |b| try testz.expectFalse(b.forward),
        else => try testz.fail(),
    }
}

pub fn commandLineSplitAndCloseNameTheGroupCommandsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "x", null);
    defer ed.deinit();

    // Bare: move the current buffer into the new group.
    switch (try keys.feed(&ed, ":vsp<cr>")) {
        .split => |sp| {
            try testz.expectTrue(sp.vertical);
            try testz.expectTrue(sp.path == null);
        },
        else => try testz.fail(),
    }
    // With a path, and the long spelling.
    switch (try keys.feed(&ed, ":split other.zig<cr>")) {
        .split => |sp| {
            try testz.expectFalse(sp.vertical);
            try testz.expectEqualStr(sp.path.?, "other.zig");
        },
        else => try testz.fail(),
    }
    switch (try keys.feed(&ed, ":clo<cr>")) {
        .close_group => {},
        else => try testz.fail(),
    }
    // A dirty buffer splits and closes freely: its tab moves along, so
    // nothing is abandoned.
    _ = try keys.feed(&ed, "iy<esc>");
    switch (try keys.feed(&ed, ":close<cr>")) {
        .close_group => {},
        else => try testz.fail(),
    }
}

pub fn commandLineBufferDeleteRefusesADirtyBufferTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "x", null);
    defer ed.deinit();

    // Clean: `:bd` closes.
    switch (try keys.feed(&ed, ":bd<cr>")) {
        .buffer_close => |b| try testz.expectFalse(b.force),
        else => try testz.fail(),
    }

    _ = try keys.feed(&ed, "iy<esc>");
    switch (try keys.feed(&ed, ":bd<cr>")) {
        .none => {},
        else => try testz.fail(),
    }
    try testz.expectTrue(std.mem.startsWith(u8, ed.status.items, "E37:"));

    // `!` overrides, the same guard `:q` uses.
    switch (try keys.feed(&ed, ":bd!<cr>")) {
        .buffer_close => |b| try testz.expectTrue(b.force),
        else => try testz.fail(),
    }
}

pub fn commandLineEnewOpensAScratchTabTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "x", null);
    defer ed.deinit();
    // A modified buffer doesn't stop it: the new tab sits beside it.
    _ = try keys.feed(&ed, "iy<esc>");
    switch (try keys.feed(&ed, ":enew<cr>")) {
        .buffer_new => {},
        else => try testz.fail(),
    }
    switch (try keys.feed(&ed, ":ene<cr>")) {
        .buffer_new => {},
        else => try testz.fail(),
    }
}

pub fn commandLineQuitAfterSaveIsCleanTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "x", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "iy<esc>");
    ed.markSaved();

    switch (try keys.feed(&ed, ":q<cr>")) {
        .quit => |q| try testz.expectFalse(q.force),
        else => try testz.fail(),
    }
}

pub fn commandLineGotoLineTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "one\ntwo\nthree", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, ":3<cr>");
    try testz.expectEqual(ed.pos().line, 2);
}

pub fn commandLineDollarAndDotAddressesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "one\ntwo\nthree\nfour\nfive", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, ":$<cr>");
    try testz.expectEqual(ed.pos().line, 4);
    _ = try keys.feed(&ed, ":2<cr>");
    _ = try keys.feed(&ed, ":.<cr>");
    try testz.expectEqual(ed.pos().line, 1);
}

pub fn commandLineRelativeAddressesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const text = try numberedLines(alloc, 20);
    defer alloc.free(text);
    var ed = try Editor.initFromText(alloc, text, null);
    defer ed.deinit();
    _ = try keys.feed(&ed, ":10<cr>"); // line 10 == index 9
    _ = try keys.feed(&ed, ":+5<cr>");
    try testz.expectEqual(ed.pos().line, 14);
    _ = try keys.feed(&ed, ":-3<cr>");
    try testz.expectEqual(ed.pos().line, 11);
    _ = try keys.feed(&ed, ":-<cr>"); // bare `-` is one line
    try testz.expectEqual(ed.pos().line, 10);
}

pub fn commandLineCountedMotionTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const text = try numberedLines(alloc, 40);
    defer alloc.free(text);
    var ed = try Editor.initFromText(alloc, text, null);
    defer ed.deinit();
    _ = try keys.feed(&ed, ":25<cr>"); // line index 24
    _ = try keys.feed(&ed, ":23k<cr>");
    try testz.expectEqual(ed.pos().line, 1);
    _ = try keys.feed(&ed, ":10j<cr>");
    try testz.expectEqual(ed.pos().line, 11);
}

pub fn commandLineChdirAndPwdReturnOutcomesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "x", null);
    defer ed.deinit();
    switch (try keys.feed(&ed, ":cd /tmp<cr>")) {
        .chdir => |dir| try testz.expectEqualStr(dir.?, "/tmp"),
        else => try testz.fail(),
    }
    switch (try keys.feed(&ed, ":cd<cr>")) {
        .chdir => |dir| try testz.expectTrue(dir == null),
        else => try testz.fail(),
    }
    switch (try keys.feed(&ed, ":cd -<cr>")) {
        .chdir => |dir| try testz.expectEqualStr(dir.?, "-"),
        else => try testz.fail(),
    }
    switch (try keys.feed(&ed, ":pwd<cr>")) {
        .pwd => {},
        else => try testz.fail(),
    }
}

pub fn commandLineUnknownCommandReportsE492Test(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "x", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, ":nope<cr>");
    try testz.expectTrue(std.mem.startsWith(u8, ed.status.items, "E492:"));
    try testz.expectEqual(ed.mode, .normal);
}

pub fn commandLineSetLinenoChangesTheGutterModeTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "x", null);
    defer ed.deinit();
    try testz.expectEqual(ed.line_numbers, .absolute); // the default

    _ = try keys.feed(&ed, ":set lineno=relative<cr>");
    try testz.expectEqual(ed.line_numbers, .relative);
    try testz.expectEqual(ed.mode, .normal);

    _ = try keys.feed(&ed, ":set lineno=off<cr>");
    try testz.expectEqual(ed.line_numbers, .off);

    // Spaces around the `=` are tolerated.
    _ = try keys.feed(&ed, ":set lineno = absolute<cr>");
    try testz.expectEqual(ed.line_numbers, .absolute);
}

pub fn commandLineSetRejectsUnknownOptionAndValueTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "x", null);
    defer ed.deinit();

    _ = try keys.feed(&ed, ":set spell=on<cr>");
    try testz.expectTrue(std.mem.startsWith(u8, ed.status.items, "E518:"));

    _ = try keys.feed(&ed, ":set lineno=sideways<cr>");
    try testz.expectTrue(std.mem.startsWith(u8, ed.status.items, "E474:"));
    // A bad value leaves the setting as it was.
    try testz.expectEqual(ed.line_numbers, .absolute);
}

pub fn commandLineSetTabOptionsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "x", null);
    defer ed.deinit();
    // The defaults: a 4-cell expanding Tab, space dots shown.
    try testz.expectEqual(ed.tab_width, 4);
    try testz.expectTrue(ed.expand_tab);
    try testz.expectTrue(ed.show_whitespace);

    _ = try keys.feed(&ed, ":set tabwidth=8<cr>");
    try testz.expectEqual(ed.tab_width, 8);
    _ = try keys.feed(&ed, ":set expandtab=off<cr>");
    try testz.expectTrue(!ed.expand_tab);
    _ = try keys.feed(&ed, ":set whitespace=off<cr>");
    try testz.expectTrue(!ed.show_whitespace);
    _ = try keys.feed(&ed, ":set whitespace=on<cr>");
    try testz.expectTrue(ed.show_whitespace);

    // A width outside 1..max is refused and leaves the setting alone.
    _ = try keys.feed(&ed, ":set tabwidth=0<cr>");
    try testz.expectTrue(std.mem.startsWith(u8, ed.status.items, "E474:"));
    try testz.expectEqual(ed.tab_width, 8);
    _ = try keys.feed(&ed, ":set tabwidth=4096<cr>");
    try testz.expectTrue(std.mem.startsWith(u8, ed.status.items, "E474:"));
    try testz.expectEqual(ed.tab_width, 8);

    _ = try keys.feed(&ed, ":set whitespace=sometimes<cr>");
    try testz.expectTrue(std.mem.startsWith(u8, ed.status.items, "E474:"));
    try testz.expectTrue(ed.show_whitespace);
}

// ─── `:` commands in the palette (excommands.zig) ───────────────────────

const excommands = zoe.excommands;

pub fn excommandsThatRunAreAllEditorCommandsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    // Picked from the palette, each of these runs as typed: none may be
    // a name `runCommand` doesn't know.
    for (excommands.commands) |c| {
        if (c.prefill != null) continue;
        var ed = try Editor.initFromText(alloc, "x", null);
        defer ed.deinit();
        _ = try ed.runCommandLine(c.name);
        try testz.expectFalse(std.mem.startsWith(u8, ed.status.items, "E492:"));
        try testz.expectEqual(ed.mode, .normal);
    }
}

/// Every palette row names a command `excommands.defs` runs, prefilled
/// rows included: the first word of what it puts on the `:` line. The
/// two that aren't names (`N`, a line number, and `%s`, a range) are the
/// forms `run` reads before it looks a name up.
pub fn excommandsInThePaletteAllRunTest(_: std.Io, _: std.mem.Allocator) !void {
    for (excommands.commands) |c| {
        const line = c.prefill orelse c.name;
        if (line.len == 0 or line[0] == '%') continue;
        const end = std.mem.indexOfAny(u8, line, " \t") orelse line.len;
        if (excommands.lookup(line[0..end]) == null) {
            std.debug.print("palette row :{s} has no command\n", .{c.name});
            return error.TestUnexpectedResult;
        }
    }
    // And no spelling is claimed twice.
    for (excommands.defs, 0..) |d, i| {
        for (d.names) |n| {
            for (excommands.defs[i + 1 ..]) |other| {
                for (other.names) |m| try testz.expectFalse(std.mem.eql(u8, n, m));
            }
        }
    }
}

/// vim's bare forms work for every switch: `name` on, `noname` off,
/// `name!` flipped, `name?` shown; `name?` shows the others too.
pub fn setSwitchesTakeVimsBareFormsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "x", null);
    defer ed.deinit();
    try testz.expectTrue(ed.expand_tab);
    _ = try keys.feed(&ed, ":set noexpandtab<cr>");
    try testz.expectFalse(ed.expand_tab);
    _ = try keys.feed(&ed, ":set expandtab<cr>");
    try testz.expectTrue(ed.expand_tab);
    _ = try keys.feed(&ed, ":set expandtab!<cr>");
    try testz.expectFalse(ed.expand_tab);
    _ = try keys.feed(&ed, ":set expandtab?<cr>");
    try testz.expectEqualStr(ed.status.items, "noexpandtab");

    _ = try keys.feed(&ed, ":set noautoclose<cr>:set foldcolumn!<cr>");
    try testz.expectFalse(ed.auto_close);
    const fold_was = ed.fold_column;
    _ = try keys.feed(&ed, ":set foldcolumn!<cr>");
    try testz.expectEqual(ed.fold_column, !fold_was);

    // A buffer's switch, under either name.
    _ = try keys.feed(&ed, ":set ro!<cr>");
    try testz.expectTrue(ed.buf.format.read_only);
    _ = try keys.feed(&ed, ":set noreadonly<cr>");
    try testz.expectFalse(ed.buf.format.read_only);

    // The other kinds show their value bare or with `?`, and refuse the
    // switch forms.
    _ = try keys.feed(&ed, ":set tabwidth=6<cr>:set tabwidth<cr>");
    try testz.expectEqualStr(ed.status.items, "tabwidth=6");
    _ = try keys.feed(&ed, ":set lineno?<cr>");
    try testz.expectEqualStr(ed.status.items, "lineno=absolute");
    _ = try keys.feed(&ed, ":set trim?<cr>");
    try testz.expectEqualStr(ed.status.items, "trim=default");
    _ = try keys.feed(&ed, ":set notabwidth<cr>");
    try testz.expectTrue(std.mem.startsWith(u8, ed.status.items, "E474:"));
    _ = try keys.feed(&ed, ":set lineno!<cr>");
    try testz.expectTrue(std.mem.startsWith(u8, ed.status.items, "E474:"));
    try testz.expectEqual(ed.tab_width, 6);

    _ = try keys.feed(&ed, ":set nospell<cr>");
    try testz.expectTrue(std.mem.startsWith(u8, ed.status.items, "E518:"));
    _ = try keys.feed(&ed, ":set spell?<cr>");
    try testz.expectTrue(std.mem.startsWith(u8, ed.status.items, "E518:"));
}

pub fn excommandsMergedWithAnActionAreInThePaletteTest(_: std.Io, _: std.mem.Allocator) !void {
    // A merged row is the action's, so the action has to be listed.
    for (excommands.commands) |c| {
        if (c.action) |a| try testz.expectTrue(a.inPalette());
    }
    try testz.expectEqualStr(excommands.forAction(.closeTab).?, "bd");
    try testz.expectEqualStr(excommands.forAction(.save).?, "w");
    try testz.expectTrue(excommands.forAction(.toggleTree) == null);
}

pub fn excommandsSetRowsNameRealOptionsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    // Each `:set` row's prefill, finished with a value its option takes,
    // runs without vim's unknown-option or bad-value errors.
    var n: usize = 0;
    for (excommands.commands) |c| {
        const pre = c.prefill orelse continue;
        if (!std.mem.startsWith(u8, pre, "set ") or !std.mem.endsWith(u8, pre, "=")) continue;
        n += 1;
        const value = if (std.mem.endsWith(u8, pre, "lineno="))
            "relative"
        else if (std.mem.endsWith(u8, pre, "tabwidth="))
            "4"
        else if (std.mem.endsWith(u8, pre, "ff="))
            "crlf"
        else
            "on";
        const line = try std.fmt.allocPrint(alloc, "{s}{s}", .{ pre, value });
        defer alloc.free(line);
        var ed = try Editor.initFromText(alloc, "x", null);
        defer ed.deinit();
        _ = try ed.runCommandLine(line);
        try testz.expectFalse(std.mem.startsWith(u8, ed.status.items, "E518:"));
        try testz.expectFalse(std.mem.startsWith(u8, ed.status.items, "E474:"));
    }
    try testz.expectEqual(n, 10);
}

pub fn openCommandLineLeavesInsertModeWithTheTextUpTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "abc", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, "A");
    try testz.expectEqual(ed.mode, .insert);
    try ed.openCommandLine("addfolder ");
    try testz.expectEqual(ed.mode, .command);
    try testz.expectEqualStr(ed.cmdline.text(), "addfolder ");
    // The rest typed and run is the command as if typed whole.
    switch (try keys.feed(&ed, "/tmp<cr>")) {
        .add_folder => |dir| try testz.expectEqualStr(dir.?, "/tmp"),
        else => try testz.fail(),
    }
}

/// Ctrl+B is VS Code's sidebar chord, and Ctrl+N stays for when gmux has
/// Ctrl+B as its prefix.
pub fn sidebarToggleHasBothChordsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var km = try actions.Keymaps.initDefaults(alloc, actions.defaults);
    defer km.deinit(alloc);
    try testz.expectEqual(km.lookup(.normal, .b, .{ .ctrl = true }).?, .toggleTree);
    try testz.expectEqual(km.lookup(.normal, .n, .{ .ctrl = true }).?, .toggleTree);
    try testz.expectEqual(km.lookup(.global, .b, .{ .ctrl = true }).?, .toggleTree);
}

/// Ctrl+W is the window prefix, so closing a tab is Ctrl+F4; both it and
/// Ctrl+Shift+N's scratch tab are window-level, so they work from the
/// tree and from insert mode alike.
pub fn tabChordsCloseAndOpenTabsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var km = try actions.Keymaps.initDefaults(alloc, actions.defaults);
    defer km.deinit(alloc);
    try testz.expectEqual(km.lookup(.normal, .F4, .{ .ctrl = true }).?, .closeTab);
    try testz.expectEqual(km.lookup(.insert, .F4, .{ .ctrl = true }).?, .closeTab);
    try testz.expectEqual(km.lookup(.normal, .n, .{ .ctrl = true, .shift = true }).?, .newBuffer);
    try testz.expectEqual(km.lookup(.insert, .n, .{ .ctrl = true, .shift = true }).?, .newBuffer);
    try testz.expectTrue(actions.Action.closeTab.isUi());
    try testz.expectTrue(actions.Action.newBuffer.isUi());
    try testz.expectTrue(actions.Action.closeTab.inPalette());
    try testz.expectTrue(actions.Action.newBuffer.inPalette());
}

/// A bulk close never takes the shown tab, so it can't empty a group.
pub fn tabCloseSetSkipsTheShownTabTest(_: std.Io, _: std.mem.Allocator) !void {
    const L = tabs.CloseSet.left;
    const R = tabs.CloseSet.right;
    const O = tabs.CloseSet.others;
    try testz.expectTrue(L.takes(2, 0) and L.takes(2, 1));
    try testz.expectFalse(L.takes(2, 2) or L.takes(2, 3));
    try testz.expectTrue(R.takes(2, 3));
    try testz.expectFalse(R.takes(2, 2) or R.takes(2, 1));
    try testz.expectTrue(O.takes(2, 0) and O.takes(2, 3));
    try testz.expectFalse(O.takes(2, 2));
}

/// `:tabcloseleft`, `:tabcloseright` and `:tabonly` (vim's `:tabo`), each
/// with a forcing `!`, reach the UI as one outcome; dirtiness is the
/// UI's to check, since only it sees the other tabs.
pub fn tabCloseCommandsParseTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "abc", null);
    defer ed.deinit();
    const cases = [_]struct { cmd: []const u8, which: tabs.CloseSet, force: bool }{
        .{ .cmd = "tabcloseleft", .which = .left, .force = false },
        .{ .cmd = "tabcloseright!", .which = .right, .force = true },
        .{ .cmd = "tabonly", .which = .others, .force = false },
        .{ .cmd = "tabo!", .which = .others, .force = true },
    };
    for (cases) |c| switch (try ed.runCommandLine(c.cmd)) {
        .tabs_close => |tc| {
            try testz.expectEqual(tc.which, c.which);
            try testz.expectEqual(tc.force, c.force);
        },
        else => try testz.fail(),
    };
    try testz.expectTrue(excommands.lookup("tabclose") == null);
    try testz.expectEqualStr(excommands.forAction(.closeOtherTabs).?, "tabonly");
    try testz.expectEqualStr(excommands.forAction(.closeTabsLeft).?, "tabcloseleft");
    try testz.expectTrue(actions.Action.closeTabsRight.isUi());
    try testz.expectTrue(actions.Action.closeOtherTabs.inPalette());
}

pub fn keysConfigRebindsAndUnbindsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var cfg = try parseConf(alloc,
        \\config = { keys = {
        \\  global = { ["ctrl+h"] = false, ["alt+h"] = "toggleHidden" },
        \\  insert = { ["ctrl+d"] = "deleteWordForward", ["ctrl+left"] = false },
        \\  normal = { ["ctrl+q"] = "noSuchAction", ["ctrl+bogus+x"] = "save" },
        \\  nope = { ["ctrl+s"] = "save" },
        \\} }
    );
    defer cfg.deinit();
    // The two bad entries and the unknown table are dropped.
    try testz.expectEqual(cfg.keys.len, 4);

    var km = try actions.Keymaps.initDefaults(alloc, actions.defaults);
    defer km.deinit(alloc);
    try km.apply(alloc, cfg.keys);
    try testz.expectEqual(km.lookup(.normal, .h, .{ .ctrl = true }).?, .none);
    try testz.expectEqual(km.lookup(.normal, .h, .{ .alt = true }).?, .toggleHidden);
    // `false` in a mode table hides the global binding there.
    try testz.expectEqual(km.lookup(.insert, .left, .{ .ctrl = true }).?, .none);
    try testz.expectEqual(km.lookup(.normal, .left, .{ .ctrl = true }).?, .focusLeft);

    // And the editor runs what the table says.
    var ed = try Editor.initFromText(alloc, "foo bar", null);
    defer ed.deinit();
    ed.keymaps = &km;
    _ = try keys.feed(&ed, "i<c-d><esc>");
    try expectText(alloc, ed.buf, "bar");
}

pub fn languagesConfigTakesACommentMarkerTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var cfg = try parseConf(alloc,
        \\config = { languages = {
        \\  { name = "bash", extensions = { ".envrc" }, comment = ";;" },
        \\} }
    );
    defer cfg.deinit();
    try testz.expectEqualStr(syntax.lineCommentFor(cfg.langs, "site.envrc").?, ";;");
}

pub fn languagesConfigTakesFilenameGlobsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var cfg = try parseConf(alloc,
        \\config = { languages = {
        \\  { name = "bash", filenames = { "*.conf", "**/etc/profile.d/*" } },
        \\  { name = "toml", extensions = { ".lock" }, filenames = { "Pipfile" } },
        \\} }
    );
    defer cfg.deinit();
    // A filenames-only entry is kept, and a glob is matched on the
    // basename -- or the whole path once it holds a `/`.
    try testz.expectEqualStr(syntax.languageFor(cfg.langs, "/etc/pacman.conf").?, "bash");
    try testz.expectEqualStr(syntax.languageFor(cfg.langs, "/etc/profile.d/locale").?, "bash");
    try testz.expectEqualStr(syntax.languageFor(cfg.langs, "proj/Pipfile").?, "toml");
    try testz.expectEqualStr(syntax.languageFor(cfg.langs, "Cargo.lock").?, "toml");
    try testz.expectEqual(syntax.languageFor(cfg.langs, "locale"), null);
    // The built-ins are still behind them, with their comment markers.
    try testz.expectEqualStr(syntax.lineCommentFor(cfg.langs, "x.conf").?, "#");
    try testz.expectEqualStr(syntax.languageFor(cfg.langs, "a.zig").?, "zig");
}

pub fn languageForPrefersFilenamesOverExtensionsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    _ = alloc;
    // Built-in dotfiles with no extension to go by.
    try testz.expectEqualStr(syntax.languageFor(&syntax.default_langs, "/home/u/.bashrc").?, "bash");
    try testz.expectEqualStr(syntax.languageFor(&syntax.default_langs, "pkg/PKGBUILD").?, "bash");
    try testz.expectEqual(syntax.languageFor(&syntax.default_langs, "README"), null);

    // A glob anywhere in the list beats an extension earlier in it.
    const langs = [_]syntax.LangDef{
        .{ .name = "json", .extensions = &.{".tmpl"} },
        .{ .name = "bash", .extensions = &.{}, .filenames = &.{"*.sh.tmpl"} },
    } ++ syntax.default_langs;
    try testz.expectEqualStr(syntax.languageFor(&langs, "run.sh.tmpl").?, "bash");
    try testz.expectEqualStr(syntax.languageFor(&langs, "data.tmpl").?, "json");
}

pub fn languageNamesListsEachOnceInOrderTest(_: std.Io, alloc: std.mem.Allocator) !void {
    const langs = [_]syntax.LangDef{
        .{ .name = "nginx", .extensions = &.{".nginx"} },
        .{ .name = "c", .extensions = &.{".ino"} },
    } ++ syntax.default_langs;
    const names = try syntax.languageNames(alloc, &langs);
    defer alloc.free(names);
    try testz.expectEqualStr(names[0], "nginx");
    try testz.expectEqualStr(names[1], "c");
    // The built-in `c` is not listed a second time.
    try testz.expectEqual(names.len, syntax.default_langs.len + 1);
    try testz.expectEqualStr(names[2], "zig");
}

// ─── Hand-set syntax: the commands and the memo ──────────────────────────

pub fn commandLineSyntaxCommandsReturnOutcomesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "x", null);
    defer ed.deinit();
    switch (try keys.feed(&ed, ":syntax<cr>")) {
        .syntax_picker => {},
        else => try testz.fail(),
    }
    switch (try keys.feed(&ed, ":syntax bash<cr>")) {
        .set_syntax => |l| try testz.expectEqualStr(l.?, "bash"),
        else => try testz.fail(),
    }
    switch (try keys.feed(&ed, ":setsyntax<cr>")) {
        .set_syntax => |l| try testz.expectTrue(l == null),
        else => try testz.fail(),
    }
    switch (try keys.feed(&ed, ":set syntax = lua<cr>")) {
        .set_syntax => |l| try testz.expectEqualStr(l.?, "lua"),
        else => try testz.fail(),
    }
    switch (try keys.feed(&ed, ":set ft=<cr>")) {
        .set_syntax => |l| try testz.expectTrue(l == null),
        else => try testz.fail(),
    }
    // Every other option is still the editor's own.
    switch (try keys.feed(&ed, ":set tabwidth=2<cr>")) {
        .none => try testz.expectEqual(ed.tab_width, 2),
        else => try testz.fail(),
    }
}

const syntaxmemo = zoe.syntaxmemo;

pub fn syntaxMemoRoundTripsAndKeepsTheLatestTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var m = try syntaxmemo.Memo.parse(alloc, "bash\t/etc/a.conf\n" ++
        "no tab here\n" ++
        "\t/empty/lang\n" ++
        "lua\t/x/with\ttab\n" ++
        "toml\t/etc/a.conf\n");
    defer m.deinit();
    // The later line for a path wins; malformed lines are skipped; a tab
    // in the path is kept.
    try testz.expectEqual(m.entries.items.len, 2);
    try testz.expectEqualStr(m.get("/etc/a.conf").?, "toml");
    try testz.expectEqualStr(m.get("/x/with\ttab").?, "lua");

    // A newer pick moves to the end; null forgets.
    try m.set("/x/with\ttab", "bash");
    try m.set("/etc/a.conf", null);
    try m.set("/no\nnewline", "bash");
    try testz.expectTrue(m.get("/etc/a.conf") == null);
    try testz.expectTrue(m.get("/no\nnewline") == null);

    const out = try m.serialize(alloc);
    defer alloc.free(out);
    try testz.expectEqualStr(out, "bash\t/x/with\ttab\n");
}

pub fn syntaxMemoDropsTheOldestPastTheCapTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var m = syntaxmemo.Memo.init(alloc);
    defer m.deinit();
    var buf: [32]u8 = undefined;
    for (0..syntaxmemo.max_entries + 2) |i| {
        try m.set(try std.fmt.bufPrint(&buf, "/f{d}", .{i}), "bash");
    }
    try testz.expectEqual(m.entries.items.len, syntaxmemo.max_entries);
    try testz.expectTrue(m.get("/f0") == null);
    try testz.expectTrue(m.get("/f1") == null);
    try testz.expectTrue(m.get("/f2") != null);
}

// ─── :s and ranges ──────────────────────────────────────────────────────

const substitute = zoe.substitute;

pub fn substituteRangeAddressesTest(_: std.Io, _: std.mem.Allocator) !void {
    const ctx: substitute.Context = .{ .current = 4, .last = 9, .visual = .{ .first = 2, .last = 6 } };

    var p = substitute.parseRange("%s/a/b/", ctx);
    try testz.expectEqual(p.range.?.first, 0);
    try testz.expectEqual(p.range.?.last, 9);
    try testz.expectTrue(p.explicit);
    try testz.expectEqualStr(p.rest, "s/a/b/");

    p = substitute.parseRange("3,$s", ctx);
    try testz.expectEqual(p.range.?.first, 2);
    try testz.expectEqual(p.range.?.last, 9);

    p = substitute.parseRange(".,+2", ctx);
    try testz.expectEqual(p.range.?.first, 4);
    try testz.expectEqual(p.range.?.last, 6);
    try testz.expectEqualStr(p.rest, "");

    p = substitute.parseRange("'<,'>s", ctx);
    try testz.expectEqual(p.range.?.first, 2);
    try testz.expectEqual(p.range.?.last, 6);
    try testz.expectTrue(p.explicit);

    // Backwards is turned round; offsets stack; a bare `-` is one.
    p = substitute.parseRange("$-1,2", ctx);
    try testz.expectEqual(p.range.?.first, 1);
    try testz.expectEqual(p.range.?.last, 8);
    p = substitute.parseRange("-", ctx);
    try testz.expectEqual(p.range.?.first, 3);
    try testz.expectFalse(p.explicit);

    // No address: no range, the whole line is the command.
    p = substitute.parseRange("set wrap", ctx);
    try testz.expectEqual(p.range, null);
    try testz.expectEqualStr(p.rest, "set wrap");
}

pub fn substituteRangeErrorsAreKeptNotReturnedTest(_: std.Io, _: std.mem.Allocator) !void {
    const ctx: substitute.Context = .{ .current = 0, .last = 4 };
    var p = substitute.parseRange("1,99s/a/b/", ctx);
    try testz.expectEqual(p.err.?, .invalid_range);
    try testz.expectEqualStr(p.rest, "s/a/b/");
    p = substitute.parseRange("'<,'>s/a/b/", ctx);
    try testz.expectEqual(p.err.?, .mark_not_set);
}

pub fn substituteCommandNameTest(_: std.Io, _: std.mem.Allocator) !void {
    try testz.expectEqualStr(substitute.commandArg("s/a/b/").?, "/a/b/");
    try testz.expectEqualStr(substitute.commandArg("substitute#a#b#").?, "#a#b#");
    try testz.expectEqualStr(substitute.commandArg(" s/a/b/").?, "/a/b/");
    try testz.expectEqualStr(substitute.commandArg("s").?, "");
    try testz.expectEqual(substitute.commandArg("set"), null);
    try testz.expectEqual(substitute.commandArg("sp"), null);
    try testz.expectEqual(substitute.commandArg("split"), null);
    try testz.expectEqual(substitute.commandArg("shell"), null);
}

pub fn substituteParsesEscapesAndFlagsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var c = try substitute.parse(alloc, "/a\\/b\\n/x\\/y/gI");
    defer c.deinit(alloc);
    try testz.expectEqualStr(c.pat, "a/b\n");
    try testz.expectEqualStr(c.rep, "x\\/y");
    try testz.expectTrue(c.global);
    try testz.expectEqual(c.case, .exact);

    // No closing delimiter: the replacement runs to the end, or is empty.
    var d = try substitute.parse(alloc, "#foo#bar");
    defer d.deinit(alloc);
    try testz.expectEqualStr(d.rep, "bar");
    var e = try substitute.parse(alloc, "/foo");
    defer e.deinit(alloc);
    try testz.expectEqualStr(e.rep, "");

    try testz.expectError(substitute.parse(alloc, "/a/b/gc"), error.TrailingCharacters);
    try testz.expectError(substitute.parse(alloc, "xaxbx"), error.BadDelimiter);
}

pub fn substituteExpandsAmpersandAndEscapesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try substitute.expand(alloc, &out, "[&] \\& \\\\ \\/ \\r\\t \\q", '/', "hit");
    try testz.expectEqualStr(out.items, "[hit] & \\ / \n\t \\q");
}

pub fn editorSubstituteCurrentLineFirstMatchTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try expectEdit(alloc, "aa aa\naa", ":s/aa/b/<cr>", "b aa\naa");
    try expectEdit(alloc, "aa aa\naa", ":s/aa/b/g<cr>", "b b\naa");
    try expectEdit(alloc, "aa aa\naa", ":%s/aa/b/g<cr>", "b b\nb");
    // `&` is the match; smartcase finds both cases.
    try expectEdit(alloc, "Foo foo", ":s/foo/<lt>&>/g<cr>", "<Foo> <foo>");
}

pub fn editorSubstituteRangesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try expectEdit(alloc, "x\nx\nx\nx", ":2,3s/x/y/<cr>", "x\ny\ny\nx");
    try expectEdit(alloc, "x\nx\nx\nx", "j:.,$s/x/y/<cr>", "x\ny\ny\ny");
    // From visual mode the line starts with `'<,'>`.
    try expectEdit(alloc, "x\nx\nx\nx", "jVj:s/x/y/<cr>", "x\ny\ny\nx");
}

pub fn editorSubstituteNewlinesTest(_: std.Io, alloc: std.mem.Allocator) !void {
    // `\r` splits a line; `\n` in the pattern joins them.
    try expectEdit(alloc, "a,b,c", ":s/,/\\r/g<cr>", "a\nb\nc");
    try expectEdit(alloc, "a\nb\nc", ":%s/\\n/+/g<cr>", "a+b+c");
}

pub fn editorSubstituteIsOneUndoStepTest(_: std.Io, alloc: std.mem.Allocator) !void {
    try expectEdit(alloc, "a\na\na", ":%s/a/b/<cr>u", "a\na\na");
}

pub fn editorSubstituteReportsAndRepeatsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "one two\none\nthree", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, ":%s/one/1/<cr>");
    try testz.expectEqualStr(ed.status.items, "2 substitutions on 2 lines");
    // The cursor ends on the last line changed.
    try testz.expectEqual(ed.buf.lineAt(ed.cursor), 1);

    _ = try keys.feed(&ed, ":s/nope/x/<cr>");
    try testz.expectEqualStr(ed.status.items, "E486: Pattern not found: nope");

    // A bare `:s` repeats the last one; an empty pattern is the search's.
    try ed.loadText("one\none", null);
    _ = try keys.feed(&ed, ":%s/one/1/<cr>");
    try ed.loadText("one\none", null);
    _ = try keys.feed(&ed, "j:s<cr>");
    try expectText(alloc, ed.buf, "one\n1");
    _ = try keys.feed(&ed, "/one<cr>:%s//2/<cr>");
    try expectText(alloc, ed.buf, "2\n1");
}

pub fn editorSubstituteRangeErrorsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "a\nb", null);
    defer ed.deinit();
    _ = try keys.feed(&ed, ":1,9s/a/b/<cr>");
    try testz.expectEqualStr(ed.status.items, "E16: Invalid range");
    _ = try keys.feed(&ed, ":'<lt>,'>s/a/b/<cr>");
    try testz.expectEqualStr(ed.status.items, "E20: Mark not set");
    // A plain out-of-range line jump still clamps, as before.
    _ = try keys.feed(&ed, ":99<cr>");
    try testz.expectEqual(ed.buf.lineAt(ed.cursor), 1);
    try expectText(alloc, ed.buf, "a\nb");
}

// ─── :wa / :qa / :wqa ───────────────────────────────────────────────────

pub fn allBufferCommandsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var ed = try Editor.initFromText(alloc, "x", null);
    defer ed.deinit();
    // Modified: `:qa` still gets through -- the UI checks every buffer.
    _ = try keys.feed(&ed, "iy<esc>");

    for ([_][]const u8{ ":wa<cr>", ":wall<cr>" }) |s| switch (try keys.feed(&ed, s)) {
        .write_all => {},
        else => try testz.fail(),
    };
    for ([_][]const u8{ ":qa<cr>", ":qall<cr>", ":quitall<cr>" }) |s| switch (try keys.feed(&ed, s)) {
        .quit_all => |q| try testz.expectFalse(q.force),
        else => try testz.fail(),
    };
    switch (try keys.feed(&ed, ":qa!<cr>")) {
        .quit_all => |q| try testz.expectTrue(q.force),
        else => try testz.fail(),
    }
    for ([_][]const u8{ ":wqa<cr>", ":wqall<cr>", ":xa<cr>", ":xall<cr>" }) |s| switch (try keys.feed(&ed, s)) {
        .write_quit_all => {},
        else => try testz.fail(),
    };
}
