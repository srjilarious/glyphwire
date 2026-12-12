<!-- SPDX-License-Identifier: CC-BY-4.0 -->
# zoe atomic save (2026-11-21)

Review G5. zoe wrote files in place with `Dir.writeFile` and never
looked at the disk first, so a crash or a full disk mid-save could
truncate the file, and `:w` silently overwrote changes another program
had made.

## Decisions

- **Temporary file plus rename by default.** `zoe/safewrite.zig` writes
  next to the target, copies the old owner and mode, syncs, and renames
  over it. Symlinks are resolved first so the link survives.
- **Fall back to in place rather than refuse.** Hard-linked files,
  directories this user can't create files in, and files whose owner
  the new file can't be given are written in place, as before. Chosen
  over "always in place with an fsynced backup" and over refusing,
  so nothing that saved before stops saving.
- **Extended attributes and ACLs are not copied.** Noted, not handled.
- **Ask, per buffer, before overwriting an outside change.** The check
  is `diskwatch.changedSince` against the stamp zoe last read or wrote;
  a file that appeared under a never-saved buffer counts, a deleted
  one does not. The question is a status-line y/n (`Modal.overwrite`),
  chosen over vim's refuse-until-`:w!`. Escape is n; clicks are
  ignored while it is up so the queued buffers can't be closed.
- **`!` skips the question.** `Outcome.write` / `write_quit` carry the
  bang (`editor.Write.force`) so `:w` and `:w!` are no longer the same
  by the time the UI sees them.
- **`:wa` writes what it can, then asks in turn**; `:wq` / `:wqa` quit
  after the last answer only if every one was y. A `:wq` whose write
  fails no longer quits.
- **Headless zoe** uses the atomic write but never asks.

## Versions

zoe 0.36.0, suite 0.62.0.
