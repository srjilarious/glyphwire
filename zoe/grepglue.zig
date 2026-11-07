// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! Find in files' side of `Ui` (Ctrl+Shift+F, `:grep [pattern]`): opening
//! and closing the popup (`zoe/greppopup.zig`), the debounce between the
//! pattern changing and ripgrep running, taking the hits the background
//! search (`zoe/grepsearch.zig`) publishes each turn, and opening the
//! picked one. `Ui` methods moved out of ui.zig and aliased back.
//!
//! The search covers the sidebar's folders, from zoe's working
//! directory: with one folder that is the working directory, ripgrep
//! gets no path and lists paths relative to it, which `:e` and the tab
//! strip then show the same way. With several, each folder is named and
//! the paths come back absolute, shown relative to the working directory
//! where they are under it.

const std = @import("std");
const glyphwire = @import("glyphwire");
const syntax = @import("applib").syntax;
const grepsearch = @import("grepsearch.zig");
const greppopup = @import("greppopup.zig");
const syntaxglue = @import("syntaxglue.zig");

const ui = @import("ui.zig");
const Ui = ui.Ui;
const hoverui = @import("hoverui.zig");
const completionui = @import("completionui.zig");
const pickglue = @import("pickglue.zig");
const render_ui = @import("render.zig");
const treepane = @import("treepane.zig");

/// Ctrl+Shift+F, and `:grep` with no pattern: the popup, holding the last
/// pattern and its results. A second Ctrl+Shift+F closes it.
pub fn openGrep(self: *Ui) !void {
    if (self.grep.popup.isOpen()) {
        closeGrep(self);
        return;
    }
    // Only one modal popup at a time.
    treepane.cancelFind(self);
    _ = hoverui.close(self);
    completionui.closeCompletion(self);
    if (self.finder.isOpen()) self.finder.close();
    if (self.palette.isOpen()) self.palette.close();
    if (self.ext.list.isOpen()) self.ext.list.close();
    if (self.theme_picker.popup.isOpen()) self.theme_picker.popup.close();
    pickglue.closePick(self);

    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = std.process.currentPath(self.io, &cwd_buf) catch 0;
    try self.grep.popup.open(cwd_buf[0..n]);
    self.status_dirty = true;
}

/// `:grep <pattern>`: the popup with that pattern, searched at once.
pub fn openGrepWith(self: *Ui, pattern: []const u8) !void {
    if (!self.grep.popup.isOpen()) try openGrep(self);
    try self.grep.popup.query.setText(self.alloc, pattern);
    runGrep(self);
}

/// Closes the popup and stops a search still running. The pattern and
/// the results stay for the next open.
pub fn closeGrep(self: *Ui) void {
    if (!self.grep.popup.isOpen()) return;
    self.grep.popup.close();
    self.timers.disarm(.grep);
    if (self.grep.search.running()) {
        self.grep.search.cancel();
        // Cut short: what is there is all there will be.
        self.grep.popup.state = .done;
    }
    self.status_dirty = true;
}

/// Starts ripgrep on the current pattern now. An empty pattern just
/// clears the list.
pub fn runGrep(self: *Ui) void {
    self.timers.disarm(.grep);
    self.grep.search.cancel();
    self.grep.popup.reset();
    const pattern = self.grep.popup.query.text();
    if (pattern.len == 0) return;

    var paths: std.ArrayList([]const u8) = .empty;
    defer paths.deinit(self.alloc);
    const roots = self.tree.roots.items;
    const only_cwd = roots.len == 1 and std.mem.eql(u8, roots[0].path, self.grep.popup.cwd);
    if (!only_cwd) {
        for (roots) |r| paths.append(self.alloc, r.path) catch return;
    }
    self.grep.search.start(pattern, self.grep.popup.opts, self.grep.popup.cwd, paths.items) catch {
        self.grep.popup.state = .missing;
    };
}

/// Each turn: the hits published since the last one.
pub fn drainGrep(self: *Ui) void {
    if (!self.grep.search.running()) return;
    const taken = self.grep.search.take() catch return;
    defer self.alloc.free(taken.files);
    self.grep.popup.addResults(taken.files) catch {
        for (taken.files) |f| f.deinit(self.alloc);
    };
    if (taken.done) self.grep.popup.state = if (taken.truncated) .truncated else .done;
}

pub fn grepKey(self: *Ui, k: glyphwire.KeyEvent) !void {
    // The chord that opened it closes it.
    if (self.keymaps.lookup(self.keyScope(), k.key, k.mods) == .findInFiles) {
        closeGrep(self);
        return;
    }
    switch (self.grep.popup.key(k)) {
        .none => {},
        .cancel => closeGrep(self),
        .accept => try acceptGrep(self),
        .edited => self.timers.armIn(self.io, .grep, grepsearch.debounce_ms),
        .options => {
            // Alt+R / Alt+C also come as typed text.
            self.swallow_text = .any;
            runGrep(self);
        },
    }
}

pub fn grepText(self: *Ui, t: []const u8) !void {
    if (try self.grep.popup.text(t)) self.timers.armIn(self.io, .grep, grepsearch.debounce_ms);
}

pub fn grepClick(self: *Ui, cell: glyphwire.CellPos) !void {
    switch (self.grep.popup.click(cell)) {
        .handled => {},
        .closed => closeGrep(self),
        .accept => try acceptGrep(self),
    }
}

/// Opens the selected hit: its file in the focused group, the cursor on
/// the match, the place left pushed on the jumplist so Ctrl+O comes back.
fn acceptGrep(self: *Ui) !void {
    const t = self.grep.popup.target() orelse return;
    // Copied: closing the popup leaves the results, but opening a file
    // can take long enough for nothing to be borrowed across it safely.
    const path = try self.alloc.dupe(u8, t.path);
    defer self.alloc.free(path);
    const line = t.line;
    const column = t.column;
    closeGrep(self);

    self.pushJump();
    self.openFile(path) catch |err| {
        self.buf.ed.setStatus("E484: Can't open {s} ({t})", .{ path, err });
        self.status_dirty = true;
        return;
    };
    self.setFocus(.buffer);
    self.gotoLineColumn(line, column);
}

/// What the preview highlights with.
pub fn grepHighlighting(self: *Ui) greppopup.Highlighting {
    return .{
        .registry = if (self.grammars) |*g| g else null,
        .langs = syntaxglue.langs(self),
        .theme = syntax.Theme.fromTheme(&self.th.theme),
    };
}

/// Find in files: the popup and the ripgrep run behind it.
pub const Grep = struct {
    /// Find in files (Ctrl+Shift+F, `:grep`): the popup, modal like the
    /// palette, and the ripgrep run behind it (`zoe/grepglue.zig`).
    popup: greppopup.Popup,
    search: grepsearch.Search,
};
