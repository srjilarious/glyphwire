// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! The Ctrl+J operations pane: its words and geometry -- which icon a
//! job gets, the status line beside it, how much of its progress bar is
//! filled, the cursor over the list -- tested without a window, and
//! `Pane`, the popup itself: open or not, its layer, its keys and
//! clicks, and drawing it over the queue (`opqueue.Queue`). `ui.zig`
//! routes keys and clicks to it while it's open and answers a job's
//! question when it says to.
//!
//! Each job is two rows: its state icon and what it is, with the
//! status at the right edge; then its progress bar and the entry it is
//! on. The icons are the bundled `assets/icons/ops/` set, the same one
//! the key bar uses to flag a job waiting on an answer.

const std = @import("std");
const glyphwire = @import("glyphwire");
const opqueue = @import("opqueue.zig");
const style = @import("style.zig");

const Batch = glyphwire.Client.Batch;
const fileops = @import("applib").fileops;
const names = @import("applib").names;

/// Rows per job.
pub const job_rows = 2;

/// Icon names, as glyphwire-host registers `assets/icons/ops/*.png`.
pub const icon_queued = "ops/queued";
pub const icon_running = "ops/running";
pub const icon_paused = "ops/paused";
pub const icon_ask = "ops/ask";
pub const icon_done = "ops/done";
pub const icon_failed = "ops/failed";
pub const icon_cancelled = "ops/cancelled";

pub fn iconFor(v: opqueue.Queue.View) []const u8 {
    return switch (v.status) {
        .queued => if (v.paused) icon_paused else icon_queued,
        .running => if (v.paused) icon_paused else icon_running,
        .asking => icon_ask,
        .done => if (v.failure or v.result.failed > 0)
            icon_failed
        else if (v.result.cancelled)
            icon_cancelled
        else
            icon_done,
    };
}

/// The verb a finished job's summary uses: "copied 3".
pub fn pastTense(kind: fileops.Kind) []const u8 {
    return switch (kind) {
        .copy => "copied",
        .move => "moved",
        .trash => "trashed",
        .delete => "deleted",
        .chmod => "changed the mode of",
        .chown => "changed the owner of",
    };
}

/// What the right edge of a job's first row says. `elapsed_ns` is how
/// long it has run, for the rate. Borrows `buf`.
pub fn statusText(buf: []u8, v: opqueue.Queue.View, c: *const fileops.Control, elapsed_ns: i96) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    switch (v.status) {
        .queued => w.writeAll(if (v.paused) "held" else "queued") catch {},
        .asking => w.writeAll("needs an answer") catch {},
        .running => {
            if (v.paused) w.writeAll("paused") catch {};
            if (c.scanning.load(.acquire)) {
                if (v.paused) w.writeAll(" · ") catch {};
                w.print("counting {d}", .{c.items_total.load(.acquire)}) catch {};
            } else if (c.fraction()) |f| {
                if (v.paused) w.writeAll(" · ") catch {};
                w.print("{d}%", .{percent(f)}) catch {};
                const bt = c.bytes_total.load(.acquire);
                if (bt > 0) {
                    var a: [16]u8 = undefined;
                    var b: [16]u8 = undefined;
                    w.print(" · {s} of {s}", .{ opqueue.formatBytes(&a, c.bytes_done.load(.acquire)), opqueue.formatBytes(&b, bt) }) catch {};
                    if (!v.paused) if (rate(c.bytes_done.load(.acquire), elapsed_ns)) |r| {
                        var rb: [16]u8 = undefined;
                        w.print(" · {s}/s", .{opqueue.formatBytes(&rb, r)}) catch {};
                    };
                }
            }
        },
        .done => {
            const r = v.result;
            if (v.failure) {
                w.writeAll("failed") catch {};
            } else {
                if (r.cancelled) w.writeAll("cancelled, ") catch {};
                w.print("{s} {d}", .{ pastTense(v.job.kind), r.done }) catch {};
                if (r.skipped > 0) w.print(", skipped {d}", .{r.skipped}) catch {};
                if (r.failed > 0) w.print(", {d} failed", .{r.failed}) catch {};
            }
        },
    }
    return w.buffered();
}

/// 0..100, rounded down so 100 means finished.
pub fn percent(f: f64) u8 {
    const p: u8 = @intFromFloat(@floor(std.math.clamp(f, 0, 1) * 100));
    return p;
}

/// Bytes per second, or null before a second's worth of run to judge by.
pub fn rate(bytes: u64, elapsed_ns: i96) ?u64 {
    if (elapsed_ns < std.time.ns_per_s) return null;
    const per: i128 = @divTrunc(@as(i128, bytes) * std.time.ns_per_s, elapsed_ns);
    return @intCast(@max(per, 0));
}

/// How many of `width` cells a progress bar fills for `f` (0..1).
pub fn filledCells(f: f64, width: usize) usize {
    const w: f64 = @floatFromInt(width);
    const n: usize = @intFromFloat(@floor(std.math.clamp(f, 0, 1) * w));
    return @min(n, width);
}

/// `text` cut to `max` columns by taking out its middle, so both the
/// verb at the front and the name at the end of a long path survive:
/// "Copy a.txt to /home/…/opsdemo/dst". Counts bytes as columns, which
/// paths and the words around them nearly always are, and never cuts a
/// UTF-8 sequence. Borrows `buf` (or returns `text` when it fits).
pub fn ellipsizeMiddle(buf: []u8, text: []const u8, max: usize) []const u8 {
    const mark = "…";
    if (text.len <= max) return text;
    if (max <= 1) return text[0..0];
    const keep = @min(max - 1, buf.len -| mark.len);
    var head = keep / 2;
    var tail_start = text.len - (keep - head);
    while (head > 0 and (text[head] & 0xC0) == 0x80) head -= 1;
    while (tail_start < text.len and (text[tail_start] & 0xC0) == 0x80) tail_start += 1;
    const tail = text[tail_start..];
    @memcpy(buf[0..head], text[0..head]);
    @memcpy(buf[head..][0..mark.len], mark);
    @memcpy(buf[head + mark.len ..][0..tail.len], tail);
    return buf[0 .. head + mark.len + tail.len];
}

/// The pane's cursor and scroll over the job list.
pub const Cursor = struct {
    selected: usize = 0,
    /// The first job shown.
    top: usize = 0,

    /// Keeps the cursor on a job and that job in the `visible` jobs
    /// shown, after the list changed or the cursor moved.
    pub fn clamp(self: *Cursor, n: usize, visible: usize) void {
        if (n == 0) {
            self.* = .{};
            return;
        }
        self.selected = @min(self.selected, n - 1);
        const v = @max(visible, 1);
        if (self.selected < self.top) self.top = self.selected;
        if (self.selected >= self.top + v) self.top = self.selected + 1 - v;
        self.top = @min(self.top, n -| v);
    }

    pub fn move(self: *Cursor, delta: i64, n: usize, visible: usize) void {
        if (n == 0) return;
        const s: i64 = @intCast(self.selected);
        self.selected = @intCast(std.math.clamp(s + delta, 0, @as(i64, @intCast(n - 1))));
        self.clamp(n, visible);
    }
};

/// The key hints along the pane's last row, in priority order: as many
/// as fit are shown.
pub const hints = [_][]const u8{
    "Space pause/resume",
    "Del cancel",
    "Enter answer/run now",
    "x clear done",
    "Esc close",
};

pub fn errorText(err: anyerror) []const u8 {
    return switch (err) {
        error.AccessDenied, error.PermissionDenied => "permission denied",
        error.FileNotFound => "no such file or directory",
        error.PathAlreadyExists => "already exists",
        error.DestNotDirectory => "destination is not a directory",
        error.DestInsideSource => "can't put a directory inside itself",
        error.NoSpaceLeft => "no space left on device",
        error.ReadOnlyFileSystem => "read-only file system",
        error.DirNotEmpty => "directory not empty",
        error.NoTrash => "no trash on its filesystem could be used",
        error.InTrash => "it's in the trash already",
        else => @errorName(err),
    };
}

// ── The popup ────────────────────────────────────────────────────────

/// Up to this many columns wide, and this many jobs before it scrolls.
pub const max_cols = 96;
pub const max_jobs = 8;

/// Room for every job the queue can hold at once.
const ViewsBuf = [opqueue.keep_finished + 64]opqueue.Queue.View;

/// What a key or click in the pane asks of the caller.
pub const Outcome = union(enum) {
    /// Not the pane's key: nothing happened.
    ignored,
    /// Handled here; the pane and the bar repaint.
    handled,
    close,
    /// Enter on a job with a question: put it up.
    answer: *opqueue.Job,
};

/// The Ctrl+J popup over the panes. Modal while open, like the other
/// popups: keys go to it, and a click outside closes it.
pub const Pane = struct {
    layer: glyphwire.LayerHandle,
    open: bool = false,
    cursor: Cursor = .{},
    /// Where it was last drawn, in context cells, for clicks.
    rect: struct { row: usize = 0, col: usize = 0, w: usize = 0, h: usize = 0 } = .{},
    dirty: bool = false,

    /// Opens it, onto the job that wants an answer if one does: that's
    /// most often why it was opened.
    pub fn show(self: *Pane, queue: *opqueue.Queue) void {
        self.open = true;
        if (queue.asking()) |asking| {
            var views_buf: ViewsBuf = undefined;
            for (queue.views(&views_buf), 0..) |v, i| {
                if (v.job == asking) self.cursor.selected = i;
            }
        }
        self.dirty = true;
    }

    pub fn hide(self: *Pane, client: *glyphwire.Client) !void {
        self.open = false;
        self.dirty = false;
        try client.setLayerVisible(self.layer, false);
    }

    /// Something in the queue changed: redraw if it's up.
    pub fn queueChanged(self: *Pane) void {
        self.dirty = self.open;
    }

    /// How many jobs it shows at once in a window `win_rows` tall.
    pub fn visibleJobs(win_rows: usize) usize {
        const fit = (win_rows -| 6) / job_rows;
        return @max(@min(max_jobs, fit), 1);
    }

    /// The job under the cursor, if any.
    pub fn selected(self: *const Pane, queue: *opqueue.Queue) ?*opqueue.Job {
        var views_buf: ViewsBuf = undefined;
        const vs = queue.views(&views_buf);
        if (vs.len == 0) return null;
        return vs[@min(self.cursor.selected, vs.len - 1)].job;
    }

    /// A key: moving the cursor, and Space/p pause, Delete/c cancel,
    /// r run now, x clear the finished, Enter answer (or run now).
    pub fn key(self: *Pane, queue: *opqueue.Queue, k: glyphwire.Key, win_rows: usize) Outcome {
        const n = queue.len();
        const vis = visibleJobs(win_rows);
        const c = &self.cursor;
        switch (k) {
            .escape => return .close,
            .up, .k => c.move(-1, n, vis),
            .down, .j => c.move(1, n, vis),
            .page_up => c.move(-@as(i64, @intCast(vis)), n, vis),
            .page_down => c.move(@intCast(vis), n, vis),
            .home => c.move(-@as(i64, @intCast(n)), n, vis),
            .end => c.move(@intCast(n), n, vis),
            .space, .p => if (self.selected(queue)) |j| queue.togglePause(j),
            .delete, .c => if (self.selected(queue)) |j| queue.cancel(j),
            .r => if (self.selected(queue)) |j| queue.runNow(j),
            .x => {
                queue.clearFinished();
                c.clamp(queue.len(), vis);
            },
            .enter => if (self.selected(queue)) |j| {
                if (queue.questionOf(j) != null) {
                    self.dirty = true;
                    return .{ .answer = j };
                }
                queue.runNow(j);
            },
            else => return .ignored,
        }
        self.dirty = true;
        return .handled;
    }

    /// A click on a job selects it (a double-click does what Enter
    /// does); one outside the pane closes it.
    pub fn click(self: *Pane, queue: *opqueue.Queue, m: glyphwire.MouseButtonEvent, win_rows: usize) Outcome {
        const r = self.rect;
        const inside = m.cell.row >= r.row and m.cell.row < r.row + r.h and m.cell.col >= r.col and m.cell.col < r.col + r.w;
        if (!inside) return .close;
        if (m.button != .left) return .ignored;
        const local = m.cell.row - r.row;
        if (local < 2) return .ignored;
        const i = self.cursor.top + (local - 2) / job_rows;
        if (i >= queue.len()) return .ignored;
        self.cursor.selected = i;
        self.dirty = true;
        if (m.clicks >= 2) return self.key(queue, .enter, win_rows);
        return .handled;
    }

    /// Draws it centred in a `win_cols` x `win_rows` window: a title
    /// row, two rows per job, the key hints along the bottom.
    pub fn render(self: *Pane, client: *glyphwire.Client, io: std.Io, queue: *opqueue.Queue, win_cols: usize, win_rows: usize, cell_h: u32) !void {
        self.dirty = false;
        if (!self.open) return;
        const layer = self.layer;
        var views_buf: ViewsBuf = undefined;
        const vs = queue.views(&views_buf);
        const vis = visibleJobs(win_rows);
        self.cursor.clamp(vs.len, vis);
        const shown = @min(vs.len -| self.cursor.top, vis);

        const w: usize = @min(max_cols, @max(win_cols -| 4, 30));
        const body = if (shown == 0) 1 else shown * job_rows;
        const h = @min(body + 4, @max(win_rows -| 1, 5));
        const row0 = (win_rows -| h) / 2;
        const col0 = (win_cols -| w) / 2;
        self.rect = .{ .row = row0, .col = col0, .w = w, .h = h };

        var b = client.batch();
        defer b.deinit();
        try b.setLayerSize(layer, w, h);
        try b.setLayerCellPosition(layer, row0, col0);
        try b.clear(.{ .layer = layer, .bg = style.bg_dialog });
        var title_buf: [64]u8 = undefined;
        const title = if (vs.len > vis)
            std.fmt.bufPrint(&title_buf, " Operations ({d}-{d} of {d}) ", .{ self.cursor.top + 1, self.cursor.top + shown, vs.len }) catch " Operations "
        else
            " Operations ";
        try b.clear(.{ .layer = layer, .row = 0, .rows = 1, .bg = style.bg_dialog_title });
        try b.writeText(title, .{ .layer = layer, .row = 0, .col = (w -| glyphwire.stringWidth(title)) / 2, .fg = style.fg_title_active, .bg = style.bg_dialog_title, .max_cols = w });

        if (shown == 0) {
            try b.writeText("Nothing running or queued.", .{ .layer = layer, .row = 2, .col = 3, .fg = style.fg_detail, .bg = style.bg_dialog, .max_cols = w -| 4 });
        }
        const now = std.Io.Clock.awake.now(io).nanoseconds;
        for (vs[self.cursor.top..][0..shown], 0..) |v, k| {
            try writeJob(&b, layer, io, queue, v, 2 + k * job_rows, w, self.cursor.top + k == self.cursor.selected, now);
        }

        // The key hints, as many as fit.
        var hcol: usize = 2;
        for (hints) |hint| {
            const hw = glyphwire.stringWidth(hint);
            if (hcol + hw + 2 > w) break;
            try b.writeText(hint, .{ .layer = layer, .row = h - 1, .col = hcol, .fg = style.fg_detail, .bg = style.bg_dialog });
            hcol += hw + 3;
        }

        // Icons last: a text write clears a cell's foreground icon.
        for (vs[self.cursor.top..][0..shown], 0..) |v, k| {
            try b.drawIcon(2 + k * job_rows, 2, iconFor(v), .{
                .layer = layer,
                .scale = .natural,
                .h_align = .start,
                .max_h = cell_h,
                .foreground = true,
            });
        }
        try b.setLayerVisible(layer, true);
        var sent = try b.send();
        sent.deinit();
    }
};

/// One job's two rows at `row`: what it is with its status at the
/// right, then its progress bar and the entry it's on (or its question,
/// or how it ended).
fn writeJob(b: *Batch, layer: glyphwire.LayerHandle, io: std.Io, queue: *opqueue.Queue, v: opqueue.Queue.View, row: usize, w: usize, is_selected: bool, now: i96) !void {
    const j = v.job;
    const bg = if (is_selected) style.bg_button_focus else style.bg_dialog;
    try b.clear(.{ .layer = layer, .row = row, .rows = job_rows, .col = 1, .cols = w -| 2, .bg = bg });

    var sbuf: [160]u8 = undefined;
    const elapsed = if (j.started_ns == 0) 0 else now - j.started_ns;
    const status = statusText(&sbuf, v, &j.control, elapsed);
    const status_w = glyphwire.stringWidth(status);
    const status_fg = if (v.status == .asking)
        style.fg_warn
    else if (v.status == .done and (v.failure or v.result.failed > 0))
        style.fg_error
    else if (v.status == .done and !v.result.cancelled)
        style.fg_ok
    else if (v.status == .running)
        style.fg_dialog
    else
        style.fg_detail;
    const status_col = w -| (status_w + 2);
    try b.writeText(status, .{ .layer = layer, .row = row, .col = status_col, .fg = status_fg, .bg = bg, .max_cols = w -| 2 });

    var dbuf: [256]u8 = undefined;
    var ebuf: [256]u8 = undefined;
    const what = ellipsizeMiddle(&ebuf, j.describe(&dbuf), status_col -| 7);
    try b.writeText(what, .{ .layer = layer, .row = row, .col = 5, .fg = style.fg_dialog, .bg = bg, .max_cols = status_col -| 6 });

    // Second row.
    const r2 = row + 1;
    const text_max = w -| 7;
    switch (v.status) {
        .asking => if (queue.questionOf(j)) |q| {
            var qbuf: [256]u8 = undefined;
            const line = switch (q) {
                .conflict => |c| std.fmt.bufPrint(&qbuf, "exists already: {s}  (Enter to answer)", .{c.dest}) catch "exists already",
                .failed => |f| std.fmt.bufPrint(&qbuf, "{s}: {s}  (Enter to answer)", .{ std.fs.path.basename(f.path), errorText(f.err) }) catch "failed",
                .no_trash => |n| std.fmt.bufPrint(&qbuf, "no trash for {s}  (Enter to answer)", .{std.fs.path.basename(n.path)}) catch "no trash",
            };
            var lbuf: [256]u8 = undefined;
            try b.writeText(ellipsizeMiddle(&lbuf, line, text_max), .{ .layer = layer, .row = r2, .col = 5, .fg = style.fg_warn, .bg = bg, .max_cols = text_max });
        },
        .done => {
            var errbuf: [256]u8 = undefined;
            const line: []const u8 = if (j.failure) |why|
                why
            else if (v.result.first_error) |e|
                std.fmt.bufPrint(&errbuf, "first error: {s}", .{errorText(e)}) catch ""
            else
                "";
            if (line.len > 0) try b.writeText(line, .{ .layer = layer, .row = r2, .col = 5, .fg = style.fg_error, .bg = bg, .max_cols = text_max });
        },
        .queued => {
            var fbuf: [256]u8 = undefined;
            const line = std.fmt.bufPrint(&fbuf, "from {s}", .{j.from}) catch "";
            var lbuf: [256]u8 = undefined;
            try b.writeText(ellipsizeMiddle(&lbuf, line, text_max), .{ .layer = layer, .row = r2, .col = 5, .fg = style.fg_detail, .bg = bg, .max_cols = text_max });
        },
        .running => {
            const bar_w: usize = @min(30, w / 3);
            const filled = if (j.control.fraction()) |f| filledCells(f, bar_w) else 0;
            try b.clear(.{ .layer = layer, .row = r2, .rows = 1, .col = 5, .cols = bar_w, .bg = style.bg_progress_empty });
            const fill = if (v.paused) style.bg_progress_paused else style.bg_progress;
            if (filled > 0) try b.clear(.{ .layer = layer, .row = r2, .rows = 1, .col = 5, .cols = filled, .bg = fill });
            var nbuf: [256]u8 = undefined;
            const name = j.control.currentName(io, &nbuf);
            var fit_buf: [264]u8 = undefined;
            try b.writeText(names.fit(&fit_buf, name, w -| (bar_w + 9)), .{ .layer = layer, .row = r2, .col = 5 + bar_w + 2, .fg = style.fg_detail, .bg = bg, .max_cols = w -| (bar_w + 9) });
        },
    }
}
