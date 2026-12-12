<!-- SPDX-License-Identifier: CC-BY-4.0 -->
# One method table and one split family (2026-11-11)

Review items P1 and P3 from the 2026-11-11 review. The dispatcher's
catalog said nothing about whether a method was a request, and the
protocol had two parallel sets of seven split messages over one
`split_tree.zig`.

## Decisions

- **One handler signature.** Every handler is
  `fn (*Dispatcher, Allocator, Envelope) anyerror!HandleResult`; a
  request-kind handler answers through `reply()` (or `responseBody()`
  when it also broadcasts). The six catalog adapters are gone.
- **The catalog row names the kind**: `request`, `notification`, or
  `request_or_notification` (`batch` only). `dispatchCatalog` enforces
  `NotARequest` from it once. Tests hold `protocol.Methods` and the Kind
  column of `docs/protocol.md` section 6 to the catalog; the spec had no
  table row for `set_underline`, `move_context`, `join_pane` or `sync`.
- **`scope: "context" | "window"`** on all seven split messages, default
  `"context"`. Window scope needs the window-manager role. Chosen over
  naming the leaf kind (`layers` / `panes`) or a boolean, since it says
  where the tree lives and can grow.
- **Every split message carries `scope`**, not only `create_split`:
  each tree allocates its own handles, so split 1 can exist in both.
- **Error names collapsed** to `UnknownSplit`, `InvalidSplitChild`,
  `SplitChildOutOfRange` for both scopes, plus `InvalidSplitScope`. A
  child naming the other scope's leaf is `InvalidSplitChild`.
  `create_split` answers `{split}` in both scopes (was `{handle}`).
- **`PaneSplitHandle` merged into `SplitHandle`**, defined in
  `split_tree.zig`. The session keeps its own `createPaneSplit` etc. as
  the in-process API.
- **One Zig method set** with a trailing `SplitOpts` (`CreateSplitOpts`
  for `createSplit`, which also carries `resizable`); no aliases for the
  old pane names. gmux names its window scope once (`pane_tree`).
- The client always sends `scope`, the default included: a few bytes on
  rare messages, and captured traffic reads plainly.

## Not done

`api.md` was kept in sync rather than cut down to a status table; that
is still an open question in the review.

## Versions

protocol 0.23.0, glyphwire 0.30.0, glyphwire-server 0.22.0, suite 0.58.0
(minor); zoe 0.35.1, gmux 0.14.1, salacommander 0.19.1 (patch).
