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
- **Small and honest.** Linux/macOS/FreeBSD, single static-ish Zig binary, no plugin runtime. Built for the common case, not every tmux corner.
- **Good terminal behavior.** 256-color + truecolor, alt-screen TUIs, scrollback, search, bracketed paste, mouse forwarding, DEC line-drawing boxes.

## Install

```sh
curl -fsSL https://raw.githubusercontent.com/climux/climux/master/install.sh | sh
```

Installs the latest release to `$HOME/.local/bin` (`INSTALL_DIR` overrides).

Release targets: `x86_64-linux-musl`, `aarch64-linux-musl`, `x86_64-macos`, `aarch64-macos`, `x86_64-freebsd`, `aarch64-freebsd`.

## 30-second start

```sh
climux                  # attach/create "default"
climux session new work # create session
climux attach work      # attach (creates if missing)
climux server status    # running? + socket path
```

Detach with `Ctrl-A d`. Reattach with `climux`. Sessions survive detach.

Multiple clients can attach to the same session (shared view/input; sized to the smallest attached terminal). `attach -d` steals it; `attach -r` is read-only.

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
| `/` | search |
| `:` | command prompt |
| `?` | help |
| `Ctrl-L` | redraw |
| `Ctrl-A` | send literal Ctrl-A |

### Copy mode

`[` enters scrollback (2000 lines per pane). Move with arrows/`hjkl`/word motions (`w`/`b`/`e`), page with `PgUp/PgDn`, search with `/` `?` `n` `N`, select char/line/rect with `v`/`V`/`Ctrl-V`, yank with `y` (also `Y`/`D`), quit with `q`/`Esc`. `]` pastes the last yank (server buffer; yank also copies via OSC 52). Copy selection tracks its content as the ring drops old lines; a resize reflow clears copy state so absolute line ids never point at the wrong line.

### Command prompt

`:` runs a climux command without typing `climux`: e.g. `split -h`, `new-window -n work`, `rename-session dev`, `resize-pane -L 5`, `move-window -t other`.

## Mouse

Mouse is on by default. Click focuses panes, wheel scrolls copy mode, drag selects, right-click opens menus, and status tabs are clickable. Hold `Shift` to bypass app mouse tracking and select locally. `copy-on-select` is available:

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
- `mouse` / `copy-on-select` (`on`/`off`)
- `base-index` (window numbering), `theme` (`dark`/`light`)
- `border-style` (`single`/`double`/`heavy`/`none`), `pane-border-status` (`off`/`top`/`bottom`)
- `status-position` (`top`/`bottom`), `status-left`, `status-right`, `status-interval`
- `bind_*` / `unbind` for prefix bindings, `env_*` to inject env into panes

Status tokens: `#S` session, `#W` window, `#I` index, `#P` pane, `#T` title, `#H/#h` host, `#F/#D` cwd/path, `##` literal `#`.

Resize: `prefix + H/J/K/L` (repeatable within 500ms, no re-prefix) or Shift+arrows. Mouse drag on a border resizes splits.

Copy/mouse: mouse is on by default (click focus, drag select, wheel scroll copy mode, right-click menus). `copy-on-select on` yanks on mouse release. Yank goes to server buffer + OSC 52 + `xclip`/`xsel`/`wl-copy`/`pbcopy` when available.

`~/.config/climux/autostart` is an optional POSIX shell hook run on client/argv invocations (not by `server start`; `CLIMUX_HOOK=1` prevents re-entry).

## Build from source

Requires Zig 0.16.

```sh
zig build
zig build test --summary all
```

Binary: `zig-out/bin/climux`. On Linux hosts the default target is `x86_64-linux-musl` for clean `forkpty` linking; override with `-Dtarget=...`.

## Must-have next (climux style)

Grounded in tmux's change history, but kept small:

- **TUI correctness:** scroll-region/origin edge cases, insert/delete/linefeed/wrap behavior, and predictable resize/reflow (normal-screen height shrink preserves into scrollback; width change does basic soft-wrap reflow for visible rows+history with wrap flags; alt-screen stable; DECSC/DECRC restores cursor+SGR+wrap/origin subset; LNM supported).
- **Input reliability:** keep bracketed paste/mouse/keyboard paths lossless (lone `Esc` no longer hangs on paste-start detection); answer common terminal queries so apps don’t hang. Kitty keyboard / modifyOtherKeys: tracked minimally (no full protocol), but safe/no-hang.
- **Copy/search that feels instant:** fast scrollback search, clear selection modes, yank/paste that works across local/SSH terminals.
- **Simple layouts + resize:** a few solid layouts and keyboard/mouse resize; no layout DSL.
- **Config that stays tiny:** key=value, binds, env, status tokens — no scripting language.
- **Rock-solid sessions:** no PTY leaks/crashes, clean detach/reattach, clear dead-pane recovery (`pane dead` overlay + `prefix+R` respawn).

## Notes

- Platforms: Linux, macOS, FreeBSD. Windows not supported.
- Socket: `CLIMUX_SOCKET` or `$XDG_RUNTIME_DIR/climux-<uid>.sock` or `/tmp/climux-<uid>.sock`.
- Panes use `config shell`, else `$SHELL`, else `/bin/bash`.
- climux is intentionally small; it covers the core multiplexer workflow, not every tmux feature.
