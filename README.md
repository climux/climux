# climux

A terminal multiplexer written in Zig. It ships as a single binary with three
roles: attached client, one-shot command client, and the foreground `server
start` daemon. The server owns sessions, windows and panes (each pane is a
PTY); clients attach to a session over a Unix socket. Sessions survive client
detach — they live in the server process until the server exits.

Supported platforms: Linux, macOS, FreeBSD (Windows not supported).

Several clients may attach to one session at once: they share the same view and
pane output, any client's input drives the shared active pane, and the session
is sized to the smallest attached terminal.

## Install

```sh
curl -fsSL https://raw.githubusercontent.com/climux/climux/master/install.sh | sh
```

Installs the latest release binary to `$HOME/.local/bin` (`INSTALL_DIR`
overrides). Supported release targets: `x86_64-linux-musl`,
`aarch64-linux-musl`, `x86_64-macos`, `aarch64-macos`,
`x86_64-freebsd`, `aarch64-freebsd`.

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
natively (BSD links `libutil` for `forkpty`). Cross-compiling to macOS
from Linux needs a macOS SDK.

`zig build test --summary all` must report the tests actually executed, not
merely exit 0: without the `refAllDecls` block in `src/root.zig`, the test step
can run zero tests and still succeed.

## Usage

```text
Terminal multiplexer

Usage:
  climux [command]

Commands:
  session          Manage sessions
  attach           Attach existing session
  window           Manage windows
  pane             Manage panes
  server           Manage server
  version          Print version

Flags:
  -h, --help                  Show help
```

- Bare `climux` attaches to `default`, creating it if it does not exist.
  Attaching starts the server daemon automatically if none is running.
- `session new [NAME]` creates a session and exits. Add `-a`/`--attach` to
  attach after creating (warns and attaches if the name already exists). Add
  `-A`/`--attach-or-create` to attach if it exists, else create and attach. Add
  `-d`/`--directory DIR` to start the session in that directory.
- `attach [NAME]` attaches to `NAME`, creating it if missing (defaults to
  `default`). `-d` detaches other attached clients; `-r` attaches read-only
  (input/control disabled).
- `server start` runs the daemon in the foreground; `server kill` stops it; `server path` prints the socket path; `server status` reports whether the server is running.
- `version` (or `--version` / `-V` / `-v`) prints the build version (git tag).
- Session names are 1–64 printable, non-space bytes.
- `TARGET` is `session[:win[.pane]]` (window/pane indices are 0-based).

### Socket

The client and server rendezvous on a Unix socket:

1. `CLIMUX_SOCKET`, if set and non-empty;
2. otherwise `$XDG_RUNTIME_DIR/climux-<uid>.sock`;
3. otherwise `/tmp/climux-<uid>.sock`.

## Configuration

Two files under `~/.config/climux/` (or `$XDG_CONFIG_HOME/climux/`):

1. **`config`** — initial configuration (key=value), managed with `climux config set|get|list|unset|path|source-file|bind|unbind`.
   - `prefix` = `C-<letter>` (default `C-a`)
   - `shell` = absolute path (default `/bin/bash`; overrides `$SHELL` when set)
   - `mouse` = `on`|`off` (default `on`)
   - `copy-on-select` = `on`|`off` (default `off`)
   - `base-index` = `0`-`99` (default `1`)
   - `theme` = `dark`|`light` (default `dark`)
   - `border-style` = `single`|`double`|`heavy`|`none`|`active-only` (default `single`)
   - `pane-border-status` = `off`|`top`|`bottom` (default `top`)
   - `status-position` = `top`|`bottom` (default `bottom`)
   - `status-left` = literal string (default empty = `[session] `). Tokens: `#S` session, `#W` window name, `#I` window index, `#P` active pane id, `#H` hostname, `#F` pane cwd, `##` literal `#`
   - `status-right` = literal string (default empty = cwd). Same tokens as `status-left`.
   - `status-interval` = seconds `0`-`3600` (default `15`; `0` disables periodic refresh)
   - `bind_<key>` = `<action>|none` (e.g. `climux config bind x kill-pane`, `climux config unbind x`)
   - `env_<NAME>` = value for newly spawned panes (e.g. `climux config set env_EDITOR nvim`, `config get env_EDITOR`, `config unset env_EDITOR`)

   `climux config source-file <path>` merges known key=value lines from a file. Config files may also include `source=` / `source-file=` lines.

2. **`autostart`** — hook script (POSIX sh), run for side effects on climux
   client/argv invocations (2 s timeout, errors are warnings, never fatal;
   server never runs it).

Env overrides: `CLIMUX_CONFIG`, `CLIMUX_AUTOSTART`.

Example:

```sh
# ~/.config/climux/config
prefix=C-b
bind_x=kill-pane
env_EDITOR=nvim
```

```sh
#!/bin/sh
# ~/.config/climux/autostart
climux session new work
```

## Key bindings

Prefix key: `Ctrl-A` (configurable with `prefix=C-<letter>`).

| Key | Action |
| --- | --- |
| `prefix d` | detach |
| `prefix \` | split left/right |
| `prefix -` | split top/bottom |
| `prefix h/j/k/l` | focus left/down/up/right |
| `prefix H/J/K/L` | resize pane left/down/up/right |
| `prefix c` | new window |
| `prefix n` / `prefix p` | next / previous window |
| `prefix ,` | rename window (prompt; Ctrl-u clears) |
| `prefix s` / `prefix w` | session selector |
| `prefix x` | kill pane |
| `prefix R` | respawn pane |
| `prefix &` | kill window |
| `prefix !` | break pane into its own window |
| `prefix z` | zoom active pane (toggle full window) |
| `prefix Space` | cycle layout preset (tiled/even-h/even-v/main-h/main-v) |
| `prefix P` | toggle floating popup pane (display-popup) |
| `prefix o` | rotate panes |
| `prefix {` / `prefix }` | swap pane up/down |
| `prefix m` | mark/unmark pane |
| `prefix M` | swap with marked pane |
| `prefix ;` | last pane |
| `prefix q` | display pane numbers/titles/size overlay (`*` = active; type id, Backspace edits, Enter selects, Esc cancels) |
| `prefix [` | enter copy mode (scrollback; `q` exits; `Esc` clears selection/exits) |
| `prefix ]` | paste last yanked buffer into active pane (bracketed when pane requests it) |
| `prefix /` | search prompt (Enter finds; Ctrl-u clears; in copy mode `/`/`?` or `n`/`N` next/prev) |
| `prefix :` | command mode (run climux command without `climux` prefix; prefilled with last; Ctrl-u clears) |
| `prefix Ctrl-L` | refresh/redraw screen |
| `prefix Ctrl-A` | send a literal `Ctrl-A` to the pane |

Any key after the prefix not listed above is forwarded to the pane as-is.

### Copy mode

`prefix [` enters view-only copy mode at the live bottom. The server keeps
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
| `0`, `^`, `$` | line start / first non-blank / line end (last non-blank) |
| `w`, `b`, `e` | next word / previous word / word end |
| `H`, `M`, `L` | viewport top / middle / bottom |
| `p`, `P` | previous / next OSC 133 prompt mark |
| `/`, `?` | search forward / backward |
| `Ctrl-L` | refresh/redraw screen |
| `v` | start, extend or clear a character-wise selection |
| `V` | start, extend or clear a line-wise selection |
| `Ctrl-V` | start, extend or clear a rectangle selection |
| `o` | swap cursor and selection anchor |
| `n`, `N` | repeat last search next / previous |
| `y` / `Y` / `D` | yank selection (`Y` = line, `D` = to end of line) to clipboard and exit |
| `q`, `Esc`, `Ctrl-C` | exit copy mode |
While scrolled back the view stays anchored as new output arrives; at the
bottom (offset 0) live output follows again. `y` with no selection just exits.
Yank sends OSC 52 to the outer terminal and also pipes the text to
`xclip`, `xsel`, `wl-copy` or `pbcopy` when one is available. `prefix ]` pastes the last yank buffer (bracketed when the pane requests it).
Search: `prefix /` opens a prompt (prefilled with last query); Enter selects a match; in copy mode `/`/`?` also reopens the prompt prefilled. `n`/`N` repeat next/prev. Literal, case-insensitive, no wrap. While a search is active the status shows scroll offset, query, and match count (`[copy +N /foo 2m]`); otherwise it shows cursor row:col. The search prompt shows `[N matches]` / `[no matches]`.

### Command mode

`prefix :` opens a `:` prompt on the status row. Type a climux command without
the leading `climux` and press Enter; Esc cancels.

Examples: `window close|rename|move|swap|sync|remain|last|respawn|monitor|rotate|layout|popup|new|id|name|list`,
`pane respawn|mark|swap|swap-marked|break|join|rotate|pipe|resize|zoom|clear|last|select|id|title|path|pid|split|copy-mode|copy-exit|paste|search-next|search-prev` (`pane list` shows cwd/flags, incl. copy),
`session close|rename|clients|detach|display|name|buffer|buffer-set|buffer-clear ...` (`display` expands `#{pane_id}`, `#{pane_pid}`, `#{pane_current_command}`, `#{pane_dead}`, `#{pane_marked}`, `#{session_name}`, `#{session_attached}`, `#{session_count}`, `#{host}`/`#{host_short}`, `#{pid}`, `#{window_name}`, `#{window_index}`, `#{window_count}`, `#{window_panes}`, `#{window_zoomed}`, `#{window_idle}`, `#{window_activity}`, `#{pane_title}`, `#{pane_width}`, `#{pane_height}`, `#{cursor_x}`, `#{cursor_y}`, `#{pane_in_mode}`, `#{history_size}`, `#{cwd}`/`#{pane_current_path}`), `config set shell /bin/bash`.
Popup/layout examples: `window popup -w 80 -h 20 -x 2 -y 1`, `window layout tiled` (or a layout string like `V500(1,2)`).
Split/new examples: `pane split -h -p 30 -c /tmp` (or `-v`, `-b` before, `-f` full window), `window new -n work -c /tmp`, `window swap 0 2`. Resize: `pane resize -L 10` or `pane resize -Z` (toggle zoom).

## Mouse

Mouse reporting is enabled while attached when `config mouse=on` (default; SGR encoding, restored on exit).
Click focuses a pane; the wheel scrolls copy mode, entering it when the pane
app does not use the mouse (wheel down at bottom exits copy mode); drag selects in copy mode (word-wise after double-click, line-wise after triple-click), double-click selects a word, right-click exits copy mode, and `y` yanks. `climux config set copy-on-select on` auto-yanks on mouse release after a selection. When the pane app enables mouse tracking (vim, htop, ...)
events are forwarded to it in the encoding it asked for; hold `Shift` to select
locally instead. Middle-click pastes the system clipboard into the pane when the pane app is not tracking mouse. Set `climux config set mouse off` to disable.

Status row (tabs): left-press the session name to switch sessions; left-press/drag a
window tab to activate it; middle-press a window tab to close it; right-press a
window tab for a Rename/New window/Close menu (Rename opens a status-row prompt); right-click
empty status opens the main menu; mouse wheel on status switches windows; middle-click
empty status or left-press `+` creates a window. Status-left/right are configurable
(`status-left`/`status-right`, tokens `#S/#W/#I/#P/#H/#F/##`); right side defaults to the active pane's cwd (`$HOME` shortened to `~`), and `status-interval` controls periodic refresh. Tabs show `index:name` (auto-named from cwd when not renamed) plus state markers (`!` bell, `#` activity, `~` silence, `Z` zoomed, `S` sync, `R` remain, `X` remain-failed, `M` marked); status shows mode indicators (`[prefix]` when armed, `[copy]`/`[copy +N]` with scroll offset + `SEL` when selecting, match count while searching, `[RO]`, and combined `[zoom]`/`[sync]`/`[mouse]` when active). Pane borders show pane id/title on the border gap (`*` = active, `Z` = zoomed, `C` = copy mode; title falls back to running command; `pane-border-status` top/bottom/off), and floating popup panes render as an overlay (position/size/border configurable via `window popup`). Dead remain-on-exit panes show a centered `pane dead (exit/signal)` overlay (respawn with `prefix+R`). While attached, climux sets the outer terminal title to `session:window - climux` (cleared on detach/exit).

## Pane shell

Panes run the configured `shell` (config key) when set; otherwise `$SHELL`
(fallback `/bin/bash`). Query-waiting shells such as fish may block until
terminal queries are answered; climux answers common queries but not every one,
so forwarded input can still be swallowed (known risk). A nonexistent path makes
new panes exit immediately.
