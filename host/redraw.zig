// Copyright (c) 2026 Jeff DeWall
// SPDX-License-Identifier: MPL-2.0

//! The `Context`-derived half of glyphwire-host's "only draw when
//! something changed" check (a terminal is static most of the time, so
//! idle frames cost nothing; see `render.zig`'s static-batch cache, which
//! this sits on top of).
//!
//! `App.needsRedraw` compares a full fingerprint of everything the
//! renderer composites -- this module covers the shared grid model, the
//! part that is pure and worth unit-testing on its own; the host-local
//! rest (framebuffer size, cell size, caret, and `App.host_gen` for the
//! overlays) is folded in by `App.needsRedraw` directly.

const std = @import("std");
const glyphwire = @import("glyphwire");

/// A value fingerprint of the drawable state held in a `Context`. No
/// allocation, compared with `std.meta.eql`. Recomputed each frame under
/// `ctx_mutex`; a difference from the last drawn frame's value means a
/// repaint is due.
pub const ContextSig = struct {
    /// Wrapping sum of the root layer's and every `create_layer` layer's
    /// `render_gen`. `render_gen` is a superset of the wire `revision`
    /// counter -- `Layer.touchRender` bumps it for every change to what
    /// the renderer would draw: cell content, style, selection,
    /// highlights, the layer viewport, the per-layer scroll offset. Summed
    /// (not hashed in order) because the set of layers is handled
    /// separately by `topo` and addition doesn't care about iteration
    /// order.
    gen_sum: u64 = 0,

    /// Rolling hash of the compositing order and per-layer visibility:
    /// each entry of `layer_order` folded in with its `visible` flag, plus
    /// the live layer count. `raise_layer` / `lower_layer` deliberately
    /// don't touch `render_gen` (the host reads `layer_order` live), and a
    /// show/hide toggle only flips a bool -- this line is what catches
    /// both, plus create / destroy.
    topo: u64 = 0,

    /// Root scrollback view offset (`view_scroll`) in the low bits and,
    /// in bit 63, whether a full-screen program currently owns the screen
    /// (which pins the view to the live tail regardless of `view_scroll`).
    /// Bit 62 is the context's `window_scrollbar` flag -- a
    /// `set_window_scrollbar` toggle changes nothing else the renderer
    /// hashes, so it needs its own bit here to force the repaint.
    /// A wheel / scrollbar scroll moves `view_scroll` through
    /// `Layer.scrollView`, which does bump `render_gen` -- this is belt
    /// and braces, and makes the scroll state explicit in the fingerprint.
    root_view: u64 = 0,
};

/// FNV-1a step -- small, order-sensitive, good enough for a
/// change-detection fingerprint (not security).
fn mix(acc: u64, v: u64) u64 {
    return (acc ^ v) *% 0x100000001b3;
}

/// Builds the `ContextSig` for `ctx`. The caller must hold the server's
/// `ctx_mutex` (same lock `render` takes) for the duration.
pub fn contextSig(ctx: *const glyphwire.Context) ContextSig {
    var sig: ContextSig = .{};

    sig.gen_sum = ctx.root.renderGeneration();
    var it = ctx.layers.valueIterator();
    while (it.next()) |layer| {
        sig.gen_sum +%= layer.renderGeneration();
    }

    var topo: u64 = mix(0xcbf29ce484222325, ctx.layers.count());
    for (ctx.layer_order.items) |handle| {
        topo = mix(topo, @intFromEnum(handle));
        const visible: u64 = if (ctx.layers.getPtr(handle)) |l| @intFromBool(l.visible) else 0;
        topo = mix(topo, visible);
    }
    // Which layer the caret tracks (`set_caret_layer`): the tracked
    // layer's cursor moves already show up in `gen_sum`, but the handle
    // switching between panes on a focus change does not.
    topo = mix(topo, if (ctx.caret_layer) |l| @as(u64, @intFromEnum(l)) + 1 else 0);
    // The caret's shape changes what is drawn without touching a cell.
    topo = mix(topo, if (ctx.caret_shape) |shape| @as(u64, @intFromEnum(shape)) + 1 else 0);
    // So does `set_divider_style`: it restyles the split bands only.
    topo = mix(topo, ctx.divider_style_gen);
    // And a theme change, the window's or the context's own: every
    // colour moves, but no layer's `render_gen` does.
    topo = mix(topo, ctx.theme_gen);
    sig.topo = topo;

    sig.root_view = ctx.root.view_scroll;
    if (rootScreenOwned(&ctx.root)) sig.root_view |= @as(u64, 1) << 63;
    if (ctx.window_scrollbar) sig.root_view |= @as(u64, 1) << 62;
    if (ctx.caret_visible) sig.root_view |= @as(u64, 1) << 61;

    return sig;
}

/// One `ContextSig` folded to a single word, for `panesSig`.
pub fn hashContextSig(sig: ContextSig) u64 {
    return mix(mix(mix(0xcbf29ce484222325, sig.gen_sum), sig.topo), sig.root_view);
}

/// A fingerprint of every pane's on-screen context, plus the pane layout.
/// `contextSig` of the focused context alone misses everything happening
/// in the others: a wheel scroll in an unfocused pane, htop redrawing next
/// to the editor you're typing in. The program got the event and redrew,
/// but the window didn't repaint until something changed in the focused
/// pane. Summed rather than mixed in order because the pane table's
/// iteration order isn't stable. The focused pane is in it too: a focus
/// move, from a click or a client's `focus_pane`, relights the dividers
/// without touching a cell. Caller holds `ctx_mutex`.
///
/// Only the panes of tree `tree`, the window being asked about: a program
/// redrawing in one window doesn't repaint the others. The layout and the
/// focused pane still count from anywhere, since a pane moving between
/// windows, or focus moving into another one, changes this window too.
pub fn panesSig(session: *glyphwire.Session, tree: glyphwire.TreeHandle) u64 {
    var sum: u64 = mix(session.pane_layout_gen.load(.monotonic), @intFromEnum(session.focused_pane.load(.monotonic)));
    var it = session.panes.iterator();
    while (it.next()) |e| {
        if (!e.value_ptr.mapped or e.value_ptr.tree != tree) continue;
        const ctx = session.contextPtr(e.value_ptr.top()) orelse continue;
        sum +%= mix(hashContextSig(contextSig(ctx)), @intFromEnum(e.key_ptr.*));
    }
    return sum;
}

/// Whether a foregrounded full-screen program owns the root screen: the
/// alt buffer is active, a DECSTBM scroll region narrower than the screen
/// is set, or DECCKM application-cursor-keys mode is on. Mirrors
/// `scroll.rootOwned` -- duplicated here (a few field reads) to keep this
/// module free of the engine-linked `scroll.zig`.
fn rootScreenOwned(root: *const glyphwire.Layer) bool {
    return root.vt.on_alt or root.regionActive() or root.vt.app_cursor_keys;
}
