<!-- SPDX-License-Identifier: CC-BY-4.0 -->
# Pane scopes (2026-11-14)

A `cargo build` under yay ran the machine out of memory. The kernel
OOM-killed one rustc, but the host was launched from the desktop as
`app-dev.glyphwire.term@<uuid>.service`, every pane's program was in
that cgroup, and the unit's default `OOMPolicy=stop` made systemd stop
the whole window. The host itself held about 180 MB of the 11 GB.

## Decisions

- **A systemd user scope per pane program**: the root gw-shell, every
  `spawn_in_pane` child and every switcher shell. Jobs a shell runs
  share its scope; no scope per job.
- **`systemd-run --user --scope` wrapper, not D-Bus.** It execs in
  place, so the pid and PTY are unchanged and no extra process stays
  around. `StartTransientUnit` would save the exec per spawn, at the
  cost of a bus client in the host; swap it in if spawn cost matters.
- **Scope properties**: `OOMPolicy=continue` (only the victim dies,
  never the pane's shell over a child), `TimeoutStopSec=5s`,
  `--collect`, `--slice=app.slice`, unit
  `app-glyphwire-<hostpid>-<n>.scope`.
- **Only where it works**: the host's cgroup is below
  `user@UID.service`, `systemd-run` and `systemctl` are on PATH, and
  systemd is 253 or newer (`OOMPolicy` on scopes). Otherwise, or with
  `pane_scopes = false`, spawns are unchanged. A missing program is
  still checked before wrapping, to keep `CommandNotFound`.
- **The host stops its scopes on exit**, since leaving the host's unit
  means the window no longer takes stray processes with it. The window
  stays up with an overlay: `shutdown` first, up to 1.5 s for the
  scopes to empty, then `systemctl --user stop` on a thread. Chosen
  over a desktop notification after the window closes. The engine's
  `gameLoop` asks the app's `holdClose` before honouring a close.
- **Unexpected deaths hold the pane.** Any signal except HUP, INT and
  TERM (the ones someone asked for) keeps the pane open with the reason
  written on it until Enter, the root shell included. Chosen over
  detecting OOM precisely through `memory.events`: simpler, and it also
  covers crashes. Exits now wait for the reap so the signal is known.

## Not done

`MemoryHigh=` and other per-pane limits from `host.conf.lua`, and
showing per-pane memory in the switcher.

## Versions

glyphwire 0.31.0, suite 0.59.0.
