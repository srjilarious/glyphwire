// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: MPL-2.0

const std = @import("std");
const glyphwire = @import("glyphwire");
const host_eng = @import("host_eng");

const app_mod = @import("app.zig");
const geometry = @import("geometry.zig");
const key_repeat = @import("key_repeat.zig");

const App = app_mod.App;
const Engine = app_mod.Engine;

const mouse_button_count = @typeInfo(app_mod.MouseButton).@"enum".field_names.len;

/// Forwards keyboard / text / mouse events from the engine's per-frame input
/// state to the in-process `Server`, and synthesizes the typematic key
/// repeats the OS repeat doesn't reach the host as fresh events. Owns the
/// last-forwarded modifier / mouse state; the hold timers themselves
/// belong to the engine's `Keyboard` (see `handleRepeatKeys`).
pub const KeyInput = struct {
    app: *App,

    last_mouse_px: host_eng.Vec2F = .{ .x = -1, .y = -1 },

    /// Buttons whose *press* this loop has put on the wire and whose
    /// release it therefore still owes. `Session.input` dedupes a
    /// press-while-down into nothing (`InputState.setMouseButton`), so a
    /// dropped release wedges that button down for the rest of the
    /// session: every later press is a no-op change and is never
    /// broadcast, which reads exactly like "clicks stopped working"
    /// while the keyboard carries on fine. Tracking the presses we
    /// actually sent lets `reportMouseEvents` guarantee the pair -- see
    /// the release branch there.
    mouse_down: [mouse_button_count]bool = @splat(false),

    /// The one click counter every mouse path reads from: `countClicks`
    /// feeds it each press, before anything else looks at the button.
    clicks: glyphwire.ClickCounter = .{},
    /// Each button's click count for this frame's press (1 when it wasn't
    /// pressed), set by `countClicks`. `Selection.handleMouseSelection`
    /// reads the left one to pick word/line selection.
    press_clicks: [mouse_button_count]u8 = @splat(1),
    /// The count each owed release carries: its press's, so a client sees
    /// the same `clicks` on both halves of the pair.
    down_clicks: [mouse_button_count]u8 = @splat(1),

    /// Session-wide repeat timing from `host.conf.lua`, used for every
    /// context that hasn't asked for its own with `set_key_repeat`. See
    /// `syncRepeatTiming`.
    repeat_default: key_repeat.Timing = .{},

    /// Last `core.Context.key_repeat_gen` and focused context acted on,
    /// so each arriving `set_key_repeat` -- and each focus change --
    /// cancels the in-flight repeat exactly once. See `syncRepeatTiming`.
    repeat_gen_seen: u64 = 0,
    repeat_ctx_seen: glyphwire.ContextHandle = glyphwire.root_context_handle,

    /// Last-forwarded down/up state of each modifier, indexed
    /// `[ctrl, alt, shift, super]` -- see `reportModifier`. glyphwire-host
    /// forwards each modifier once, under its `left_*` name, from the
    /// engine's logical modifier state rather than per physical key, so an
    /// OS-level remap like CapsLock->Control (which `keyboard.ctrl()`
    /// reports but which never arrives as a physical modifier-key press)
    /// still reaches glyphwire-shell's Ctrl-combo handling.
    mod_forwarded: [4]bool = .{ false, false, false, false },

    /// Reports every key that changed down/up state this frame -- see
    /// `Keyboard.pressed`/`.released`'s edge-detection doc comments in
    /// `host_eng/input.zig` -- directly against the in-process `Server` (see
    /// `Server.reportKey`), not over a socket connection to itself.
    ///
    /// The eight physical modifier keys (`left_control`, `right_alt`, ...)
    /// are not forwarded by name from this loop. Each modifier is instead
    /// forwarded once, under its `left_*` name, from the engine's logical
    /// modifier state (`keyboard.ctrl()` / `.alt()` / `.shift()` /
    /// `.super()`) via `reportModifier`. That state already folds the left
    /// and right physical keys together, and also picks up OS-level
    /// modifier remaps -- e.g. CapsLock acting as Control -- which never
    /// arrive as a physical modifier-key press. Consequence: a held right
    /// modifier shows up in `get_input_state` as `left_control` etc., not
    /// `right_control`; nothing in glyphwire distinguishes the two.
    /// Returns whether a (non-skipped) key was pressed this frame -- the
    /// caller uses it to release a mouse-scroll caret pin.
    pub fn reportKeyEvents(self: *KeyInput, eng: *Engine) bool {
        const kb = &eng.inputs.keyboard;

        self.reportModifier(0, .left_control, kb.ctrl());
        self.reportModifier(1, .left_alt, kb.alt());
        self.reportModifier(2, .left_shift, kb.shift());
        self.reportModifier(3, .left_super, kb.super());

        // Ctrl+Alt+Shift+P toggles the profiler HUD and Ctrl+Alt+Shift+R
        // toggles forced every-frame redraw, but only when `host.conf.lua`
        // enabled profiling at all. Handled once here (not per-key in the
        // loop) and swallowed below so the shell / grid never see them.
        // Not plain Ctrl+Shift: Ctrl+Shift+P is zoe's and salacommander's
        // command palette.
        const profile_toggle = self.profileToggleArmed(kb);
        if (profile_toggle and kb.pressed(.p)) _ = self.app.profiler.toggleHud();
        if (profile_toggle and kb.pressed(.r)) _ = self.app.profiler.toggleForceRedraw();

        // The context switcher holds this frame's presses back, but never
        // a release: a key already down when it opened has to be let up in
        // `Session.input`, or its down-set dedupes every later press of it
        // into nothing (the same wedge `mouse_down` guards against). A
        // release of a press the switcher kept is a no-op there.
        const switcher_took = self.app.modalConsumed();

        var any_pressed = false;
        const field_names = @typeInfo(app_mod.Key).@"enum".field_names;
        inline for (field_names) |field_name| {
            const key = @field(app_mod.Key, field_name);
            if (self.swallowsKey(key, kb, profile_toggle)) {
                // Consumed elsewhere; don't forward it.
            } else {
                // A key can both go down and come up in one tick, when
                // the two events landed in one batch. Which came first
                // is read off where it ended: still down means it was
                // let up and pressed again (the up goes first, or the
                // session would dedupe the press against the old hold),
                // up means a tap.
                const pressed = kb.pressed(key) and !switcher_took;
                const released = kb.released(key);
                const pressed_last = kb.down(key);
                if (released and pressed_last) self.reportKeyEdge(key, false);
                if (pressed) {
                    any_pressed = true;
                    self.reportKeyEdge(key, true);
                }
                if (released and !pressed_last) self.reportKeyEdge(key, false);
            }
        }
        return any_pressed;
    }

    fn reportKeyEdge(self: *KeyInput, key: app_mod.Key, down: bool) void {
        self.app.server.reportKey(self.app.alloc, key, down) catch |err| {
            std.log.err("reportKey({t}, {}) failed: {t}", .{ key, down, err });
        };
    }

    /// Whether Ctrl+Alt+Shift is held with profiling enabled, i.e.
    /// whether the Ctrl+Alt+Shift+P / Ctrl+Alt+Shift+R host shortcuts are
    /// live this frame. Both `reportKeyEvents` and `handleRepeatKeys` need it, so
    /// the condition lives in one place.
    fn profileToggleArmed(self: *KeyInput, kb: *const host_eng.input.Keyboard) bool {
        return self.app.profiler.active() and kb.ctrl() and kb.alt() and kb.shift();
    }

    /// Whether `key` is consumed by the host itself this frame and so
    /// must not reach the wire at all -- neither as a press/release
    /// (`reportKeyEvents`) nor as a typematic repeat
    /// (`handleRepeatKeys`), which is why both route through here.
    fn swallowsKey(self: *KeyInput, key: app_mod.Key, kb: *const host_eng.input.Keyboard, profile_toggle: bool) bool {
        const skip_static = switch (key) {
            // Forwarded by reportModifier, not per physical key.
            .left_control, .right_control, .left_alt, .right_alt, .left_shift, .right_shift, .left_super, .right_super => true,
            // Ctrl + these are `window_sizing`'s font-zoom shortcuts;
            // swallow them here so the shell/grid never sees the
            // keystroke.
            .minus, .equal, .zero, .kp_subtract, .kp_add, .kp_0 => kb.ctrl(),
            // Ctrl+Alt+Shift+P / Ctrl+Alt+Shift+R are profiler toggles.
            .p, .r => profile_toggle,
            else => false,
        };
        // The fullscreen chord's key, toggled in `App.handleFullscreenKey`.
        // Releases go too: the program never saw the press.
        const fullscreen = if (self.app.fullscreen_chord) |c|
            c.hits(key, kb.ctrl(), kb.alt(), kb.shift(), kb.super())
        else
            false;
        if (fullscreen) return true;
        // Selection / clipboard shortcuts (Ctrl+Shift+C/V/Space) and, in
        // keyboard selection mode, the motion keys are consumed by
        // `selection.Selection.handleKeys` -- keep them off the wire too.
        return skip_static or self.app.selection.swallows(key, kb);
    }

    /// Forwards one modifier's down/up state as `key`, edge-detected
    /// against `mod_forwarded[idx]` so the in-process `Server` only sees a
    /// notification when it actually changes. `active` comes from the
    /// engine's logical modifier query (see `reportKeyEvents`).
    pub fn reportModifier(self: *KeyInput, idx: usize, key: app_mod.Key, active: bool) void {
        if (active == self.mod_forwarded[idx]) return;
        self.mod_forwarded[idx] = active;
        self.app.server.reportKey(self.app.alloc, key, active) catch |err| {
            std.log.err("reportKey({t}, {}) failed: {t}", .{ key, active, err });
        };
    }

    /// Forwards the text the user actually typed this frame as a `text`
    /// notification -- `keyboard.text()` hands back the UTF-8 SDL
    /// delivered on `SDL_EVENT_TEXT_INPUT`, so this is already resolved
    /// through the OS keyboard layout, dead keys and IME composition (a
    /// QWERTZ 'z', an AZERTY AltGr '@', a committed CJK grapheme). Keys
    /// the IME consumes during a composition never surface as key events
    /// at all, so nothing has to filter them out. This is a separate stream
    /// from `reportKeyEvents`: a key event still fires for the same
    /// keystroke, carrying the physical key name for chords/navigation,
    /// but the character comes from here. glyphwire-shell's prompt inserts
    /// from `text` events and ignores the key event for plain typing, so
    /// there's no double-insertion.
    ///
    /// A held printable key repeats through here too, on the same clock
    /// as every other key (`Keyboard.textRepeated`): the engine swallows
    /// the OS's own text auto-repeat and re-emits the same committed text
    /// at the focused program's cadence, so a held `j` and a held Down
    /// arrow move at one rate rather than two. Fresh text and a repeat
    /// can't collide in the same tick -- a press restarts the hold
    /// schedule, so nothing is due on the tick the press lands.
    ///
    /// The 256-byte buffer bounds one frame's worth of committed text;
    /// `Keyboard`'s own per-frame text buffer is capped well below that.
    pub fn reportTextInput(self: *KeyInput, eng: *Engine) bool {
        // A digit picking a row in a switcher arrives here too.
        if (self.app.modalConsumed()) return false;
        var buf: [256]u8 = undefined;
        const n = eng.inputs.keyboard.text(&buf);
        if (n > 0) {
            self.app.server.reportText(self.app.alloc, buf[0..n]) catch |err| {
                std.log.err("reportText failed: {t}", .{err});
            };
            return true;
        }

        const repeated = eng.inputs.keyboard.textRepeated();
        if (repeated.len == 0) return false;
        self.app.server.reportText(self.app.alloc, repeated) catch |err| {
            std.log.err("reportText (repeat) failed: {t}", .{err});
        };
        return true;
    }

    /// `skip_left` drops the left button for this frame -- set when
    /// `scroll.handleScrollbar` already consumed it (a scrollbar press,
    /// drag, or release), so the same click isn't also delivered to
    /// glyphwire-shell as a grid click. Mouse *move* reporting is
    /// unaffected.
    ///
    /// The `view_offset` passed alongside each button is the root layer's
    /// current scrollback view offset, so a click made while scrolled back
    /// carries enough context for glyphwire-shell to resolve it against
    /// the row actually under the pointer (see `Client.getMetadata`).
    /// Counts this frame's presses into `press_clicks`. Runs once a frame
    /// ahead of every mouse consumer -- chrome, selection, the wire -- so
    /// the count is the same whoever ends up owning the press.
    pub fn countClicks(self: *KeyInput, eng: *Engine) void {
        if (!eng.inputs.mouse_enabled) return;
        const pos = eng.inputs.mouse.pos();
        const now_ms: i64 = @intCast(std.Io.Timestamp.now(self.app.server.io, .awake).toMilliseconds());
        const field_names = @typeInfo(app_mod.MouseButton).@"enum".field_names;
        inline for (field_names) |field_name| {
            const btn = @field(app_mod.MouseButton, field_name);
            const idx = @intFromEnum(btn);
            self.press_clicks[idx] = if (eng.inputs.mouse.pressed(btn))
                self.clicks.press(@intCast(idx), .{ .x = pos.x, .y = pos.y }, now_ms)
            else
                1;
        }
    }

    pub fn reportMouseEvents(self: *KeyInput, eng: *Engine, skip_left: bool) void {
        if (!eng.inputs.mouse_enabled) return;
        const server = self.app.server;
        const pos = eng.inputs.mouse.pos();
        const window_cell = geometry.cellFromPixel(pos.x, pos.y);

        // Click-to-focus, before the event itself is delivered: a press in
        // an unfocused pane moves focus there first, so the click lands in
        // the pane the user just picked rather than the one they left. The
        // host owns this rather than the window manager, because the
        // manager doesn't see mouse events for panes it isn't focused on
        // -- and requiring it to would mean giving it every raw event.
        if (eng.inputs.mouse.pressed(.left) or eng.inputs.mouse.pressed(.right) or eng.inputs.mouse.pressed(.middle)) {
            _ = server.focusPaneAt(self.app.alloc, window_cell) catch |err| {
                std.log.err("focusPaneAt failed: {t}", .{err});
            };
        }

        // Everything below is reported in the focused context's own frame.
        // A pointer outside the focused pane (over a neighbour, or in a
        // divider band) reports no *press* and no move: those events are
        // not that client's business, and a window-cell coordinate would
        // be outside its grid entirely. A release still goes out -- see
        // the release branch below.
        const cell_in_pane = server.focusedCell(window_cell);

        if (cell_in_pane) |cell| {
            if (pos.x != self.last_mouse_px.x or pos.y != self.last_mouse_px.y) {
                self.last_mouse_px = pos;
                self.app.server.reportMouseMove(self.app.alloc, .{ .x = pos.x, .y = pos.y }, cell) catch |err| {
                    std.log.err("reportMouseMove failed: {t}", .{err});
                };
            }
        }

        const view_offset = blk: {
            const session_lock = server.lockSession();
            defer session_lock.unlock();
            break :blk server.ctx.root.view_scroll;
        };

        const field_names = @typeInfo(app_mod.MouseButton).@"enum".field_names;
        inline for (field_names) |field_name| {
            const btn = @field(app_mod.MouseButton, field_name);
            const is_left = btn == .left;
            const idx = @intFromEnum(btn);
            if (eng.inputs.mouse.pressed(btn)) {
                // Chrome took this press (`skip_left`), or it landed
                // outside the focused pane: nothing goes out, and the
                // button is not recorded as ours -- so its release is
                // dropped below too, keeping the pair balanced.
                if (!(skip_left and is_left)) {
                    if (cell_in_pane) |cell| {
                        const clicks = self.press_clicks[idx];
                        server.reportMouseButton(self.app.alloc, btn, true, .{ .x = pos.x, .y = pos.y }, cell, view_offset, clicks) catch |err| {
                            std.log.err("reportMouseButton({s}, true) failed: {t}", .{ field_name, err });
                        };
                        self.mouse_down[idx] = true;
                        self.down_clicks[idx] = clicks;
                    }
                }
            } else if (eng.inputs.mouse.released(btn) and self.mouse_down[idx]) {
                // Unconditional, once we owe it: neither `skip_left`
                // (chrome that grabbed the button only *after* the press
                // went out) nor a pointer that has drifted out of the
                // pane may swallow a release, or the button stays wedged
                // down in `Session.input` and every later press is
                // deduped away. See `mouse_down`.
                self.mouse_down[idx] = false;
                if (cell_in_pane orelse server.focusedCellClamped(window_cell)) |cell| {
                    server.reportMouseButton(self.app.alloc, btn, false, .{ .x = pos.x, .y = pos.y }, cell, view_offset, self.down_clicks[idx]) catch |err| {
                        std.log.err("reportMouseButton({s}, false) failed: {t}", .{ field_name, err });
                    };
                }
            }
        }
    }

    /// Puts this tick's typematic key repeats on the wire.
    ///
    /// The hold timers are the engine's (`Keyboard.tickRepeats`, which
    /// runs for every key), so what's left here is glyphwire's policy:
    /// `key_repeat.repeatsKey` decides which repeats are meaningful --
    /// the named keys always, a text key only as a Ctrl/Alt chord, since
    /// a held `j` already repeats down the `text` stream -- and
    /// `swallowsKey` keeps back the ones the host itself consumed.
    ///
    /// A repeat goes out as `reportKeyRepeat` rather than `reportKey`,
    /// because `reportKey`/`setKey` would see no state change on a key
    /// that is already down and drop it.
    pub fn handleRepeatKeys(self: *KeyInput, eng: *Engine) void {
        // In keyboard selection mode the arrows/edit keys are swallowed
        // (they move the selection, not the shell's line) -- don't
        // synthesize repeats the shell would act on.
        if (self.app.selection.mode) return;
        // Nor while a switcher has the keyboard.
        if (self.app.modalOpen() or self.app.modalConsumed()) return;
        // The host never moves the caret itself on an arrow key: whoever
        // has the screen positions it. A local Left/Right "preview" nudge
        // to hide the round trip can't work: the host doesn't know where
        // the shell's line ends, so holding Right would walk the caret past
        // the end of the input until the shell's next redraw, and Left
        // into the prompt text. The round trip is a
        // local socket, so there was no latency worth hiding.
        const kb = &eng.inputs.keyboard;

        const profile_toggle = self.profileToggleArmed(kb);
        const ctrl = kb.ctrl();
        const alt = kb.alt();
        const field_names = @typeInfo(app_mod.Key).@"enum".field_names;
        inline for (field_names) |field_name| {
            const key = @field(app_mod.Key, field_name);
            if (kb.repeated(key) and
                key_repeat.repeatsKey(key, ctrl, alt) and
                !self.swallowsKey(key, kb, profile_toggle))
            {
                self.app.server.reportKeyRepeat(self.app.alloc, key) catch |err| {
                    std.log.err("reportKeyRepeat({t}) failed: {t}", .{ key, err });
                };
            }
        }
    }

    /// Hands the engine the repeat timing the focused program asked for
    /// with `set_key_repeat`, or the `host.conf.lua` default when it asked
    /// for nothing (see `key_repeat.resolve`). Run once per tick, before
    /// the repeats themselves: a pane switch between the shell and zoe
    /// changes the cadence with it, and the change takes effect from the
    /// next press -- a key already held keeps the schedule it started on.
    pub fn syncRepeatTiming(self: *KeyInput, eng: *Engine) void {
        const server = self.app.server;
        const override, const gen, const ctx_handle = blk: {
            const session_lock = server.lockSession();
            defer session_lock.unlock();
            const handle = server.session.focusedContextHandle();
            const ctx = server.session.focusedContext();
            break :blk .{ ctx.key_repeat, ctx.key_repeat_gen, handle };
        };
        // Two boundaries where whatever is held was pressed under rules
        // that no longer apply, and so must stop repeating until it is
        // pressed again.
        //
        // A retime: a program only sends one when the meaning of its
        // keys has changed. zoe pressing `i` is the case that needs it --
        // `i` types, so without the cancel the keystroke that switched
        // to insert mode goes on typing itself into the buffer it just
        // opened. The cadence may well be unchanged (zoe retimes on
        // every mode change), which is why this tracks the generation
        // rather than the numbers.
        //
        // A focus change: the key that moved focus is usually still
        // down, and its repeats belong to neither the pane it left nor
        // the one it just arrived in.
        if (gen != self.repeat_gen_seen or ctx_handle != self.repeat_ctx_seen) {
            self.repeat_gen_seen = gen;
            self.repeat_ctx_seen = ctx_handle;
            eng.inputs.keyboard.cancelRepeats();
        }
        eng.inputs.keyboard.repeat = key_repeat.resolve(self.repeat_default, override);
    }
};

/// How long the event loop may sleep before a held key's next typematic
/// repeat comes due, or null when nothing repeatable is held.
///
/// The host blocks in `waitEvents` when idle and repeats are only checked
/// while the loop runs -- so without this deadline a held key sleeps
/// through its schedule until something else (the caret blink, the OS's
/// own first key-repeat event) happens to wake the loop, and the repeats
/// it slept through are dropped (`Keyboard.tickRepeatsAt`). That reads
/// as a stutter. Waking on the schedule keeps the repeats evenly spaced.
///
/// Floored at one update step: waking sooner would only spin through
/// iterations that can't fire anything yet.
pub fn repeatTimeoutMs(eng: *Engine) ?f64 {
    const kb = &eng.inputs.keyboard;
    const ctrl = kb.ctrl();
    const alt = kb.alt();
    var soonest: ?f64 = null;
    const field_names = @typeInfo(app_mod.Key).@"enum".field_names;
    inline for (field_names) |field_name| {
        const key = @field(app_mod.Key, field_name);
        if (key_repeat.repeatsKey(key, ctrl, alt)) {
            if (kb.repeatDueMs(key)) |due| {
                soonest = if (soonest) |s| @min(s, due) else due;
            }
        }
    }
    // A held printable key repeats its text rather than its key name, so
    // it isn't in the loop above -- but the loop still has to wake for
    // it, or a held `j` sleeps through the same schedule a held arrow
    // now doesn't (see `Keyboard.textRepeated`).
    if (kb.text_repeat_key) |key| {
        if (kb.repeatDueMs(key)) |due| {
            soonest = if (soonest) |s| @min(s, due) else due;
        }
    }
    const due = soonest orelse return null;
    return @max(due, app_mod.update_step_ms);
}
