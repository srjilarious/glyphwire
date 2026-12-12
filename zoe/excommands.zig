// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! zoe's `:` commands: what runs them (`run`, over the `defs` table) and
//! the rows the command palette lists for them (`commands`,
//! `paletteglue.open`), so everything typed on the statusline can be
//! found by name too: "Add Folder to Workspace" is `:addfolder`.
//!
//! `run` reads a line the way vim does: a range in front of `:s`, a line
//! number or address, a count and a motion (`:23k`), and otherwise a
//! command name, which is looked up in `defs` by any of its spellings.
//! A command does nothing to the filesystem or the other buffers itself:
//! it returns an `Outcome` for `zoe/ui.zig` to carry out. `:set`'s options
//! have a table of their own (`setoptions.zig`).
//!
//! Every palette row's command must be in `defs`, which a test holds
//! (`zoe_commands_tests.zig`, `excommandsInThePaletteAllRunTest`), so a
//! command can't be added to one list and not the other.
//!
//! A command that does what an `Action` does (`:bd` and `closeTab`) is
//! one palette row, the action's, with its `:` form shown beside the
//! chord. The rest are rows of their own: picked, one that needs an
//! argument puts the `:` line up holding `name ` for it (the Tab path
//! popup and Up's history then work as usual); one that doesn't runs
//! straight away.

const std = @import("std");
const Action = @import("actions.zig").Action;
const editor = @import("editor.zig");
const motion = @import("motion.zig");
const substitute = @import("substitute.zig");
const setoptions = @import("setoptions.zig");
const tabs = @import("tabs.zig");
const Editor = editor.Editor;
const Outcome = editor.Outcome;

pub const ExCommand = struct {
    /// What the palette shows after the `:`, and what it matches a query
    /// against. The spelling people type, not always vim's long one.
    name: []const u8,
    /// The palette's row label. Unused when `action` is set: the row is
    /// the action's, under the action's label.
    label: []const u8,
    /// The action this is the `:` form of, or null for a row of its own.
    action: ?Action = null,
    /// Picked from the palette, the `:` line is put up holding this and
    /// waits for the rest, rather than running `name`. Null runs it.
    prefill: ?[]const u8 = null,
};

pub const commands = [_]ExCommand{
    .{ .name = "w", .label = "Save", .action = .save },
    .{ .name = "saveas", .label = "", .action = .saveAs },
    .{ .name = "w", .label = "Save As by Path", .prefill = "w " },
    .{ .name = "w!", .label = "Save Read-Only File Anyway" },
    .{ .name = "wa", .label = "Save All" },
    .{ .name = "wq", .label = "Save and Quit" },
    .{ .name = "wqa", .label = "Save All and Quit" },
    .{ .name = "q", .label = "Quit" },
    .{ .name = "q!", .label = "Quit Without Saving" },
    .{ .name = "qa!", .label = "Quit Discarding All Changes" },
    .{ .name = "open", .label = "", .action = .openFile },
    .{ .name = "e", .label = "Open File by Path", .prefill = "e " },
    .{ .name = "view", .label = "Open File Read-Only", .prefill = "view " },
    .{ .name = "e!", .label = "Revert to Saved" },
    .{ .name = "enew", .label = "", .action = .newBuffer },
    .{ .name = "bn", .label = "", .action = .nextTab },
    .{ .name = "bp", .label = "", .action = .prevTab },
    .{ .name = "bd", .label = "", .action = .closeTab },
    .{ .name = "bd!", .label = "Close Tab Discarding Changes" },
    .{ .name = "tabcloseleft", .label = "", .action = .closeTabsLeft },
    .{ .name = "tabcloseright", .label = "", .action = .closeTabsRight },
    .{ .name = "tabonly", .label = "", .action = .closeOtherTabs },
    .{ .name = "tabcloseleft!", .label = "Close Tabs to the Left Discarding Changes" },
    .{ .name = "tabcloseright!", .label = "Close Tabs to the Right Discarding Changes" },
    .{ .name = "tabonly!", .label = "Close Other Tabs Discarding Changes" },
    .{ .name = "vsplit", .label = "Split Group Right" },
    .{ .name = "split", .label = "Split Group Down" },
    .{ .name = "close", .label = "Close Group" },
    .{ .name = "zoom", .label = "", .action = .zoomGroup },
    .{ .name = "N", .label = "Go to Line", .prefill = "" },
    .{ .name = "%s", .label = "Substitute in File", .prefill = "%s/" },
    .{ .name = "grep", .label = "", .action = .findInFiles },
    .{ .name = "noh", .label = "Clear Search Highlight" },
    .{ .name = "set", .label = "Set Option", .prefill = "set " },
    // `:set`'s options one row each, so they can be found by what they
    // do; each waits on the `:` line for its value. Wrap is the
    // `toggleWordWrap` action's row.
    .{ .name = "set lineno", .label = "Set Line Numbers (off, absolute, relative)", .prefill = "set lineno=" },
    .{ .name = "set tabwidth", .label = "Set Tab Width", .prefill = "set tabwidth=" },
    .{ .name = "set expandtab", .label = "Set Indent with Spaces (on, off)", .prefill = "set expandtab=" },
    .{ .name = "set whitespace", .label = "Set Show Whitespace (on, off)", .prefill = "set whitespace=" },
    .{ .name = "set autoindent", .label = "Set Auto Indent (on, off)", .prefill = "set autoindent=" },
    .{ .name = "set autoclose", .label = "Set Auto Close Brackets (on, off)", .prefill = "set autoclose=" },
    .{ .name = "set foldcolumn", .label = "Set Fold Column (on, off)", .prefill = "set foldcolumn=" },
    // This buffer's file only, not the session.
    .{ .name = "set ff", .label = "Convert Line Endings (lf, crlf)", .prefill = "set ff=" },
    .{ .name = "set ro", .label = "Make Buffer Read-Only" },
    .{ .name = "set noro", .label = "Make Buffer Editable" },
    .{ .name = "set trim", .label = "Set Trim Trailing Whitespace on Save (on, off, default)", .prefill = "set trim=" },
    .{ .name = "set finalnewline", .label = "Set Final Newline on Save (on, off, default)", .prefill = "set finalnewline=" },
    .{ .name = "cd", .label = "Change Directory", .prefill = "cd " },
    .{ .name = "pwd", .label = "Show Working Directory" },
    .{ .name = "addfolder", .label = "", .action = .addFolder },
    .{ .name = "addfolder", .label = "Add Folder to Workspace by Path", .prefill = "addfolder " },
    .{ .name = "rmfolder", .label = "Remove Folder from Workspace", .prefill = "rmfolder " },
    .{ .name = "wssave", .label = "Save Workspace" },
    .{ .name = "wssave", .label = "Save Workspace As", .prefill = "wssave " },
    .{ .name = "wsopen", .label = "", .action = .openWorkspace },
    .{ .name = "wsopen", .label = "Open Workspace by Path", .prefill = "wsopen " },
    .{ .name = "wsopen!", .label = "Open Workspace Discarding Changes", .prefill = "wsopen! " },
    .{ .name = "themes", .label = "", .action = .selectTheme },
    .{ .name = "theme", .label = "Change Theme by Name", .prefill = "theme " },
    .{ .name = "theme window", .label = "Follow the Window's Theme" },
    .{ .name = "theme config", .label = "Use zoe.conf.lua's Theme" },
    .{ .name = "syntax", .label = "", .action = .selectSyntax },
    .{ .name = "setsyntax", .label = "Change Syntax Language by Name", .prefill = "setsyntax " },
    .{ .name = "setsyntax", .label = "Detect Syntax Language from File Name" },
    .{ .name = "shell", .label = "Move Shell Panel", .prefill = "shell " },
    .{ .name = "lsp", .label = "Language Server Status" },
    .{ .name = "lsp restart", .label = "Restart Language Servers" },
    .{ .name = "diag", .label = "List Diagnostics" },
    .{ .name = "extensions", .label = "", .action = .listExtensions },
    .{ .name = "recover", .label = "Recover Backup" },
};

/// The `:` form of `action`, if it has one.
pub fn forAction(action: Action) ?[]const u8 {
    for (commands) |c| {
        if (c.action == action) return c.name;
    }
    return null;
}

// ── Running a line ──────────────────────────────────────────────────────

/// One `:` command.
pub const Def = struct {
    /// Every spelling, vim's short and long ones and the `!` form where
    /// that runs the same code.
    names: []const []const u8,
    /// Runs it. `name` is the spelling typed (for the forms that look at
    /// their `!`), `arg` what followed it, trimmed, null when nothing did;
    /// it borrows `Editor.cmd_arg`, like the `Outcome` that carries it.
    run: *const fn (ed: *Editor, name: []const u8, arg: ?[]const u8) Outcome,
};

/// The `Def` with `name` among its spellings.
pub fn lookup(name: []const u8) ?*const Def {
    for (&defs) |*d| {
        for (d.names) |n| {
            if (std.mem.eql(u8, n, name)) return d;
        }
    }
    return null;
}

/// Runs `line` (the `:` line, without the colon) on `ed`.
pub fn run(ed: *Editor, line_in: []const u8) !Outcome {
    const line = std.mem.trim(u8, line_in, " \t");
    if (line.len == 0) return .none;

    // A line range in front of `:s` (`:%s`, `:'<,'>s`, `:5,$s`), or
    // standing alone as a jump to its last line (`:'<,'>`). A range in
    // front of anything else is left to the forms below, which read
    // `:42` and `:+3` their own way.
    const parsed = substitute.parseRange(line, ed.rangeContext());
    const sub_arg = substitute.commandArg(parsed.rest);
    if (sub_arg != null or (parsed.explicit and parsed.rest.len == 0)) {
        if (parsed.err) |e| {
            switch (e) {
                .invalid_range => ed.setStatus("E16: Invalid range", .{}),
                .mark_not_set => ed.setStatus("E20: Mark not set", .{}),
            }
            return .none;
        }
        if (sub_arg) |arg| {
            try ed.substituteCommand(parsed.range, arg);
        } else {
            ed.moveTo(motion.gotoLine(ed.buf, parsed.range.?.last), true);
        }
        return .none;
    }

    // `:42` -- jump to a line.
    if (allDigits(line)) {
        const n = std.fmt.parseInt(usize, line, 10) catch return .none;
        ed.moveTo(motion.gotoLine(ed.buf, if (n == 0) 0 else n - 1), true);
        return .none;
    }

    // `:$`, `:.`, `:+N`, `:-N`, and `:{count}{motion}` (`:23k`) -- a line
    // address or a normal-mode motion typed on the `:` line.
    if (ed.commandLineJump(line)) return .none;

    const name_end = std.mem.indexOfAny(u8, line, " \t") orelse line.len;
    const name = line[0..name_end];
    const arg = std.mem.trim(u8, line[name_end..], " \t");

    // Copied: `line` is the `:` line's own text, cleared once this
    // returns, and the `Outcome` outlives that.
    ed.cmd_arg.clearRetainingCapacity();
    try ed.cmd_arg.appendSlice(ed.alloc, arg);
    const arg_opt: ?[]const u8 = if (ed.cmd_arg.items.len == 0) null else ed.cmd_arg.items;

    const def = lookup(name) orelse {
        ed.setStatus("E492: Not an editor command: {s}", .{name});
        return .none;
    };
    return def.run(ed, name, arg_opt);
}

/// Whether `name` ends in `!`.
fn forced(name: []const u8) bool {
    return std.mem.endsWith(u8, name, "!");
}

/// E37, for the forms that would abandon unsaved changes without their
/// `!`.
fn refuseUnsaved(ed: *Editor) Outcome {
    ed.setStatus("E37: No write since last change (add ! to override)", .{});
    return .none;
}

pub const defs = [_]Def{
    // `:noh` -- drop the search highlight, keeping the pattern so `n`
    // still works. vim spells it `:nohlsearch`; both are here because
    // nobody types the long one.
    .{ .names = &.{ "noh", "nohl", "nohlsearch" }, .run = struct {
        fn f(ed: *Editor, _: []const u8, _: ?[]const u8) Outcome {
            ed.search_hl = false;
            ed.search_match = null;
            return .none;
        }
    }.f },
    .{ .names = &.{ "cd", "chdir" }, .run = struct {
        fn f(_: *Editor, _: []const u8, arg: ?[]const u8) Outcome {
            return .{ .chdir = arg };
        }
    }.f },
    .{ .names = &.{"pwd"}, .run = struct {
        fn f(_: *Editor, _: []const u8, _: ?[]const u8) Outcome {
            return .pwd;
        }
    }.f },
    // The bare forms of these, and `:open` / `:saveas`, put up the file
    // dialog to pick what was left out.
    .{ .names = &.{"addfolder"}, .run = struct {
        fn f(_: *Editor, _: []const u8, arg: ?[]const u8) Outcome {
            return if (arg) |a| .{ .add_folder = a } else .{ .file_dialog = .{ .kind = .add_folder } };
        }
    }.f },
    .{ .names = &.{"rmfolder"}, .run = struct {
        fn f(_: *Editor, _: []const u8, arg: ?[]const u8) Outcome {
            return .{ .remove_folder = arg };
        }
    }.f },
    .{ .names = &.{"wssave"}, .run = struct {
        fn f(_: *Editor, _: []const u8, arg: ?[]const u8) Outcome {
            return .{ .ws_save = arg };
        }
    }.f },
    .{ .names = &.{ "wsopen", "wsopen!" }, .run = struct {
        fn f(_: *Editor, name: []const u8, arg: ?[]const u8) Outcome {
            const force = forced(name);
            return if (arg) |a| .{ .ws_open = .{ .path = a, .force = force } } else .{ .file_dialog = .{ .kind = .open_workspace, .force = force } };
        }
    }.f },
    // `:open <path>` is `:e <path>`; bare, it asks which.
    .{ .names = &.{ "open", "o" }, .run = struct {
        fn f(_: *Editor, _: []const u8, arg: ?[]const u8) Outcome {
            return if (arg) |a| .{ .edit = a } else .{ .file_dialog = .{ .kind = .open_file } };
        }
    }.f },
    // `:saveas <path>` is `:w <path>`; bare, it asks where.
    .{ .names = &.{ "saveas", "sav" }, .run = struct {
        fn f(_: *Editor, _: []const u8, arg: ?[]const u8) Outcome {
            return if (arg) |a| .{ .write = .{ .path = a, .force = false } } else .{ .file_dialog = .{ .kind = .save_as } };
        }
    }.f },
    .{ .names = &.{ "set", "se" }, .run = struct {
        fn f(ed: *Editor, _: []const u8, arg: ?[]const u8) Outcome {
            // The one option that is the UI's: which language the buffer
            // is in. Empty after the `=` goes back to auto.
            if (setoptions.syntaxValue(arg)) |val| return .{ .set_syntax = if (val.len == 0) null else val };
            setoptions.apply(ed, arg);
            return .none;
        }
    }.f },
    // `:syntax` alone is the picker, `:syntax <name>` sets it, and
    // `:setsyntax` is the same set with a bare form for auto.
    .{ .names = &.{ "syntax", "syn" }, .run = struct {
        fn f(_: *Editor, _: []const u8, arg: ?[]const u8) Outcome {
            return if (arg) |a| .{ .set_syntax = a } else .syntax_picker;
        }
    }.f },
    .{ .names = &.{"setsyntax"}, .run = struct {
        fn f(_: *Editor, _: []const u8, arg: ?[]const u8) Outcome {
            return .{ .set_syntax = arg };
        }
    }.f },
    // A read-only buffer is only written with the `!` form -- vim's E45
    // -- and then only if the file itself is writable. A `:w <other
    // name>` is a copy, not a change to this file, and is let through.
    .{ .names = &.{ "w", "write" }, .run = struct {
        fn f(ed: *Editor, _: []const u8, arg: ?[]const u8) Outcome {
            if (arg == null and ed.refuseReadOnlyWrite()) return .none;
            return .{ .write = .{ .path = arg, .force = false } };
        }
    }.f },
    .{ .names = &.{ "w!", "write!" }, .run = struct {
        fn f(_: *Editor, _: []const u8, arg: ?[]const u8) Outcome {
            return .{ .write = .{ .path = arg, .force = true } };
        }
    }.f },
    // The all-buffer forms. Only the UI sees every buffer, so these just
    // name what was asked; the E37 / E45 checks are its.
    .{ .names = &.{ "wa", "wall" }, .run = struct {
        fn f(_: *Editor, _: []const u8, _: ?[]const u8) Outcome {
            return .write_all;
        }
    }.f },
    .{ .names = &.{ "qa", "qall", "quitall", "qa!", "qall!", "quitall!" }, .run = struct {
        fn f(_: *Editor, name: []const u8, _: ?[]const u8) Outcome {
            return .{ .quit_all = .{ .force = forced(name) } };
        }
    }.f },
    .{ .names = &.{ "wqa", "wqall", "xa", "xall" }, .run = struct {
        fn f(_: *Editor, _: []const u8, _: ?[]const u8) Outcome {
            return .write_quit_all;
        }
    }.f },
    .{ .names = &.{ "grep", "gr" }, .run = struct {
        fn f(_: *Editor, _: []const u8, arg: ?[]const u8) Outcome {
            return .{ .grep = arg };
        }
    }.f },
    // `:view <path>` is `:e <path>` opening the file read-only; a bare
    // `:view` makes this buffer read-only.
    .{ .names = &.{ "view", "vie" }, .run = struct {
        fn f(ed: *Editor, _: []const u8, arg: ?[]const u8) Outcome {
            const a = arg orelse {
                ed.buf.format.read_only = true;
                ed.setStatus("read-only", .{});
                return .none;
            };
            return .{ .view = a };
        }
    }.f },
    // A *bare* `:e` re-reads this buffer from disk and throws away
    // unsaved changes, so it needs the same guard `:q` has. `:e <path>`
    // opens another buffer in another tab and abandons nothing.
    .{ .names = &.{ "e", "edit" }, .run = struct {
        fn f(ed: *Editor, _: []const u8, arg: ?[]const u8) Outcome {
            if (arg == null and ed.buf.dirty) return refuseUnsaved(ed);
            return .{ .edit = arg };
        }
    }.f },
    .{ .names = &.{ "e!", "edit!" }, .run = struct {
        fn f(_: *Editor, _: []const u8, arg: ?[]const u8) Outcome {
            return .{ .edit = arg };
        }
    }.f },
    .{ .names = &.{ "bn", "bnext" }, .run = struct {
        fn f(_: *Editor, _: []const u8, _: ?[]const u8) Outcome {
            return .{ .buffer_step = .{ .forward = true } };
        }
    }.f },
    .{ .names = &.{ "bp", "bprev", "bprevious" }, .run = struct {
        fn f(_: *Editor, _: []const u8, _: ?[]const u8) Outcome {
            return .{ .buffer_step = .{ .forward = false } };
        }
    }.f },
    .{ .names = &.{ "ene", "enew" }, .run = struct {
        fn f(_: *Editor, _: []const u8, _: ?[]const u8) Outcome {
            return .buffer_new;
        }
    }.f },
    .{ .names = &.{ "bd", "bdelete" }, .run = struct {
        fn f(ed: *Editor, _: []const u8, _: ?[]const u8) Outcome {
            if (ed.buf.dirty) return refuseUnsaved(ed);
            return .{ .buffer_close = .{ .force = false } };
        }
    }.f },
    .{ .names = &.{ "bd!", "bdelete!" }, .run = struct {
        fn f(_: *Editor, _: []const u8, _: ?[]const u8) Outcome {
            return .{ .buffer_close = .{ .force = true } };
        }
    }.f },
    // The tab-closing commands, each with a `!` form. Only the UI sees
    // the other buffers, so it does their E37 check.
    .{ .names = &.{ "tabcloseleft", "tabcloseleft!" }, .run = struct {
        fn f(_: *Editor, name: []const u8, _: ?[]const u8) Outcome {
            return tabsClose(.left, name);
        }
    }.f },
    .{ .names = &.{ "tabcloseright", "tabcloseright!" }, .run = struct {
        fn f(_: *Editor, name: []const u8, _: ?[]const u8) Outcome {
            return tabsClose(.right, name);
        }
    }.f },
    .{ .names = &.{ "tabo", "tabonly", "tabo!", "tabonly!" }, .run = struct {
        fn f(_: *Editor, name: []const u8, _: ?[]const u8) Outcome {
            return tabsClose(.others, name);
        }
    }.f },
    .{ .names = &.{ "vs", "vsp", "vsplit" }, .run = struct {
        fn f(_: *Editor, _: []const u8, arg: ?[]const u8) Outcome {
            return .{ .split = .{ .vertical = true, .path = arg } };
        }
    }.f },
    .{ .names = &.{ "sp", "split" }, .run = struct {
        fn f(_: *Editor, _: []const u8, arg: ?[]const u8) Outcome {
            return .{ .split = .{ .vertical = false, .path = arg } };
        }
    }.f },
    .{ .names = &.{ "clo", "close" }, .run = struct {
        fn f(_: *Editor, _: []const u8, _: ?[]const u8) Outcome {
            return .close_group;
        }
    }.f },
    .{ .names = &.{"zoom"}, .run = struct {
        fn f(_: *Editor, _: []const u8, _: ?[]const u8) Outcome {
            return .zoom_group;
        }
    }.f },
    // `:lsp` reports which language servers are attached; `:lsp restart`
    // brings back one that crashed. The editor core knows about neither,
    // so both are just relayed (see `Outcome.lsp_status`).
    .{ .names = &.{"lsp"}, .run = struct {
        fn f(_: *Editor, _: []const u8, arg: ?[]const u8) Outcome {
            return .{ .lsp_status = arg };
        }
    }.f },
    .{ .names = &.{ "diag", "diagnostics" }, .run = struct {
        fn f(_: *Editor, _: []const u8, _: ?[]const u8) Outcome {
            return .diag_list;
        }
    }.f },
    .{ .names = &.{"extensions"}, .run = struct {
        fn f(_: *Editor, _: []const u8, _: ?[]const u8) Outcome {
            return .extensions_list;
        }
    }.f },
    .{ .names = &.{"themes"}, .run = struct {
        fn f(_: *Editor, _: []const u8, _: ?[]const u8) Outcome {
            return .theme_picker;
        }
    }.f },
    .{ .names = &.{"recover"}, .run = struct {
        fn f(_: *Editor, _: []const u8, _: ?[]const u8) Outcome {
            return .recover;
        }
    }.f },
    .{ .names = &.{ "theme", "colo", "colorscheme" }, .run = struct {
        fn f(_: *Editor, _: []const u8, arg: ?[]const u8) Outcome {
            return .{ .theme = arg };
        }
    }.f },
    .{ .names = &.{"shell"}, .run = struct {
        fn f(_: *Editor, _: []const u8, arg: ?[]const u8) Outcome {
            return .{ .shell_position = arg };
        }
    }.f },
    .{ .names = &.{ "wq", "x" }, .run = struct {
        fn f(ed: *Editor, _: []const u8, arg: ?[]const u8) Outcome {
            // Nothing to write in an untouched read-only buffer: it is a
            // plain `:q`.
            if (arg == null and ed.buf.format.read_only and !ed.buf.dirty) return .{ .quit = .{ .force = false } };
            if (arg == null and ed.refuseReadOnlyWrite()) return .none;
            return .{ .write_quit = .{ .path = arg, .force = false } };
        }
    }.f },
    .{ .names = &.{ "wq!", "x!" }, .run = struct {
        fn f(_: *Editor, _: []const u8, arg: ?[]const u8) Outcome {
            return .{ .write_quit = .{ .path = arg, .force = true } };
        }
    }.f },
    .{ .names = &.{ "q", "quit" }, .run = struct {
        fn f(ed: *Editor, _: []const u8, _: ?[]const u8) Outcome {
            if (ed.buf.dirty and !ed.hot_exit) return refuseUnsaved(ed);
            return .{ .quit = .{ .force = false } };
        }
    }.f },
    .{ .names = &.{ "q!", "quit!" }, .run = struct {
        fn f(_: *Editor, _: []const u8, _: ?[]const u8) Outcome {
            return .{ .quit = .{ .force = true } };
        }
    }.f },
};

fn tabsClose(which: tabs.CloseSet, name: []const u8) Outcome {
    return .{ .tabs_close = .{ .which = which, .force = forced(name) } };
}

fn allDigits(s: []const u8) bool {
    for (s) |c| {
        if (!std.ascii.isDigit(c)) return false;
    }
    return s.len > 0;
}
