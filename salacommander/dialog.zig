// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! The modal dialogs salacommander asks its questions in -- "Copy 3 files
//! to: [/home/me/dest]", "Delete 3 files?", "Target exists: Overwrite /
//! Skip / All / None / Cancel" -- as plain state: a title, a message, an
//! optional one-line text field and a row of buttons, one of them
//! focused. `ui.zig` draws a `Dialog` and feeds it keys, text and clicks;
//! whatever the dialog answers comes back as the `Button` pressed. Keeping
//! it windowless is what lets the key handling be tested directly.

const std = @import("std");
const glyphwire = @import("glyphwire");

pub const Button = enum {
    ok,
    cancel,
    yes,
    no,
    overwrite,
    skip,
    overwrite_all,
    skip_all,
    /// "This can't go to the trash": delete it outright, or that and
    /// every later one.
    delete,
    delete_all,
    @"continue",
    abort,
    set,
    /// An error dialog's offer to start a permission-denied chmod/chown
    /// over through sudo.
    retry_as_root,
    /// F10 with background jobs unfinished: quit once they're done, or
    /// stop them and quit now.
    wait,
    stop_quit,

    pub fn label(self: Button) []const u8 {
        return switch (self) {
            .ok => "OK",
            .cancel => "Cancel",
            .yes => "Yes",
            .no => "No",
            .overwrite => "Overwrite",
            .skip => "Skip",
            .overwrite_all => "All",
            .skip_all => "None",
            .delete => "Delete",
            .delete_all => "All",
            .@"continue" => "Continue",
            .abort => "Abort",
            .set => "Set",
            .retry_as_root => "Retry as root",
            .wait => "Wait",
            .stop_quit => "Stop and quit",
        };
    }

    /// The letter that presses the button in a dialog without a text
    /// field (where letters are typing instead). Underlined when drawn.
    pub fn hotkey(self: Button) u8 {
        return std.ascii.toLower(self.label()[0]);
    }

    /// Whether Escape means this button: the way out of a dialog.
    pub fn isEscape(self: Button) bool {
        return switch (self) {
            .cancel, .no, .abort => true,
            else => false,
        };
    }
};

pub const ok_cancel = [_]Button{ .ok, .cancel };
pub const yes_no = [_]Button{ .yes, .no };
pub const conflict_buttons = [_]Button{ .overwrite, .skip, .overwrite_all, .skip_all, .cancel };
/// Skip is the one focused (`no_trash_skip`): deleting outright is
/// never what a stray Enter does.
pub const no_trash_buttons = [_]Button{ .delete, .skip, .delete_all, .skip_all, .cancel };
pub const no_trash_skip: usize = 1;
pub const error_buttons = [_]Button{ .@"continue", .abort };
pub const error_root_buttons = [_]Button{ .@"continue", .abort, .retry_as_root };
/// The quit question with background jobs unfinished. Wait is focused
/// first: stopping a copy halfway should take a deliberate pick.
pub const quit_buttons = [_]Button{ .wait, .stop_quit, .cancel };
pub const set_cancel = [_]Button{ .set, .cancel };
pub const ok_only = [_]Button{.ok};

/// The one-line text field a dialog (and the Alt+D path row) is typed
/// into -- glyphwire's shared `LineEdit`, so a dialog's field has the
/// same Home/Ctrl+A, End/Ctrl+E, word jumps and Ctrl+Backspace the
/// shell prompt does. `.drop` (the default `ControlPolicy`) because a
/// pasted newline in a destination path is a mistake, not a separator.
pub const LineEdit = @import("applib").LineEdit;

/// What a masked field draws for each character typed into it.
pub const mask_glyph = "\u{25CF}";

/// Room reserved up front in a masked field, so a password typed into it
/// never makes the buffer grow and leave a copy behind in freed memory.
/// Longer still works; it just isn't guaranteed to be wiped.
const masked_capacity = 256;

/// A field's text as drawn, and the caret's byte offset into it.
pub const Shown = struct { text: []const u8, caret: usize };

/// The mask a masked field shows for `text`: one `mask_glyph` per
/// codepoint, written into `buf`, plus where `caret` (a byte offset into
/// `text`) lands in it. Truncated, caret clamped, if `buf` is too short.
pub fn maskText(buf: []u8, text: []const u8, caret: usize) Shown {
    var n: usize = 0;
    var mask_caret: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        if (i == caret) mask_caret = n;
        if (n + mask_glyph.len > buf.len) break;
        @memcpy(buf[n..][0..mask_glyph.len], mask_glyph);
        n += mask_glyph.len;
        i += std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
    }
    if (caret >= text.len) mask_caret = n;
    return .{ .text = buf[0..n], .caret = @min(mask_caret, n) };
}

pub const Dialog = struct {
    /// Owned.
    title: []u8,
    /// Owned. May hold `\n` to split it over several lines.
    message: []u8,
    input: ?LineEdit = null,
    buttons: []const Button,
    focus: usize = 0,
    /// Drawn in the warning colour (delete confirmations, errors).
    danger: bool = false,
    /// The field is a password: drawn as `mask_glyph`s on masked cells
    /// (`write_text`'s `masked`), its word keys act on the whole field,
    /// and `deinit` wipes it.
    masked: bool = false,

    pub const Options = struct {
        /// Starts a text field holding this.
        input: ?[]const u8 = null,
        danger: bool = false,
        /// See `Dialog.masked`. Only means anything with `input`.
        masked: bool = false,
        /// Which button starts focused.
        focus: usize = 0,
    };

    pub fn init(alloc: std.mem.Allocator, title: []const u8, message: []const u8, buttons: []const Button, opts: Options) !Dialog {
        const t = try alloc.dupe(u8, title);
        errdefer alloc.free(t);
        const m = try alloc.dupe(u8, message);
        errdefer alloc.free(m);
        var input: ?LineEdit = if (opts.input) |initial| try LineEdit.init(alloc, initial) else null;
        errdefer if (input) |*i| i.deinit(alloc);
        if (opts.masked) {
            if (input) |*i| try i.buf.ensureTotalCapacity(alloc, masked_capacity);
        }
        return .{
            .title = t,
            .message = m,
            .input = input,
            .buttons = buttons,
            .focus = @min(opts.focus, buttons.len -| 1),
            .danger = opts.danger,
            .masked = opts.masked,
        };
    }

    pub fn deinit(self: *Dialog, alloc: std.mem.Allocator) void {
        alloc.free(self.title);
        alloc.free(self.message);
        if (self.input) |*i| {
            if (self.masked) std.crypto.secureZero(u8, i.buf.allocatedSlice());
            i.deinit(alloc);
        }
    }

    /// The text field's contents, or "" without one.
    pub fn inputText(self: *const Dialog) []const u8 {
        return if (self.input) |*i| i.text() else "";
    }

    /// A key press. Returns the button it pressed, if any. `key` is a
    /// glyphwire key name.
    pub fn handleKey(self: *Dialog, key: glyphwire.Key, mods: glyphwire.Mods) ?Button {
        // Enter and Escape are the dialog's before they are the field's:
        // they answer it rather than edit the text, which is why they are
        // tested here instead of being read off `LineEdit.handleKey`'s
        // `.submit` / `.cancel`.
        if (key == .enter or key == .kp_enter) return self.buttons[self.focus];
        if (key == .escape) return self.escapeButton();
        if (key == .tab) {
            self.cycleFocus(mods.shift);
            return null;
        }

        if (self.input) |*in| {
            // A password has no words to jump between, and stopping at
            // one would say where its punctuation is: the word keys move
            // and delete to the field's ends instead.
            if (self.masked and mods.ctrl and !mods.alt and !mods.super) {
                const whole: ?bool = if (key == .left)
                    in.home()
                else if (key == .right)
                    in.end()
                else if (key == .backspace)
                    in.killToStart()
                else if (key == .delete)
                    in.killToEnd()
                else
                    null;
                if (whole != null) return null;
            }
            _ = in.handleKey(key, mods);
            // Letters are typing (they arrive again as `text`), not
            // button hotkeys.
            return null;
        }

        if (key == .left) {
            self.cycleFocus(true);
            return null;
        }
        if (key == .right) {
            self.cycleFocus(false);
            return null;
        }
        if (mods.ctrl) return null;
        if (key.letter()) |c| {
            for (self.buttons) |b| {
                if (b.hotkey() == c) return b;
            }
        }
        return null;
    }

    /// Committed text: typed into the field, if there is one.
    pub fn handleText(self: *Dialog, alloc: std.mem.Allocator, s: []const u8) !void {
        if (self.input) |*in| _ = try in.insert(alloc, s);
    }

    fn cycleFocus(self: *Dialog, backwards: bool) void {
        const n = self.buttons.len;
        if (n == 0) return;
        self.focus = if (backwards) (self.focus + n - 1) % n else (self.focus + 1) % n;
    }

    fn escapeButton(self: *const Dialog) Button {
        for (self.buttons) |b| {
            if (b.isEscape()) return b;
        }
        return self.buttons[self.buttons.len - 1];
    }
};
