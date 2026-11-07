// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! zoe's side of writing files: `:w`, `:w!`, `:wa`, Ctrl+S, and the save
//! settings they apply. `Ui` methods moved out of ui.zig and aliased
//! back, like the other glue files.
//!
//! A save is three steps. The fixups run on the buffer itself
//! (`Editor.applySaveFixups`: trailing whitespace, the final newline), so
//! what is on screen is what was written and one `u` undoes them. The
//! text is then encoded in the file's own line ending
//! (`fileformat.encode`), which is how a CRLF file stays CRLF through any
//! edit. Last, the bookkeeping: the buffer clean, its backup gone, the
//! disk stamp current, the language servers told.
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
const diskglue = @import("diskglue.zig");
const backupglue = @import("backupglue.zig");
const lspglue = @import("lspglue.zig");
const syntaxglue = @import("syntaxglue.zig");
const Slot = ui.Slot;

/// Writes the focused buffer: to `target` (`:w <name>`, which also
/// renames it) or to its own file. `force` is the `!` form: a read-only
/// buffer is only written with it.
pub fn save(self: *Ui, target: ?[]const u8, force: bool) void {
    _ = saveSlot(self, self.buf, target, force);
}

/// `save` for any buffer, so `:wa` can write the ones not on screen.
/// True when the file was written; otherwise the reason is on that
/// buffer's status line.
pub fn saveSlot(self: *Ui, slot: *Slot, target: ?[]const u8, force: bool) bool {
    const dest = target orelse slot.ed.path orelse {
        slot.ed.setStatus("E32: No file name", .{});
        return false;
    };
    // `:w <name>` is let through: it writes a different file.
    if (target == null and !force and slot.ed.buf.format.read_only) {
        slot.ed.setStatus(Editor.read_only_write_msg, .{});
        return false;
    }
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

    std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = dest, .data = bytes }) catch {
        slot.ed.setStatus("E212: Can't open file for writing: {s}", .{dest});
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
pub fn saveAll(self: *Ui) bool {
    var written: usize = 0;
    var failed: ?*Slot = null;
    var failures: usize = 0;
    for (self.group_list.items, 0..) |g, gi| {
        for (g.buffers.items, 0..) |slot, si| {
            if (!slot.ed.buf.dirty) continue;
            if (shownEarlier(self, slot, gi, si)) continue;
            const ok = if (slot.ed.path == null) blk: {
                slot.ed.setStatus("E141: No file name for buffer", .{});
                break :blk false;
            } else if (slot.ed.buf.format.read_only) blk: {
                slot.ed.setStatus("E505: \"{s}\" is read-only (:w! it on its own)", .{slot.ed.path.?});
                break :blk false;
            } else saveSlot(self, slot, null, false);
            if (ok) {
                written += 1;
            } else {
                failures += 1;
                if (failed == null) failed = slot;
            }
        }
    }
    self.status_dirty = true;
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
    var fx: Editor.SaveFixups = if (self.hl_config) |*cfg|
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
    const cfg = self.hl_config orelse return .lf;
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
