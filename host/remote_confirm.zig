// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: MPL-2.0

const std = @import("std");
const glyphwire = @import("glyphwire");
const listcursor = @import("listcursor");

const app_mod = @import("app.zig");
const modal_list = @import("modal_list.zig");
const confirm_queue = @import("confirm_queue.zig");

const App = app_mod.App;
const Engine = app_mod.Engine;

/// The dialog that asks whether a remote session may open `ssh` from this
/// machine (nested `gwssh`; see `confirm_queue.zig` and `host/remote.zig`).
/// It shows the front question of `queue` whenever there is one, in the
/// look and keys of the other host modals (`modal_list`), and has every
/// key press while it is up.
///
/// Refuse is the default row, so Enter on a dialog the user didn't expect
/// says no. `y` and Enter are ignored for `arm_ms` after it appears: a
/// question can pop up in the middle of typing, and a word with a `y` in
/// it shouldn't answer it.
pub const RemoteConfirm = struct {
    app: *App,
    /// Null when the host has no remote sessions to ask about.
    queue: ?*confirm_queue.Queue = null,
    /// The question on screen, copied from the queue.
    shown: ?confirm_queue.Entry = null,
    shown_ms: i64 = 0,
    selected: usize = refuse_row,
    /// As `Switcher.consumed`: this frame's presses are the dialog's.
    consumed: bool = false,
    title_buf: [160]u8 = undefined,
    allow_buf: [160]u8 = undefined,
    rows_buf: [2]modal_list.Row = undefined,

    pub const arm_ms = 400;
    const allow_row = 0;
    const refuse_row = 1;

    /// Runs once per frame, before any key reaches the wire and before the
    /// other dialogs. Returns `consumed`.
    pub fn handleKeys(self: *RemoteConfirm, eng: *Engine) bool {
        self.consumed = self.step(eng);
        return self.consumed;
    }

    pub fn open(self: *const RemoteConfirm) bool {
        return self.shown != null;
    }

    fn step(self: *RemoteConfirm, eng: *Engine) bool {
        const q = self.queue orelse return false;
        var front: confirm_queue.Entry = undefined;
        if (!q.front(&front)) {
            if (self.shown != null) {
                self.shown = null;
                self.app.invalidate();
            }
            return false;
        }
        if (self.shown == null or self.shown.?.id != front.id) {
            self.shown = front;
            self.shown_ms = self.nowMs();
            self.selected = refuse_row;
            self.app.invalidate();
        }

        const kb = &eng.inputs.keyboard;
        const armed = self.nowMs() - self.shown_ms >= arm_ms;
        if (kb.pressed(.n)) return self.decide(false);
        if (kb.pressed(.y) and !(kb.ctrl() or kb.alt() or kb.super())) {
            if (armed) return self.decide(true);
            return true;
        }
        switch (modal_list.readAction(kb, false)) {
            .none => {},
            .close => return self.decide(false),
            .commit => if (armed) return self.decide(self.selected == allow_row),
            .move => |d| {
                self.selected = listcursor.wrap(self.selected, 2, d);
                self.app.invalidate();
            },
            .pick => |i| if (i < 2 and (armed or i == refuse_row)) return self.decide(i == allow_row),
        }
        return true;
    }

    fn decide(self: *RemoteConfirm, allow: bool) bool {
        const q = self.queue.?;
        if (self.shown) |s| q.answer(s.id, allow);
        self.shown = null;
        self.app.invalidate();
        return true;
    }

    /// How soon the loop has to come back: when the dialog arms, so a
    /// held Enter isn't left waiting for some other event.
    pub fn idleTimeoutMs(self: *const RemoteConfirm) ?f64 {
        if (self.shown == null) return null;
        const left = arm_ms - (self.nowMs() - self.shown_ms);
        return if (left > 0) @floatFromInt(left) else null;
    }

    /// What to draw while a question is up. Borrowed; valid until the
    /// next `handleKeys`.
    pub fn view(self: *RemoteConfirm) ?modal_list.View {
        const s = &(self.shown orelse return null);
        const title = std.fmt.bufPrint(&self.title_buf, "{s} asks to open ssh from this machine", .{s.fromText()}) catch "A remote session asks to open ssh";
        const allow = std.fmt.bufPrint(&self.allow_buf, "Allow: ssh {s}", .{s.destText()}) catch "Allow";
        self.rows_buf = .{
            .{ .text = allow },
            .{ .text = "Refuse" },
        };
        return .{
            .pane = s.pane,
            .title = title,
            .foot = "y allow  n/Esc refuse",
            .rows = &self.rows_buf,
            .selected = self.selected,
        };
    }

    fn nowMs(self: *const RemoteConfirm) i64 {
        return std.Io.Timestamp.now(self.app.server.io, .awake).toMilliseconds();
    }
};
