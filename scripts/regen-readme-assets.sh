#!/usr/bin/env bash
#
# Regenerates the screenshots embedded in README.md and the site (site/).
#
# For each scene it launches glyphwire-host with:
#   * GLYPHWIRE_SHELL_SCRIPT   -- a file of commands the spawned
#                                 glyphwire-shell replays through its
#                                 prompt as if typed (see shell/main.zig)
#   * --screenshot <path>      -- the host captures its grid region to that
#                                 PNG after --screenshot-delay-ms and quits
#                                 (see host/main.zig)
#
# No keystroke injection or external screenshot tool is involved: the host
# reads its own GL framebuffer back. A Wayland or X session does need to be
# available for the window to open.
#
# Usage:  scripts/regen-readme-assets.sh [scene ...]
#         (no args = all scenes)

set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"

out_dir="docs/images"
delay_ms="${GLYPHWIRE_SHOT_DELAY_MS:-3000}"
host_timeout="${GLYPHWIRE_SHOT_TIMEOUT:-40}"

if [[ -z "${WAYLAND_DISPLAY:-}" && -z "${DISPLAY:-}" ]]; then
    echo "error: no WAYLAND_DISPLAY or DISPLAY set -- glyphwire-host needs a display to open its window." >&2
    exit 1
fi

# scene name -> shell command(s) to replay, one per line.
# ls-table uses -S (compact one-line rows) on scripts/, small enough that
# the whole table fits the frame without scrolling the header off; it
# still exercises the table widget (columns, alt-row stripes,
# magnitude-coloured sizes).
# gw-read has no scene: a good shot needs a book with a mokuro sidecar and
# a word selected in the OCR dialog, so docs/images/gw-read.png is taken by
# hand.
# zoe-split opens a .zoe-workspace written below (two editor groups side
# by side, in its own theme); @WS@ is replaced by the workspace file's
# path. shell replays several lines (each scene's lines run as if typed,
# one per line), and view draws the logo inline below a listing. Scenes name gw-ls rather than ls, which is
# /usr/bin/ls without an alias. ls-git lists a throwaway repository built
# below (@GIT@) so every status mark shows whatever state this one is in.
# gmux runs no commands at the prompt: it is the window's default_program,
# started on a layout (see scene_gmux_conf below) of zoe, gw-ls,
# salacommander and gwmd in that same repository, zoe focused so the
# other three are dimmed.
declare -A scenes=(
    [ls-grid]='gw-ls'
    [ls-table]='gw-ls -l -S scripts'
    [demo]='gw-demo'
    [zoe]='zoe src/client.zig'
    [salacommander]='salacommander . docs'
    [gwmd]='gwmd docs/protocol.md'
    [grep]='gw-grep --expand -C 2 -m 3 "fn connect" src'
    [zoe-split]='zoe @WS@'
    [gwmd-light]='gwmd docs/zoe-keys.md'
    [shell]=$'cd docs\ngw-ls -S\ngit log --oneline -4\nfalse'
    [view]=$'gw-ls -S assets\ngw-view assets/glyphwire_icon.png'
    [ls-git]=$'cd @GIT@\nclear\ngw-ls -S\ngw-ls -l -S'
    [gmux]='# started by default_program'
)

# The gmux scene's gmux.conf.lua (@GIT@ is the fixture repository).
scene_gmux_conf='config = {
    layout = {
        split = "row",
        { split = "column", size = 11,
            { run = "zoe --line 126 src/layout.zig", cwd = "@GIT@", size = 3, focus = true },
            { run = "gw-ls -l -S", cwd = "@GIT@", size = 2 },
        },
        { split = "column", size = 9,
            { run = "salacommander . src", cwd = "@GIT@" },
            { run = "gwmd README.md", cwd = "@GIT@" },
        },
    },
}'

# scene name -> host.conf.lua lines that differ from the defaults below:
# the gmux scene needs a bigger grid for four panes, gmux itself as the
# default program, and only the unfocused panes dimmed (a shot's window
# may never get the keyboard, which would dim the focused pane too).
declare -A scene_host=(
    [gmux]='    font_size = 20.0,
    grid_cols = 170,
    grid_rows = 50,
    default_program = "gmux",
    pane_dim_unfocused_window = false,'
)

# scene name -> screenshot delay in ms, for scenes slower to settle than
# GLYPHWIRE_SHOT_DELAY_MS.
declare -A scene_delay=(
    [gmux]=9000
)

# scene name -> built-in theme name for a scene shot in a theme other than
# the pinned one below.
declare -A scene_themes=(
    [gwmd-light]='catppuccin-latte'
)

wanted=("$@")
if [[ ${#wanted[@]} -eq 0 ]]; then
    wanted=(ls-grid ls-table demo zoe salacommander gwmd grep zoe-split gwmd-light shell view ls-git gmux)
fi

echo "==> building (zig build)"
zig build

mkdir -p "$out_dir"
tmp_script="$(mktemp)"
tmp_dir="$(mktemp -d)"
trap 'rm -f "$tmp_script"; rm -rf "$tmp_dir"' EXIT

# Outside the repo so zoe's rewrite of it on exit touches nothing tracked.
ws_file="$tmp_dir/shot.zoe-workspace"
cat > "$ws_file" <<WS
{
  "version": 1,
  "folders": [ { "path": "$repo_root", "name": "glyphwire" } ],
  "theme": "tokyo-night",
  "editors": {
    "split": "vertical", "ratio": 0.5,
    "first": { "files": ["$repo_root/src/protocol.zig"], "active": 0 },
    "second": { "files": ["$repo_root/zoe/workspace.zig", "$repo_root/README.md"], "active": 0, "focused": true }
  }
}
WS

# The ls-git fixture: one file for each mark gw-ls draws (modified,
# staged, renamed, untracked, deleted, ignored) and a directory that rolls
# up the worst mark inside it. Dates are pinned so the long listing's
# times don't change from run to run. src/layout.zig (gmux's own layout
# reader) and the README give the gmux scene's zoe and gwmd real text.
# It sits at a fixed, short path because the prompt shows it.
git_dir="${TMPDIR:-/tmp}/glyphwire-demo"
if [[ -e "$git_dir" ]]; then
    echo "error: $git_dir already exists; remove it to shoot ls-git" >&2
    exit 1
fi
trap 'rm -f "$tmp_script"; rm -rf "$tmp_dir" "$git_dir"' EXIT
mkdir -p "$git_dir/src" "$git_dir/docs" "$git_dir/build"
(
    cd "$git_dir"
    export GIT_AUTHOR_NAME=demo GIT_AUTHOR_EMAIL=demo@example.invalid
    export GIT_COMMITTER_NAME=demo GIT_COMMITTER_EMAIL=demo@example.invalid
    export GIT_AUTHOR_DATE="2026-12-01T10:00:00" GIT_COMMITTER_DATE="2026-12-01T10:00:00"
    git init -q -b main
    printf 'build/\n*.log\n' > .gitignore
    cp "$repo_root/gmux/startlayout.zig" src/layout.zig
    cat > README.md <<'MD'
# demo

A small project to show **glyphwire** with. Every pane in this window is
its own program, and gmux only decides where each one goes.

## Layout

| Pane | Program | Shows |
|---|---|---|
| Top left | zoe | the code |
| Bottom left | gw-ls | git status |
| Right | salacommander | the same, as a file manager |

## Building

```sh
zig build
zig build test
```
MD
    printf 'const std = @import("std");\n' > src/main.zig
    printf 'pub fn parse() void {}\n' > src/parser.zig
    printf 'pub fn old() void {}\n' > src/legacy.zig
    printf 'notes\n' > docs/notes.md
    printf 'MIT\n' > LICENSE
    printf '[build]\n' > config.toml
    printf '## 0.1.0\n' > CHANGELOG.md
    printf 'all:\n' > Makefile
    git add -A && git commit -q -m init
    printf '\n- Modified in the working tree.\n' >> README.md
    sed -i 's/max_panes: usize = 64/max_panes: usize = 96/' src/layout.zig
    printf 'pub fn lex() void {}\n' >> src/parser.zig
    printf 'staged\n' >> Makefile && git add Makefile
    git mv LICENSE LICENSE.md
    git rm -q src/legacy.zig
    rm docs/notes.md
    git rm -q config.toml
    rm CHANGELOG.md
    printf 'new\n' > TODO.md
    printf 'out\n' > build/app && printf 'log\n' > debug.log
    find . -path ./.git -prune -o -exec touch -h -d "2026-12-01 10:00" {} +
)

for scene in "${wanted[@]}"; do
    cmds="${scenes[$scene]:-}"
    if [[ -z "$cmds" ]]; then
        echo "warning: unknown scene '$scene', skipping" >&2
        continue
    fi

    cmds="${cmds//@WS@/$ws_file}"
    cmds="${cmds//@GIT@/$git_dir}"
    printf '%s\n' "$cmds" > "$tmp_script"
    png="$out_dir/$scene.png"
    echo "==> $scene  ->  $png   (commands: $cmds)"

    # Every scene runs on a config dir of its own, never yours: the
    # window's look pinned (font, size, grid, theme), the example powerline
    # prompt, and nothing else, so no alias, saved session or
    # default_program of yours reaches the shot. State and history go to
    # the temp dir too, so a run leaves no trace in your own.
    cfg="$tmp_dir/config-$scene"
    mkdir -p "$cfg"
    # Lua takes the last of a key given twice, so a scene's own lines
    # (scene_host) go after the defaults and win.
    cat > "$cfg/host.conf.lua" <<HOST
config = {
    font_face = "DejaVuSansM Nerd Font Mono",
    font_size = 22.0,
    cursor_shape = "underline",
    grid_cols = 150,
    grid_rows = 30,
    -- A bare shell in one pane: no gmux, no systemd scopes around it.
    default_program = false,
    pane_scopes = false,
${scene_host[$scene]:-}
}
HOST
    if [[ "$scene" == gmux ]]; then
        printf '%s\n' "${scene_gmux_conf//@GIT@/$git_dir}" > "$cfg/gmux.conf.lua"
        # The whitespace dots read as noise at hero size.
        printf 'config = { show_whitespace = false }\n' > "$cfg/zoe.conf.lua"
    fi
    theme="${scene_themes[$scene]:-}"
    if [[ -n "$theme" ]]; then
        printf 'config = { theme = "%s" }\n' "$theme" > "$cfg/theme.lua"
    else
        printf 'config = { theme = { base = "gruvbox-dark", palette = { bg = "#121212" } } }\n' \
            > "$cfg/theme.lua"
    fi
    cp assets/shell.conf.example.lua "$cfg/shell.conf.lua"
    scene_env=(
        GLYPHWIRE_CONFIG_DIR="$cfg"
        XDG_STATE_HOME="$tmp_dir/state-$scene"
        GLYPHWIRE_NO_HISTORY=1
    )

    # Run from inside a glyphwire window, the outer session's variables
    # would point the shot's programs at that session instead.
    env -u GLYPHWIRE_SOCK -u GLYPHWIRE_TOKEN -u GLYPHWIRE_CTX -u GLYPHWIRE_PANE \
        -u GLYPHWIRE_RESULT_FD \
        "${scene_env[@]}" GLYPHWIRE_SHELL_SCRIPT="$tmp_script" \
        timeout "$host_timeout" ./zig-out/bin/glyphwire \
        --screenshot "$png" --screenshot-delay-ms "${scene_delay[$scene]:-$delay_ms}" \
        || echo "warning: host exited non-zero for '$scene'" >&2

    # The host exits itself once the shot is taken; the spawned shell and
    # any command it ran get orphaned, so clean them up before the next run.
    pkill -f 'zig-out/bin/gw-shell' 2>/dev/null || true
    pkill -f 'zig-out/bin/gmux' 2>/dev/null || true
    pkill -f 'zig-out/bin/gw-demo' 2>/dev/null || true
    pkill -f 'zig-out/bin/gw-ls' 2>/dev/null || true
    pkill -f 'zig-out/bin/zoe' 2>/dev/null || true
    pkill -f 'zig-out/bin/salacommander' 2>/dev/null || true
    pkill -f 'zig-out/bin/gwmd' 2>/dev/null || true
    pkill -f 'zig-out/bin/gw-grep' 2>/dev/null || true
    pkill -f 'zig-out/bin/gw-view' 2>/dev/null || true

    if [[ -f "$png" ]]; then
        echo "    wrote $(du -h "$png" | cut -f1)  $png"
    else
        echo "warning: $png was not produced" >&2
    fi
done

echo "==> done"
