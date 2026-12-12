// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! gw-shell's scrollback browsing: Ctrl+Up leaves the prompt for the
//! output above it, the arrows walk it (`browseUp` and its fellows, with
//! `browsescroll.zig`'s margin math), Enter activates what's under the
//! cursor (a gw-ls entry's metadata, `browseEnter`), and Space marks
//! entries for one action over all of them (`toggleHighlightAt`,
//! `runMarkedAction`). `Prompt` methods moved out of main.zig and
//! aliased back.

const std = @import("std");
const glyphwire = @import("glyphwire");
const wordsplit = @import("applib").wordsplit;
const parse = @import("shell_support").parse;
const history = @import("applib").history;
const browsescroll = @import("shell_support").browsescroll;
const openaction = @import("shell_support").openaction;

const main = @import("main.zig");
const Prompt = main.Prompt;
const Mark = main.Mark;
const MetaEntry = Prompt.MetaEntry;
const err_color = main.err_color;

/// Moves the host's scrollback view (see `Prompt.view_scroll` /
/// `Client.scrollView`) to absolute offset `offset` and records the
/// clamped result (offset + max) the server hands back. This is the
/// "scroll the window along" half of browsing: `browseUp`/`browseDown`
/// compute the target with `browsescroll` and apply it here.
pub fn scrollWindow(self: *Prompt, offset: usize) !void {
    const res = try self.client.scrollView(offset, null, .{});
    self.view_scroll = res.offset;
    self.view_max = res.max;
}

/// Refreshes `view_scroll` / `view_max` from the host without moving
/// the view -- a get-only `get_property("scroll")` query (no `scroll`
/// broadcast). Called when entering browse so `browsescroll.up` starts
/// from a current scrollback size.
pub fn syncScrollState(self: *Prompt) !void {
    const res = try self.client.getScroll(.{});
    self.view_scroll = res.offset;
    self.view_max = res.max;
}

/// Moves the cursor up into the scrollback above the prompt instead
/// of editing anything. Ctrl+Up enters "browse" mode (`browse_pos`)
/// from the live prompt with `count == 1`, starting directly above
/// wherever the real cursor currently sits so it reads as "look
/// straight up from here" rather than jumping to a fixed column;
/// while already browsing, plain Up is `count == 1` and Ctrl+Up is
/// `count == scrollbackJumpRows()` for scanning a long listing
/// faster (see the key loop).
///
/// The browse cursor keeps `scrolloffRows()` rows of context between
/// itself and the top of the window: once it's that close to the top,
/// further upward movement scrolls the host window back into
/// scrollback (`scrollWindow`) instead, keeping the cursor at the
/// margin -- until the scrollback is exhausted, when the cursor is
/// allowed to climb the rest of the way to row 0. Entering browse at
/// the very first prompt (`line_start_row == 0`) is fine -- an empty
/// `scroll_view` clamps to a no-op.
pub fn browseUp(self: *Prompt, count: usize) !void {
    const entering = self.browse_pos == null;
    if (entering) try self.syncScrollState();

    var bp = self.browse_pos orelse glyphwire.Cursor{
        .row = self.line_start_row -| 1,
        .col = self.caretCell().col,
    };

    const plan = browsescroll.up(
        .{ .bp_row = bp.row, .view_scroll = self.view_scroll },
        count,
        self.scrolloffRows(),
        self.view_max,
        entering,
    );
    bp.row = plan.bp_row;
    if (plan.view_scroll != self.view_scroll) try self.scrollWindow(plan.view_scroll);
    self.browse_pos = bp;
    try self.client.setCursor(bp.row, bp.col, .{});
}

/// Plain Down (`count == 1`) while browsing moves the browse cursor
/// down a row; Ctrl+Down (`count == scrollbackJumpRows()`) is a
/// bigger step. Symmetric
/// with `browseUp`: the cursor keeps `scrolloffRows()` rows of context
/// below itself by scrolling the window toward the live tail once it
/// gets that close to the bottom, and only once the view is back at
/// the tail does it move down onto the last browsable row (the one
/// just above the prompt). Reaching the prompt row ends browsing and
/// lands back on the real prompt cursor -- it can't be scrolled past.
/// A no-op when not currently browsing.
pub fn browseDown(self: *Prompt, count: usize) !void {
    var bp = self.browse_pos orelse return;
    const bottom = self.line_start_row -| 1; // last browsable row

    const plan = browsescroll.down(
        .{ .bp_row = bp.row, .view_scroll = self.view_scroll },
        count,
        self.scrolloffRows(),
        bottom,
    );
    if (plan.ended) {
        // Ran into the prompt row -- land back on the real cursor
        // (`setCursorAt` also snaps the view back to the live tail).
        try self.setCursorAt(self.line.caret);
        return;
    }
    if (plan.view_scroll != self.view_scroll) try self.scrollWindow(plan.view_scroll);
    bp.row = plan.bp_row;
    self.browse_pos = bp;
    try self.client.setCursor(bp.row, bp.col, .{});
}

/// Left/Right while browsing: move `count` columns within whatever row
/// the browse cursor is currently on, clamped to the grid's width
/// (`set_property` doesn't clamp `col` itself -- see `Layer.setProperty`
/// -- so an unclamped move here could park the caret off-grid). Plain
/// Left/Right pass 1; ctrl+Left/Right pass `scrollbackJumpRows()` for a
/// bigger step (matching ctrl+Up/Down while browsing). No-ops when not
/// browsing; the caller is expected to check `browse_pos` first and
/// call `moveCursorTo` instead (plain line editing) when it's null.
pub fn browseLeft(self: *Prompt, count: usize) !void {
    var bp = self.browse_pos orelse return;
    bp.col -|= count;
    self.browse_pos = bp;
    try self.client.setCursor(bp.row, bp.col, .{});
}

pub fn browseRight(self: *Prompt, count: usize) !void {
    var bp = self.browse_pos orelse return;
    bp.col = @min(bp.col + count, self.grid_cols -| 1);
    self.browse_pos = bp;
    try self.client.setCursor(bp.row, bp.col, .{});
}

/// Home while browsing: move the browse cursor to column 0 of the row
/// it's on, staying in browse mode. No-op when not browsing.
pub fn browseHome(self: *Prompt) !void {
    var bp = self.browse_pos orelse return;
    bp.col = 0;
    self.browse_pos = bp;
    try self.client.setCursor(bp.row, bp.col, .{});
}

/// End while browsing: move the browse cursor just past the last
/// non-blank cell of the row it's on (a fully blank row -> column 0),
/// clamped to the grid width, staying in browse mode. No-op when not
/// browsing. Costs one `get_cells` snapshot of the current view --
/// acceptable on a key pressed this rarely; there's no lighter
/// per-row text query on the wire.
pub fn browseEnd(self: *Prompt) !void {
    var bp = self.browse_pos orelse return;
    bp.col = self.rowContentEnd(bp.row) catch bp.col;
    self.browse_pos = bp;
    try self.client.setCursor(bp.row, bp.col, .{});
}

/// The column just past the last non-blank cell of window row `row`
/// as the view currently sits (`view_scroll`), clamped to
/// `grid_cols - 1`. A blank row returns 0. Used by `browseEnd`.
pub fn rowContentEnd(self: *Prompt, row: usize) !usize {
    var snap = try self.client.getCells(.{ .view_offset = self.view_scroll });
    defer snap.deinit();
    if (row >= snap.rows()) return 0;

    const cols = snap.cols();
    var last_content: ?usize = null;
    var col: usize = 0;
    while (col < cols) : (col += 1) {
        const g = snap.cellAt(row, col).grapheme;
        if (std.mem.trim(u8, g, " ").len != 0) last_content = col;
    }
    const end = if (last_content) |lc| lc + 1 else 0;
    return @min(end, self.grid_cols -| 1);
}

/// Ctrl+PgUp (`dir == .prev`) / Ctrl+PgDn (`dir == .next`): move the
/// cursor to the landing cell of the metadata-id span before / after
/// the one it's currently on -- a gw-ls entry, typically. That's the
/// span's *focus* cell when it declared one (see `core.Cell.meta_focus`
/// -- a `gw-ls -l` row marks its Name column, so the cursor arrives on
/// the filename, not the permissions the row's span starts at), else
/// its first visible character. From the live
/// prompt, `.prev` breaks into scrollback browse mode (like Ctrl+Up);
/// `.next` there is a no-op, since nothing tagged sits below the input
/// line.
///
/// The span walk itself runs server-side (`find_metadata` ->
/// `core.Layer.adjacentMetadataSpan`) so the shell never scans the grid
/// for spans; this just turns the returned scroll-stable `above` back
/// into a `{view_scroll, browse row}` pair, scrolling the host window
/// if the target sits outside it (`browsescroll.locate` keeps the
/// normal scrolloff margin above it when the scrollback allows).
pub fn metadataJump(self: *Prompt, dir: glyphwire.MetadataSpanDir) !void {
    const entering = self.browse_pos == null;
    if (entering and dir == .next) return;

    // A rare keypress -- resync the authoritative scroll state so the
    // `locate` math below works from a current `view_max`.
    try self.syncScrollState();

    const from_row: usize, const from_col: usize = if (self.browse_pos) |bp|
        .{ bp.row, bp.col }
    else
        .{ self.caretCell().row, self.caretCell().col };
    // above = view_scroll - screen_row (see core.SelectionPoint).
    const from_above: i64 =
        @as(i64, @intCast(self.view_scroll)) - @as(i64, @intCast(from_row));

    const hit = (try self.client.findMetadata(null, from_above, from_col, dir)) orelse return;

    const plan = browsescroll.locate(
        hit.above,
        self.scrolloffRows(),
        self.view_max,
        self.line_start_row -| 1,
    );
    if (plan.view_scroll != self.view_scroll) try self.scrollWindow(plan.view_scroll);

    const bp = glyphwire.Cursor{
        .row = plan.bp_row,
        .col = @min(hit.col, self.grid_cols -| 1),
    };
    self.browse_pos = bp;
    try self.client.setCursor(bp.row, bp.col, .{});
}

/// Enter while browsing: looks up whatever cell the browse cursor is
/// over and acts on it. A sortable table header or an outline node the
/// host resolves there (`activate_at`) comes first -- the keyboard form
/// of clicking a header or a ▸/▾ marker. Failing that, with entries
/// marked (Space / Ctrl+click), Enter runs the marked set
/// (`runMarkedAction`); otherwise it acts on the single entry under the
/// cursor (`activateSelectionAt`).
pub fn browseEnter(self: *Prompt) !void {
    const bp = self.browse_pos orelse return;

    const act = try self.client.activateAt(null, bp.row, bp.col, self.view_scroll);
    switch (act.action) {
        // Re-sorted in place: the header row doesn't move.
        .sorted => return,
        .toggled => {
            // The reflow changed how much history there is and may
            // have moved the view to keep the node on screen; the
            // node itself moved with its rows. Follow it so the
            // cursor stays on what was just toggled.
            try self.syncScrollState();
            var moved = bp;
            if (act.row) |r| moved.row = @min(r, self.line_start_row -| 1);
            self.browse_pos = moved;
            try self.client.setCursor(moved.row, moved.col, .{});
            return;
        },
        .none => {},
    }

    if (self.marks.items.len > 0) {
        try self.runMarkedAction();
    } else {
        try self.activateSelectionAt(bp.row, bp.col, self.view_scroll);
    }
}

/// Parses the metadata at `(row, col)` in the view scrolled back by
/// `view_offset`, or null if there's no tag there / it doesn't parse /
/// it's missing `kind` or `path`. On success the caller must, in this
/// order, `.parsed.deinit()` then free `.json` with `client.alloc`
/// (the parsed strings can point into `json`).
pub fn metaEntryAt(self: *Prompt, row: usize, col: usize, view_offset: usize) ?struct {
    json: []u8,
    parsed: std.json.Parsed(MetaEntry),
} {
    const alloc = self.client.alloc;
    const lookup = self.client.getMetadata(null, row, col, view_offset) catch return null;
    const json = lookup.json orelse return null;
    const parsed = std.json.parseFromSlice(MetaEntry, alloc, json, .{ .ignore_unknown_fields = true }) catch {
        alloc.free(json);
        return null;
    };
    if (parsed.value.kind == null or parsed.value.path == null) {
        parsed.deinit();
        alloc.free(json);
        return null;
    }
    return .{ .json = json, .parsed = parsed };
}

/// Resolves the `open_actions` command for one entry and runs it as if
/// typed. The user's `shell.conf.lua` table is checked first, then the
/// built-in defaults (`cd` into a directory, `gw-view` an
/// image) -- see `shell/openaction.zig`. A no-op when nothing matches,
/// per the "don't guess" policy: an unrecognized file type does
/// nothing rather than guessing. `setLine` echoes the command and,
/// via `setCursorAt`, ends any browsing / snaps the view back to the
/// live tail before `submitLine` runs it -- the same path a typed
/// command takes, so e.g. `gw-view`'s "wait for a keypress"
/// blocks the prompt loop exactly as it would for a real command.
///
/// `view_offset` is how far the host was scrolled back when
/// `(row, col)` was picked -- forwarded to `get_metadata` so a click
/// on a scrolled-back row resolves against the cell actually there.
pub fn activateSelectionAt(self: *Prompt, row: usize, col: usize, view_offset: usize) !void {
    const alloc = self.client.alloc;

    const got = self.metaEntryAt(row, col, view_offset) orelse return;
    defer alloc.free(got.json);
    defer got.parsed.deinit();

    const line = self.openActionLine(alloc, &.{.{
        .kind = got.parsed.value.kind.?,
        .path = got.parsed.value.path.?,
        .mimetype = got.parsed.value.mimetype,
        .line = got.parsed.value.line,
    }}) catch return orelse return;
    defer alloc.free(line);

    // A gw-ls directory lists with the flags its own listing had, in
    // place of `on{ chdir = { command } }`, for this one submit.
    const carry = if (self.prompt_config) |pc| pc.on.chdir.carry_args else false;
    const carried: ?[]u8 = if (!carry or !std.mem.eql(u8, got.parsed.value.kind.?, "directory"))
        null
    else if (got.parsed.value.list_args) |args|
        try openaction.carriedListLine(alloc, args)
    else
        null;
    defer if (carried) |listing| alloc.free(listing);
    self.chdir_carried_list = carried;
    defer self.chdir_carried_list = null;

    try self.setLine(line);
    // Tell `queueChdirListing` this submit came from a gw-ls
    // activation, so `on{ chdir = { list = "metadata" } }` fires if
    // the action turns out to be a directory `cd`. `submitLine`
    // resets it regardless of what the line actually does.
    self.chdir_method = .metadata;
    try self.submitLine();
}

/// The command line to run for `entries` (one or more), or null when
/// no `open_actions` entry / default matches the first entry's type.
/// The first entry decides which action runs; `{sel}` / `{selections}`
/// in its template expand to the shell-quoted path(s) -- a `{sel}`
/// template given more than one entry surfaces an error line and
/// returns null (nothing runs). `{line}` comes from the first entry
/// too. Owned result; free with `alloc`.
pub fn openActionLine(self: *Prompt, alloc: std.mem.Allocator, entries: []const openaction.Entry) !?[]u8 {
    std.debug.assert(entries.len >= 1);
    const user: []const openaction.Action = if (self.prompt_config) |pc| pc.open_actions.items else &.{};
    const action = openaction.resolve(user, entries[0]) orelse return null;

    const paths = try alloc.alloc([]const u8, entries.len);
    defer alloc.free(paths);
    for (entries, paths) |e, *p| p.* = e.path;

    return openaction.expand(alloc, action.commands[0], paths, entries[0].line) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NeedsSingle => {
            try self.client.writeText("glyphwire-shell: that action opens one file at a time\n", .{ .fg = err_color });
            return null;
        },
    };
}

pub fn freeMark(alloc: std.mem.Allocator, m: Mark) void {
    alloc.free(m.path);
    alloc.free(m.kind);
    if (m.mimetype) |mt| alloc.free(mt);
}

/// Frees every mark and empties the list -- local only, no wire
/// traffic. `applyHighlight` and `deinit` use it.
pub fn clearMarks(self: *Prompt) void {
    const alloc = self.client.alloc;
    for (self.marks.items) |m| freeMark(alloc, m);
    self.marks.clearRetainingCapacity();
}

/// Rebuilds `self.marks` from a `HighlightState` the host just sent
/// back (`toggle_highlight` / `clear_highlight` / `set_highlight`
/// response). Each entry carries the highlighted id's metadata blob;
/// an entry with no blob, or one missing `kind`/`path`, is skipped.
pub fn applyHighlight(self: *Prompt, snap: *const glyphwire.HighlightSnapshot) !void {
    const alloc = self.client.alloc;
    self.clearMarks();
    for (snap.entries()) |e| {
        const json = e.json orelse continue;
        const parsed = std.json.parseFromSlice(MetaEntry, alloc, json, .{ .ignore_unknown_fields = true }) catch continue;
        defer parsed.deinit();
        const kind = parsed.value.kind orelse continue;
        const path = parsed.value.path orelse continue;

        const path_owned = try alloc.dupe(u8, path);
        errdefer alloc.free(path_owned);
        const kind_owned = try alloc.dupe(u8, kind);
        errdefer alloc.free(kind_owned);
        const mime_owned: ?[]const u8 = if (parsed.value.mimetype) |mt| try alloc.dupe(u8, mt) else null;
        errdefer if (mime_owned) |mt| alloc.free(mt);

        try self.marks.append(alloc, .{ .path = path_owned, .kind = kind_owned, .mimetype = mime_owned, .line = parsed.value.line });
    }
}

/// Toggles the `ls` entry at `(row, col)` in the host's highlight set
/// (`toggle_highlight`) and rebuilds `self.marks` from the response.
/// The host resolves the cell to a metadata id, flood-fills it, and
/// hands back every highlighted id with its blob -- the shell does no
/// grid scanning of its own.
pub fn toggleHighlightAt(self: *Prompt, row: usize, col: usize, view_offset: usize) !void {
    var snap = try self.client.toggleHighlight(null, row, col, view_offset);
    defer snap.deinit();
    try self.applyHighlight(&snap);
}

/// Clears the marks and the host's highlight overlay
/// (`clear_highlight`). A no-op (no wire message) when nothing was
/// marked.
pub fn resetMarks(self: *Prompt) !void {
    if (self.marks.items.len == 0) return;
    var snap = try self.client.clearHighlight(null);
    defer snap.deinit();
    try self.applyHighlight(&snap);
}

/// The marked entries' paths as one line -- space-separated, in mark
/// order, each path passed through `wordsplit.quoteArgIfNeeded` so a
/// plain path stays bare and one with a space or a metacharacter is
/// quoted. This is what Ctrl+Shift+C copies while a listing has marks;
/// pasting it after a command name (`ls `, `cp ... `) gives a valid
/// argument list. Owned; free with `alloc`.
pub fn markedPathsText(self: *Prompt, alloc: std.mem.Allocator) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    for (self.marks.items, 0..) |m, i| {
        if (i > 0) try out.append(alloc, ' ');
        const tok = try wordsplit.quoteArgIfNeeded(alloc, m.path);
        defer alloc.free(tok);
        try out.appendSlice(alloc, tok);
    }
    return out.toOwnedSlice(alloc);
}

/// Runs the `open_actions` command for the marked entries as one
/// command line (the first mark's type picks the action, every marked
/// path is passed). Marks and their highlight are dropped by
/// `submitLine`. A no-op if nothing resolves.
pub fn runMarkedAction(self: *Prompt) !void {
    if (self.marks.items.len == 0) return;
    const alloc = self.client.alloc;

    const entries = try alloc.alloc(openaction.Entry, self.marks.items.len);
    defer alloc.free(entries);
    for (self.marks.items, entries) |m, *e| {
        e.* = .{ .kind = m.kind, .path = m.path, .mimetype = m.mimetype, .line = m.line };
    }

    const line = (try self.openActionLine(alloc, entries)) orelse return;
    defer alloc.free(line);

    try self.setLine(line);
    // See `activateSelectionAt` -- same gw-ls-activation marker.
    self.chdir_method = .metadata;
    try self.submitLine();
}
