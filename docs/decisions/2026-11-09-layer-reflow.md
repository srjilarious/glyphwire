<!-- SPDX-License-Identifier: CC-BY-4.0 -->
# Layer reflow on resize (2026-11-09)

Resizing a shell narrower used to clip every row, losing whatever was past
the new edge. Layers can now rewrap their text instead.

## Decisions

- **Terminal-style reflow, not a delayed crop.** The rows VT autowrap
  split are rejoined into logical lines and laid out again at the new
  width. The "timer before culling" idea was dropped: reflow loses nothing
  except scrollback overflow, so there is nothing left to wait for.
- **Opt-in `reflow` layer property, off by default everywhere**, root
  included. A client that redraws its whole UI on `resize` would only see
  its old frame rewrapped first. gw-shell turns it on for its surface
  (root or `--embed` panel), which covers gmux panes.
- **Soft wraps are marked by VT autowrap only**, with an internal
  `core.LineJoin.wrap` on the row's last cell. It is not a wire
  `line_join` value (`"wrap"` is `InvalidLineJoin`). Selection joins such
  rows with nothing and keeps the next row's leading blanks.
- **Some rows are "hard"**: kept one row each, clipped or padded, never
  rewrapped:
  - every row of a table (`Table.span_rows`, scrollback included) or an
    outline (its visible rows);
  - rows holding scaled text or an image/icon background;
  - the **floor** row and everything below it.
- **Tables and outlines are repainted from their data after a rewrap**
  (`Context.resizeLayer`), so a column clipped by narrowing comes back
  when you widen. The first version protected only `painted.rows` (the
  on-screen part) and clipped lossily, which blanked the names in a long
  `gw-ls -l` up in scrollback.
- **The floor** (`reflow: {enabled, row?}`) is pinned to its content like
  a table. gw-shell pins it to its prompt's top row so the prompt isn't
  rewrapped under its own redraw, then reads it back after a width change
  to learn where the prompt went.
- **Placement is bottom-anchored.** Rows the rewrap adds fill the blank
  rows below the content before anything scrolls into history; rows it
  removes pull history back down, so a full screen stays full.
- **The scroll position is kept.** A view scrolled back stays on the row
  at its top through a height change or a rewrap, and gw-shell no longer
  snaps the view to the tail when it redraws its prompt after a resize.
- **Pending-wrap cursor**: a primary cursor that lands at the end of a
  full row stays in the pending-wrap spot (`col == width`) rather than
  creating an extra row.

## Versions

glyphwire 0.29.0, glyphwire-server 0.21.0, gw-shell 0.17.0, protocol
0.22.0. Suite 0.57.0, shared with the other unreleased work on `dev`.
