// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! Which language a buffer is in, and changing it by hand. The grammar
//! registry and the hand-picked languages are `Ui.langs` (`Languages`).
//!
//! A buffer's language is, in order: the one picked by hand
//! (`Document.lang_override`, from `:syntax`, `:setsyntax` or
//! `:set syntax=`), else the config's and the built-ins' `filenames`
//! globs, else their `extensions` (`syntax.languageFor`). Everything that
//! cares asks `languageOf`: the highlighter, Ctrl+/'s comment marker,
//! colon-block indent, the language servers and the statusline. One
//! answer everywhere, so a `.conf` set to bash comments with `#` and
//! starts bash's server as well as colouring like a script.
//!
//! `text` is the one name that is no grammar: plain text, picked to turn
//! highlighting off for a file whose extension would turn it on.
//!
//! A pick is remembered per file (`zoe/syntaxmemo.zig`), so the file
//! reopens in it; going back to auto-detect forgets it.

const std = @import("std");
const syntax = @import("applib").syntax;
const backup = @import("backup.zig");
const syntaxmemo = @import("syntaxmemo.zig");

const session = @import("session.zig");
const ui = @import("ui.zig");
const Ui = ui.Ui;
const lspglue = @import("lspglue.zig");
const Slot = ui.Slot;
const Document = @import("document.zig").Document;

/// The language name that means "no language": plain text.
pub const plain_text = "text";

/// How big the memo file may be read as. Far past `max_entries` lines
/// of real paths; a file larger than this is not ours.
const memo_read_limit: usize = 4 << 20;

/// The configured languages, then the built-ins.
pub fn langs(self: *const Ui) []const syntax.LangDef {
    return if (self.config) |cfg| cfg.langs else &syntax.default_langs;
}

/// What `slot`'s file is matched on: its absolute path, so a
/// `filenames` glob with a `/` in it means the same wherever zoe was
/// started; the path as typed when that can't be resolved.
fn matchPath(self: *Ui, slot: *Slot) ?[]const u8 {
    return lspglue.slotAbs(self, slot) orelse slot.ed.path;
}

/// The language `slot`'s file is in by its name alone, ignoring a
/// hand-set one. Null for a scratch buffer and a file nothing claims.
pub fn detectedLanguage(self: *Ui, slot: *Slot) ?[]const u8 {
    const p = matchPath(self, slot) orelse return null;
    return syntax.languageFor(langs(self), p);
}

/// The language `slot` is in: the hand-set one, else the detected one.
/// `text` (plain) comes back as null, like a file nothing claims.
pub fn languageOf(self: *Ui, slot: *Slot) ?[]const u8 {
    if (slot.doc.lang_override) |l| {
        return if (std.mem.eql(u8, l, plain_text)) null else l;
    }
    return detectedLanguage(self, slot);
}

/// The line-comment marker for `slot`'s language (Ctrl+/), from the
/// config's languages or the built-in ones.
pub fn lineCommentFor(self: *Ui, slot: *Slot) ?[]const u8 {
    const lang = languageOf(self, slot) orelse return null;
    return syntax.lineCommentOf(langs(self), lang);
}

/// Whether a line ending in `:` opens a block in `slot`'s language, for
/// auto-indent. Python is the one bundled language that does.
pub fn colonBlockFor(self: *Ui, slot: *Slot) bool {
    const lang = languageOf(self, slot) orelse return false;
    return std.mem.eql(u8, lang, "python");
}

/// Points a document's highlighter at the grammar for `slot`'s language,
/// or clears it. Cheap and idempotent.
pub fn selectHighlightLanguage(self: *Ui, slot: *Slot) void {
    const h = if (slot.doc.hl) |*x| x else return;
    const reg = if (self.langs.grammars) |*x| x else return;

    h.clearLanguage();
    const name = languageOf(self, slot) orelse return;
    const grammar = reg.get(name) orelse return;
    h.setLanguage(name, grammar) catch return;

    // Nudge `hl_edits` off the buffer's value so the next
    // `renderBuffer` parses.
    slot.doc.hl_edits = slot.ed.buf.edits -% 1;
}

/// Brings every view of `slot`'s document in line with its language as
/// it now resolves: each view's comment marker and colon-block indent,
/// the shared highlighter, and a full repaint wherever it shows. For
/// whatever changed the answer: a pick, a rename, `:w <newname>`.
pub fn refreshLanguage(self: *Ui, slot: *Slot) void {
    const doc = slot.doc;
    const comment = lineCommentFor(self, slot);
    const colon = colonBlockFor(self, slot);
    for (self.group_list.items) |g| {
        for (g.buffers.items) |s| {
            if (s.doc != doc) continue;
            s.ed.line_comment = comment;
            s.ed.colon_block = colon;
            s.full_redraw = true;
            g.buffer_dirty = true;
        }
    }
    selectHighlightLanguage(self, slot);
    self.status_dirty = true;
}

/// Sets `doc`'s hand-set language without telling anyone: the caller
/// refreshes. Null goes back to detecting it.
pub fn putOverride(self: *Ui, doc: *Document, lang: ?[]const u8) !void {
    const owned: ?[]u8 = if (lang) |l| try self.alloc.dupe(u8, l) else null;
    if (doc.lang_override) |old| self.alloc.free(old);
    doc.lang_override = owned;
}

/// Whether `name` is a language `:setsyntax` can set: one the languages
/// list names, or `text`.
pub fn isKnownLanguage(self: *const Ui, name: []const u8) bool {
    if (std.mem.eql(u8, name, plain_text)) return true;
    for (langs(self)) |l| {
        if (std.mem.eql(u8, l.name, name)) return true;
    }
    return false;
}

/// `:setsyntax [name]`, `:syntax <name>`, `:set syntax=[name]`: the
/// focused buffer's language set by hand, or with null or `auto` back to
/// what its name says. Reported on the statusline.
pub fn setSyntaxCommand(self: *Ui, arg: ?[]const u8) void {
    self.status_dirty = true;
    const name: ?[]const u8 = blk: {
        const a = arg orelse break :blk null;
        if (a.len == 0 or std.mem.eql(u8, a, "auto")) break :blk null;
        break :blk a;
    };
    if (name) |n| {
        if (!isKnownLanguage(self, n)) {
            self.buf.ed.setStatus("E: unknown language: {s}", .{n});
            return;
        }
    }
    setSyntax(self, self.buf, name) catch |err| {
        self.buf.ed.setStatus("E: can't set the language ({t})", .{err});
        return;
    };
    reportLanguage(self, self.buf);
}

/// Says on the statusline what `slot` is in now, and whether by hand.
pub fn reportLanguage(self: *Ui, slot: *Slot) void {
    const lang = languageOf(self, slot) orelse plain_text;
    if (slot.doc.lang_override != null) {
        slot.ed.setStatus("syntax: {s}", .{lang});
    } else {
        slot.ed.setStatus("syntax: {s} (auto)", .{lang});
    }
    self.status_dirty = true;
}

/// `slot`'s document put in language `lang` (null: detect it again), in
/// full: the language servers of the old language let go of it and the
/// new one's hear about it, every view is refreshed, and the pick is
/// remembered for the file -- or forgotten, for auto-detect.
pub fn setSyntax(self: *Ui, slot: *Slot, lang: ?[]const u8) !void {
    // While the old language still resolves: these servers are its.
    lspglue.lspDidClose(self, slot);
    slot.doc.lsp_opened = false;
    try putOverride(self, slot.doc, lang);
    refreshLanguage(self, slot);
    lspglue.lspDidOpen(self, slot);
    remember(self, slot, lang);
}

// ── The memo on disk ────────────────────────────────────────────────

/// Reads the remembered picks, at startup. Best-effort: no state
/// directory, or no file yet, is an empty memo.
pub fn loadSyntaxMemo(self: *Ui) void {
    self.langs.memo_dir = syntaxmemo.dirPath(self.alloc, self.environ) catch null;
    const dir = self.langs.memo_dir orelse return;
    const bytes = backup.readFile(self.alloc, self.io, dir, syntaxmemo.file_name, memo_read_limit) orelse return;
    defer self.alloc.free(bytes);
    const m = syntaxmemo.Memo.parse(self.alloc, bytes) catch return;
    self.langs.memo.deinit();
    self.langs.memo = m;
}

/// The pick remembered for `slot`'s file, put on its document. For a
/// document just opened, before anything asks for its language.
pub fn applyRememberedSyntax(self: *Ui, slot: *Slot) void {
    if (slot.doc.lang_override != null) return;
    const abs = lspglue.slotAbs(self, slot) orelse return;
    const lang = self.langs.memo.get(abs) orelse return;
    // A language the config no longer has is not worth setting.
    if (!isKnownLanguage(self, lang)) return;
    putOverride(self, slot.doc, lang) catch {};
}

/// Records `lang` (null: forgets) for `slot`'s file: the file is read
/// again so another zoe's picks since are kept, this one change applied,
/// and the result written back atomically. A scratch buffer has no file
/// to remember it by.
pub fn remember(self: *Ui, slot: *Slot, lang: ?[]const u8) void {
    const abs = lspglue.slotAbs(self, slot) orelse return;
    const dir = self.langs.memo_dir orelse return;

    var fresh = blk: {
        const bytes = backup.readFile(self.alloc, self.io, dir, syntaxmemo.file_name, memo_read_limit) orelse
            break :blk syntaxmemo.Memo.init(self.alloc);
        defer self.alloc.free(bytes);
        break :blk syntaxmemo.Memo.parse(self.alloc, bytes) catch return;
    };
    fresh.set(abs, lang) catch {
        fresh.deinit();
        return;
    };
    self.langs.memo.deinit();
    self.langs.memo = fresh;

    const out = self.langs.memo.serialize(self.alloc) catch return;
    defer self.alloc.free(out);
    backup.writeFile(self.io, dir, syntaxmemo.file_name, out) catch {
        slot.ed.setStatus("E: can't remember the language in {s}", .{dir});
    };
}

/// A file was renamed or saved under a new name: a hand-set language
/// goes with it, remembered under the new name. The caller has already
/// pointed `ed.path` at the new name and dropped the cached absolute
/// path.
pub fn languageFollowsRename(self: *Ui, slot: *Slot) void {
    if (slot.doc.lang_override) |l| remember(self, slot, l);
    refreshLanguage(self, slot);
}

/// Grammars and the languages picked by hand.
pub const Languages = struct {
    grammars: ?syntax.Registry = null,
    search_dirs: []const []const u8 = &.{},
    /// The languages picked by hand per file, and the state directory
    /// they are kept in, owned (`zoe/syntaxmemo.zig`). Null with nowhere
    /// to keep them: a pick then lasts the session.
    memo: syntaxmemo.Memo,
    memo_dir: ?[]u8 = null,
};
