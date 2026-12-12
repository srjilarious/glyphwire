<!-- SPDX-License-Identifier: CC-BY-4.0 -->
# applib cleanup and file splits (2026-12-12)

Review items L2-L4, L6, A1, A3 and A5, landed together.

## Decisions

- **One file-watch policy** in `applib/inotify.zig` (`Mode` auto /
  inotify / poll / off, the statfs remote check, `Watcher.follow`).
  zoe's `file_watch` gains `auto` and defaults to it, gwmd gets
  `file_watch`, salacommander's `dir_watch` shares the code.
- **`applib/openexternal.zig` gates `xdg-open`**: http, https and mailto
  open; a leading `-` is refused; other schemes, `.desktop` files and
  executables ask y/n first. salacommander spawns through it too.
- **`palette.styleFromTheme`** is shared by zoe, gwmd and gmux.
- **The `rg --json` parser moved to `applib/rg.zig`** and became
  MPL-2.0, so zoe no longer imports gw-grep's support module.
- **zoe's `:` commands and `:set` options are tables**
  (`excommands.zig`, `setoptions.zig`). Every bool takes `name`,
  `noname`, `name!` and `name?`; `:se` is an alias.
- **The largest files were split by feature** (salacommander's modal and
  rootops, gw-shell's browse and exec, gw-read's aipanel, cardedit,
  dictpanel and bookmarkview), and the big test files by module into
  prefixed groups with shared `*_helpers.zig`.

Versions: zoe 0.37.0, gwmd 0.16.0, salacommander 0.21.1, gw-shell
0.18.2, gw-read 0.15.1, gmux 0.15.1, gw-grep 0.10.1, suite 0.69.0.
