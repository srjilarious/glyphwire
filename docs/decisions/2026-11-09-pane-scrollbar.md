<!-- SPDX-License-Identifier: CC-BY-4.0 -->
# Scrollbars for gmux panes (2026-11-09)

gw-shell in a gmux pane had no scrollbar, and the rightmost pane stopped
about a column short of the window edge.

## Cause

- `Session.createPane` turns `window_scrollbar` off for every pane
  context, and the host only drew per-layer `scrollbars` bars for
  non-root layers. A pane's shell draws on its context's root, so it got
  no bar of either kind. zoe's embedded shell worked because it is a
  non-root layer that zoe turns a bar on for.
- Under a pane tree the window bar's 12px gutter was always reserved, but
  no pane context ever painted the window bar there: a blank strip.

## Decisions

- **A context's root can draw its own `scrollbars` bar** (drawn and
  dragged like any layer's), but only where the window bar isn't showing
  that root: under a pane tree, or in a context with `window_scrollbar`
  off. Never while a full-screen program owns the screen. So the two
  bars never double up (`scroll.rootBarShown`).
- **No window bar and no gutter under a pane tree**, whatever the focused
  context's flag says. Still no reflow of other panes on a focus move,
  since the gutter is now always zero there, and no blank strip.
- **gw-shell opts in** by setting the vertical bar on its root surface.
  It leaves an `--embed` panel's bar to the host program.
- Dragging or paging a root bar goes through the root scroll path, so the
  `scroll` notification carries a `null` layer as gw-shell expects.
- The pane bar sits over the pane's last column rather than in a gutter of
  its own, matching other layer bars.

## Not done

Snapping the window to whole cells after a resize, or centring the grid
in the leftover pixels, was discussed and left for a separate change.

## Versions

glyphwire 0.29.1, gw-shell 0.17.1 (patch bumps).
