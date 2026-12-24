// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: MPL-2.0

const std = @import("std");
const glyphwire = @import("glyphwire");
const applib = @import("applib");

const app_mod = @import("app.zig");
const commands = @import("commands.zig");
const config = @import("config.zig");
const modal_list = @import("modal_list.zig");

const App = app_mod.App;
const Engine = app_mod.Engine;
const Command = commands.Command;

/// The host's command palette: its own commands (`commands.zig`),
/// searched by typing and run with Enter, opened by a host-owned chord
/// (`host.conf.lua`'s `command_palette_key`, Super+Shift+P by default).
///
/// It is the palette programs open on Ctrl+Shift+P, for what belongs to
/// the window rather than to any program in it: the same model
/// (`applib.palette.List`) and keys (`applib.popupframe.applyKey`), so it
/// matches, ranks recent commands first and moves the same way. Those
/// draw through a client; this is drawn by `overlays.drawListDialog`
/// from `view`, like the host's other dialogs, and unlike them it is
/// placed in the window, not the focused pane, since a small pane could
/// not show it.
pub const CommandPalette = struct {
    app: *App,
    /// Null disables the palette entirely.
    chord: ?config.Chord = config.command_palette_default,

    /// Non-null exactly while the palette is open.
    list: ?applib.palette.List = null,
    /// What the list was built from, for the toggles' "(on)" tags.
    state: commands.State = .{},
    /// Commands run from the palette this session, newest first.
    recent: applib.palette.Recent = .{},
    /// The focused pane when it opened: its window is the one showing it.
    pane: glyphwire.PaneHandle = glyphwire.root_pane_handle,
    /// The dialog's width, from the widest command: it doesn't change as
    /// typing narrows the list.
    cols: usize = 0,
    /// As `Switcher.consumed`: this frame's presses are the palette's.
    consumed: bool = false,
    row_buf: [commands.count]modal_list.Row = undefined,

    const empty_rows = [_]modal_list.Row{.{ .text = "", .tag = "No matching commands" }};

    pub fn deinit(self: *CommandPalette) void {
        if (self.list) |*l| l.deinit();
        self.list = null;
    }

    pub fn isOpen(self: *const CommandPalette) bool {
        return self.list != null;
    }

    /// Runs once per frame, before any key reaches the wire. Returns
    /// `consumed`.
    pub fn handleKeys(self: *CommandPalette, eng: *Engine) bool {
        self.consumed = self.step(eng) catch |err| blk: {
            std.log.err("glyphwire-host: command palette failed: {t}", .{err});
            self.close();
            break :blk true;
        };
        return self.consumed;
    }

    fn step(self: *CommandPalette, eng: *Engine) !bool {
        const kb = &eng.inputs.keyboard;
        const chord_hit = if (self.chord) |c|
            kb.pressed(c.key) and c.matches(kb.ctrl(), kb.alt(), kb.shift(), kb.super())
        else
            false;

        if (self.list == null) {
            if (!chord_hit) return false;
            try self.open(eng);
            return true;
        }
        if (chord_hit) {
            self.close();
            return true;
        }
        self.keepPane();

        const list = &self.list.?;
        // Text before keys, so a character and an Enter landing in one
        // tick run what was typed. Not with Super down: that is the
        // opening chord still held, not typing.
        if (!kb.super()) {
            var buf: [256]u8 = undefined;
            const n = kb.text(&buf);
            const typed = if (n > 0) buf[0..n] else kb.textRepeated();
            if (typed.len > 0 and try list.query.insert(self.app.alloc, typed)) {
                try list.refilter();
                self.app.invalidate();
            }
        }

        const mods: glyphwire.Mods = .{ .ctrl = kb.ctrl(), .alt = kb.alt(), .shift = kb.shift(), .super = kb.super() };
        for (std.enums.values(app_mod.Key)) |key| {
            const pressed = kb.pressed(key);
            if (!pressed and !kb.repeated(key)) continue;
            switch (try applib.popupframe.applyKey(list, key, mods, commands.count)) {
                .none => {},
                .changed => self.app.invalidate(),
                // A held key moves and edits, but only a press closes or
                // runs.
                .cancel => if (pressed) {
                    self.close();
                    return true;
                },
                .accept => if (pressed) {
                    const picked = list.selected() orelse continue;
                    const cmd: Command = @enumFromInt(picked.id);
                    self.recent.note(picked.id);
                    // Closed first: the command may open another dialog.
                    self.close();
                    self.run(eng, cmd);
                    return true;
                },
            }
        }
        return true;
    }

    fn open(self: *CommandPalette, eng: *Engine) !void {
        const app = self.app;
        self.state = .{
            .context_switcher = app.switcher.chord,
            .theme_switcher = app.theme_switcher.chord,
            .fullscreen = app.fullscreen_chord,
            .dimming_on = app.renderer.pane_dim.dims(),
            .fullscreen_on = eng.window.isFullscreen(),
            .profiling = app.profiler.active(),
            .hud_on = app.profiler.hud_visible,
            .forced_redraw_on = app.profiler.force_redraw,
        };
        self.pane = self.focusedPane();

        var list = try commands.buildList(app.alloc, self.state);
        errdefer list.deinit();
        list.recent = self.recent;
        try list.refilter();
        // Every command matches an empty query, so this is the widest it
        // gets.
        self.cols = modal_list.width(self.rows(&list));
        self.list = list;
        // The chord's own key is still down; it must not go on to type.
        eng.inputs.keyboard.cancelRepeats();
        app.invalidate();
    }

    fn close(self: *CommandPalette) void {
        self.deinit();
        self.app.invalidate();
    }

    /// What each command does. The palette is already closed.
    fn run(self: *CommandPalette, eng: *Engine, cmd: Command) void {
        const app = self.app;
        switch (cmd) {
            .togglePaneDimming => app.renderer.togglePaneDimming(),
            .changeTheme => app.theme_switcher.openOn(),
            .switchContext => app.switcher.openOn(),
            .toggleFullscreen => app.toggleFullscreen(eng),
            .increaseFontSize => app.window_sizing.zoom(eng, .in),
            .decreaseFontSize => app.window_sizing.zoom(eng, .out),
            .resetFontSize => app.window_sizing.zoom(eng, .reset),
            .toggleProfilerHud => _ = app.profiler.toggleHud(),
            .toggleForcedRedraw => _ = app.profiler.toggleForceRedraw(),
        }
        app.invalidate();
    }

    /// Follows the focus when the pane the palette opened over is gone:
    /// without a pane it would have the keyboard and not be drawn.
    fn keepPane(self: *CommandPalette) void {
        const server = self.app.server;
        const alive = blk: {
            const session_lock = server.lockSession();
            defer session_lock.unlock();
            break :blk server.session.panePtr(self.pane) != null;
        };
        if (alive) return;
        self.pane = self.focusedPane();
        self.app.invalidate();
    }

    fn focusedPane(self: *CommandPalette) glyphwire.PaneHandle {
        const server = self.app.server;
        const session_lock = server.lockSession();
        defer session_lock.unlock();
        return server.session.focusedPaneHandle();
    }

    /// `list`'s matches as dialog rows, in `row_buf`.
    fn rows(self: *CommandPalette, list: *const applib.palette.List) []const modal_list.Row {
        const n = @min(list.matchCount(), self.row_buf.len);
        for (self.row_buf[0..n], 0..) |*row, i| {
            const c = list.matchAt(i).?;
            row.* = .{
                .text = c.label,
                .tag = if (commands.isOn(@enumFromInt(c.id), self.state)) |on|
                    (if (on) "  (on)" else "  (off)")
                else
                    "",
                .chord = c.chord,
            };
        }
        return self.row_buf[0..n];
    }

    /// What to draw while open. Borrowed; valid until the next
    /// `handleKeys`.
    pub fn view(self: *CommandPalette) ?modal_list.View {
        const list = if (self.list) |*l| l else return null;
        const matched = self.rows(list);
        return .{
            .pane = self.pane,
            .whole_window = true,
            .title = "",
            .query = .{ .text = list.query.text(), .caret = list.query.caret },
            .foot = "Enter run  Esc close",
            .rows = if (matched.len > 0) matched else &empty_rows,
            .selected = if (matched.len > 0) list.list.selected else null,
            .labelled = false,
            .min_cols = self.cols,
            .min_rows = list.commands.items.len,
        };
    }
};
