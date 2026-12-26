// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! Drag and drop inside the window: files dragged from one pane onto a
//! folder (in either pane) or onto the other pane's listing, moved there
//! or -- with Ctrl held at the drop -- copied.
//!
//! This is the windowless half: what a drag carries and where a pointer
//! position would drop it. `ui.zig` tracks the button and the pointer,
//! draws the card and the highlight, and runs the operation. The host is
//! never told a drag is happening; the highlight is `set_drop_target`,
//! which is presentation only. Alt+drag is the other drag, out of the
//! window, and the host's (`Ui.startDrag`).

const std = @import("std");
const glyphwire = @import("glyphwire");
const pane_mod = @import("pane.zig");
const fileops = @import("applib").fileops;
const names = @import("applib").names;
const style = @import("style.zig");

const Pane = pane_mod.Pane;

/// How far the pointer travels with the button down before a press turns
/// into a drag -- the same slop the host gives its own Alt+drag, so a
/// shaky click still lands as a click.
pub const threshold_px = 6;

/// What's under the pointer, as far as dropping goes: a pane, and the
/// listing row there if it's over one. Null `row` is the rest of the
/// pane -- its title, headers, footer, or the empty space under a short
/// listing.
pub const Hit = struct {
    pane: usize,
    row: ?usize = null,
};

/// Where a drop would land.
pub const Target = struct {
    pane: usize,
    /// The folder row dropped on (`..` included), or null for the pane's
    /// own directory -- the highlight goes on that row, or over the
    /// pane's whole listing.
    row: ?usize,
    /// The directory the sources land in. Borrowed from the pane, so
    /// good until it reloads.
    dest: []const u8,
};

/// Where dropping `sources` (dragged out of pane `src_pane`) at `hit`
/// would put them, or null when it wouldn't do anything useful:
///
///   - a folder row, or `..`, is that folder, in either pane;
///   - anywhere else in the *other* pane is that pane's directory;
///   - anywhere else in the pane the drag started in is nothing -- the
///     files are already there;
///   - so is a destination that is the sources' own directory (the other
///     pane showing the same place), and a folder that is one of the
///     sources or under one: a directory can't go inside itself.
pub fn resolve(panes: *const [2]Pane, src_pane: usize, sources: []const []const u8, hit: Hit) ?Target {
    const p = &panes[hit.pane];
    const target: Target = folder: {
        if (hit.row) |row| {
            if (p.isParentRow(row)) {
                break :folder .{ .pane = hit.pane, .row = row, .dest = std.fs.path.dirname(p.path) orelse "/" };
            }
            if (p.entryAt(row)) |e| {
                if ((e.link_target_kind orelse e.kind) == .directory) {
                    break :folder .{ .pane = hit.pane, .row = row, .dest = e.abs_path };
                }
            }
        }
        if (hit.pane == src_pane) return null;
        break :folder .{ .pane = hit.pane, .row = null, .dest = p.path };
    };

    if (std.mem.eql(u8, target.dest, panes[src_pane].path)) return null;
    for (sources) |s| {
        if (fileops.isWithin(target.dest, s)) return null;
    }
    return target;
}

/// What a drag starting on `row` carries: the pane's whole marked set
/// when the row is marked, else that row alone -- the rule Alt+drag
/// follows too. Empty for the `..` row and a deleted entry. The paths are borrowed from the
/// pane; the caller frees only the slice.
pub fn carried(alloc: std.mem.Allocator, p: *const Pane, row: usize) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(alloc);
    const entry = p.entryAt(row) orelse return out.toOwnedSlice(alloc);
    // Deleted entries (git's, on no disk) have no file to carry.
    if (p.isMarked(row)) {
        for (p.entries, p.marked) |e, m| {
            if (m and !e.deleted) try out.append(alloc, e.abs_path);
        }
    } else if (!entry.deleted) {
        try out.append(alloc, entry.abs_path);
    }
    return out.toOwnedSlice(alloc);
}

/// True once the pointer has moved `threshold_px` from where the button
/// went down, on either axis.
pub fn pastThreshold(from_x: f32, from_y: f32, x: f32, y: f32) bool {
    return @abs(x - from_x) >= threshold_px or @abs(y - from_y) >= threshold_px;
}

/// A left press on a listing row with the button still down. It turns
/// into a `Drag` once the pointer travels `threshold_px`, or is just a
/// click when the button comes back up first.
pub const Press = struct {
    pane: usize,
    row: usize,
    px: glyphwire.PxPos,
    /// A Ctrl+click marks its row, but only once the button is released
    /// without a drag: Ctrl+drag is a copy, and must not mark on the way.
    ctrl_mark: bool,
};

/// Files being dragged between the panes.
pub const Drag = struct {
    src_pane: usize,
    /// Borrowed from the source pane, which nothing reloads while a drag
    /// is live: keys and typing are swallowed until it ends. The slice
    /// is owned.
    sources: [][]const u8,
    /// The icon of the row the drag started on, for the card.
    icon: []const u8,
    /// Ctrl is down: the drop copies instead of moving.
    copy: bool,
    /// The pointer's cell, from the latest `mouse_move`.
    cell: glyphwire.CellPos,
    /// Where a drop right now would land, kept current by `updateDrag`.
    target: ?Target = null,
};

/// The card under the pointer while `d` is live: `+` when it would copy,
/// the row's icon, then the name or how many there are -- just off the
/// pointer's corner, pulled back inside a `win_cols` x `win_rows`
/// window near the edges. Shown on `layer`.
pub fn paintCard(b: *glyphwire.Client.Batch, layer: glyphwire.LayerHandle, d: *const Drag, win_cols: usize, win_rows: usize, cell_h: u32) !void {
    var label_buf: [32]u8 = undefined;
    const label = if (d.sources.len == 1)
        std.fs.path.basename(d.sources[0])
    else
        try std.fmt.bufPrint(&label_buf, "{d} files", .{d.sources.len});
    const label_cols = @min(glyphwire.stringWidth(label), 40);
    // ` + ` (or three blanks), the icon's two cells, a space, the label,
    // a space.
    const card_cols = 3 + 2 + 1 + label_cols + 1;
    const row = if (d.cell.row + 1 < win_rows) d.cell.row + 1 else d.cell.row -| 1;
    const col = @min(d.cell.col + 2, win_cols -| card_cols);

    try b.setLayerSize(layer, card_cols, 1);
    try b.setLayerCellPosition(layer, row, col);
    try b.clear(.{ .layer = layer, .bg = style.bg_dialog });
    if (d.copy) try b.writeText("+", .{ .layer = layer, .row = 0, .col = 1, .fg = style.fg_marked, .bg = style.bg_dialog });
    var fit_buf: [std.fs.max_name_bytes + 8]u8 = undefined;
    try b.writeText(names.fit(&fit_buf, label, label_cols), .{ .layer = layer, .row = 0, .col = 6, .fg = style.fg_dialog, .bg = style.bg_dialog, .max_cols = label_cols });
    try b.drawIcon(0, 3, d.icon, .{
        .layer = layer,
        .scale = .natural,
        .h_align = .start,
        .v_align = .center,
        .max_h = cell_h,
        .foreground = true,
    });
    try b.setLayerVisible(layer, true);
}
