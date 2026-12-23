// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: GPL-3.0-or-later

//! The session's structure: split trees and their layout, layer
//! ownership, the context registry and visibility stack, panes, the pane
//! forest (one window per tree) and the window prefix.

const std = @import("std");
const testz = @import("testz");
const glyphwire = @import("glyphwire");

// ─── split_tree.SplitTree ───────────────────────────────────────────────
//
// The generic tree under both `Context`'s layer splits and `Session`'s
// pane splits, tested with a leaf type of its own.

const TestChild = struct {
    target: Target,
    size: glyphwire.split_tree.Size = .{ .weight = 1 },

    const Target = union(enum) { leaf: u8, split: TestSplit };
    const TestSplit = enum(u32) { _ };
};
const TestTree = glyphwire.split_tree.SplitTree(TestChild, .{ .max_depth = 4, .min_extent = 3 });

const PlacedLeaf = struct { leaf: u8, rect: glyphwire.CellRect };

/// Collects every leaf `layout` places, in order.
const TestPlacer = struct {
    placed: *std.ArrayList(PlacedLeaf),
    alloc: std.mem.Allocator,

    pub fn place(self: TestPlacer, target: TestChild.Target, rect: glyphwire.CellRect) !void {
        try self.placed.append(self.alloc, .{ .leaf = target.leaf, .rect = rect });
    }
};

/// Fixed children are measured first, weights share the rest, the gap
/// sits between resizable children, and a nested split lays out inside
/// its slot.
pub fn splitTreeLaysOutLeavesAndBandsTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var tree = TestTree.init(alloc);
    defer tree.deinit(alloc);
    const inner = try tree.create(.column, false);
    try TestTree.setChildren(alloc, tree.node(inner).?, &.{
        .{ .target = .{ .leaf = 2 }, .size = .{ .weight = 1 } },
        .{ .target = .{ .leaf = 3 }, .size = .{ .fixed = 2 } },
    });
    const root = try tree.create(.row, true);
    try TestTree.setChildren(alloc, tree.node(root).?, &.{
        .{ .target = .{ .leaf = 1 }, .size = .{ .fixed = 10 } },
        .{ .target = .{ .split = inner }, .size = .{ .weight = 1 } },
    });
    tree.root = root;

    var placed: std.ArrayList(PlacedLeaf) = .empty;
    defer placed.deinit(alloc);
    var bands: std.ArrayList(TestTree.Divider) = .empty;
    defer bands.deinit(alloc);
    try tree.layout(alloc, .{ .cols = 41, .rows = 20 }, 1, TestPlacer{ .placed = &placed, .alloc = alloc }, &bands);

    try testz.expectEqual(placed.items.len, 3);
    try testz.expectEqual(placed.items[0].leaf, 1);
    try testz.expectEqual(placed.items[0].rect.cols, 10);
    // 41 - 10 - one gap cell, and no gap inside the non-resizable split.
    try testz.expectEqual(placed.items[1].rect.col, 11);
    try testz.expectEqual(placed.items[1].rect.cols, 30);
    try testz.expectEqual(placed.items[1].rect.rows, 18);
    try testz.expectEqual(placed.items[2].rect.row, 18);
    try testz.expectEqual(placed.items[2].rect.rows, 2);
    try testz.expectEqual(bands.items.len, 1);
    try testz.expectEqual(bands.items[0].split, root);
    try testz.expectEqual(bands.items[0].rect.col, 10);
}

/// A drag keeps each child's sizing mode, never squeezes one below
/// `min_extent`, and does nothing on a split that isn't resizable.
pub fn splitTreeMoveDividerTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var tree = TestTree.init(alloc);
    defer tree.deinit(alloc);
    const root = try tree.create(.row, true);
    const split = tree.node(root).?;
    try TestTree.setChildren(alloc, split, &.{
        .{ .target = .{ .leaf = 1 }, .size = .{ .fixed = 10 } },
        .{ .target = .{ .leaf = 2 }, .size = .{ .weight = 1 } },
    });
    // Not laid out yet: nothing to drag against.
    try testz.expectFalse(TestTree.moveDivider(alloc, split, 0, 5, 1));

    tree.root = root;
    var placed: std.ArrayList(PlacedLeaf) = .empty;
    defer placed.deinit(alloc);
    try tree.layout(alloc, .{ .cols = 31, .rows = 5 }, 1, TestPlacer{ .placed = &placed, .alloc = alloc }, null);

    try testz.expectTrue(TestTree.moveDivider(alloc, split, 0, 5, 1));
    try testz.expectEqual(split.children.items[0].size.fixed, 15);
    try testz.expectTrue(split.children.items[1].size == .weight);
    // Clamped so the right child keeps `min_extent` cells.
    try testz.expectTrue(TestTree.moveDivider(alloc, split, 0, 100, 1));
    try testz.expectEqual(split.children.items[0].size.fixed, 27);

    split.resizable = false;
    try testz.expectFalse(TestTree.moveDivider(alloc, split, 0, -5, 1));
}

/// Destroying the root clears it; an unknown handle is reported, not
/// ignored.
pub fn splitTreeDestroyTest(_: std.Io, alloc: std.mem.Allocator) !void {
    var tree = TestTree.init(alloc);
    defer tree.deinit(alloc);
    const root = try tree.create(.row, true);
    tree.root = root;
    try testz.expectTrue(tree.destroy(alloc, root));
    try testz.expectTrue(tree.root == null);
    try testz.expectFalse(tree.destroy(alloc, root));
    try testz.expectFalse(TestTree.replaceChild(tree.node(try tree.create(.row, true)).?, 0, .{ .leaf = 1 }, null));
}

// ─── Split layout ───────────────────────────────────────────────────────

/// The pane arrangement zoe uses: a tree beside a buffer, with a
/// one-row statusline underneath both.
fn buildEditorLayout(ctx: *glyphwire.Context) !struct {
    root: glyphwire.SplitHandle,
    panes: glyphwire.SplitHandle,
    tree: glyphwire.LayerHandle,
    buffer: glyphwire.LayerHandle,
    status: glyphwire.LayerHandle,
} {
    const tree = try ctx.createLayer(30, 200, 0);
    const buffer = try ctx.createLayer(200, 500, 0);
    const status = try ctx.createLayer(200, 1, 0);

    const panes = try ctx.createSplit(.row);
    try ctx.setSplitChildren(panes, &.{
        .{ .target = .{ .layer = tree }, .size = .{ .fixed = 20 } },
        .{ .target = .{ .layer = buffer }, .size = .{ .weight = 1 } },
    });

    const root = try ctx.createSplit(.column);
    try ctx.setSplitChildren(root, &.{
        .{ .target = .{ .split = panes }, .size = .{ .weight = 1 } },
        .{ .target = .{ .layer = status }, .size = .{ .fixed = 1 } },
    });
    try ctx.setRootSplit(root);

    return .{ .root = root, .panes = panes, .tree = tree, .buffer = buffer, .status = status };
}

pub fn splitLayoutPlacesPanesTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 100, 40, 0);
    defer ctx.deinit();
    const l = try buildEditorLayout(&ctx);

    var changed: std.ArrayList(glyphwire.LayerBounds) = .empty;
    defer changed.deinit(alloc);
    try ctx.layoutSplits(&changed, null);

    // Column split: the fixed 1-row statusline is measured first, the
    // nested row split takes the other 38 (one row goes to the divider).
    const status = ctx.layerPtr(l.status).?;
    try testz.expectEqual(status.pos_cells.?.row, 39);
    try testz.expectEqual(status.viewportRows(), 1);
    try testz.expectEqual(status.viewportCols(), 100);

    // Row split: a fixed 20-column tree, a divider, then the rest.
    const tree = ctx.layerPtr(l.tree).?;
    try testz.expectEqual(tree.pos_cells.?.col, 0);
    try testz.expectEqual(tree.viewportCols(), 20);
    try testz.expectEqual(tree.viewportRows(), 38);

    const buffer = ctx.layerPtr(l.buffer).?;
    try testz.expectEqual(buffer.pos_cells.?.col, 21);
    try testz.expectEqual(buffer.viewportCols(), 79);
    try testz.expectEqual(buffer.viewportRows(), 38);

    try testz.expectEqual(changed.items.len, 3);
}

pub fn splitLayoutIsIdempotentTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 100, 40, 0);
    defer ctx.deinit();
    _ = try buildEditorLayout(&ctx);

    var first: std.ArrayList(glyphwire.LayerBounds) = .empty;
    defer first.deinit(alloc);
    try ctx.layoutSplits(&first, null);
    try testz.expectEqual(first.items.len, 3);

    // Re-running with nothing changed reports nothing -- what makes it
    // safe for the host to re-walk the tree for divider geometry alone.
    var second: std.ArrayList(glyphwire.LayerBounds) = .empty;
    defer second.deinit(alloc);
    try ctx.layoutSplits(&second, null);
    try testz.expectEqual(second.items.len, 0);
}

pub fn splitLayoutStillReportsWhatASilentPassAppliedTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 100, 40, 0);
    defer ctx.deinit();
    _ = try buildEditorLayout(&ctx);

    var initial: std.ArrayList(glyphwire.LayerBounds) = .empty;
    defer initial.deinit(alloc);
    try ctx.layoutSplits(&initial, null);
    try testz.expectEqual(initial.items.len, 3);

    try ctx.resize(60, 20);

    // `Session.republish` re-walks every on-screen context's tree after
    // any pane change, collecting nothing -- and a window resize goes
    // through it (`layoutPanes`) *before* the server's `reportLayout`
    // gets to ask what moved. This silent pass therefore applies all the
    // new rects, and must not swallow them: a `layout` notification still
    // owes every client its new geometry.
    try ctx.layoutSplits(null, null);

    var changed: std.ArrayList(glyphwire.LayerBounds) = .empty;
    defer changed.deinit(alloc);
    try ctx.layoutSplits(&changed, null);
    try testz.expectEqual(changed.items.len, 3);

    // And once reported, it stays reported.
    var again: std.ArrayList(glyphwire.LayerBounds) = .empty;
    defer again.deinit(alloc);
    try ctx.layoutSplits(&again, null);
    try testz.expectEqual(again.items.len, 0);
}

pub fn splitLayoutFollowsAWindowResizeTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 100, 40, 0);
    defer ctx.deinit();
    const l = try buildEditorLayout(&ctx);
    try ctx.layoutSplits(null, null);

    try ctx.resize(60, 20);
    var changed: std.ArrayList(glyphwire.LayerBounds) = .empty;
    defer changed.deinit(alloc);
    try ctx.layoutSplits(&changed, null);

    const status = ctx.layerPtr(l.status).?;
    try testz.expectEqual(status.pos_cells.?.row, 19);
    try testz.expectEqual(status.viewportCols(), 60);

    // The fixed tree keeps its 20 columns; the weighted buffer absorbs
    // the loss, which is the whole point of the two sizing modes.
    try testz.expectEqual(ctx.layerPtr(l.tree).?.viewportCols(), 20);
    try testz.expectEqual(ctx.layerPtr(l.buffer).?.viewportCols(), 39);
}

pub fn splitDividersAreReportedTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 100, 40, 0);
    defer ctx.deinit();
    _ = try buildEditorLayout(&ctx);

    var dividers: std.ArrayList(glyphwire.DividerRect) = .empty;
    defer dividers.deinit(alloc);
    try ctx.layoutSplits(null, &dividers);

    // One per split with two children: the vertical band between tree and
    // buffer, and the horizontal one above the statusline.
    try testz.expectEqual(dividers.items.len, 2);

    var vertical_cols: usize = 0;
    var horizontal_rows: usize = 0;
    for (dividers.items) |d| switch (d.axis) {
        .row => {
            vertical_cols = d.rect.col;
            try testz.expectEqual(d.rect.cols, 1);
            try testz.expectEqual(d.rect.rows, 38);
        },
        .column => {
            horizontal_rows = d.rect.row;
            try testz.expectEqual(d.rect.rows, 1);
            try testz.expectEqual(d.rect.cols, 100);
        },
    };
    try testz.expectEqual(vertical_cols, 20);
    try testz.expectEqual(horizontal_rows, 38);
}

pub fn moveDividerResizesAFixedPaneTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 100, 40, 0);
    defer ctx.deinit();
    const l = try buildEditorLayout(&ctx);
    try ctx.layoutSplits(null, null);

    // Dragging the tree/buffer divider right by 6 cells: the tree is
    // `fixed`, so its cell count changes and the weighted buffer absorbs
    // the difference.
    try ctx.moveDivider(l.panes, 0, 6);
    try ctx.layoutSplits(null, null);
    try testz.expectEqual(ctx.layerPtr(l.tree).?.viewportCols(), 26);
    try testz.expectEqual(ctx.layerPtr(l.buffer).?.viewportCols(), 73);
}

pub fn moveDividerKeepsCombinedWeightTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 100, 10, 0);
    defer ctx.deinit();
    const left = try ctx.createLayer(200, 10, 0);
    const right = try ctx.createLayer(200, 10, 0);

    const split = try ctx.createSplit(.row);
    try ctx.setSplitChildren(split, &.{
        .{ .target = .{ .layer = left }, .size = .{ .weight = 1 } },
        .{ .target = .{ .layer = right }, .size = .{ .weight = 1 } },
    });
    try ctx.setRootSplit(split);
    try ctx.layoutSplits(null, null);

    // 99 usable columns, split evenly: 49 / 50.
    try testz.expectEqual(ctx.layerPtr(left).?.viewportCols(), 49);

    try ctx.moveDivider(split, 0, 20);
    try ctx.layoutSplits(null, null);
    const l_cols = ctx.layerPtr(left).?.viewportCols();
    const r_cols = ctx.layerPtr(right).?.viewportCols();
    try testz.expectEqual(l_cols, 69);
    // The pair still fills the split exactly -- the combined weight was
    // preserved, so nothing leaked out to the rest of the tree.
    try testz.expectEqual(l_cols + r_cols, 99);
}

pub fn moveDividerWontSqueezeAPaneToNothingTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 100, 10, 0);
    defer ctx.deinit();
    const left = try ctx.createLayer(200, 10, 0);
    const right = try ctx.createLayer(200, 10, 0);

    const split = try ctx.createSplit(.row);
    try ctx.setSplitChildren(split, &.{
        .{ .target = .{ .layer = left }, .size = .{ .fixed = 20 } },
        .{ .target = .{ .layer = right }, .size = .{ .weight = 1 } },
    });
    try ctx.setRootSplit(split);
    try ctx.layoutSplits(null, null);

    // A pane dragged to zero could never be grabbed back, so the drag
    // stops one cell short of that at each end.
    try ctx.moveDivider(split, 0, -500);
    try ctx.layoutSplits(null, null);
    try testz.expectEqual(ctx.layerPtr(left).?.viewportCols(), 1);

    try ctx.moveDivider(split, 0, 500);
    try ctx.layoutSplits(null, null);
    try testz.expectEqual(ctx.layerPtr(right).?.viewportCols(), 1);
}

/// Swapping what sits in a slot keeps the ratio the user dragged it to:
/// the case a client splitting one pane of several hits, where re-sending
/// the whole list would reset every other divider.
pub fn replaceSplitChildKeepsTheSlotsSizeTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 100, 10, 0);
    defer ctx.deinit();
    const left = try ctx.createLayer(200, 10, 0);
    const right = try ctx.createLayer(200, 10, 0);
    const other = try ctx.createLayer(200, 10, 0);

    const split = try ctx.createSplit(.row);
    try ctx.setSplitChildren(split, &.{
        .{ .target = .{ .layer = left }, .size = .{ .weight = 1 } },
        .{ .target = .{ .layer = right }, .size = .{ .weight = 1 } },
    });
    try ctx.setRootSplit(split);
    try ctx.layoutSplits(null, null);
    try ctx.moveDivider(split, 0, 20);

    try ctx.replaceSplitChild(split, 1, .{ .layer = other }, null);
    try ctx.layoutSplits(null, null);
    try testz.expectEqual(ctx.layerPtr(left).?.viewportCols(), 69);
    try testz.expectEqual(ctx.layerPtr(other).?.viewportCols(), 30);

    // A size given with the swap replaces the slot's.
    try ctx.replaceSplitChild(split, 0, .{ .layer = left }, .{ .fixed = 10 });
    try ctx.layoutSplits(null, null);
    try testz.expectEqual(ctx.layerPtr(left).?.viewportCols(), 10);
}

pub fn replaceSplitChildRejectsAMissingSlotTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 100, 10, 0);
    defer ctx.deinit();
    const layer = try ctx.createLayer(10, 10, 0);
    const split = try ctx.createSplit(.row);
    try ctx.setSplitChildren(split, &.{.{ .target = .{ .layer = layer } }});

    try testz.expectError(ctx.replaceSplitChild(split, 1, .{ .layer = layer }, null), error.SplitChildOutOfRange);
    try testz.expectError(ctx.replaceSplitChild(@enumFromInt(77), 0, .{ .layer = layer }, null), error.UnknownSplit);
}

/// Extents are what the last layout gave each child, and nothing before
/// the split has ever been laid out.
pub fn splitExtentsAreTheLastLayoutsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 100, 10, 0);
    defer ctx.deinit();
    const left = try ctx.createLayer(200, 10, 0);
    const right = try ctx.createLayer(200, 10, 0);
    const handle = try ctx.createSplit(.row);
    try ctx.setSplitChildren(handle, &.{
        .{ .target = .{ .layer = left }, .size = .{ .fixed = 20 } },
        .{ .target = .{ .layer = right }, .size = .{ .weight = 1 } },
    });
    const split = ctx.split_tree.node(handle).?;

    var extents: [2]usize = undefined;
    ctx.splitExtents(split, &extents);
    try testz.expectEqual(extents[0], 0);
    try testz.expectEqual(extents[1], 0);

    try ctx.setRootSplit(handle);
    try ctx.layoutSplits(null, null);
    ctx.splitExtents(split, &extents);
    try testz.expectEqual(extents[0], 20);
    try testz.expectEqual(extents[1], 79);
}

pub fn destroyingTheRootSplitDropsTheLayoutTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 100, 40, 0);
    defer ctx.deinit();
    const l = try buildEditorLayout(&ctx);
    try ctx.layoutSplits(null, null);

    try ctx.destroySplit(l.root);
    try testz.expectTrue(ctx.split_tree.root == null);

    // The layers survive their container, keeping the bounds they had --
    // a destroyed split frees the arrangement, not the panes.
    try testz.expectEqual(ctx.layerPtr(l.status).?.viewportRows(), 1);
    try testz.expectTrue(ctx.layerPtr(l.tree) != null);

    // And laying out again does nothing at all.
    var changed: std.ArrayList(glyphwire.LayerBounds) = .empty;
    defer changed.deinit(alloc);
    try ctx.layoutSplits(&changed, null);
    try testz.expectEqual(changed.items.len, 0);
}

pub fn splitRejectsUnknownHandlesTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 100, 40, 0);
    defer ctx.deinit();

    try testz.expectError(ctx.setRootSplit(@enumFromInt(77)), error.UnknownSplit);
    try testz.expectError(ctx.destroySplit(@enumFromInt(77)), error.UnknownSplit);
    try testz.expectError(ctx.setSplitChildren(@enumFromInt(77), &.{}), error.UnknownSplit);
    try testz.expectTrue(ctx.split_tree.root == null);
}

pub fn splitCycleStopsAtTheDepthCapTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 100, 40, 0);
    defer ctx.deinit();

    // A split containing itself: the layout walk has to terminate rather
    // than recurse until the stack runs out.
    const split = try ctx.createSplit(.row);
    try ctx.setSplitChildren(split, &.{.{ .target = .{ .split = split } }});
    try ctx.setRootSplit(split);
    try ctx.layoutSplits(null, null);
    try testz.expectTrue(ctx.split_tree.node(split).?.laid_out);
}

pub fn nonResizableSplitReservesNoGapAndEmitsNoDividerTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 100, 40, 0);
    defer ctx.deinit();
    const body = try ctx.createLayer(100, 40, 0);
    const status = try ctx.createLayer(100, 1, 0);

    const split = try ctx.createSplit(.column);
    ctx.split_tree.node(split).?.resizable = false;
    try ctx.setSplitChildren(split, &.{
        .{ .target = .{ .layer = body }, .size = .{ .weight = 1 } },
        .{ .target = .{ .layer = status }, .size = .{ .fixed = 1 } },
    });
    try ctx.setRootSplit(split);

    var dividers: std.ArrayList(glyphwire.DividerRect) = .empty;
    defer dividers.deinit(alloc);
    try ctx.layoutSplits(null, &dividers);

    // No `divider_cells` gap: the body takes all 40 rows bar the fixed
    // one-row status line, where a resizable split would have left it 38.
    try testz.expectEqual(ctx.layerPtr(body).?.viewportRows(), 39);
    try testz.expectEqual(ctx.layerPtr(status).?.viewportRows(), 1);
    // And nothing draggable was produced.
    try testz.expectEqual(dividers.items.len, 0);
}

pub fn moveDividerNoOpsOnNonResizableSplitTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 100, 40, 0);
    defer ctx.deinit();
    const body = try ctx.createLayer(100, 40, 0);
    const status = try ctx.createLayer(100, 1, 0);

    const split = try ctx.createSplit(.column);
    ctx.split_tree.node(split).?.resizable = false;
    try ctx.setSplitChildren(split, &.{
        .{ .target = .{ .layer = body }, .size = .{ .weight = 1 } },
        .{ .target = .{ .layer = status }, .size = .{ .fixed = 1 } },
    });
    try ctx.setRootSplit(split);
    try ctx.layoutSplits(null, null);

    // The drag is silently ignored -- the split has no bands to move.
    try ctx.moveDivider(split, 0, -10);
    try ctx.layoutSplits(null, null);
    try testz.expectEqual(ctx.layerPtr(body).?.viewportRows(), 39);
    try testz.expectEqual(ctx.layerPtr(status).?.viewportRows(), 1);
}

// ── Layer ownership & lifecycle culling (see `core.ConnId`) ──────────────

pub fn addLayerOwnerThenHasOwnerTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 20, 5, 0);
    defer ctx.deinit();

    const h = try ctx.createLayer(null, null, 0);
    // A freshly created layer has no connection owner yet.
    try testz.expectTrue(!ctx.layerHasOwner(h, 1));

    try ctx.addLayerOwner(h, 1);
    try testz.expectTrue(ctx.layerHasOwner(h, 1));
    try testz.expectTrue(!ctx.layerHasOwner(h, 2));

    // The root handle is never connection-owned.
    try testz.expectTrue(!ctx.layerHasOwner(glyphwire.root_layer_handle, 1));
    // Neither is an unknown handle.
    try testz.expectTrue(!ctx.layerHasOwner(@enumFromInt(999), 1));
}

pub fn addLayerOwnerUnknownHandleErrorsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 20, 5, 0);
    defer ctx.deinit();

    try testz.expectError(ctx.addLayerOwner(@enumFromInt(999), 1), error.UnknownLayer);
    // The root layer has no lifecycle and can't be owned.
    try testz.expectError(ctx.addLayerOwner(glyphwire.root_layer_handle, 1), error.UnknownLayer);
}

pub fn removeConnectionOwnershipCullsSoleOwnedLayerTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 20, 5, 0);
    defer ctx.deinit();

    const h = try ctx.createLayer(null, null, 0);
    try ctx.addLayerOwner(h, 7);

    var culled: std.ArrayList(glyphwire.LayerHandle) = .empty;
    defer culled.deinit(alloc);

    // A different connection closing leaves the layer alone.
    try ctx.removeConnectionOwnership(8, &culled);
    try testz.expectEqual(culled.items.len, 0);
    try testz.expectTrue(ctx.layerPtr(h) != null);

    // The owning connection closing culls it.
    try ctx.removeConnectionOwnership(7, &culled);
    try testz.expectEqual(culled.items.len, 1);
    try testz.expectEqual(culled.items[0], h);
    try testz.expectTrue(ctx.layerPtr(h) == null);
}

pub fn removeConnectionOwnershipKeepsLayerWithRemainingOwnerTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 20, 5, 0);
    defer ctx.deinit();

    const h = try ctx.createLayer(null, null, 0);
    try ctx.addLayerOwner(h, 1);
    try ctx.addLayerOwner(h, 2);

    var culled: std.ArrayList(glyphwire.LayerHandle) = .empty;
    defer culled.deinit(alloc);

    try ctx.removeConnectionOwnership(1, &culled);
    try testz.expectEqual(culled.items.len, 0);
    try testz.expectTrue(ctx.layerPtr(h) != null);

    try ctx.removeConnectionOwnership(2, &culled);
    try testz.expectEqual(culled.items.len, 1);
    try testz.expectTrue(ctx.layerPtr(h) == null);
}

pub fn removeConnectionOwnershipLeavesInProcessLayersAloneTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 20, 5, 0);
    defer ctx.deinit();

    // Created in-process: no `addLayerOwner`, so never connection-owned.
    const h = try ctx.createLayer(null, null, 0);

    var culled: std.ArrayList(glyphwire.LayerHandle) = .empty;
    defer culled.deinit(alloc);

    try ctx.removeConnectionOwnership(1, &culled);
    try ctx.removeConnectionOwnership(2, &culled);
    try testz.expectEqual(culled.items.len, 0);
    try testz.expectTrue(ctx.layerPtr(h) != null);
}

// ── Session: multi-context registry + visibility stack (see core.Session) ──

pub fn sessionStartsWithOnlyTheRootContextVisibleTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    try testz.expectEqual(session.focusedContextHandle(), glyphwire.root_context_handle);
    try testz.expectEqual(session.focusedContext(), &root);
    try testz.expectEqual(session.rootContext(), &root);
}

pub fn sessionCreateContextShowsItAndDefaultsToRootSizeTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    const before_gen = session.visible_gen.load(.monotonic);
    const h = try session.createContext(glyphwire.root_pane_handle, null, null, 0);
    try testz.expectTrue(h != glyphwire.root_context_handle);
    try testz.expectEqual(session.focusedContextHandle(), h);
    try testz.expectTrue(session.visible_gen.load(.monotonic) != before_gen);

    const ctx = session.contextPtr(h).?;
    try testz.expectEqual(ctx.root.width, @as(usize, 40));
    try testz.expectEqual(ctx.root.height, @as(usize, 10));
    try testz.expectEqual(ctx.asset_fallback, &root);
}

pub fn sessionCreatedContextInheritsRootIconCatalogViaFallbackTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 20, 5, 0);
    defer root.deinit();
    try root.images.put(@enumFromInt(7), .{ .bytes = try alloc.dupe(u8, "x"), .format = .png, .width = 1, .height = 1 });
    try root.registerIcon("folder", @enumFromInt(7));

    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();
    const h = try session.createContext(glyphwire.root_pane_handle, null, null, 0);
    const ctx = session.contextPtr(h).?;

    try testz.expectEqual(ctx.iconHandle("folder").?, @as(glyphwire.ImageHandle, @enumFromInt(7)));
    try testz.expectEqual(ctx.imageEntry(@enumFromInt(7)).?.width, @as(u32, 1));
    try testz.expectTrue(ctx.iconHandle("missing") == null);
}

pub fn sessionActivateMovesAnExistingContextToTheTopTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 20, 5, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    const a = try session.createContext(glyphwire.root_pane_handle, null, null, 0);
    const b = try session.createContext(glyphwire.root_pane_handle, null, null, 0);
    try testz.expectEqual(session.focusedContextHandle(), b);

    try session.activateContext(a);
    try testz.expectEqual(session.focusedContextHandle(), a);
    try testz.expectTrue(session.contextPtr(b) != null);

    try session.activateContext(a); // already visible: no-op, not an error
    try testz.expectEqual(session.focusedContextHandle(), a);

    try testz.expectError(session.activateContext(@enumFromInt(999)), glyphwire.ContextError.UnknownContext);
}

fn expectStack(got: []const glyphwire.ContextHandle, want: []const glyphwire.ContextHandle) !void {
    try testz.expectEqual(got.len, want.len);
    for (got, want) |g, w| try testz.expectEqual(g, w);
}

pub fn sessionPaneStackRunsBaseToTopAndFollowsActivateTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 20, 5, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    const a = try session.createContext(glyphwire.root_pane_handle, null, null, 0);
    const b = try session.createContext(glyphwire.root_pane_handle, null, null, 0);
    try expectStack(session.paneStack(glyphwire.root_pane_handle).?, &.{ glyphwire.root_context_handle, a, b });

    try session.activateContext(glyphwire.root_context_handle);
    try expectStack(session.paneStack(glyphwire.root_pane_handle).?, &.{ a, b, glyphwire.root_context_handle });

    try testz.expectTrue(session.paneStack(@enumFromInt(999)) == null);
}

pub fn contextSetTitleReplacesAndCutsOnACodepointBoundaryTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var ctx = try glyphwire.Context.init(alloc, 20, 5, 0);
    defer ctx.deinit();

    try ctx.setTitle("zoe main.zig");
    try testz.expectEqualStr(ctx.title.items, "zoe main.zig");
    try ctx.setTitle("gw-read");
    try testz.expectEqualStr(ctx.title.items, "gw-read");

    // `max_title_len - 1` ASCII bytes then a 3-byte kana: the cap lands
    // inside the kana, which is dropped whole rather than split.
    var long: [glyphwire.Context.max_title_len + 2]u8 = undefined;
    @memset(long[0 .. glyphwire.Context.max_title_len - 1], 'a');
    @memcpy(long[glyphwire.Context.max_title_len - 1 ..], "あ");
    try ctx.setTitle(&long);
    try testz.expectEqual(ctx.title.items.len, glyphwire.Context.max_title_len - 1);
    try testz.expectTrue(std.unicode.utf8ValidateSlice(ctx.title.items));
}

pub fn sessionDestroyVisibleContextFallsBackToWhatWasUnderItTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 20, 5, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    const a = try session.createContext(glyphwire.root_pane_handle, null, null, 0);
    const b = try session.createContext(glyphwire.root_pane_handle, null, null, 0);
    try testz.expectEqual(session.focusedContextHandle(), b);

    try session.destroyContext(b);
    try testz.expectEqual(session.focusedContextHandle(), a);
    try testz.expectTrue(session.contextPtr(b) == null);

    try session.destroyContext(a);
    try testz.expectEqual(session.focusedContextHandle(), glyphwire.root_context_handle);
}

pub fn sessionDestroyRootContextIsRefusedTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 20, 5, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    try testz.expectError(session.destroyContext(glyphwire.root_context_handle), glyphwire.ContextError.RootContextImmutable);
    try testz.expectError(session.destroyContext(@enumFromInt(999)), glyphwire.ContextError.UnknownContext);
}

pub fn sessionReapConnectionCullsContextsThatConnectionSolelyOwnedTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 20, 5, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    const a = try session.createContext(glyphwire.root_pane_handle, null, null, 0);
    try session.addContextOwner(a, 1);
    const b = try session.createContext(glyphwire.root_pane_handle, null, null, 0);
    try session.addContextOwner(b, 1);
    try session.addContextOwner(b, 2);

    var culled: std.ArrayList(glyphwire.ContextHandle) = .empty;
    defer culled.deinit(alloc);
    var culled_panes: std.ArrayList(glyphwire.PaneHandle) = .empty;
    defer culled_panes.deinit(alloc);

    try session.reapConnection(1, &culled, &culled_panes);
    try testz.expectEqual(culled.items.len, 1);
    try testz.expectEqual(culled.items[0], a);
    try testz.expectTrue(session.contextPtr(a) == null);
    try testz.expectTrue(session.contextPtr(b) != null);
    try testz.expectEqual(session.focusedContextHandle(), b);

    culled.clearRetainingCapacity();
    try session.reapConnection(2, &culled, &culled_panes);
    try testz.expectEqual(culled.items.len, 1);
    try testz.expectTrue(session.contextPtr(b) == null);
    try testz.expectEqual(session.focusedContextHandle(), glyphwire.root_context_handle);
}

pub fn sessionReapConnectionLeavesTheRootContextAloneTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 20, 5, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    var culled: std.ArrayList(glyphwire.ContextHandle) = .empty;
    defer culled.deinit(alloc);
    var culled_panes: std.ArrayList(glyphwire.PaneHandle) = .empty;
    defer culled_panes.deinit(alloc);
    try session.reapConnection(1, &culled, &culled_panes);
    try session.reapConnection(2, &culled, &culled_panes);
    try testz.expectEqual(culled.items.len, 0);
    try testz.expectEqual(session.focusedContextHandle(), glyphwire.root_context_handle);
}

pub fn sessionResizeWindowCatchesUpEveryContextTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    const bg = try session.createContext(glyphwire.root_pane_handle, null, null, 0);
    _ = try session.createContext(glyphwire.root_pane_handle, null, null, 0); // the visible one

    try session.resizeWindow(30, 8);
    try testz.expectEqual(root.root.width, @as(usize, 30));
    try testz.expectEqual(root.root.height, @as(usize, 8));
    try testz.expectEqual(session.contextPtr(bg).?.root.width, @as(usize, 30));
    try testz.expectEqual(session.contextPtr(bg).?.root.height, @as(usize, 8));
}

// ─── Panes ──────────────────────────────────────────────────────────────

pub fn sessionStartsWithOneMappedRootPaneFillingTheWindowTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    try session.layoutPanes(null, null);

    const pane = session.rootPane();
    try testz.expectTrue(pane.mapped);
    try testz.expectEqual(pane.rect.cols, @as(usize, 40));
    try testz.expectEqual(pane.rect.rows, @as(usize, 10));
    try testz.expectEqual(pane.top(), glyphwire.root_context_handle);
    // A single-pane session puts its context at the window origin, which is
    // why every pre-panes client is unaffected by panes existing.
    try testz.expectEqual(root.origin_row, @as(usize, 0));
    try testz.expectEqual(root.origin_col, @as(usize, 0));
    try testz.expectEqual(session.focusedPaneHandle(), glyphwire.root_pane_handle);
}

pub fn sessionCreatePaneGetsItsOwnContextAndStaysUnmappedTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    const made = try session.createPane(3, 100);
    try testz.expectTrue(made.pane != glyphwire.root_pane_handle);
    try testz.expectTrue(made.context != glyphwire.root_context_handle);

    const pane = session.panePtr(made.pane).?;
    try testz.expectEqual(pane.base, made.context);
    try testz.expectEqual(pane.top(), made.context);
    try testz.expectEqual(pane.owner, @as(glyphwire.ConnId, 3));
    // Created but not placed: the manager puts it in the tree separately.
    try testz.expectTrue(!pane.mapped);

    const ctx = session.contextPtr(made.context).?;
    try testz.expectEqual(ctx.pane, made.pane);
    try testz.expectEqual(ctx.asset_fallback, &root);
    // A pane holds one program's whole surface, so no window scrollbar.
    try testz.expectTrue(!ctx.window_scrollbar);
}

/// The pane mirror of `replaceSplitChildKeepsTheSlotsSizeTest`: what
/// gmux sends when one pane of a dragged pair is split.
pub fn replacePaneSplitChildKeepsTheSlotsSizeTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 41, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    const a = try session.createPane(1, 0);
    const b = try session.createPane(1, 0);
    const split = try session.createPaneSplit(.row, true);
    try session.setPaneSplitChildren(split, &.{
        .{ .target = .{ .pane = glyphwire.root_pane_handle }, .size = .{ .weight = 1 } },
        .{ .target = .{ .pane = a.pane }, .size = .{ .weight = 1 } },
    });
    try session.setRootPaneSplit(glyphwire.root_tree_handle, split);
    try session.layoutPanes(null, null);
    try session.movePaneDivider(split, 0, 10);

    try session.replacePaneSplitChild(split, 1, .{ .pane = b.pane }, null);
    try session.layoutPanes(null, null);
    try testz.expectEqual(session.panePtr(glyphwire.root_pane_handle).?.rect.cols, @as(usize, 30));
    try testz.expectEqual(session.panePtr(b.pane).?.rect.cols, @as(usize, 10));

    var extents: [2]usize = undefined;
    session.paneSplitExtents(session.pane_tree.node(split).?, &extents);
    try testz.expectEqual(extents[0], 30);
    try testz.expectEqual(extents[1], 10);

    try testz.expectError(session.replacePaneSplitChild(split, 2, .{ .pane = b.pane }, null), error.PaneSplitChildOutOfRange);
}

/// `layoutPanes` lists every mapped pane every time, not what moved. As
/// a diff, a relayout that reported to nobody (the host's divider-band
/// rebuild on the render thread, a window resize) consumed the change
/// `applyPaneLayout` owed the window manager, and gmux kept a new pane at
/// its zero placeholder rect and lost up/down focus.
pub fn layoutPanesListsEveryMappedPaneEveryTimeTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    const a = try session.createPane(1, 0);
    // Created but never placed: unmapped, so never listed.
    const hidden = try session.createPane(1, 0);
    const split = try session.createPaneSplit(.row, true);
    try session.setPaneSplitChildren(split, &.{
        .{ .target = .{ .pane = glyphwire.root_pane_handle }, .size = .{ .weight = 1 } },
        .{ .target = .{ .pane = a.pane }, .size = .{ .weight = 1 } },
    });
    try session.setRootPaneSplit(glyphwire.root_tree_handle, split);

    var placed: std.ArrayList(glyphwire.PaneBounds) = .empty;
    defer placed.deinit(alloc);

    // The tree edit, laid out first by a caller that reports nothing.
    try session.layoutPanes(null, null);
    try session.layoutPanes(&placed, null);
    try expectPlacedMatchesSession(&session, placed.items, a.pane, hidden.pane);

    // Nothing moved: still the whole layout.
    placed.clearRetainingCapacity();
    try session.layoutPanes(&placed, null);
    try expectPlacedMatchesSession(&session, placed.items, a.pane, hidden.pane);

    // A window resize lays out without collecting; the next pass still
    // carries the new rects.
    try session.resizeWindow(60, 10);
    placed.clearRetainingCapacity();
    try session.layoutPanes(&placed, null);
    try expectPlacedMatchesSession(&session, placed.items, a.pane, hidden.pane);
    const last = session.panePtr(a.pane).?.rect;
    try testz.expectEqual(last.col + last.cols, @as(usize, 60));
}

/// `placed` holds exactly the root pane and `a`, each at the rect the
/// session now has for it, and not `hidden`.
fn expectPlacedMatchesSession(
    session: *glyphwire.Session,
    placed: []const glyphwire.PaneBounds,
    a: glyphwire.PaneHandle,
    hidden: glyphwire.PaneHandle,
) !void {
    try testz.expectEqual(placed.len, 2);
    for (placed) |b| {
        try testz.expectTrue(b.pane == glyphwire.root_pane_handle or b.pane == a);
        try testz.expectTrue(b.pane != hidden);
        const rect = session.panePtr(b.pane).?.rect;
        try testz.expectEqual(b.row, rect.row);
        try testz.expectEqual(b.col, rect.col);
        try testz.expectEqual(b.cols, rect.cols);
        try testz.expectEqual(b.rows, rect.rows);
        try testz.expectTrue(b.cols > 0 and b.rows > 0);
    }
}

pub fn sessionLayoutPanesSplitsTheWindowAndSetsContextOriginsTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 41, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    const made = try session.createPane(1, 0);
    const split = try session.createPaneSplit(.row, true);
    try session.setPaneSplitChildren(split, &.{
        .{ .target = .{ .pane = glyphwire.root_pane_handle }, .size = .{ .weight = 1 } },
        .{ .target = .{ .pane = made.pane }, .size = .{ .weight = 1 } },
    });
    try session.setRootPaneSplit(glyphwire.root_tree_handle, split);

    var dividers: std.ArrayList(glyphwire.PaneDividerRect) = .empty;
    defer dividers.deinit(alloc);
    try session.layoutPanes(null, &dividers);

    // 41 cols, one divider cell between them: 20 | divider | 20.
    const left = session.panePtr(glyphwire.root_pane_handle).?;
    const right = session.panePtr(made.pane).?;
    try testz.expectEqual(left.rect.col, @as(usize, 0));
    try testz.expectEqual(left.rect.cols, @as(usize, 20));
    try testz.expectEqual(right.rect.col, @as(usize, 21));
    try testz.expectEqual(right.rect.cols, @as(usize, 20));
    try testz.expectEqual(dividers.items.len, @as(usize, 1));
    try testz.expectEqual(dividers.items[0].rect.col, @as(usize, 20));

    // Each pane's context is resized to its rect and told where it sits.
    try testz.expectEqual(root.root.width, @as(usize, 20));
    try testz.expectEqual(root.origin_col, @as(usize, 0));
    const rctx = session.contextPtr(made.context).?;
    try testz.expectEqual(rctx.root.width, @as(usize, 20));
    try testz.expectEqual(rctx.origin_col, @as(usize, 21));
}

pub fn sessionCreateContextCoversItsOwnPaneNotTheWindowTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    const made = try session.createPane(1, 0);
    // A full-screen program inside that pane opens its own context. Under
    // the old model this replaced the whole window; now it covers the pane.
    const alt = try session.createContext(made.pane, null, null, 0);

    try testz.expectEqual(session.panePtr(made.pane).?.top(), alt);
    // The other pane is untouched, and focus hasn't moved.
    try testz.expectEqual(session.rootPane().top(), glyphwire.root_context_handle);
    try testz.expectEqual(session.focusedPaneHandle(), glyphwire.root_pane_handle);
    try testz.expectEqual(session.focusedContextHandle(), glyphwire.root_context_handle);

    // Dismissing it pops back to the pane's base -- alt-screen restore at
    // pane scope.
    try session.destroyContext(alt);
    try testz.expectEqual(session.panePtr(made.pane).?.top(), made.context);
}

pub fn sessionDestroyPaneTakesEveryContextInItTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    const made = try session.createPane(1, 0);
    const alt = try session.createContext(made.pane, null, null, 0);
    try testz.expectTrue(session.contextPtr(alt) != null);

    try session.destroyPane(made.pane);
    try testz.expectTrue(session.panePtr(made.pane) == null);
    try testz.expectTrue(session.contextPtr(made.context) == null);
    try testz.expectTrue(session.contextPtr(alt) == null);
    // The root pane and its context are untouched.
    try testz.expectTrue(session.contextPtr(glyphwire.root_context_handle) != null);
}

/// `moveContext` takes a context off one pane's stack and puts it on top
/// of another's: the one under it takes the old pane back, the context
/// remembers where it came from, and destroying its old pane leaves it
/// alone. A pane's base never moves.
pub fn sessionMoveContextBetweenPanesTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    const a = try session.createPane(1, 0);
    const b = try session.createPane(1, 0);
    const prog = try session.createContext(a.pane, null, null, 0);
    try testz.expectEqual(session.panePtr(a.pane).?.top(), prog);

    try session.moveContext(prog, b.pane);
    try testz.expectEqual(session.panePtr(a.pane).?.top(), a.context);
    try testz.expectEqual(session.panePtr(b.pane).?.top(), prog);
    try testz.expectEqual(session.contextPtr(prog).?.pane, b.pane);

    var buf: [4]glyphwire.ContextHandle = undefined;
    const moved = session.movedOutOf(a.pane, &buf);
    try testz.expectEqual(moved.len, 1);
    try testz.expectEqual(moved[0], prog);

    try testz.expectError(session.moveContext(a.context, b.pane), error.BaseContextImmovable);
    try testz.expectError(session.moveContext(prog, @enumFromInt(99)), error.UnknownPane);

    try session.destroyPane(a.pane);
    try testz.expectTrue(session.contextPtr(prog) != null);
}

/// `joinPane` moves everything above the source's base, keeping order,
/// so what was on screen there is on screen in the target.
pub fn sessionJoinPaneKeepsStackOrderTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    const a = try session.createPane(1, 0);
    const b = try session.createPane(1, 0);
    const first = try session.createContext(a.pane, null, null, 0);
    const second = try session.createContext(a.pane, null, null, 0);

    var buf: [8]glyphwire.ContextHandle = undefined;
    const moved = try session.joinPane(a.pane, b.pane, false, &buf);
    try testz.expectEqual(moved.len, 2);
    const stack = session.paneStack(b.pane).?;
    try testz.expectEqual(stack.len, 3);
    try testz.expectEqual(stack[1], first);
    try testz.expectEqual(stack[2], second);
    try testz.expectEqual(session.paneStack(a.pane).?.len, 1);
    // Joining into itself moves nothing.
    try testz.expectEqual((try session.joinPane(b.pane, b.pane, false, &buf)).len, 0);
}

/// With `top_only`, only the context on screen moves: the programs under
/// it stay, and with the base on screen nothing moves, whatever is
/// behind it.
pub fn sessionJoinPaneTopOnlyTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    const a = try session.createPane(1, 0);
    const b = try session.createPane(1, 0);
    const editor = try session.createContext(a.pane, null, null, 0);
    const viewer = try session.createContext(a.pane, null, null, 0);

    var buf: [8]glyphwire.ContextHandle = undefined;
    const moved = try session.joinPane(a.pane, b.pane, true, &buf);
    try testz.expectEqual(moved.len, 1);
    try testz.expectEqual(moved[0], viewer);
    try testz.expectEqual(session.panePtr(b.pane).?.top(), viewer);
    try testz.expectEqual(session.panePtr(a.pane).?.top(), editor);

    try session.activateContext(a.context);
    try testz.expectEqual((try session.joinPane(a.pane, b.pane, true, &buf)).len, 0);
    try testz.expectEqual(session.paneStack(a.pane).?.len, 2);
}

pub fn sessionRootPaneAndBaseContextsCannotBeDestroyedTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    try testz.expectError(session.destroyPane(glyphwire.root_pane_handle), error.RootPaneImmutable);
    try testz.expectError(session.destroyContext(glyphwire.root_context_handle), error.RootContextImmutable);

    // A created pane's base context is equally protected: it lives and dies
    // with its pane, not on its own.
    const made = try session.createPane(1, 0);
    try testz.expectTrue(session.isBaseContext(made.context));
    try testz.expectError(session.destroyContext(made.context), error.RootContextImmutable);
}

pub fn sessionFocusPaneRefusesAnUnmappedPaneTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    const made = try session.createPane(1, 0);
    // Not placed in the tree yet: focusing it would send every keystroke
    // somewhere invisible.
    try testz.expectError(session.focusPane(made.pane), error.UnknownPane);
    try testz.expectEqual(session.focusedPaneHandle(), glyphwire.root_pane_handle);
}

pub fn sessionOnlyOneConnectionHoldsTheWindowManagerRoleTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    try testz.expectTrue(session.claimManager(1, 0) != null);
    try testz.expectTrue(session.claimManager(1, 0) != null); // idempotent for the holder
    try testz.expectTrue(session.claimManager(2, 0) == null);
    try testz.expectTrue(session.isManager(1));
    try testz.expectTrue(!session.isManager(2));

    // Releasing from a non-holder does nothing.
    session.releaseManager(2);
    try testz.expectTrue(session.isManager(1));
    session.releaseManager(1);
    try testz.expectTrue(session.claimManager(2, 0) != null);
}

pub fn movePaneDividerRebalancesWeightsWithoutChangingSizingModeTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 41, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    const made = try session.createPane(1, 0);
    const split = try session.createPaneSplit(.row, true);
    try session.setPaneSplitChildren(split, &.{
        .{ .target = .{ .pane = glyphwire.root_pane_handle }, .size = .{ .weight = 1 } },
        .{ .target = .{ .pane = made.pane }, .size = .{ .weight = 1 } },
    });
    try session.setRootPaneSplit(glyphwire.root_tree_handle, split);
    try session.layoutPanes(null, null);

    try session.movePaneDivider(split, 0, 5);
    try session.layoutPanes(null, null);

    const left = session.panePtr(glyphwire.root_pane_handle).?;
    const right = session.panePtr(made.pane).?;
    try testz.expectEqual(left.rect.cols, @as(usize, 25));
    try testz.expectEqual(right.rect.cols, @as(usize, 15));
    // Still weighted, not silently converted to fixed.
    const children = session.pane_tree.node(split).?.children.items;
    try testz.expectTrue(children[0].size == .weight);
    try testz.expectTrue(children[1].size == .weight);
}

pub fn resizeWindowReflowsEveryPaneTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 41, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    const made = try session.createPane(1, 0);
    const split = try session.createPaneSplit(.row, true);
    try session.setPaneSplitChildren(split, &.{
        .{ .target = .{ .pane = glyphwire.root_pane_handle }, .size = .{ .weight = 1 } },
        .{ .target = .{ .pane = made.pane }, .size = .{ .weight = 1 } },
    });
    try session.setRootPaneSplit(glyphwire.root_tree_handle, split);
    try session.layoutPanes(null, null);

    try session.resizeWindow(81, 20);
    try testz.expectEqual(session.panePtr(glyphwire.root_pane_handle).?.rect.cols, @as(usize, 40));
    try testz.expectEqual(session.panePtr(made.pane).?.rect.cols, @as(usize, 40));
    // And each pane's context followed, size and origin both.
    try testz.expectEqual(root.root.width, @as(usize, 40));
    try testz.expectEqual(root.root.height, @as(usize, 20));
    const rctx = session.contextPtr(made.context).?;
    try testz.expectEqual(rctx.root.width, @as(usize, 40));
    try testz.expectEqual(rctx.origin_col, @as(usize, 41));
}

pub fn paneAtResolvesAWindowCellToItsPaneTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 41, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    const made = try session.createPane(1, 0);
    const split = try session.createPaneSplit(.row, true);
    try session.setPaneSplitChildren(split, &.{
        .{ .target = .{ .pane = glyphwire.root_pane_handle }, .size = .{ .weight = 1 } },
        .{ .target = .{ .pane = made.pane }, .size = .{ .weight = 1 } },
    });
    try session.setRootPaneSplit(glyphwire.root_tree_handle, split);
    try session.layoutPanes(null, null);

    try testz.expectEqual(session.paneAt(0, 0).?, glyphwire.root_pane_handle);
    try testz.expectEqual(session.paneAt(5, 19).?, glyphwire.root_pane_handle);
    try testz.expectEqual(session.paneAt(5, 21).?, made.pane);
    // Column 20 is the divider band: not inside any pane.
    try testz.expectTrue(session.paneAt(5, 20) == null);
}

// ─── The pane forest ────────────────────────────────────────────────────

/// A root tree split between the root pane and `a`, as a manager leaves
/// it before tearing `a` off into a tree of its own. Returns the split.
fn splitRootWith(session: *glyphwire.Session, a: glyphwire.PaneHandle) !glyphwire.SplitHandle {
    const split = try session.createPaneSplit(.row, true);
    try session.setPaneSplitChildren(split, &.{
        .{ .target = .{ .pane = glyphwire.root_pane_handle }, .size = .{ .weight = 1 } },
        .{ .target = .{ .pane = a }, .size = .{ .weight = 1 } },
    });
    try session.setRootPaneSplit(glyphwire.root_tree_handle, split);
    try session.layoutPanes(null, null);
    return split;
}

/// Moving a pane into a new tree is two child edits: the root tree's
/// split loses it, a fresh split holding it becomes the new tree's root.
/// The pane keeps the size it had (so a torn-off window opens at the
/// pane's shape), its rect restarts at the new tree's origin, and its
/// context follows.
pub fn createTreeTakesAPaneIntoItsOwnRectSpaceTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 41, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    const a = try session.createPane(1, 0);
    const split = try splitRootWith(&session, a.pane);
    try testz.expectEqual(session.panePtr(a.pane).?.rect.col, @as(usize, 21));

    try session.setPaneSplitChildren(split, &.{
        .{ .target = .{ .pane = glyphwire.root_pane_handle }, .size = .{ .weight = 1 } },
    });
    const wrapper = try session.createPaneSplit(.row, true);
    try session.setPaneSplitChildren(wrapper, &.{.{ .target = .{ .pane = a.pane }, .size = .{ .weight = 1 } }});
    const tree = try session.createTree(wrapper);
    try testz.expectTrue(tree != glyphwire.root_tree_handle);
    try testz.expectEqual(session.trees.get(tree).?.cols, @as(usize, 20));
    try testz.expectEqual(session.trees.get(tree).?.rows, @as(usize, 10));

    var placed: std.ArrayList(glyphwire.PaneBounds) = .empty;
    defer placed.deinit(alloc);
    try session.layoutPanes(&placed, null);

    const pane = session.panePtr(a.pane).?;
    try testz.expectTrue(pane.mapped);
    try testz.expectEqual(pane.tree, tree);
    try testz.expectEqual(pane.rect.col, @as(usize, 0));
    try testz.expectEqual(pane.rect.cols, @as(usize, 20));
    try testz.expectEqual(session.paneContext(a.pane).?.origin_col, @as(usize, 0));
    // The root pane now fills the main window on its own.
    try testz.expectEqual(session.rootPane().rect.cols, @as(usize, 41));

    var saw_tree = false;
    for (placed.items) |b| {
        if (b.pane != a.pane) continue;
        try testz.expectEqual(b.tree, tree);
        saw_tree = true;
    }
    try testz.expectTrue(saw_tree);
}

/// Two trees' rects overlap, since each starts at 0, 0: a cell only
/// means something together with its tree.
pub fn paneAtInResolvesWithinOneTreeTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    const a = try session.createPane(1, 0);
    const wrapper = try session.createPaneSplit(.row, true);
    try session.setPaneSplitChildren(wrapper, &.{.{ .target = .{ .pane = a.pane }, .size = .{ .weight = 1 } }});
    const tree = try session.createTree(wrapper);
    try session.layoutPanes(null, null);

    try testz.expectEqual(session.paneAt(0, 0).?, glyphwire.root_pane_handle);
    try testz.expectEqual(session.paneAtIn(tree, 0, 0).?, a.pane);
}

/// A tree that still reaches a live pane can't be destroyed; once its
/// root is gone (the pane moved out), it can. The root tree never can.
pub fn destroyTreeOnlyWhenEmptyTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    const a = try session.createPane(1, 0);
    const wrapper = try session.createPaneSplit(.row, true);
    try session.setPaneSplitChildren(wrapper, &.{.{ .target = .{ .pane = a.pane }, .size = .{ .weight = 1 } }});
    const tree = try session.createTree(wrapper);
    const gen = session.trees_gen.load(.monotonic);

    try testz.expectError(session.destroyTree(tree), error.TreeNotEmpty);
    try testz.expectError(session.destroyTree(glyphwire.root_tree_handle), error.RootTreeImmutable);
    // The same split can't root two trees.
    try testz.expectError(session.createTree(wrapper), error.SplitInOtherTree);

    try session.destroyPaneSplit(wrapper);
    try testz.expectTrue(session.trees.get(tree).?.root == null);
    try session.destroyTree(tree);
    try testz.expectTrue(!session.trees.contains(tree));
    try testz.expectTrue(session.trees_gen.load(.monotonic) != gen);
    try testz.expectError(session.destroyTree(tree), error.UnknownTree);
}

/// Each tree resizes on its own; the root tree's size is what
/// `resizeWindow` still means.
pub fn resizeTreeResizesOnlyThatTreeTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    const a = try session.createPane(1, 0);
    const wrapper = try session.createPaneSplit(.row, true);
    try session.setPaneSplitChildren(wrapper, &.{.{ .target = .{ .pane = a.pane }, .size = .{ .weight = 1 } }});
    const tree = try session.createTree(wrapper);
    try session.resizeTree(tree, 70, 30);

    try testz.expectEqual(session.paneContext(a.pane).?.root.width, @as(usize, 70));
    try testz.expectEqual(session.paneContext(a.pane).?.root.height, @as(usize, 30));
    try testz.expectEqual(session.mainTree().cols, @as(usize, 40));
    try testz.expectEqual(session.rootPane().rect.cols, @as(usize, 40));
}

/// The overlay goes over the tree holding the focused pane, so a
/// manager's palette comes up in the window the user is in.
pub fn overlayPaneDefaultsToTheFocusedTreeTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    const a = try session.createPane(1, 0);
    const overlay = try session.createPane(1, 0);
    const wrapper = try session.createPaneSplit(.row, true);
    try session.setPaneSplitChildren(wrapper, &.{.{ .target = .{ .pane = a.pane }, .size = .{ .weight = 1 } }});
    const tree = try session.createTree(wrapper);
    try session.resizeTree(tree, 30, 8);
    try session.focusPane(a.pane);
    try testz.expectEqual(session.focusedTree(), tree);

    try session.setOverlayPane(overlay.pane, null);
    try testz.expectEqual(session.overlay_tree, tree);
    try testz.expectEqual(session.panePtr(overlay.pane).?.rect.cols, @as(usize, 30));
    try testz.expectEqual(session.paneAtIn(tree, 0, 0).?, overlay.pane);
    try testz.expectEqual(session.paneAt(0, 0).?, glyphwire.root_pane_handle);
}

/// Focus lost to a pane leaving the layout stays in the same tree when
/// another pane there can take it: closing a pane in one window must not
/// send the keyboard to another.
pub fn rescuedFocusStaysInItsTreeTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    const a = try session.createPane(1, 0);
    const b = try session.createPane(1, 0);
    const split = try session.createPaneSplit(.row, true);
    try session.setPaneSplitChildren(split, &.{
        .{ .target = .{ .pane = a.pane }, .size = .{ .weight = 1 } },
        .{ .target = .{ .pane = b.pane }, .size = .{ .weight = 1 } },
    });
    _ = try session.createTree(split);
    try session.layoutPanes(null, null);
    try session.focusPane(b.pane);

    // `b` leaves the tree; `a` is still there to take focus.
    try session.setPaneSplitChildren(split, &.{.{ .target = .{ .pane = a.pane }, .size = .{ .weight = 1 } }});
    try session.layoutPanes(null, null);
    try testz.expectEqual(session.focusedPaneHandle(), a.pane);
}

/// The manager going takes its panes, and every tree but the root with
/// them: the host closes those windows.
pub fn reapingTheManagerDropsItsTreesTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    const a = try session.createPane(7, 0);
    const wrapper = try session.createPaneSplit(.row, true);
    try session.setPaneSplitChildren(wrapper, &.{.{ .target = .{ .pane = a.pane }, .size = .{ .weight = 1 } }});
    const tree = try session.createTree(wrapper);

    var culled_contexts: std.ArrayList(glyphwire.ContextHandle) = .empty;
    defer culled_contexts.deinit(alloc);
    var culled_panes: std.ArrayList(glyphwire.PaneHandle) = .empty;
    defer culled_panes.deinit(alloc);
    try session.reapConnection(7, &culled_contexts, &culled_panes);

    try testz.expectTrue(!session.trees.contains(tree));
    try testz.expectTrue(session.trees.contains(glyphwire.root_tree_handle));
    try testz.expectEqual(session.trees.count(), @as(usize, 1));
}

// ─── The window prefix ──────────────────────────────────────────────────

pub fn routeKeyWithoutAPrefixPassesEverythingThroughTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();

    try testz.expectEqual(session.routeKey(.b, true), .pass);
    try testz.expectEqual(session.routeText(), .pass);
}

pub fn routeKeySwallowsThePrefixAndSendsTheNextToTheManagerTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();
    session.window_prefix = .{ .key = .b, .ctrl = true, .alt = false, .shift = false };

    // Ctrl down first -- the session learns the modifier from the key
    // events themselves, so a test that skipped this would be testing a
    // keyboard nobody has (see `Session.mods`).
    try testz.expectEqual(session.routeKey(.left_control, true), .pass);
    // Ctrl-B is withheld from the program entirely.
    try testz.expectEqual(session.routeKey(.b, true), .swallow);
    // Its release goes with it, so the program never sees half a keystroke.
    try testz.expectEqual(session.routeKey(.b, false), .swallow);
    // The next keystroke is a window command. `q` arrives as text, which is
    // how most prefix commands come in.
    try testz.expectEqual(session.routeText(), .manager);
    // One-shot: the following text is ordinary input again.
    try testz.expectEqual(session.routeText(), .pass);
}

pub fn routeKeyRequiresTheExactModifiersTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();
    session.window_prefix = .{ .key = .b, .ctrl = true, .alt = false, .shift = false };

    // A bare `b` is just a letter.
    try testz.expectEqual(session.routeKey(.b, true), .pass);
    try testz.expectTrue(!session.prefix_armed);
    try testz.expectEqual(session.routeKey(.b, false), .pass);

    // And Ctrl-Alt-B isn't the chord either: the chord is exact.
    try testz.expectEqual(session.routeKey(.left_control, true), .pass);
    try testz.expectEqual(session.routeKey(.left_alt, true), .pass);
    try testz.expectEqual(session.routeKey(.b, true), .pass);
    try testz.expectTrue(!session.prefix_armed);
}

pub fn routeKeyDeliversANamedKeyCommandToTheManagerTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();
    session.window_prefix = .{ .key = .b, .ctrl = true, .alt = false, .shift = false };

    try testz.expectEqual(session.routeKey(.left_control, true), .pass);
    try testz.expectEqual(session.routeKey(.b, true), .swallow);
    // An arrow (a named key, not text) after the prefix: also a command,
    // and its release is swallowed rather than reaching the program.
    try testz.expectEqual(session.routeKey(.left, true), .manager);
    try testz.expectEqual(session.routeKey(.left, false), .swallow);
    try testz.expectEqual(session.routeKey(.left, true), .pass);
}

pub fn releaseManagerClearsThePrefixSoNoKeysVanishTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();
    _ = session.claimManager(1, 0);
    session.window_prefix = .{ .key = .b, .ctrl = true, .alt = false, .shift = false };
    try testz.expectEqual(session.routeKey(.left_control, true), .pass);
    try testz.expectEqual(session.routeKey(.b, true), .swallow);

    // The multiplexer dies mid-sequence. A prefix with nobody to deliver to
    // would swallow keystrokes into nothing.
    session.releaseManager(1);
    try testz.expectTrue(session.window_prefix == null);
    try testz.expectTrue(!session.prefix_armed);
    try testz.expectEqual(session.routeKey(.b, true), .pass);
    try testz.expectEqual(session.routeText(), .pass);
}

/// The real host's event stream for a shifted command, which is what the
/// earlier tests got wrong: glyphwire-host forwards the modifier as a key
/// event of its own *before* the key it modifies, and then reports the
/// keystroke twice -- once as a key, once as committed text. Both of those
/// used to consume the one-shot arm, so `Ctrl-B "` never reached gmux and
/// the `"` landed in the shell instead.
pub fn routeKeyKeepsThePrefixArmedAcrossAShiftedKeystrokeTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();
    session.window_prefix = .{ .key = .b, .ctrl = true, .alt = false, .shift = false };

    // Ctrl down, then Ctrl-B, then both up -- exactly what the host sends.
    try testz.expectEqual(session.routeKey(.left_control, true), .pass);
    try testz.expectEqual(session.routeKey(.b, true), .swallow);
    try testz.expectEqual(session.routeKey(.b, false), .swallow);
    try testz.expectEqual(session.routeKey(.left_control, false), .pass);
    try testz.expectTrue(session.prefix_armed);

    // Shift down for the `"`. A modifier is never the command.
    try testz.expectEqual(session.routeKey(.left_shift, true), .pass);
    try testz.expectTrue(session.prefix_armed);

    // The key event for the keystroke is withheld: the text is the command.
    try testz.expectEqual(session.routeKey(.apostrophe, true), .swallow);
    try testz.expectTrue(session.prefix_armed);
    try testz.expectEqual(session.routeText(), .manager);
    try testz.expectTrue(!session.prefix_armed);

    // The withheld press's release goes with it, and the modifier's
    // release is ordinary input.
    try testz.expectEqual(session.routeKey(.apostrophe, false), .swallow);
    try testz.expectEqual(session.routeKey(.left_shift, false), .pass);
}

/// The same for an unshifted letter command (`x`, `z`, `q`): the key event
/// is withheld and the text that follows it is the command.
pub fn routeKeyWithholdsAPrintableKeyAndLetsItsTextBeTheCommandTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();
    session.window_prefix = .{ .key = .b, .ctrl = true, .alt = false, .shift = false };

    try testz.expectEqual(session.routeKey(.left_control, true), .pass);
    try testz.expectEqual(session.routeKey(.b, true), .swallow);
    try testz.expectEqual(session.routeKey(.b, false), .swallow);
    try testz.expectEqual(session.routeKey(.left_control, false), .pass);

    try testz.expectEqual(session.routeKey(.x, true), .swallow);
    try testz.expectTrue(session.prefix_armed);
    try testz.expectEqual(session.routeText(), .manager);
    try testz.expectEqual(session.routeKey(.x, false), .swallow);

    // And once disarmed, the same key is ordinary input again.
    try testz.expectEqual(session.routeKey(.x, true), .pass);
    try testz.expectEqual(session.routeText(), .pass);
}

/// A printable key with Ctrl or Alt held has no text event coming after it,
/// so there the key event itself has to be the command.
pub fn routeKeySendsAPrintableKeyToTheManagerWhenCtrlIsHeldTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();
    session.window_prefix = .{ .key = .b, .ctrl = true, .alt = false, .shift = false };

    try testz.expectEqual(session.routeKey(.left_control, true), .pass);
    try testz.expectEqual(session.routeKey(.b, true), .swallow);
    try testz.expectEqual(session.routeKey(.b, false), .swallow);
    // Ctrl never released: Ctrl-B Ctrl-X.
    try testz.expectEqual(session.routeKey(.x, true), .manager);
    try testz.expectTrue(!session.prefix_armed);
}

/// A held key that was part of a prefix sequence must not leak typematic
/// repeats into the program -- its press was withheld, so its repeats are
/// too (`Server.reportKeyRepeat` asks this).
pub fn isSwallowedKeyTracksTheKeyWhoseReleaseIsStillOwedTest(io: std.Io, alloc: std.mem.Allocator) !void {
    _ = io;
    var root = try glyphwire.Context.init(alloc, 40, 10, 0);
    defer root.deinit();
    var session = try glyphwire.Session.init(alloc, &root);
    defer session.deinit();
    session.window_prefix = .{ .key = .b, .ctrl = true, .alt = false, .shift = false };

    try testz.expectTrue(!session.isSwallowedKey(.up));
    try testz.expectEqual(session.routeKey(.left_control, true), .pass);
    try testz.expectEqual(session.routeKey(.b, true), .swallow);
    try testz.expectEqual(session.routeKey(.b, false), .swallow);
    // A named key command: delivered, and still held.
    try testz.expectEqual(session.routeKey(.up, true), .manager);
    try testz.expectTrue(session.isSwallowedKey(.up));
    try testz.expectTrue(!session.isSwallowedKey(.down));
    // Released: the repeat guard lifts with it.
    try testz.expectEqual(session.routeKey(.up, false), .swallow);
    try testz.expectTrue(!session.isSwallowedKey(.up));
}
