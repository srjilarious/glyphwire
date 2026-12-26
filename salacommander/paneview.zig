// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! How one pane looks: where its rows and columns go, and drawing them.
//!
//!     strip        the tab strip, while the side has two or more tabs
//!     title        the directory, or the Alt+D field over it
//!     header       column headers, the sort arrow on the one in force
//!     list         one row per entry (small view) or two (large view)
//!     footer       what's marked or under the cursor; the item count
//!
//! Everything here takes the `Pane`, the layer and the geometry as
//! arguments, so what decides *when* to draw -- the dirty levels, the
//! diff against what the host already has -- stays in `ui.zig`, and
//! this is only what a row, the header or the footer look like.

const std = @import("std");
const glyphwire = @import("glyphwire");
const pane_mod = @import("pane.zig");
const style = @import("style.zig");
const lsfmt = @import("applib").format;
const lsentries = @import("applib").entries;
const gridlayout = @import("applib").gridlayout;
const names = @import("applib").names;
const gitmarks = @import("gitmarks.zig");

const Pane = pane_mod.Pane;
const FileEntry = pane_mod.FileEntry;
const Batch = glyphwire.Client.Batch;
const Color = glyphwire.Color;

/// Rows every pane spends on chrome: title, column header, footer. A
/// pane with two or more tabs spends one more, on its tab strip above
/// the title (`Ui.stripRows`), and every row below moves down with it.
pub const chrome_rows = 3;

/// The column-header row, between the title and the listing. Clicking it
/// re-orders the pane -- see `sortKeyForColumn`.
pub const header_row = 1;
pub const list_top = 2;
/// The Size and Modified columns' widths.
pub const size_w = 8;
pub const date_w = 16;

/// Where a pane's chrome rows fall, each moved down a row by the tab
/// strip while there is one.
pub const Rows = struct {
    /// 1 while the side has two or more tabs, else 0.
    strip: usize,

    pub fn title(self: Rows) usize {
        return self.strip;
    }

    pub fn header(self: Rows) usize {
        return self.strip + header_row;
    }

    pub fn listTop(self: Rows) usize {
        return self.strip + list_top;
    }

    pub fn chrome(self: Rows) usize {
        return self.strip + chrome_rows;
    }
};

/// Where one pane's columns fall, for its current width and view.
pub const Columns = struct {
    icon_col: usize,
    name_col: usize,
    name_w: usize,
    size_col: ?usize,
    date_col: ?usize,
};

/// Which column a click at pane-local column `col` on the header row
/// belongs to, or null for the gutter left of the Name column (the icon
/// column, which sorts nothing). The columns run left to right with no
/// gaps worth caring about, so each one claims everything up to the next.
pub fn sortKeyForColumn(cols: Columns, col: usize) ?pane_mod.SortKey {
    if (col < cols.name_col) return null;
    if (cols.date_col) |d| {
        if (col >= d) return .time;
    }
    if (cols.size_col) |sz| {
        if (col >= sz) return .size;
    }
    return .name;
}

/// A header label with the sort arrow on the column currently in force,
/// matching `core.Table`'s `▴`/`▾`. Returns a slice of `buf`.
pub fn headerLabel(buf: []u8, text: []const u8, sort: pane_mod.Sort, key: pane_mod.SortKey) []const u8 {
    if (sort.key != key) return text;
    const arrow = switch (sort.dir) {
        .ascending => "\u{25B4}", // ▴
        .descending => "\u{25BE}", // ▾
    };
    return std.fmt.bufPrint(buf, "{s} {s}", .{ text, arrow }) catch text;
}

/// A name's colour by what it is: directory, link, special, executable.
pub fn entryColor(e: FileEntry) Color {
    return switch (e.kind) {
        .directory => style.fg_dir,
        .sym_link => style.fg_link,
        .other => style.fg_other,
        .file => if (e.mode & 0o111 != 0) style.fg_exec else style.fg_file,
    };
}

/// The columns for a pane `w` cells wide whose icons are `icon_px` tall
/// in `cell_w`-pixel cells: name always, then size and date as they fit.
pub fn columns(w: usize, icon_px: u32, cell_w: u32) Columns {
    const px: usize = icon_px;
    const cw: usize = @max(cell_w, 1);
    const icon_cols = (px + cw - 1) / cw;
    const name_col = 1 + icon_cols + 1;
    const min_name = 12;
    if (w >= name_col + min_name + 1 + size_w + 1 + date_w + 1) {
        const date_col = w - 1 - date_w;
        const size_col = date_col - 1 - size_w;
        return .{ .icon_col = 1, .name_col = name_col, .name_w = size_col - 1 - name_col, .size_col = size_col, .date_col = date_col };
    }
    if (w >= name_col + min_name + 1 + size_w + 1) {
        const size_col = w - 1 - size_w;
        return .{ .icon_col = 1, .name_col = name_col, .name_w = size_col - 1 - name_col, .size_col = size_col, .date_col = null };
    }
    return .{ .icon_col = 1, .name_col = name_col, .name_w = w -| (name_col + 1), .size_col = null, .date_col = null };
}

/// The column headers on `row`, the one in force carrying the sort
/// arrow. The Size label is right-aligned in its column the way the
/// sizes under it are, so the arrow sits against the numbers.
pub fn writeHeader(b: *Batch, layer: glyphwire.LayerHandle, p: *const Pane, row: usize, cols: Columns) !void {
    var head_buf: [32]u8 = undefined;
    try b.clear(.{ .layer = layer, .row = row, .rows = 1, .bg = style.bg_header });
    try b.writeText(headerLabel(&head_buf, "Name", p.sort, .name), .{ .layer = layer, .row = row, .col = cols.name_col, .fg = style.fg_header, .bg = style.bg_header });
    if (cols.size_col) |c| {
        const label = headerLabel(&head_buf, "Size", p.sort, .size);
        const pad = size_w -| gridlayout.displayWidth(label);
        try b.writeText(label, .{ .layer = layer, .row = row, .col = c + pad, .fg = style.fg_header, .bg = style.bg_header });
    }
    if (cols.date_col) |c| try b.writeText(headerLabel(&head_buf, "Modified", p.sort, .time), .{ .layer = layer, .row = row, .col = c, .fg = style.fg_header, .bg = style.bg_header });
}

/// Listing row `row`'s icon at screen row `y`, `icon_px` tall at most.
/// Drawn after the text: a text write clears a cell's foreground icon,
/// and a tall icon spills into the row below.
pub fn drawRowIcon(b: *Batch, layer: glyphwire.LayerHandle, p: *const Pane, row: usize, y: usize, cols: Columns, icon_px: u32) !void {
    const icon = if (p.entryAt(row)) |e| lsentries.iconForEntry(e.*) else "file/folder";
    try b.drawIcon(y, cols.icon_col, icon, .{
        .layer = layer,
        .scale = .natural,
        .h_align = .start,
        .v_align = if (p.view.rowHeight() > 1) .start else .center,
        .max_h = icon_px,
        .foreground = true,
    });
}

/// One listing row's colours and nothing else: a `set_bg` over the row's
/// band, a `set_fg` over it in the detail colour, and one more over the
/// name column when that differs. This is the whole point of the `.bg`
/// dirty level: the row's text and icon are already on the host and
/// correct, because nothing but the highlight moved -- a few hundred
/// bytes against resending the row.
pub fn setRowColors(b: *Batch, layer: glyphwire.LayerHandle, p: *const Pane, row: usize, y: usize, w: usize, cols: Columns, active_pane: bool, git: gitmarks.View) !void {
    const rh = p.view.rowHeight();
    const fg = rowFg(p, row, active_pane, git);
    try b.setBg(.{ .layer = layer, .row = y, .rows = rh, .cols = w, .bg = rowBg(p, row, active_pane) });
    try b.setFg(.{ .layer = layer, .row = y, .rows = rh, .cols = w, .fg = fg.detail });
    if (!fg.name.eql(fg.detail)) {
        try b.setFg(.{ .layer = layer, .row = y, .col = cols.name_col, .rows = 1, .cols = cols.name_w, .fg = fg.name });
    }
    // The git mark sits inside the name column, so it took the name's
    // colour just now and needs its own back.
    var nbuf: [std.Io.Dir.max_path_bytes + 8]u8 = undefined;
    const layout = rowNameLayout(&nbuf, p, row, cols, git);
    if (layout.mark != null and !fg.mark.eql(fg.name)) {
        try b.setFg(.{ .layer = layer, .row = y, .col = layout.mark_col, .rows = 1, .cols = 1, .fg = fg.mark });
    }
}

/// Row `row`'s name and git mark placed in the Name column
/// (`gitmarks.nameLayout`), the cut name in `buf`. Shared by `writeRow`
/// and `setRowColors` so both put the mark in the same cell.
fn rowNameLayout(buf: []u8, p: *const Pane, row: usize, cols: Columns, git: gitmarks.View) gitmarks.NameLayout {
    const entry = p.entryAt(row);
    const name = if (entry) |e| e.name else "..";
    const state = if (entry) |e| git.stateOf(e.*) else .none;
    return gitmarks.nameLayout(buf, name, state, git.position, cols.name_col, cols.name_w);
}

/// The host scrollbar's extent for `p` in a pane `height` rows tall with
/// `chrome` rows of chrome, in list-row units: the whole listing plus
/// the chrome, so its range matches `top`'s.
pub fn scrollExtent(p: *const Pane, chrome: usize, height: usize) usize {
    const rh = p.view.rowHeight();
    return p.rowCount() * rh + chrome + (height -| chrome) % rh;
}

/// A listing row's background: the cursor highlight, or the stripe.
/// Striped by the row's place in the listing, not by where it landed
/// on screen, so the pattern doesn't crawl as the pane scrolls. A
/// two-row entry is one stripe.
///
/// Split out of `writeRow` because `setRowColors` needs the same answer
/// without the text -- the two have to agree or a highlight move
/// would leave the wrong stripe behind.
pub fn rowBg(p: *const Pane, row: usize, active_pane: bool) glyphwire.Color {
    if (row == p.list.selected) return if (active_pane) style.bg_cursor else style.bg_cursor_inactive;
    return if (row % 2 == 1) style.bg_row_alt else style.bg_pane;
}

/// A listing row's text colours: `name` for the name column, `detail`
/// for everything else on the row (size, date, the permissions line,
/// the mark's `*`). The cursor row is all `list_cursor_fg`, which is
/// what reads on a light theme's saturated cursor; a marked row is
/// all the mark colour. Shared by `writeRow` and `setRowColors` for
/// the same reason `rowBg` is.
/// `mark` is the git mark's: its state's colour on an ordinary row, the
/// row's own on the cursor and marked rows, for the same reason the name
/// takes it there. Likewise a git-ignored name is dimmed only on an
/// ordinary row.
pub const RowFg = struct { name: glyphwire.Color, detail: glyphwire.Color, mark: glyphwire.Color };

pub fn rowFg(p: *const Pane, row: usize, active_pane: bool, git: gitmarks.View) RowFg {
    if (row == p.list.selected) {
        const c = if (active_pane) style.fg_cursor else style.fg_cursor_inactive;
        return .{ .name = c, .detail = c, .mark = c };
    }
    if (p.isMarked(row)) return .{ .name = style.fg_marked, .detail = style.fg_marked, .mark = style.fg_marked };
    const entry = p.entryAt(row) orelse return .{ .name = style.fg_dir, .detail = style.fg_detail, .mark = style.fg_dir };
    const state = git.stateOf(entry.*);
    const name = if (state == .ignored)
        (if (entry.kind == .directory) style.fg_ignored_dir else style.fg_ignored)
    else
        entryColor(entry.*);
    return .{ .name = name, .detail = style.fg_detail, .mark = gitmarks.markColor(state) };
}

pub fn writeRow(b: *Batch, layer: glyphwire.LayerHandle, p: *const Pane, row: usize, y: usize, w: usize, cols: Columns, active_pane: bool, git: gitmarks.View) !void {
    const rh = p.view.rowHeight();
    const marked = p.isMarked(row);
    const bg = rowBg(p, row, active_pane);
    try b.clear(.{ .layer = layer, .row = y, .rows = rh, .cols = w, .bg = bg });

    const entry = p.entryAt(row);
    const colors = rowFg(p, row, active_pane, git);
    const fg = colors.name;
    const detail_fg = colors.detail;

    if (marked) try b.writeText("*", .{ .layer = layer, .row = y, .col = 0, .fg = detail_fg, .bg = bg });

    var nbuf: [std.Io.Dir.max_path_bytes + 8]u8 = undefined;
    const layout = rowNameLayout(&nbuf, p, row, cols, git);
    // A deleted entry (git knows it, the disk doesn't) is struck through.
    const deleted = if (entry) |e| e.deleted else false;
    try b.writeText(layout.text, .{ .layer = layer, .row = y, .col = cols.name_col, .fg = fg, .bg = bg, .strikethrough = deleted });
    if (layout.mark) |m| try b.writeText(m, .{ .layer = layer, .row = y, .col = layout.mark_col, .fg = colors.mark, .bg = bg });

    if (cols.size_col) |c| {
        var sbuf: [24]u8 = undefined;
        const size_text = if (entry) |e| blk: {
            if (e.deleted) break :blk "";
            if ((e.link_target_kind orelse e.kind) == .directory) break :blk "   <DIR>";
            break :blk lsfmt.formatSize(&sbuf, e.size, false);
        } else "    <UP>";
        try b.writeText(size_text, .{ .layer = layer, .row = y, .col = c, .fg = detail_fg, .bg = bg });
    }
    if (cols.date_col) |c| {
        if (entry != null and !entry.?.deleted) {
            const e = entry.?;
            var tbuf: [20]u8 = undefined;
            try b.writeText(lsfmt.formatTimestamp(&tbuf, e.mtime_sec), .{ .layer = layer, .row = y, .col = c, .fg = detail_fg, .bg = bg });
        }
    }

    // Large view: permissions and owner under the name.
    if (rh > 1) {
        if (entry != null and !entry.?.deleted) {
            const e = entry.?;
            var perm_buf: [10]u8 = undefined;
            var owner_buf: [160]u8 = undefined;
            var line_buf: [200]u8 = undefined;
            const line = std.fmt.bufPrint(&line_buf, "{s}  {s}", .{
                lsfmt.formatPermBits(&perm_buf, e.mode),
                lsentries.ownerGroupText(&owner_buf, e.uid, e.gid),
            }) catch "";
            try b.writeText(line, .{ .layer = layer, .row = y + 1, .col = cols.name_col, .fg = detail_fg, .bg = bg, .max_cols = w -| (cols.name_col + 1) });
        }
    }
}

/// The last row of a pane: what's marked (or the cursor's entry) on
/// the left, and the directory's own total on the right -- how many
/// entries are listed and what they add up to (`Pane.totalBytes`,
/// this directory only).
pub fn writeFooter(b: *Batch, layer: glyphwire.LayerHandle, p: *const Pane, row: usize, w: usize) !void {
    try b.clear(.{ .layer = layer, .row = row, .rows = 1, .bg = style.bg_footer });
    var buf: [std.Io.Dir.max_path_bytes + 64]u8 = undefined;
    const marked = p.markedCount();
    const text: []const u8 = if (marked > 0) blk: {
        var sbuf: [24]u8 = undefined;
        const size = std.mem.trim(u8, lsfmt.formatSize(&sbuf, p.markedBytes(), false), " ");
        break :blk std.fmt.bufPrint(&buf, "{d} of {d} marked, {s}", .{ marked, p.entries.len, size }) catch "";
    } else if (p.current()) |e| blk: {
        if (e.link_target) |t| break :blk std.fmt.bufPrint(&buf, "{s} -> {s}", .{ e.name, t }) catch "";
        break :blk std.fmt.bufPrint(&buf, "{s}", .{e.name}) catch "";
    } else "";

    var total_buf: [64]u8 = undefined;
    var tsize_buf: [24]u8 = undefined;
    const total_size = std.mem.trim(u8, lsfmt.formatSize(&tsize_buf, p.totalBytes(), false), " ");
    const total = std.fmt.bufPrint(&total_buf, "{d} items, {s}", .{ p.entries.len, total_size }) catch "";
    const total_w = glyphwire.stringWidth(total);

    // The total owns the right end; the left text gets what's left,
    // with a gap, and is cut to it rather than running underneath.
    var left_max = w -| 2;
    if (total_w > 0 and w >= total_w + 3) {
        try b.writeText(total, .{ .layer = layer, .row = row, .col = w - 1 - total_w, .fg = style.fg_detail, .bg = style.bg_footer });
        left_max = w -| (total_w + 3);
    }
    if (text.len > 0 and left_max > 0) {
        var fit_buf: [std.Io.Dir.max_path_bytes + 64]u8 = undefined;
        try b.writeText(names.fit(&fit_buf, text, left_max), .{ .layer = layer, .row = row, .col = 1, .fg = if (marked > 0) style.fg_marked else style.fg_footer, .bg = style.bg_footer, .max_cols = left_max });
    }
}
