<!-- SPDX-License-Identifier: CC-BY-4.0 -->
# Remote connection privileges (2026-11-14)

Review S1. Connections that came over a gw-agent trunk went through the
same dispatcher as local ones, so anything on the remote box that could
reach gw-agent's socket could run a local command through
`start_remote`'s `dest` or `ssh_args` (`-oProxyCommand=...`), take the
window-manager role, or read the clipboard.

## Decisions

- **Connections carry their origin.** `servePreconnected` tags them
  `Origin.remote(session)`, and a new `local` access class in the
  method table refuses `request_role` and `join_role` to them with
  `RemoteNotAllowed`. gmux has to run on the window's machine.
- **`start_remote` validates `dest` for everyone**, local connections
  and `glyphwire --ssh` included: a leading `-`, whitespace or control
  characters give `InvalidRemoteDest`.
- **Nested gwssh stays possible, behind a question.** A remote
  connection may start a session with a bare `dest` only (`ssh_args`
  and `remote_command` are `RemoteNotAllowed`), and the host asks first
  in its own modal (`confirm_queue.zig`, `remote_confirm.zig`). Refuse
  is the default, y/Enter are ignored for 400 ms so a typed-ahead key
  can't accept, and at most four questions wait at once. A declined
  session ends with `remote_exit` `refused: true`.
- **`stop_remote` from a remote connection** only reaches sessions in
  its own pane.
- **Clipboard reads stay open to remote programs by default**, since
  OSC 52 style workflows expect it; `remote_clipboard_read = false` in
  `host.conf.lua` closes them.
- **gwssh explains each refusal**, and ignores
  `GLYPHWIRE_REMOTE_COMMAND` inside a remote session.

## Versions

protocol 0.24.0, glyphwire 0.32.0, glyphwire-server 0.23.0, gw-shell
0.18.0, suite 0.60.0.
