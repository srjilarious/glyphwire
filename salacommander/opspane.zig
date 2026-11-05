// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! The Ctrl+J operations pane's words and geometry, apart from drawing:
//! which icon a job gets, the status line beside it, how much of its
//! progress bar is filled, and the cursor over the list. `Ui` draws
//! with these (`renderOps`); tests check them without a window.
//!
//! Each job is two rows: its state icon and what it is, with the
//! status at the right edge; then its progress bar and the entry it is
//! on. The icons are the bundled `assets/icons/ops/` set, the same one
//! the key bar uses to flag a job waiting on an answer.

const std = @import("std");
const opqueue = @import("opqueue.zig");
const fileops = @import("applib").fileops;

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
