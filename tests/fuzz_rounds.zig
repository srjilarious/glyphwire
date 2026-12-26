// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! One round of each fuzz target, driven by a seed: `tests/fuzz.zig`
//! (`zig build fuzz`) runs many, `tests/fuzz_tests.zig` a few in the
//! normal suite.
//!
//! The targets are the places the host reads bytes it didn't write: the
//! escape parser, the request dispatcher (JSON and MessagePack), and the
//! remote trunk's frame headers. The host is the one process holding every
//! pane, so the property under test is only that nothing panics. An error
//! return is a fine answer to nonsense.
//!
//! The same seed always makes the same input, so a crash is replayed with
//! `zig build fuzz -- <target> <seed> 1`.

const std = @import("std");
const glyphwire = @import("glyphwire");
const dispatch = glyphwire.dispatch;

pub const Target = enum { vt, requests, msgpack, mux };

pub fn round(target: Target, alloc: std.mem.Allocator, seed: u64) !void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const r = prng.random();
    switch (target) {
        .vt => try vtRound(alloc, r),
        .requests => try requestRound(alloc, r, .json),
        .msgpack => try requestRound(alloc, r, .msgpack),
        .mux => muxRound(r),
    }
}

/// A number worth trying: mostly small, often right at an integer limit.
fn number(r: std.Random) i128 {
    const edges = [_]i128{
        0,                        1,                    65535,                    65536,
        std.math.maxInt(i32),     std.math.maxInt(u32), std.math.maxInt(i64) - 1, std.math.maxInt(i64),
        std.math.maxInt(u64) - 1, std.math.maxInt(u64), std.math.maxInt(u64) + 1, dispatch.max_param,
    };
    return if (r.boolean()) r.uintLessThan(u8, 40) else edges[r.uintLessThan(usize, edges.len)];
}

fn signed(r: std.Random) i128 {
    const n = number(r);
    return if (r.boolean()) -n else n;
}

// ─── Escapes ─────────────────────────────────────────────────────────────

const csi_finals = "ABCDEFGHIJKLMPSTXZ@`abcdefghlmnprstu";

const vt_pieces = [_][]const u8{
    "\x1b[",    "\x1b[?",   "\x1b[>",   "\x1b[=",      "\x1b]52;c;aGk=\x07", "\x1b]0;title",
    "\x1b(0",   "\x1b(B",   "\x0e",     "\x0f",        "\x1bM",              "\x1bD",
    "\x1bE",    "\x1b7",    "\x1b8",    "\x1bH",       "\x1bc",              "\x1b[!p",
    "\n",       "\r",       "\t",       "\x08",        "\x07",               "\x18",
    "\x1b\\",
    "漢",
    "👨‍👩‍👧",
    "e\u{301}", "\u{200b}", "\u{9c}",   "\x1b[?1049h", "\x1b[?1049l",        "\x1b[4h",
    "\x1b[4l",  "\x1b[?7l", "\x1b[?7h", "abc",         " ",                  "~",
};

fn vtRound(alloc: std.mem.Allocator, r: std.Random) !void {
    var layer: glyphwire.Layer = try .init(alloc, side(r, 90), side(r, 30), r.uintLessThan(usize, 50));
    defer layer.deinit();
    layer.pty_mode = r.boolean();
    layer.reflow = r.boolean();

    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(alloc);
    for (0..4) |_| {
        bytes.clearRetainingCapacity();
        for (0..40) |_| {
            if (r.boolean()) {
                try bytes.appendSlice(alloc, vt_pieces[r.uintLessThan(usize, vt_pieces.len)]);
                continue;
            }
            try bytes.appendSlice(alloc, "\x1b[");
            for (0..r.uintLessThan(usize, 4)) |i| {
                if (i > 0) try bytes.append(alloc, ';');
                try bytes.print(alloc, "{d}", .{number(r)});
            }
            try bytes.append(alloc, csi_finals[r.uintLessThan(usize, csi_finals.len)]);
        }
        const scale = r.enumValue(glyphwire.TextScale);
        try layer.writeTextOpts(bytes.items, glyphwire.default_style.fg, glyphwire.default_style.bg, .{
            .scale = scale,
            .max_cols = if (r.boolean()) r.int(usize) else null,
        });
        if (layer.takeClipboard()) |text| alloc.free(text);
        try layer.resize(side(r, 90), side(r, 30));
    }
}

/// A layer side: one cell often enough to matter, since that is where a
/// wide character has nowhere to go.
fn side(r: std.Random, max: usize) usize {
    return if (r.uintLessThan(u8, 6) == 0) 1 else r.intRangeAtMost(usize, 1, max);
}

// ─── Requests ────────────────────────────────────────────────────────────

/// Request bodies' `method` and `params`, with `#` for a number, `^` for one
/// that fits 32 bits (a pixel measure), `%` for a signed one, `$` for a float, `@` for a size and `!` for a handle. A
/// size is small or past every limit, never in between, so a round doesn't
/// spend its time filling gigabytes a real client could also ask for.
const requests = [_][2][]const u8{
    .{ "write_text", "{\"layer\":!,\"row\":#,\"col\":#,\"max_cols\":#,\"pad\":true,\"text\":\"ab漢c\\n\"}" },
    .{ "write_text", "{\"text\":\"\\u001b[#C\\u001b[#X漢 tail\"}" },
    .{ "write_text", "{\"row\":#,\"col\":#,\"scale\":\"x3\",\"text\":\"漢a\"}" },
    .{ "write_text", "{\"text\":\"1\\n2\\n3\\n4\\n5\\n6\\n7\\n8\\n9\\n\"}" },
    .{ "write_text", "{\"metadata_id\":1,\"text\":\"tagged\"}" },
    .{ "insert_cells", "{\"count\":#}" },
    .{ "delete_cells", "{\"count\":#}" },
    .{ "move_content", "{\"layer\":!,\"top\":#,\"bot\":#,\"count\":#}" },
    .{ "move_content", "{\"top\":#,\"count\":#,\"direction\":\"down\"}" },
    .{ "clear", "{\"layer\":!,\"row\":#,\"col\":#,\"rows\":#,\"cols\":#}" },
    .{ "set_bg", "{\"row\":#,\"col\":#,\"rows\":#,\"cols\":#,\"bg\":{\"r\":1,\"g\":2,\"b\":3}}" },
    .{ "set_fg", "{\"row\":#,\"col\":#,\"rows\":#,\"cols\":#,\"fg\":{\"r\":1,\"g\":2,\"b\":3}}" },
    .{ "set_underline", "{\"row\":#,\"col\":#,\"rows\":#,\"cols\":#,\"underline\":\"curly\"}" },
    .{ "set_property", "{\"layer\":!,\"property\":\"cursor\",\"row\":#,\"col\":#}" },
    .{ "set_property", "{\"layer\":!,\"property\":\"position\",\"x\":$,\"y\":$}" },
    .{ "set_property", "{\"layer\":!,\"property\":\"cell_position\",\"row\":#,\"col\":#}" },
    .{ "set_property", "{\"layer\":!,\"property\":\"size\",\"rows\":@,\"cols\":@}" },
    .{ "set_property", "{\"layer\":!,\"property\":\"viewport\",\"rows\":#,\"cols\":#}" },
    .{ "set_property", "{\"layer\":!,\"property\":\"scroll_offset\",\"rows\":#,\"cols\":#,\"row\":#,\"col\":#}" },
    .{ "set_property", "{\"layer\":!,\"property\":\"scroll_mode\",\"mode\":\"client\"}" },
    .{ "set_property", "{\"layer\":!,\"property\":\"content_extent\",\"rows\":#,\"cols\":#}" },
    .{ "set_property", "{\"layer\":!,\"property\":\"opacity\",\"value\":$}" },
    .{ "set_property", "{\"layer\":!,\"property\":\"shadow\",\"shadow\":{\"x\":2147483647,\"y\":-2147483648,\"blur\":^,\"radius\":^,\"spread\":2147483647}}" },
    .{ "set_property", "{\"property\":\"selection_flow\",\"mode\":\"vertical_rl\",\"cols\":#,\"col\":#}" },
    .{ "set_property", "{\"property\":\"reflow\",\"enabled\":true,\"row\":#}" },
    .{ "get_property", "{\"layer\":!,\"property\":\"cell_position\"}" },
    .{ "get_property", "{\"layer\":!,\"property\":\"scrollbars\"}" },
    .{ "get_cells", "{\"layer\":!,\"view_offset\":#}" },
    .{ "scroll_view", "{\"layer\":!,\"offset\":#,\"delta\":%}" },
    .{ "scroll_view", "{\"delta\":%}" },
    .{ "create_layer", "{\"width\":@,\"height\":@,\"scrollback_rows\":@}" },
    .{ "set_selection", "{\"anchor\":{\"above\":%,\"col\":#},\"active\":{\"above\":%,\"col\":#}}" },
    .{ "update_selection", "{\"active\":{\"above\":%,\"col\":#}}" },
    .{ "get_selection_text", "{}" },
    .{ "toggle_highlight", "{\"row\":#,\"col\":#,\"view_offset\":#}" },
    .{ "activate_at", "{\"row\":#,\"col\":#,\"view_offset\":#}" },
    .{ "create_metadata", "{\"json\":\"{}\"}" },
    .{ "tag_metadata", "{\"row\":#,\"col\":#,\"metadata_id\":1}" },
    .{ "get_metadata", "{\"row\":#,\"col\":#,\"view_offset\":#}" },
    .{ "find_metadata", "{\"above\":%,\"col\":#,\"direction\":\"next\"}" },
    .{ "find_metadata", "{\"above\":%,\"col\":#,\"direction\":\"prev\"}" },
    .{ "draw_image", "{\"handle\":1,\"row\":#,\"col\":#,\"row_span\":@,\"col_span\":#,\"scale\":$,\"src_x\":^,\"src_y\":^,\"src_w\":^,\"src_h\":^}" },
    .{ "create_rect", "{\"x\":^,\"y\":^,\"w\":^,\"h\":^,\"line_width\":^,\"color\":{\"r\":1,\"g\":2,\"b\":3}}" },
    .{ "update_rect", "{\"rect\":1,\"x\":^,\"y\":^,\"w\":^,\"h\":^}" },
    .{ "set_drop_target", "{\"mode\":\"cells\",\"row\":#,\"col\":#,\"rows\":#,\"cols\":#}" },
    .{ "create_table", "{\"row\":#,\"col\":#,\"columns\":[{\"name\":\"A\",\"width\":#,\"min_width\":#,\"overflow\":\"ellipsis_middle\"},{\"name\":\"B\",\"width\":4,\"overflow\":\"wrap\"}],\"style\":{\"row_height\":@}}" },
    .{ "table_set_rows", "{\"table\":1,\"rows\":[[{\"display\":\"one\"},{\"display\":\"two three\"}],[{\"display\":\"漢字\"},{\"display\":\"\"}]]}" },
    .{ "table_set_sort", "{\"table\":1,\"column\":#}" },
    .{ "create_outline", "{\"row\":#,\"col\":#,\"width\":#,\"style\":{\"indent\":#}}" },
    .{ "outline_set_nodes", "{\"outline\":1,\"nodes\":[{\"runs\":[{\"text\":\"a\"}],\"collapsible\":true},{\"depth\":200,\"runs\":[{\"text\":\"漢\"}]}]}" },
    .{ "outline_set_collapsed", "{\"outline\":1,\"node\":#,\"collapsed\":true}" },
    .{ "create_split", "{\"axis\":\"row\"}" },
    .{ "set_split_children", "{\"split\":1,\"children\":[{\"layer\":1,\"fixed\":#},{\"layer\":2,\"weight\":$}]}" },
    .{ "set_root_split", "{\"split\":1}" },
    .{ "move_divider", "{\"split\":1,\"index\":#,\"delta\":%}" },
};

/// A PNG as far as the header reader goes: nothing here decodes pixels.
const tiny_png = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x01\x00\x00\x00\x01\x00\x08\x06\x00\x00\x00".*;

fn requestRound(alloc: std.mem.Allocator, r: std.Random, format: glyphwire.wire.Format) !void {
    var ctx: glyphwire.Context = try .init(alloc, side(r, 60), side(r, 20), r.uintLessThan(usize, 30));
    defer ctx.deinit();
    _ = try ctx.loadImage(.png, &tiny_png);
    var d: dispatch.Dispatcher = .init(&ctx);

    // One of everything, so requests that name a handle find it.
    for ([_][]const u8{
        "{\"method\":\"create_layer\",\"id\":1,\"params\":{\"width\":12,\"height\":5,\"scrollback_rows\":8}}",
        "{\"method\":\"create_metadata\",\"id\":1,\"params\":{\"json\":\"{}\"}}",
        "{\"method\":\"create_table\",\"id\":1,\"params\":{\"row\":0,\"col\":0,\"columns\":[{\"name\":\"A\",\"width\":4},{\"name\":\"B\",\"width\":4}]}}",
        "{\"method\":\"create_outline\",\"id\":1,\"params\":{\"row\":3,\"col\":0}}",
        "{\"method\":\"create_rect\",\"id\":1,\"params\":{\"x\":0,\"y\":0,\"w\":9,\"h\":9,\"color\":{\"r\":1,\"g\":2,\"b\":3}}}",
        "{\"method\":\"create_split\",\"id\":1,\"params\":{\"axis\":\"row\"}}",
    }) |setup| handleOne(alloc, &d, setup);
    d.format = format;

    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(alloc);
    for (0..30) |_| {
        body.clearRetainingCapacity();
        const method, const params = requests[r.uintLessThan(usize, requests.len)];
        try body.print(alloc, "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"{s}\",\"params\":", .{method});
        try fillParams(alloc, &body, r, params);
        try body.append(alloc, '}');

        switch (format) {
            .json => handleOne(alloc, &d, body.items),
            .msgpack => {
                const value = try std.json.parseFromSlice(std.json.Value, alloc, body.items, .{});
                defer value.deinit();
                const packed_body = try glyphwire.msgpack.encodeAlloc(alloc, value.value, .{});
                defer alloc.free(packed_body);
                // Half the time, damage it: lengths and type tags included.
                if (r.boolean()) for (0..r.intRangeAtMost(usize, 1, 3)) |_| {
                    packed_body[r.uintLessThan(usize, packed_body.len)] = r.int(u8);
                };
                handleOne(alloc, &d, packed_body);
            },
        }
        // What the host asks of the layer each frame.
        for (0..ctx.root.height) |row| {
            _ = ctx.root.sel.colRange(-@as(i64, @intCast(row)));
        }
        if (r.uintLessThan(u8, 10) == 0) try ctx.resize(side(r, 60), side(r, 20));
    }
}

fn handleOne(alloc: std.mem.Allocator, d: *dispatch.Dispatcher, body: []const u8) void {
    const result = d.handle(alloc, body) catch return;
    if (result.response) |b| alloc.free(b);
    if (result.broadcast) |b| alloc.free(b.body);
    if (result.broadcast_after) |b| alloc.free(b.body);
}

fn fillParams(alloc: std.mem.Allocator, out: *std.ArrayList(u8), r: std.Random, params: []const u8) !void {
    const floats = [_][]const u8{ "0", "0.5", "1", "-3.25", "1e-40", "1e38", "-1e38", "1e999" };
    for (params) |c| switch (c) {
        '#' => try out.print(alloc, "{d}", .{number(r)}),
        '^' => try out.print(alloc, "{d}", .{@min(number(r), std.math.maxInt(u32))}),
        '%' => try out.print(alloc, "{d}", .{signed(r)}),
        '$' => try out.appendSlice(alloc, floats[r.uintLessThan(usize, floats.len)]),
        '!' => try out.print(alloc, "{d}", .{r.uintLessThan(u8, 3)}),
        '@' => {
            const huge = r.uintLessThan(u8, 4) == 0;
            try out.print(alloc, "{d}", .{if (huge) std.math.maxInt(i64) else r.uintLessThan(u64, 40)});
        },
        else => try out.append(alloc, c),
    };
}

// ─── Remote trunk ────────────────────────────────────────────────────────

fn muxRound(r: std.Random) void {
    const pieces = [_][]const u8{ "GW-Mux: ", "data", "open", "close", " ", "\r\n", "\r\n\r\n", "\n", "-1", "1" };
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    if (r.boolean()) w.print("GW-Mux: data {d} {d}\r\n\r\n", .{ number(r), number(r) }) catch {};
    for (0..r.uintLessThan(usize, 12)) |_| {
        switch (r.uintLessThan(u8, 6)) {
            0 => w.print("{d}", .{signed(r)}) catch break,
            1 => w.writeByte(r.int(u8)) catch break,
            else => w.writeAll(pieces[r.uintLessThan(usize, pieces.len)]) catch break,
        }
    }
    var reader: std.Io.Reader = .fixed(w.buffered());
    while (true) _ = glyphwire.mux.readHeader(&reader) catch return;
}
