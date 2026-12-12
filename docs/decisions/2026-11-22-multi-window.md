<!-- SPDX-License-Identifier: CC-BY-4.0 -->
# Multi-window panes (2026-11-22)

A pane can leave its window for a window of its own and come back, all in
one host process talking to one server. gmux drives it with Ctrl+B ! and
Ctrl+B M.

## Decisions

- **One process, several SDL windows**, chosen over a second viewer
  process or a daemon split. Connections, contexts and pane scopes never
  move; a moved program only sees a `resize`.
- **OS windows are host-only.** The wire only names a `TreeHandle`: a
  window-scope split tree laid out on its own. Tree 0 is the main window
  and always exists. Position, size, title and focus of the windows stay
  on the host side.
- **Split handles stay unique across the forest**, so moving a pane
  between windows is an ordinary split-child edit; no move message.
- **`tree` defaults to 0** on `set_root_split`, so a manager that knows
  nothing of trees keeps working.
- **The manager follows panes in every window.** gmux keeps a group per
  tree; commands act on the focused pane's tree, arrows stay in one window.
- **Closing a non-main window asks**: `m` moves its panes into the main
  window, `c` closes them, Escape keeps it. The host sends the manager
  `close_tree_request {tree, merge}` and the manager does the edits and
  `destroy_tree`. Closing the main window still quits.
- **Manager disconnect still culls its panes**, which closes every extra
  window. Detached mode may revisit this.
- **The root pane stays in the main window.** When the main window's last
  manager pane closes, gmux moves the next window's panes into it instead
  of quitting.
- **Cell size is session-wide** for now; per-monitor scale is later.
- **One GL context shared by every window.** The engine keeps the
  selected window's state in its own fields and the rest in `slots`;
  `selectWindow` swaps, makes the context current and re-applies the
  viewport.
- **Redraw fingerprint per tree**, so activity in one window does not
  repaint (and vsync-wait on) the others.
- **OS focus restores the window's last focused pane.**

Next steps are in tech-notes `plans/glyphwire/2026-11-22-multi-window.md`.

## Versions

protocol 0.25.0, glyphwire 0.33.0, glyphwire-server 0.24.0, gmux 0.15.0,
suite 0.64.0.
