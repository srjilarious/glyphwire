-- Copyright (c) 2026 Jeff DeWall
-- SPDX-License-Identifier: GPL-3.0-or-later

-- gw-shell's built-in defaults, compiled into the binary and run before
-- the user's shell.conf.lua (see `ScriptEngine.runDefaults`).
--
-- How a user's own config sits on top of this:
--   * alias: a later alias of the same name wins, so redefining `ls` in
--     shell.conf.lua replaces the one here.
--   * open_actions: a later entry for the same key wins.
--   * prompt: all or nothing for its look. This prompt is used only when
--     shell.conf.lua sets none of the look keys (left, right, exit, dur,
--     remote, the segments, commands, the caps and separators, lines,
--     input); setting any one starts from the plain built-in
--     "{cwd_full} > " instead. Merging key by key would leave these
--     segments winning over a user's plain `left`. Behaviour keys such as
--     autosuggest or time_format keep this look.

alias("ls", "gw-ls -S")
alias("la", "gw-ls -aS")
alias("ll", "gw-ls -lS")

open_actions{
  ["application/vnd.comicbook+zip"] = "gw-read {sel}",
  ["application/vnd.comicbook+rar"] = "gw-read {sel}",
  ["text/markdown"] = "gwmd {sel}",
}

prompt {
  commands = {
    git_repo = "git rev-parse --is-inside-work-tree 2>/dev/null",
    git_branch = {
      "git symbolic-ref --short -q HEAD 2>/dev/null || git rev-parse --short HEAD 2>/dev/null",
      when = "{git_repo}",
    },
    git_dirty = {
      "git status --porcelain 2>/dev/null | grep -q . && echo ' ●'",
      when = "{git_repo}",
    },
  },
  left_segments = {
    -- {icon:distro} is this machine's distro logo, read from
    -- /etc/os-release (tux when there is no bundled one).
    { "{icon:distro}", fg = "#000", bg = "#2a2a2a" },
    { " {user} ", fg = "#fff", bg = "#3a3a3a" },
    { " {host} ", fg = "#fff", bg = "#6a2a4a", when = "{env:GLYPHWIRE_REMOTE}" },
    { " {icon:oxygen/folder-open} {cwd} ", fg = "#fff", bg = "#0c272f" },
    { " {icon:dev/git} {git_branch} {git_dirty} ",
      fg = "#fff", bg = "#1e6a06", when = "{git_repo}" },
  },
  right_segments = {
    { "{icon:status/error} {exit_code} ", fg = "#fff", bg = "#870000", when = "error" },
    { "{icon:status/slow} {duration} ", fg = "#fff", bg = "#5f5f00", when = "slow" },
    { " {time} ", fg = "#fff", bg = "#7C6BA8" },
  },
  head = "\u{E0B6}",       -- rounded left cap
  sep = "\u{E0B0}",        -- solid right-pointing separator
  tail = "\u{E0B4}",       -- rounded right cap
  sep_right = "\u{E0B2}",  -- solid left-pointing separator
  lines = 2,
  input = "❯ ",
}
