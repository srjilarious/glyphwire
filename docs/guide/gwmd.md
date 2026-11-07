<!-- SPDX-License-Identifier: CC-BY-4.0 -->
# gwmd

A Markdown reader. Where a terminal pager shows Markdown as coloured
source, gwmd lays it out: headings at 1.5×, 2× and 3× the text size from
re-rasterized fonts, GFM tables as real tables, images inline, code
blocks on their own background, and links you can follow. It is meant
for reading READMEs and notes without leaving the window.

This page covers `gwmd` 0.14.0.

![gwmd reading docs/protocol.md](../images/gwmd.png)

## Starting it

| Command | What it does |
|---|---|
| `gwmd README.md` | Open the file |
| `gwmd -m 80 README.md` | Cap the text column at 80 cells (default 100, or `max_width` in md.conf.lua) however wide the window |
| `gwmd --dump README.md` | Print the laid-out text and exit, without a window (`-w` sets the width) |

salacommander opens `.md` files in gwmd by default, and gw-shell can do
the same from a `gw-ls` listing (an `open_actions` entry for
`text/markdown`).

## Reading

| Key | Action |
|---|---|
| Up / Down, `k` / `j` | Scroll a line |
| PageUp / PageDown, `b` / Space | Scroll a page |
| Home / End, `g` / `G` | Top / bottom |
| Tab / Shift+Tab | Highlight the next / previous link |
| Enter | Follow the highlighted link |
| Alt+Left, Backspace / Alt+Right | Back / forward through followed links |
| `r` | Reload the file |
| `/`, Ctrl+F | Find in the document |
| `n`, F3 / Shift+N, Shift+F3 | Next / previous hit of the last search |
| Escape | Drop the link highlight, then the search highlights, else quit |
| `q` | Quit |

Where a link goes depends on what it points at:

- `#section` scrolls to that heading.
- Another Markdown file (or a directory, meaning its README) opens in
  gwmd, at its `#section` if it has one; Back returns.
- A web or mail link, an image or a PDF goes to the desktop's opener.

The file is watched: saving it in an editor re-reads it in place,
keeping the scroll position.

The document is one tall layer the host scrolls, so the wheel and the
scrollbar move it smoothly with nothing redrawn.

## Finding text

`/` or Ctrl+F opens a find bar in the top-right corner. Every hit is
highlighted as you type, the page scrolls to the first one below where
you were, and the bar counts them (`2 of 7`). Paragraphs, headings, code
blocks and table cells are all searched.

| Key (in the bar) | Action |
|---|---|
| Enter, Down, F3 | Next hit |
| Shift+Enter, Up, Shift+F3 | Previous hit |
| Alt+C | Case: smart, then sensitive, then insensitive |
| Alt+F | Fuzzy matching on or off |
| Escape | Close the bar, leaving the hits lit |

The `↑ ↓ ×` buttons and the `Aa` and `~` toggles take clicks too.
`Aa` is lit while the search is case-sensitive, and `~` while it is
fuzzy.

- **Smart case** (the default) ignores case until the query has a
  capital letter in it: `reader` finds `Reader`, `Reader` doesn't find
  `reader`.
- **Fuzzy** matches a line holding the query's letters in order with
  anything between them (`rdr` finds `reader`), and lights each matched
  letter. A line is one hit however often it matches. Without fuzzy,
  every occurrence is a hit of its own.

Search goes line by line as the page is laid out, so a phrase that word
wrap split across two lines isn't found as one. After closing the bar,
`n` and Shift+N keep stepping through the hits, and Escape turns them
off. Opening the bar again shows the last query selected: type to
replace it, or press Enter to carry on with it.

## Selecting and copying

Drag, double-click (a word) or triple-click (a line) to select, then
Ctrl+Shift+C. A wrapped paragraph copies as one line, without the margin,
rules or quote bars, so it pastes as the Markdown author wrote it.
Double-clicking the file name in the status line copies the file's
absolute path.

## Configuration

**md.conf.lua** ([template](../../md/md.conf.template.lua)) sets the
text column's width (`--max-width` still overrides it), how the find bar
starts out, and rebinds keys by action name: `keys` for reading,
`find_keys` for the find bar. `false` takes a key away.

```lua
config = {
    max_width = 100,
    search_case = "smart",   -- or "sensitive", "insensitive"
    search_fuzzy = false,
    keys = { ["ctrl+s"] = "find", ["/"] = false },
    find_keys = { ["ctrl+g"] = "findNext" },
}
```

gwmd draws in the window's theme (Super+F10 switches it live; the
screenshot below is Catppuccin Latte), and its fonts and sizes come from
`host.conf.lua`.

![gwmd reading the zoe key reference in the Catppuccin Latte theme](../images/gwmd-light.png)

## Not there yet

- No theme of its own: it always follows the window's.
- Search doesn't find a phrase that word wrap split across two lines,
  and doesn't look in table headers or image alt text.
