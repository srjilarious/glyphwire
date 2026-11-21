// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! zoe's side of writing files: `:w`, `:w!`, `:wa`, Ctrl+S, and the save
//! settings they apply.
//!
//! A save is three steps. The fixups run on the buffer itself
//! (`Editor.applySaveFixups`: trailing whitespace, the final newline), so
//! what is on screen is what was written and one `u` undoes them. The
//! text is then encoded in the file's own line ending
//! (`fileformat.encode`), which is how a CRLF file stays CRLF through any
//! edit. Last, the bookkeeping: the buffer clean, its backup gone, the
//! disk stamp current, the language servers told.
//!
//! The write itself is `safewrite.write`: a temporary file renamed over
//! the old one, so a failed save never leaves half a file behind.
//!
//! Before writing a buffer to its own file, the save checks that the
//! file is still the one zoe last read or wrote (`diskwatch.changedSince`).
//! If something else changed it, the save stops and asks "changed on
//! disk: overwrite? (y/n)" on the status line (`Overwrite`, `overwriteKey`).
//! The `!` forms (`:w!`, `:wq!`) skip the question. `:wa` writes what it
//! can at once and then asks about each changed file in turn; `:wq` and
//! `:wqa` quit once every answer was y.
//!
//! Which fixups apply is per buffer, most specific first: `:set trim=…`
//! / `:set finalnewline=…` on the buffer, then the buffer's language in
//! `config.language_settings`, then the global `config` setting
//! (`langconf.Config.saveFixups`).

const std = @import("std");
const fileformat = @import("fileformat.zig");
const langconf = @import("langconf.zig");
const editor = @import("editor.zig");
const Editor = editor.Editor;

const ui = @import("ui.zig");
const Ui = ui.Ui;
const glyphwire = @import("glyphwire");
const diskglue = @import("diskglue.zig");
const diskwatch = @import("diskwatch.zig");
const safewrite = @import("safewrite.zig");
const backupglue = @import("backupglue.zig");
const lspglue = @import("lspglue.zig");
const syntaxglue = @import("syntaxglue.zig");
const Slot = ui.Slot;

/// What a save may skip. Both are the `!` forms' doing.
pub const Force = struct {
    /// Write a read-only buffer.
    read_only: bool = false,
    /// Write over a file that changed on disk without asking.
    changed: bool = false,
};

/// How a save ended. `asked` means it is waiting on the overwrite
/// question; the buffer is still modified.
pub const Result = enum { written, failed, asked };

/// What happens after the overwrite question is answered.
pub const Then = enum { none, quit };

/// The saves waiting on "changed on disk: overwrite? (y/n)". While
/// `queue` is not empty the keyboard is the question's (`Modal.overwrite`).
pub const Overwrite = struct {
    /// The buffers still to ask about; the first is the one on the
    /// status line now. Not owned: the question takes every key and
    /// click, so nothing can close them while they wait.
    queue: std.ArrayList(*Slot) = .empty,
    /// `:wq` / `:wqa`: quit once the queue is done, if every answer was y.
    then: Then = .none,
    /// An n (or a write that failed) since the queue started, which
    /// cancels `then`.
    declined: bool = false,

    pub fn deinit(self: *Overwrite, alloc: std.mem.Allocator) void {
        self.queue.deinit(alloc);
    }

    pub fn pending(self: *const Overwrite) bool {
        return self.queue.items.len > 0;
    }
};

/// Writes the focused buffer: to `target` (`:w <name>`, which also
/// renames it) or to its own file. `then` is what to do once it is
/// written, if it has to ask first.
pub fn save(self: *Ui, target: ?[]const u8, force: Force, then: Then) Result {
    const r = saveSlot(self, self.buf, target, force);
    if (r == .asked) self.overwrite.then = then;
    return r;
}

/// `save` for any buffer, so `:wa` can write the ones not on screen.
/// On `failed` the reason is on that buffer's status line; on `asked`
/// the buffer is queued in `Ui.overwrite` and the question is up.
pub fn saveSlot(self: *Ui, slot: *Slot, target: ?[]const u8, force: Force) Result {
    const dest = target orelse slot.ed.path orelse {
        slot.ed.setStatus("E32: No file name", .{});
        return .failed;
    };
    // `:w <name>` is let through: it writes a different file.
    if (target == null and !force.read_only and slot.ed.buf.format.read_only) {
        slot.ed.setStatus(Editor.read_only_write_msg, .{});
        return .failed;
    }
    if (!force.changed and writesOwnFile(slot, target) and
        diskwatch.changedSince(slot.doc.disk, diskglue.diskStamp(self, dest)))
    {
        ask(self, slot) catch return .failed;
        return .asked;
    }
    return if (writeSlot(self, slot, target, dest)) .written else .failed;
}

/// Whether a save to `target` writes the buffer's own file, the only one
/// zoe has a disk stamp for.
fn writesOwnFile(slot: *Slot, target: ?[]const u8) bool {
    const t = target orelse return true;
    const own = slot.ed.path orelse return false;
    return std.mem.eql(u8, t, own);
}

/// The write and its bookkeeping, once every check has passed. True
/// when the file was written.
fn writeSlot(self: *Ui, slot: *Slot, target: ?[]const u8, dest: []const u8) bool {
    // The other views of this document follow the fixup through the
    // journal, like any other edit.
    if (slot.ed.applySaveFixups(saveFixupsFor(self, slot)) catch false) {
        for (self.group_list.items) |g| {
            if (g.viewOf(slot.doc) != null) g.buffer_dirty = true;
        }
    }
    const text = slot.ed.buf.text(self.alloc) catch return false;
    defer self.alloc.free(text);
    const bytes = fileformat.encode(self.alloc, text, slot.ed.buf.format.line_ending) catch return false;
    defer self.alloc.free(bytes);

    _ = safewrite.write(self.alloc, self.io, dest, bytes) catch |err| {
        slot.ed.setStatus("E212: Can't write \"{s}\": {s}", .{ dest, @errorName(err) });
        return false;
    };
    // A file that mixed line endings has just been normalised.
    slot.ed.buf.format.mixed = false;

    if (target) |t| {
        // Every view of it: they are one file.
        for (self.group_list.items) |g| {
            for (g.buffers.items) |s| {
                if (s.doc == slot.doc and s != slot) s.ed.setPath(t) catch {};
            }
        }
        slot.ed.setPath(t) catch {};
        // The buffer is a different file now, so the cached absolute
        // path and whatever the servers were told about the old name
        // both stop being true.
        lspglue.invalidateAbs(self, slot);
        slot.doc.lsp_opened = false;
        // Saved under a new name, it may be another language now --
        // unless one was picked by hand, which goes with it.
        syntaxglue.languageFollowsRename(self, slot);
    }
    slot.ed.markSaved();
    // On disk for real now: the backup has nothing left to keep.
    backupglue.dropBackup(self, slot);
    // Our own write moves the mtime too; this is the version on disk
    // now, not an outside change to react to.
    slot.doc.disk = diskglue.diskStamp(self, slot.ed.path orelse dest);
    slot.doc.disk_warned = null;
    // A deleted file just came back.
    slot.doc.gone = false;
    lspglue.lspDidSave(self, slot);
    // The tab loses its `+` (and any deleted mark), and a `:w <name>`
    // also renamed it -- in every group showing the file.
    for (self.group_list.items) |g| {
        if (g.viewOf(slot.doc) != null) g.tabs_dirty = true;
    }
    slot.ed.setStatus("\"{s}\" {d}L written", .{ dest, slot.ed.buf.lineCount() });
    return true;
}

/// `:wa` -- writes every modified buffer, each document once however
/// many tabs show it. A buffer with no file name or a read-only one is
/// skipped and named on the status line, and the rest are still written
/// (vim's E141 / E505). True when nothing modified is left behind, which
/// is what `:wqa` needs before it may quit.
pub fn saveAll(self: *Ui, then: Then) bool {
    var written: usize = 0;
    var failed: ?*Slot = null;
    var failures: usize = 0;
    var asked: usize = 0;
    for (self.group_list.items, 0..) |g, gi| {
        for (g.buffers.items, 0..) |slot, si| {
            if (!slot.ed.buf.dirty) continue;
            if (shownEarlier(self, slot, gi, si)) continue;
            const r: Result = if (slot.ed.path == null) blk: {
                slot.ed.setStatus("E141: No file name for buffer", .{});
                break :blk .failed;
            } else if (slot.ed.buf.format.read_only) blk: {
                slot.ed.setStatus("E505: \"{s}\" is read-only (:w! it on its own)", .{slot.ed.path.?});
                break :blk .failed;
            } else saveSlot(self, slot, null, .{});
            switch (r) {
                .written => written += 1,
                .asked => asked += 1,
                .failed => {
                    failures += 1;
                    if (failed == null) failed = slot;
                },
            }
        }
    }
    self.status_dirty = true;
    // The question is on the status line and has the last word; `:wqa`
    // quits after it only if nothing else was left behind.
    if (asked > 0) {
        self.overwrite.then = if (failures == 0) then else .none;
        return false;
    }
    if (failed) |f| {
        // The first failure's reason, on the line that is shown, with how
        // many more there were.
        const why = self.alloc.dupe(u8, f.ed.status.items) catch return false;
        defer self.alloc.free(why);
        if (failures > 1) {
            self.buf.ed.setStatus("{s} (and {d} more not written)", .{ why, failures - 1 });
        } else {
            self.buf.ed.setStatus("{s}", .{why});
        }
        return false;
    }
    if (written == 0) {
        self.buf.ed.setStatus("no modified buffers", .{});
    } else {
        self.buf.ed.setStatus("{d} file{s} written", .{ written, if (written == 1) "" else "s" });
    }
    return true;
}

/// Queues `slot` for the overwrite question, asking now if it is first.
fn ask(self: *Ui, slot: *Slot) !void {
    for (self.overwrite.queue.items) |s| if (s == slot) return;
    try self.overwrite.queue.append(self.alloc, slot);
    if (self.overwrite.queue.items.len == 1) {
        self.overwrite.declined = false;
        askFirst(self);
    }
}

/// Puts the question about the first queued buffer on the focused
/// status line, which is the one on screen whichever buffer it is about.
fn askFirst(self: *Ui) void {
    const slot = self.overwrite.queue.items[0];
    self.buf.ed.setStatus("\"{s}\" changed on disk since it was read: overwrite? (y/n)", .{slot.ed.path orelse "[No Name]"});
    self.status_dirty = true;
}

/// The answer to the overwrite question: y writes the file as the buffer
/// has it, n leaves both alone, Escape is n. Any other key asks again.
/// Then the next queued buffer is asked about, and after the last one
/// a `:wq` / `:wqa` quits if every answer was y.
pub fn overwriteKey(self: *Ui, k: glyphwire.KeyEvent) !void {
    self.status_dirty = true;
    // The same key comes again as `text`, which must not reach the
    // editor once the question is gone.
    if (!k.ctrl() and k.key.isLetter()) self.swallow_text = .any;
    const answer: u8 = if (k.key == .escape) 'n' else if (k.ctrl() or k.alt()) 0 else k.key.letter() orelse 0;
    const slot = self.overwrite.queue.items[0];
    switch (answer) {
        // The read-only check was passed (or forced) when it was asked.
        'y' => if (saveSlot(self, slot, null, .{ .read_only = true, .changed = true }) != .written) {
            self.overwrite.declined = true;
        },
        'n' => {
            self.overwrite.declined = true;
            slot.ed.setStatus("\"{s}\" not written", .{slot.ed.path orelse "[No Name]"});
        },
        else => return askFirst(self),
    }
    _ = self.overwrite.queue.orderedRemove(0);
    // What the answer did, on the line that is shown.
    if (slot != self.buf) self.buf.ed.setStatus("{s}", .{slot.ed.status.items});
    if (self.overwrite.pending()) return askFirst(self);

    const then = self.overwrite.then;
    self.overwrite.then = .none;
    if (then == .quit and !self.overwrite.declined) self.quitChecked(false);
}

/// Whether `slot`'s document already came up in an earlier group or tab
/// of the `:wa` walk -- it was written (or refused) there.
fn shownEarlier(self: *Ui, slot: *Slot, gi: usize, si: usize) bool {
    for (self.group_list.items[0 .. gi + 1], 0..) |g, i| {
        const end = if (i == gi) si else g.buffers.items.len;
        for (g.buffers.items[0..end]) |s| if (s.doc == slot.doc) return true;
    }
    return false;
}

/// What a save of `slot` does to its text: the buffer's own `:set`
/// overrides over its language's and the global config's.
pub fn saveFixupsFor(self: *Ui, slot: *Slot) Editor.SaveFixups {
    const lang = syntaxglue.languageOf(self, slot);
    var fx: Editor.SaveFixups = if (self.config) |*cfg|
        cfg.saveFixups(lang)
    else
        langconf.saveFixupsFor(langconf.default_save_fixups, &langconf.default_language_settings, lang);
    const f = slot.ed.buf.format;
    if (f.trim_trailing_whitespace) |v| fx.trim_trailing_whitespace = v;
    if (f.insert_final_newline) |v| fx.insert_final_newline = v;
    return fx;
}

/// `config.line_ending`, or LF with no config.
pub fn defaultLineEnding(self: *const Ui) fileformat.LineEnding {
    const cfg = self.config orelse return .lf;
    return cfg.line_ending;
}

/// Whether this user may write `path`. Only a definite refusal counts:
/// a file that can't be checked for any other reason is assumed
/// writable, and the save reports whatever really goes wrong.
pub fn writable(self: *Ui, path: []const u8) bool {
    std.Io.Dir.cwd().access(self.io, path, .{ .write = true }) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem => return false,
        else => return true,
    };
    return true;
}
