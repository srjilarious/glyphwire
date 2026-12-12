// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! Helpers more than one of the dispatch test files use
//! (`dispatch_tests.zig`, `dispatch_layer_tests.zig`, ...). Not a test
//! group itself.

const std = @import("std");
const testz = @import("testz");
const glyphwire = @import("glyphwire");
const wire = glyphwire.wire;
const dispatch = glyphwire.dispatch;

/// Frames `body` and feeds it through a `FrameDecoder`, returning the
/// decoded body. Exercises wire framing + reassembly the way a real
/// in-process harness would, without a real socket.
pub fn roundTripThroughWire(alloc: std.mem.Allocator, body: []const u8) ![]u8 {
    var aw = std.Io.Writer.Allocating.init(alloc);
    defer aw.deinit();
    try wire.writeFrame(&aw.writer, body);

    var decoder: wire.FrameDecoder = .{};
    defer decoder.deinit(alloc);
    try decoder.feed(alloc, aw.writer.buffered());

    return (try decoder.next(alloc)).?;
}

/// Whether a broadcast's MessagePack body, in the JSON form a JSON
/// subscriber is sent, contains `needle`.
pub fn expectPushHas(alloc: std.mem.Allocator, body: []const u8, needle: []const u8) !void {
    const json = try glyphwire.codec.msgpackToJson(alloc, body);
    defer alloc.free(json);
    try testz.expectTrue(std.mem.indexOf(u8, json, needle) != null);
}

/// Runs one JSON body through the framing round trip and the dispatcher,
/// asserting it produced no response (i.e. it was a notification). Any
/// broadcast it did produce is freed here -- the real caller is
/// `Server.serveConnection`, which owns that body.
pub fn notifyThrough(alloc: std.mem.Allocator, d: *dispatch.Dispatcher, body: []const u8) !void {
    const decoded = try roundTripThroughWire(alloc, body);
    defer alloc.free(decoded);
    const result = try d.handle(alloc, decoded);
    if (result.broadcast) |b| alloc.free(b.body);
    try testz.expectTrue(result.response == null);
}

/// Frees a `HandleResult`'s response and any broadcast body.
pub fn freeResult(alloc: std.mem.Allocator, r: dispatch.HandleResult) void {
    if (r.response) |b| alloc.free(b);
    if (r.broadcast) |b| alloc.free(b.body);
}

pub const SplitResponse = struct { result: glyphwire.protocol.GetSplitResult };

/// `{"method":"attach_context","params":{"context":<context>,"token":"<token>"}}`,
/// owned by the caller.
pub fn attachContextMsg(alloc: std.mem.Allocator, context: glyphwire.ContextHandle, token: []const u8) ![]u8 {
    return std.fmt.allocPrint(alloc,
        \\{{"jsonrpc":"2.0","method":"attach_context","params":{{"context":{d},"token":"{s}"}}}}
    , .{ context, token });
}

/// Runs `list_contexts` on `d` and returns the parsed result.
pub fn listContexts(d: *dispatch.Dispatcher, alloc: std.mem.Allocator) !std.json.Parsed(ListContextsResponse) {
    const res = try d.handle(alloc,
        \\{"jsonrpc":"2.0","id":9,"method":"list_contexts"}
    );
    if (res.broadcast) |b| alloc.free(b.body);
    const body = res.response.?;
    defer alloc.free(body);
    return std.json.parseFromSlice(ListContextsResponse, alloc, body, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    });
}

pub const ListContextsResponse = struct { result: glyphwire.protocol.ListContextsResult };
