// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: MPL-2.0

//! The two halves of how a context stores its layer objects (tables,
//! outlines, rects, nine-patches).
//!
//! An object lives on the layer it was created on (`ObjectMap`, one per
//! kind on each `Layer`), because that is where rendering and the
//! layer's own scroll/resize/reflow passes look for it. Its handle comes
//! from a counter on the `Context` (`HandleIndex`, one per kind), so a
//! handle names one object across the whole context, and the index also
//! records which layer that object is on. A per-object message therefore
//! carries the handle alone: the index finds the layer, and the layer's
//! `ObjectMap` finds the object.

const std = @import("std");
const core = @import("core.zig");

const LayerHandle = core.LayerHandle;

/// One kind of object on one layer: the objects by handle, plus the
/// order they were added in. `AutoHashMap` iteration order is
/// unspecified, so anything that has to walk objects in paint order
/// (a hit-test where the last drawn wins) walks `order` instead.
///
/// Doesn't free the values: `Table` and `Outline` own memory and `Rect`
/// and `NinePatch` don't, so the layer frees what it has to before
/// `deinit`, and a caller of `fetchRemove` frees the value it got back.
pub fn ObjectMap(comptime H: type, comptime T: type) type {
    return struct {
        const Self = @This();

        map: std.AutoHashMapUnmanaged(H, T) = .empty,
        order: std.ArrayList(H) = .empty,

        pub fn deinit(self: *Self, alloc: std.mem.Allocator) void {
            self.map.deinit(alloc);
            self.order.deinit(alloc);
        }

        /// Adds `value` under `handle`, last in `order`. Either both
        /// halves take it or neither does.
        pub fn put(self: *Self, alloc: std.mem.Allocator, handle: H, value: T) !void {
            try self.order.ensureUnusedCapacity(alloc, 1);
            try self.map.put(alloc, handle, value);
            self.order.appendAssumeCapacity(handle);
        }

        /// Removes `handle` from both halves and hands its value back, or
        /// null if it isn't here.
        pub fn fetchRemove(self: *Self, handle: H) ?T {
            const kv = self.map.fetchRemove(handle) orelse return null;
            for (self.order.items, 0..) |h, i| {
                if (h == handle) {
                    _ = self.order.orderedRemove(i);
                    break;
                }
            }
            return kv.value;
        }

        pub fn get(self: *const Self, handle: H) ?T {
            return self.map.get(handle);
        }

        pub fn getPtr(self: *Self, handle: H) ?*T {
            return self.map.getPtr(handle);
        }

        pub fn count(self: *const Self) usize {
            return self.map.count();
        }

        pub fn valueIterator(self: *const Self) std.AutoHashMapUnmanaged(H, T).ValueIterator {
            return self.map.valueIterator();
        }

        /// Handles in the order they were added.
        pub fn handles(self: *const Self) []const H {
            return self.order.items;
        }
    };
}

/// One kind of object across a whole context: the counter its handles
/// come from, and which layer each live handle's object is on. Handles
/// are never reused, so a stale one fails to resolve rather than naming
/// a newer object.
pub fn HandleIndex(comptime H: type) type {
    return struct {
        const Self = @This();

        next: u32 = 1,
        layer_of: std.AutoHashMapUnmanaged(H, LayerHandle) = .empty,

        pub fn deinit(self: *Self, alloc: std.mem.Allocator) void {
            self.layer_of.deinit(alloc);
        }

        /// A fresh handle, recorded as living on `layer`. The counter only
        /// moves once the record is in, so a failed claim spends nothing.
        pub fn claim(self: *Self, alloc: std.mem.Allocator, layer: LayerHandle) !H {
            const handle: H = @enumFromInt(self.next);
            try self.layer_of.put(alloc, handle, layer);
            self.next += 1;
            return handle;
        }

        /// Forgets `handle`. A no-op for one that isn't recorded.
        pub fn release(self: *Self, handle: H) void {
            _ = self.layer_of.remove(handle);
        }

        /// The layer `handle`'s object is on, or null for a handle that
        /// was never issued or has been released.
        pub fn layerOf(self: *const Self, handle: H) ?LayerHandle {
            return self.layer_of.get(handle);
        }
    };
}
