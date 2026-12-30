# climux

**A terminal multiplexer you install once and actually use.**

climux is one Zig binary that does the job: sessions, windows, panes, scrollback, copy mode, mouse, detach/reattach — without a config language, plugin system, or runtime. Start it, and you’re inside a real multiplexer in one command.

```sh
curl -fsSL https://raw.githubusercontent.com/climux/climux/master/install.sh | sh
climux
```

## Why climux

- **One binary, three roles.** `climux` is the attached client, the one-shot command client, and the `server start` daemon. No separate install steps.
- **Sessions that stay alive.** Detach and come back later; the server owns the PTYs.
- **Feels familiar.** `Ctrl-A` prefix, splits, windows, copy mode, status line, mouse, command prompt — the muscle memory mostly transfers.
- **Small and honest.** Linux/FreeBSD, single static-ish Zig binary, no plugin runtime. Built for the common case, not every tmux corner.
- **Good terminal behavior.** 256-color + truecolor, alt-screen TUIs, scrollback, search, bracketed paste, mouse forwarding, DEC line-drawing boxes.

## Install

```sh
curl -fsSL https://raw.githubusercontent.com/climux/climux/master/install.sh | sh
```

Installs the latest release to `$HOME/.local/bin` (`INSTALL_DIR` overrides).

Release targets: `x86_64-linux-musl`, `aarch64-linux-musl`, `x86_64-freebsd`, `aarch64-freebsd`. FreeBSD artifacts are cross-built on Linux and have not yet been runtime-validated.

## 30-second start

```sh
climux                  # attach/create "default"
climux session new work # create session
climux attach work      # attach (creates if missing)
climux server status    # running? + socket path
```

Detach with `Ctrl-A d`. Reattach with `climux`. Sessions survive detach.

Multiple clients can attach to the same session (shared view/input; sized to the smallest attached terminal). `attach -d` steals it; `attach -r` is read-only.

## Commands

`climux help` lists everything; `climux list-commands` prints the full tree. Groups:

- `session new|list|kill|has|rename|name|group|detach`
- `attach [NAME] [-d|-r]`
- `window new|list|kill|select|rename|monitor|remain|sync|rotate|layout|move|swap|respawn`
- `pane split|list|kill|select|send|capture|rename|resize|zoom|swap|join|break|pipe|respawn|copy-mode|paste|wait-idle`
- `buffer list|show|save|load|clear`, `client list`, `server start|status|info|path|kill|restart` (`restart` respawns pane processes; layout/history/visible grid is restored)
- `service install|uninstall|status` (systemd user unit), `events` (JSON event stream)
- `layout new|use|list`, `config set|get|list|unset|reset|which|edit|bind|unbind|source-file|path`
- `env list|set|unset`, `set KEY VALUE`, `show [KEY...]`, `wait-for NAME [lock|unlock]`
- `run-shell [-b] CMD`, `completion bash|zsh`, `source-file PATH`
- aliases: `kill-server`, `ls`, `list-sessions`, `detach-client`

`wait-for` synchronizes clients: `wait-for NAME lock` blocks later waiters until `wait-for NAME unlock`.

## Keys

Prefix is `Ctrl-A` (change with `climux config set prefix C-b`).

| Key | Action |
| --- | --- |
| `d` | detach |
| `\` / `-` | split left/right / top/bottom |
| `h j k l` or arrows | focus pane |
| `H J K L` or Shift+arrows | resize pane |
| `c` | new window |
| `n` / `p` / `Tab` | next / previous window |
| `s` / `w` | session / window picker (type to filter) |
| `0-9` | select window |
| `,` / `$` | rename window / session |
| `.` | move window to session |
| `x` / `&` | kill pane / window (confirms) |
| `R` | respawn pane |
| `z` | zoom pane |
| `Space` | cycle layout |
| `o` / `{` / `}` | rotate / swap panes |
| `;` / `q` | last pane / pane picker |
| `[` / `]` | copy mode / paste buffer |
| `=` | choose a paste buffer |
| `/` | search |
| `:` | command prompt |
| `?` | help |
| `Ctrl-L` | redraw |
| `Ctrl-A` | send literal Ctrl-A |

### Copy mode

`[` enters scrollback (`history-limit` lines per pane, 2000 by default). Move with arrows/`hjkl`/word motions (`w`/`b`/`e`, big words `W`/`B`/`E`), repeat with a count prefix (`5j`), page with `PgUp/PgDn`, search with `/` `?` `n` `N` (`*`/`#` search the word under the cursor, `A` toggles case sensitivity), jump to the matching bracket with `%`, select char/line/rect with `v`/`V`/`Ctrl-V`, yank with `y` (also `Y`/`D`), quit with `q`/`Esc`. `J`/`K` move a line down/up; `Ctrl-Y` moves up like `Ctrl-E` moves down. `]` pastes the newest yank (server buffer; yank also copies via OSC 52) and `=` lets you pick an older one. Copy selection tracks its content as the ring drops old lines; a resize reflow clears copy state so absolute line ids never point at the wrong line.

### Command prompt

`:` runs a climux command without typing `climux`: e.g. `split -h`, `new-window -n work`, `rename-session dev`, `resize-pane -L 5`, `move-window -t other`.

Line editing: `Ctrl-A`/`Ctrl-E` home/end, `Ctrl-K`/`Ctrl-U` kill to end/start, `Ctrl-W` delete word, `Tab` completes the command. `Ctrl-P`/`Ctrl-N` recall older/newer commands, and `Ctrl-R` starts a reverse history search (type to narrow, `Ctrl-R` again for an older match, `Enter` accepts, `Esc` cancels).

`choose-session` and `choose-window` open the session and window pickers from the prompt (same as `prefix+s` / `prefix+w`). In a picker, type to fuzzy-filter, arrows move, `Enter` selects, `Esc` closes; in the window picker `Ctrl-X` kills the selected window.

## Mouse

Mouse is on by default. Click focuses panes, wheel scrolls copy mode, drag selects, right-click opens menus, and status tabs are clickable. `Ctrl+click` opens a hyperlink. On the status row, wheel scrolls the window tabs (or switches sessions over the session name), dragging a tab reorders windows, and double-clicking a tab renames it. Hold `Shift` to bypass app mouse tracking and select locally. `copy-on-select` is available:

```sh
climux config set copy-on-select on
```

## Config

Config lives in `~/.config/climux/config` (or `$XDG_CONFIG_HOME/climux/`):

```sh
climux config set prefix C-b
climux config set shell /bin/zsh
climux config set status-position top
climux config bind x kill-pane
climux config set env_EDITOR nvim
climux config list
```

Useful keys:

- `prefix` (default `C-a`), `shell` (default `/bin/bash` / `$SHELL` fallback)
- `mouse` / `copy-on-select` / `visual-bell` (`on`/`off`)
- `history-limit` (scrollback lines per pane, 100-100000, default 2000)
- `base-index` (window numbering), `theme` (`dark`/`light`)
- `border-style` (`single`/`double`/`heavy`/`none`), `pane-border-status` (`off`/`top`/`bottom`)
- `status-position` (`top`/`bottom`), `status-left`, `status-right`, `status-interval`
- `bind_*` / `unbind` for prefix bindings (`climux config bind -n KEY ACTION` for the no-prefix table, `-T copy-mode` for copy mode), `env_*` to inject env into panes
- `climux config set -a status-left TEXT` appends instead of replacing

Status tokens: `#S` session, `#W` window, `#I` index, `#P` pane, `#T` title, `#H` host / `#h` short host, `#F/#D` cwd/path, `#C` attached clients, `##` literal `#`. Long forms work too: `#{session_name}`, `#{window_name}`, `#{pane_current_path}`, ... `#(cmd)` runs a shell command and shows its first line, refreshed every `status-interval` (e.g. `status-right=#(date +%H:%M) #H`).

Resize: `prefix + H/J/K/L` (repeatable within 500ms, no re-prefix) or Shift+arrows. Mouse drag on a border resizes splits.

Copy/mouse: mouse is on by default (click focus, drag select, wheel scroll copy mode, right-click menus). `copy-on-select on` yanks on mouse release. Yank goes to server buffer + OSC 52 + `xclip`/`xsel`/`wl-copy` when available.

`~/.config/climux/autostart` is an optional POSIX shell hook run on client/argv invocations (not by `server start`; `CLIMUX_HOOK=1` prevents re-entry). Pane-exit/bell hooks also receive `CLIMUX_SESSION`, `CLIMUX_PANE_ID`, `CLIMUX_HOOK` and (on exit) `CLIMUX_EXIT_CODE`, with a 30s runtime cap.

## Diagnostics / LTS

```bash
climux doctor --bundle /tmp/climux-doctor.txt
climux config migrate --dry-run
climux config migrate
climux mcp --read-only --deny-tool send_input --require-approval --token "$CLIMUX_MCP_TOKEN"
```

See `docs/LTS.md` for compatibility policy and release artifacts.

## Build from source

Requires Zig 0.16.

```sh
zig build
zig build test --summary all
```

Binary: `zig-out/bin/climux`. On Linux hosts the default target is `x86_64-linux-musl` for clean `forkpty` linking; override with `-Dtarget=...`. CI runs the same build and test commands on push and pull requests.

## Known limitations / next steps

- **FreeBSD runtime validation:** FreeBSD binaries are cross-built on Linux but have not been run on a FreeBSD host.
- **TUI fidelity:** the VT emulator covers common interactive apps but not every scroll-region/origin, insert/delete, linefeed, wrap, or resize edge case. Full-screen vim/htop fidelity is intentionally out of scope for now.
- **Terminal queries and input:** keep bracketed paste/mouse/keyboard paths lossless and answer remaining common terminal queries; some query-waiting shells/apps can still block, so the pane shell defaults to `/bin/bash` (configurable with `shell`).
- **Copy/search:** keep scrollback search, selection modes, and yank/paste reliable and fast across local and SSH terminals.
- **Sessions and layouts:** a few solid layouts, tiny key=value config, and leak-free detach/reattach with dead-pane recovery (`pane dead` overlay + `prefix+R` respawn) remain the core priorities.

## Notes

- Platforms: Linux (tested); FreeBSD binaries are cross-built but runtime-unvalidated. macOS and Windows are not supported.
- Socket: `CLIMUX_SOCKET` or `$XDG_RUNTIME_DIR/climux-<uid>.sock` or `/tmp/climux-<uid>.sock`.
- Panes use `config shell`, else `$SHELL`, else `/bin/bash`.
- climux is intentionally small; it covers the core multiplexer workflow, not every tmux feature.
