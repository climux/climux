# climux

A terminal multiplexer for Linux, written in Zig. It ships as a
single binary with three roles: attached client, one-shot command client, and
the foreground `server start` daemon. The server owns sessions, windows and
panes (each pane is a PTY); clients attach to a session over a Unix socket.
Sessions survive client detach — they live in the server process until the
server exits.

## Build & test

Requires Zig 0.16.

```sh
zig build
zig build test --summary all
```

`zig build` installs the binary at `zig-out/bin/climux`. The default target is
`x86_64-linux-musl` (the host glibc's `.sframe` relocations are rejected by
Zig 0.16's linker; musl links `forkpty` cleanly); override with
`-Dtarget=...`.

`zig build test --summary all` must report the tests actually executed, not
merely exit 0: without the `refAllDecls` block in `src/root.zig`, the test step
can run zero tests and still succeed.

## Usage

```text
climux                     create-or-attach session "default"
climux session new [NAME]  create then attach
climux attach [NAME]       attach existing session
climux session list
climux session kill NAME
climux server start
climux server kill
```

- Bare `climux` attaches to `default`, creating it if it does not exist.
  Attaching starts the server daemon automatically if none is running.
- `session new [NAME]` creates a session, then attaches to it (fails if the
  name already exists).
- `attach [NAME]` attaches to `NAME`, creating it if missing (defaults to
  `default`).
- `server start` runs the daemon in the foreground; `server kill` stops it.
- Session names are 1–64 printable, non-space bytes.

### Socket

The client and server rendezvous on a Unix socket:

1. `CLIMUX_SOCKET`, if set and non-empty;
2. otherwise `$XDG_RUNTIME_DIR/climux-<uid>.sock`;
3. otherwise `/tmp/climux-<uid>.sock`.

## Key bindings

Prefix key: `Ctrl-A` (hardcoded).

| Key | Action |
| --- | --- |
| `Ctrl-A d` | detach |
| `Ctrl-A \|` | split left/right |
| `Ctrl-A -` | split top/bottom |
| `Ctrl-A h/j/k/l` | focus left/down/up/right |
| `Ctrl-A c` | new window |
| `Ctrl-A n` / `Ctrl-A p` | next / previous window |
| `Ctrl-A x` | kill pane |
| `Ctrl-A Ctrl-A` | send a literal `Ctrl-A` to the pane |

Any other key after the prefix is forwarded to the pane as-is.

## Pane shell

Panes run `/bin/bash`. Query-waiting shells such as fish block until terminal
queries are answered, and climux's VT layer does not answer them yet, so the
shell is not configurable.

## Deferred / not in MVP

- Copy-mode, scrollback history and search
- Mouse support
- Config file
- Multiple simultaneous clients per session (a second attach is rejected)
- Full-screen `vim`/`htop` fidelity (the VT emulator covers an MVP sequence subset)
- Manual split resizing, zoom and layout presets
- Scripting / control-mode compatibility
- Non-Linux platforms
- Persistence across server restart
