<!-- SPDX-License-Identifier: CC-BY-4.0 -->
# Wire API Reference

The concrete enumeration of glyphwire's message catalog, annotated with
per-message implementation status and behaviour. `docs/protocol.md` is
the normative spec and says *why* each shape was chosen; read its
Transport and Protocol sections for framing basics (`Content-Length` +
JSON-RPC 2.0 request/response/notification) before reading this.

## Wire encodings

Every message below exists in two encodings, chosen per connection by the
client — see protocol.md §2.2 and §3.1 for the normative rules.

| | JSON | MessagePack |
|---|---|---|
| Opening bytes | none | preamble `c1 47 57 4d` (`0xc1` + `GWM`), client only |
| Framing | `Content-Length: N\r\n\r\n` + body | big-endian `u32` length + body |
| Envelope | `{jsonrpc: "2.0", id?, method, params}` / `{jsonrpc, id, result}` | the same maps without `jsonrpc` |
| Image bytes | side channel after the header frame (`bytes: N`) | inline `data: bin` |
| Host detects it by | any first byte but `0xc1` | first byte `0xc1` |

- The host answers each connection in its own encoding, including every
  notification pushed to it. Pushed events are built once as MessagePack
  and converted for a JSON subscriber (`codec.msgpackToJson`), since JSON
  connections are the scripting and debugging case.
- The reference `Client` / `InputListener` default to **MessagePack**;
  `GLYPHWIRE_WIRE=json` switches a process back, and
  `Client.connectAs(.., format)` / `connectFromEnvAs` pick per
  connection. `gw-probe` always speaks JSON, since it sends and
  prints raw JSON.
- Params decode identically in both: unknown members ignored, omitted
  members take their defaults, an omitted optional member and a nil one
  are the same.
- `zig build bench-wire -Doptimize=ReleaseFast` compares the two on the
  hot messages (see protocol.md §11 for the numbers).

## Status legend

- ✅ **Implemented** — built and tested (see `src/dispatch.zig`).
- 🔶 **Planned** — shape decided, not yet built.
- ⬜ **Open** — direction, params, or even existence not yet decided;
  listed here as a placeholder so the catalog's gaps are visible, not as
  a spec.

## Context

A **context** is an independent, full-window surface — its own root
layer, split tree, layers, tables (see `core.Session`). The server holds one `Session`: a registry of contexts
plus a **visibility stack**, only the top of which glyphwire-host
renders. This generalises the classic terminal alt-screen
(`smcup`/`rmcup`) from one alternate buffer to N persistent contexts —
switching away never destroys one, so a shell's prompt and scrollback
are untouched under a full-screen editor and reappear when it exits.

The **root context** (handle `0`, `core.root_context_handle`) is the one
the server starts with — the shell's. It's never culled, can't be
destroyed, and sits permanently at the bottom of the visibility stack.

Every `layer?`-scoped message a connection sends resolves against its
*current* context. `create_context`, `attach_context` and (for the window manager) `attach_pane`
set which context that is (per-connection ambient state, not a param on
every message). A fresh connection is attached to **nothing**: it can't
draw on, read, or be sent events for any context until it presents a
token or makes a context of its own (see **Context access** below).
Every client library attaches as its first message from `GLYPHWIRE_CTX`
+ `GLYPHWIRE_TOKEN`, which glyphwire-host sets for its shell and every
program it starts in a pane, and a shell's children inherit.

### Context access

Context handles are small counters, so a handle is not a permission.
Each context carries a random **access token** (`core.AccessToken`, 32
hex characters, drawn at creation, never changed). A connection may act
on a context when it **owns** it (created or adopted it), **presented its
token** (`attach_context`, `subscribe`), or holds the
**window-manager role**. Everything context-scoped from a connection that
can't act on its current context reports `ContextAccessDenied`, and such a
connection is pushed no events at all. Access is per connection, ends
with it, and is not ownership (it never keeps a context alive or lets you
`destroy_context` it). The exempt messages are the way in
(`create_context`, `attach_context`, `subscribe`), ones
that check their own target (`destroy_context`, `activate_context`,
`adopt_context`), and ones that touch no context (`sync`, `batch` itself,
`get_version`, `get_errors`, the role messages, the window manager's pane
messages).

Who hands out tokens: the host, in `GLYPHWIRE_TOKEN` (its shell gets the
root context's, a `spawn_in_pane` child its pane's, a switcher-spawned
shell its own context's); `create_context`'s reply, which a program
passes to its `InputListener` and to a `gw-shell --embed` panel's
environment; and a standalone `gw-shell`, which picks the root token for
the headless `gw-server` it starts. A remote session's connections
(`start_remote` / `--ssh`) are granted the context the session was
seated on by the host itself, so the token never goes to the remote
machine.

The socket is the outer wall: it lives in `$XDG_RUNTIME_DIR`, or a `0700`
`/tmp/glyphwire-<uid>` the host makes (and refuses if it is anyone else's
or open to others), and is `0600` itself (`glyphwire.runtime_dir`). The
askpass, `gw-agent` and zoe sockets follow the same rule.

Within that context, an omitted `layer` means the connection's
**surface**: the root layer, unless it sent `attach_layer` (below). That
is how a program launched inside someone else's panel — `gw-ls` run from
the shell in salacommander's Ctrl+` panel — draws *in the panel* rather
than on the root layer underneath it, with no layer-aware code of its
own. Every client library sends it at connect time from
`GLYPHWIRE_LAYER`, right behind the `attach_context` it sends from
`GLYPHWIRE_CTX` / `GLYPHWIRE_TOKEN`. A connection that never attaches one is unaffected:
omitted still means root.

| Message | Kind | Params | Result | Status |
|---|---|---|---|---|
| *(fresh connection)* | — | — | — | ✅ attached to nothing until it presents a token or creates a context (see Context access) |
| `create_context` | request | `width?, height?, scrollback_rows?, default_scrollback?, window_scrollbar?, title?, behind?` | `{context, token}` | ✅ `behind` (protocol 0.27.0) makes it just under the context on screen in the connection's pane instead of showing it: it is in the pane's stack, so the switcher reaches it, but takes nothing over (under the pane's base when nothing covers that). `default_scrollback` gives it the session root context's scrollback size in place of `scrollback_rows`. Both are what a program turned away from a terminal job's context sends (`GLYPHWIRE_TERMINAL_TTY`, see protocol.md section 2): the reference client does it from `connect`, and a context the program then makes itself takes that one's place, behind as well. `token` is the new context's access token: hand it to your `InputListener` (`attach_context`) and to anything you start that should draw there (`GLYPHWIRE_TOKEN`). `Client.createContext` returns both as a `ContextGrant`. Needs no prior access. Allocates a fresh context (its root layer defaults to the visible context's size), **shows it immediately** (unless `behind`), and retargets the issuing connection onto it — later `layer?`-scoped messages from this connection now draw on the new context, not the shell's. The connection becomes its first **owner**: the context (and everything in it) is culled once every owning connection disconnects, so a full-screen program that dies without `destroy_context` doesn't leave its surface stuck on screen. Icons/images resolve through the root context's catalog, so `draw_icon` names the host registered still work. `window_scrollbar` (default `true`) is whether glyphwire-host draws its always-on right-edge scrollbar for this context — a pure-TUI client whose panes carry their own `scrollbars` passes `false` so the window doesn't show a permanently full, inert bar. With one pane filling the window, such a context also reclaims the bar's gutter, so showing or hiding it emits a `resize` (about one column). Under a pane tree (a window-scope `set_root_split`) there is no window bar and no gutter whatever the flag says, so a context switch or focus move in one pane emits no `resize` and can't reflow the contexts in the other panes; each pane's root draws its own bar instead (see the `scrollbars` property). Toggle it later with `set_window_scrollbar` |
| `destroy_context` | notification | `context` | — | ✅ frees a context and every layer/split/table/image in it; if it was visible, visibility pops to whatever context was under it (the alt-screen auto-restore). **Ownership-checked** like `destroy_layer`: honored only from a connection that owns the context (created it, or `adopt_context`'d it) — a non-owner's call reports `ContextPermissionDenied` and nothing is touched. The root context reports `RootContextImmutable`; an unknown handle `UnknownContext`. An in-process caller bypasses the check |
| `activate_context` | notification | `context` | — | ✅ any context in this connection's own pane (job control: a shell's `fg` raises its job's context), or one it has access to; another pane's without access is `ContextAccessDenied`. Makes `context` the visible one **without** changing which context the issuing connection draws on — a client backgrounds itself by activating the root context (handle `0`) and restores itself by activating its own handle again. Moves the handle to the top of the visibility stack (it's there once, wherever it was). `UnknownContext` for an unknown handle; a no-op if it's already visible |
| `attach_context` | notification | `context, token?` | — | ✅ `token` gives access, unless this connection already has it (or is the window manager); a wrong one is `ContextAccessDenied` and moves nothing. Without one (protocol 0.29.0; refused before) the connection is only **placed** there: what it creates opens in `context`'s pane, but it can't draw on or read `context` and is pushed no events. A remote session's connection may only be placed by a context its own session made. zoe and salacommander start the programs they open files in this way (`GLYPHWIRE_CTX` set, `GLYPHWIRE_TOKEN` not). Retargets the issuing connection onto an *existing* context (`create_context` does this for a new one) — every later `layer?`-scoped message resolves against it, and, for a subscribed connection, the raw input streams it receives now follow that context's visibility. The primitive a paired `InputListener` uses to join the context its `Client` created. Ownership is untouched (attaching isn't adopting). `UnknownContext` for an unknown handle |
| `attach_layer` | notification | `layer?` | — | ✅ declares the issuing connection's **surface**: the layer every later message that omits `layer` resolves to, in place of the context's root. `null` (or the root handle) restores root. Needs no role — like `attach_pane`, saying where you live is not a privilege — and is untouched by ownership: attaching is not adopting, and the layer's creator is still the one who may destroy it. Changing context (`create_context` / `attach_context`) clears it, since a layer handle only means anything inside the context that owns it, and a surface whose layer is destroyed falls back to root rather than failing every later message. `UnknownLayer` for a handle this context doesn't have. What `gw-shell --embed` passes its children as `GLYPHWIRE_LAYER`, so an unmodified client draws into the panel it was launched from |
| `adopt_context` | notification | `context` | — | ✅ needs access first (`ContextAccessDenied` otherwise): adopting takes on a context you were given, it is not a way in. Adds the issuing connection to `context`'s owner set, so it outlives its original creator disconnecting as long as this connection stays up (and this connection may then `destroy_context` it). The context-level mirror of `adopt_layer`. `UnknownContext` for an unknown or root handle |
| `set_context_title` | notification | `title` | — | ✅ names the issuing connection's active context (`core.Context.title`) — what glyphwire-host's context switcher (Super+Tab) lists and `gw-shell`'s `jobs` prints. `create_context`'s `title` sets it at creation. Needs no ownership, so a shell can name the context it inherited. Capped at 128 bytes, cut on a UTF-8 boundary. Every full-screen client sends it right after `create_context`: `salacommander`, `gw-read`, `gwmd`, `gw-view`, `gw-hist`. glyphwire-host shows the focused pane's on-screen context title as the OS window title, `Glyphwire - <title>` (`host/window_title.zig`), so three programs keep it current: `gw-shell` (`gw-shell <cwd>` at the prompt, the command line as typed while one runs, e.g. `sudo htop -d 5`; never when `--embed`ded, since that context belongs to the host program), `zoe` (`zoe <focused buffer's file>`, or its cwd for an unnamed buffer) and `salacommander` (`salacommander <active pane's dir>`), each sending only when the text changed |
| `set_theme` | notification | `name?, theme?` | — | ✅ gives the issuing connection's active context its **own theme** (`core.Context.theme`, `theme_own`): every slot and role reference in its cells resolves against it from then on, and a window-theme change passes it by. `name` picks a built-in (`UnknownTheme` otherwise); `theme` is a whole theme the client resolved itself — `{name?, dark?, panel_style?, slots?: [color×24], roles?: {name: color}}`, laid over `default`, a slot being a fixed colour (a reference is `InvalidColor`) and a role any of the three colour forms (see Theme below). Neither: back to the window theme. No ownership needed, like a title. What `zoe`, salacommander, gw-read, gw-shell and gwmd send when their own config names a `theme`, zoe's `:theme` and gwmd's `--theme` / `t` picker |
| `set_divider_style` | notification | `style?, chars?` | — | ✅ how glyphwire-host draws the bands of the issuing connection's active context's **own** split tree (`core.Context.divider_style`). By default those follow `host.conf.lua`'s `pane_divider_style` / `pane_divider_chars`, the same as the bands between panes; this overrides them for this context alone and never touches the pane bands. `style` is a preset: `"single"`, `"heavy"`, `"double"` or `"block"` (`UnknownDividerStyle` otherwise). `chars` is `{h?, v?, cross?, t_down?, t_up?, t_left?, t_right?, tl?, tr?, bl?, br?}`, each exactly one cell wide (`InvalidDividerChar` otherwise), laid over the preset, or over the host's style when `style` is absent; over `block` the rest come from `single`. Replaces any earlier override wholesale, and neither param goes back to the host's style. A bad value leaves the setting unchanged. Glyph bands are drawn in the context theme's `divider` role on its `bg`, with junctions where bands meet; `block` is a solid band in `divider`. No ownership needed, like a theme. What `zoe` and salacommander send when their own config sets `divider_style` / `divider_chars` |
| `get_theme` | request | — | `{name, dark, panel_style, own, slots, roles}` | ✅ the active context's theme as the host resolves it — the window's, or the one the context set (`own`). Every slot as RGBA, every role as `{slot}`, `{role}` or RGBA. A client needs it only for what it can't send as a reference: `panel_style` (the popup nine-patch, which can't be recoloured) and colours it blends itself (gw-grep's dimmed context rows) |
| `list_contexts` | request | — | `{current, contexts: [{context, title, visible, shell, pid}], moved_out}` | ✅ the issuing connection's **own pane's** context stack, top (on screen) first; `visible` is true for the first entry only, `title` is empty for a context nobody named. `current` is the connection's own active context — the one thing a client that *inherited* its context (a shell) can't otherwise learn about itself. Never reveals other panes. `gw-shell` reads it on each `context` notification while a context-owning child runs: its own context back on top means the child was switched away from, so it returns to the prompt with the child as a background job. `shell` (protocol 0.9.0; absent = false) marks a context that belongs to a shell: the pane's base, or one glyphwire-host made for a shell its context switcher spawned (`core.Context.spawned_shell`, `Session.isShellContext`). Switching to a sibling shell and back leaves a plain child like `claude` running in the foreground of the shell that started it. `pid` (protocol 0.29.0; absent = null) is the process that made the context with `create_context`: null for one the host made, when it isn't known, and when it runs on another machine than the connection asking (`gw-agent` reports remote clients' own ids, which only that session's programs are told). gw-shell takes a context for its child's screen only when that process belongs to the child, by `/proc` (`shell/jobproc.zig`), so nothing else that comes up in the pane is mistaken for it. `moved_out` (protocol 0.20.0; absent = empty) lists the contexts the window manager moved out of this pane (`move_context`, `join_pane`) that still live, by handle only, never where they went: gw-shell waiting on a job whose screen is in it puts the job in the background (`shell/jobstack.zig`) instead of waiting on a program it can no longer show |
| `set_window_scrollbar` | notification | `visible` | — | ✅ turns glyphwire-host's always-on right-edge scrollbar on or off for the issuing connection's active context — the runtime counterpart of `create_context`'s `window_scrollbar`. Changes nothing else; the host picks it up on its next repaint |
| `set_caret_layer` | notification | `layer?` | — | ✅ points glyphwire-host's blinking caret at a `create_layer` layer for the issuing connection's active context, instead of the root layer's live cursor (`core.Context.caret_layer`). `null` restores the root cursor. The host positions the caret through that layer's pane bounds, viewport and scroll offset, honours the layer's own DECTCEM cursor-hide, and hides it while the pane is scrolled back into its own history or the cursor is outside the visible viewport. An unknown or root handle reports `UnknownLayer` and leaves the setting unchanged; destroying the tracked layer clears it. For a multi-pane client (`gmux`) whose focused pane is a non-root layer fed by that pane's PTY — re-sent on every focus change |
| `set_caret_visible` | notification | `visible` | — | ✅ shows or hides glyphwire-host's caret for the issuing connection's active context (`core.Context.caret_visible`, default `true`), whichever layer it tracks (root cursor or `set_caret_layer`'s). For a program with no text insertion point — `gw-read` and `gwmd` send `false` right after `create_context`. Deliberately separate from a layer's DECTCEM cursor-hide (`ESC [ ? 25 l`): that flag belongs to whatever PTY program is writing the layer and `ESC [ ! p` resets it, while this one only changes on this message. Either one hides the caret. Batchable |
| `set_caret_shape` | notification | `shape?` | — | ✅ sets the shape glyphwire-host draws its caret in for the issuing connection's active context (`core.Context.caret_shape`): `"line"` (a thin bar at the cell's left edge), `"block"`, `"box"` or `"underline"` — the same names `host.conf.lua`'s `cursor_shape` takes. `null` or an absent `shape` goes back to the shape the host is configured with (the default). An unknown name is a parse error and leaves the setting unchanged. `block` fills the cell without redrawing the character in it (the host caret is a plain rect over the layer), so a modal editor that wants an inverted block draws it itself and hides the host caret; what the host caret is good for is `"line"` in insert mode. Changing it restarts the blink phase so the new shape shows solid. Overridden to `box` while the host's window has no keyboard focus (see `focus`). Batchable |

Raw input events (`key`, `text`, `mouse_button`, `mouse_move`) are
delivered **only to connections whose current context is the visible
one** — a backgrounded full-screen editor stops receiving keystrokes
meant for the shell that's now on screen, and vice versa. `copy_request`
is gated the same way: it is not raw input, but it is the direct answer
to one keystroke and exactly one program should answer it, so it goes to
the one on screen rather than to every `"clipboard"` subscriber (whose
`set_clipboard` replies would otherwise overwrite each other at random).
`paste` is gated too: it is typed input in all but name, and fanned out a
path pasted into a shell pane also landed in the zoe buffer beside it.
`layout`, `scroll`, `scroll_offset` and `terminal_reply` are delivered
only to connections whose current context is the one the layer belongs to
(visible or not; for `terminal_reply`, the context whose text carried the
query, so htop's `CSI 6n` answer isn't typed into another pane's program):
layer handles are per-context, so two zoes in two panes both own layer 1,
and a pooled `layout` used to make each apply the other's bounds
(`Server.broadcastIn`). Every other server→client event (`resize`,
`shutdown`, `selection`, `context`, …) still fans out to all
subscribers regardless, so a backgrounded client can keep its panes
current for when it's shown again.

## Theme

Colours on the wire take three forms: `{r,g,b,a?}`, a **palette slot**
`{"slot": 0-23, "a"?}`, or a **theme role** `{"role": "keyword", "a"?}`.
A slot or role is stored in the cell as a reference and resolved by
glyphwire-host against the cell's **context's theme** every time the
layer is drawn (the batch cache is keyed on `Context.theme_gen`), so a
theme switch recolours everything already on screen, scrollback
included. `a` multiplies into the theme colour's alpha.

- **Slots** are the 8 ANSI hues × dim (0–7) / normal (8–15) / bright
  (16–23), named `red` / `dim_red` / `bright_red` etc. SGR colours *are*
  slots: `30`–`37` → 8–15, `90`–`97` and bold → 16–23, `2` dim → 0–7 (dim
  of the default fg is the `fg_dim` role), `38;5;0`–`15` → 8–23; only 256
  indices 16+ and truecolor stay fixed. Inverse over the transparent
  default background inks with the `bg` role.
- **Roles** are the well-known names every program shares — `fg`, `bg`,
  `dir`, `heading1`, `code_bg`, `table_header_bg`, `popup_border`,
  `keyword`, … (the full list is protocol.md §4.10 and
  `core.theme.Role`). Each resolves to a slot, a fixed colour, or another
  role. Unstyled text is `role(fg)`; a table header without `header_fg`
  is `role(table_header)`.

The **window theme** comes from `theme.lua` in the config directory
(`config = { theme = "nord" }`, a theme table, and `themes = { ... }`),
read by glyphwire-host at startup and copied into every context. A
program whose own config names a `theme` (`zoe.conf.lua`,
`salacommander.conf.lua`, `read.conf.lua`, `shell.conf.lua`'s
`theme(...)`) sends `set_theme` for its context; one that draws inline
into another's context (gw-ls, gw-grep) takes that context's theme.
glyphwire-host's **theme switcher** (Super+F10, `host.conf.lua`'s
`theme_switcher_key`; `host/theme_switcher.zig`) changes the window theme
for the session: every built-in and `theme.lua` theme, previewed as the
selection moves, Escape puts the old one back, nothing written to
`theme.lua`. Followers get a `theme` notification (see Input). It and the
context switcher (Super+Tab) are host-drawn `modal_list` dialogs in the
window theme's `panel_style` nine-patch with `Shadow.dialog`.

So is the **command palette** (Super+Shift+P, `command_palette_key`;
`host/command_palette.zig`), which runs the host's own commands
(`host/commands.zig`: pane dimming, theme, context switcher, fullscreen,
font size). Host-only: nothing on the wire lists or adds to them.

The **context switcher** (`host/switcher.zig`) lists the focused pane's
stack, then a pinned `+ new shell` row (or `n`): `App.spawnShell` makes a
context in that pane (`Server.createShellContext`, owned by no connection,
the base's scrollback, flagged `spawned_shell`) and starts
`gw-shell --context <n>` on it through `PaneProcs.spawnShell`, in the
directory of the topmost shell in the pane whose process the host started
(`/proc/<pid>/cwd`). The shell attaches both its connections to that
context explicitly, since another may be on screen by the time it
connects. When it exits, `PaneProcs.pump` destroys the context
(`Server.destroyShellContext`). A pane whose own program has exited stays
open while anything is left above its base (`PaneProcs.paneHeld`; the root
pane through `App.update`), and its dead base is left out of the list. A
`gw-shell` that is told `exit` with background programs that have screens
of their own keeps them running (`lingerForScreenJobs`): it hangs up the
rest, retitles its context `gw-shell (exited)`, brings the newest program
up if its own screen was showing, and stays alive only to hold their PTYs
until they exit.
Built-ins: `default`, `xterm` (`default` with xterm's fixed ANSI colours
in the slots), and the editor themes (`one-dark`, `nord`, `dracula`,
`catppuccin-*`, `solarized-*`, `github-*`, …). A built-in is specified as
a 15-colour palette and the 24 slots and every role are derived from it
(`core.theme.derive`), then the spec's own pairs laid over.

Unknown slot / role in a colour: `InvalidColor` / `UnknownColorRole`.
`get_cells` reports a referenced colour as the reference **plus** the
RGBA it resolves to (`{"r":..,"g":..,"b":..,"a":..,"role":"keyword"}`).

## Layer

| Message | Kind | Params | Result | Status |
|---|---|---|---|---|
| `create_layer` | request | `width?, height?, scrollback_rows` | layer handle | ✅ always parented to the root layer (no `parent`/`context` params — a layer goes in the issuing connection's context, and nothing needs deeper nesting yet); `width`/`height` default to the root layer's own size; a `0` is clamped to 1, as `set_property "size"` does, and a side past 65,536, more than 8,388,608 scrollback rows or more than 256M cells (`width × (height + scrollback_rows)`) fails as `LayerTooLarge`. The connection that issues this becomes the layer's first **owner**: the layer is culled once every owning connection has disconnected, so a program that dies without `destroy_layer` doesn't leave its content stuck on the host |
| `destroy_layer` | notification | `layer` | — | ✅ frees the layer and drops it from compositing; the root layer (handle 0, i.e. an omitted `layer` elsewhere) can't be destroyed this way — an unknown or root handle both just report `UnknownLayer`. **Ownership-checked:** honored only from a connection that owns the layer (created it, or `adopt_layer`'d it); a non-owner's call reports `LayerPermissionDenied` and the layer is untouched. An in-process caller (glyphwire-host, headless `server/main.zig`) owns nothing and bypasses the check |
| `adopt_layer` | notification | `layer` | — | ✅ adds the issuing connection to `layer`'s owner set, so the layer outlives its original creator disconnecting as long as this connection stays up, and this connection may then `destroy_layer` it. Errors `UnknownLayer` for an unknown or root handle; a no-op for an in-process caller. For handing ongoing responsibility for a layer from one process to another |
| `get_property` | request | `layer?, property` | property value | ✅ (`cursor`, `revision`, `position`, `cell_position`, `size`, `viewport`, `scroll`, `scroll_offset`, `scrollbars`, `content_extent`, `scroll_mode`, `background`, `shadow`, `visibility`, `opacity`, `pty_mode`, `mouse_select`, `mouse_report`, `resize_edge`, `reflow`, `profile`) |
| `set_property` | notification | `layer?, property, value` | — | ✅ (`cursor`, `position`, `cell_position`, `size`, `viewport`, `scroll_offset`, `scrollbars`, `content_extent`, `scroll_mode`, `background`, `shadow`, `visibility`, `opacity`, `pty_mode`, `mouse_select`, `mouse_report`, `resize_edge`, `reflow`) — a write to a get-only property, or to `size`/`visibility`/`opacity` on the root layer, reports `ReadOnlyProperty`; `content_extent` on a `scroll_mode: "host"` layer reports `WrongScrollMode` |
| `raise_layer` | notification | `layer, above?` | — | ✅ moves `layer` up the compositing order: directly above `above`, or to the very top when omitted. Creation order is only the *initial* stacking, so this is what puts a completion popup created early back over a sidebar created later. The root layer is never in the order (it is always the bottom of the stack), so naming it as either handle reports `UnknownLayer`, same as `destroy_layer`. Raising a layer above itself is a no-op, not an error; a rejected restack leaves the order exactly as it was |
| `lower_layer` | notification | `layer, below?` | — | ✅ the mirror of `raise_layer` — directly below `below`, or all the way to the bottom when omitted |
| `get_cells` | request | `layer?, view_offset?` | full row-major cell snapshot (`cols, rows, revision, cells`) | ✅ each cell also reports `fg_icon?` (an icon composited *over* the background — `draw_icon`'s `foreground: true`, and every table body icon; same shape as `bg_icon`), `metadata_id?` (see Metadata below), `focus` (whether the cell is its metadata span's focus cell — see `tag_metadata` / `find_metadata`), `wide?`, and `underline?`/`underline_color?` alongside `bg`/`bg_image`/`bg_icon` — just the id/handle, not the resolved JSON, same "handle, not content" treatment `bg_image`/`bg_icon` give image/icon handles. `underline` is the style name (absent for the common `"none"`) and `underline_color` is absent when the line follows the cell's `fg`; unlike `scale`, they *are* exposed here, because a diagnostic mark is something a test or `gw-probe` has no other way to read back. `strikethrough` is `true` on a struck cell and absent otherwise. `wide` is `"lead"` on the left cell of a 2-cell East Asian wide character (it holds the grapheme in `g`), `"spacer"` on its blank right neighbour (empty `g`, but it carries the lead's `bg`/`metadata_id` so a background spans the pair and a hit-test on either half resolves the same), and absent for an ordinary 1-cell character. The server computes width from Unicode East Asian Width (`W`/`F` wide, `A` treated as narrow) — `write_text` itself is unchanged. `view_offset` (default 0 = the live viewport) reads that many rows of scrollback above the live viewport, so a client can snapshot exactly what's on screen while the host is scrolled back |
| `scroll_view` | request | `layer?, offset?, delta?` | `{offset, max}` | ✅ moves the layer's scrollback view offset (`offset` absolute rows, then `+delta`), clamped to `0..max` (`= history_len`); returns the result. Passing neither `offset` nor `delta` is a pure query. Also broadcasts a `scroll` notification (see Input) to other subscribers. This is how a client scrolls the host's view — glyphwire-shell's browse cursor drives it when it walks past the top of the window; the host's own mouse wheel / scrollbar move the same state in-process |

Every message above whose params include `layer?` defaults to the root
layer when omitted, same convention `row?`/`col?` already use for "at the
cursor". `write_text`/`insert_cells`/
`delete_cells`/`clear`/`draw_image`/`draw_icon` (below) all
accept the same optional `layer` param too.

**Property names** (the `property` argument to `get_property`/`set_property` —
one generic mechanism rather than a bespoke get/set pair
per property):

| Property | Meaning | Status |
|---|---|---|
| `cursor` | `{row, col}` | ✅ |
| `revision` | `{revision}` — get-only, bumped once per `write_text` call | ✅ |
| `size` | `{cols, rows}` — this is what answers "get window size" for the **root** layer, since a Context's base size **is** its root layer's default size; get-only there (a client reads it, or subscribes to `resize` below, but the host owns the window size). **Settable on a `create_layer` layer**: a TUI that splits the window into a sidebar and a buffer pane has to reflow both when a `resize` arrives, and destroying and recreating the layers would throw away their handles, tables and content. The resize is bottom-anchored like every other (see below), a zero `cols`/`rows` is clamped to 1 rather than rejected (an oversize one fails as `LayerTooLarge`, see `create_layer`), and setting it also stops the layer tracking the context's base size — a client that picks its own size has taken over the layout | ✅ |
| `position` | `{x, y}`, pixel-precise, relative to the layer's parent (the root layer for every `create_layer`-made layer today) | ✅ |
| `cell_position` | `{row, col}` — the same placement as `position` but in whole grid cells, resolved server-side against the session's cell metrics. A TUI lays itself out on the cell grid, and unlike a client that reads `get_cell_metrics` and multiplies once, a layer placed this way is *sticky*: the server re-derives its pixel position when the cell size changes (a Ctrl+`+` / Ctrl+`-` font step), so a sidebar keeps its column instead of drifting half a cell off. Setting `position` in pixels un-sticks it again — pixel placement is the primitive, this is the convenience on top. The getter always has an answer: the cell that was set for a cell-placed layer, else the cell the layer's top-left corner lands in | ✅ |
| `viewport` | `{cols, rows}` — how much of the layer's **content grid** the host draws. Zero on an axis means the whole grid on that axis, which is the default and what every layer did before viewports existed, so the concept costs nothing until a client asks for it. This is what makes a pane distinct from its content: a file tree with 500 entries and a longest name of 90 columns is a 90×500 layer (`size`) shown through a 30×40 viewport, and the host scrolls the window over it — no wire round trip in the middle of a mouse wheel. Clamped to the content, so there is no scrolling into blank space. A layer inside a split tree has this set for it by the layout | ✅ |
| `scroll_offset` | `{row, col}` — where the `viewport` sits within the content grid, clamped server-side to `size - viewport` on each axis (or `content_extent - viewport` on a self-scrolling pane, see below). Get also returns `max_row`/`max_col`. This is the layer's scroll position, and the host moves it directly on a wheel tick or a scrollbar drag (broadcasting `scroll_offset`, below) rather than asking the client to. Distinct from `scroll`, which is the terminal-style *scrollback ring* view: the two compose, `scroll` picking which rows are live and `scroll_offset` the window over them. A layer created with `scrollback_rows: 0` — every pane in a TUI — only ever uses this one | ✅ |
| `scrollbars` | `{vertical, horizontal}` — which bars the host draws inside this layer's own bounds, opt-in per axis. Get returns the two flags plus `row`/`col` and `max_row`/`max_col`, i.e. everything needed to draw or interpret a bar; the four derived fields are ignored on a set. Opt-in rather than automatic because a statusline or a popup can easily have content wider than its pane and should still not sprout a bar. A bar is also skipped on an axis with nothing to scroll. On a **terminal-style layer** — viewport exactly its content grid, output scrolling off the top into a `scrollback_rows` ring — the vertical bar shows that *ring* instead, since such a layer has no viewport slack at all: the thumb sits at the bottom when the view is live and at the top when it is scrolled fully back, and dragging or paging it moves `scroll_view` rather than `scroll_offset` (the wheel already did). That is what gives `gw-shell --embed`'s panel a working bar for the same reason the window's own bar serves the root layer. A context's **root** layer gets its bar too, but only where the window's bar isn't already showing that root: under a pane tree, which is every `gmux` pane, or in a context with `window_scrollbar` off, and not while a full-screen program owns the screen. gw-shell turns the vertical one on for its root surface, which is what gives a `gmux` pane its bar. The thumb's length is the visible fraction of the **effective** content — `viewport + max_row` (or `_col`), so a self-scrolling pane's virtual `content_extent` drives it, not the viewport-sized real grid. A layer's bars composite **with the layer**, straight after its own cells, so a layer later in `layer_order` covers them the way it covers that layer's content (they used to be a final pass over everything, which drew gw-read's page bars over the OCR dialog floating above it). Distinct from the window's own right-edge scrollbar, which is the root layer's scrollback and is opt-out per context (`create_context` / `set_window_scrollbar`) | ✅ |
| `scroll_mode` | `{mode}` — `"host"` (default) or `"client"`: which of the two **viewport** scroll models the layer uses. **host**: the content grid holds the whole content and the host slides `viewport` over it; `scroll_offset` moves the real window; `content_extent` is refused with `WrongScrollMode`. **client**: the program redraws its visible rows itself and reports the whole size as `content_extent`; `scroll_offset` is a virtual position the host only reports back, and the real grid never moves. Switching resets both offsets and drops any `content_extent`. Both are distinct from the root layer's terminal **scrollback** (`scroll` / `scroll_view` / `view_offset`), a ring of rows that scrolled off the top. The model used to be implied by whether `content_extent` was set, which silently froze a host-scrolled picture (gw-read's pan) the moment a client set one; an unknown mode reports `InvalidScrollMode` | ✅ |
| `background` | `{color?}` — the colour every transparent cell of the layer composites as, painted by the host under the whole viewport; omit `color` to clear it (the default: unwritten cells show what is behind the layer). What makes a panel, a status bar or the rows past the end of a list opaque without writing spaces into them | ✅ |
| `content_extent` | `{cols, rows}` — a **virtual** content size for a pane that scrolls *itself* (`scroll_mode: "client"` only): a TUI editor's buffer, whose real cell grid is only viewport-sized (a full grid for a large file would be hundreds of megabytes) so it redraws its visible rows on every scroll rather than letting the host slide a viewport over a big grid. Setting this tells the host how big the whole content really is, so it draws a proportional scrollbar and turns a wheel tick or thumb drag over the pane into a `scroll_offset` broadcast the client then obeys and redraws against — on such a layer `scroll_offset` moves this virtual position, and the real (viewport-sized) grid never moves. `{0, 0}` clears it (the layer stays client-scrolled, over its real grid). Get reports the effective content size: the virtual one if set, else the real `size`. `zoe`'s buffer pane sets it from the file's line count. A layer whose slack is all sideways (an extent wider than the viewport but no taller, like a one-row tab strip) takes a plain wheel as horizontal scroll, the same as Shift+wheel, since it has no other way to go; zoe's and salacommander's tab strips rely on this | ✅ |
| `pty_mode` | `{enabled}` (bool, default `false`) — whether this layer **keeps** its escape-sequence machine, alternate-charset designation and SGR colour "pen" across `write_text` calls instead of resetting them at each call boundary (the default, see `write_text` below). A pane fed one PTY child's byte stream wants it on: a `CSI` sequence a `read()` split across two chunks then finishes parsing on the next `write_text` instead of drawing its tail as literal text, and an `ESC [ 31 m` stays in effect until the program resets it. Off by default because the shell's prompt path interleaves its own writes with a mirrored program's on the same layer, where the call-scoped reset is what stops an interrupted colour or half-open OSC from poisoning the prompt. Setting it — to **either** value — also clears that transient state, so a client re-sends `pty_mode` after a foreground program exits as a clean re-arm. `gmux` sets it on every pane; `glyphwire-shell` sets it on the root layer around a foreground command | ✅ |
| `mouse_select` | `{enabled}` (bool, default `false`) — whether glyphwire-host may start one of **its own** mouse text selections (drag to select, Ctrl+Shift+C to copy) on this layer. Only consulted on a context a client owns (`create_context`): the host's own root/shell context selects everywhere, as a terminal does. On a client-owned context the host stands down by default and forwards the press as a `mouse_button` event instead, because a client drawing its own panes is listening for exactly that and a selection drawn over its content would fight it — a click in a `salacommander` file pane moves that pane's cursor. A layer holding **terminal output** is the exception: `salacommander` sets this on its Ctrl+` `gw-shell --embed` panel, so a command's output there can be dragged over and copied while clicks in the file panes stay the client's. The host decides at press time, so an in-flight drag isn't affected by a later change | ✅ |
| `mouse_report` | `{enabled}` (bool, default `false`) — the program whose output this layer shows has turned on xterm mouse reporting (`?1000` / `?1002` / `?1003`). glyphwire-shell sets it on the layer its pty child draws to (root, or its `--embed` panel layer) as the child flips those modes, and clears it when the child exits or is backgrounded. While set, glyphwire-host doesn't select on the layer: presses, drags and releases go out raw as `mouse_button` / `mouse_move`, and the wheel goes out as `wheel_up` / `wheel_down` press+release pairs (one per notch, addressed to the pane under the pointer whether or not it has focus -- `Server.reportWheelTapIn`) instead of scrolling the scrollback. **Shift** overrides it for both, xterm's convention for selecting text out of a mouse-mode program, and a Shift+click isn't forwarded. The opposite of `mouse_select`: that is a client-owned context opting a layer *in* to host selection, this is a terminal layer's program opting *out* | ✅ |
| `shadow` | `{shadow: {x?, y?, blur?, radius?, spread?, color?}}`, or no `shadow` to remove it (the default) — a soft drop shadow glyphwire-host draws directly **under the layer**: a rounded rect the size of the layer's visible bounds, moved by `x`/`y`, grown on every side by `spread` (negative shrinks), with corner `radius`, blurred by `blur`, all in pixels, filled with `color` (default black at alpha 128; its alpha is the darkest point). Omitted fields default to 0. `blur` and `radius` clamp to 64. It follows the layer as it moves, resizes, fades (`opacity`) and hides, is not part of the layer's bounds (it never takes a click) and never covers the layer's own content. See the Shadow section below | ✅ |
| `selection_flow` | `{mode?, cols?, col?}` — which way a selection on this layer **reads**. `mode` `"horizontal"` (the default, and what an omitted `mode` sets) is the ordinary terminal stream: along a row, then down to the next. `"vertical_rl"` is vertical CJK text set in columns: top to bottom inside a column, columns right to left — gw-read's vertical OCR panel. A vertical layer's columns are a fixed grid the client describes: each `cols` cells wide (default 2, one wide character; `2 * scaledPitch` for scaled text), the first starting at cell column `col` (default 0; past a panel's border and pad), so a point's column is `(col - origin) / cols` and cells left of the origin belong to none. A selection is still two points (`set_selection`, or a drag); the flow only changes what lies **between** them. Covered: every column strictly between the two ends, the start's column from its row down, the end's column from the top down to its row. That is always one contiguous run of cells on any row, so the tint is drawn exactly as before. Copied text reads each column top to bottom, right to left, one line per column; blanks (a short last column), spacers, unselectable cells and the rows under a scaled glyph contribute nothing. An unknown `mode` is `InvalidSelectionFlow`. `get_property` answers `{mode, cols, col}` | ✅ |
| `resize_edge` | `{edge?}` — `"top"`, `"bottom"`, `"left"`, `"right"` or `"none"` (the default, and what an omitted `edge` sets): the edge of a **floating** layer the user may drag to resize it. Split dividers already resize the layers inside a split tree, but a layer that floats over one — the Ctrl+` `gw-shell --embed` panel docked along an edge of zoe and salacommander — has nothing on its other side to put a divider against. The edge named is the one that moves: a bottom-docked panel drags its `top`, a left-docked one its `right`. glyphwire-host draws a thin band over the outermost pixels of the layer's edge row or column (drawn with the layer, so a popup over it covers the band too), grabs a press within a few pixels of it ahead of the layer's own cells and of anything under it, and drags it with the same ghost preview a split divider gets. `right` is the exception to "inside the layer": the layer's right column is where its vertical scrollbar sits, so that band is drawn just outside the layer and grabs only outward, leaving the scrollbar usable. **The host does not resize the layer.** On release it sends `layer_resize` (below) with the size the user asked for, floored at one cell on the dragged axis, and the client applies it — clamping it to whatever has to stay visible around the layer and keeping it for the next window resize, because placing a floating layer is the client's own arithmetic. An unknown `edge` is `InvalidResizeEdge`. `get_property` answers `{edge}` | ✅ |
| `reflow` | `{enabled, row?}` (default off, no floor): whether a **width** change rewraps this layer's text instead of clipping each row. On, the layer's rows are read back as logical lines (a row VT autowrap soft-wrapped, see `write_text`'s `line_join`, joined to the row below it), and each line is laid out again at the new width: narrowing wraps a long line onto more rows, widening joins them back up, a wide character that would straddle the new edge moves to the next row whole, and the cursor follows the cell it was on (staying in the pending-wrap spot when it lands at the end of a full row). Nothing is lost but what overflows the scrollback. Some rows are not text and are kept as one row each, clipped or padded exactly as without reflow: rows under a **table** or an **outline**, all of them, scrollback included (placed by row and hit-tested by column; their pins move with the rewrap, and each is then **repainted from its own data**, so a column narrowed off the edge comes back when the layer widens again), rows holding **scaled text** or an **image or icon background**, and the **floor** (`row`, a viewport row) and everything below it. The floor is for a client that redraws part of the layer itself after a resize: glyphwire-shell pins it to its prompt's top row, so the prompt isn't rewrapped first (and left showing under the redraw), and reads it back afterwards to learn where the prompt went. Like a table it is **pinned to its content** as output scrolls; a set without `row` clears it. Placement starts from the bottom-anchored resize below: rows the rewrap adds push the content's last row down into the blank rows under it before anything scrolls into history, and rows it removes pull history back down, so a screen stays as full as it was. A height-only change behaves as it does without reflow. Off by default: a client that redraws its whole UI on a `resize` would only see its old frame rewrapped first. glyphwire-shell turns it on for its surface (root or `--embed` panel), which covers gmux panes. `get_property` answers `{enabled, row}`, `row` null for no floor or one that has scrolled off the top | ✅ |
| `clip` | clip rect | 🔶 |
| `scroll` | `{offset, max}` — how far the on-screen view is scrolled back into this layer's cell-grid scrollback ring (`offset` rows above the live tail, out of `max` = `history_len` retained). Get-only through `get_property`; move it with `scroll_view` (above), which also broadcasts a `scroll` notification. `offset == 0` is the live tail | ✅ |
| `visibility` | `{visible}` — whether glyphwire-host composites this layer at all. A hidden layer keeps every cell, table and metadata id it had; the renderer just skips it (and keeps its cached quad batch, so showing it again costs no rebuild). That's what a toggled sidebar wants — `destroy_layer` plus a rebuild loses the tree's scroll position and its metadata ids for nothing. Non-root only: hiding the root layer would blank the session with no wire path back, the same reason `destroy_layer` refuses it, so root reports `ReadOnlyProperty` | ✅ |
| `opacity` | `{value}` — how opaque glyphwire-host composites this layer, `0.0`..`1.0`, default `1.0`. The factor multiplies the alpha of everything the layer contributes: background fills, text, icons and image cells alike, so the whole layer fades as one and what is behind it shows through. Distinct from `visibility`, which is the all-or-nothing form — a hidden layer contributes no quads at all, while a layer at `0.5` still occupies its bounds and still takes the mouse; that is the difference between "get this panel out of the way" and "let me see through it" (`gw-read`'s OCR dialog uses both, on `\` and on a held `z`). Out-of-range values are clamped rather than rejected, and a `NaN` is taken as `1.0`, so a client computing a fade cannot accidentally lose its layer. Non-root only, the same reason `visibility` is: a root faded to `0` would blank the session with no wire path back, so root reports `ReadOnlyProperty`. **Renderer note:** the factor is baked into the cached vertex colours of the coloured batches at build time (a change bumps the layer's render generation, which invalidates them) and applied to the textured ones through the texture shader's `tint` uniform, which has no per-vertex colour channel to bake into | ✅ |
| `profile` | `{active, fps, skips_per_sec, phases: [{name, avg_ms, p95_ms, max_ms}], counters: [{name, per_frame}]}` — **get-only, host-wide** (carries no `layer`; an omitted `layer` is fine). glyphwire-host's frame-timing profiler, refreshed each loop iteration while `host.conf.lua`'s `profile` is on. `active` is `false` and every other field zero when the host isn't profiling. Every number is averaged over the last `profile_window_ms` (default 1s) and republished — an FPS-counter-style bucket, not a lifetime average. `phases` are `frame` (whole-iteration wall period), `wait` (event-loop block), `update`, `redraw_check`, `sync_batches`, `draw`, `present`; `counters` (`per_frame` = windowed mean per composited frame) are `layers_rebuilt`, `draw_calls`, `quads`. Meant for `gw-probe`; the host also has an on-screen HUD (Ctrl+Alt+Shift+P) and an optional periodic `std.log` summary | ✅ |

Live size changes arrive separately as a `resize` event (see Input
below) rather than requiring the client to poll `get_property(layer,
"size")` — polling still works, but a glyphwire-aware program that cares
about resizes should subscribe instead. The `scroll` offset has the same
poll-vs-subscribe split: a `scroll` notification fires whenever it moves
(from `scroll_view` or the host's wheel/scrollbar).

When the host window is resized, the root layer (and every
`create_layer` layer made with no explicit size, which had been
mirroring the root's dimensions) is resized with it. Content is
**anchored to the bottom row**: growing the height pulls previously
scrolled-off rows back down out of scrollback into the taller viewport
(blank filler at the top only once scrollback is exhausted); shrinking
pushes the top rows up into scrollback rather than discarding them, so a
later grow restores them — only rows overflowing the layer's
`height + scrollback_rows` capacity are evicted, oldest first. Width
changes clip or blank-pad each row on the right with no reflow, unless
the layer has `reflow` on (see Property names), when its text is rewrapped
to the new width instead. A layer
created at an explicit size (a notification popup, etc.) keeps its size.

The **cursor moves with the content**, by the same height delta, and is
then clamped into the new viewport — it is not merely clamped in place.
So a client that reads `get_cursor` after a resize (glyphwire-shell, to
decide where its next prompt goes) finds it on the row it was on before,
not on whatever retained output has since slid under that row index.
A **view scrolled back** into scrollback (`scroll`) stays on the row at
its top the same way, through a height change or a `reflow` rewrap; a
view at the live tail stays at the tail.

## Splits

A split tree is the host's answer to "where do the panes go". A client
describes the arrangement once; the host computes every layer's bounds
from it, keeps them correct across a window resize, and owns the divider
drag — so a TUI doesn't re-implement pane maths, and two of them behave
the same way. That is why this is server-side.

The tree lays out over the whole context. The **root layer is never a
split child**: it's the shell's scrollback, drawn underneath at a fixed
origin, and a full-screen program's panes simply cover it — the
alt-screen story without needing `create_context`.

The same messages arrange the window's **panes** (see Panes below) when
they carry `scope: "window"`; the default, `scope: "context"`, is the
context's layer tree described here. Window scope needs the
window-manager role (`NotWindowManager`), takes `pane` where context
scope takes `layer`, and is reported with `pane_layout` and per-program
`resize`s rather than `layout`. Each tree has its own split handles, so
split 1 can exist in both and `scope` says which one a message means; an
unknown `scope` reports `InvalidSplitScope` (protocol 0.23.0, which
folded the seven `*_pane_split` / `move_pane_divider` messages into these).
In Zig every split call takes a trailing `SplitOpts` (`.{}` or
`.{ .scope = .window }`), and `createSplit` a `CreateSplitOpts` that also
carries `resizable`.

| Message | Kind | Params | Result | Status |
|---|---|---|---|---|
| `create_split` | request | `scope?`, `axis` (`"row"` — children left to right, vertical dividers; `"column"` — top to bottom, horizontal dividers), `resizable?` | `{split}` | ✅ an unknown axis reports `InvalidSplitAxis`. A fresh split draws and lays out nothing until it has children *and* is reached from `set_root_split`. `resizable` (default `true`) is whether the user may drag this split's dividers — `false` reserves **no** gap between the children (the row/column returns to content), draws no grab band, and makes `move_divider` a no-op, which is what a structural split like an editor's buffer-area-over-command-line wants |
| `destroy_split` | notification | `scope?`, `split` | — | ✅ frees the container; its children (layers or panes, and nested splits) are **not** destroyed — a layer outlives the pane it sat in. Destroying the root split clears the root, dropping the layout back to hand-positioned layers |
| `set_split_children` | notification | `scope?`, `split, children: [{layer? \| pane? \| split?, weight? \| fixed?}]` | — | ✅ replaces the child list wholesale (one message rather than insert/remove/reorder: a client rebuilding an arrangement always knows the whole new list). Each entry names exactly one of the scope's leaf (`layer` in context scope, `pane` in window scope) or `split` — two, none, or the other scope's leaf reports `InvalidSplitChild` — and at most one of `weight` (a share of what's left) or `fixed` (exactly that many cells along the split's axis), defaulting to `weight: 1`. **`fixed` children are measured first and `weight` children share the remainder**, which is what lets a one-row statusline sit beside a pane that takes "the rest" without the client recomputing a fraction on every resize. The last weighted child absorbs the rounding remainder so the children plus dividers fill the split exactly |
| `replace_split_child` | notification | `scope?`, `split, index, child: {layer? \| pane? \| split?, weight? \| fixed?}` | — | ✅ puts `child` in slot `index` and touches nothing else in the list. Omit both `weight` and `fixed` to **keep the slot's current size** — including whatever a drag made of it — which is what splitting or closing one pane wants: re-sending the list with `set_split_children` would reset every divider the user dragged. Same target rule as `set_split_children` (`InvalidSplitChild`); an `index` past the end reports `SplitChildOutOfRange` |
| `get_split` | request | `scope?`, `split` | `{axis, resizable, children: [{layer? \| pane? \| split?, weight? \| fixed?, extent}]}` | ✅ the split as the host holds it now. Each child has exactly one target and one size; `weight` reflects any `move_divider` since the client set it, so this is how a client persists a dragged layout. `extent` is the cells the child took along the axis at the last layout (0 before the split was ever laid out) |
| `set_root_split` | notification | `scope?`, `split?`, `tree?` | — | ✅ which split fills the context (window scope: tree `tree` of the pane forest, default the root tree, the main window; protocol 0.25.0); null tears the layout down without destroying anything, and in window scope leaves the root pane as the whole window again (on the root tree) or the tree empty (any other). `UnknownTree` for an unknown tree, `SplitInOtherTree` for a split that is another tree's root. `Client.setRootSplit(split, .{ .scope = .window, .tree = t })`. Triggers a re-layout, and so the first `layout` notification. In window scope a pane the tree no longer reaches goes **unmapped**: it keeps its contexts and its programs alive but is not composited and takes no input, which is what makes zoom a consequence of the layout rather than a special case |
| `move_divider` | notification | `scope?`, `split, index, delta` | — | ✅ drags the band after child `index` by `delta` cells along the axis, growing one neighbour and shrinking the other. What glyphwire-host sends for a mouse drag; a client can send it too (a keyboard "grow this pane" binding). A `fixed` neighbour keeps its cells and just gets more or fewer; a `weight` pair keeps its **combined** weight and re-splits it by the new ratio, so the rest of the tree is undisturbed. Clamped so neither neighbour is squeezed below one cell — a pane at zero could never be grabbed back. A no-op on a `resizable: false` split |

Every one of these re-lays-out the tree and broadcasts a `layout`
notification (see Input) naming each pane whose bounds actually moved; a
re-layout that changes nothing is silent. A window resize does the same,
after its own `resize` notification.

`divider_cells` (the gap between two children, 1 by default) is a
`Context` field the host owns; there is no message for it yet.

## Panes

A **pane** is a rectangle of the window with its own stack of contexts.
Where a split tree arranges *layers* inside one program's context, the
pane tree arranges whole programs: each pane holds a context stack of its
own, so a full-screen program inside a pane covers the pane rather than
the window.

**From the program inside it, a pane is indistinguishable from the whole
host.** `get_property "size"` returns the pane's cells. `resize` reports
the pane's cells. `create_context` covers the pane and pops back to what
was underneath when dismissed. Input arrives only while the pane is
focused. Mouse coordinates are relative to the pane. Nothing in this
section is visible to a program that isn't a window manager, and nothing
a program can ask reveals where its pane sits or that other panes exist —
which is why every existing client runs inside a pane unmodified.

Everything below `request_role` requires the **window-manager role**, so a
program that merely runs inside a pane can never reshape the window
around itself.

| Message | Kind | Params | Result | Status |
|---|---|---|---|---|
| `request_role` | request | `role` (`"window_manager"`), `token?` | `{granted, token?}` | ✅ answers `granted: false` rather than failing when another program holds it, so a second multiplexer can say so cleanly instead of dying on a wire error. An unknown role reports `UnknownRole`. The returned `token` is what this program's *other* connection presents to `join_role` — a manager is two connections (a `Client` that issues these calls and an `InputListener` that receives window commands) and both need the role. Refused with `RemoteNotAllowed` over a remote session's trunk: a window manager runs on the window's own machine |
| `join_role` | notification | `role`, `token` | — | ✅ joins a role this program's other connection already holds. A notification because the joining connection is a subscribed listener with a reader thread running, so it has nowhere to read a response — the same reason `attach_context` is one. A wrong token simply grants nothing. Refused with `RemoteNotAllowed` over a remote session's trunk, like `request_role` |
| `attach_pane` | notification | `pane` | — | ✅ **window manager only** (`NotWindowManager` otherwise): binds this connection to a pane and whatever context is on screen there. A pane handle is a small counter, so naming one is no proof of having been started in it; a program is bound to its pane by attaching to its context (`GLYPHWIRE_CTX`), which lives in exactly one. Client libraries send it at connect time only when `GLYPHWIRE_PANE` is set and `GLYPHWIRE_CTX` isn't. A subscribing connection folds this into `subscribe`'s `pane` instead (see Input) |
| `create_pane` | request | `scrollback_rows?` | `{pane, context}` | ✅ a pane plus the base context it displays. The pane is **not on screen** until it is placed in the tree, which keeps creation and placement separately undoable. Its base context can never be destroyed while the pane lives |
| `destroy_pane` | notification | `pane` | — | ✅ stops the program in the pane, then frees the pane and every context in it. The program is stopped first, so it can't draw onto a context about to be freed under it. The root pane reports `RootPaneImmutable` |
| `focus_pane` | notification | `pane` | — | ✅ which pane raw input goes to. An unmapped pane (one not currently placed in the tree) reports `UnknownPane` rather than swallowing every keystroke into something invisible |
| `set_overlay_pane` | notification | `pane?`, `tree?` | — | ✅ raises `pane` over the whole window, whatever the tree says, or with null lowers it (protocol 0.14.0). `tree` (protocol 0.25.0) picks which tree's window; the default is the tree holding the focused pane, so a manager's palette comes up in the window the user is in. An unknown tree reports `UnknownTree`. The raised pane is mapped at the window's full rect at once (so a `focus_pane` right behind it, even in one `batch`, lands), composited after every other pane and the divider bands, and hit first by the pointer: clicks, the wheel and drags all go to it, and no pane divider can be grabbed through it. Its context draws no background, so the panes show through everywhere but the layers its program creates; the host draws no focus highlight around it and starts none of its own text selections on it. Focusing it is how a manager takes the keyboard for a mode of its own (gmux's palette and layout mode) without ever being in a program's input path: the session still routes by focus. Lowering it unmaps it and moves focus off it as for any unmapped pane, and destroying it lowers it. A manager binds a connection to it with `attach_pane` to draw there or hear its input. The root pane reports `RootPaneImmutable`, an unknown one `UnknownPane` |
| `create_tree` | request | `split?` | `{tree}` | ✅ a new top-level tree in the session's pane forest (protocol 0.25.0), with `split` (or nothing yet) filling it. glyphwire-host opens an OS window for it and lays the tree out over that window's cells; the headless server just keeps it. It starts the size of the first pane `split` reaches, as last laid out, so a pane torn out of one window keeps its shape until the new window's first resize. Rects in `pane_layout` are per tree. `SplitInOtherTree` for a split that is another tree's root, `UnknownSplit` for an unknown one. `Client.createTree(split)`. gmux's `Ctrl+B !` (break the focused pane out to a new window) |
| `destroy_tree` | notification | `tree` | — | ✅ drops an empty tree (protocol 0.25.0), and glyphwire-host closes its window. One that still reaches a live pane reports `TreeNotEmpty` (move its panes out, or destroy them, first); the root tree `RootTreeImmutable`; an unknown one `UnknownTree`. Every tree but the root goes on its own when the manager disconnects, with the panes it made. `Client.destroyTree(tree)` |
| `move_context` | notification | `context, pane` | — | ✅ takes `context` off its pane's stack and puts it on top of `pane`'s (protocol 0.20.0), at `pane`'s size when `pane` is on screen; the context under it takes the old pane back, as when a context is destroyed. The program drawing on it isn't told anything but a `resize`: each connection follows its context into the new pane (`Dispatcher.syncActiveContext`), so what it creates afterwards lands there too. A `context` notification goes out, since two stacks changed. glyphwire-host's spawned shell on that context follows it (`PaneSpawner.moved`), and a pane that receives a context with no program of its own gets a `pane_exit` (status 0) once nothing is left above its base. A pane's base can't move (`BaseContextImmovable`); `UnknownContext` / `UnknownPane` for unknown handles; moving a context into the pane it is already in only brings it to the top. `Client.moveContext`. What gmux runs to answer `split_context_request` and `move_context_request` |
| `join_pane` | request | `pane, into, top_only?` | `{moved}` | ✅ every context above `pane`'s base moves onto `into`'s stack, bottom first, so the one on screen in `pane` ends on screen in `into` (protocol 0.20.0); each as `move_context` would, host hook included. `moved` is how many went, 0 when `pane` held nothing above its base or is `into`. `pane` keeps its base and whatever program runs on it; one that runs nothing gets its `pane_exit`. With `top_only` (protocol 0.28.0, default false) only the context on screen in `pane` moves, and nothing when that is the base. `Client.joinPane(pane, into, .{ .top_only })`. gmux's `joinPane` (Ctrl+B j, then a pane: `top_only`, or everything with Shift) |
| `spawn_in_pane` | request | `pane, argv, cols?, rows?, cwd?, cwd_from?` | `{pid}` | ✅ starts a program seated in the pane. The **host** does the fork, the PTY, the environment that lets the child find its pane, and the reaping — a manager that forked its own children would have to reconstruct all of that and would be the only thing able to reap them. `argv[0]`, when a bare name, prefers this build's own sibling binary over `PATH`. `cols`/`rows` default to the pane's size. The child starts in `cwd` (protocol 0.10.0, as is `cwd_from`), else the host's own directory; `cwd_from` (a pane) wins over `cwd` with the directory of that pane's topmost host-started shell (`PaneProcs.shellCwd`, the context switcher's "new shell" rule, read from `/proc/<pid>/cwd`), falling back to `cwd` when there is none. An unenterable directory is ignored by the child's `chdir`, not reported. `Client.spawnInPane(pane, argv, .{ .cols, .rows, .cwd, .cwd_from })`. Reports `SpawnUnsupported` on a server with no window (the headless one), `SpawnFailed` on an empty argv or a failed exec |
| `send_window_prefix` | notification | — | — | ✅ delivers the registered prefix chord itself to the focused pane's program, once, as a `key_down` then `key_up` carrying the chord's own modifiers — tmux's `send-prefix`, which gmux binds to the prefix pressed twice so a program can still have the chord (zoe's Ctrl+B). The manager names no key: the session builds the keystroke from the chord it holds, so the manager still never relays input. Synthetic, like a wheel tap: the down-set and the prefix state are untouched. A no-op with no prefix registered; dropped inside a `batch`, like every broadcast there |
| `set_window_prefix` | notification | `key?`, `ctrl?`, `alt?`, `shift?` | — | ✅ the chord after which **one** keystroke is delivered to the manager instead of to the focused pane. Null `key` clears it. Enforced by the session, not by the manager: a manager that had to observe every keystroke to recognise its own prefix would, by construction, already have let the program have it. The modifiers are matched against the session's own window-global view of the keyboard, not against the `get_input_state` down-set, so a chord keeps working across a focus change with a modifier held. The prefix and the key after it never reach any program, and a key release is withheld alongside the press it belongs to |

`pane_layout` (see Input) is the only message that reveals pane geometry.

### Remote sessions in a pane

`start_remote` is the one pane-related message that needs **no**
window-manager role, and the one that takes no `pane` parameter. Both for
the same reason: the caller is a program already seated in the pane it
wants to hand over, so the pane it may hand over is exactly the one it is
already in, and naming someone else's is what it must not be able to do.

The caller is **not replaced**. Its connection stays bound to the pane and
it has the pane back the moment the session ends — `gw-shell`'s `gwssh`
builtin sits behind the session the way it sits behind `ssh` in an
ordinary terminal. Both shells are attached to the same pane, so both are
handed every keystroke while it has focus; the local one drains and drops
them, exactly as it does for a glyphwire-aware pty child.

| Message | Kind | Params | Result | Status |
|---|---|---|---|---|
| `start_remote` | request | `dest`, `ssh_args?`, `remote_command?` | `{session}` | ✅ brings up an `ssh` trunk to `dest` whose remote clients draw into **this connection's own** pane. The **host** spawns `ssh`, surfaces its auth prompts on the grid, and turns the trunk's channels back into server connections, for the same reason `spawn_in_pane` is the host's job. Returns as soon as the session is on its thread — it does **not** wait for `ssh` to come up, because that waits on a human typing a passphrase into a prompt this very server has to keep dispatching for. A session that fails to start reports itself through `remote_exit` with a non-zero status. `ssh_args` are inserted before `dest` on the `ssh` command line; `remote_command` overrides the far-side agent (`gw-agent`). Reports `RemoteUnsupported` on a server with no window (the headless one), `RemoteStartFailed` on an empty `dest`, `InvalidRemoteDest` on one starting with `-` or holding whitespace or control characters (from any connection: `ssh` would take it as an option). **From inside a remote session** (nested `gwssh`): only a bare `dest`; `ssh_args` or `remote_command` report `RemoteNotAllowed`, since that `ssh` runs on the window's machine with its keys. glyphwire-host then asks the user in a host dialog before connecting, and a declined session ends with `remote_exit` `refused: true` |
| `stop_remote` | notification | `session` | — | ✅ ends a session `start_remote` returned. An unknown id is **not** an error: a caller cancelling one races the `remote_exit` notification by nature. `destroy_pane` ends every session seated in that pane too, since a remote session outlives the pane's own program. From a remote session's connection it only ends a session seated in that connection's own pane; any other id is ignored like an unknown one |
| `remote_exit` | notification, server→client | `{session, status, started, refused?}` | — | ✅ the session ended, with `ssh`'s wait status (`128 + signal` for a signalled death). `started` is false when it never came up at all — no such host, auth refused, no `gw-agent` on the far side — which `status` alone cannot say, because `ssh` passes the remote command's exit code through and a failure is indistinguishable from a remote shell exiting with the same number. Subscribe with `"remote"`; `InputListener.next` delivers it as `Event.remote_exit`. **Broadcast**, not addressed to the connection that asked: a program's drawing `Client` and its `InputListener` are two different connections, and it is the listener that waits, so the session id is what pairs them up. `refused` (default false): a nested session the user declined in the host's dialog; `started` is false too and no `ssh` ran |

## Pane errors

| Error | Meaning |
|---|---|
| `NotWindowManager` | a pane-tree message from a connection without the role |
| `UnknownRole` | `request_role` named a role this server doesn't have |
| `UnknownPane` | an unknown pane, or one not currently placed in the tree |
| `RootPaneImmutable` | `destroy_pane` named the root pane, which has no lifecycle |
| `BaseContextImmovable` | `move_context` named a pane's base context, which lives and dies with its pane |
| `ImageIsIcon` | `destroy_image` / `update_image` named a handle registered in the icon catalog, which is session-wide infrastructure no client owns |
| `SpawnUnsupported` | `spawn_in_pane` on a server with no spawner registered |
| `SpawnFailed` | empty `argv`, or the fork/exec failed |
| `RemoteUnsupported` | `start_remote` / `stop_remote` on a server with no remote starter registered |
| `RemoteStartFailed` | empty `dest`, or the session could not be put on its thread |
| `InvalidRemoteDest` | `start_remote`'s `dest` starts with `-` or holds whitespace or control characters |
| `RemoteNotAllowed` | from a remote session's connection: `request_role` / `join_role`, `start_remote` with `ssh_args` or `remote_command`, or `get_clipboard` on a host with `remote_clipboard_read = false` |

## Text & Styling

| Message | Kind | Params | Result | Status |
|---|---|---|---|---|
| `write_text` | notification | `layer?, row?, col?, text \| spans, fg?, bg?, metadata_id?, transparent_bg?, scale?, max_cols?, pad?, selectable?, masked?, copy_text?, line_join?, underline?, underline_color?, strikethrough?` | — | ✅ **`spans`** (instead of `text`; exactly one of the two, else `InvalidSpans`) is an array of `{text, fg?, bg?, metadata_id?, transparent_bg?, scale?, underline?, underline_color?, strikethrough?}` written back to back as one write — a syntax-coloured row or a status line with a highlighted word in one message rather than one per colour. A span's omitted fields inherit the message's; `max_cols`/`pad` cover the whole write and the pad takes the message's `bg`; one SGR pen and escape machine run across all spans as if they were one string; every span is validated before anything is drawn. Writes at `row?`/`col?` — each omitted axis keeps the cursor's value, the same rule `draw_icon` uses, so a positioned run is one message rather than a cursor `set_property` plus a write — and advances the cursor. `max_cols` clips the run to that many **display columns** from where it starts (clamped to the layer's right edge; the host's East Asian Width table decides, so a client never measures text): a grapheme that would cross the limit is dropped with everything after it, a wide character that only half fits leaves a blank cell, and a clipped run never wraps. `pad` (with `max_cols`) fills the rest of the span with blank cells in `bg` and leaves the cursor at its end, so a full-width bar or list row is one write whatever its text. `selectable` (default `true`; whole-write, like `pad`) set `false` keeps every cell the write touches, its padding included, out of any selection's tint and copied text: for a panel's border and pad, so a selection over the panel covers only the text inside it (see Selection and clipboard). **`masked`** (default `false`; whole-write, padding included) marks every cell the write touches as a secret's stand-in: a password field writes one ● per typed character with `masked: true`. The cells draw as usual, but they are forced unselectable (never tinted, copied or double-click-selected, and a selection's copied text skips them), and **`get_cells` reports each one exactly as a never-written cell** (no grapheme, default colours, transparent background), so nothing reading the grid can find the field or count its contents. The client draws the mask and never sends the secret; the flag is what keeps the mask's position and length off the wire as well. Like `selectable`, it is set, not merged: a later plain `write_text` over the cell clears it. **`copy_text`** (whole-write, like `selectable`) is what a selection **copies** for each glyph the write draws, in place of the glyph itself — for a glyph drawn as a stand-in for other text: gw-read's vertical OCR panel draws 。 as its vertical presentation form ︒ and writes it with `copy_text: "。"`, so Ctrl+Shift+C copies the punctuation the page actually has. Meant for one-glyph writes (a longer write repeats it for every glyph); never applied to `pad`'s blanks; any later write over the cell without it drops it. The cell still draws, hit-tests and reports its own grapheme everywhere else (`get_cells` included). Stored as a small per-cell index into a per-layer table of the distinct strings given, so it costs a cell almost nothing. **`line_join`** (default `"newline"`, or `"space"`/`"direct"`; an unknown name is `InvalidLineJoin`) marks the row the write ends on as **soft-wrapped**: it is stored on the last glyph the write draws (`core.Cell.line_join`), and a selection's copied text joins that row to the next with a space (`"space"`, where word wrap swallowed one) or with nothing (`"direct"`, where a long word or code line was split) instead of `\n`, dropping the next row's leading blanks as indentation. For a client that word-wraps prose itself: gwmd marks every line it wraps, so a selected paragraph copies as one line rather than as the window's line breaks. Found from the row's last selectable non-blank glyph, so a scaled glyph's fill after it doesn't hide it; any later write over that glyph clears it. Not exposed on `get_cells`. **VT autowrap marks rows too**, with a mark of its own (`core.LineJoin.wrap`, not a `line_join` name: sending `"wrap"` is `InvalidLineJoin`) on the row's **last column**: a selection joins such a row to the next with nothing and keeps the next row's leading blanks (they are text, not indentation), so a long command or log line copies as one line, and a `reflow` layer rejoins the rows on a width change. `scale` (default `"x1"`, or `"x1_5"`/`"x2"`/`"x3"`) draws each glyph at 1.5x/2x/3x its normal pixel size from the cell that holds it, and **advances the cursor by the scaled width** — two cells per display column for 1.5x and 2x, three for 3x (`glyphwire.scaledPitch`) — filling the cells it steps over, **and the same span on the `scaledPitch - 1` rows below** that the glyph draws down over, with blanks in the run's `bg` and `metadata_id`, so consecutive scaled characters don't overlap, a heading's background (e.g. inline code) and link highlight cover the whole glyph, and every cell under it hit-tests as the run. The rows below are clipped at the layer's bottom edge (never scrolled into) and the cursor stays on the glyph's own row; they are overwritten, not merged, so a caller still reserves them and writes the next line after them. A scaled glyph that won't fit before the right edge wraps whole; under `max_cols` the part that fits is blanked (the rows below are left alone). Not exposed on `get_cells`. `fg`/`bg` take any colour form (see Theme). Omitted means `core.default_style`'s — the `fg` role, and a **transparent** background (alpha 0). Alpha alone decides transparency: an explicit `bg` (wire `a` defaults to 255) paints, black included. **`underline`** (default `"none"`, or `"single"`/`"double"`/`"curly"`/`"dotted"`/`"dashed"` — an unknown name is `InvalidUnderline`) draws that line at the bottom of every cell the *text* touches, and **`underline_color`** (omitted: the text's own `fg`) colours it independently of the text, so a red squiggle can sit under syntax-coloured code. Both are per-span as well as per-message, and a span inherits the two **independently** — a span naming only `underline` takes the message's colour — so one message can mark several ranges of a row. Deliberately **not** applied to `pad`'s blanks (a padded bar would otherwise run its line to the full width) and, on a scaled run, drawn on the *bottom* row of the glyph's block rather than through the middle of it. Both halves of a wide character carry it. Like `fg`, it is **set, not merged**: a later plain `write_text` over the same cells takes the mark off, which is what makes repainting a row enough to clear a stale one. The repeating styles take their phase from the cell's absolute window position, so a `curly` or `dotted` run reads as one continuous line across the cells it spans. **`strikethrough`** (default `false`; per span and per message, a span's own value winning) draws a line through the text in its `fg` (`core.Style.strike`), from the same rect machinery as the underline and, like it, never on `pad`'s blanks. On a scaled run only the glyph's own cell carries it and the host draws it across the glyph's whole footprint at the middle of the enlarged glyph, so a struck 3x heading is one line at the right height rather than one per row; a wide character's spacer carries it too but the lead draws both halves. Set, not merged. `get_cells` reports `strikethrough: true`. Style attributes beyond fg/bg, underline and strikethrough (bold, italic, dim) as first-class `Style` fields remain decided-not-wired — they need font faces in the atlas rather than a rect over the glyph; SGR `bold`/`dim`/`inverse` below are folded into the resolved fg/bg colour instead. `metadata_id?` (see Metadata below) tags every cell the text touches with the same id — omitted (or any cell a later plain `write_text` overwrites) means untagged. `transparent_bg` (default `false`): leaves each touched cell's existing background untouched instead of resetting it to `default_style.bg` — `bg` is ignored when this is set. For text written over a background drawn some other way (e.g. an image or icon background) that needs to stay visible through it. **C0 control bytes** in `text` move the cursor rather than being drawn: `\n`/`\v`/`\f` act as newline (carriage return + line feed, so `"a\nb"` puts `b` at column 0 of the next row) — except on a `pty_mode` layer, where they are a plain line feed that keeps the column, since the kernel's ONLCR already added the CR for a cooked program and a raw-mode one means "cursor down" — `\r` returns to column 0, `\t` advances to the next tab stop (every 8 columns unless a program set its own, clamped to the last column, no wrap), `\b` steps back one column (non-destructive, a no-op at column 0); every other C0 byte and DEL is silently dropped. **`ESC` sequences (so a plain, non-glyphwire program's colours and cursor moves render):** `ESC [ … m` (SGR) is **interpreted** — 16/bright/256/truecolor fg+bg (`;` and `:` sub-parameter forms; the 16 basic and bright colours are references to the theme's palette slots, see Theme), `0` reset, `1` bold (promotes a basic fg to its bright slot), `2` dim (moves a slot to its dim level, the default fg to `fg_dim`, and darkens a fixed colour), `7`/`27` inverse (swaps fg/bg), `4` underline / `4:0`–`4:5` (none/single/double/curly/dotted/dashed) / `21` double / `24` off, and `58` underline colour (256 and truecolor, both `;` and `:` forms) / `59` back to the fg; `9` strikethrough on / `29` off; italic/blink are parsed and ignored. The `;` and `:` separators are **not** interchangeable for underlines: `4:3` is a curly underline, while `4;3` is an underline followed by an italic. Where a call passes its own `underline` and its text also carries SGR, the escape wins — it is the more specific instruction — but only where it says something: an SGR that never mentions underlines leaves the call's own in place. A set of `ESC [ …` cursor/erase/screen finals is interpreted too — `A`/`B`/`C`/`D` (cursor up/down/right/left), `G` (column), `d` (row), `H`/`f` (row;col), `J` (erase in display), `K` (erase in line); and, from the **B1 screen model** (what full-screen programs on a pty need): `r` (DECSTBM scroll region), `S`/`T` (scroll up/down), `L`/`M` (insert/delete line), `@`/`P`/`X` (insert/delete/erase char), `s`/`u` and `ESC 7`/`ESC 8` (save/restore cursor), `ESC M` (reverse index), `ESC [ ! p` (DECSTR soft reset — region to full, caret shown, no cursor move / no clear), `ESC [ ? 1049 h/l` / `?47` / `?1047` (alternate screen — a separate `width*height` buffer with no scrollback; the primary buffer and its scrollback are untouched), `ESC [ ? 25 h/l` (DECTCEM cursor show/hide — sets a flag the host caret renderer honours). And from the **B2 additions**: `E`/`F` (cursor next/previous line), `` ` ``/`a`/`e` (column absolute / column relative / row relative), `b` (REP — repeat the last printed character, line-drawing glyphs included), `I`/`Z` (forward/back tab), `ESC H` / `ESC [ g` (set / clear tab stops, `3 g` all), `ESC [ 4 h/l` (IRM insert mode), `ESC [ ? 7 h/l` (DECAWM autowrap; off, the last column is overwritten), and the kitty keyboard protocol's `ESC [ > f u` / `< n u` / `= f ; m u` flag stack (main and alternate screens separately). Erases (`J`, `K`, `X`) and the rows or cells an `L`/`M`/`S`/`T`/`@`/`P`/scrolling line feed brings in take the **pen's background** (BCE), not the transparent default. `J` mode `3` erases the **scrollback** and leaves the screen alone. Autowrap is a line feed, so it scrolls a region or the alt screen at the bottom margin; a line feed or reverse index outside the scroll region moves the cursor without scrolling it. After the last column is written the cursor sits in the pending-wrap position, which every non-printing operation (an erase, a relative move, `\b`, a cursor report) treats as the last column. DECSC/DECRC (`ESC 7`/`ESC 8`, `ESC [ s`/`u`) save and restore the SGR pen and charset state along with the cursor; `ESC [ s` with parameters (DECSLRM) is ignored. **VT100 alternate charset (ACS line drawing):** `ESC ( <c>` / `ESC ) <c>` designate G0/G1 as the special graphics/line-drawing set (`c == '0'`) or ASCII (anything else, `'B'` in practice), and `SO`/`SI` (0x0E/0x0F) pick which of G0/G1 is active; while the active set is line drawing, a printable byte `` ` ``..`~` maps to its Unicode box-drawing/symbol glyph (the standard VT220/terminfo `acsc` table) instead of printing literally — this is how `smacs`/`rmacs` (xterm-style, redesignates G0 directly) and screen/tmux-style (SO/SI over a G1 designated once) both draw panel borders. Charset state is call-scoped like the SGR pen (see below). `ESC [ 6 n` / `5 n` / `c` / `> c`, DECRQM (`ESC [ ? Ps $ p`, which reports `1`, `7`, `25` and the alt-screen modes) and the kitty keyboard query `ESC [ ? u` (answered with the flags in effect, masked to the only one supported, `1` disambiguate) are **answered**: the reply bytes ride a `terminal_reply` notification (see Input) for a `"terminal"` subscriber to write to the pty master, since a query can't be answered from the grid itself. Every **other** `ESC [ …` final and every `ESC ]`/`P`/`X`/`^`/`_ … BEL`/`ST` (OSC etc.) sequence is still **recognized and discarded**. A sequence's payload never reaches the grid, non-ASCII included (a window title like `ESC ] 0 ; ✳ Claude Code BEL` draws nothing), and U+009C (the C1 `ST`) ends a string sequence as `ESC \` does. `ESC` followed by any other intermediate (`ESC # 8`, `ESC % G`, `ESC * 0`, `ESC SP F`) is dropped through its final byte. Following xterm, a C0 control inside an `ESC`/CSI sequence is carried out and the sequence goes on (a `\r` mid-CSI still returns the cursor), `CAN`/`SUB` cancel any sequence, `ESC` restarts one, and a non-ASCII character inside a CSI abandons it. `A`/`B`/`E`/`F`/`e` stop at the scroll region's margin when the cursor starts inside it. **Nothing carries across `write_text` calls** — a half-parsed sequence is abandoned, and the SGR colour "pen" and alternate-charset state are reset, at the call boundary — so an unterminated `ESC ] …` can't swallow later writes, an un-reset `ESC [ 31 m` can't tint the next prompt or listing, and an un-closed `smacs` can't turn the next prompt into box-drawing glyphs. A colour is honoured only within the chunk that set it. **A layer with the `pty_mode` property set opts out of this** — its machine, charset and pen persist across calls (terminal semantics for a layer carrying one PTY child's stream); see `pty_mode` under Property names. **East Asian wide characters** (CJK, kana, Hangul, …) occupy two cells: the grapheme lands in the left cell, the right cell becomes a blank spacer (see `get_cells`' `wide`), and the cursor advances by 2; a wide character that would straddle the layer's right edge wraps to the next row first. On a `pty_mode` layer a **zero-width codepoint** (`glyphwire.isZeroWidth`: combining marks, ZWJ, variation selectors, other format characters) joins the cell of the character before it instead of taking one, matching the program's `wcwidth`; anything that would overflow the cell's 8-byte grapheme buffer is dropped. Other layers still give it a cell, matching `codepointWidth` |
| `insert_cells` | notification | `layer?, count` (cursor-implicit like `write_text`) | — | ✅ ECMA-48's ICH: shifts cells at and after the cursor right within its row, discarding any past the row's right edge; row-scoped only |
| `delete_cells` | notification | `layer?, count` (cursor-implicit like `write_text`) | — | ✅ ECMA-48's DCH: removes cells at and after the cursor, shifting the row's remainder left and blanking the tail |
| `move_content` | notification | `layer?, top?, bot?, count?, direction?` | — | ✅ shifts `count` rows (default 1) of the layer's content grid vertically in place — the same primitive as CSI SU/SD, exposed so a client-scrolled pane can scroll without retransmitting every visible row. `top`/`bot` are an inclusive content-grid row range (default: the whole grid); `count` is clamped to the span; `direction` is `"up"` (default — content toward `top`, blank rows appear at `bot`) or `"down"`. Cells keep their styling, icons and metadata ids. An out-of-range range or a zero `count` is a silent no-op. Batchable, and meant to be batched right before the partial redraw of the newly-exposed band. `zoe`'s buffer pane uses it for every sub-screen scroll, and salacommander's file panes for a cursor move that scrolls |
| `clear` | notification | `layer?, row?, col?, rows?, cols?, bg?, history?` (all default: `row`/`col` to 0, `rows`/`cols` to "the rest of the layer from here") | — | ✅ resets a region back to blank (empty grapheme, default style, no image background); an all-defaulted `clear()` wipes the whole layer. With `bg`, the blanked cells take that background instead of staying transparent — the "paint a solid rectangle" primitive (a panel, a letterbox, the rest of a row). With `history` true (protocol 0.26.0) the layer's retained scrollback goes too, as a terminal's `ED 3` drops it, and the view snaps back to the live rows: gw-shell's Ctrl+Alt+L and `clear`/`cls` send it. Batchable, e.g. wipe a region then redraw over it in one frame — the shell's prompt redraw does this on resize |
| `set_bg` | notification | `layer?, row?, col?, rows?, cols?, bg` | — | ✅ repaints only the **background** of a region — `clear`'s params and its defaulting (`row`/`col` 0, `rows`/`cols` "the rest of the layer from here"), but every cell keeps its grapheme, foreground colour, `metadata_id`, `selectable` flag, text scale and foreground icon. The primitive for **moving a highlight**: a client drawing a list with one highlighted row sends two of these (the row the cursor left, the row it landed on) instead of redrawing both rows' text and icons — salacommander's cursor keys are ~300 bytes a keystroke this way against ~3.2 KB redrawing the rows and ~54 KB redrawing the pane, which is what makes an `--ssh` session keep up. `bg` is **required**: the call means "paint this background", so there is nothing sensible to default it to, and a missing one is a parse error. A cell's background is one slot, so a cell whose background was an image or an icon (`draw_image`/`draw_icon` without `foreground`) takes the colour like any other — this overwrites rather than merging, the way `write_text` already does with `grapheme`/`style`. A *foreground* icon (`draw_icon` with `foreground: true`) is a separate field and survives, which is what lets a listing row keep its icon. Alpha decides transparency as everywhere else, so an `a` of 0 puts a region back to transparent without blanking it. Batchable, and meant to be: the two rows a highlight moves between go out in one frame |
| `set_fg` | notification | `layer?, row?, col?, rows?, cols?, fg` | — | ✅ repaints only the **foreground** of a region — `set_bg`'s params and defaulting, for the text colour, with every cell keeping its grapheme, background, `metadata_id`, `selectable` flag, text scale, underline and icons. `fg` is **required** and takes any colour form (see Theme). The other half of moving a highlight whose text changes colour with it: salacommander's cursor row is drawn in `list_cursor_fg` (a light theme's saturated cursor fill is unreadable under the rows' own file colours), so a cursor move sends a `set_bg` per row, one `set_fg` over the row it landed on, and one or two over the row it left (its detail colour across the band, then the name column's own) — still a few hundred bytes, against ~3.2 KB redrawing the two rows. Batchable, and meant to go out in the same frame as those `set_bg`s |
| `set_underline` | notification | `layer?, row?, col?, rows?, cols?, underline, underline_color?` | — | ✅ repaints only the **underline** of a region — `set_bg`'s params and defaulting, for the underline channel, with every cell keeping its grapheme, colours, `metadata_id`, `selectable` flag, text scale and icons. `underline` is **required** (`"none"` is how a mark comes off) and an unknown name is `InvalidUnderline`; `underline_color` omitted means each cell's own `fg`. The primitive for a mark applied **over text already drawn**, by a caller that does not know what colours are under it. That is not a nicety for a syntax-highlighting editor: a row is painted as coloured runs and the search highlight and selection are then *overpainted* on top of it, each of them a full cell write that resets the underline — so a diagnostic squiggle threaded through the row's own writes would be erased by the next selection, and threading it through all of them means every overpaint knowing about diagnostics. One of these after them means none of them do. Batchable, and meant to be: every mark on the visible rows goes out in the frame that drew them |

## Image

| Message | Kind | Params | Result | Status |
|---|---|---|---|---|
| `load_image` | request (JSON: binary side-channel, header + raw bytes; MessagePack: bytes inline) | JSON `format, bytes`; MessagePack `format, data` (`bin`) | image handle | ✅ On MessagePack the payload is the `data` member and `bytes` is omitted; a message without `data` fails with `MissingImageData`. `format` is parsed — `"png"`, `"jpeg"` (also `"jpg"`), `"bmp"`, `"gif"` — and selects the header parser that measures the image (`core.imageDimensions`); an unknown format, or bytes that don't match the declared one, fails the request. Bytes are stored verbatim; pixel decoding stays renderer-only (glyphwire-host's stb_image auto-detects all four). An image whose header gives a side past `max_image_side` or an area past `max_image_pixels` (host config; 16384 and 64M pixels by default) fails with `ImageTooLarge` before it is stored, and so does an `update_image` to one, which keeps the old image |
| `update_image` | request (same transport as `load_image`) | JSON `handle, format, bytes`; MessagePack `handle, format, data` | the same image handle back | ✅ replaces the bytes behind an existing handle instead of allocating a new one — for a client that redraws the same slot repeatedly (a `.cbz` page reader, a refreshing plot), where `load_image` per step would leave one dead image behind each time. Rides the same side-channel framing `load_image` does, and `format` is parsed and the payload measured identically; a payload that doesn't match its declared format fails the request and leaves the **old** image intact. The replacement may have different natural dimensions than the image it replaces: cells already drawn from this handle keep the per-cell sampling offsets `draw_image` computed from the *old* size, so a caller that changes the size is expected to `draw_image` again with a span sized for the new dimensions — the server doesn't auto-repaint, since that would mean tracking every span a handle was ever drawn into, and would silently repaint cells the caller may since have cleared. Errors `UnknownImage` for a handle that isn't loaded (or is missing entirely), `ImageIsIcon` for a catalog handle |
| `get_image_info` | request | `handle` | natural pixel dimensions (read from the format's header — PNG IHDR / JPEG SOF / BMP DIB header / GIF screen descriptor — not a real decode) | ✅ |
| `destroy_image` | notification | `handle` | — | ✅ frees a loaded image's bytes and drops its handle. Cells still backed by it are deliberately **left alone** and simply render nothing from then on — the same "report the dangling reference rather than chase it" treatment `get_metadata` gives a destroyed `metadata_id`; clear the region first if a blank matters. Errors `UnknownImage` for an unknown handle and `ImageIsIcon` for one registered in the icon catalog (icons are session-wide infrastructure shared through `asset_fallback`, and `get_cells` exposes their handles, so a client can't be allowed to release one). Mostly unnecessary for a short-lived program — an image loaded over a connection is reclaimed automatically once that connection is gone and the image has scrolled out of the scrollback (see **Image reclamation** below); this is for a long-running client that wants its memory back at a moment of its choosing. Batchable, unlike `load_image`/`update_image`, since it carries no side-channel payload |
| `draw_image` | notification | `layer?, handle, row?, col?, row_span, col_span, scale?, src_x?, src_y?, src_w?, src_h?, orientation?` | — | ✅ `orientation` (default `1`) turns the image for display using the EXIF `Orientation` tag's numbering (`core.ImageOrientation`: 3 upside down, 6 a quarter turn clockwise, 8 counter-clockwise, 2/4/5/7 mirrored); the client reads the tag (`glyphwire.imageOrientation`), the server never parses EXIF. Spans, `scale` and the source rect are all in the *turned* image's frame, and so are the per-cell offsets stored and echoed by `get_cells` (`bg_image.orientation`); the renderer maps each cell's rectangle back to stored pixels when sampling, so the bytes are never rewritten. Outside 1-8 errors `InvalidImageOrientation`. clips to the given span rather than stretching to fill it, so the image keeps its aspect ratio. `row`/`col` default to the layer's cursor when omitted, same convention as `write_text`. `scale` (default `1.0`) is the uniform, aspect-preserving factor the image is drawn at: `1.0` is natural pixel size (the original behavior), `< 1.0` shrinks it — `glyphwire-view` sends `target_width_px / image_width_px` so the image fits the layer's width, and still sizes `row_span`/`col_span` itself from the scaled dimensions (aspect-ratio-aware placement stays the client's job). Each covered cell then samples `cell_px / scale` source pixels; a non-positive `scale` is treated as `1.0`. `src_x`/`src_y`/`src_w`/`src_h` (all pixels, all default `0`) restrict sampling to a sub-rectangle of the source image instead of the whole thing — general sprite-sheet/sub-image support, e.g. one frame of a strip; `src_w`/`src_h` of `0` means "to the image's own right/bottom edge from `(src_x, src_y)`", so omitting all four is the original whole-image behavior. Clamped to the image's own bounds first, and clips at the source rect's own edge rather than the whole image's, so a sprite drawn from the middle of a sheet doesn't bleed into a neighbour at its partial edge cell; a rect that starts past the image's own edge draws nothing. Exposed back through `get_cells` on every image-backed cell (`bg_image.scale`, `bg_image.src_right`/`src_bottom` — the resolved clip bound, both defaulting to `maxInt` when no source rect was used — and `bg_image.orientation`) |
| `get_version` | request | — | `{program, version, suite_version, git, protocol}` | ✅ the program serving the session and the protocol it speaks (`protocol.protocol_version`, protocol.md's header). The rest is `core.Session.host_info`, which the serving program fills from its `build_info` right after `Server.bind`: glyphwire-host answers `{"program":"glyphwire","version":"0.8.0","suite_version":"0.8.0","git":"1e34abf","protocol":"0.7.0"}`, gw-server the same with its own name. A dispatcher without a session (tests) still answers, with the program fields empty. `gw-probe request get_version` prints it. A host older than protocol 0.7.0 doesn't know it, and an unknown *request* severs the connection |
| `get_cell_metrics` | request | — | `{cell_px_w, cell_px_h}` | ✅ lets a client compute `row_span`/`col_span` from an image's natural size without hardcoding the session's cell pixel metrics |
| `get_display_options` | request | — | `{name_ellipsis}` | ✅ (protocol 0.30.0) the user's display preferences that programs carry out themselves; needs no access to a context. `name_ellipsis` is `"middle"` (default) or `"end"`: where to put the `…` in a file name too long for its place (`host.conf.lua`'s key of that name). `Client.getDisplayOptions`; the bundled programs read it once at startup through `applib/names.zig` and cut with `glyphwire.cutName` |
| `draw_icon` | notification | `layer?, row?, col?, name, scale?, h_align?, v_align?, max_w?, max_h?, metadata_id?, foreground?` | — | ✅ `metadata_id?` (see Metadata below) tags the anchor cell, same as `write_text`'s. resolves `name` against `Context.icons` (seeded at `glyphwire-host` startup by a recursive scan of `assets/icons/` — a name is the file's path under that directory without the `.png` extension, e.g. `oxygen/folder`, `distro/arch`, `status/error`) and draws it anchored at exactly one cell. `scale`: `"fit"` (the default, aspect-preserved to exactly fill the cell), `"natural"` (the image's own pixel size, optionally shrunk — aspect preserved, never upscaled — to stay within `max_w`/`max_h` pixels if given; can still overflow past the anchor cell), or `"stretch"` (fills the cell exactly on both axes, aspect *not* preserved — what table border tiles use). `h_align`/`v_align` (`"start"`/`"center"`/`"end"`, default `"center"`) place the result within/around the cell for `"fit"`/`"natural"` (no-ops for `"stretch"`, which always fills exactly) — `"natural"` overflow is a rendering-only effect with no data-model footprint on the cells it visually spills into, so those cells keep their own content and metadata. `foreground` (default `false`): draws into `Cell.fg_icon` instead of `style.bg`, compositing over whatever background is already on that cell (e.g. a table border tile) instead of replacing it. Theming and a wire-exposed catalog listing are still open. `row`/`col` default to the cursor when omitted |


### Image reclamation

A client does **not** have to call `destroy_image` to avoid growing the
session's memory. An image loaded over a connection is reclaimed
automatically once both of these are true:

1. **Its loading connection is gone.** While the connection that sent
   `load_image` is still open the image is pinned, even if nothing has
   been drawn with it yet — a client that loads and then waits before
   drawing is the normal case, not a leak. An image loaded in-process
   (the bundled icon catalog) is pinned for the life of the session.
2. **No cell anywhere in the session still references it.** That means
   every layer of every context, live viewport *and* retained scrollback —
   an image the user can scroll back to is still on screen as far as this
   is concerned. Only rows evicted past the layer's `scrollback_rows`
   actually release anything.

This is what keeps a shell from growing without bound as images are shown
in it: `glyphwire-view` loads a picture, draws it and exits, and the bytes
are freed once that picture has scrolled off the end of the scrollback
ring.

The sweep is mark-and-sweep over the cell grid, run when the session's
stored image bytes cross a budget (64 MiB) on the `load_image` /
`update_image` that pushed it over — so the client filling the scrollback
pays for the cleanup, and a session that never accumulates images never
sweeps. Nothing about it is observable on the wire beyond handles
eventually ceasing to resolve, and a handle can only stop resolving after
the connection that owned it has closed, so no live client can be
surprised by one of its own handles disappearing.

`destroy_image` is still there for a long-running client that wants its
memory back at a specific moment rather than whenever the budget trips —
and for one that keeps a single connection open across many images, where
the pin in (1) never lapses. A client that shows a *sequence* of images in
one place (a `.cbz` reader) should prefer `update_image`, which reuses the
handle and so never accumulates anything to reclaim.

## Metadata

An opaque, client-defined JSON string a cell can be tagged with — a
handle-and-table resource like images, not embedded per-cell, so many
cells can share one without copying it. It is opaque JSON rather than
fixed server-known fields because clients want different shapes (a
command to run, a path and file type, a tooltip), and a fixed set would
grow the server's schema every time a client invents a new kind of tag;
the convention is a JSON object. `destroy_metadata` exists because a
client like `gw-ls` tags every entry of every listing, but there is no
reference counting or garbage collection: destroying an id a cell still
points at leaves that cell dangling. A dangling id is a normal read
result (`{id, json: null}`), not an error, so a reader can tell "nothing
tagged here" from "tagged, but the data's gone"; a bad id at *write*
time still errors `UnknownMetadata`.

| Message | Kind | Params | Result | Status |
|---|---|---|---|---|
| `create_metadata` | request | `json, drag?` | metadata handle | ✅ stores `json` verbatim — the server never parses it, only stores/returns it. `drag` (`{uris, label?, icon?}`) makes every cell tagged with the id Alt+draggable out of the window; see [Drag out](#drag-out). An empty `uris` errors `EmptyDrag` and creates nothing |
| `destroy_metadata` | notification | `id` | — | ✅ frees `id`'s stored JSON; errors `UnknownMetadata` on an unknown id, same treatment `destroy_layer` gives an unknown layer handle. No reference counting — a cell still tagged with `id` afterward is left dangling, see `get_metadata` |
| `get_metadata` | request | `layer?, row, col, view_offset?` | `{id, json}`, both nullable | ✅ resolves `(row, col)` to a cell and reports its `metadata_id` plus that id's stored JSON. `row`/`col` are required (unlike `draw_icon`/`draw_image`'s cursor-defaulted `row?`/`col?`) — this is a targeted lookup (e.g. resolving whatever cell a mouse click landed on), not a draw at "wherever the cursor is". `view_offset` (default 0) resolves against that many rows of scrollback above the live viewport, so a click made while the host is scrolled back — the `view_offset` comes through on the `mouse_button` event — lands on the row actually under the pointer. `id` non-null with `json` null means a dangling tag (the id was `destroy_metadata`'d after the cell was tagged) — reported rather than treated as an error, so a caller can tell "untagged" apart from "tagged but the data's gone" |
| `tag_metadata` | notification | `layer?, row, col, metadata_id, focus?` | — | ✅ sets exactly one cell's `metadata_id`, touching nothing else about it — unlike `write_text`/`draw_icon` below, which tag as a side effect of also drawing something. For a client that needs a cell tagged without changing what's drawn there, e.g. `glyphwire-ls` tagging the extra cells a `.natural`-scaled icon visually overflows into so browsing resolves correctly anywhere the icon actually renders, not just its anchor cell. `metadata_id` is required (there'd be no point tagging with nothing) and validated the same as `write_text`/`draw_icon`'s. `focus` (default `false`) additionally marks the cell as its span's *focus* cell — where `find_metadata` lands instead of the span's first visible character; see that row. Any write that sets a cell's `metadata_id` (`write_text`, `draw_icon`, a table repaint) clears the mark, so it is set last, by whoever knows which cell should carry it |
| `find_metadata` | request | `layer?, above?, col?, direction?` | `{found, above?, col?, id?}` | ✅ from content cell `(above, col)`, reports the first visible character of the metadata-id span adjacent in `direction` — `"next"` (default) walks forward in reading order (down / toward the live tail), `"prev"` backward (up into scrollback); anything else errors `InvalidMetadataDirection`. `above` is the scroll-stable coordinate `set_selection`'s points use (positive counts up into retained scrollback, zero or negative is a live-viewport row), so a caller needn't track `view_offset` separately. The span the start cell already belongs to is stepped over — its metadata id, *including* any untagged cells embedded in that id's run (e.g. the inter-column gaps of a `gw-ls -l` row) — as are untagged cells between spans; the landing cell is the next span's **focus cell** if it declared one (`tag_metadata`'s `focus`, or a `focus` table column — see `create_table`), else its first cell carrying a non-blank grapheme, so a leading icon or padding cell tagged with the span's id is skipped (a span with neither falls back to its first cell). The focus cell is what puts the cursor on the first character of the *filename* in a `gw-ls -l` row, whose single span starts back at the permissions column. `found` is false (other fields unset) when there's no further span that way within retained content. The walk runs server-side so a client never round-trips the grid with `get_cells` to scan for spans — `glyphwire-shell`'s Ctrl+PgUp / Ctrl+PgDn scrollback-span navigation is the caller |

`write_text`/`draw_icon` (above) both take an optional `metadata_id` —
tagging is a side effect of drawing, not its own separate call (`tag_metadata`
above is the one exception, for tagging without drawing). A bad id
(unknown or already-destroyed) errors `UnknownMetadata` immediately,
same "fail loud on a bad handle at the point of use" treatment
`UnknownImage`/`UnknownIcon`/`UnknownLayer` already get elsewhere.

## Table

Real server-side state (`core.Table`), not client-composited cells, so a
table stays visible and re-sortable after the program that drew it exits;
that is why it superseded an earlier client-only prototype. A table is a component of
whichever layer it's drawn on (`create_table`'s `layer?` defaults to root,
same convention as every other layer-scoped message), addressed afterward
by the `table` handle `create_table` returns **alone**: the handle is
unique across the context, which remembers the layer for it, so no later
table message takes a `layer` (one an older client still sends is
ignored). The same goes for outlines, rects and nine-patches. `table_set_rows`/`table_set_sort`/
`table_set_style` each repaint immediately (`Table.render`, compiling the
table's current data into ordinary cells on its layer) — there is no
separate "table changed" notification a reader needs to poll for; the
owning layer's `get_cells`/`revision` already covers that, same as any
other draw call.

| Message | Kind | Params | Result | Status |
|---|---|---|---|---|
| `create_table` | request | `layer?, row?, col?, columns: [{name, kind?, sortable?, case_insensitive?, focus?, width, min_width?, h_align?, overflow?}], style?` | table handle | ✅ `row`/`col` default to the layer's cursor, same convention `draw_icon` uses. `columns[].kind` is `"text"` (default) or `"number"` (which `SortKey` variant that column's cells are expected to sort on); `h_align` is `"start"` (default)/`"center"`/`"end"`. `overflow` is `"ellipsis"` (default: one line, cut off with `…`), `"ellipsis_middle"` (one line, the `…` in its middle, for file names) or `"wrap"`: a body cell wider than the column word-wraps onto more lines (`core.WrapIterator`: break at spaces, hard-break an over-long word at a codepoint so a wide character never splits, `\n` forces a break) and its row grows to `max(row_height, row_height / 2 + lines)`, since a wrapped cell's first line is the band's middle line where every other cell's text sits. Icons stay capped to the `row_height` band. Wraps at the nominal `width` (less any icon), not the sort-arrow-widened `headerColWidth`, so a re-sort can't change the table's height under `repaint`'s in-place redraw. Each wrapped line carries the cell's `metadata_id`; only the first gets `focus`. Headers always ellipsize. A client laying out content below a table can size it with the same `glyphwire.wrapLineCount` (gwmd does) or read `table_get_state`'s `painted`. `case_insensitive` (default `false`, `.text` columns only): fold ASCII case when this column is sorted, with a raw-byte tie-break so case-folded-equal keys stay in a fixed order — `glyphwire-ls` sets it on the Name column. `focus` (default `false`): mark this column's body cell as its row's metadata focus cell, so `find_metadata` — and so `glyphwire-shell`'s Ctrl+PgUp/PgDn — lands on the first character of *this* column's value rather than the row's leftmost one. A whole `gw-ls -l` row shares one metadata id, so `glyphwire-ls` sets it on the Name column too; at most one column should carry it (if several do, the leftmost wins). `style` is the same shape `table_set_style` takes (`max_icon_px` included). No rows yet — nothing is painted until `table_set_rows` |
| `destroy_table` | notification | `table` | — | ✅ blanks whatever the table last painted, then frees it and drops it from its layer's paint order. Errors `UnknownTable` |
| `table_set_rows` | notification | `table, rows: [[{display \| spans, sort_key?, icon?, fg?, metadata_id?}]]` | — | ✅ replaces every row wholesale, re-sorts per the table's current sort state, and repaints. **`spans`** (instead of `display`; exactly one of the two, else `InvalidSpans`) is an array of `{text, fg?, bg?, metadata_id?, underline?, underline_color?, strikethrough?}` — `write_text`'s span shape less `scale`/`transparent_bg`, which a table lays out itself — so one cell can strike, underline, colour or link part of its text (gwmd sends every cell this way, so `~~struck~~`, inline code and each link inside a cell draw as they do in a paragraph). The span texts joined are the cell's `display`: what sizes the column, wraps or ellipsizes, and is the default `sort_key`. The server keeps each span as a byte range over that string (`core.CellRun`), so a wrapped line or an ellipsized cut still finds each glyph's span. A span's omitted `fg`/`metadata_id` are the cell's and an omitted `bg` is the row's (an `alt_row_bg` stripe, or transparent); `underline`/`strikethrough` are per span only. Alignment padding takes the cell's plain `fg`/`metadata_id` with no line, and a `…` takes the style of the glyph before it, so a cut-off struck run stays struck to the column's edge. Every cell write sets the cell's whole style, decoration included, so a re-sort or `table_set_rows` never leaves a stale line on a repainted cell. `sort_key` is a bare JSON number or string (a number sorts numerically, a string lexically), defaulting to a copy of `display` when omitted. `icon` is an icon-registry name, resolved the same way `draw_icon`'s `name` is (errors `UnknownIcon` immediately on an unrecognized one) — drawn alongside that cell's `display` text, not in a separate column, and composited *over* the row's background (it lands in the cell's `fg_icon`, so an `alt_row_bg` stripe stays unbroken behind it and a `row_height > 1` `.natural`-scaled icon's overflow paints over the neighboring rows' backgrounds). The icon is drawn `draw_icon`'s `scale: "natural"` capped to `row_height` cell-heights (and further to `style.max_icon_px` if that's set and smaller), so even a default `row_height` of 1 fills the row's line rather than shrinking to `"fit"` one cell; it falls back to a one-cell `"fit"` only when the session's cell pixel metrics are unavailable. A row's cell count must match the table's column count, or this errors `TableRowShapeMismatch` |
| `table_set_sort` | notification | `table, column?, direction?` | — | ✅ `column: null` or `direction: "none"` (the default) both mean "back to insertion order"; otherwise `"ascending"`/`"descending"` on that column's `SortKey`. Repaints **in place** (`core.Table.repaint`) — the row set is unchanged, so it redraws the table at its current position without scrolling the layer a second time. It writes every row wherever that row currently sits — live viewport, retained scrollback, or straddling the two — so a re-sorted table stays consistent when it scrolls back into view and the header keeps its arrow whether or not the header is still on screen; only rows older than retained history are lost. The active sort column's header draws a direction arrow after its name (`"Name ▴"` / `"Name ▾"`) and widens by two cells so the arrow never clips the name; a merely `sortable` column that isn't the current sort shows nothing extra. This is also the mutation glyphwire-host runs itself on a header click (see Table interactivity below) |
| `table_set_style` | notification | `table, style` | — | ✅ replaces the table's whole style (`borders`, `header_separator`, `box_style`, `alt_row_bg`, `header_fg`, `header_bg`, `column_header_bg`, `row_height`, `max_icon_px`) and repaints — e.g. the message a future "checkbox for alternating row colors" UI would call. `max_icon_px` (optional) is an upper bound in pixels on a body icon's rendered height: a body icon is normally capped to `row_height` cell-heights, and this caps it further, so a tall `-l -L` row still renders a modest icon regardless of the source art's resolution. `column_header_bg` (optional) is an array of colours (or `null`s) by column index: a non-null entry is that column's header cell background in place of `header_bg`, so a client can light one header cell (gwmd marks the header a search hit is in this way); the gaps between columns and any column past the array's end keep `header_bg`. `table_get_state` reports it back, omitted when empty |
| `table_get_state` | request | `table` | `{columns, row_count, sort_column, sort_direction, style, painted: {row, col, rows, cols}, revision}` | ✅ structured config, not rendered cells — those are already readable through the owning layer's `get_cells` (a table paints into ordinary cells). Each `columns[]` entry reports `name, kind, sortable, case_insensitive, focus, width, min_width, h_align, overflow`. For a future client that needs to know e.g. which columns are sortable before deciding what a header click should do. `painted` is the table's actual on-screen footprint (`core.Table.painted`) — `painted.row + painted.rows` is the first row below the whole table, border included if bordered, for a caller that wants to place its own next content there instead of overwriting the table (e.g. `glyphwire-ls -l`'s next shell prompt). A table taller than the viewport renders top-down and scrolls the layer as it goes (terminal-style), so its footprint fills the visible area (`painted.row` 0, `painted.row + painted.rows` == layer height) with the header + earliest rows now in scrollback — a caller placing follow-on content should see there's no on-screen row past the table and make room itself (e.g. `glyphwire-ls -l` emits a newline for the gap before the next prompt) rather than pass an absolute row past the bottom |

### Table interactivity

**Header-click sorting is live, driven by glyphwire-host directly.** A
left click on a `sortable` column's header cell cycles that column's sort
through the same three states `table_set_sort` exposes — ascending →
descending → back to insertion order — and repaints the table in place;
the host consumes the click so it isn't also delivered to glyphwire-shell
as a grid click. No wire message is involved: a table is real
server-side state (`core.Table`), so `Table.cycleSortOnColumn` +
`Table.repaint` is all it takes, and (unlike the `get_metadata`-driven
click resolution `glyphwire-shell`'s `activateSelectionAt` uses) it works
with no client running — which is what `glyphwire-ls -l` needs, since it
exits the moment the table is drawn. The click resolves through the
table's pinned `top_live` (which `Layer.scrollOne` and `Layer.resize`
keep accurate as output and window changes move the table) plus the
layer's scrollback offset, so it works wherever the header is actually on
screen — including after output has scrolled the table, a window resize
has shifted it, or the user has scrolled the view back to reach the
header. The re-sort itself rewrites every row of the table wherever it
sits, viewport or scrollback, so scrolling back shows it consistently
sorted. This works on **any layer of the visible context**, not just its
root: the pointer is resolved against the top-most visible layer whose
bounds contain it (matching how the renderer composites them) and only
that layer's tables are tested, so a `gw-ls -l` table lands a header
click whether it was drawn on a plain shell session's root layer, in a
`gmux` pane, or in `salacommander`'s embedded `gw-shell --embed` panel.

Other table interactivity (a checkbox toggling `alt_row_bg`, say) still
isn't wired — `table_set_style` exists for a future client to call.

## Outline

A collapsible tree of text rows, and the second layer component after
Table. Real server-side state (`core.Outline`) that compiles into ordinary
cells, addressed by the `outline` handle `create_outline` returns
alongside the usual optional `layer` — the same pairing a table needs,
since an outline lives in that layer's own `outlines` map rather than
being globally addressable.

Where a table is a fixed block whose height only its row *set* can change,
an **outline's height changes whenever a node toggles**, so it is the one
component that reflows the layer around itself (`core.Layer.reflowAt`).
See "How expanding moves the grid" below — it is the part worth
understanding before using this.

The node list is **flat, with a `depth` per node** — a tree view's display
list, not a recursive structure. A collapsed node hides the contiguous run
of nodes after it with a greater depth. That gives arbitrary nesting for
one wire shape, and makes a detail row (a grep hit's context line) simply
a non-collapsible node one level deeper rather than a second concept.

| Message | Kind | Params | Result | Status |
|---|---|---|---|---|
| `create_outline` | request | `layer?, row?, col?, width?, style?` | outline handle | ✅ `row`/`col` default to the layer's cursor, same convention `create_table`/`draw_icon` use; `width` defaults to the rest of the layer's width from `col`. No nodes yet — nothing paints until `outline_set_nodes`, exactly as a fresh table paints nothing until `table_set_rows` |
| `destroy_outline` | notification | `outline` | — | ✅ blanks whatever the outline last painted, frees it, and drops it from its layer's paint order. The rows it occupied are left **blank rather than closed up**: collapsing them would move content the caller didn't ask to move, and a client that wants the space back collapses the outline first. Errors `UnknownOutline` |
| `outline_set_nodes` | notification | `outline, nodes: [{depth, runs, icon?, metadata_id?, collapsible?, collapsed?}]` | — | ✅ replaces every node wholesale and draws fresh at the anchor, scrolling the layer terminal-style — the same `render` path `table_set_rows` takes. Collapse state travels **with** the new nodes rather than carrying over from the old ones: a client replacing the list knows what it wants shown, and matching old state onto new nodes would need an identity a flat list doesn't have. `icon` is an icon-registry name resolved like `draw_icon`'s (`UnknownIcon` on an unknown one) |
| `outline_set_collapsed` | notification | `outline, node, collapsed?` | — | ✅ the height-changing mutation. An omitted `collapsed` **toggles**, which is what both the host's own marker click and a client keybinding want far more often than a set. Reflows the layer and redraws the outline. A `node` past the end reports `OutlineNodeOutOfRange`; a non-collapsible node is a silent no-op. **Scrolls the layer's view back to the toggled node** if it landed off screen, and broadcasts the move as a `scroll` notification — see "Keeping the toggled node in view" below. Toggling a node currently hidden under a collapsed ancestor changes its stored state without moving anything on screen, so it is already open when its parent expands |
| `outline_set_all_collapsed` | notification | `outline, collapsed, depth?` | — | ✅ every collapsible node, or every one at `depth`, in **one** reflow and one repaint instead of the N a client would pay sending one `outline_set_collapsed` per node. `depth: 1` closes a `gw-grep` run's hits while leaving its files open; an omitted `depth` closes everything. Follows the view the same way `outline_set_collapsed` does, but anchored on the outline's **top row** — a whole-list change has no one node to point at |
| `outline_set_style` | notification | `outline, style` | — | ✅ replaces the whole style (`indent`, `marker_collapsed`, `marker_expanded`, `marker_fg`, `alt_row_bg`, `tag_row`) and repaints |
| `outline_get_state` | request | `outline` | `{nodes, node_count, visible_rows, style, painted, revision}` | ✅ structured config, not rendered cells — those are already readable through the layer's `get_cells`, same as for a table. Each `nodes[]` entry reports `depth, collapsible, collapsed, visible`, where **`visible`** is whether the node is on screen right now (no collapsed node above it in the list is shallower) — derived state a client would otherwise re-walk the list for. `painted` is the on-screen footprint, the same shape and purpose `table_get_state`'s has: `painted.row + painted.rows` is the first row below the outline, for a caller placing its own next content there (`gw-grep` parks the next shell prompt with it) |

**Node runs.** A node's `runs` is `write_text`'s `spans` shape —
`[{text, fg?, bg?, metadata_id?}]` — written back to back as the row. That
is what lets a grep hit colour its line number, its matched bytes and its
tail differently in one row without the server knowing what a match is. A
run's omitted `fg` takes the layer default; its omitted `bg` takes the
row's own background (an `alt_row_bg` stripe, or transparent); its
omitted `metadata_id` takes the node's, so a whole row resolves to one
span unless a run says otherwise. With the style's `tag_row` false
(default true) the node's id covers only its icon and the space after it,
and a run is tagged only by its own: `gw-ls --tree` tags the icon and the
name that way, and leaves the rest of the row untagged.

**Rows are clipped, never wrapped.** A row wider than the outline's
`width` is cut. One row stands for one source line, and a minified
2000-column line wrapping to thirty rows would bury the rest of the
results. A client that wants wrapped body text can pre-split it into
several nodes at the same depth (`glyphwire.wrapLineCount` measures the
same way the server would).

**The marker gutter.** Every node reserves two cells for its ▸/▾ marker at
its own indent column (`core.outline_marker_cols`) — a non-collapsible
node pads them with blanks, so its text still lines up under its
siblings'. Total indent for depth *d* is `d * style.indent + 2`.

### How expanding moves the grid

Expanding a node by *n* rows means the layer's content grows by *n*, and
the viewport's height is fixed, so *n* rows have to leave it. The only
exit that **preserves** them is the top. So:

> Rows at and above the outline shift **up** by *n*, the topmost passing
> into scrollback. Rows **below** the outline do not move at all.

On screen the outline's header rises while the shell prompt under it, a
later command's output and the live prompt all stay put — the same thing
that happens when ordinary output arrives, which is why it reads as
natural rather than as the grid lurching. Growing *downward* would push
the bottom rows off the viewport, where there is no ring to catch them,
and they would simply be lost.

Collapsing is the mirror: the content above comes back down out of
history, the content below stays put. Expanding at a row and collapsing
the same node restores the original grid, which is what makes a toggle
round-trip.

Three limits, all documented rather than worked around:

- Rows pushed past `scrollback_rows` are **evicted**, exactly as they are
  for ordinary output, and a later collapse cannot bring them back. A
  layer created with no scrollback at all loses its top rows outright.
- A collapse needs *n* rows of history to pull down. With less — the
  outline sits near the oldest retained row — the shortfall is taken off
  the bottom instead: the content below moves *up* by the remainder and
  blank rows appear at the bottom. The gap always closes by the full *n*
  either way.
- On the **alternate screen** there is no scrollback ring, so the reflow
  is a no-op.

The layer's **selection is dropped** by a reflow, the same call `resize`
makes for the same reason: the rows it referred to moved by two different
amounts depending on which side of the split they sat on, and a selection
spanning the split has no correct answer at all.

### Keeping the toggled node in view

Growing upward has one consequence worth handling rather than
documenting away: a node opened near the top of the window pushes itself
off it, so you click a triangle and the thing you clicked leaves — while
the bottom of the screen, where nothing moved, sits unchanged.

So a toggle that leaves the opened node off screen **scrolls the layer's
view back to it**. It is the *view* that moves, not the content:
`view_scroll` is the display-only scrollback offset (see `scroll_view`),
so nothing in the grid is disturbed and scrolling forward returns to the
live tail as usual. The move is reported as an ordinary `scroll`
notification, so a subscriber — glyphwire-shell tracks this — stays in
step, exactly as it would for a wheel tick or a `scroll_view` call.

**It follows the node you toggled, not the outline's top row.** This is
the part that matters on real content: a `gw-grep` run is one outline
hundreds of rows tall, and anchoring on its first row would fling the
view back to the first file every time you opened a hit further down the
list. What has to stay put is the hit you opened.

The target is the node **and whatever it now shows** — its
currently-visible descendants — so expanding a hit reveals its whole
context block rather than just its own line. When that block is taller
than the window, the node's own row takes the top of it, since reading
starts there.

It is **ensure-visible, not scroll-to-node**: the view moves to the
nearest offset that fits the block in the window, so a toggle that needed
no scrolling does not jolt the view for nothing — opening a hit near the
bottom of the window usually needs no move at all, because the expansion
pushes its body up into view by itself. A collapse rarely needs a
correction either, because pulling rows back out of history walks
`view_scroll` down with them.

`outline_set_all_collapsed` has no single node to point at, so it anchors
on the outline's top row instead.

This needs a scrollback ring to move through, so it applies to a shell's
root layer and to any layer created with `scrollback_rows > 0`. On a TUI
pane created with none there is nothing to scroll and the outline just
grows within the layer the client sized for it — the client owns its own
scrolling there.

### Outline interactivity

**Marker clicks are live, driven by glyphwire-host directly**, the same
way table header sorting is and for the same reason: an outline is real
server-side state, so a toggle is `Outline.setNodeCollapsed` plus a
repaint with **no client running**. That is the whole point of the
component — `gw-grep` paints its results into the shell's scrollback and
exits, and the hits stay expandable afterwards.

Only the **two marker cells plus the indent step to their left** take the
click: a lone ▸ is a small target, and the blank cells either side of it
are whitespace no other click wants (a depth-0 node has no indent, so it
is just the two cells). A press anywhere else on the row is left
unconsumed, so it still reaches glyphwire-shell as a grid click where the
node's `metadata_id` resolves it: the marker expands the hit, the text
opens the file. This is the same split table header clicks already have,
and it is why the marker gutter is a fixed two cells rather than a style
knob.

The click resolves through the outline's pinned `top_live` (which
`Layer.scrollOne` / `unscrollOne` / `resize` / `reflowAt` all keep
accurate as output and window changes move it) plus the layer's scrollback
offset, so it works wherever the row is actually on screen — after output
has scrolled the outline, after a window resize, or after the user has
scrolled the view back to reach it. Like table header clicks it works on
**any layer of the visible context**, resolved against the top-most
visible layer whose bounds contain the pointer (`host/hit.zig`).

There is no keyboard path in the host itself. A client that wants one
either binds a key and sends `outline_set_collapsed`, or names a cell with
`activate_at` (below) and lets the server work out what is there.

### `activate_at`: the keyboard form of both clicks

| Message | Kind | Params | Result | Status |
|---|---|---|---|---|
| `activate_at` | request | `layer?, row, col, view_offset?` | `{action, offset, row?}` | ✅ resolves the **screen** cell `(row, col)`, with the layer scrolled back `view_offset` rows (same coordinates as `get_metadata` / `toggle_highlight`). A sortable table header there cycles its sort and repaints in place (`action: "sorted"`). Otherwise an outline node picked there toggles (`"toggled"`), with the same reflow, view follow and `scroll` broadcast as `outline_set_collapsed`. Nothing to act on is `"none"`. `offset` is the layer's view offset afterwards; for `"toggled"`, `row` is the toggled node's screen row at that offset (absent when it ended up off screen) |

glyphwire-shell sends this on **Enter while browsing scrollback**, before
it looks at marks or the cell's open action, so a `gw-ls -l` header sorts
and a `gw-grep` run expands from the keyboard exactly as they do with the
mouse. The shell uses `row` to put its browse cursor back on the node,
since the reflow moved it.

Picking a node is slightly **wider than a click**. A collapsible node
toggles when the cell is on its marker, as a click does, **or anywhere on
a row with no `metadata_id`**. A `gw-grep` file row has nothing to open,
so Enter anywhere on it means "expand this". A tagged row (a hit) only
toggles from its marker; anywhere else Enter falls through to its open
action. Server-side for the same reason `toggle_highlight` is: the client
never scans the grid to find a header or a node.

## Rect

A first-class overlay primitive: a plain coloured box (filled or
outlined), positioned in pixel space on a layer rather than the cell
grid. A component of the layer it's drawn on, like Table. It exists for
gw-read's mokuro highlight boxes, which neither box-drawing characters
nor a cell-anchored span can place off the cell grid. gw-read now draws its OCR region marks and its Anki crop
box (four translucent filled rects shading the page around an outline) as
rects on the page layer itself, so they pan with `scroll_offset` for free.
All three messages are batchable; `Client.Batch.createRect` returns a slot
resolved with `BatchResults.rectHandle`, so a page's worth of rects costs
one round trip.

| Message | Kind | Params | Result | Status |
|---|---|---|---|---|
| `create_rect` | request | `layer?, x, y, w, h, color: {r,g,b,a?}, line_width?, filled?` | rect handle | ✅ `x`/`y`/`w`/`h` are pixels in the layer's own content coordinate frame — the same frame `draw_image`'s per-cell offsets sample within one cell, generalized to the whole layer — so a rect pans for free when the layer's `scroll_offset` moves, exactly like image cells and text do. `line_width` (default `1`) only matters when `filled` (default `false`) is `false` — the outline's stroke thickness in pixels, drawn as four non-overlapping strips so a translucent `color` doesn't double up at the corners. Renders immediately; nothing further to configure. Errors `UnknownLayer` for an unresolvable `layer` |
| `update_rect` | notification | `rect, x?, y?, w?, h?, color?, line_width?, filled?` | — | ✅ merges only the fields actually sent — an omitted field keeps its current value, unlike `create_rect`'s fields (all required, no "unchanged" concept applies there). Moving a rect only needs `x`/`y`. Errors `UnknownRect` |
| `destroy_rect` | notification | `rect` | — | ✅ removes the rect; it stops painting immediately. Errors `UnknownRect`. Batchable |

No ownership check on any of the three — a rect is layer-scoped passive
presentation data, same treatment `create_table`/`destroy_table` get.
Composited as its own quad batch, drawn last in the layer's draw order
(after text) so an overlay rect sits visibly on top of everything else
the layer paints — unlike the selection/highlight tints, which are drawn
*under* text so the text pass stays readable over them. There is no
`get_rect`/`rect_get_state` yet; nothing has needed to read a rect back.

### Drag out

Dragging something out of the window into another program: a file from a
`gw-ls` listing or a salacommander pane onto Kate, Audacious or a file
manager. The other half of drag-and-drop from the drop target below, and
the one the host does own: the OS drag starts from the host's window, so
only the host can begin it. glyphwire-host does it on Wayland only (SDL3
has no drag source, so `host_eng/wayland_drag.zig` speaks
`wl_data_device` itself on SDL's connection); elsewhere both ways in are
accepted and do nothing.

A payload is `{uris, label?, icon?}`: full URIs (`file:///home/me/a%20b.mp3`,
percent-encoded — `applib.entries.fileUri` builds them), offered as
`text/uri-list` and, newline-separated, as `text/plain`; `label` and
`icon` (a catalog name) are drawn on the card that follows the pointer,
which defaults to the first URI when `label` is absent. The drag offers
the copy action only.

There are two ways in, because the client that made the cells may be
long gone:

- **A tagged span.** `create_metadata`'s `drag`. An Alt+left press on a
  cell carrying such an id is the host's: the press and release never
  reach a client, and the drag starts once the pointer travels 6 px with
  the button held. `gw-ls` tags every entry this way, so a listing stays
  draggable from scrollback after `gw-ls` exits — the same reasoning that
  keeps its tables sortable. When the pressed span is highlighted
  (gw-shell's marked set, `set_highlight`), the drag carries every
  highlighted span's URIs in id order, labelled "N files".
- **`start_drag`.** A live client that knows more than one cell can say.
  salacommander gets the Alt+press like any click and answers with the
  marked set (when the row is marked) or the row. The host arms it only
  while the left button is still down, measures the 6 px from that press,
  and drops a request that arrives after the release.

| Message | Kind | Params | Result | Status |
|---|---|---|---|---|
| `start_drag` | notification | `uris, label?, icon?` | — | ✅ queues the payload on the sender's context for the host, replacing one it hasn't taken; the host takes it only from the focused context, only with the left button held. An empty `uris` errors `EmptyDrag`. Batchable. `Client.startDrag(DragSpec)` / `Batch.startDrag` |

Once the OS drag begins the compositor moves the pointer off the window,
and SDL releases the held button, so a client that had the press gets its
release as usual.

### Drop target

The highlight a drag-and-drop shows over where it would land
(`core.Layer.drop_target`, one per layer). glyphwire-host never sees the
drag itself: the client tracks the button and pointer, works out the
target and sends it. What the host adds over a client drawing its own
`create_rect` is consistency and cell coordinates: every program's drop
target is the theme's `drop_target` colour at `host.conf.lua`'s
`drop_target_opacity`, with no pixel arithmetic on the client's side.
zoe uses it while a tab is dragged: an insertion bar between two tabs on
a strip, or the whole buffer pane of another editor group.

| Message | Kind | Params | Result | Status |
|---|---|---|---|---|
| `set_drop_target` | notification | `layer?, mode, row?, col?, rows?, cols?` | — | ✅ `mode` `"layer"` washes the layer's whole visible area; `"cells"` washes `rows` × `cols` content cells from (`row`, `col`); `"insert"` draws a bar (a quarter of a cell wide, at least 2 px, centred on the boundary but never left of the layer) on the left edge of content column `col`, `rows` tall from `row`, where `col` may be one past the last column; `"none"` clears it. `rows` / `cols` absent or null mean 1. Coordinates are content cells translated by the layer's scroll offset, i.e. screen cells on a `client` scroll-mode layer. The wash is `drop_target` at `drop_target_opacity` (default 0.25, clamped 0.05..1); the bar is solid `drop_target`. Both draw in the layer's `rects` batch after its overlay rects, so over everything the layer paints, and fade with the layer's `opacity`. Re-sending the current target leaves the layer's render cache alone (a drag sends one per pointer move). A `cells` / `insert` target missing `row` or `col`, or an unknown `mode`, is `InvalidDropTarget`; an unknown layer `UnknownLayer`. Batchable. `Client.setDropTarget(layer, ?DropTarget)` / `Batch.setDropTarget` |

## Nine-patch

A panel background drawn from one `.9.png` image and placed on a cell
rect: the four corners stay at their **native pixel size**, the edges
stretch along their long axis, and the centre stretches both ways.
Replaced `draw_box`, whose nine separate tiles each filled exactly one
cell, so a corner took the cell's aspect ratio (usually about 1:2) and a
rounded or alpha-feathered corner came out squashed. Like a rect, a
nine-patch is a component of the layer it's drawn on, not cells, so the
host can size the corners in pixels at render time; unlike a rect it is
**placed by cell rect**, because the thing a client frames is a run of
cells, and the host turns that into pixels with the live cell size, so a
font resize keeps the panel on its cells.

It composites directly above the layer's `background` property and
**under every cell background**, so a selected or highlighted row inside
a dialog still shows and text written with the default (transparent)
`bg` shows the panel through it. It pans with `scroll_offset` like a rect
but does **not** follow the root layer's scrollback ring, so it belongs
on a created layer (`gw-notify` draws its toast on one); the
demo's panel in the shell's scrolling output frames itself with the
`box/*` border tiles via `draw_icon` instead.

Styles are files, not wire data. At startup `glyphwire-host` loads every
`<name>.9.png` directly under its bundled `assets/ninepatch/` and then
`~/.config/glyphwire/ninepatch/`, registering it as style `<name>` (a user
file overrides a bundled one). The bundled `dialog` is a top-to-bottom
blue gradient under a rounded white border (`gw-notify`); `panel`
is a dark popup background with a muted rounded border (zoe's Ctrl+P
finder, on a frame layer one cell bigger than the popup); `box` is a thin
rounded outline over a transparent middle. All are generated by
`scripts/gen-ninepatches.py`.

The `.9.png` format is Android's: the image surrounded by a 1px guide
border. **Opaque black** pixels on the top row mark the columns that
stretch, and on the left column the rows that stretch; each must be one
contiguous run (`core.parseNinePatch` rejects a missing or split run, and
the host logs and skips that file). The right and bottom guides (Android's
content padding) are ignored. When a panel is smaller than its two
corners together on an axis, the corners shrink in proportion and the
middle disappears (`core.ninePatchQuads`).

| Message | Kind | Params | Result | Status |
|---|---|---|---|---|
| `create_nine_patch` | request | `layer?, row, col, rows, cols, style` | nine-patch handle | ✅ `row`/`col`/`rows`/`cols` are cells in the layer's content frame (required, no cursor default). Renders immediately. Errors `UnknownNinePatchStyle` for an unregistered `style`, `UnknownLayer` for an unresolvable `layer` |
| `update_nine_patch` | notification | `nine_patch, row?, col?, rows?, cols?, style?` | — | ✅ merges only the fields sent, like `update_rect`: moving a panel needs only `row`/`col`, resizing only `rows`/`cols`. Errors `UnknownNinePatch`/`UnknownNinePatchStyle` |
| `destroy_nine_patch` | notification | `nine_patch` | — | ✅ removes it; it stops painting immediately. Destroying the layer destroys its nine-patches too. Errors `UnknownNinePatch` |

All three are batchable; `Client.Batch.createNinePatch` returns a slot
resolved with `BatchResults.ninePatchHandle`. No ownership check, the
same as rects. The style's `.9.png` is catalog art: `destroy_image` /
`update_image` on its handle report `ImageIsIcon`.

## Shadow

The `shadow` layer property (see Property names) exists so a floating
dialog can stand off whatever is under it without the client faking a
shadow. The fake it replaced -- zoe's hover popup had one -- was a second
layer, one row down and two columns right, painted a translucent black:
the offset came in whole cells (about 18px), its edge was hard, a rounded
panel's transparent corner showed the square block behind it, and the
client had to keep that layer's position, size and visibility in step
with the popup's by hand.

The host draws it instead, in pixels, as the first thing in the layer's
own draw order, so it lands above every layer beneath and below
everything the layer paints. It is drawn like a nine-patch: for each
distinct `blur`/`radius`/`color` the host builds one small texture of a
blurred rounded rect (`host/shadow.zig`, cached for the session) whose
corners stay native-sized while the edges stretch over the layer, so a
shadow's cost doesn't grow with the layer and every dialog with the same
look shares a texture.

The shape follows the layer's **rectangle**, not its pixels: set `radius`
to a nine-patch panel's corner radius, and a negative `spread` if the
panel doesn't reach the layer's edge. Casting a shadow from the layer's
real alpha would mean rendering the layer off screen and blurring the
result every time it changed -- possible later, not needed while every
dialog is a rectangle or a panel that fills its layer.

`glyphwire.Shadow.dialog` (x 4, y 12, blur 12, radius 6, black at alpha
150) is the look glyphwire's own programs use: zoe's Ctrl+P finder, hover
and completion popups, salacommander's dialogs, gw-read's help, OCR text,
dictionary and dictionary-build panels, and the notify toast.

## Selection & Clipboard

Real server-side state, like Table — a linear (stream, not rectangular)
text selection lives on a `Layer` (`core.Layer.sel`, a `core.LayerSelection`), and one
session clipboard buffer lives on the `Session`. Selection is server
state so the host's renderer can draw the highlight and any client can
read or move it, the same reason tables are. Endpoints are
content-anchored (`above`, below) because a screen position drifts the
instant the view scrolls or output arrives, while `above` stays pinned to
its text. The clipboard is one buffer glyphwire-host mirrors to the OS,
so the headless server has a working clipboard too. Besides text it can
hold files (absolute paths, and whether they were cut), which the host
trades with desktop file managers in their own formats. Ctrl+Shift+C with
nothing selected broadcasts `copy_request` because the host owns the
selection but not "the current prompt", which only the shell knows.

A **selection point** is `{above, col}`: `above` is how many grid rows
the point sits above the live viewport's top row — positive counts up
into retained scrollback (`above == 1` is the row just above the
viewport), zero or negative is a live viewport row (`-above`). It is
deliberately not a screen position: `above` is anchored to the content,
so a selection stays pinned to its text while the view scrolls, and the
server shifts both ends as fresh output pushes rows into scrollback. An
end scrolling off the top of retained history, or a `resize`, drops the
selection.

**Wide characters are never split.** A point is a raw cell and may sit on
either half of a 2-cell East Asian character (a drag doesn't know where
glyphs fall, and neither does a client computing columns itself). What
the selection *covers* snaps outward instead: a start on a spacer moves
back onto its lead, an end on a lead takes in its spacer. The renderer's
tint (`LayerSelection.colRange`) and `get_selection_text` share the same
snap, so they always agree on whole characters. The stored points and
the `selection` notification report the raw cells as set.

**Scaled text selects by glyph row.** A `write_text` `scale` glyph draws
down over the `scaledPitch - 1` rows below its own, and those rows carry
no text. A point on one of them (a drag's pointer is on the lower half of
an enlarged line about as often as the upper) resolves to the glyph row
above it, so dragging onto the lower half of a line selects that line
rather than starting a phantom one, and a start or end inside a scaled
glyph's blank fill snaps to the whole glyph, the same way a wide
character's spacer does. The tint then covers every row the selected
glyphs draw into, and `get_selection_text` skips the fill and the rows
below.

**Each row stops at its text.** A row's tint and copied text run from
the row's first selectable cell to its last non-blank one, not out to the
layer's edge: a selection wrapping onto the next line shows as two pieces
that end where the words do, and a blank row inside the selection tints
nothing. Cells written with `write_text`'s `selectable: false` (a panel's
border and pad) are never tinted or copied, and a row made only of them
contributes no line to the copied text.

**Any layer can hold one, and glyphwire-host's own drag now finds them.**
Every message below takes a `layer?`, and always has; what changed is the
host side. A left-drag hit-tests the topmost visible `create_layer` layer
under the pointer and selects *that* layer's text, falling through to the
root grid only when the drag started over bare root — so a popup, a
sidebar or a reader's text panel is selectable without the client running
its own drag loop. A `create_layer` layer has no scrollback ring, so its
points are simply the negated content row (the viewport row plus the
layer's own `scroll_offset`); the edge auto-scroll during a drag stays a
root-only gesture, and a drag off the edge of a popup pins to its last
cell instead. Ctrl+Shift+C copies whichever layer actually holds a
selection, not root's — including one a *client* set with
`set_selection`, which is how `gw-read`'s OCR dialog is copyable even
though its context is client-owned and the host leaves that drag to the
client. Keyboard selection mode (Ctrl+Shift+Space) is still root-only:
it starts at the root cursor and walks the root grid.

**Across panes there is one selection.** A press in an unfocused pane
focuses it before the drag is resolved, so the drag selects in the pane
it started in. A root-grid drag works in that pane's own rows and
columns, clamps to its edges when the pointer wanders over a divider or a
neighbour, and auto-scrolls at the pane's top and bottom rows rather than
the window's. It doesn't auto-scroll at all while a full-screen program
owns the pane (alt screen, a scroll region, or application cursor keys),
which has no scrollback view, and it places its points against the view
the pane is drawn at there, the live screen. Starting a host selection (a drag, a click, or keyboard
mode) clears every other selection in the session, on any layer of any
pane's context, broadcasting `selection` with `active: false` when there
was one. Ctrl+Shift+C reads the visible context's selection first and
then any other context's, so a selection left in a pane the keyboard has
since moved away from still copies, and copying clears it wherever it is.

**On the alternate screen** (`?1049` and friends, where vim, nano and
less draw) a selection's points name rows of the alt screen, which has no
scrollback: the tint, `get_selection_text` and Ctrl+Shift+C all read what
is on screen, not the primary buffer kept underneath. Switching screens
either way drops the layer's selection, since the cells it named are no
longer the ones shown.

**A selection follows a region scroll.** Whenever live rows scroll inside
a band (a line feed at a scroll region's margin, `SU`/`SD`, `IL`/`DL`,
reverse index, anything on the alt screen, and `move_content`), a
selection inside the band moves with its text. An end pushed past a
margin is clipped to it (the band has no scrollback, so that text is
gone), and a selection that scrolls out entirely is dropped. One that
only partly overlaps the band, running on into rows that didn't move
(vim's status line), is dropped too, since it can't follow both halves.
These moves send no `selection` notification, the same as the primary
screen's scrollback scroll.

| Message | Kind | Params | Result | Status |
|---|---|---|---|---|
| `set_selection` | notification | `layer?, anchor: {above, col}, active: {above, col}` | — | ✅ starts or replaces the layer's selection (root when `layer` omitted). Broadcasts `selection` |
| `update_selection` | notification | `layer?, active: {above, col}` | — | ✅ moves only the active (dragging) end; a no-op if nothing is selected. Broadcasts `selection` |
| `clear_selection` | notification | `layer?` | — | ✅ broadcasts `selection` (inactive) |
| `get_selection` | request | `layer?` | `{active, anchor?: {above, col}, active_end?: {above, col}}` | ✅ `active` false ⇒ nothing selected, the two point fields absent |
| `get_selection_text` | request | `layer?` | `{text}` | ✅ the selected text: interior rows taken whole, first/last row clipped to the start/end column, each row's trailing blanks trimmed, rows joined with `\n`, a wide character's spacer half and a scaled glyph's fill (and the rows it draws down into) skipped, `selectable: false` cells left out and rows made only of them dropped. `""` when nothing (or a zero-width selection) is selected |
| `set_clipboard` | notification | `text, files?, cut?` | — | ✅ replaces the session clipboard (`core.Session.clipboard`) and bumps its serial. glyphwire-host mirrors it to the OS clipboard on its next frame. **`files`** (absolute paths) makes it a file manager's copy: the host offers them as `text/uri-list`, `x-special/gnome-copied-files` and, with **`cut`** (default `false`), `application/x-kde-cutselection`, so Dolphin and Nautilus can paste them, with `text` under the plain-text types for anything that only takes text. A relative path reports `InvalidClipboardFiles` and changes nothing. Without `files` the clipboard is plain text and `cut` is ignored; a plain-text set drops any files held before |
| `get_clipboard` | request | *(none)* | `{text, files, cut}` | ✅ the session clipboard. `files` is `[]` and `cut` `false` unless it holds files, from a `set_clipboard` or from another program: glyphwire-host reads the OS clipboard into the session whenever another program takes it (SDL's clipboard-update event), taking local `file://` URIs from a `text/uri-list` and the cut from either verb format, so a program can paste a file manager's copy with a key of its own (salacommander's Ctrl+V). A cut is the paster's to use up, by setting the clipboard again. From a remote session's connection it reports `RemoteNotAllowed` when the host's `remote_clipboard_read` is false (on by default) |

## Highlights

A tinted **set of metadata ids** on a `Layer` (`core.LayerSelection.highlighted_ids`),
separate from the selection: many at once, and the copy path never touches
them. glyphwire-shell uses it to mark `ls` entries for a multi-open. It's
stored as ids, not cell ranges — the renderer tints any cell whose
`metadata_id` is in the set, so a highlight follows its content through
scrollback and survives a `resize` for free, and an id whose cells have
all scrolled out of retained history simply matches nothing (ids are
never reused, so a stale id is harmless). glyphwire-host renders the tint
with the same translucent overlay as the selection.

The client never scans the grid: `toggle_highlight` names a **cell**, the
server resolves it to that cell's `metadata_id` (honouring `view_offset`
like `get_metadata`) and flips it. Every highlight message answers with a
`HighlightState` — `{entries: [{id, json}, ...]}` — carrying every
currently highlighted id together with that id's stored metadata blob
(`json` null for a dangling id), so a client gets what it needs to act on
each entry without a round trip per id.

| Message | Kind | Params | Result | Status |
|---|---|---|---|---|
| `toggle_highlight` | request | `layer?, row, col, view_offset?` | `HighlightState` | ✅ resolves `(row, col)` to a cell's `metadata_id` and flips it in the layer's set (root when `layer` omitted). A cell with no tag leaves the set unchanged |
| `set_highlight` | request | `layer?, ids: [u32, ...]` | `HighlightState` | ✅ replaces the whole highlighted-id set. An empty `ids` clears it |
| `clear_highlight` | request | `layer?` | `HighlightState` | ✅ drops every highlighted id |
| `get_highlight` | request | `layer?` | `HighlightState` | ✅ the layer's current highlighted-id set, unchanged |

## Batch

One `batch` message carries an ordered list of other messages, applied
server-side in a single pass (under the one lock hold the server already
takes per message) so nothing renders a half-updated grid partway
through — the fix for `glyphwire-ls`'s listing visibly painting itself a
band at a time.

| Message | Kind | Params | Result | Status |
|---|---|---|---|---|
| `batch` | notification *or* request | `messages: [{method, params, id?}, ...]` | request form only: `{responses: [<response object>, ...]}` | ✅ |
| `sync` | request | *(none)* | `{}` | ✅ changes nothing; see below |

- **Notification form** (no outer `id`): every sub-message is applied in
  order; no response. A sub-message carrying an `id` still runs, but its
  response is dropped (with a server log line) — use the request form to
  get results back.
- **Request form** (outer `id` present): `responses` has one entry per
  sub-message that carried an `id` *and* whose handler produced a result,
  in sub-message order. Each entry is a complete response object in the
  connection's encoding (`{jsonrpc, id, result}`, or `{id, result}` on
  MessagePack) tagged with that sub-message's own batch-local `id` —
  correlate by matching ids. An id absent from `responses` means that
  sub-message was a notification, or it failed. The host splices each
  handler's encoded response into the reply as-is rather than decoding
  and re-encoding it.
- **Sub-message `id`s are batch-local** — the caller's own numbering,
  scoped to this `messages` array, unrelated to the outer request `id` or
  any other frame's `id`.
- **Best-effort, not atomic.** A sub-message that fails to parse, names a
  batch-invalid method, or errors in its handler is logged and skipped;
  the rest of the batch still runs. "Atomic" means only "one render", not
  all-or-nothing — there is no rollback (core has no transaction
  support), matching how a standalone notification's dispatch error is
  already just logged rather than severing the connection.
- **Disallowed sub-methods:** `batch` (no nesting) and
  `load_image`/`update_image` (on JSON their binary side-channel payload
  can't be framed inside the array; they stay out of a batch on
  MessagePack too, so the rule is the same on both) — all skipped with a
  log line. `destroy_image`
  *is* allowed: it carries no payload, so a client can clear a region and
  release the image it held in one frame. Input / subscription messages (`report_*`,
  `subscribe`, `scroll_view`, …) are accepted but their server→client
  broadcast is suppressed, so a batch is really for draw / layer / table
  / metadata commands.
- **Pane-tree edits are not suppressed:** a batch holding any
  pane-tree edit (a window-scope `replace_split_child`, `set_root_split`, …)
  is followed, once, by the same `pane_layout` and per-connection
  `resize` a standalone edit gets. gmux's rotate swaps every slot in one
  batch so no frame shows a pane in two places, and each moved program
  still learns its new size.
- **Nor are layer-split edits:** a batch holding any split edit
  (`set_split_children`, `replace_split_child`, `set_root_split`, …)
  ends in one `layout` listing every layer any of its edits moved, as
  the edits would have sent standalone. salacommander's zoom narrows its
  pane split and hides the other pane in one batch.
- **Zig client:** `Client.Batch` has every notification method `Client`
  has, under the same name and signature (both alias
  `src/client_ops.zig`'s `Ops`), so moving draws into a batch is a
  `client.` → `b.` swap. The exceptions are `report_*` (their broadcast
  would be suppressed, see above) and `attach_*` (they rebind the
  connection). Request methods differ: on a `Batch` they return a
  `Slot` to read from `send`'s `BatchResults`.
- **A notification-form batch costs one frame and no round trip**, so
  over a remote session (`--ssh`) the budget to watch is *payload*, not
  message count — a full-screen repaint is one frame of tens of
  kilobytes of JSON, which is free on a local socket and is not through
  an ssh channel. `Client.bytes_sent` / `frames_sent` count both, so a
  client can tell which it is spending; `move_content` (Text & Styling)
  is the primitive for redrawing a scrolled pane without resending it.
- **`sync` paces a client to the server.** Messages on a connection are
  applied in order, so `sync`'s reply means everything sent before it has
  been applied. A client that ends each frame's batch with one (request
  form; `Client.Batch.sendSynced`) has at most one frame in flight: input
  that arrives while the server is still applying a frame queues on the
  client and folds into its next one, instead of every input event
  becoming a frame the server applies late. Without it a client that
  draws faster than the server applies -- zoe repainting on every cell of
  a mouse drag -- builds a backlog in the socket, and the screen trails
  the input by however long that backlog takes to drain. The cost is one
  round trip per frame: microseconds on a local socket, the channel's
  latency over `--ssh`, where pacing to it is what keeps frames from
  queueing up in the channel anyway.

## Error reporting

A **request** that fails is answered with a JSON-RPC error response, on
either encoding, and the connection carries on:
`{"jsonrpc":"2.0","id":7,"error":{"code":-32000,"message":"UnknownLayer"}}`
(MessagePack drops `jsonrpc`). `message` is the error's name — a
`DispatchError` such as `ContextAccessDenied`, or the param decoder's
(`MissingField`) — and `code` is `-32601` for an unknown method, `-32600`
for a request-only method sent without an `id`, `-32602` for params that
didn't decode, `-32603` for out of memory and `-32000` for everything the
host understood and refused (`dispatch.errorCode`). The Zig `Client`
returns `error.RemoteError` and keeps the detail in
`glyphwire.client.lastRemoteError()` (`code`, `name()`), per thread.
A failed request sub-message inside a `batch` is still just absent from
`responses`.

A **notification** that fails in its handler is invisible to its sender —
there's no response to put it in; the server logs it. A connection that
wants to know can **subscribe to `"error"`** and pull the failures it
caused with `get_errors`.

| Message | Kind | Params | Result | Status |
|---|---|---|---|---|
| `subscribe` with `"error"` in `events` | request | — | — | ✅ turns on per-connection error capture: from here on, any notification this connection sends that errors in its handler (standalone or inside a `batch`) is recorded in a ring of the last **5**. Not a broadcast stream — nothing is pushed |
| `get_errors` | request | *(none)* | `{errors: [{method, code, seq}], dropped}` | ✅ returns the ring oldest-first, then **drains** it. `method` is the failed notification's method, `code` the `DispatchError` name (e.g. `"LayerPermissionDenied"`, `"UnknownLayer"`), `seq` a per-connection monotonic counter. `dropped` is how many records were lost to a full ring since the last `get_errors`. Empty with `dropped: 0` for a connection that never subscribed to `"error"` |

## Animation

| Message | Kind | Params | Result | Status |
|---|---|---|---|---|
| `animate` | request | `{node, property}, target_value, duration, easing, mode (once/loop)` | animation handle | 🔶 |
| `animation_complete` | notification, server→client | `animation_handle` | — | 🔶 |

## Input

Two independent, separately-subscribable streams (raw events and mapped
actions). Raw key/mouse-button events are
implemented end to end (an input-capturing process reports what it sees;
subscribers get it re-broadcast); `resize`, `scroll` and `mouse_move` are
implemented (the host reports its own window-size / scrollback-view /
pointer changes in-process, subscribers get the new value re-broadcast);
wheel-delta scroll, gamepad, IME, and action maps are all still open.

**Client side: one ordered queue.** `InputListener` queues every
notification it receives — keys, text, mouse, resize, scroll,
`scroll_offset`, layout, pane events, context, terminal replies — as one
`glyphwire.Event` tagged union in arrival order, behind one semaphore.
`listener.next(timeout)` blocks until *any* of them arrives, so a program
needs no poll interval, and a resize that arrived after a keystroke is
handled after it. `ev.deinit(alloc)` frees whatever the variant owns.
Keys and mouse buttons arrive decoded: `KeyEvent.key` is a `glyphwire.Key`
and `MouseButtonEvent.button` a `glyphwire.MouseButton` (`src/keys.zig`),
compared as enums (`k.key == .escape`) and owning nothing. The wire still
carries the names below; a name this build doesn't know (a newer host's
key) decodes to `.unknown` rather than failing.
`KeyEvent.ctrl()`/`shift()`/`alt()`/`super()` read the event's `mods`. There are
no per-stream pollers (a loop that ignored the rest of the queue let it
pile up); the `size()`/`scroll()`/`visibleContext()` caches remain.

| Message | Kind | Params | Result | Status |
|---|---|---|---|---|
| `subscribe` | request | `events: []str` (e.g. `["key", "text", "mouse_button", "scroll"]`), `context?`, `pane?`, `token?` | acked subscription list | ✅ `context` (+ `token`) attaches exactly as `attach_context` would, and wins over `pane`; a refused token fails the subscribe with `ContextAccessDenied` and arms nothing. `pane` (window manager only) binds this connection to a pane at the same time, exactly as `attach_pane` would. Folded in rather than sent separately because `subscribe` is what arms the broadcast fan-out: a connection subscribed but not yet bound would, until the binding landed, be gated against the wrong pane and could receive another program's keystrokes. One message makes that window impossible rather than merely small. An unknown pane is ignored rather than failing the subscribe. Keep reading what you subscribed to: pushes to a connection wait in a per-connection queue on the host, a queued `mouse_move` is replaced by the next one, and a connection that lets more than 8 MiB of anything else pile up is disconnected rather than allowed to hold up the host (see protocol.md §3.2) |
| `report_key` | notification, client→server | `key, pressed` | — | ✅ `key` is a `glyphwire.Key` tag name; an unknown one is recorded and broadcast as `unknown`. **window manager only** over a socket (`NotWindowManager` otherwise), like every `report_*`: anyone else could type into whatever has focus. From whatever process captures input (`glyphwire-host`); see also `Server.reportKey`/`reportKeyRepeat` for a caller reporting in-process rather than over the wire. Deduped against the session's window-wide down-set (a press while already down, or a release while up, is not broadcast), which is why that set is not per-context: a release that arrives after focus moved to another program's context still clears the press it pairs with |
| `report_text` | notification, client→server | `text` (UTF-8 string, ≥1 codepoint) | — | ✅ committed text input, already resolved through the OS keyboard layout / dead keys / IME — the only correct source for a non-US layout, an AltGr combo or CJK. Fanned straight out as `text`; touches no down-set. In-process path: `Server.reportText`. Empty string is dropped |
| `report_mouse_button` | notification, client→server | `button, pressed, px, cell, view_offset?, clicks?` | — | ✅ `view_offset` (default 0) is the root layer's scrollback view offset at click time, carried into the `mouse_button` broadcast so a subscriber can resolve `cell` against the right scrolled-back row (see `get_metadata`). `clicks` (default 1) is the press's click count, passed through unchanged |
| `report_mouse_move` | notification, client→server | `px, cell` | — | ✅ updates `get_input_state`'s cursor fields every call; also fans out a `mouse_move` broadcast, but only when `cell` changed (per-pixel motion within one cell is dropped). In-process path: `Server.reportMouseMove` |
| `get_input_state` | request | — | `keys_down, mouse_buttons_down, cursor_px, cursor_cell` | ✅ one-time snapshot; `InputListener` is the live-updating equivalent, fed by the notifications below. `keys_down` / `mouse_buttons_down` are the real keyboard and mouse, the same whichever context the caller is on; `cursor_px` / `cursor_cell` are the last pointer position reported against the caller's own context |
| `key_down` / `key_up` | notification, server→client | `key, mods` | — | ✅ `mods` is `{ctrl, alt, shift, super}`, left and right folded, **as held when the host routed this event** (from the session's window-global modifier state; a modifier's own press already counts itself). Use it for chords instead of asking `isKeyDown` when the event is consumed: a client that falls behind a quick Ctrl+W would otherwise read Ctrl as already released and handle a plain `w`. Also re-sent (still `key_down`) on typematic repeat for a held key — no separate "this was a repeat" signal on the wire. glyphwire-host synthesizes the repeat (the OS's own never reaches it as a fresh event): **named keys** repeat unmodified — arrows, `page_up`/`page_down`, `home`/`end`, `backspace`, `delete`, `tab`, `enter`, `escape`, `F1`–`F24` — while a **text key** repeats only as a Ctrl/Alt chord (`Ctrl+U`), since a held letter already repeats down the `text` stream. Timing comes from `set_key_repeat` (below), measured from when the host received the press; a host stall with a key held **drops** the repeats it slept through (at most one per frame) rather than sending them as a burst. A release and re-press inside one host frame still arrive as `key_up` then `key_down` (and a tap as `key_down` then `key_up`), and every key held when the window loses focus gets its `key_up` then |
| `set_key_repeat` | notification, client→server | `delay_ms?, interval_ms?` | — | ✅ the typematic repeat cadence glyphwire-host runs at while the issuing connection's active context is **focused**: `delay_ms` is the hold before the first repeat, `interval_ms` the gap between repeats after it (`core.Context.key_repeat`). Equal values mean no initial hold — the first repeat lands one interval after the press, which is what an editor wants (zoe sets it) and what a shell, where a repeat can re-run a command, does not. Governs **both** streams: the `key_down` repeats of named keys and the `text` repeats of held printable keys. **Every arrival also cancels the repeat in flight**: whatever is held stops repeating until it is pressed again, and a focus change does the same. A program only retimes when the meaning of its keys has changed, and the key still held across that change was pressed under the old meaning — zoe's `i` types, so without this the keystroke that switched to insert mode goes on typing itself into the buffer it just opened. So a client whose keys mean different things in different modes should send this on **every** mode change, not only when the numbers differ (zoe does; both its cadences default to 300/30). Both fields absent clears the override and returns the context to the host's default (`host.conf.lua`'s `key_repeat_delay_ms` / `key_repeat_interval_ms`); one alone keeps the other from the current override, or from the protocol defaults (500 / 40 ms) if there is none. The host clamps `delay_ms` to 0..5000 and `interval_ms` to 10..2000. Applies from the next press, never mid-hold. Client API: `Client.setKeyRepeat` |
| `text` | notification, server→client | `text` | — | ✅ committed text (see `report_text`). Subscribe with `"text"`. On the client, `InputListener` merges this with `key_down`/`key_up` into one arrival-ordered queue (`next` / `pollNext`; `Event.isInput` picks out key and text) so "type then Enter" can't reorder. A **held** printable key repeats on this stream at the session's own cadence, not the desktop's: glyphwire-host swallows the OS's text auto-repeat and re-sends the committed text on the same clock that drives `key_down` repeats, so one held key can't run at two rates (see `set_key_repeat`). Text with no key press of its own behind it — an IME commit above all — never repeats, and its OS repeats are passed through untouched rather than dropped |
| `mouse_button` | notification, server→client | `button, pressed, px, cell, view_offset, mods, clicks` | — | ✅ `mods` as on `key_down`. `view_offset` is the scrollback rows shown when the click happened (0 at the live tail) — feed it straight into `get_metadata`'s `view_offset`. `clicks` is 1/2/3 for a single/double/triple click, counted once by the host (400ms, 4px slop; a release carries its press's count) so clients don't each time clicks their own way |
| `mouse_move` | notification, server→client | `{px, cell, mods}` | — | ✅ `mods` as on `key_down`. Sent on a pointer **cell** change (the host coalesces per-pixel motion, which is also the granularity an xterm mouse report needs). Subscribe with `"mouse_move"` — opt-in on its own so a click-only client doesn't get the motion firehose; `InputListener` is the client-side consumer: consecutive moves coalesce into the newest, and past 512 queued moves the oldest is dropped if nothing drains them. glyphwire-shell subscribes session-wide but only consumes it while a pty child has `?1002`/`?1003` motion reporting on |
| `mouse_scroll` | notification, server→client | delta | — | 🔶 wheel-delta stream; separate from `scroll` below, which reports the resolved scrollback view offset, not raw wheel ticks |
| `gamepad_*` | notification, server→client | — | — | 🔶 |
| `resize` | notification, server→client | new `{cols, rows, cell_w, cell_h}` | — | ✅ sent when `glyphwire-host`'s (now user-resizable) window changes size, after the root layer and every base-size-tracking layer have been resized (see Property names' `size` above for the bottom-anchored content behavior). Reported in-process by the host via `Server.reportResize`, same path as `reportKey`; subscribe with `"resize"`. **A font-size step (Ctrl+`-` / Ctrl+`+` / Ctrl+`0`) is also a `resize`:** the window keeps its pixel size and the grid reflows to however many of the new cells fit (`Server.reportFontStep`), and the notification is sent to every client **even when `cols`/`rows` came out unchanged**, since the cells themselves changed. `cell_w` / `cell_h` are one cell's size in pixels for that context (what `get_cell_metrics` returns), so a client that sizes anything in pixels takes them from the `resize` itself rather than asking (there is no separate cell-metrics notification). Every context is caught up, backgrounded ones included, and each client's `resize` carries its own context's size. Only when even the minimum grid (16x4) no longer fits does the host grow the window, on the short axis alone `InputListener` (`Event.resize`, and the `size()` cache) is the client-side consumer |
| `shutdown` | notification, server→client | `{grace_ms}` | — | ✅ sent once when the host window is closing, so a client can flush persistent state and exit cleanly instead of being cut off when the socket closes. `grace_ms` is roughly how long the host waits for this connection's process to exit before it tears down anyway (`Server.reportShutdown`, called from `host/main.zig` after the render loop ends — the `serveForever` thread is still up so the notification still lands). Subscribe with `"shutdown"`; on the client it arrives on the same ordered queue as `key`/`text` (`Event.shutdown`). glyphwire-shell subscribes and treats it exactly like a typed `exit` (flush history + the `zj` database, then return from its prompt loop) |
| `focus` | notification, server→client | `{focused}` | — | ✅ the host's window gained or lost the keyboard (`Server.reportFocus`, from `App.syncWindowFocus` on SDL's focus events). Per connection, not window-wide: `focused` is true when the window has the keyboard **and** the connection's context is on screen in the focused pane (`Server.syncConnectionFocus`), so moving to another gmux pane tells the program left behind as well as the one arrived at. Each connection is sent only its own changes (`Connection.focus_sent`, starting at true); a connection that subscribes while out of focus is told at once. A client assumes it has focus until told otherwise. While its context is unfocused the host draws its caret as a steady hollow `box` whatever `set_caret_shape` asked for, in every visible pane (an unfocused pane's caret used not to be drawn at all); a client that paints its own cursor (zoe's inverted block) is expected to do something equivalent — zoe hands the caret back to the host as a `box`. On the client it arrives as `Event.focus`, which `Event.isInput` excludes: it is a window fact like `resize`, not input |
| `scroll` | notification, server→client | `{layer?, offset, max}` | — | ✅ sent whenever a layer's scrollback view offset moves. `layer` omitted (or `null`) is the root layer — the host's mouse wheel / scrollbar (`Server.reportScroll`) or another client's `scroll_view` with no `layer` (e.g. glyphwire-shell's browse cursor); a handle is a non-root layer's own ring — a `scroll_view` naming a layer, or the host's mouse wheel over a `gmux`-style pane that has `scrollback_rows` but no `scroll_offset` slack (`Server.reportLayerScroll`). Subscribe with `"scroll"`; `InputListener` (`Event.scroll`, the `scroll()` cache, `ScrollEvent.layer`) is the client-side consumer — a root-only subscriber filters on `layer == null`. See Property names' `scroll` above |
| `scroll_offset` | notification, server→client | `{layer, row, col, max_row, max_col}` | — | ✅ a **layer's** viewport moved over its content grid — the host's wheel over that pane or a drag on its scrollbar. On a self-scrolling pane (one with a `content_extent`) this is the host asking the client to move: the virtual offset advanced and the client should redraw its visible rows against the new position. Carries the handle, unlike `scroll`, which is always the root layer's scrollback; carries the maxima so a subscriber can redraw without a follow-up request. Sent only when the offset actually moved, so a wheel spun against the end of the content is silent. Rides the `"scroll"` subscription (a client that wants to know the view moved wants both kinds); `InputListener.next` delivers it as `Event.scroll_offset` |
| `layout` | notification, server→client | `{layers: [{layer, row, col, cols, rows}]}` | — | ✅ every pane whose bounds changed since the last `layout` went out, after the split tree was re-laid-out — a window resize, a divider drag, any of the Splits messages above, or a context coming back on screen (`destroy_context` / `activate_context` / its covering program disconnecting / the host switcher), so a program that was under another while the window resized hears its new bounds when it is revealed. "Since the last notification", not "since the last re-layout": the server re-walks every on-screen context's tree after any pane change without collecting, so a rect applied by one of those silent passes is still owed to the client and still reported here. One notification for a context's whole tree rather than one per layer, so a client redraws once against a consistent set of bounds instead of N times against partially-updated ones; with several window panes, each pane's on-screen context gets its own, sent only to that context's connections (handles are per-context). Subscribe with `"layout"` — its own flag rather than folding into `resize`, since a client with no panes shouldn't have to parse per-layer bounds. `InputListener.next` delivers it as `Event.layout`, and **the caller owns the event** (it carries a slice; `Event.deinit` frees it) |
| `layer_resize` | notification, server→client | `{context, layer, rows, cols}` | — | ✅ the user finished dragging `layer`'s `resize_edge` and wants it `cols` x `rows`; only the dragged axis (height for `top`/`bottom`, width for `left`/`right`) differs from the layer's current size. A client reading one from an older host that sends no `cols` sees 0, meaning unchanged. A **request**, not a fact: nothing has been resized, and the client that owns the layer applies it (`set_property size` and `cell_position`) or not. `context` because layer handles are per-context and this is fanned out to every subscriber; a client checks both. Rides the `"layout"` stream (subscribing to `"layer_resize"` by name sets the same flag). `InputListener` queues it as `Event.layer_resize` |
| `pane_layout` | notification, server→client | `{panes: [{pane, tree, row, col, cols, rows}]}` | — | ✅ every mapped **pane**'s rect within its `tree` (protocol 0.25.0; each tree is a window of its own, with its own cells), sent whole after every pane-tree edit, window resize or pane cull (not a diff: a manager can replace its record outright, and a missed one is corrected by the next). Hidden panes (a zoom's others, a pane not yet placed) are left out. The window-level counterpart of `layout`, and the only message in the protocol that reveals pane geometry — a window manager subscribes to it and nothing else has a reason to. Subscribe with `"panes"`. `InputListener.next` delivers it as `Event.pane_layout`, and the caller owns the event |
| `pane_exit` | notification, server→client | `{pane, status}` | — | ✅ the program `spawn_in_pane` started in `pane` has finished, and nothing is left above the pane's base context to hold it open (a switcher-spawned shell, or a program's own screen): until then it is held back (`PaneProcs.deferred_exits`) and the host brings the most recent of those up over the dead base. The pane itself is untouched: it belongs to the manager, not to the program, so closing it is the manager's decision. Subscribe with `"panes"`; `InputListener.next` delivers it as `Event.pane_exit` |
| `pane_focus` | notification, server→client | `{pane}` | — | ✅ the focused pane changed, by whatever changed it: `focus_pane`, the host's click-to-focus (`Server.focusPane`), the context switcher, or a fallback when the focused pane went away. Sent once per actual change (`Server.reportPaneFocusIfChanged` compares against the last one reported, checked after every dispatch). A manager that tracked focus only from its own `focus_pane` calls acted on a stale pane after a click (gmux's `z` zooming the previous pane). Subscribe with `"panes"`; `InputListener` queues it as `Event.pane_focus` |
| `close_tree_request` | notification, server→client | `{tree, merge}` | — | ✅ the user closed the glyphwire-host window showing `tree` (protocol 0.25.0) and answered its prompt: `merge` true to keep the programs (move the tree's panes into the root tree, the main window), false to close them. Sent to the manager only (`window_manager` delivery). The manager does it and then `destroy_tree`s, which is what closes the window; one that ignores it leaves the window open. Subscribe with `"panes"`; `InputListener` queues it as `Event.close_tree_request` |
| `split_context_request` | notification, server→client | `{pane, context, axis}` | — | ✅ glyphwire-host's context switcher asks the window manager to give `context` (now in `pane`'s stack) a pane of its own beside `pane` (protocol 0.20.0): `axis` `"row"` puts it to the right (the switcher's `v`, a vertical split), `"column"` below (`h`). Sent to the manager only (`window_manager` delivery), and only while one holds the role — the switcher offers the keys only then, and never for a pane's base. The manager answers by splitting and `move_context`, or ignores it. Subscribe with `"panes"`; `InputListener` queues it as `Event.split_context_request` |
| `move_context_request` | notification, server→client | `{pane, context}` | — | ✅ glyphwire-host's context switcher (`m`) asks the window manager to move `context` (now in `pane`'s stack) into another pane that already exists (protocol 0.28.0). Which pane is the manager's to find out: gmux has the user pick one with an arrow, a click or `M` for the next window. Delivered, and offered by the switcher, exactly as `split_context_request`. The manager answers with `move_context`, or ignores it. `InputListener` queues it as `Event.move_context_request` |
| `window_key_down` / `window_key_up` | notification, server→client | `{key}` | — | ✅ a named key that followed the registered window prefix (an arrow, Enter, an `F`-key — or a printable key with Ctrl/Alt held, which commits no text), so it is a window command rather than input for any program. **Addressed to the manager, never broadcast** — a window command has exactly one recipient by definition. Subscribe with `"window_keys"`. Delivered as `Event.window_key`, a variant distinct from `key` so a manager cannot confuse a command for its own with input meant for a pane |
| `window_text` | notification, server→client | `{text}` | — | ✅ committed text that followed the window prefix. How **every printable** prefix command arrives: while the prefix is armed, a printable key's own press is withheld and the prefix stays armed, so the command is the layout-/IME-resolved text (`"`, not `shift`+`apostrophe`) rather than a key name. A bare modifier press never consumes the armed prefix either. Delivered as `Event.window_text` |
| `theme` | notification, server→client | `{name, dark, panel_style}` | — | ✅ the window theme changed — glyphwire-host's theme switcher (Super+F10, `theme_switcher_key`), via `Server.setWindowTheme`. Sent **only** to `"theme"` subscribers whose context follows the window theme (`Context.theme_own` false): one that set its own with `set_theme` drew nothing that changed. Colour references already on screen recolour without the client; this is for what it resolved itself — `panel_style`, the popup nine-patch picked by name, and colours it blended. zoe re-reads `get_theme` and runs its `:theme` catch-up (frames swapped, capture table re-resolved); salacommander swaps its F3 popup frame. `InputListener` queues it as `Event.theme`, payload-less: a client reads what it needs with `getTheme` |
| `context` | notification, server→client | `{context, cols, rows}` | — | ✅ the visible context changed — `create_context` / `activate_context` / `destroy_context`, or the disconnect-cull auto-restore. `context` is the now-visible context's handle, `cols`/`rows` its root layer's size. A client that manages its own context compares `context` against its own handle to tell "I'm on screen" from "I've been backgrounded (or culled)". Subscribe with `"context"`; `InputListener` (`Event.context`, the `visibleContext()` cache) is the client-side consumer |
| `selection` | notification, server→client | `{active, anchor?: {above, col}, active_end?: {above, col}}` | — | ✅ sent whenever a layer's selection changes (any of `set_selection`/`update_selection`/`clear_selection`, or glyphwire-host's in-process path). Subscribe with `"selection"`. See the Selection & Clipboard section |
| `copy_request` | notification, server→client | *(none)* | — | ✅ the copy shortcut (Ctrl+Shift+C) was pressed with nothing selected — a subscriber that owns editable text or a selection of its own answers with `set_clipboard`. glyphwire-shell answers with its marked `gw-ls` paths, else its prompt line; `salacommander` with the active pane's marked files, else the file under the cursor — both as one space-separated shell-quoted line, so the answer pastes back as an argument list. Delivered only to the connection whose context is on screen (see Input above): the answer is a single clipboard write, so fanning the request out would just make the last reply win. Subscribe with `"clipboard"` |
| `paste` | notification, server→client | `{text}` | — | ✅ committed clipboard text to insert (Ctrl+Shift+V). Distinct from `text` so a client can treat it differently — glyphwire-shell inserts it without submitting, keeping the line breaks of a block of commands. Delivered only to the focused pane's on-screen client, like `text`. Subscribe with `"clipboard"`; on the client it arrives on the same ordered queue as `key`/`text` (`Event.paste`), and `copy_request` as `Event.copy_request` |
| `terminal_reply` | notification, server→client | `{bytes}` | — | ✅ the bytes a `write_text` produced in answer to a terminal query (`CSI 6n` cursor position, `CSI c` / `CSI > c` device attributes, DECRQM, the kitty keyboard `CSI ? u`) in the text it mirrored — see `write_text`'s ESC-sequence note above. Subscribe with `"terminal"`; `InputListener.next` delivers it as `Event.terminal_reply`. glyphwire-shell subscribes while a pty child is foregrounded and writes the bytes to the pty master |
| *(IME preedit / composition)* | — | — | — | ⬜ only *committed* text crosses the wire today (`text`, above). glyphwire-host **does** draw the live composition, but host-locally: SDL3's `SDL_EVENT_TEXT_EDITING` feeds `host/preedit.zig`, which renders it at the caret and points the OS text-input area there so the IME's candidate window follows. Keys the IME consumes while composing never reach the key stream. A preedit/composition *notification* for other clients to draw their own is still open |
| `action` | notification, server→client | action name, phase | — | 🔶 sent alongside raw events, never instead of |

## Action maps

| Message | Kind | Params | Result | Status |
|---|---|---|---|---|
| `bind_actions` | request or notification, ⬜ not decided | `{action_name: bindings}` map | — | 🔶 |

## Capability negotiation

Only required before sending a feature-gated message (images, animation,
input subscriptions, action maps). The baseline tier — `write_text`,
`get_property`/`set_property` — needs none of this, which is the whole
point of the "no negotiation for the common case" decision.

| Message | Kind | Params | Result | Status |
|---|---|---|---|---|
| `initialize` | request | client capabilities (subscriptions wanted) | server capabilities (max layers, image formats, easings, color depth) | 🔶 |
| `initialized` | notification | — | — | 🔶 |

## Remote transport (`glyphwire --ssh`, `gwssh`)

Not a message catalog change — the client-facing wire is identical. When
the host runs `--ssh <dest>`, or a shell in a pane asks for `start_remote`,
a `gw-agent` on the far side carries every remote client's socket bytes
over one `ssh` trunk, tagged by channel. The trunk framing (its own layer,
below the `Content-Length` frames it carries) is:

```
GW-Mux: <kind> <channel> <len>\r\n\r\n<payload>
```

- `kind`: `hello` (agent→host, once), `open` / `close` (channel
  lifecycle, ids allocated by the agent), `data` (≤ 16384 payload bytes;
  a larger write spans consecutive `data` frames).
- `channel`: `u32`, decimal.
- `len`: payload byte count, decimal; always `0` for `hello` / `close`.
  `open`'s payload is the client's process id on the agent's machine, in
  decimal, or empty when the agent doesn't know it (`list_contexts`'
  `pid`).

Each channel's payload is one client connection's ordinary byte stream
(`Content-Length` frames + the `load_image` side-channel), spoken
verbatim end to end. See `src/mux.zig`.

The agent is invoked as `gw-agent --stdio [--pane N] [--ctx N]
[--name <dest>]`. All three are copied straight into the remote shell's
environment (`GLYPHWIRE_PANE`, `GLYPHWIRE_CTX`, `GLYPHWIRE_REMOTE`) and
never interpreted there — a pane handle is the *host's* number. That is
the whole seating handshake: the remote shell binds itself to the right
rectangle through exactly the `attach_context` a locally spawned child
sends (the host lets the session's connections into that context itself,
so no token travels), and the agent still parses no protocol. Omitting them (what
`glyphwire --ssh` sends) means the window's own root pane and default
context. `GLYPHWIRE_REMOTE` is also what a remote shell's prompt reads for
`{remote}` / `{remote_dest}`.

By default the host runs the agent `provision_remote` installs,
`~/.local/share/glyphwire/bin/gw-agent`, when the remote box has it, and
otherwise `gw-agent` from the remote `PATH` (a non-login `ssh -T` session
has a minimal one, which is why the provisioned path is tried first).
Anywhere else, such as a work tree's `zig-out/bin`, override the command
per connection with `gwssh --remote-command <path>`, or once with
`$GLYPHWIRE_REMOTE_COMMAND` in the shell that runs `gwssh`. When it is missing, `ssh` passes the
remote shell's 127 through and `gw-shell` says so in the pane rather than
leaving it in the host's log.

## Not planned for v1

- Capability caching (server-side, keyed by connecting binary path). No
  message surface anyway; it would
  be transparent to clients if built.
