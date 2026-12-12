// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! zoe's file tree pane: its keys, scrolling, the tree search (`/` in
//! the tree, and the finder's scopes), and creating or renaming entries
//! in place, deleting them, and the sidebar's own cut/copy/paste of
//! files, and showing or hiding it. The pane's state -- layer, scroll,
//! what is painted where, and the search, name field, clipboard or
//! question it has going -- is `Ui.side` (`Sidebar`); the folders it
//! lists are `Ui.tree` (`tree.zig`).

const std = @import("std");
const glyphwire = @import("glyphwire");
const tree_mod = @import("tree.zig");
const fsops = @import("applib").fsops;
const fileops = @import("applib").fileops;
const trash_mod = @import("applib").trash;
const homepath = @import("applib").homepath;
const lineedit = @import("applib").lineedit;

const zoe_workspace = @import("workspace.zig");
const ui = @import("ui.zig");
const Ui = ui.Ui;
const Bounds = ui.Bounds;
const workspaceglue = @import("workspaceglue.zig");
const diskglue = @import("diskglue.zig");
const lspglue = @import("lspglue.zig");
const render_ui = @import("render.zig");
const syntaxglue = @import("syntaxglue.zig");
const tree_scroll_margin = ui.tree_scroll_margin;
const tree_trailing_rows = ui.tree_trailing_rows;

/// The tree layer's content grid, which is also exactly what
/// `renderTree` paints -- one definition, so the grid can never be
/// bigger than the rows written into it.
///
/// The listing, but never smaller than the viewport *at its current
/// scroll offset*. Sizing it to the listing alone leaves the rows
/// past the end transparent whenever the host is still scrolled down
/// into a listing that just got shorter (a collapsed directory), and
/// a transparent sidebar row shows the shell's scrollback through it.
/// `clampTreeScroll` pulls the offset back too, so in practice these
/// max out at the listing; this is the half that cannot be raced.
pub fn treeContentRows(self: *const Ui) usize {
    return @max(treeListedRows(self) + tree_trailing_rows, self.side.scroll.row + self.side.bounds.rows);
}

/// Rows the listing occupies: the tree's entries, plus the virtual
/// row a create's name field is drawn on.
pub fn treeListedRows(self: *const Ui) usize {
    const extra: usize = if (self.side.edit) |te| @intFromBool(te.inserts()) else 0;
    return self.tree.len() + extra;
}

/// The entry drawn on pane row `r`: the tree's own, shifted down one
/// past a create's virtual row.
pub fn treeRowEntry(self: *const Ui, r: usize) ?tree_mod.Entry {
    if (self.side.edit) |te| {
        if (te.inserts() and r > te.row) return self.tree.at(r - 1);
    }
    return self.tree.at(r);
}

pub fn treeContentCols(self: *const Ui) usize {
    return @max(self.tree.widestCols(), self.side.scroll.col + self.side.bounds.cols);
}

/// Pulls the tree's scroll offset back when the listing shrank under
/// it, so the viewport keeps showing entries rather than the blank
/// rows past the last one.
pub fn clampTreeScroll(self: *Ui) void {
    const rows = self.side.bounds.rows;
    if (rows == 0) return;
    const max_top = (self.tree.len() + tree_trailing_rows) -| rows;
    if (self.side.scroll.row <= max_top) return;
    self.side.scroll.row = max_top;
    // Immediate rather than batched, unlike `scrollTreeToCursor`: the
    // caller is about to shrink the content grid around this offset,
    // and the host has to have pulled the viewport back first.
    self.side.scroll_pending = null;
    self.client.setLayerScrollOffset(self.side.layer, max_top, self.side.scroll.col) catch {};
}

/// Whether the named key is one of the tree pane's own cursor
/// commands -- the set a running search is cancelled by.
///
/// This is a *closed list*, not "everything the search didn't
/// consume", and the difference is the whole point. **Every printable
/// keystroke is delivered twice**: once as a `key` notification and
/// once as `text` (it is why the Ctrl+letter chords in `handleInput`
/// can match on `k.key` at all). Cancelling on any unrecognised key
/// therefore killed the search on the `key` half of the very
/// keystroke whose `text` half was about to extend it -- typing in
/// the tree searched nothing, and the prompt reappearing on the next
/// trigger looked like a search that had simply found no match.
///
/// `escape` is deliberately absent: while a search is up
/// `findKey` has already taken it, and with no search there is
/// nothing to cancel.
pub fn endsTreeSearch(key: glyphwire.Key) bool {
    return switch (key) {
        .down, .up, .page_down, .page_up, .home, .end, .enter => true,
        else => false,
    };
}

pub fn treeKey(self: *Ui, ev: glyphwire.KeyEvent) !void {
    // So does the name field, and it never lets a key through.
    if (self.side.edit != null) return treeEditKey(self, ev);
    // As does a delete question.
    if (self.side.ask != null) return treeAskKey(self, ev);

    // A search owns the keyboard while it is up, the way the Ctrl+P
    // popup does: Tab steps the candidates, Backspace shortens the
    // prefix, Enter takes the row and Escape drops the search.
    if (self.side.find != null and try findKey(self, ev)) return;

    // Moving the cursor by hand ends a running search -- the prefix
    // stops describing where the cursor is. Gated on the command set
    // rather than on "anything findKey didn't want", which is the
    // distinction `endsTreeSearch` exists to make.
    const key = ev.key;
    if (endsTreeSearch(key)) cancelFind(self);

    if (key == .down) treeMove(self, 1);
    if (key == .up) treeMove(self, -1);
    if (key == .page_down) treeMove(self, @intCast(treePageRows(self)));
    if (key == .page_up) treeMove(self, -@as(i64, @intCast(treePageRows(self))));
    if (key == .home) treeGoto(self, 0);
    if (key == .end) treeGoto(self, self.tree.len() -| 1);
    if (key == .enter) try treeActivate(self);
    if (key == .escape) self.setFocus(.buffer);
    // salacommander's keys for the same three, alongside `a` and `r`
    // (`treeText`): F2 renames, F7 makes a directory, Shift+F4 a file.
    if (key == .F2) try startTreeRename(self);
    if (key == .F7) try startTreeCreate(self, .create_dir);
    if (key == .F4 and ev.mods.shift) try startTreeCreate(self, .create);
    // And its delete pair, alongside `d` and `D`: F8 to the trash,
    // Shift+F8 for good.
    if (key == .F8) try startTreeAsk(self, if (ev.mods.shift) .delete else .trash);
}

/// How far Page Up / Page Down move in the tree: `tree_page_lines`
/// from `zoe.conf.lua`, or by default a viewport less one row of
/// overlap, so the entry that was at the edge is still on screen to
/// read from.
///
/// The *default* is deliberately not the buffer pane's rule. That one
/// moves a flat `page_lines` (default 35) whatever the pane's height,
/// because a jump in a file is a jump through text and the window it
/// happens to be seen through is incidental. A jump in a listing is a
/// jump through what is on screen, so the screen sets it -- which
/// also means it stays right when the sidebar is resized, with
/// nothing to keep in sync. The two are separate keys for that
/// reason, rather than one governing both panes.
pub fn treePageRows(self: *const Ui) usize {
    if (self.config) |cfg| {
        if (cfg.tree_page_lines >= 1) return cfg.tree_page_lines;
    }
    return @max(1, self.side.bounds.rows -| 1);
}

/// Tree navigation reuses vim's own keys, so switching panes doesn't
/// switch keyboards -- which is also why type-to-find needs a trigger
/// rather than starting on any letter the way salacommander's does:
/// here the letters are already commands. `f` searches what is on
/// screen, `/` searches the whole tree. See `TreeFind`.
pub fn treeText(self: *Ui, text: []const u8) !void {
    if (self.side.edit != null) return treeEditText(self, text);
    if (self.side.ask != null) return treeAskText(self, text);
    if (self.side.find != null) return findText(self, text);

    var it = (std.unicode.Utf8View.init(text) catch return).iterator();
    while (it.nextCodepointSlice()) |cp| {
        if (cp.len != 1) continue;
        switch (cp[0]) {
            'j' => treeMove(self, 1),
            'k' => treeMove(self, -1),
            'g' => treeGoto(self, 0),
            'G' => treeGoto(self, self.tree.len() -| 1),
            ' ', 'l' => try treeActivate(self),
            'h' => treeMove(self, -1),
            'q' => self.setFocus(.buffer),
            'f' => try startFind(self, .visible),
            '/' => try startFind(self, .deep),
            // nvim-tree's: `a` adds (a trailing `/` makes it a
            // folder), `r` renames. Whatever else this chunk held is
            // dropped -- it arrived before the field was there.
            'a' => return startTreeCreate(self, .create),
            'r' => return startTreeRename(self),
            // Also nvim-tree's: `d` deletes (to the trash here, after a
            // y/n; `D` for good), `x` cuts, `c` copies, `p` pastes into
            // the folder under the cursor. The question owns the
            // keyboard from here, like the field.
            'd' => return startTreeAsk(self, .trash),
            'D' => return startTreeAsk(self, .delete),
            'x' => try treeClipTake(self, true),
            'c' => try treeClipTake(self, false),
            'p' => return treePaste(self),
            else => {},
        }
    }
}

pub fn treeMove(self: *Ui, delta: i64) void {
    const n = self.tree.len();
    if (n == 0) return;
    const next = @as(i64, @intCast(self.tree.cursor)) + delta;
    treeGoto(self, @intCast(std.math.clamp(next, 0, @as(i64, @intCast(n - 1)))));
}

/// Puts the cursor on `index` and follows it with the viewport. The
/// one way the cursor moves, so the scroll and the repaint can't be
/// forgotten at a call site.
pub fn treeGoto(self: *Ui, index: usize) void {
    if (self.tree.len() == 0) return;
    self.tree.cursor = @min(index, self.tree.len() - 1);
    scrollTreeToCursor(self);
    // Nothing but the highlight moved -- see `TreeDirty`.
    render_ui.markTreeDirty(self, .selection);
}

/// Ctrl+Shift+E: finds the focused group's file in the sidebar. The tree
/// is shown if it was hidden, the folders down to the file are opened,
/// and the cursor lands on it and is scrolled into view. The keyboard
/// stays where it was -- in the editor, or in the tree if it was there
/// -- so this can be a glance at where a file lives as well as a way to
/// act on it.
pub fn revealInTree(self: *Ui) !void {
    const abs = lspglue.slotAbs(self, self.buf) orelse {
        self.buf.ed.setStatus("No file to reveal: the buffer has no name", .{});
        self.status_dirty = true;
        return;
    };
    // A search's candidates and an edit field's row are indices into the
    // listing the reveal is about to open folders in.
    cancelFind(self);
    cancelTreeEdit(self);
    const index = (try self.tree.revealPath(self.io, abs)) orelse {
        // Outside every root, or hidden while hidden files are.
        self.buf.ed.setStatus("\"{s}\" isn't in the file tree", .{abs});
        self.status_dirty = true;
        return;
    };
    // A hidden tree's pane only gets its rows from the `layout` its
    // showing triggers, so the scroll waits for that.
    if (!self.side.visible) {
        try setTreeVisible(self, true);
        self.side.reveal_pending = true;
    }
    // Opened folders added rows: the layer's grid grows to hold them
    // before the cursor is scrolled to (the host clamps the offset to
    // the grid), and the whole tree repaints, not just the highlight
    // `treeGoto` marks.
    try self.syncContentSizes();
    treeGoto(self, index);
    render_ui.markTreeDirty(self, .full);
}

/// Keeps the tree's cursor inside the host-scrolled viewport by
/// queueing a new `scroll_offset`, since the host has no idea zoe has
/// a cursor. Queued rather than sent so it rides out in the same
/// batch as the frame it belongs to (`Sidebar.scroll_pending`).
///
/// The cursor is kept `tree_scroll_margin` rows clear of both edges
/// rather than merely on screen -- vim's `scrolloff`, and here it is
/// load-bearing rather than a comfort: the host draws the horizontal
/// scrollbar *over* the pane's bottom row, so a cursor allowed to sit
/// on that row is a highlighted entry you cannot read. The margin is
/// capped to half the viewport so it still behaves in a short pane,
/// and the clamp at the end is what lets the end of the listing win
/// -- there the trailing blank row (`tree_trailing_rows`) is what
/// takes the scrollbar instead.
pub fn scrollTreeToCursor(self: *Ui) void {
    scrollTreeToRow(self, self.tree.cursor, self.tree.len());
}

/// `scrollTreeToCursor` for any row of a `len`-row listing -- the
/// name field's, which sits in a listing one row longer than the
/// tree while a create is being typed.
pub fn scrollTreeToRow(self: *Ui, row: usize, len: usize) void {
    const rows = self.side.bounds.rows;
    if (rows == 0) return;
    const top = treeScrollTop(row, self.side.scroll.row, rows, len);
    if (top == self.side.scroll.row) return;

    self.side.scroll.row = top;
    self.side.scroll_pending = .{ .row = top, .col = self.side.scroll.col };
}

/// Where the tree's viewport has to sit for a cursor at `cursor`,
/// given the current offset `top`, a `rows`-tall pane and a `len`
/// entry listing. Pure, so `tests/zoe_files_tests.zig` can pin the margin
/// arithmetic -- which is all off-by-ones, and the cost of getting
/// one wrong is an entry highlighted underneath the scrollbar.
pub fn treeScrollTop(cursor: usize, top: usize, rows: usize, len: usize) usize {
    const margin = @min(tree_scroll_margin, (rows -| 1) / 2);
    var out = top;
    if (cursor < out + margin) out = cursor -| margin;
    if (cursor + margin >= out + rows) out = (cursor + margin + 1) -| rows;
    // Never past the end of the content: the last entries have
    // nothing below them to scroll into, and the margin gives way to
    // the trailing blank row, which is what takes the scrollbar there.
    return @min(out, (len + tree_trailing_rows) -| rows);
}

/// Enter/Space on a directory expands it, on a file opens it.
pub fn treeActivate(self: *Ui) !void {
    const entry = self.tree.at(self.tree.cursor) orelse return;
    if (entry.is_dir) {
        try self.tree.toggle(self.io, self.tree.cursor);
        // A collapse can leave the host scrolled past the end of the
        // shortened listing; pull it back before the grid is resized
        // around it.
        clampTreeScroll(self);
        try self.syncContentSizes();
        // A collapse can leave the cursor inside the bottom margin of
        // a listing that just got shorter -- `clampTreeScroll` only
        // pulls the viewport back off the end, it knows nothing about
        // the cursor. Queued after the grid resize, so it rides out
        // with the repaint below.
        scrollTreeToCursor(self);
        // The listing itself changed shape.
        render_ui.markTreeDirty(self, .full);
        return;
    }
    try self.openFile(entry.path);
    self.setFocus(.buffer);
}

/// Opens a search in `scope` (see `FindScope`). A `.deep` one walks
/// the whole tree first, which is the only expensive thing either
/// scope does and is why it happens once, here, rather than per
/// keystroke.
pub fn startFind(self: *Ui, scope: FindScope) !void {
    cancelFind(self);
    var find: TreeFind = .{ .scope = scope, .anchor = self.tree.cursor };
    errdefer find.deinit(self.alloc);
    if (scope == .deep) {
        const roots = try self.tree.rootPaths(self.alloc);
        defer self.alloc.free(roots);
        find.deep = try tree_mod.deepListRoots(self.alloc, self.io, roots, self.tree.visible);
    }
    self.side.find = find;
    self.status_dirty = true;
}

/// `a` / Shift+F4 (`.create`) and F7 (`.create_dir`): opens the name
/// field for a new entry in the directory under the cursor -- the row
/// itself when it is a directory, else the one it is in -- expanding
/// that directory so the new row has a place among its children.
pub fn startTreeCreate(self: *Ui, kind: TreeEdit.Kind) !void {
    cancelFind(self);
    cancelTreeEdit(self);
    const dir = try self.alloc.dupe(u8, self.tree.dirFor(self.tree.cursor));
    errdefer self.alloc.free(dir);
    const old_name = try self.alloc.dupe(u8, "");
    errdefer self.alloc.free(old_name);

    var row: usize = 0;
    var depth: usize = 0;
    if (try self.tree.openDirRow(self.io, dir)) |index| {
        row = index + 1;
        depth = self.tree.entries.items[index].depth + 1;
        self.tree.cursor = index;
    }
    self.side.edit = .{ .kind = kind, .dir = dir, .old_name = old_name, .row = row, .depth = depth };
    showTreeEdit(self);
}

/// `r` / F2: opens the name field over the entry under the cursor,
/// filled with its name and the caret before a file's extension --
/// salacommander's F2 rule (`fsops.renameCaret`). Ctrl+U from there
/// leaves just the extension to type in front of.
pub fn startTreeRename(self: *Ui) !void {
    cancelFind(self);
    cancelTreeEdit(self);
    const e = self.tree.at(self.tree.cursor) orelse return;
    // A workspace folder's header is the folder itself, not a name in
    // some parent zoe is showing; `:rmfolder` is what takes it out of
    // the sidebar.
    if (e.is_root) {
        self.buf.ed.setStatus("E: \"{s}\" is a workspace folder; rename it outside zoe", .{e.name});
        self.status_dirty = true;
        return;
    }
    const dir = try self.alloc.dupe(u8, std.fs.path.dirname(e.path) orelse self.tree.roots.items[e.root].path);
    errdefer self.alloc.free(dir);
    const old_name = try self.alloc.dupe(u8, e.name);
    errdefer self.alloc.free(old_name);
    var field = try lineedit.LineEdit.init(self.alloc, e.name);
    errdefer field.deinit(self.alloc);
    _ = field.moveTo(fsops.renameCaret(e.name, e.is_dir));
    self.side.edit = .{
        .kind = .rename,
        .field = field,
        .dir = dir,
        .old_name = old_name,
        .row = self.tree.cursor,
        .depth = e.depth,
    };
    showTreeEdit(self);
}

/// Puts a just-opened field on screen: the keyboard in the tree, the
/// grid one row longer for a create, the field's row scrolled into
/// view, and the listing repainted around it. Can't fail: the field
/// already owns its strings, so the callers' cleanup is behind them.
pub fn showTreeEdit(self: *Ui) void {
    const te = &self.side.edit.?;
    self.setFocus(.tree);
    self.syncContentSizes() catch {};
    scrollTreeToRow(self, te.row, treeListedRows(self));
    render_ui.markTreeDirty(self, .full);
    self.status_dirty = true;
}

/// Closes the name field without doing anything. Safe to call when
/// there is none.
pub fn cancelTreeEdit(self: *Ui) void {
    var te = self.side.edit orelse return;
    te.deinit(self.alloc);
    self.side.edit = null;
    clampTreeScroll(self);
    self.syncContentSizes() catch {};
    render_ui.markTreeDirty(self, .full);
    self.status_dirty = true;
}

/// A named key while the field is up. It owns the keyboard: whatever
/// the field doesn't use is swallowed rather than moving a cursor the
/// field is drawn relative to.
pub fn treeEditKey(self: *Ui, ev: glyphwire.KeyEvent) !void {
    const te = &self.side.edit.?;
    switch (te.field.handleKey(ev.key, ev.mods)) {
        .submit => try commitTreeEdit(self),
        .cancel => cancelTreeEdit(self),
        .edited => {
            te.err = null;
            self.side.edit_dirty = true;
            self.status_dirty = true;
        },
        .moved => self.side.edit_dirty = true,
        .ignored => {},
    }
}

/// Typed text while the field is up.
pub fn treeEditText(self: *Ui, text: []const u8) !void {
    const te = &self.side.edit.?;
    if (!try te.field.insert(self.alloc, text)) return;
    te.err = null;
    self.side.edit_dirty = true;
    self.status_dirty = true;
}

/// Enter in the field. A name that can't be used (exists already, has
/// a `..`, or a `/` in a rename) keeps the field open with the reason
/// on the statusline; anything else closes it, re-reads the tree and
/// puts the cursor on the result. A new file also opens in a tab, with
/// the keyboard there -- making one is a prelude to typing in it.
pub fn commitTreeEdit(self: *Ui) !void {
    const te = &self.side.edit.?;
    const name = te.field.text();
    // An empty field, or a rename left as it was, is a change of mind.
    if (name.len == 0 or (te.kind == .rename and std.mem.eql(u8, name, te.old_name))) {
        return cancelTreeEdit(self);
    }

    switch (te.kind) {
        .rename => {
            fsops.renameInDir(self.io, self.alloc, te.dir, te.old_name, name) catch |err| {
                te.err = treeEditError(err);
                self.status_dirty = true;
                return;
            };
            const old_abs = try std.fs.path.join(self.alloc, &.{ te.dir, te.old_name });
            defer self.alloc.free(old_abs);
            const new_abs = try std.fs.path.join(self.alloc, &.{ te.dir, name });
            defer self.alloc.free(new_abs);
            retargetBuffers(self, old_abs, new_abs);
            cancelTreeEdit(self);
            try diskglue.refreshTree(self, new_abs);
        },
        .create, .create_dir => {
            fsops.checkNewPath(name) catch |err| {
                te.err = treeEditError(err);
                self.status_dirty = true;
                return;
            };
            const as_dir = te.kind == .create_dir or std.mem.endsWith(u8, name, "/");
            const abs = try std.fs.path.join(self.alloc, &.{ te.dir, std.mem.trimEnd(u8, name, "/") });
            defer self.alloc.free(abs);
            const made = if (as_dir) fsops.makeDir(self.io, abs) else fsops.makeFile(self.io, abs);
            made catch |err| {
                te.err = treeEditError(err);
                self.status_dirty = true;
                return;
            };
            cancelTreeEdit(self);
            try diskglue.refreshTree(self, abs);
            if (!as_dir) {
                try self.openFile(abs);
                self.setFocus(.buffer);
            }
        },
        .paste => {
            fsops.checkNewName(name) catch |err| {
                te.err = treeEditError(err);
                self.status_dirty = true;
                return;
            };
            const dest = try std.fs.path.join(self.alloc, &.{ te.dir, name });
            defer self.alloc.free(dest);
            if (fsops.exists(self.io, dest)) {
                te.err = treeEditError(error.PathAlreadyExists);
                self.status_dirty = true;
                return;
            }
            cancelTreeEdit(self);
            try pasteTo(self, dest);
        },
    }
}

/// The statusline text for a create or rename that didn't take.
pub fn treeEditError(err: anyerror) []const u8 {
    return switch (err) {
        error.PathAlreadyExists => "E: that name already exists",
        error.InvalidName => "E: not a usable name (no `/` in a rename, no `.` or `..` parts)",
        error.EmptyName => "E: the name is empty",
        error.AccessDenied, error.PermissionDenied => "E: permission denied",
        error.FileNotFound => "E: it is no longer there",
        else => "E: the filesystem refused it",
    };
}

/// After a rename on disk: every open buffer on the renamed file, or
/// anywhere under a renamed directory, follows it to the new path --
/// otherwise its next `:w` would quietly recreate the old name. The
/// language servers are told the old document closed; the buffer
/// reopens under its new name on the next sync, the same as `:w
/// <newname>` does it.
pub fn retargetBuffers(self: *Ui, old_abs: []const u8, new_abs: []const u8) void {
    for (self.group_list.items) |g| {
        for (g.buffers.items) |slot| {
            const abs = lspglue.slotAbs(self, slot) orelse continue;
            const rest: []const u8 = if (std.mem.eql(u8, abs, old_abs))
                ""
            else if (std.mem.startsWith(u8, abs, old_abs) and abs.len > old_abs.len and abs[old_abs.len] == '/')
                abs[old_abs.len..]
            else
                continue;
            const moved = std.mem.concat(self.alloc, u8, &.{ new_abs, rest }) catch continue;
            defer self.alloc.free(moved);

            lspglue.lspDidClose(self, slot);
            slot.ed.setPath(moved) catch continue;
            lspglue.invalidateAbs(self, slot);
            slot.doc.lsp_opened = false;
            // A language picked by hand moves with the file.
            syntaxglue.languageFollowsRename(self, slot);
            g.tabs_dirty = true;
        }
    }
    self.status_dirty = true;
}

/// `c` (`cut` false) / `x` / Ctrl+Shift+X: puts the entry under the
/// cursor on the sidebar's clipboard (`TreeClip`), replacing whatever
/// was there. Nothing moves until `p`.
pub fn treeClipTake(self: *Ui, cut: bool) !void {
    cancelFind(self);
    const e = self.tree.at(self.tree.cursor) orelse return;
    // Copying a workspace folder somewhere is fine; moving it out from
    // under its own header is `:rmfolder`'s business, as for `r`.
    if (cut and e.is_root) {
        self.buf.ed.setStatus("E: \"{s}\" is a workspace folder; move it outside zoe", .{e.name});
        self.status_dirty = true;
        return;
    }
    const path = try self.alloc.dupe(u8, e.path);
    dropTreeClip(self);
    self.side.clip = .{ .path = path, .cut = cut, .is_dir = e.is_dir };
    if (cut) {
        self.buf.ed.setStatus(" Cut {s}  (p in another folder moves it there)", .{e.name});
    } else {
        self.buf.ed.setStatus(" Copied {s}  (p pastes a copy into the folder under the cursor)", .{e.name});
    }
    self.status_dirty = true;
    // A cut row is drawn dim, and an earlier one isn't any more.
    render_ui.markTreeDirty(self, .full);
}

/// Empties the sidebar's clipboard. Safe to call when it is empty.
pub fn dropTreeClip(self: *Ui) void {
    const c = self.side.clip orelse return;
    self.alloc.free(c.path);
    self.side.clip = null;
    if (c.cut) render_ui.markTreeDirty(self, .full);
}

/// `p` / Ctrl+Shift+V: the clipboard entry into the folder under the
/// cursor -- the row itself when it is a folder, else the one it is in,
/// the same folder `a` creates in. A name that is taken there (always,
/// for a copy into the folder it came from) opens the name field with a
/// free `name (1).ext` in it rather than replacing anything.
pub fn treePaste(self: *Ui) !void {
    cancelFind(self);
    const clip = self.side.clip orelse {
        self.buf.ed.setStatus("E: nothing to paste (c copies, x cuts)", .{});
        self.status_dirty = true;
        return;
    };
    if (!fsops.exists(self.io, clip.path)) {
        self.buf.ed.setStatus("E: {s} is no longer there", .{std.fs.path.basename(clip.path)});
        dropTreeClip(self);
        self.status_dirty = true;
        return;
    }
    const dir = self.tree.dirFor(self.tree.cursor);
    if (clip.is_dir and fileops.isWithin(dir, clip.path)) {
        self.buf.ed.setStatus("E: a folder can't go inside itself", .{});
        self.status_dirty = true;
        return;
    }
    const name = std.fs.path.basename(clip.path);
    const dest = try std.fs.path.join(self.alloc, &.{ dir, name });
    defer self.alloc.free(dest);

    // Moving something to where it already is: done already.
    if (clip.cut and std.mem.eql(u8, dest, clip.path)) {
        self.buf.ed.setStatus(" {s} is already here", .{name});
        dropTreeClip(self);
        self.status_dirty = true;
        return;
    }
    if (!fsops.exists(self.io, dest)) return pasteTo(self, dest);

    // Taken: the name field, as for `a`, prefilled.
    cancelTreeEdit(self);
    const dir_owned = try self.alloc.dupe(u8, dir);
    errdefer self.alloc.free(dir_owned);
    const old_name = try self.alloc.dupe(u8, name);
    errdefer self.alloc.free(old_name);
    const free = try fsops.freeName(self.io, self.alloc, dir, name, clip.is_dir);
    defer self.alloc.free(free);
    var field = try lineedit.LineEdit.init(self.alloc, free);
    errdefer field.deinit(self.alloc);
    _ = field.moveTo(fsops.renameCaret(free, clip.is_dir));

    var row: usize = 0;
    var depth: usize = 0;
    if (try self.tree.openDirRow(self.io, dir_owned)) |index| {
        row = index + 1;
        depth = self.tree.entries.items[index].depth + 1;
        self.tree.cursor = index;
    }
    self.side.edit = .{ .kind = .paste, .field = field, .dir = dir_owned, .old_name = old_name, .row = row, .depth = depth };
    showTreeEdit(self);
}

/// Copies or moves the clipboard entry to `dest`, which is free. A move
/// takes any open tab inside it along (as a rename does) and empties the
/// clipboard; a copy leaves it for another paste.
fn pasteTo(self: *Ui, dest: []const u8) !void {
    const clip = self.side.clip.?;
    const op: fileops.Operation = .{
        .kind = if (clip.cut) .move else .copy,
        .sources = &.{clip.path},
        .dest = dest,
    };
    // `dest` is free, so the one question the run could ask -- replace
    // what's there? -- can't come up; quiet hooks skip and count the
    // rest.
    const result = op.run(self.io, self.alloc, fileops.quiet_hooks);
    const name = std.fs.path.basename(dest);
    if (result.failed > 0 or result.skipped > 0 or result.cancelled) {
        // A copy can stop partway; whatever did land is shown.
        const why = if (result.first_error) |err| treeEditError(err) else "E: not all of it could be copied";
        self.buf.ed.setStatus("{s} ({s})", .{ why, name });
        try diskglue.refreshTree(self, dest);
        self.status_dirty = true;
        return;
    }
    var home_buf: [std.fs.max_path_bytes]u8 = undefined;
    const where = homepath.collapseHome(std.fs.path.dirname(dest) orelse dest, self.environ.get("HOME"), &home_buf);
    if (clip.cut) {
        self.buf.ed.setStatus(" Moved {s} to {s}", .{ name, where });
        retargetBuffers(self, clip.path, dest);
        dropTreeClip(self);
    } else {
        self.buf.ed.setStatus(" Copied {s} to {s}", .{ name, where });
    }
    try diskglue.refreshTree(self, dest);
    self.status_dirty = true;
}

/// Ctrl+Shift+C in the sidebar: the entry's absolute path to the system
/// clipboard, the way a selection is copied in the buffer.
pub fn copyTreePath(self: *Ui) !void {
    const e = self.tree.at(self.tree.cursor) orelse return;
    self.client.setClipboard(e.path) catch {};
    self.buf.ed.setStatus(" Copied path {s}", .{e.path});
    self.status_dirty = true;
}

/// `d` / F8 (`.trash`) and `D` / Shift+F8 (`.delete`): puts the
/// question for the entry under the cursor on the statusline. Nothing
/// happens until it is answered `y`.
pub fn startTreeAsk(self: *Ui, kind: TreeAsk.Kind) !void {
    cancelFind(self);
    cancelTreeAsk(self);
    const e = self.tree.at(self.tree.cursor) orelse return;
    if (e.is_root) {
        self.buf.ed.setStatus("E: \"{s}\" is a workspace folder; :rmfolder takes it out of the sidebar", .{e.name});
        self.status_dirty = true;
        return;
    }
    self.side.ask = .{ .path = try self.alloc.dupe(u8, e.path), .kind = kind };
    self.status_dirty = true;
}

/// Drops the question, which is answering no. Safe to call when there
/// is none.
pub fn cancelTreeAsk(self: *Ui) void {
    const a = self.side.ask orelse return;
    self.alloc.free(a.path);
    self.side.ask = null;
    self.status_dirty = true;
}

/// A named key while the question is up. The answer comes as text
/// (`treeAskText`), and every printable key arrives as both -- so, as
/// with `endsTreeSearch`, only a closed list of keys that type nothing
/// answers no here. Cancelling on any other key would let its text half
/// through to the tree as a command (`space` opening the entry).
pub fn treeAskKey(self: *Ui, ev: glyphwire.KeyEvent) !void {
    switch (ev.key) {
        .escape, .tab, .backspace, .delete => return cancelTreeAsk(self),
        else => {},
    }
    if (endsTreeSearch(ev.key)) cancelTreeAsk(self);
}

/// The answer: `y` goes ahead, any other character is no.
pub fn treeAskText(self: *Ui, text: []const u8) !void {
    if (text.len == 0) return;
    if (text[0] != 'y' and text[0] != 'Y') return cancelTreeAsk(self);
    const a = self.side.ask.?;
    self.side.ask = null;
    defer self.alloc.free(a.path);
    try removeTreeEntry(self, a);
}

/// Carries out a `TreeAsk` answered yes. An entry the trash can't take
/// (no trash on its filesystem, or it is in one) is asked about again,
/// as a delete for good -- salacommander's F8 does the same.
fn removeTreeEntry(self: *Ui, a: TreeAsk) !void {
    const name = std.fs.path.basename(a.path);
    switch (a.kind) {
        .trash => {
            const home_trash = try trash_mod.homeTrashPath(self.alloc, self.environ.get("XDG_DATA_HOME"), self.environ.get("HOME"));
            defer if (home_trash) |h| self.alloc.free(h);
            const now = std.Io.Clock.real.now(self.io).toSeconds();
            var date_buf: [32]u8 = undefined;
            const opts: trash_mod.Options = .{
                .home_trash = home_trash,
                .deletion_date = trash_mod.formatDeletionDate(&date_buf, now, trash_mod.localUtcOffset(now)),
                .uid = trash_mod.currentUid(),
            };
            trash_mod.moveToTrash(self.io, self.alloc, a.path, opts) catch |err| switch (err) {
                error.NoTrash, error.InTrash => {
                    self.side.ask = .{ .path = try self.alloc.dupe(u8, a.path), .kind = .delete, .no_trash = true };
                    self.status_dirty = true;
                    return;
                },
                else => {
                    self.buf.ed.setStatus("{s} ({s})", .{ treeEditError(err), name });
                    self.status_dirty = true;
                    return;
                },
            };
            self.buf.ed.setStatus(" Moved {s} to the trash", .{name});
        },
        .delete => {
            std.Io.Dir.cwd().deleteTree(self.io, a.path) catch |err| {
                self.buf.ed.setStatus("{s} ({s})", .{ treeEditError(err), name });
                self.status_dirty = true;
                return;
            };
            self.buf.ed.setStatus(" Deleted {s}", .{name});
        },
    }
    if (self.side.clip) |c| {
        if (fileops.isWithin(c.path, a.path)) dropTreeClip(self);
    }
    // The row below slides up into the gone one's place, and the
    // cursor stays on that place rather than jumping to the top.
    const row = self.tree.cursor;
    try self.tree.reload(self.io);
    self.tree.cursor = @min(row, self.tree.len() -| 1);
    try workspaceglue.treeChanged(self);
    self.status_dirty = true;
}

pub fn cancelFind(self: *Ui) void {
    if (self.side.find) |*f| {
        f.deinit(self.alloc);
        self.side.find = null;
        self.status_dirty = true;
    }
}

/// A named key while a search is up. Returns true when the search
/// consumed it, false to let the ordinary tree bindings have it.
pub fn findKey(self: *Ui, ev: glyphwire.KeyEvent) !bool {
    const f = &self.side.find.?;

    if (ev.key == .escape) {
        // The cursor stays where the search put it, and so does any
        // folder the search opened to get there: an abandoned search
        // has still told you where the file is.
        cancelFind(self);
        return true;
    }
    if (ev.key == .enter) {
        cancelFind(self);
        try treeActivate(self);
        return true;
    }
    if (ev.key == .tab) {
        if (f.hits.items.len == 0) return true;
        const n = f.hits.items.len;
        f.pick = if (ev.shift()) (f.pick + n - 1) % n else (f.pick + 1) % n;
        try applyFind(self);
        return true;
    }
    if (ev.key == .backspace) {
        if (f.query.items.len == 0) {
            cancelFind(self);
            return true;
        }
        f.query.shrinkRetainingCapacity(lineedit.prevBoundary(f.query.items, f.query.items.len));
        if (f.query.items.len == 0) {
            cancelFind(self);
            return true;
        }
        try refilterFind(self);
        try applyFind(self);
        return true;
    }
    return false;
}

/// Typed text while a search is up. A character that would leave no
/// candidates is dropped rather than appended, so the prefix always
/// describes where the cursor is -- salacommander's type-to-find
/// makes the same trade, and it is what stops a typo from stranding
/// the search on a query nothing matches.
pub fn findText(self: *Ui, text: []const u8) !void {
    const f = &self.side.find.?;
    var it = (std.unicode.Utf8View.init(text) catch return).iterator();
    while (it.nextCodepointSlice()) |cp| {
        // Tab and Enter reach the text stream as well as the key one,
        // and they are the search's own controls -- `findKey` has
        // already acted on them, so they are not also characters to
        // match on. No file name contains one either.
        if (cp.len == 1 and (cp[0] < 0x20 or cp[0] == 0x7f)) continue;
        const before = f.query.items.len;
        try f.query.appendSlice(self.alloc, cp);
        try refilterFind(self);
        if (f.hits.items.len == 0) {
            f.query.shrinkRetainingCapacity(before);
            try refilterFind(self);
            continue;
        }
        try applyFind(self);
    }
    self.status_dirty = true;
}

/// Rebuilds the candidate list for the current query and puts the
/// pick back on the first one. Prefix-matched case-insensitively
/// against the *name*, not the path: what is being typed is a file
/// name, in both scopes.
pub fn refilterFind(self: *Ui) !void {
    const f = &self.side.find.?;
    f.hits.clearRetainingCapacity();
    f.pick = 0;
    if (f.query.items.len == 0) return;

    switch (f.scope) {
        // Starting the walk at the row after the anchor is what makes
        // the search read as "forward from where I was", and the wrap
        // is why it still finds everything behind it.
        .visible => {
            const n = self.tree.len();
            const from = if (n == 0) 0 else (@min(f.anchor, n - 1) + 1) % n;
            var i: usize = 0;
            while (i < n) : (i += 1) {
                const index = (from + i) % n;
                if (std.ascii.startsWithIgnoreCase(self.tree.entries.items[index].name, f.query.items)) {
                    try f.hits.append(self.alloc, index);
                }
            }
        },
        .deep => {
            const deep = &f.deep.?;
            for (deep.paths.items, 0..) |_, i| {
                if (std.ascii.startsWithIgnoreCase(deep.nameAt(i), f.query.items)) {
                    try f.hits.append(self.alloc, i);
                }
            }
        },
    }
}

/// Moves the cursor onto the picked candidate. In `.deep` scope that
/// means opening whatever folders stand between the root and the hit
/// (`Tree.reveal`), which changes the listing -- hence the full
/// repaint and the content resize.
pub fn applyFind(self: *Ui) !void {
    const f = &self.side.find.?;
    self.status_dirty = true;
    if (f.hits.items.len == 0) return;
    const hit = f.hits.items[f.pick];

    switch (f.scope) {
        .visible => treeGoto(self, hit),
        .deep => {
            const deep = &f.deep.?;
            const index = (try self.tree.revealIn(self.io, deep.root_of.items[hit], deep.paths.items[hit])) orelse return;
            try self.syncContentSizes();
            treeGoto(self, index);
            render_ui.markTreeDirty(self, .full);
        },
    }
}

/// How much of the tree pane the next frame owes, lowest first --
/// `markTreeDirty` only ever raises it, so a full repaint already owed
/// survives however many cursor moves land on top of it.
///
/// The `selection` level is the whole point: the tree layer holds the
/// *entire* listing (the host scrolls a viewport over it), so a cursor
/// move changes nothing but which row is highlighted. That is two
/// `set_bg`s, which leave the text and the per-entry icons already on the
/// layer exactly where they are -- see `renderTreeSelection`.
pub const TreeDirty = enum(u2) {
    none,
    selection,
    full,
};

/// The sidebar's in-place name field: `a` / Shift+F4 and F7 make an
/// entry, `r` / F2 rename one. While it is up it owns the keyboard the
/// way a tree search does, Enter commits and Escape abandons it.
///
/// A rename edits the entry's own row. A create has no row yet, so the
/// pane draws a virtual one at the top of the directory it will land in
/// (`row`), pushing the rows below it down one; `treeRowEntry` is the
/// mapping. Nothing in `Tree` knows about it -- the entry only exists
/// once the create has happened and the tree is re-read.
pub const TreeEdit = struct {
    kind: Kind,
    field: lineedit.LineEdit = .{},
    /// The directory the entry is made in or renamed within. Owned.
    dir: []u8,
    /// A rename's current name, or the name of the entry a paste is
    /// copying or moving. Owned; empty for a create.
    old_name: []u8,
    /// The pane row the field is drawn on.
    row: usize,
    /// Its nesting, for the indent.
    depth: usize,
    /// Why the last Enter didn't take (a name that exists, one with a `/`
    /// in a rename), shown on the statusline with the field kept open for
    /// another try -- salacommander's F2 does the same. Static text.
    err: ?[]const u8 = null,

    pub const Kind = enum {
        /// `a` / Shift+F4: a file, or a directory when the name ends in
        /// `/`. Missing parents along the way are made too.
        create,
        /// F7: a directory, slash or not.
        create_dir,
        rename,
        /// `p` onto a name that is taken: the clipboard entry (`TreeClip`)
        /// lands under the name typed here instead, prefilled with a free
        /// `name (1).ext`.
        paste,
    };

    pub fn deinit(self: *TreeEdit, alloc: std.mem.Allocator) void {
        self.field.deinit(alloc);
        alloc.free(self.dir);
        alloc.free(self.old_name);
    }

    /// Whether the field is a virtual row spliced into the listing.
    pub fn inserts(self: *const TreeEdit) bool {
        return self.kind != .rename;
    }
};

/// `c` / `x` in the sidebar: the entry the next `p` copies or moves. One
/// entry, kept in zoe rather than on the system clipboard (which only
/// carries text). A copy stays for more pastes; a cut is used up by the
/// first one, and until then its row is drawn dim.
pub const TreeClip = struct {
    /// Absolute. Owned.
    path: []u8,
    cut: bool,
    is_dir: bool,
};

/// `d` / `D` in the sidebar: the yes/no on the statusline before anything
/// is removed. `y` answers yes; any other key, or leaving the tree, no.
pub const TreeAsk = struct {
    /// Absolute. Owned.
    path: []u8,
    kind: Kind,
    /// A `.delete` asked because the trash couldn't take the entry (no
    /// trash on its filesystem), so the question says why.
    no_trash: bool = false,

    pub const Kind = enum {
        /// `d`: to the freedesktop trash.
        trash,
        /// `D`, or a `d` whose entry the trash can't take: gone for good.
        delete,
    };
};

/// Which set of names a tree-pane search is walking.
///
/// The two scopes answer different questions, which is why the trigger
/// key picks one rather than the search widening on its own: `f` is "find
/// something I can already see", `/` is "find it anywhere under the root,
/// and open whatever folders that takes".
pub const FindScope = enum {
    /// `f`: the flattened listing -- exactly the rows on screen.
    visible,
    /// `/`: every path under the tree root, collapsed folders included.
    deep,
};

/// An in-progress tree-pane search. Prefix-matched against entry names,
/// case-insensitively, with Tab stepping through the candidates -- the
/// same shape as salacommander's type-to-find, and deliberately not the
/// fuzzy ranking Ctrl+P uses: a prefix says exactly where the cursor will
/// land, which is what makes Tab predictable.
pub const TreeFind = struct {
    scope: FindScope,
    /// What has been typed, owned. Only characters that keep at least one
    /// candidate are kept, so the query always describes where the cursor
    /// is (`typeToFind` in salacommander does the same).
    query: std.ArrayList(u8) = .empty,
    /// `.deep` only: the whole-tree listing, read when the search started.
    deep: ?tree_mod.DeepList = null,
    /// The current candidates -- entry indices for `.visible`, `deep`
    /// path indices for `.deep` -- and which one the cursor is on.
    hits: std.ArrayList(usize) = .empty,
    pick: usize = 0,
    /// `.visible` only: the row the cursor was on when the search
    /// started. Candidates are ordered forward from here, so "the next
    /// match" means the next one after where you were -- and stays
    /// meaning that as the prefix grows, rather than re-anchoring on
    /// whatever the last keystroke found.
    anchor: usize = 0,

    pub fn deinit(self: *TreeFind, alloc: std.mem.Allocator) void {
        self.query.deinit(alloc);
        self.hits.deinit(alloc);
        if (self.deep) |*d| d.deinit();
        self.* = undefined;
    }
};

/// The sidebar as a pane: its layer and where it is, its scroll, what
/// is painted where, and the search, name field, clipboard or question
/// it has going.
pub const Sidebar = struct {
    layer: glyphwire.LayerHandle,
    bounds: Bounds = .{},
    /// The tree pane's scroll offset, mirrored from `scroll_offset`
    /// notifications so a click can be resolved to the right entry.
    scroll: glyphwire.CellPos = .{},
    /// A scroll offset the cursor needs the host to move to, held until
    /// the frame it belongs to goes out. Pushing it straight from
    /// `scrollTreeToCursor` put a notification on the wire *outside* the
    /// render batch, so a held-down `j` interleaved scrolls and repaints
    /// instead of sending one coherent frame per key.
    scroll_pending: ?glyphwire.CellPos = null,
    /// The row `set_bg` last painted as the cursor, in which colour
    /// (focused or not), and whether it is painted at all -- not while a
    /// name field stands in for it. `renderTreeSelection` needs all three
    /// to know what to paint back to the pane colour.
    /// Set by `revealInTree` when it had to show the tree: its pane has
    /// no rows until the `layout` that follows, which then scrolls the
    /// revealed entry into view.
    reveal_pending: bool = false,
    painted: struct { row: usize = 0, focused: bool = false, shown: bool = false } = .{},
    /// An in-progress tree-pane search (`f` or `/`), null the rest of the
    /// time. See `TreeFind`.
    find: ?TreeFind = null,
    /// The sidebar's name field, non-null while a create or rename is
    /// being typed. See `TreeEdit`.
    edit: ?TreeEdit = null,
    /// Only the field's row needs repainting (a keystroke in it).
    edit_dirty: bool = false,
    /// What the sidebar's `p` pastes. See `TreeClip`.
    clip: ?TreeClip = null,
    /// The sidebar's delete question while it waits for `y`. See `TreeAsk`.
    ask: ?TreeAsk = null,
    visible: bool = true,
    /// The sidebar's width in cells, as last read back from the host
    /// (`syncTreeCols`) or restored from a workspace or session file.
    /// Kept while the sidebar is hidden, so Ctrl+B brings it back at the
    /// width it was dragged to rather than the default.
    cols: u16 = zoe_workspace.default_sidebar_cols,
    /// Per-pane redraw flags, set by whatever changed that pane's
    /// contents and cleared by `render`. Split three ways because a
    /// keystroke on the `:` line only touches the status row -- redrawing
    /// the buffer (a fresh syntax pass per visible row) and the whole
    /// file tree (a `draw_icon` per entry) on every such keystroke is
    /// what made the command line feel laggy.
    /// The buffer pane's and tab strip's flags are per group
    /// (`Group.buffer_dirty`, `Group.tabs_dirty`).
    ///
    /// The tree's own flag has three levels rather than two: moving the
    /// cursor changes exactly two rows' background, and repainting the
    /// whole listing (a `write_text` *and* a `draw_icon` per entry) for
    /// that is what made holding `j` down heavy. See `TreeDirty`.
    dirty: TreeDirty = .full,
};

/// Reads the sidebar's width back into `Sidebar.cols`: a divider drag
/// changes the host's `fixed` cells without telling zoe. A no-op
/// while the sidebar is hidden (it has no slot to read), and on a
/// failed read, which keeps the last width known.
pub fn syncTreeCols(self: *Ui) void {
    if (!self.side.visible) return;
    var state = self.client.getSplit(self.pane_split, .{}) catch return;
    defer state.deinit();
    const children = state.value().children;
    if (children.len == 0) return;
    const cols = children[0].fixed orelse return;
    self.side.cols = zoe_workspace.clampSidebarCols(@intCast(@min(cols, zoe_workspace.max_sidebar_cols)));
}

pub fn toggleTree(self: *Ui) !void {
    // Ctrl+B is also the shortest way *to* the sidebar, so showing it
    // focuses it: opening a pane you then have to Ctrl+W into is two
    // chords for one intention. Hiding it hands focus back.
    if (!self.side.visible) {
        self.focus = .tree;
    } else if (self.focus == .tree) {
        self.focus = .buffer;
        cancelFind(self);
        cancelTreeAsk(self);
    }
    try setTreeVisible(self, !self.side.visible);
}

/// Shows or hides the sidebar, leaving the keyboard to the caller.
pub fn setTreeVisible(self: *Ui, visible: bool) !void {
    // The width it was dragged to, before the split forgets it.
    syncTreeCols(self);
    self.side.visible = visible;
    // Dropping the layer from the split reclaims its columns but
    // leaves the layer itself mapped, and the host draws every mapped
    // layer's scrollbars in a pass of their own, over the top of
    // everything -- so a hidden sidebar left its scrollbar floating
    // down the middle of the buffer. Hiding the layer is what the
    // `visibility` property is for (see core.zig): the tree keeps its
    // cells, its scroll position and its metadata for when it comes
    // back.
    self.client.setLayerVisible(self.side.layer, self.side.visible) catch {};
    try self.applySplitChildren();
    // The buffer pane -- and the strip above it -- is about to be
    // re-laid-out wider or narrower.
    self.buf.full_redraw = true;
    self.grp.buffer_dirty = true;
    render_ui.markTreeDirty(self, .full);
    self.grp.tabs_dirty = true;
    self.status_dirty = true;
}

/// Ctrl+H: flips "show everything" and re-reads the tree under it.
///
/// The listing has to be rebuilt rather than re-filtered, because the
/// rows that were hidden were never read (see `Tree.reload`) -- which
/// is also why the open folders and the cursor are restored by path.
/// A search in progress is dropped: its candidates are indices into
/// the listing that is about to be replaced.
pub fn toggleHidden(self: *Ui) !void {
    cancelFind(self);
    cancelTreeEdit(self);
    self.tree.visible.show_hidden = !self.tree.visible.show_hidden;
    self.tree.reload(self.io) catch {};
    clampTreeScroll(self);
    try self.syncContentSizes();
    scrollTreeToCursor(self);
    render_ui.markTreeDirty(self, .full);
    self.buf.ed.setStatus("hidden files {s}", .{
        if (self.tree.visible.show_hidden) "shown" else "hidden",
    });
    self.status_dirty = true;
}
