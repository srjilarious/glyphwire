<!-- SPDX-License-Identifier: CC-BY-4.0 -->
# Git status in salacommander, deleted entries in both listers (2026-12-12)

salacommander marks each name with its git state the way gw-ls does, and
both list tracked files that were deleted so their paths can be copied.

## Decisions

- **Async, never blocking the listing.** gw-ls waits up to 250 ms
  because it runs once per `cd`; salacommander draws at once and reads
  `git status` on a 20 ms beat (`gitstatus.step`), killing it past
  `git_timeout_ms` (default 2000). A run asked for mid-run queues one
  more rather than restarting, so a constantly changing folder still
  gets an answer.
- **Re-run triggers:** a new directory, any re-read of the listing
  (`Pane.reads`), and changes in the repository's git directory, which
  `dirwatch.zig` follows next to the listings. So a `git add` or commit
  in a terminal moves the marks.
- **Mark position is configurable**: `git_mark_position = "column"`
  (default, aligned at the Name column's right edge) or `"after_name"`.
- **Toggle has no default key**: `toggleGitStatus`, palette "Toggle Git
  Status". `git_status = false` starts a session with marks off.
- **`gitstatus.zig` moved from `ls/` to `applib/`** (now MPL-2.0) so both
  programs share it; the mark colours (`gitstatus.markColor`) too.
- **Deleted entries** are phantom `FileEntry`s (`deleted = true`) from
  git status, struck through with ✗: yellow unstaged, green staged (the
  existing colour scheme). ✖ stays the conflict mark. A folder gone
  entirely is one struck-through folder; a folder with some files gone
  reads as modified (or staged). They sort by name with the rest.
- **Only the path is usable for now.** salacommander's
  `Pane.selection` leaves them out and the bar says why
  (`actions.target`); Ctrl+Shift+C (`pathSelection`) includes them.
  gw-ls tags them kind `"deleted"`, no drag, so gw-shell opens nothing
  by default but an `open_actions` key `deleted` (e.g. `git restore
  {sel}`) can act later. Viewing and restoring are future work.
- **No flicker:** salacommander adds them when git answers
  (`Pane.setDeleted`, which leaves `reads` alone so git isn't re-run)
  and keeps them across a re-read until the next answer.

Versions: salacommander 0.22.0, gw-ls 0.12.0, suite 0.70.0.
