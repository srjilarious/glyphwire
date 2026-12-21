<!-- SPDX-License-Identifier: CC-BY-4.0 -->
# gw-read

A comic and manga reader. Pages are real bitmaps in the window, sized to
fit, zoomed and panned with the keyboard. For Japanese study it goes
further: with OCR text from [mokuro](https://github.com/kha-white/mokuro)
it shows a speech bubble's text you can click word by word for a
dictionary entry, asks an AI to translate a bubble, and makes Anki cards
from what you look up.

This page covers `gw-read` 0.15.2.

![gw-read with a word highlighted in a speech bubble and its dictionary entry](../images/gw-read.png)

## Starting it

| Command | What it does |
|---|---|
| `gw-read book.cbz` | Open a `.cbz`, `.cbr` or `.cb7`, or a directory of images |
| `gw-read -p 40 book.cbz` | Open at page 40 instead of where you left off |
| `gw-read -m fit-width book.cbz` | Start in another sizing mode |
| `gw-read -d ltr book.cbz` | Western page order (the default is manga order, right to left) |
| `gw-read --list book.cbz` | Print the pages found and exit |
| `gw-read --learn-stats` | Print the words and grammar giving you the most trouble (see [Study mode](#study-mode)) |

gw-read remembers each book's page, sizing mode and direction in
`read.state.json` in the config directory. salacommander opens comic
archives in it by default.

## Finding every command

Press **`?`** for the help overlay, which lists every key. The main ones:

| Key | Action |
|---|---|
| Space / Backspace | Next / previous page |
| Left / Right | Pan if the page overflows that way, else turn the page (following the reading direction) |
| Up / Down | Pan, else page |
| `h` `j` `k` `l` | Pan |
| `]` / `[` | Jump five pages |
| `gg` / `G`, Home / End | First / last page |
| `:` | Go to a page number |
| `f`, `w`, `t`, `1` | Fit the page, fit width, fit height, natural size |
| `+` / `-` | Zoom |
| `d` | Flip the reading direction |
| `q` | Quit |

## Reading with OCR text

When a book has a mokuro sidecar (`book.mokuro` beside it, or a
`*.mokuro` inside the archive or directory), gw-read knows where every
text bubble is and what it says.

- **Click a bubble**, or Tab / Shift+Tab through them, to open its text in
  a dialog beside the page (in the margin when there is room, so it
  covers no artwork). The text is re-flowed, vertically or horizontally.
- **Click a word** in the dialog to look it up in the dictionary. The
  entry opens in a side panel.
- **`/`** searches the dictionary for what you type, starting from the
  word the panel is showing, so one the lookup got wrong can be edited
  into one it gets right. Case, umlauts typed as ae/oe/ue, accents and
  katakana don't matter; the spelling itself comes first (exactly as
  typed before what only folds to it), then what looking it up would
  deinflect it to (たべた is 食べる), then the words it starts, then the
  words a typo or two away. The panel updates as you
  type; Enter keeps the results up (`]` / `[` move through them), Escape
  closes them.
- Hold **`z`** to fade the dialog and read the artwork through it
  (mokuro often drops furigana); **`\`** hides it outright.
- **`o`** outlines every bubble on the page; **`v`** cycles vertical,
  horizontal and automatic layout; **`s`** / **`S`** resize the dictionary
  title and the dialog text.
- **`a`** asks an AI to translate the open bubble (off until configured).
- **`c`** makes an Anki card from what is showing: pick a crop of the page
  for context (drag to move, drag an edge to resize, Enter to keep it,
  Escape for no image), check the preview, and Enter sends it. **`e`** on
  the preview opens the card editor: drag over the bubble's text, or click
  its first and then its last character, to set what the card is about
  (a phrase like 名の売れた, not just the word 売れた the lookup found).
  The selection is looked up whole in the dictionary; when it isn't
  there, Ctrl+G asks the AI for its reading and meaning in context. Tab
  moves between the sentence, word, reading, meaning (senses split by
  ` / `) and AI notes fields, Enter applies and Escape goes back. Ctrl+X
  drops the span, making a sentence card.
- The **sentence** field fixes what OCR got wrong, such as furigana read
  in with the kanji. The dialog shows the fixed text while you edit, so
  the span is still picked over it, and the span moves with an edit (or
  clears, when the edit cuts across one of its ends). Only the card
  changes, not the book's OCR.
- **`b`** bookmarks the open bubble, with the word looked up in it;
  **`b`** again takes the bookmark away. **`B`** lists the book's
  bookmarks: Enter goes back to one, reopening its bubble and looking its
  word up again, and `d` deletes one. Bookmarks are kept by the book's
  file name in `read.bookmarks.sqlite3` in the config directory, so a
  volume moved to another folder keeps them. The table is the same as
  wns-reader's.

## Study mode

Study mode is for working a bubble out yourself before the answer shows,
and it keeps track of where you struggle.

- **`L`** turns it on or off. In study mode the dialog underlines words
  you don't know yet with a squiggle, and words you have needed help with
  with a dotted line.
- **`a`** asks the AI for a multiple-choice question instead of a
  translation: four readings of the bubble, one right. Each wrong one
  comes from one specific misreading (a confused word, a misparsed
  conjugation). Pick with **`1`**-**`4`** and every choice then says why
  it is right or what it gets wrong. **`a`** again gives the usual
  translation.
- **`K`** / **`U`** mark the word in the dictionary panel as known or not
  known.

Every lookup, mark, quiz answer, Anki card and follow-up explanation
(see the follow-up questions under [read.conf.lua](#readconflua)) goes into a learner log,
whether study mode is on or not. A wrong quiz pick counts against the
word or grammar point it misread. `gw-read --learn-stats` prints the
items giving you the most trouble.

The log is one file per machine (`events-<hostname>.jsonl`) in
`learn_dir`. Point `learn_dir` at a synced folder and several machines
share one history without conflicts, because each writes only its own
file. `learn_level` gives a starting point before you have a history:
words at least as common as the level's frequency rank count as known
until you look one up.

```lua
config = {
    learn_level = "n4",          -- "none", "n5" .. "n1"; needs a rank frequency list
    learn_dir = "~/Sync/learn",  -- default: learn/ in the config directory
    study_mode = false,          -- open books in study mode
}
```

## read.conf.lua

Template: [`read/read.conf.template.lua`](../../read/read.conf.template.lua).

**Reading**

```lua
config = {
    direction = "rtl",        -- "ltr" for western comics
    mode = "fit",             -- "fit-width", "fit-height", "natural"
    upscale = true,           -- may a fit mode enlarge a small scan?
    jump_pages = 5,           -- how far ] and [ go
    remember_position = true,
    cache_pages = 8,          -- decoded pages kept for instant paging back
    prefetch = 1,             -- pages loaded ahead
    max_zoom = 4.0,
}
```

**Dictionary.** Point `dictionary` at a Yomitan-format dictionary
(Jitendex, for example), and optionally `frequency_dictionary` at a
frequency list (JPDB is the usual choice for manga), which ranks results
commonest-first. Either can be the `.zip` as downloaded or a directory
it was unzipped into. The first open builds an index, once: a zip is
unpacked and indexed into `read-dicts/<zip name>/` in the config
directory, keeping only the index, and rebuilt when a new download
replaces it; a directory gets its index inside it. An index built by an
older version is upgraded in place on the next open, behind the same
progress panel. One too old for that is rebuilt from the zip, or from the
JSON in a directory; a directory with no JSON left is left alone and the
status line says to reinstall it.

```lua
config = {
    dictionary = "~/Downloads/jitendex-yomitan.zip",
    frequency_dictionary = "~/.config/glyphwire/dicts/jpdb",
    ocr_dialog_placement = "margin",   -- or "bubble"
}
```

**AI translation** sends only the bubble's text (never images or the
book's path), so it is off until you turn it on. Providers are
`"openai"` and `"anthropic"` (API keys, named by environment variable),
`"claude_code"` (runs the `claude` CLI on your existing login) and
`"ollama"` (local):

```lua
config = {
    ai_lookup = true,
    ai_provider = "ollama",
    ai_model = "qwen2.5",
    ai_prompt = "Translate this for an intermediate learner. Keep it brief.",
    ai_confirm_before_send = true,   -- ask once per session
}
```

Answers are cached in `read.ai-cache.sqlite3`, so reopening a bubble
costs nothing.

**Follow-up questions.** With a translation showing, `i` opens a
question field under it: ask why a verb is conjugated that way, what a
particle is doing, whether a line is rude. Each question goes out with
the bubble, the translation and the conversation so far. Every reply
also lists the words and grammar it explained, each with a category
(particle, conjugation, auxiliary, sentence_ending, expression, keigo,
vocabulary, kanji, other) and a one-line note; with `learn` on, those
go into the learner log as `explain` events, which count like a lookup.
The conversation is cached with the translation, so reopening the bubble
shows it again.

**Anki cards** need desktop Anki running with the AnkiConnect add-on.
`anki_deck`, `anki_model` and `anki_fields` choose where a card goes and
which note field gets the term, reading, sentence, meaning, AI answer,
cropped image or audio. The default fields match jidoujisho's note type.

**Keys** are rebindable by action name, per mode (`page` for reading,
`card` while making a card, `confirm` and `busy` for the AI panel, `quiz`
for a study question):

```lua
config = {
    keys = {
        page = { ["n"] = "nextPage", ["p"] = "prevPage", ["space"] = false },
        card = { ["y"] = "accept" },
    },
}
```

The template lists every action and its default key. `theme` gives
gw-read a theme of its own.

## Not there yet

- No automatic two-page spreads.
- OCR, lookup and cards need a mokuro sidecar made beforehand; gw-read
  doesn't run OCR itself.
- No EPUBs and no languages but Japanese yet; wns-reader, which shares
  gw-read's reading core, has both.
