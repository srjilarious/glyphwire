// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! The buffer tab strip's geometry.
//!
//! One row above the buffer pane listing every open buffer, with a close
//! box on each tab. Everything here is pure -- it turns a list of labels
//! into column ranges and answers "which tab is under this column" --
//! so the strip's layout, its hit testing and its tooltip placement
//! are all unit-testable without a display server. `zoe/ui.zig` does the
//! drawing and owns the buffer list itself.
//!
//! A tab is laid out as
//!
//!     ` label × `           and, when the buffer is modified,
//!     ` label + × `         and, when its file was deleted on disk,
//!     ` ✘ label × `
//!
//! with a `│` separator between neighbours. The strip is measured in
//! *strip* columns, from its left end: a strip wider than the pane
//! scrolls sideways between two arrows rather than shrinking its tabs,
//! so a tab's label never turns into an ellipsis. That scrolling, and
//! turning pane columns into strip columns, is `applib.tabstrip`'s,
//! shared with salacommander's strip.

const std = @import("std");
const glyphwire = @import("glyphwire");
const tabstrip = @import("applib").tabstrip;

/// The close box. One cell, and a plain `×` (U+00D7) rather than a
/// heavier dingbat -- it is in every font a terminal is likely to use,
/// and it is single-width everywhere.
pub const close_glyph = "×";
/// Drawn between neighbouring tabs, not after the last one.
pub const separator = "│";
/// `+` in the tab, matching the statusline's `[+]`.
pub const dirty_mark = "+";
/// Leads the label of a buffer whose file is gone from disk
/// (`diskwatch.gone`), drawn in the error colour. `✘` (U+2718) rather
/// than the ❌ emoji: it is in the usual monospace and Nerd fonts, where
/// the emoji needs a fallback font with symbols, and it is one cell wide
/// like the other marks.
pub const gone_mark = "✘";

pub const Tab = struct {
    /// What the tab shows -- a path's basename, or `[No Name]`.
    label: []const u8,
    /// Whether the buffer has unsaved changes.
    dirty: bool,
    /// Whether the buffer's file has been deleted on disk.
    gone: bool = false,
};

/// Where one tab landed, in strip columns.
pub const Span = struct {
    /// `[start, end)` -- the whole tab, separator excluded.
    start: usize,
    end: usize,
    /// The single column the close box occupies.
    close: usize,
};

/// One group's strip: its spans, scroll and what was last pushed to its
/// layer (`applib/tabstrip.zig`).
pub const Strip = tabstrip.Strip(Span);

/// What a click at some strip column landed on.
pub const Hit = struct {
    index: usize,
    /// True when the click was on the close box rather than the tab body.
    close: bool,
};

/// The cells one tab occupies: a space either side of the label, the
/// close box and its own leading space, plus ` +` when modified and
/// `✘ ` when deleted.
pub fn tabWidth(t: Tab) usize {
    const gone: usize = if (t.gone) glyphwire.stringWidth(gone_mark) + 1 else 0;
    const dirty: usize = if (t.dirty) 2 else 0;
    return 1 + gone + glyphwire.stringWidth(t.label) + dirty + 1 + 1 + 1;
}

/// Lays `tabs` out left to right into `out` (cleared first) and returns
/// the strip's total width, separators included.
pub fn layout(
    alloc: std.mem.Allocator,
    tabs: []const Tab,
    out: *std.ArrayList(Span),
) !usize {
    out.clearRetainingCapacity();
    var col: usize = 0;
    for (tabs, 0..) |t, i| {
        const w = tabWidth(t);
        try out.append(alloc, .{
            .start = col,
            .end = col + w,
            // The close box sits one space in from the tab's right edge.
            .close = col + w - 2,
        });
        col += w;
        if (i + 1 < tabs.len) col += glyphwire.stringWidth(separator);
    }
    return col;
}

/// The tab under strip column `col`, or null for the gap between tabs
/// and the empty space past the last one.
pub fn hit(spans: []const Span, col: usize) ?Hit {
    for (spans, 0..) |s, i| {
        if (col < s.start or col >= s.end) continue;
        return .{ .index = i, .close = col == s.close };
    }
    return null;
}

/// Where a tab dropped at strip column `col` goes in the list: before
/// the first tab whose middle is right of the drop, so dropping on a
/// tab's left half lands in front of it and on its right half after it.
/// Past the last tab (or on an empty strip) is the end.
pub fn dropIndex(spans: []const Span, col: usize) usize {
    for (spans, 0..) |s, i| {
        if (col < s.start + (s.end - s.start) / 2) return i;
    }
    return spans.len;
}

/// The label for a buffer path -- its basename, since the statusline
/// already carries the full path. Buffers whose basenames collide are
/// shown identically; the statusline disambiguates them.
pub fn labelFor(path: ?[]const u8) []const u8 {
    const p = path orelse return "[No Name]";
    const base = std.fs.path.basename(p);
    return if (base.len == 0) p else base;
}

// ── Path tooltip ─────────────────────────────────────────────────────
//
// Resting the pointer on a tab pops up that buffer's full path under it,
// since the tab itself only shows the basename. The popup is a single row
// with the panel drawn over just that row: its border is a pixel thin and
// sits in the row's top and bottom pixels, which glyphs never reach, and
// its rounded corners fit in a one-cell margin either side of the path.

/// The tooltip's height: just the path's row.
pub const tip_rows: usize = 1;
/// The columns the panel's corners take, one each side of the path.
pub const tip_chrome_cols: usize = 2;
/// Where a clipped path's missing head is marked.
pub const tip_ellipsis = "…";

/// Where a tab's tooltip goes, in window cells. Always `tip_rows` tall.
pub const TipRect = struct {
    row: usize,
    col: usize,
    cols: usize,
};

/// The strip and window geometry `tipRect` places against.
pub const TipArea = struct {
    /// The tab strip's row and first column on screen.
    strip_row: usize,
    strip_col: usize,
    /// The strip's horizontal scroll, as in `Group.strip.scroll`.
    scroll: usize,
    /// The columns the tooltip must stay inside -- the whole window, so a
    /// long path can extend left over the file tree.
    area_col: usize,
    area_cols: usize,
};

/// The tooltip for the tab at `span`, holding a path `text_cols` wide:
/// on the row under the strip, left-aligned with the tab's left edge (or
/// the strip's, for a tab scrolled partly off it), and pulled left when
/// it would run off the window's right edge. As wide as the path needs,
/// up to the window; null when not even one column of path would fit.
pub fn tipRect(span: Span, text_cols: usize, area: TipArea) ?TipRect {
    const cols = @min(text_cols + tip_chrome_cols, area.area_cols);
    if (cols <= tip_chrome_cols) return null;
    const tab_col = area.strip_col + (span.start -| area.scroll);
    const right_most = area.area_col + (area.area_cols - cols);
    return .{
        .row = area.strip_row + 1,
        .col = @max(area.area_col, @min(tab_col, right_most)),
        .cols = cols,
    };
}

/// `path` cut to fit `max_cols` display columns. A path that doesn't fit
/// loses its *head*, marked with `tip_ellipsis`: the file name and the
/// directories nearest it are what tell two tabs of the same name apart.
pub const Clipped = struct {
    ellipsis: bool,
    /// The part of the path that is shown: all of it, or a suffix.
    tail: []const u8,
};

pub fn clipHead(path: []const u8, max_cols: usize) Clipped {
    if (glyphwire.stringWidth(path) <= max_cols) return .{ .ellipsis = false, .tail = path };
    const mark_cols = glyphwire.stringWidth(tip_ellipsis);
    if (max_cols <= mark_cols) return .{ .ellipsis = true, .tail = "" };
    const room = max_cols - mark_cols;
    // The longest suffix that fits, starting on a UTF-8 lead byte so a
    // multi-byte character is never split.
    var i: usize = 1;
    while (i < path.len) : (i += 1) {
        if (path[i] & 0xC0 == 0x80) continue;
        if (glyphwire.stringWidth(path[i..]) <= room) break;
    }
    return .{ .ellipsis = true, .tail = path[i..] };
}

/// Which tabs a bulk close takes, relative to the shown one: those to
/// its left, those to its right, or every tab but it (`:tabonly`). The
/// shown tab is never in the set, so a bulk close can't empty a group.
pub const CloseSet = enum {
    left,
    right,
    others,

    /// Whether tab `i` is closed by this set when tab `active` is shown.
    pub fn takes(self: CloseSet, active: usize, i: usize) bool {
        return switch (self) {
            .left => i < active,
            .right => i > active,
            .others => i != active,
        };
    }
};
