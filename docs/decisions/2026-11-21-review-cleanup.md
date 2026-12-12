<!-- SPDX-License-Identifier: CC-BY-4.0 -->
# Review cleanup: K3, K4, A4, protocol.md (2026-11-21)

The small items from the 2026-11-11 review, in one branch.

## Decisions

- **`InputListener.Batch` became `Drain`** (`drain()` / `pollDrain()`),
  chosen over `EventBatch`, so "batch" only ever means `Client.Batch`,
  which sends messages.
- **`Client.deinit` flushes with `sync`**, through a new `Client.sync()`.
  The old flush read the layer revision, which needs context access and
  silently did nothing on an unattached connection.
- **Status messages live in a fixed buffer** (`applib.StatusMessage`,
  512 bytes, cut at a UTF-8 boundary), chosen over a shared allocated
  string: setting one needs no allocator and cannot fail, and the bar
  cuts a long message anyway. Each app keeps its own `setMessage`
  wrapper for the redraw flag it marks.
- **salacommander's open actions split like gw-shell** (`wordsplit`, no
  `$` or `~` expansion): quoted words stay whole, and a quoted `'{sel}'`
  is literal text. The sudoedit editor still splits on plain spaces,
  because sudo splits `SUDO_EDITOR` itself and honours no quotes.
- **`docs/decisions/` is an intended convention**, not a slip against
  rationale-inline: one dated record per piece of work, never linked
  from code. `check-doc-refs.py` enforces the second half for `.zig`
  files.

## Versions

salacommander 0.21.0, suite 0.63.0.
