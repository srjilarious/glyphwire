// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! The nested event loops that wait on a modal question: `runDialog` for
//! a `Dialog` (a question, an optional field, a row of buttons) and
//! `runModal` for F1's menu and its chmod/chown forms (`MenuModal`,
//! `FormModal`). `dialogview.zig` draws them; this keeps the screen
//! underneath up to date while they're up (resizes, the key bar under
//! held modifiers) and returns the answer.

const glyphwire = @import("glyphwire");
const attrdialog = @import("attrdialog.zig");
const dialog_mod = @import("dialog.zig");
const dialogview = @import("dialogview.zig");
const Ui = @import("ui.zig").Ui;

const Dialog = dialog_mod.Dialog;
const Button = dialog_mod.Button;

/// Shows `d` and runs a nested event loop until one of its buttons is
/// pressed. Resizes keep redrawing everything underneath; a shutdown
/// answers with the dialog's escape button and ends the program.
pub fn runDialog(self: *Ui, d: *Dialog) !Button {
    defer self.dialog_view.hide(self.client);
    try self.flush();
    try self.dialog_view.renderDialog(self.client, d, dialogWin(self));

    while (true) {
        const ev = try self.listener.next(.none) orelse continue;
        defer ev.deinit(self.alloc);
        switch (ev) {
            .key => |k| if (k.pressed) {
                if (d.handleKey(k.key, k.mods)) |b| return b;
                try self.dialog_view.renderDialog(self.client, d, dialogWin(self));
            },
            .text, .paste => |t| {
                try d.handleText(self.alloc, t.text);
                try self.dialog_view.renderDialog(self.client, d, dialogWin(self));
            },
            .mouse_button => |m| if (m.pressed and m.button == .left) {
                if (self.dialog_view.buttonAt(d, m.cell)) |b| return b;
            },
            .resize => |r| {
                try self.handleResize(r);
                try self.flush();
                try self.dialog_view.renderDialog(self.client, d, dialogWin(self));
            },
            .shutdown => {
                self.quit = true;
                return d.handleKey(.escape, .{}).?;
            },
            else => {},
        }
    }
}

pub fn dialogWin(self: *const Ui) dialogview.Win {
    return .{ .cols = self.win.cols, .rows = self.win.rows };
}

/// `runDialog` for F1's menu and forms: `modal` is a `MenuModal` or a
/// `FormModal`, and this loops on the dialog layer until it answers.
/// A modifier going down or up redraws it as well as the bar -- the
/// menu's lines say what a pick would run under them.
pub fn runModal(self: *Ui, modal: anytype) !@TypeOf(modal).Result {
    defer self.dialog_view.hide(self.client);
    try self.flush();
    try modal.render();

    // Typing sends a key press before its text, so text that comes
    // before any press here belongs to the key that opened this --
    // the `m` that picked chmod in the F1 menu -- and would otherwise
    // land in the form's first field.
    var pressed_here = false;
    while (true) {
        const ev = try self.listener.next(.none) orelse continue;
        defer ev.deinit(self.alloc);
        switch (ev) {
            .key => |k| {
                const mods_changed = self.noteKey(k);
                if (!k.key.isModifier() and k.pressed) {
                    pressed_here = true;
                    if (try modal.key(k)) |r| return r;
                } else if (!mods_changed) continue;
                try self.flush();
                try modal.render();
            },
            .text => |t| if (pressed_here) {
                if (try modal.text(t.text)) |r| return r;
                try modal.render();
            },
            .paste => |t| {
                if (try modal.text(t.text)) |r| return r;
                try modal.render();
            },
            .mouse_move => |mv| if (self.noteMods(mv.mods)) {
                try self.flush();
                try modal.render();
            },
            .mouse_button => |m| {
                _ = self.noteMods(m.mods);
                if (m.pressed and m.button == .left) {
                    if (self.dialog_view.cellOf(m.cell)) |c| {
                        if (try modal.click(c, m.mods)) |r| return r;
                    }
                }
                try self.flush();
                try modal.render();
            },
            .focus => |f| if (!f.focused and self.noteMods(.{})) {
                try self.flush();
                try modal.render();
            },
            .resize => |r| {
                try self.handleResize(r);
                try self.flush();
                try modal.render();
            },
            .layout => |l| {
                try self.handleLayout(l);
                try self.flush();
                try modal.render();
            },
            .shutdown => {
                self.quit = true;
                return modal.cancelled();
            },
            else => {},
        }
    }
}

/// The F1 menu under `runModal`.
pub const MenuModal = struct {
    ui: *Ui,
    menu: *attrdialog.Menu,

    pub const Result = attrdialog.Menu.Pick;

    pub fn key(self: MenuModal, k: glyphwire.KeyEvent) !?Result {
        return self.menu.handleKey(k.key, k.mods);
    }

    pub fn text(_: MenuModal, _: []const u8) !?Result {
        return null;
    }

    /// The entries start on the dialog's third row.
    pub fn click(self: MenuModal, cell: glyphwire.CellPos, mods: glyphwire.Mods) !?Result {
        if (cell.row < 2) return null;
        return self.menu.click(cell.row - 2, mods);
    }

    pub fn cancelled(_: MenuModal) Result {
        return .cancel;
    }

    pub fn render(self: MenuModal) !void {
        const ui = self.ui;
        try ui.dialog_view.renderMenu(ui.client, self.menu, &ui.menu_keymap, ui.held, dialogWin(ui));
    }
};

/// `attrdialog.ModeForm` or `.OwnerForm` under `runModal`.
pub fn FormModal(comptime T: type) type {
    return struct {
        const Self = @This();
        ui: *Ui,
        form: *T,

        pub const Result = attrdialog.Answer;

        pub fn key(self: Self, k: glyphwire.KeyEvent) !?Result {
            return self.form.handleKey(self.ui.alloc, k.key, k.mods);
        }

        pub fn text(self: Self, s: []const u8) !?Result {
            return self.form.handleText(self.ui.alloc, s);
        }

        pub fn click(self: Self, cell: glyphwire.CellPos, _: glyphwire.Mods) !?Result {
            return self.form.click(self.ui.alloc, cell.row, cell.col);
        }

        pub fn cancelled(_: Self) Result {
            return .cancel;
        }

        pub fn render(self: Self) !void {
            const ui = self.ui;
            try ui.dialog_view.renderForm(ui.client, &self.form.form, dialogWin(ui));
        }
    };
}
