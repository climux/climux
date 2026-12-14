# climux

A terminal multiplexer written in Zig, running on Linux today (the
macOS/BSD port is in progress, see `docs/plans/non-linux-platforms.md`). It
ships as a single binary with three roles: attached client, one-shot command
client, and the foreground `server start` daemon. The server owns sessions,
windows and panes (each pane is a PTY); clients attach to a session over a
Unix socket. Sessions survive client detach — they live in the server process
until the server exits.

Several clients may attach to one session at once: they share the same view and
pane output, any client's input drives the shared active pane, and the session
is sized to the smallest attached terminal.

## Install

```sh
curl -fsSL https://raw.githubusercontent.com/climux/climux/master/install.sh | sh
```

Installs the latest release binary to `$HOME/.local/bin` (`INSTALL_DIR`
overrides). Supported release targets: `x86_64-linux-musl`,
`aarch64-linux-musl`, `x86_64-macos`, `aarch64-macos`.

## Build & test

Requires Zig 0.16.

```sh
zig build
zig build test --summary all
```

`zig build` installs the binary at `zig-out/bin/climux`. The target defaults
to the host platform. On Linux hosts it defaults to `x86_64-linux-musl` (the
host glibc's `.sframe` relocations are rejected by Zig 0.16's linker; musl
links `forkpty` cleanly); override with `-Dtarget=...`. On macOS/BSD it builds
natively and links `libutil` (where `forkpty` lives). Cross-compiling to macOS
from Linux needs a macOS SDK.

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
climux config set KEY VALUE
climux config unset KEY
climux config get KEY
climux config list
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

## Configuration

Optional config file: a POSIX sh script, evaluated once at client startup.
Path precedence:

1. `CLIMUX_CONFIG`
2. `$XDG_CONFIG_HOME/climux/config`
3. `$HOME/.config/climux/config`

Example:

```sh
#!/bin/sh
prefix=C-b
default_session=work
shell=/bin/bash
```

Settings are the shell variables `prefix` (`C-<letter>`, default `C-a`),
`default_session` (default `default`) and `shell` (the pane shell, default
`/bin/bash`). Shell logic is allowed since it is a script.

Manage the file with `climux config`:

- `set KEY VALUE` validates and writes one assignment (appended last);
- `unset KEY` removes every `KEY=` line;
- `get KEY` prints one effective value;
- `list` prints all effective values (`prefix=…`, `default_session=…`,
  `shell=…`).

`set`/`unset` edit in place with an atomic write and keep unrelated lines
(shebang, comments, custom logic); values containing shell metacharacters are
rejected because the file is sourced. `get`/`list` evaluate the file, so they
show what climux would actually use. Changes apply on the next start: a
running server keeps its shell and prefix.

The config is executable code running with your own privileges (same trust as
`~/.bashrc`). It is evaluated only by the client/argv process, never by the
server; evaluation has a 2 s timeout and errors keep the defaults (never
fatal).

## Key bindings

Prefix key: `Ctrl-A` (default; configurable, see Configuration).

| Key | Action |
| --- | --- |
| `Ctrl-A d` | detach |
| `Ctrl-A \` | split left/right |
| `Ctrl-A -` | split top/bottom |
| `Ctrl-A h/j/k/l` | focus left/down/up/right |
| `Ctrl-A H/J/K/L` | resize pane left/down/up/right |
| `Ctrl-A c` | new window |
| `Ctrl-A n` / `Ctrl-A p` | next / previous window |
| `Ctrl-A x` | kill pane |
| `Ctrl-A z` | zoom active pane (toggle full window) |
| `Ctrl-A [` | enter copy mode (scrollback; `q`/Esc exits) |
| `Ctrl-A /` | search (prompt; Enter finds, `n`/`N` next/prev in copy mode) |
| `Ctrl-A :` | command mode (run a climux command without the `climux` prefix) |
| `Ctrl-A Ctrl-A` | send a literal `Ctrl-A` to the pane |

Any key after the prefix not listed above is forwarded to the pane as-is.

### Copy mode

`Ctrl-A [` enters view-only copy mode at the live bottom. The server keeps
2000 lines of scrollback per pane (a constant; no config key). Full-screen
alt-screen apps capture no history, and scroll keys are no-ops while one is
active.

| Key | Action |
| --- | --- |
| `Up` / `k`, `Down` / `j` | move the cursor one line (the view follows) |
| `Left` / `h`, `Right` / `l` | move the cursor one column |
| `PgUp` / `b`, `PgDn` / `f` / Space | scroll one page |
| `Home` / `g` | oldest retained line |
| `End` / `G` | live bottom |
| `v` | start, extend or clear a character-wise selection |
| `y` | yank the selection to the system clipboard and exit |
| `q`, `Esc` | exit copy mode |

While scrolled back the view stays anchored as new output arrives; at the
bottom (offset 0) live output follows again. `y` with no selection just exits.
Yank sends OSC 52 to the outer terminal and also pipes the text to
`xclip`, `xsel`, `wl-copy` or `pbcopy` when one is available (st and others
ignore OSC 52 unless enabled, e.g. `allowwindowops = 1` in st's `config.h`).
Search: `Ctrl-A /` opens a prompt; Enter jumps to a match; in copy mode `n`/`N` repeat next/prev. Literal, case-insensitive.

### Command mode

`Ctrl-A :` opens a `:` prompt on the status row. Type a climux command without
the leading `climux` (for example `window close`, `window rename job-a`,
`session close`, `session rename work`, `config set shell /bin/bash`) and press
Enter; Esc cancels.

## Mouse

Mouse reporting is enabled while attached (SGR encoding, restored on exit).
Click focuses a pane; the wheel scrolls copy mode, entering it when the pane
app does not use the mouse; drag selects in copy mode, double-click selects a
word, and `y` yanks. When the pane app enables mouse tracking (vim, htop, ...)
events are forwarded to it in the encoding it asked for; hold `Shift` to select
locally instead. Middle-click paste is not implemented.

Status row (tabs): left-press the session name to switch sessions; left-press a
window tab to activate it; middle-press a window tab to close it; right-press a
window tab for a Rename/Close menu (Rename opens a status-row prompt); left-press `+`
to create a window. The active pane's cwd is shown on the right side.

## Pane shell

Panes run the `shell` setting, `/bin/bash` by default. Query-waiting shells
such as fish block until terminal queries are answered, and climux's VT layer
does not answer them yet, so forwarded input can be swallowed; prefer a shell
that does not wait for replies. A nonexistent path makes new panes exit
immediately (recover with `climux config unset shell`).
