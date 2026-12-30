//! Optional user config hook (POSIX sh, side effects) + separate settings file
//! managed by `climux config set/get/list/unset`. Server never runs the hook.
const std = @import("std");
const protocol = @import("protocol.zig");
const vt = @import("vt.zig");

pub const BindAction = union(enum) {
    action: protocol.Action,
    detach,
    search,
    command,
    session_menu,
    pane_pick,
};

pub const EnvEntry = struct { name: []const u8, value: []const u8 };

pub const Config = struct {
    prefix: u8 = 0x01,
    shell: []const u8 = "/bin/bash",
    mouse: bool = true,
    copy_on_select: bool = false,
    visual_bell: bool = false, // flash instead of ringing the terminal bell
    history_limit: u32 = 2000, // scrollback lines per pane
    base_index: u16 = 1,
    theme: []const u8 = "dark",
    border_style: u8 = 1,
    pane_border_status: u8 = 1, // 0 off, 1 top, 2 bottom
    clipboard_policy: u8 = 1, // 0 deny, 1 write-only, 2 allow (read queries)
    status_position: u8 = 0, // 0 bottom, 1 top
    status_left: []const u8 = "", // empty = "[#S] " default
    status_right: []const u8 = "", // empty = show cwd
    status_interval: u16 = 15, // seconds; 0 disables periodic refresh
    state_interval: u16 = 60, // seconds; 0 disables periodic state save
    hook_pane_exit: []const u8 = "",
    hook_bell: []const u8 = "",
    resize_policy: u8 = 0, // 0 smallest, 1 largest, 2 latest
    follow_focus: bool = true, // independent client viewports when false
    accessible: bool = false, // plain-text low-noise render hints
    reconnect_on_drop: bool = false, // retry attach after transport drop
    binds: [256]?BindAction = [_]?BindAction{null} ** 256, // prefix table
    root_binds: [256]?BindAction = [_]?BindAction{null} ** 256, // root table (-n)
    copy_binds: [256]?BindAction = [_]?BindAction{null} ** 256, // copy-mode table
    env: []const EnvEntry = &.{},
};

const prefix_key = "prefix=";

/// Config (settings) path: CLIMUX_CONFIG -> $XDG_CONFIG_HOME/climux/config -> ~/.config/climux/config
pub fn configPath(alloc: std.mem.Allocator, env: *const std.process.Environ.Map) !?[]u8 {
    if (env.get("CLIMUX_CONFIG")) |p| {
        if (p.len > 0) return try alloc.dupe(u8, p);
    }
    if (env.get("XDG_CONFIG_HOME")) |d| {
        if (d.len > 0) return try std.fmt.allocPrint(alloc, "{s}/climux/config", .{d});
    }
    if (env.get("HOME")) |h| {
        if (h.len > 0) return try std.fmt.allocPrint(alloc, "{s}/.config/climux/config", .{h});
    }
    return null;
}

/// Autostart hook path: CLIMUX_AUTOSTART -> $XDG_CONFIG_HOME/climux/autostart -> ~/.config/climux/autostart
pub fn autostartPath(alloc: std.mem.Allocator, env: *const std.process.Environ.Map) !?[]u8 {
    if (env.get("CLIMUX_AUTOSTART")) |p| {
        if (p.len > 0) return try alloc.dupe(u8, p);
    }
    if (env.get("XDG_CONFIG_HOME")) |d| {
        if (d.len > 0) return try std.fmt.allocPrint(alloc, "{s}/climux/autostart", .{d});
    }
    if (env.get("HOME")) |h| {
        if (h.len > 0) return try std.fmt.allocPrint(alloc, "{s}/.config/climux/autostart", .{h});
    }
    return null;
}

/// `C-<letter>` (case-insensitive) -> control byte, e.g. `C-a` -> 0x01.
pub fn parsePrefix(v: []const u8) ?u8 {
    if (v.len != 3 or (v[0] != 'C' and v[0] != 'c') or v[1] != '-') return null;
    const ch = std.ascii.toLower(v[2]);
    if (ch < 'a' or ch > 'z') return null;
    return ch - 'a' + 1;
}


/// Pane shell: an absolute path with no control bytes.
pub fn validShell(v: []const u8) bool {
    if (v.len == 0 or v[0] != '/') return false;
    for (v) |b| if (b < 0x20 or b == 0x7f) return false;
    return true;
}

/// True when `v` contains no byte `sh` would act on when the config is sourced.
/// Required by the write path only: a hand-written file is the user's own code.
pub fn shellSafe(v: []const u8) bool {
    for (v) |b| switch (b) {
        ' ', '\t', '$', '`', '\\', '"', '\'', ';', '&', '|', '<', '>', '(', ')', '{', '}', '[', ']', '*', '?', '!', '#' => return false,
        else => {},
    };
    return true;
}

/// Inverse of `parsePrefix` for display: 0x01 -> `C-a`.
pub fn prefixName(buf: *[3]u8, b: u8) []const u8 {
    buf.* = .{ 'C', '-', if (b >= 1 and b <= 26) 'a' + (b - 1) else '?' };
    return buf;
}

const Raw = struct {
    prefix: ?[]const u8 = null,
    shell: ?[]const u8 = null,
    mouse: ?[]const u8 = null,
    copy_on_select: ?[]const u8 = null,
    base_index: ?[]const u8 = null,
    theme: ?[]const u8 = null,
    border_style: ?[]const u8 = null,
    pane_border_status: ?[]const u8 = null,
    status_position: ?[]const u8 = null,
    status_left: ?[]const u8 = null,
    status_right: ?[]const u8 = null,
    status_interval: ?[]const u8 = null,
};

fn parseRaw(out: []const u8) Raw {
    var raw = Raw{};
    var lines = std.mem.splitScalar(u8, out, '\n');
    while (lines.next()) |line| {
        // An empty value counts as unset (the eval always prints every key).
        if (std.mem.startsWith(u8, line, prefix_key)) {
            const v = line[prefix_key.len..];
            if (v.len > 0) raw.prefix = v;
        } else if (std.mem.startsWith(u8, line, "shell=")) {
            const v = line["shell=".len..];
            if (v.len > 0) raw.shell = v;
        } else if (std.mem.startsWith(u8, line, "mouse=")) {
            const v = line["mouse=".len..];
            if (v.len > 0) raw.mouse = v;
        } else if (std.mem.startsWith(u8, line, "copy-on-select=")) {
            const v = line["copy-on-select=".len..];
            if (v.len > 0) raw.copy_on_select = v;
        } else if (std.mem.startsWith(u8, line, "base-index=")) {
            const v = line["base-index=".len..];
            if (v.len > 0) raw.base_index = v;
        } else if (std.mem.startsWith(u8, line, "theme=")) {
            const v = line["theme=".len..];
            if (v.len > 0) raw.theme = v;
        } else if (std.mem.startsWith(u8, line, "border-style=")) {
            const v = line["border-style=".len..];
            if (v.len > 0) raw.border_style = v;
        } else if (std.mem.startsWith(u8, line, "pane-border-status=")) {
            const v = line["pane-border-status=".len..];
            if (v.len > 0) raw.pane_border_status = v;
        } else if (std.mem.startsWith(u8, line, "status-position=")) {
            const v = line["status-position=".len..];
            if (v.len > 0) raw.status_position = v;
        } else if (std.mem.startsWith(u8, line, "status-left=")) {
            const v = line["status-left=".len..];
            if (v.len > 0) raw.status_left = v;
        } else if (std.mem.startsWith(u8, line, "status-right=")) {
            const v = line["status-right=".len..];
            if (v.len > 0) raw.status_right = v;
        } else if (std.mem.startsWith(u8, line, "status-interval=")) {
            const v = line["status-interval=".len..];
            if (v.len > 0) raw.status_interval = v;
        }
    }
    return raw;
}

fn parseBorderStyle(v: []const u8) ?u8 {
    if (std.mem.eql(u8, v, "single")) return 1;
    if (std.mem.eql(u8, v, "double")) return 2;
    if (std.mem.eql(u8, v, "heavy")) return 3;
    if (std.mem.eql(u8, v, "none")) return 0;
    if (std.mem.eql(u8, v, "active-only")) return 4;
    return null;
}

fn parsePaneBorderStatus(v: []const u8) ?u8 {
    if (std.mem.eql(u8, v, "off")) return 0;
    if (std.mem.eql(u8, v, "top")) return 1;
    if (std.mem.eql(u8, v, "bottom")) return 2;
    return null;
}

fn parseStatusPosition(v: []const u8) ?u8 {
    if (std.mem.eql(u8, v, "bottom")) return 0;
    if (std.mem.eql(u8, v, "top")) return 1;
    return null;
}

fn parseBool(v: []const u8) ?bool {
    if (std.mem.eql(u8, v, "on") or std.mem.eql(u8, v, "true") or std.mem.eql(u8, v, "1") or std.mem.eql(u8, v, "yes")) return true;
    if (std.mem.eql(u8, v, "off") or std.mem.eql(u8, v, "false") or std.mem.eql(u8, v, "0") or std.mem.eql(u8, v, "no")) return false;
    return null;
}

fn parseActionName(name: []const u8) ?BindAction {
    if (std.mem.eql(u8, name, "detach")) return .detach;
    if (std.mem.eql(u8, name, "search")) return .search;
    if (std.mem.eql(u8, name, "command")) return .command;
    if (std.mem.eql(u8, name, "session-menu")) return .session_menu;
    if (std.mem.eql(u8, name, "pane-pick")) return .pane_pick;
    const map = .{
        .{ "split-vertical", protocol.Action.split_vertical },
        .{ "split-horizontal", protocol.Action.split_horizontal },
        .{ "focus-left", protocol.Action.focus_left },
        .{ "focus-down", protocol.Action.focus_down },
        .{ "focus-up", protocol.Action.focus_up },
        .{ "focus-right", protocol.Action.focus_right },
        .{ "new-window", protocol.Action.new_window },
        .{ "kill-pane", protocol.Action.kill_pane },
        .{ "kill-window", protocol.Action.kill_window },
        .{ "next-window", protocol.Action.next_window },
        .{ "prev-window", protocol.Action.prev_window },
        .{ "resize-left", protocol.Action.resize_left },
        .{ "resize-down", protocol.Action.resize_down },
        .{ "resize-up", protocol.Action.resize_up },
        .{ "resize-right", protocol.Action.resize_right },
        .{ "zoom-toggle", protocol.Action.zoom_toggle },
        .{ "copy-mode", protocol.Action.copy_mode },
        .{ "layout-next", protocol.Action.layout_next },
        .{ "rotate-panes", protocol.Action.rotate_panes },
    };
    inline for (map) |e| {
        if (std.mem.eql(u8, name, e[0])) return .{ .action = e[1] };
    }
    if (std.meta.stringToEnum(protocol.Action, name)) |a| return .{ .action = a };
    return null;
}

fn isNoneAction(name: []const u8) bool {
    return std.mem.eql(u8, name, "none") or std.mem.eql(u8, name, "unbind");
}

/// Parse a key token for bind-key: single byte, or C-x / M-x / C-space.
fn parseKeyToken(tok: []const u8) ?u8 {
    if (tok.len == 1) return tok[0];
    if (parsePrefix(tok)) |b| return b;
    if (std.ascii.eqlIgnoreCase(tok, "Space")) return ' ';
    if (std.ascii.eqlIgnoreCase(tok, "BSpace") or std.ascii.eqlIgnoreCase(tok, "Backspace") or std.ascii.eqlIgnoreCase(tok, "BS")) return 0x7f;
    return null;
}

const Table = enum { prefix, root, copy_mode };

fn parseTableName(name: []const u8) ?Table {
    if (std.mem.eql(u8, name, "prefix")) return .prefix;
    if (std.mem.eql(u8, name, "root")) return .root;
    if (std.mem.eql(u8, name, "copy-mode") or std.mem.eql(u8, name, "copy-mode-vi") or std.mem.eql(u8, name, "copy")) return .copy_mode;
    return null;
}

fn bindTable(cfg: *Config, table: Table) *[256]?BindAction {
    return switch (table) {
        .prefix => &cfg.binds,
        .root => &cfg.root_binds,
        .copy_mode => &cfg.copy_binds,
    };
}
fn bindTableConst(cfg: *const Config, table: Table) *const [256]?BindAction {
    return switch (table) {
        .prefix => &cfg.binds,
        .root => &cfg.root_binds,
        .copy_mode => &cfg.copy_binds,
    };
}

fn splitTokens(line: []const u8, out: *[16][]const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < line.len and n < out.len) {
        while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
        if (i >= line.len) break;
        if (line[i] == '"' or line[i] == '\'') {
            const q = line[i];
            i += 1;
            const start = i;
            while (i < line.len and line[i] != q) i += 1;
            if (i >= line.len) break; // unterminated quote: drop the rest of the line
            out[n] = line[start..i];
            n += 1;
            i += 1;
        } else {
            const start = i;
            while (i < line.len and line[i] != ' ' and line[i] != '\t') i += 1;
            out[n] = line[start..i];
            n += 1;
        }
    }
    return n;
}

fn applyBindArgs(cfg: *Config, toks: []const []const u8, unbind: bool) void {
    var table: Table = .prefix;
    var i: usize = 0;
    while (i < toks.len) : (i += 1) {
        const t = toks[i];
        if (std.mem.eql(u8, t, "-n")) {
            table = .root;
            continue;
        }
        if (std.mem.eql(u8, t, "-T") or std.mem.eql(u8, t, "-t")) {
            i += 1;
            if (i >= toks.len) return;
            table = parseTableName(toks[i]) orelse return;
            continue;
        }
        if (t.len > 0 and t[0] == '-') continue; // ignore unknown flags (-r etc)
        // t is the key
        const key = parseKeyToken(t) orelse {
            std.debug.print("climux: config: unknown bind key '{s}'\n", .{t});
            return;
        };
        const bt = bindTable(cfg, table);
        if (unbind) {
            bt[key] = null;
            return;
        }
        i += 1;
        if (i >= toks.len) return;
        const action_name = toks[i];
        if (isNoneAction(action_name)) {
            bt[key] = null;
        } else if (parseActionName(action_name)) |act| {
            bt[key] = act;
        } else {
            std.debug.print("climux: config: unknown bind action '{s}'\n", .{action_name});
        }
        return;
    }
}

fn applySetEnv(cfg: *Config, alloc: std.mem.Allocator, toks: []const []const u8, unset: bool) void {
    var i: usize = 0;
    var do_unset = unset;
    while (i < toks.len and toks[i].len > 0 and toks[i][0] == '-') {
        if (std.mem.indexOfScalar(u8, toks[i], 'u') != null) do_unset = true;
        i += 1;
    }
    if (i >= toks.len) return;
    const name = toks[i];
    if (!isEnvName(name)) return;
    i += 1;
    const value: ?[]const u8 = if (do_unset or i >= toks.len) null else toks[i];
    setEnvEntry(cfg, alloc, name, value);
}

fn setEnvEntry(cfg: *Config, alloc: std.mem.Allocator, name: []const u8, value: ?[]const u8) void {
    var found_idx: ?usize = null;
    for (cfg.env, 0..) |e, idx| {
        if (std.mem.eql(u8, e.name, name)) { found_idx = idx; break; }
    }
    if (value == null and found_idx == null) return;
    var new_name: ?[]u8 = null;
    var new_val: ?[]u8 = null;
    if (value) |v| {
        const n = alloc.dupe(u8, name) catch return;
        const val = alloc.dupe(u8, v) catch {
            alloc.free(n);
            return;
        };
        new_name = n;
        new_val = val;
    }
    const new_len = if (value != null)
        (if (found_idx == null) cfg.env.len + 1 else cfg.env.len)
    else
        cfg.env.len - 1;
    const new_slice = alloc.alloc(EnvEntry, new_len) catch {
        if (new_name) |n| alloc.free(n);
        if (new_val) |v| alloc.free(v);
        return;
    };
    var out_i: usize = 0;
    for (cfg.env, 0..) |e, idx| {
        if (idx == found_idx) {
            if (new_name) |n| {
                new_slice[out_i] = .{ .name = n, .value = new_val.? };
                out_i += 1;
            }
            continue;
        }
        new_slice[out_i] = e;
        out_i += 1;
    }
    if (value != null and found_idx == null) {
        new_slice[out_i] = .{ .name = new_name.?, .value = new_val.? };
        out_i += 1;
    }
    if (found_idx) |idx| {
        alloc.free(cfg.env[idx].name);
        alloc.free(cfg.env[idx].value);
    }
    if (cfg.env.len > 0) alloc.free(cfg.env);
    cfg.env = new_slice;
}

fn applyCommandLine(cfg: *Config, alloc: std.mem.Allocator, line: []const u8) void {
    var toks_buf: [16][]const u8 = undefined;
    const n = splitTokens(line, &toks_buf);
    if (n == 0) return;
    const toks = toks_buf[0..n];
    const cmd = toks[0];
    if (std.mem.eql(u8, cmd, "bind-key") or std.mem.eql(u8, cmd, "bind")) {
        applyBindArgs(cfg, toks[1..], false);
    } else if (std.mem.eql(u8, cmd, "unbind-key") or std.mem.eql(u8, cmd, "unbind")) {
        applyBindArgs(cfg, toks[1..], true);
    } else if (std.mem.eql(u8, cmd, "set-environment") or std.mem.eql(u8, cmd, "setenv")) {
        applySetEnv(cfg, alloc, toks[1..], false);
    } else if (std.mem.eql(u8, cmd, "set-option") or std.mem.eql(u8, cmd, "set") or std.mem.eql(u8, cmd, "setw") or std.mem.eql(u8, cmd, "set-window-option")) {
        // minimal: accept `set -g key value` / `set -g key=value`
        var i: usize = 1;
        while (i < toks.len and toks[i].len > 0 and toks[i][0] == '-') i += 1;
        if (i >= toks.len) return;
        const kv = toks[i];
        if (std.mem.indexOfScalar(u8, kv, '=')) |eq| {
            applyKv(cfg, kv[0..eq], kv[eq + 1 ..]);
        } else if (i + 1 < toks.len) {
            applyKv(cfg, kv, toks[i + 1]);
        }
    } else if (std.mem.eql(u8, cmd, "source-file") or std.mem.eql(u8, cmd, "source")) {
        // handled during merge/load; ignore here
    }
}

fn applyKv(cfg: *Config, key: []const u8, v: []const u8) void {
    if (std.mem.eql(u8, key, "prefix")) {
        if (parsePrefix(v)) |b| cfg.prefix = b;
    } else if (std.mem.eql(u8, key, "shell")) {
        if (validShell(v)) cfg.shell = v;
    } else if (std.mem.eql(u8, key, "mouse")) {
        if (parseBool(v)) |b| cfg.mouse = b;
    } else if (std.mem.eql(u8, key, "copy-on-select")) {
        if (parseBool(v)) |b| cfg.copy_on_select = b;
    } else if (std.mem.eql(u8, key, "visual-bell")) {
        if (parseBool(v)) |b| cfg.visual_bell = b;
    } else if (std.mem.eql(u8, key, "history-limit")) {
        const n = std.fmt.parseInt(u32, v, 10) catch cfg.history_limit;
        if (n >= 100 and n <= vt.history_max) cfg.history_limit = n; // same range as `config set`
    } else if (std.mem.eql(u8, key, "base-index")) {
        cfg.base_index = std.fmt.parseInt(u16, v, 10) catch cfg.base_index;
    } else if (std.mem.eql(u8, key, "theme")) {
        if (validTheme(v)) cfg.theme = v;
    } else if (std.mem.eql(u8, key, "border-style")) {
        cfg.border_style = parseBorderStyle(v) orelse cfg.border_style;
    } else if (std.mem.eql(u8, key, "pane-border-status")) {
        cfg.pane_border_status = parsePaneBorderStatus(v) orelse cfg.pane_border_status;
    } else if (std.mem.eql(u8, key, "status-position")) {
        cfg.status_position = parseStatusPosition(v) orelse cfg.status_position;
    } else if (std.mem.eql(u8, key, "status-left")) {
        cfg.status_left = v;
    } else if (std.mem.eql(u8, key, "status-right")) {
        cfg.status_right = v;
    } else if (std.mem.eql(u8, key, "status-interval")) {
        cfg.status_interval = std.fmt.parseInt(u16, v, 10) catch cfg.status_interval;
    } else if (std.mem.eql(u8, key, "state-interval")) {
        cfg.state_interval = std.fmt.parseInt(u16, v, 10) catch cfg.state_interval;
    } else if (std.mem.eql(u8, key, "hook-pane-exit")) {
        cfg.hook_pane_exit = v;
    } else if (std.mem.eql(u8, key, "hook-bell")) {
        cfg.hook_bell = v;
    } else if (std.mem.eql(u8, key, "resize-policy")) {
        cfg.resize_policy = if (std.mem.eql(u8, v, "largest")) 1 else if (std.mem.eql(u8, v, "latest")) 2 else 0;
    } else if (std.mem.eql(u8, key, "follow-focus")) {
        cfg.follow_focus = parseBool(v) orelse cfg.follow_focus;
    } else if (std.mem.eql(u8, key, "accessible")) {
        cfg.accessible = parseBool(v) orelse cfg.accessible;
    } else if (std.mem.eql(u8, key, "reconnect-on-drop")) {
        cfg.reconnect_on_drop = parseBool(v) orelse cfg.reconnect_on_drop;
    }
}

/// Reads known key=value lines; last occurrence wins, unknown ignored. Invalid values keep default.
pub fn parseOutput(out: []const u8) Config {
    var cfg = Config{};
    var lines = std.mem.splitScalar(u8, out, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 or line[0] == '#') continue;
        // tmux-style command lines
        if (std.mem.startsWith(u8, line, "bind-key ") or std.mem.startsWith(u8, line, "bind ") or
            std.mem.startsWith(u8, line, "unbind-key ") or std.mem.startsWith(u8, line, "unbind ") or
            std.mem.startsWith(u8, line, "set-environment ") or std.mem.startsWith(u8, line, "setenv ") or
            std.mem.startsWith(u8, line, "set-option ") or std.mem.startsWith(u8, line, "set ") or
            std.mem.startsWith(u8, line, "setw ") or std.mem.startsWith(u8, line, "set-window-option "))
        {
            // env lines handled by parseOutputAlloc; others are alloc-free.
            if (!(std.mem.startsWith(u8, line, "set-environment ") or std.mem.startsWith(u8, line, "setenv "))) {
                var buf: [4096]u8 = undefined;
                var fba = std.heap.FixedBufferAllocator.init(&buf);
                applyCommandLine(&cfg, fba.allocator(), line);
            }
            continue;
        }
        if (std.mem.startsWith(u8, line, "source-file ") or std.mem.startsWith(u8, line, "source ")) continue; // merged earlier
        if (bindKeyPrefixLen(line)) |bp| {
            if (line.len <= bp + 1) continue;
            // Split after the fixed key byte: the bound key itself may be '='.
            const k = line[0 .. bp + 1];
            const v = line[bp + 2 ..];
            const table: Table = if (std.mem.startsWith(u8, k, "bindn")) .root else if (std.mem.startsWith(u8, k, "bindc")) .copy_mode else .prefix;
            const bt = bindTable(&cfg, table);
            const kb = bindKeyByte(k);
            if (isNoneAction(v)) bt[kb] = null else if (parseActionName(v)) |act| bt[kb] = act;
            continue;
        }
        if (std.mem.indexOfScalar(u8, line, '=')) |eq| {
            const k = line[0..eq];
            const v = line[eq + 1 ..];
            if (v.len == 0) continue;
            applyKv(&cfg, k, v);
        }
    }
    return cfg;
}

pub fn parseOutputAlloc(alloc: std.mem.Allocator, out: []const u8) Config {
    var cfg = parseOutput(out);
    // second pass for env commands needing allocator
    var lines = std.mem.splitScalar(u8, out, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "set-environment ") or std.mem.startsWith(u8, line, "setenv ")) {
            var toks_buf: [16][]const u8 = undefined;
            const n = splitTokens(line, &toks_buf);
            if (n > 0) applySetEnv(&cfg, alloc, toks_buf[1..n], false);
        } else if (std.mem.startsWith(u8, line, "env_")) {
            // already parsed by parseEnvEntries in read(); ignore
        }
    }
    return cfg;
}

fn warn(comptime fmt: []const u8, args: anytype) void {
    std.debug.print("climux: config: " ++ fmt ++ "\n", args);
}

fn parseEnvEntries(alloc: std.mem.Allocator, content: []const u8) []const EnvEntry {
    var list = std.ArrayList(EnvEntry).empty;
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "env_")) continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = line[0..eq];
        if (!isEnvKey(key)) continue;
        const name = alloc.dupe(u8, key[4..]) catch continue;
        const val = alloc.dupe(u8, line[eq + 1 ..]) catch {
            alloc.free(name);
            continue;
        };
        // last wins: replace existing
        var replaced = false;
        for (list.items) |*e| {
            if (std.mem.eql(u8, e.name, name)) {
                alloc.free(e.name);
                alloc.free(e.value);
                e.* = .{ .name = name, .value = val };
                replaced = true;
                break;
            }
        }
        if (!replaced) list.append(alloc, .{ .name = name, .value = val }) catch {
            alloc.free(name);
            alloc.free(val);
        };
    }
    return list.toOwnedSlice(alloc) catch {
        for (list.items) |e| {
            alloc.free(e.name);
            alloc.free(e.value);
        }
        list.deinit(alloc);
        return &.{};
    };
}

fn readFileIfExists(alloc: std.mem.Allocator, io: std.Io, path: []const u8) ?[]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(1 << 20)) catch null;
}

fn mergedContent(alloc: std.mem.Allocator, io: std.Io, content: []const u8, depth: u8) []u8 {
    if (depth == 0) return alloc.dupe(u8, content) catch &.{}; // zero-length slice: freeing it is a no-op
    var out = std.ArrayList(u8).empty;
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line| {
        const src_path = if (std.mem.startsWith(u8, line, "source-file=")) line["source-file=".len..]
        else if (std.mem.startsWith(u8, line, "source=")) line["source=".len..]
        else if (std.mem.startsWith(u8, line, "source-file ")) std.mem.trim(u8, line["source-file ".len..], " \t")
        else if (std.mem.startsWith(u8, line, "source ")) std.mem.trim(u8, line["source ".len..], " \t")
        else null;
        if (src_path) |p| {
            if (p.len > 0) {
                if (readFileIfExists(alloc, io, p)) |src| {
                    defer alloc.free(src);
                    const merged = mergedContent(alloc, io, src, depth - 1);
                    defer alloc.free(merged);
                    if (out.items.len > 0) out.append(alloc, '\n') catch {};
                    out.appendSlice(alloc, merged) catch {};
                } else {
                    warn("source-file not found: {s}", .{p});
                }
            }
            continue;
        }
        if (out.items.len > 0) out.append(alloc, '\n') catch {};
        out.appendSlice(alloc, line) catch {};
    }
    return out.toOwnedSlice(alloc) catch alloc.dupe(u8, content) catch &.{};
}

pub fn layoutsPath(alloc: std.mem.Allocator, env: *const std.process.Environ.Map) !?[]u8 {
    if (env.get("XDG_CONFIG_HOME")) |d| {
        if (d.len > 0) return try std.fmt.allocPrint(alloc, "{s}/climux/layouts", .{d});
    }
    if (env.get("HOME")) |h| {
        if (h.len > 0) return try std.fmt.allocPrint(alloc, "{s}/.config/climux/layouts", .{h});
    }
    return null;
}

pub fn validLayoutName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-' and c != '.') return false;
    return true;
}

pub fn validLayoutPath(value: []const u8) bool {
    if (value.len == 0) return false;
    for (value) |c| if (c < 0x20 or c == 0x7f) return false;
    return true;
}

pub fn layoutGet(alloc: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, name: []const u8) !?[]u8 {
    if (!validLayoutName(name)) return null;
    const found = try layoutsPath(alloc, env);
    const path = found orelse return null;
    defer alloc.free(path);
    const content = std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(256 * 1024)) catch |e| switch (e) {
        error.FileNotFound => return null,
        else => return e,
    };
    defer alloc.free(content);
    var end = content.len;
    while (end > 0 and (content[end - 1] == '\n' or content[end - 1] == '\r')) end -= 1;
    var lines = std.mem.splitScalar(u8, content[0..end], '\n');
    var out: ?[]u8 = null;
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len > name.len and std.mem.startsWith(u8, line, name) and line[name.len] == '=') {
            const v = line[name.len + 1 ..];
            if (!validLayoutPath(v)) continue;
            if (out) |o| alloc.free(o);
            out = try alloc.dupe(u8, v);
        }
    }
    return out;
}

pub fn layoutListContent(alloc: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map) !?[]u8 {
    const found = try layoutsPath(alloc, env);
    const path = found orelse return null;
    defer alloc.free(path);
    const content = std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(256 * 1024)) catch |e| switch (e) {
        error.FileNotFound => return null,
        else => return e,
    };
    return content; // name=path lines, caller owns
}

pub fn layoutSet(alloc: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, name: []const u8, value: []const u8) !void {
    if (!validLayoutName(name) or !validLayoutPath(value)) return error.InvalidLayout;
    const found = try layoutsPath(alloc, env);
    const path = found orelse return error.NoPath;
    defer alloc.free(path);
    const content = std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(256 * 1024)) catch |e| switch (e) {
        error.FileNotFound => try alloc.dupe(u8, ""),
        else => return e,
    };
    defer alloc.free(content);
    const new_content = try editValue(alloc, content, name, value);
    defer alloc.free(new_content);
    try writeFileAtomic(io, path, new_content);
}

pub fn runHookPath(alloc: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, hook_path: []const u8) !u8 {
    if (!validLayoutPath(hook_path)) {
        std.debug.print("climux: layout: bad path\n", .{});
        return 1;
    }
    std.Io.Dir.cwd().access(io, hook_path, .{}) catch |e| switch (e) {
        error.FileNotFound => {
            std.debug.print("climux: layout: not found: {s}\n", .{hook_path});
            return 1;
        },
        else => return e,
    };
    var child_env = env.clone(alloc) catch return 1;
    defer child_env.deinit();
    child_env.put("CLIMUX_HOOK", "1") catch return 1;
    const argv = [_][]const u8{ "/bin/sh", hook_path };
    const res = try std.process.run(alloc, io, .{
        .argv = &argv,
        .environ_map = &child_env,
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
        .timeout = .{ .duration = .{ .raw = std.Io.Duration.fromSeconds(30), .clock = .awake } },
    });
    defer alloc.free(res.stdout);
    defer alloc.free(res.stderr);
    if (res.stderr.len > 0) std.debug.print("{s}", .{res.stderr});
    if (res.stdout.len > 0) std.debug.print("{s}", .{res.stdout});
    return switch (res.term) { .exited => |c| c, else => 255 };
}

fn warnInvalidLines(cfg_path: []const u8, content: []const u8) void {
    var it = std.mem.splitScalar(u8, content, '\n');
    var line_no: usize = 0;
    while (it.next()) |line| {
        line_no += 1;
        if (line.len == 0 or line[0] == '#') continue;
        if (std.mem.startsWith(u8, line, "source-file ") or std.mem.startsWith(u8, line, "source ")) continue;
        if (std.mem.startsWith(u8, line, "source-file=") or std.mem.startsWith(u8, line, "source=")) continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = line[0..eq];
        const val = line[eq + 1 ..];
        if (!knownKey(key)) continue;
        if (val.len == 0) continue;
        if (!validValue(key, val)) invalidValueAt(cfg_path, line_no, key, val);
    }
}

/// Read known key=value lines from the config file. No hook execution.
pub fn read(alloc: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map) Config {
    const found = configPath(alloc, env) catch return .{};
    const cfg_path = found orelse return .{};
    defer alloc.free(cfg_path);
    const content = std.Io.Dir.cwd().readFileAlloc(io, cfg_path, alloc, .limited(1 << 20)) catch return .{};
    defer alloc.free(content);
    warnInvalidLines(cfg_path, content);
    const merged = mergedContent(alloc, io, content, 4);
    defer alloc.free(merged);
    var cfg = parseOutputAlloc(alloc, merged);
    const def = Config{};
    if (cfg.shell.ptr != def.shell.ptr) cfg.shell = alloc.dupe(u8, cfg.shell) catch def.shell;
    if (cfg.theme.ptr != def.theme.ptr) cfg.theme = alloc.dupe(u8, cfg.theme) catch def.theme;
    if (cfg.status_left.ptr != def.status_left.ptr) cfg.status_left = alloc.dupe(u8, cfg.status_left) catch def.status_left;
    if (cfg.status_right.ptr != def.status_right.ptr) cfg.status_right = alloc.dupe(u8, cfg.status_right) catch def.status_right;
    if (cfg.hook_pane_exit.ptr != def.hook_pane_exit.ptr) cfg.hook_pane_exit = alloc.dupe(u8, cfg.hook_pane_exit) catch def.hook_pane_exit;
    if (cfg.hook_bell.ptr != def.hook_bell.ptr) cfg.hook_bell = alloc.dupe(u8, cfg.hook_bell) catch def.hook_bell;
    const env_entries = parseEnvEntries(alloc, merged);
    if (env_entries.len > 0) {
        // replace (not just discard) the setenv-derived entries: name/value are owned dupes
        for (cfg.env) |e| {
            alloc.free(e.name);
            alloc.free(e.value);
        }
        if (cfg.env.len > 0) alloc.free(cfg.env);
        cfg.env = env_entries; // env_ lines override/extend
    }
    return cfg;
}

/// Read config values, then run the autostart hook once for side effects.
/// Hook failure warns and keeps parsed values.
pub fn load(alloc: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map) Config {
    const cfg = read(alloc, io, env);
    const found = autostartPath(alloc, env) catch return cfg;
    const hook_path = found orelse return cfg;
    defer alloc.free(hook_path);
    std.Io.Dir.cwd().access(io, hook_path, .{}) catch |e| switch (e) {
        error.FileNotFound => return cfg, // absent hook is normal
        else => {},
    };
    var child_env = env.clone(alloc) catch return cfg;
    defer child_env.deinit();
    child_env.put("CLIMUX_HOOK", "1") catch return cfg;
    const argv = [_][]const u8{ "/bin/sh", hook_path };
    const res = std.process.run(alloc, io, .{
        .argv = &argv,
        .environ_map = &child_env,
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
        .timeout = .{ .duration = .{ .raw = std.Io.Duration.fromSeconds(2), .clock = .awake } },
    }) catch |e| {
        warn("evaluation error: {s}", .{@errorName(e)});
        return cfg;
    };
    defer alloc.free(res.stdout);
    defer alloc.free(res.stderr);
    const code: u8 = switch (res.term) {
        .exited => |c| c,
        else => 255,
    };
    if (code != 0) warn("hook failed (exit {d})", .{code});
    return cfg;
}

/// Returns the new file content. `value == null` removes every `<key>=` line.
/// A line matches only when it starts with `key ++ "="` at byte 0 (same rule as
/// `parseRaw`); the trailing newline is normalized to exactly one.
pub fn editValue(alloc: std.mem.Allocator, content: []const u8, key: []const u8, value: ?[]const u8) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);

    var end = content.len;
    while (end > 0 and content[end - 1] == '\n') end -= 1;
    var lines = std.mem.splitScalar(u8, content[0..end], '\n');
    while (lines.next()) |line| {
        if (line.len > key.len and std.mem.startsWith(u8, line, key) and line[key.len] == '=') continue;
        if (out.items.len > 0) try out.append(alloc, '\n');
        try out.appendSlice(alloc, line);
    }
    if (value) |v| {
        if (out.items.len > 0) try out.append(alloc, '\n');
        try out.appendSlice(alloc, key);
        try out.append(alloc, '=');
        try out.appendSlice(alloc, v);
    }
    if (out.items.len > 0) try out.append(alloc, '\n');
    return out.toOwnedSlice(alloc);
}

fn writeFileAtomic(io: std.Io, cfg_path: []const u8, content: []const u8) !void {
    const dir = std.Io.Dir.cwd();
    const perms: std.Io.File.Permissions = blk: {
        const st = dir.statFile(io, cfg_path, .{}) catch |e| switch (e) {
            error.FileNotFound => break :blk .default_file,
            else => return e,
        };
        break :blk st.permissions;
    };
    var atomic = try dir.createFileAtomic(io, cfg_path, .{
        .make_path = true,
        .replace = true,
        .permissions = perms,
    });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, content);
    try atomic.replace(io);
}

pub fn pinnedSessionsPath(alloc: std.mem.Allocator, env: *const std.process.Environ.Map) !?[]u8 {
    const p = try configPath(alloc, env) orelse return null;
    defer alloc.free(p);
    const dir = std.fs.path.dirname(p) orelse ".";
    return try std.fmt.allocPrint(alloc, "{s}/pinned-sessions", .{dir});
}

pub fn readPinnedSessions(alloc: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map) std.ArrayList([]u8) {
    var out = std.ArrayList([]u8).empty;
    const path = pinnedSessionsPath(alloc, env) catch return out;
    const p = path orelse return out;
    defer alloc.free(p);
    const content = std.Io.Dir.cwd().readFileAlloc(io, p, alloc, .limited(64 * 1024)) catch return out;
    defer alloc.free(content);
    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        const dup = alloc.dupe(u8, line) catch continue;
        out.append(alloc, dup) catch {
            alloc.free(dup);
            continue;
        };
    }
    return out;
}

pub fn writePinnedSessions(alloc: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, names: []const []const u8) void {
    const path = pinnedSessionsPath(alloc, env) catch return;
    const p = path orelse return;
    defer alloc.free(p);
    var out = std.ArrayList(u8).empty;
    defer out.deinit(alloc);
    for (names) |name| {
        out.appendSlice(alloc, name) catch return;
        out.append(alloc, '\n') catch return;
    }
    writeFileAtomic(io, p, out.items) catch return;
}

fn isEnvKey(key: []const u8) bool {
    if (!std.mem.startsWith(u8, key, "env_") or key.len <= 4) return false;
    const name = key[4..];
    if (name.len == 0) return false;
    if (!std.ascii.isAlphabetic(name[0]) and name[0] != '_') return false;
    for (name[1..]) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    return true;
}

fn bindKeyPrefixLen(line: []const u8) ?usize {
    if (std.mem.startsWith(u8, line, "bind_")) return 5;
    if (std.mem.startsWith(u8, line, "bindn_")) return 6;
    if (std.mem.startsWith(u8, line, "bindc_")) return 6;
    return null;
}

fn isBindKey(key: []const u8) bool {
    // only the underscore forms are parsed from the config file; a `bind-` key would
    // validate but never take effect, so reject it instead.
    return (std.mem.startsWith(u8, key, "bind_") and key.len == 6) or
        (std.mem.startsWith(u8, key, "bindn_") and key.len == 7) or
        (std.mem.startsWith(u8, key, "bindc_") and key.len == 7);
}

fn bindKeyByte(key: []const u8) u8 {
    return key[key.len - 1];
}

fn isEnvName(name: []const u8) bool {
    if (name.len == 0) return false;
    if (!std.ascii.isAlphabetic(name[0]) and name[0] != '_') return false;
    for (name[1..]) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    return true;
}

fn knownKey(key: []const u8) bool {
    return std.mem.eql(u8, key, "prefix") or
        std.mem.eql(u8, key, "shell") or
        std.mem.eql(u8, key, "mouse") or
        std.mem.eql(u8, key, "copy-on-select") or
        std.mem.eql(u8, key, "visual-bell") or
        std.mem.eql(u8, key, "history-limit") or
        std.mem.eql(u8, key, "base-index") or
        std.mem.eql(u8, key, "theme") or
        std.mem.eql(u8, key, "border-style") or
        std.mem.eql(u8, key, "pane-border-status") or
        std.mem.eql(u8, key, "status-position") or
        std.mem.eql(u8, key, "status-left") or
        std.mem.eql(u8, key, "status-right") or
        std.mem.eql(u8, key, "status-interval") or
        std.mem.eql(u8, key, "state-interval") or
        std.mem.eql(u8, key, "resize-policy") or
        std.mem.eql(u8, key, "hook-pane-exit") or
        std.mem.eql(u8, key, "hook-bell") or
        isBindKey(key) or
        isEnvKey(key);
}

pub fn validTheme(v: []const u8) bool {
    return std.mem.eql(u8, v, "dark") or std.mem.eql(u8, v, "light") or std.mem.eql(u8, v, "high-contrast");
}

fn validValue(key: []const u8, v: []const u8) bool {
    if (std.mem.eql(u8, key, "prefix")) return parsePrefix(v) != null;
    if (std.mem.eql(u8, key, "mouse") or std.mem.eql(u8, key, "copy-on-select") or std.mem.eql(u8, key, "visual-bell")) return parseBool(v) != null;
    if (std.mem.eql(u8, key, "base-index")) {
        const n = std.fmt.parseInt(u16, v, 10) catch return false;
        return n <= 99;
    }
    if (std.mem.eql(u8, key, "theme")) return validTheme(v);
    if (std.mem.eql(u8, key, "border-style")) return parseBorderStyle(v) != null;
    if (std.mem.eql(u8, key, "pane-border-status")) return parsePaneBorderStatus(v) != null;
    if (std.mem.eql(u8, key, "status-position")) return parseStatusPosition(v) != null;
    if (std.mem.eql(u8, key, "status-left") or std.mem.eql(u8, key, "status-right")) {
        // The status row intentionally supports spaces and #-tokens; only raw control bytes are unsafe.
        for (v) |b| if (b < 0x20 or b == 0x7f) return false;
        return true;
    }
    if (std.mem.eql(u8, key, "history-limit")) {
        const n = std.fmt.parseInt(u32, v, 10) catch return false;
        return n >= 100 and n <= vt.history_max;
    }
    if (std.mem.eql(u8, key, "status-interval")) {
        const n = std.fmt.parseInt(u16, v, 10) catch return false;
        return n <= 3600;
    }
    if (std.mem.eql(u8, key, "state-interval")) {
        const n = std.fmt.parseInt(u16, v, 10) catch return false;
        return n <= 3600;
    }
    if (std.mem.eql(u8, key, "resize-policy")) return std.mem.eql(u8, v, "smallest") or std.mem.eql(u8, v, "largest") or std.mem.eql(u8, v, "latest");
    if (std.mem.eql(u8, key, "hook-pane-exit") or std.mem.eql(u8, key, "hook-bell")) {
        for (v) |b| if (b == 0 or b == '\n' or b == '\r') return false;
        return true;
    }
    if (isBindKey(key)) return parseActionName(v) != null or isNoneAction(v);
    if (isEnvKey(key)) {
        for (v) |b| if (b == 0 or b == '\n' or b == '\r') return false;
        return true;
    }
    return validShell(v) and shellSafe(v);
}

fn unknownKey(key: []const u8) u8 {
    std.debug.print("climux: config: unknown key '{s}' (known: prefix, shell, mouse, copy-on-select, visual-bell, history-limit, base-index, theme, border-style, pane-border-status, status-position, status-left, status-right, status-interval, state-interval, resize-policy, hook-pane-exit, hook-bell, bind_<key>, bindn_<key>, bindc_<key>, env_<NAME>)\n", .{key});
    return 1;
}

fn invalidValueMsg(key: []const u8, v: []const u8) void {
    if (std.mem.eql(u8, key, "prefix")) {
        std.debug.print("invalid 'prefix' value '{s}' (expected C-<letter>)", .{v});
    } else if (std.mem.eql(u8, key, "history-limit")) {
        std.debug.print("invalid 'history-limit' value '{s}' (expected 100-100000)", .{v});
    } else if (std.mem.eql(u8, key, "mouse") or std.mem.eql(u8, key, "copy-on-select") or std.mem.eql(u8, key, "visual-bell")) {
        std.debug.print("invalid '{s}' value '{s}' (expected on|off)", .{ key, v });
    } else if (std.mem.eql(u8, key, "base-index")) {
        std.debug.print("invalid 'base-index' value '{s}' (expected 0-99)", .{v});
    } else if (std.mem.eql(u8, key, "theme")) {
        std.debug.print("invalid 'theme' value '{s}' (expected dark|light)", .{v});
    } else if (std.mem.eql(u8, key, "status-position")) {
        std.debug.print("invalid 'status-position' value '{s}' (expected top|bottom)", .{v});
    } else if (std.mem.eql(u8, key, "status-interval") or std.mem.eql(u8, key, "state-interval")) {
        std.debug.print("invalid '{s}' value '{s}' (expected 0-3600)", .{ key, v });
    } else if (std.mem.eql(u8, key, "status-left") or std.mem.eql(u8, key, "status-right")) {
        std.debug.print("invalid '{s}' value (control characters are not allowed)", .{key});
    } else if (std.mem.startsWith(u8, key, "bind_") or std.mem.startsWith(u8, key, "bind-")) {
        std.debug.print("invalid bind action '{s}' for '{s}' (or 'none')", .{ v, key });
    } else if (isEnvKey(key)) {
        std.debug.print("invalid env value for '{s}'", .{key});
    } else {
        std.debug.print("invalid 'shell' value '{s}' (absolute path, no whitespace or shell metacharacters)", .{v});
    }
}

fn invalidValue(key: []const u8, v: []const u8) void {
    std.debug.print("climux: config: ", .{});
    invalidValueMsg(key, v);
    std.debug.print("\n", .{});
}

fn invalidValueAt(path: []const u8, line_no: usize, key: []const u8, v: []const u8) void {
    std.debug.print("climux: config: {s}:{d}: ", .{ path, line_no });
    invalidValueMsg(key, v);
    std.debug.print("\n", .{});
}

const config_usage = "usage: climux config set|unset|get|list | source-file <path> | bind|unbind <key> [action]\n";

fn usageErr(comptime tail: []const u8) u8 {
    if (tail.len == 0) {
        std.debug.print("{s}", .{config_usage});
    } else {
        std.debug.print("usage: climux config " ++ tail ++ "\n", .{});
    }
    return 1;
}

fn editKey(alloc: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, key: []const u8, value: ?[]const u8) !u8 {
    if (!knownKey(key)) return unknownKey(key);
    if (value) |v| {
        if (!validValue(key, v)) {
            invalidValue(key, v);
            return 1;
        }
    }
    const found = try configPath(alloc, env);
    const cfg_path = found orelse {
        std.debug.print("climux: config: no config path (set CLIMUX_CONFIG, XDG_CONFIG_HOME or HOME)\n", .{});
        return 1;
    };
    defer alloc.free(cfg_path);

    const old = std.Io.Dir.cwd().readFileAlloc(io, cfg_path, alloc, .limited(1 << 20)) catch |e| switch (e) {
        error.FileNotFound => null,
        else => {
            std.debug.print("climux: config: {s}: {s}\n", .{ cfg_path, @errorName(e) });
            return 1;
        },
    };
    defer {
        if (old) |o| alloc.free(o);
    }
    if (old == null and value == null) return 0; // unset on a missing file: no-op

    const content = try editValue(alloc, if (old) |o| o else "", key, value);
    defer alloc.free(content);
    if (old) |o| if (std.mem.eql(u8, o, content)) return 0;

    writeFileAtomic(io, cfg_path, content) catch |e| {
        std.debug.print("climux: config: {s}: {s}\n", .{ cfg_path, @errorName(e) });
        return 1;
    };
    return 0;
}

fn show(alloc: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, out: std.Io.File, key: ?[]const u8) !u8 {
    const cfg = load(alloc, io, env);
    return showCfg(io, out, &cfg, key);
}

fn showCfg(io: std.Io, out: std.Io.File, cfg: *const Config, key: ?[]const u8) !u8 {
    if (key) |k| if (!knownKey(k)) return unknownKey(k);
    var buf: [3]u8 = undefined;
    var nbuf: [8]u8 = undefined;
    if (key) |k| {
        if (std.mem.eql(u8, k, "prefix")) {
            try out.writeStreamingAll(io, prefixName(&buf, cfg.prefix));
        } else if (std.mem.eql(u8, k, "mouse")) {
            try out.writeStreamingAll(io, if (cfg.mouse) "on" else "off");
        } else if (std.mem.eql(u8, k, "copy-on-select")) {
            try out.writeStreamingAll(io, if (cfg.copy_on_select) "on" else "off");
        } else if (std.mem.eql(u8, k, "visual-bell")) {
            try out.writeStreamingAll(io, if (cfg.visual_bell) "on" else "off");
        } else if (std.mem.eql(u8, k, "history-limit")) {
            try out.writeStreamingAll(io, std.fmt.bufPrint(&nbuf, "{d}", .{cfg.history_limit}) catch "2000");
        } else if (std.mem.eql(u8, k, "base-index")) {
            try out.writeStreamingAll(io, std.fmt.bufPrint(&nbuf, "{d}", .{cfg.base_index}) catch "1");
        } else if (std.mem.eql(u8, k, "theme")) {
            try out.writeStreamingAll(io, cfg.theme);
        } else if (std.mem.eql(u8, k, "border-style")) {
            try out.writeStreamingAll(io, switch (cfg.border_style) { 0 => "none", 2 => "double", 3 => "heavy", 4 => "active-only", else => "single" });
        } else if (std.mem.eql(u8, k, "pane-border-status")) {
            try out.writeStreamingAll(io, switch (cfg.pane_border_status) { 0 => "off", 2 => "bottom", else => "top" });
        } else if (std.mem.eql(u8, k, "status-position")) {
            try out.writeStreamingAll(io, if (cfg.status_position == 1) "top" else "bottom");
        } else if (std.mem.eql(u8, k, "status-left")) {
            try out.writeStreamingAll(io, cfg.status_left);
        } else if (std.mem.eql(u8, k, "status-right")) {
            try out.writeStreamingAll(io, cfg.status_right);
        } else if (std.mem.eql(u8, k, "status-interval")) {
            try out.writeStreamingAll(io, std.fmt.bufPrint(&nbuf, "{d}", .{cfg.status_interval}) catch "15");
        } else if (std.mem.eql(u8, k, "state-interval")) {
            try out.writeStreamingAll(io, std.fmt.bufPrint(&nbuf, "{d}", .{cfg.state_interval}) catch "60");
        } else if (std.mem.eql(u8, k, "resize-policy")) {
            try out.writeStreamingAll(io, switch (cfg.resize_policy) { 1 => "largest", 2 => "latest", else => "smallest" });
        } else if (std.mem.eql(u8, k, "hook-pane-exit")) {
            try out.writeStreamingAll(io, cfg.hook_pane_exit);
        } else if (std.mem.eql(u8, k, "hook-bell")) {
            try out.writeStreamingAll(io, cfg.hook_bell);
        } else if (isBindKey(k)) {
            const table: Table = if (std.mem.startsWith(u8, k, "bindn")) .root else if (std.mem.startsWith(u8, k, "bindc")) .copy_mode else .prefix;
            const bt = bindTableConst(cfg, table);
            if (bt[bindKeyByte(k)]) |ba| {
                const name = switch (ba) {
                    .action => |a| @tagName(a),
                    .detach => "detach",
                    .search => "search",
                    .command => "command",
                    .session_menu => "session-menu",
                    .pane_pick => "pane-pick",
                };
                try out.writeStreamingAll(io, name);
            } else {
                try out.writeStreamingAll(io, "(none)");
            }
        } else if (isEnvKey(k)) {
            const name = k[4..];
            var found_env = false;
            for (cfg.env) |e| {
                if (std.mem.eql(u8, e.name, name)) {
                    try out.writeStreamingAll(io, e.value);
                    found_env = true;
                    break;
                }
            }
            if (!found_env) try out.writeStreamingAll(io, "");
        } else {
            try out.writeStreamingAll(io, cfg.shell);
        }
        try out.writeStreamingAll(io, "\n");
    } else {
        try out.writeStreamingAll(io, "prefix=");
        try out.writeStreamingAll(io, prefixName(&buf, cfg.prefix));
        try out.writeStreamingAll(io, "\nshell=");
        try out.writeStreamingAll(io, cfg.shell);
        try out.writeStreamingAll(io, "\nmouse=");
        try out.writeStreamingAll(io, if (cfg.mouse) "on" else "off");
        try out.writeStreamingAll(io, "\ncopy-on-select=");
        try out.writeStreamingAll(io, if (cfg.copy_on_select) "on" else "off");
        try out.writeStreamingAll(io, "\nvisual-bell=");
        try out.writeStreamingAll(io, if (cfg.visual_bell) "on" else "off");
        try out.writeStreamingAll(io, "\nhistory-limit=");
        try out.writeStreamingAll(io, std.fmt.bufPrint(&nbuf, "{d}", .{cfg.history_limit}) catch "2000");
        try out.writeStreamingAll(io, "\nbase-index=");
        try out.writeStreamingAll(io, std.fmt.bufPrint(&nbuf, "{d}", .{cfg.base_index}) catch "0");
        try out.writeStreamingAll(io, "\ntheme=");
        try out.writeStreamingAll(io, cfg.theme);
        try out.writeStreamingAll(io, "\nborder-style=");
        try out.writeStreamingAll(io, switch (cfg.border_style) { 0 => "none", 2 => "double", 3 => "heavy", 4 => "active-only", else => "single" });
        try out.writeStreamingAll(io, "\npane-border-status=");
        try out.writeStreamingAll(io, switch (cfg.pane_border_status) { 0 => "off", 2 => "bottom", else => "top" });
        try out.writeStreamingAll(io, "\nstatus-position=");
        try out.writeStreamingAll(io, if (cfg.status_position == 1) "top" else "bottom");
        try out.writeStreamingAll(io, "\nstatus-left=");
        try out.writeStreamingAll(io, cfg.status_left);
        try out.writeStreamingAll(io, "\nstatus-right=");
        try out.writeStreamingAll(io, cfg.status_right);
        try out.writeStreamingAll(io, "\nstatus-interval=");
        try out.writeStreamingAll(io, std.fmt.bufPrint(&nbuf, "{d}", .{cfg.status_interval}) catch "15");
        try out.writeStreamingAll(io, "\nstate-interval=");
        try out.writeStreamingAll(io, std.fmt.bufPrint(&nbuf, "{d}", .{cfg.state_interval}) catch "60");
        try out.writeStreamingAll(io, "\nresize-policy=");
        try out.writeStreamingAll(io, switch (cfg.resize_policy) { 1 => "largest", 2 => "latest", else => "smallest" });
        try out.writeStreamingAll(io, "\nhook-pane-exit=");
        try out.writeStreamingAll(io, cfg.hook_pane_exit);
        try out.writeStreamingAll(io, "\nhook-bell=");
        try out.writeStreamingAll(io, cfg.hook_bell);
        for (cfg.env) |e| {
            try out.writeStreamingAll(io, "\nenv_");
            try out.writeStreamingAll(io, e.name);
            try out.writeStreamingAll(io, "=");
            try out.writeStreamingAll(io, e.value);
        }
        for (0..cfg.binds.len) |i| {
            const ba = cfg.binds[i] orelse continue;
            const k: u8 = @intCast(i);
            if (k < 0x20 or k == 0x7f) continue;
            try out.writeStreamingAll(io, "\nbind_");
            try out.writeStreamingAll(io, &[_]u8{k});
            try out.writeStreamingAll(io, "=");
            const name = switch (ba) { .action => |a| @tagName(a), .detach => "detach", .search => "search", .command => "command", .session_menu => "session-menu", .pane_pick => "pane-pick" };
            try out.writeStreamingAll(io, name);
        }
        for (0..cfg.root_binds.len) |i| {
            const ba = cfg.root_binds[i] orelse continue;
            const k: u8 = @intCast(i);
            if (k < 0x20 or k == 0x7f) continue;
            try out.writeStreamingAll(io, "\nbindn_");
            try out.writeStreamingAll(io, &[_]u8{k});
            try out.writeStreamingAll(io, "=");
            const name = switch (ba) { .action => |a| @tagName(a), .detach => "detach", .search => "search", .command => "command", .session_menu => "session-menu", .pane_pick => "pane-pick" };
            try out.writeStreamingAll(io, name);
        }
        for (0..cfg.copy_binds.len) |i| {
            const ba = cfg.copy_binds[i] orelse continue;
            const k: u8 = @intCast(i);
            if (k < 0x20 or k == 0x7f) continue;
            try out.writeStreamingAll(io, "\nbindc_");
            try out.writeStreamingAll(io, &[_]u8{k});
            try out.writeStreamingAll(io, "=");
            const name = switch (ba) { .action => |a| @tagName(a), .detach => "detach", .search => "search", .command => "command", .session_menu => "session-menu", .pane_pick => "pane-pick" };
            try out.writeStreamingAll(io, name);
        }
        try out.writeStreamingAll(io, "\n");
    }
    return 0;
}

/// `climux config` CLI. Returns the exit code; never touches the socket.
pub fn runCommand(alloc: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, args: []const []const u8) !u8 {
    return runCommandTo(alloc, io, env, args, std.Io.File.stdout());
}

fn sourceFile(alloc: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, path: []const u8, depth: u8) !u8 {
    if (depth >= 16) {
        warn("source-file recursion too deep at {s}", .{path});
        return 1;
    }
    const content = std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(1 << 20)) catch |e| {
        std.debug.print("climux: config: source-file: {s}: {s}\n", .{ path, @errorName(e) });
        return 1;
    };
    defer alloc.free(content);
    var lines = std.mem.splitScalar(u8, content, '\n');
    var line_no: usize = 0;
    while (lines.next()) |line| {
        line_no += 1;
        if (line.len == 0 or line[0] == '#') continue;
        if (std.mem.startsWith(u8, line, "source-file ") or std.mem.startsWith(u8, line, "source ")) {
            const rest = std.mem.trim(u8, line[if (std.mem.startsWith(u8, line, "source-file ")) "source-file ".len else "source ".len ..], " \t");
            if (rest.len > 0) {
                var nested_buf: [4096]u8 = undefined;
                const nested: []const u8 = if (std.fs.path.isAbsolute(rest))
                    rest
                else blk: {
                    const base = std.fs.path.dirname(path) orelse ".";
                    break :blk std.fmt.bufPrint(&nested_buf, "{s}/{s}", .{ base, rest }) catch rest;
                };
                const code = try sourceFile(alloc, io, env, nested, depth + 1);
                if (code != 0) return code;
            }
            continue;
        }
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = line[0..eq];
        const val = line[eq + 1 ..];
        if (!knownKey(key)) continue;
        if (std.mem.eql(u8, key, "shell") and val.len == 0) continue;
        const rc = if (val.len == 0)
            try editKey(alloc, io, env, key, null)
        else blk: {
            if (!validValue(key, val)) {
                invalidValueAt(path, line_no, key, val);
                return 1;
            }
            break :blk try editKey(alloc, io, env, key, val);
        };
        if (rc != 0) return rc;
    }
    return 0;
}

fn keyLabel(b: u8, buf: []u8) []const u8 {
    if (b == 0x7f) return "BSpace";
    if (b == ' ') return "Space";
    if (b < 0x20) {
        if (b == 0) return "C-Space";
        return std.fmt.bufPrint(buf, "C-{c}", .{@as(u8, 'a') + b - 1}) catch "?";
    }
    if (b < 0x7f) {
        buf[0] = b;
        return buf[0..1];
    }
    return "?";
}

fn actionLabel(act: BindAction, buf: []u8) []const u8 {
    const tag = switch (act) {
        .action => |a| @tagName(a),
        else => @tagName(act),
    };
    var n: usize = 0;
    for (tag) |ch| {
        if (n >= buf.len) break;
        buf[n] = if (ch == '_') '-' else ch;
        n += 1;
    }
    return buf[0..n];
}

/// Print every binding from the evaluated config: `<table> <key> <action>`.
fn listBinds(alloc: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, out: std.Io.File) u8 {
    const cfg = read(alloc, io, env);
    const tables = .{
        .{ "prefix", bindTableConst(&cfg, .prefix) },
        .{ "root", bindTableConst(&cfg, .root) },
        .{ "copy-mode", bindTableConst(&cfg, .copy_mode) },
    };
    inline for (tables) |t| {
        for (t[1], 0..) |maybe, b| {
            const act = maybe orelse continue;
            var kb: [8]u8 = undefined;
            var ab: [40]u8 = undefined;
            var lb: [96]u8 = undefined;
            const line = std.fmt.bufPrint(&lb, "{s} {s} {s}\n", .{ t[0], keyLabel(@intCast(b), &kb), actionLabel(act, &ab) }) catch continue;
            out.writeStreamingAll(io, line) catch return 1;
        }
    }
    return 0;
}

const BindArgs = struct { prefix: []const u8, rest: []const []const u8 };
fn parseBindArgs(args: []const []const u8) BindArgs {
    var prefix: []const u8 = "bind_";
    var rest = args;
    while (rest.len > 0) {
        if (std.mem.eql(u8, rest[0], "-n")) { prefix = "bindn_"; rest = rest[1..]; continue; }
        if (std.mem.eql(u8, rest[0], "-T") and rest.len > 1) {
            prefix = if (std.mem.eql(u8, rest[1], "root")) "bindn_" else if (std.mem.startsWith(u8, rest[1], "copy")) "bindc_" else "bind_";
            rest = rest[2..];
            continue;
        }
        break;
    }
    return .{ .prefix = prefix, .rest = rest };
}

fn runCommandTo(alloc: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, args: []const []const u8, out: std.Io.File) !u8 {
    if (args.len == 0) return usageErr("");
    const verb = args[0];
    if (std.mem.eql(u8, verb, "set")) {
        var rest = args[1..];
        var append = false;
        // tmux-style scope flags: -g/-w/-p/-s are accepted and ignored; -u means unset; -a appends.
        while (rest.len > 1 and rest[0].len > 1 and rest[0][0] == '-') {
            if (std.mem.eql(u8, rest[0], "-u")) {
                if (rest.len != 2) return usageErr("set -u <key>");
                return editKey(alloc, io, env, rest[1], null);
            }
            if (std.mem.eql(u8, rest[0], "-a")) {
                append = true;
                rest = rest[1..];
                continue;
            }
            if (!std.mem.eql(u8, rest[0], "-g") and !std.mem.eql(u8, rest[0], "-w") and !std.mem.eql(u8, rest[0], "-p") and !std.mem.eql(u8, rest[0], "-s")) break;
            rest = rest[1..];
        }
        if (rest.len != 2) return usageErr("set [-g|-w] <key> <value>");
        if (append) { // only the list-ish status strings have a readable current value
            const cfg = read(alloc, io, env);
            const cur = if (std.mem.eql(u8, rest[0], "status-left")) cfg.status_left else if (std.mem.eql(u8, rest[0], "status-right")) cfg.status_right else "";
            if (cur.len > 0) {
                const merged = try std.fmt.allocPrint(alloc, "{s}{s}", .{ cur, rest[1] });
                defer alloc.free(merged);
                return editKey(alloc, io, env, rest[0], merged);
            }
        }
        return editKey(alloc, io, env, rest[0], rest[1]);
    }
    if (std.mem.eql(u8, verb, "unset")) {
        var rest = args[1..];
        while (rest.len > 0 and (std.mem.eql(u8, rest[0], "-g") or std.mem.eql(u8, rest[0], "-w") or std.mem.eql(u8, rest[0], "-p") or std.mem.eql(u8, rest[0], "-s"))) rest = rest[1..];
        if (rest.len != 1) return usageErr("unset [-g|-w] <key>");
        return editKey(alloc, io, env, rest[0], null);
    }
    if (std.mem.eql(u8, verb, "reset")) { // drop the key so the built-in default applies
        if (args.len != 2) return usageErr("reset <key>");
        return editKey(alloc, io, env, args[1], null);
    }
    if (std.mem.eql(u8, verb, "get")) {
        var keys = args[1..];
        const verbose = keys.len > 0 and std.mem.eql(u8, keys[0], "-v");
        if (verbose) keys = keys[1..];
        if (keys.len == 0) return usageErr("get [-v] <key>...");
        // Load once: the config hook is a side-effecting script, not a pure getter.
        const cfg = load(alloc, io, env);
        for (keys) |k| {
            if (verbose) {
                try out.writeStreamingAll(io, k);
                try out.writeStreamingAll(io, "=");
            }
            const rc = try showCfg(io, out, &cfg, k);
            if (rc != 0) return rc;
        }
        return 0;
    }
    if (std.mem.eql(u8, verb, "which")) {
        if (args.len != 2) return usageErr("which <key>");
        try out.writeStreamingAll(io, args[1]);
        try out.writeStreamingAll(io, "=");
        const rc = try show(alloc, io, env, out, args[1]);
        if (rc != 0) return rc;
        if (try configPath(alloc, env)) |path| {
            defer alloc.free(path);
            try out.writeStreamingAll(io, "# from ");
            try out.writeStreamingAll(io, path);
            try out.writeStreamingAll(io, "\n");
        } else try out.writeStreamingAll(io, "# no config path\n");
        return 0;
    }
    if (std.mem.eql(u8, verb, "list")) {
        if (args.len != 1) return usageErr("list");
        return show(alloc, io, env, out, null);
    }
    if (std.mem.eql(u8, verb, "source") or std.mem.eql(u8, verb, "source-file")) {
        if (args.len != 2) return usageErr("source-file <path>");
        return sourceFile(alloc, io, env, args[1], 0);
    }
    if (std.mem.eql(u8, verb, "path")) {
        if (args.len != 1) return usageErr("path");
        const path = try configPath(alloc, env) orelse {
            std.debug.print("climux: config: cannot determine config path (set HOME/XDG_CONFIG_HOME)\n", .{});
            return 1;
        };
        defer alloc.free(path);
        out.writeStreamingAll(io, path) catch return 1;
        out.writeStreamingAll(io, "\n") catch return 1;
        return 0;
    }
    if (std.mem.eql(u8, verb, "edit")) {
        if (args.len != 1) return usageErr("edit");
        const path = try configPath(alloc, env) orelse {
            std.debug.print("climux: config: cannot determine config path (set HOME/XDG_CONFIG_HOME)\n", .{});
            return 1;
        };
        defer alloc.free(path);
        const editor = env.get("EDITOR") orelse env.get("VISUAL") orelse "vi";
        var child = std.process.spawn(io, .{ .argv = &.{ editor, path } }) catch {
            std.debug.print("climux: config: cannot run editor '{s}'\n", .{editor});
            return 1;
        };
        const term = child.wait(io) catch return 1;
        return switch (term) {
            .exited => |code| @intCast(@min(code, 255)),
            else => 1,
        };
    }
    if (std.mem.eql(u8, verb, "bind")) {
        const ba = parseBindArgs(args[1..]);
        const prefix = ba.prefix;
        const rest = ba.rest;
        if (rest.len == 0) return listBinds(alloc, io, env, out); // no action: list current bindings
        if (rest.len != 2) return usageErr("bind [-n|-T TABLE] <key> <action>");
        if (rest[0].len != 1) {
            std.debug.print("climux: config: bind expects a single key\n", .{});
            return 1;
        }
        if (rest[0][0] < 0x20 or rest[0][0] == 0x7f) {
            std.debug.print("climux: config: bind expects a printable key\n", .{});
            return 1;
        }
        var keybuf: [7]u8 = undefined;
        @memcpy(keybuf[0..prefix.len], prefix);
        keybuf[prefix.len] = rest[0][0];
        return editKey(alloc, io, env, keybuf[0 .. prefix.len + 1], rest[1]);
    }
    if (std.mem.eql(u8, verb, "unbind")) {
        const ba = parseBindArgs(args[1..]);
        const prefix = ba.prefix;
        const rest = ba.rest;
        if (rest.len != 1) return usageErr("unbind [-n|-T TABLE] <key>");
        if (rest[0].len != 1) {
            std.debug.print("climux: config: unbind expects a single key\n", .{});
            return 1;
        }
        if (rest[0][0] < 0x20 or rest[0][0] == 0x7f) {
            std.debug.print("climux: config: unbind expects a printable key\n", .{});
            return 1;
        }
        var keybuf: [7]u8 = undefined;
        @memcpy(keybuf[0..prefix.len], prefix);
        keybuf[prefix.len] = rest[0][0];
        return editKey(alloc, io, env, keybuf[0 .. prefix.len + 1], null);
    }

    std.debug.print("climux: config: unknown command '{s}'\n", .{verb});
    return usageErr("");
}

test "mergedContent degrades to empty on OOM instead of aborting" {
    var fa = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    const got = mergedContent(fa.allocator(), std.testing.io, "x", 0);
    defer fa.allocator().free(got); // zero-length free is a no-op
    try std.testing.expectEqual(@as(usize, 0), got.len);
}

test "setenv replace owns the name and frees the old entry" {
    const a = std.testing.allocator;
    var cfg = Config{};
    defer {
        for (cfg.env) |e| {
            a.free(e.name);
            a.free(e.value);
        }
        if (cfg.env.len > 0) a.free(cfg.env);
    }
    const src = try a.dupe(u8, "FOO"); // stands for a merged config line, freed by the caller
    defer a.free(src);
    setEnvEntry(&cfg, a, src, "first");
    setEnvEntry(&cfg, a, "FOO", "second");
    try std.testing.expectEqual(@as(usize, 1), cfg.env.len);
    try std.testing.expectEqualStrings("FOO", cfg.env[0].name);
    try std.testing.expectEqualStrings("second", cfg.env[0].value);
}

test "setenv OOM leaves the previous env intact" {
    const a = std.testing.allocator;
    var fail: usize = 0;
    while (true) : (fail += 1) {
        var fa = std.testing.FailingAllocator.init(a, .{ .fail_index = fail });
        const al = fa.allocator();
        var cfg = Config{};
        setEnvEntry(&cfg, al, "FOO", "first");
        setEnvEntry(&cfg, al, "BAR", "keep");
        setEnvEntry(&cfg, al, "FOO", "second");
        setEnvEntry(&cfg, al, "BAR", null);
        for (cfg.env) |e| {
            al.free(e.name);
            al.free(e.value);
        }
        if (cfg.env.len > 0) al.free(cfg.env);
        try std.testing.expectEqual(fa.allocated_bytes, fa.freed_bytes);
        if (!fa.has_induced_failure) break;
    }
}

test "path precedence: CLIMUX_CONFIG > XDG > HOME, empty treated as unset" {
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();

    try std.testing.expectEqual(@as(?[]u8, null), try configPath(a, &env));

    try env.put("HOME", "/home/u");
    const p1 = try configPath(a, &env);
    defer a.free(p1.?);
    try std.testing.expectEqualStrings("/home/u/.config/climux/config", p1.?);

    try env.put("XDG_CONFIG_HOME", "/xdg");
    const p2 = try configPath(a, &env);
    defer a.free(p2.?);
    try std.testing.expectEqualStrings("/xdg/climux/config", p2.?);

    try env.put("CLIMUX_CONFIG", "/custom/cfg");
    const p3 = try configPath(a, &env);
    defer a.free(p3.?);
    try std.testing.expectEqualStrings("/custom/cfg", p3.?);

    try env.put("CLIMUX_CONFIG", "");
    const p4 = try configPath(a, &env);
    defer a.free(p4.?);
    try std.testing.expectEqualStrings("/xdg/climux/config", p4.?);

    try env.put("XDG_CONFIG_HOME", "");
    const p5 = try configPath(a, &env);
    defer a.free(p5.?);
    try std.testing.expectEqualStrings("/home/u/.config/climux/config", p5.?);

    try env.put("HOME", "");
    try std.testing.expectEqual(@as(?[]u8, null), try configPath(a, &env));
}

test "parseOutput: known keys, last wins, unknown ignored, defaults" {
    const empty = parseOutput("");
    try std.testing.expectEqual(@as(u8, 0x01), empty.prefix);
    try std.testing.expect(empty.mouse);

    const cfg = parseOutput("foo=bar\nprefix=C-a\nprefix=C-b\n");
    try std.testing.expectEqual(@as(u8, 0x02), cfg.prefix);
}

test "history-limit from a file stays in the supported range" {
    try std.testing.expectEqual(@as(u32, 2000), parseOutput("history-limit=4000000000\n").history_limit);
    try std.testing.expectEqual(@as(u32, 2000), parseOutput("history-limit=5\n").history_limit);
    try std.testing.expectEqual(@as(u32, 5000), parseOutput("history-limit=5000\n").history_limit);
}

test "mouse config: parse and validate" {
    try std.testing.expectEqual(@as(?bool, true), parseBool("on"));
    try std.testing.expectEqual(@as(?bool, false), parseBool("off"));
    try std.testing.expectEqual(@as(?bool, true), parseBool("yes"));

    const off = parseOutput("mouse=off\n");
    try std.testing.expect(!off.mouse);
    const on = parseOutput("mouse=off\nmouse=on\n");
    try std.testing.expect(on.mouse);

    try std.testing.expect(knownKey("mouse"));
    try std.testing.expect(validValue("mouse", "on"));
    try std.testing.expect(validValue("mouse", "off"));
    try std.testing.expect(validValue("mouse", "1"));
}

test "splitTokens drops an unterminated quote" {
    var toks: [16][]const u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), splitTokens("\"abc", &toks));
    try std.testing.expectEqual(@as(usize, 2), splitTokens("a \"b c\"", &toks));
    try std.testing.expectEqualStrings("b c", toks[1]);
}

test "status-left/right accept tokens and spaces" {
    try std.testing.expect(validValue("status-left", "#S "));
    try std.testing.expect(validValue("status-right", "#{cwd}"));
    try std.testing.expect(validValue("status-left", ""));
    try std.testing.expect(!validValue("status-left", "a\x1bb"));
}

test "bind: parsed from file" {
    const cfg = parseOutput("bind_x=kill-pane\nbind_d=detach\nbind_ =layout-next\n");
    try std.testing.expect(cfg.binds['x'] != null);
    try std.testing.expectEqual(protocol.Action.kill_pane, cfg.binds['x'].?.action);
    try std.testing.expect(cfg.binds['d'] != null);
    try std.testing.expect(cfg.binds['d'].? == .detach);
    try std.testing.expectEqual(protocol.Action.layout_next, cfg.binds[' '].?.action);
}

test "prefix: C-<letter> case-insensitive, invalid rejected" {
    try std.testing.expectEqual(@as(?u8, 0x01), parsePrefix("C-a"));
    try std.testing.expectEqual(@as(?u8, 0x02), parsePrefix("c-B"));
    try std.testing.expectEqual(@as(?u8, 0x1a), parsePrefix("C-z"));
    try std.testing.expectEqual(@as(?u8, null), parsePrefix("xyz"));
    try std.testing.expectEqual(@as(?u8, null), parsePrefix("C-1"));
    try std.testing.expectEqual(@as(?u8, null), parsePrefix("C-"));
    try std.testing.expectEqual(@as(?u8, null), parsePrefix(""));
    try std.testing.expectEqual(@as(?u8, null), parsePrefix("C-ab"));
    try std.testing.expectEqual(@as(u8, 0x01), parseOutput("prefix=xyz\n").prefix);
}

test "load: runs autostart hook and reads config file" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pbuf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const plen = try tmp.dir.realPath(io, &pbuf);

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();

    const hook_path = try std.fmt.allocPrint(a, "{s}/autostart", .{pbuf[0..plen]});
    const cfg_path = try std.fmt.allocPrint(a, "{s}/config", .{pbuf[0..plen]});
    const marker = try std.fmt.allocPrint(a, "{s}/hook.ran", .{pbuf[0..plen]});
    try tmp.dir.writeFile(io, .{ .sub_path = "autostart", .data = try std.fmt.allocPrint(a, "#!/bin/sh\n: > \"{s}\"\n", .{marker}) });
    try tmp.dir.writeFile(io, .{ .sub_path = "config", .data = "prefix=C-b\nshell=/bin/zsh\n" });
    try env.put("CLIMUX_AUTOSTART", hook_path);
    try env.put("CLIMUX_CONFIG", cfg_path);
    const cfg = load(a, io, &env);
    try std.testing.expectEqual(@as(u8, 0x02), cfg.prefix);
    try std.testing.expectEqualStrings("/bin/zsh", cfg.shell);
    _ = try tmp.dir.statFile(io, "hook.ran", .{});

    try tmp.dir.writeFile(io, .{ .sub_path = "bad", .data = "if\n" });
    try env.put("CLIMUX_AUTOSTART", try std.fmt.allocPrint(a, "{s}/bad", .{pbuf[0..plen]}));
    const bad = load(a, io, &env);
    try std.testing.expectEqual(@as(u8, 0x02), bad.prefix); // config still read

    try env.put("CLIMUX_AUTOSTART", try std.fmt.allocPrint(a, "{s}/nope", .{pbuf[0..plen]}));
    const missing = load(a, io, &env);
    try std.testing.expectEqual(@as(u8, 0x02), missing.prefix); // no hook, config still read

    // Timeout (2 s) kills the hook: config still returned. Adding ~2 s.
    try tmp.dir.writeFile(io, .{ .sub_path = "slow", .data = "#!/bin/sh\nsleep 5\n" });
    try env.put("CLIMUX_AUTOSTART", try std.fmt.allocPrint(a, "{s}/slow", .{pbuf[0..plen]}));
    const slow = load(a, io, &env);
    try std.testing.expectEqual(@as(u8, 0x02), slow.prefix);
}

fn captureRun(alloc: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, tmp: *std.testing.TmpDir, args: []const []const u8) ![]u8 {
    const out = try tmp.dir.createFile(io, "out", .{});
    defer out.close(io);
    const code = try runCommandTo(alloc, io, env, args, out);
    try std.testing.expectEqual(@as(u8, 0), code);
    return tmp.dir.readFileAlloc(io, "out", alloc, .limited(1 << 20));
}

test "editValue: drops every key line, keeps unrelated lines, appends last" {
    const a = std.testing.allocator;
    const out = try editValue(a,
        "#!/bin/sh\nprefix=C-a\n# keep me\nexport prefix=old\n  prefix=indented\n[ -n \"$x\" ] && prefix=C-z\n",
        "prefix", "C-b");
    defer a.free(out);
    try std.testing.expectEqualStrings(
        "#!/bin/sh\n# keep me\nexport prefix=old\n  prefix=indented\n[ -n \"$x\" ] && prefix=C-z\nprefix=C-b\n",
        out,
    );
}

test "editValue: null removes all occurrences, absent key unchanged" {
    const a = std.testing.allocator;
    const removed = try editValue(a, "prefix=C-a\nkeep\nprefix=C-b\n", "prefix", null);
    defer a.free(removed);
    try std.testing.expectEqualStrings("keep\n", removed);

    const same = try editValue(a, "keep\nshell=/bin/sh\n", "prefix", null);
    defer a.free(same);
    try std.testing.expectEqualStrings("keep\nshell=/bin/sh\n", same);
}

test "editValue: empty content and missing trailing newline" {
    const a = std.testing.allocator;
    const set = try editValue(a, "", "shell", "/bin/sh");
    defer a.free(set);
    try std.testing.expectEqualStrings("shell=/bin/sh\n", set);

    const normalized = try editValue(a, "prefix=C-a", "prefix", "C-b");
    defer a.free(normalized);
    try std.testing.expectEqualStrings("prefix=C-b\n", normalized);

    const none = try editValue(a, "", "prefix", null);
    defer a.free(none);
    try std.testing.expectEqualStrings("", none);
}

test "editValue output is written; read() reads settings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pbuf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const plen = try tmp.dir.realPath(io, &pbuf);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();

    const cases = [_]struct { key: []const u8, value: []const u8 }{
        .{ .key = "prefix", .value = "C-b" },
        .{ .key = "shell", .value = "/bin/sh" },
    };
    var content: []const u8 = "";
    for (cases) |c| content = try editValue(a, content, c.key, c.value);
    try tmp.dir.writeFile(io, .{ .sub_path = "settings", .data = content });
    try env.put("CLIMUX_CONFIG", try std.fmt.allocPrint(a, "{s}/settings", .{pbuf[0..plen]}));

    const cfg = read(a, io, &env);
    try std.testing.expectEqual(@as(u8, 0x02), cfg.prefix);
    try std.testing.expectEqualStrings("/bin/sh", cfg.shell);
}

test "read: reads shell and prefix from settings file" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pbuf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const plen = try tmp.dir.realPath(io, &pbuf);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("CLIMUX_CONFIG", try std.fmt.allocPrint(a, "{s}/settings", .{pbuf[0..plen]}));

    try tmp.dir.writeFile(io, .{ .sub_path = "settings", .data = "shell=/bin/sh\nprefix=C-b\n" });
    const cfg = read(a, io, &env);
    try std.testing.expectEqualStrings("/bin/sh", cfg.shell);
    try std.testing.expectEqual(@as(u8, 0x02), cfg.prefix);
}

test "runCommand: set/unset edit settings; get/list reflect values" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pbuf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const plen = try tmp.dir.realPath(io, &pbuf);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("CLIMUX_CONFIG", try std.fmt.allocPrint(a, "{s}/settings", .{pbuf[0..plen]}));

    // Missing file: set creates plain settings file.
    try std.testing.expectEqual(@as(u8, 0), try runCommand(a, io, &env, &.{ "set", "prefix", "C-b" }));
    const first = try tmp.dir.readFileAlloc(io, "settings", a, .limited(1 << 20));
    try std.testing.expectEqualStrings("prefix=C-b\n", first);

    // Set twice: exactly one line remains.
    try std.testing.expectEqual(@as(u8, 0), try runCommand(a, io, &env, &.{ "set", "prefix", "C-c" }));
    const twice = try tmp.dir.readFileAlloc(io, "settings", a, .limited(1 << 20));
    try std.testing.expectEqualStrings("prefix=C-c\n", twice);

    // tmux-style flags: -g/-w accepted and ignored, -u unsets.
    try std.testing.expectEqual(@as(u8, 0), try runCommand(a, io, &env, &.{ "set", "-g", "prefix", "C-d" }));
    const with_g = try tmp.dir.readFileAlloc(io, "settings", a, .limited(1 << 20));
    try std.testing.expectEqualStrings("prefix=C-d\n", with_g);
    try std.testing.expectEqual(@as(u8, 0), try runCommand(a, io, &env, &.{ "set", "-u", "prefix" }));
    const with_u = try tmp.dir.readFileAlloc(io, "settings", a, .limited(1 << 20));
    try std.testing.expectEqualStrings("", with_u);
    try std.testing.expectEqual(@as(u8, 0), try runCommand(a, io, &env, &.{ "set", "prefix", "C-c" }));

    const got = try captureRun(a, io, &env, &tmp, &.{ "get", "prefix" });
    try std.testing.expectEqualStrings("C-c\n", got);
    const listed = try captureRun(a, io, &env, &tmp, &.{ "list" });
    try std.testing.expect(std.mem.startsWith(u8, listed, "prefix=C-c\nshell=/bin/bash\n"));

    // reset drops the key: the evaluated value goes back to the default.
    try std.testing.expectEqual(@as(u8, 0), try runCommand(a, io, &env, &.{ "reset", "prefix" }));
    const got_default = try captureRun(a, io, &env, &tmp, &.{ "get", "prefix" });
    try std.testing.expectEqualStrings("C-a\n", got_default);

    // Unset removes the line; unset on a missing file is a no-op success.
    try std.testing.expectEqual(@as(u8, 0), try runCommand(a, io, &env, &.{ "unset", "prefix" }));
    const unset = try tmp.dir.readFileAlloc(io, "settings", a, .limited(1 << 20));
    try std.testing.expectEqualStrings("", unset);

    // bind -n writes the root (no-prefix) table.
    try std.testing.expectEqual(@as(u8, 1), try runCommand(a, io, &env, &.{ "bind", "\n", "kill-pane" })); // control-byte key
    try std.testing.expectEqual(@as(u8, 0), try runCommand(a, io, &env, &.{ "bind", "-n", "x", "kill-pane" }));
    const bound = try tmp.dir.readFileAlloc(io, "settings", a, .limited(1 << 20));
    try std.testing.expectEqualStrings("bindn_x=kill-pane\n", bound);
    const listed_binds = try captureRun(a, io, &env, &tmp, &.{"bind"});
    try std.testing.expect(std.mem.indexOf(u8, listed_binds, "root x kill-pane\n") != null);
    try std.testing.expectEqual(@as(u8, 0), try runCommand(a, io, &env, &.{ "unbind", "-n", "x" }));
    const rebound = try tmp.dir.readFileAlloc(io, "settings", a, .limited(1 << 20));
    try std.testing.expectEqualStrings("", rebound);

    // A binding on '=' survives list -> parse (the separator is ambiguous otherwise).
    try std.testing.expectEqual(@as(u8, 0), try runCommand(a, io, &env, &.{ "bind", "=", "kill-pane" }));
    const listed_eq = try captureRun(a, io, &env, &tmp, &.{"list"});
    try std.testing.expect(std.mem.indexOf(u8, listed_eq, "bind_==kill_pane\n") != null);
    const parsed_eq = parseOutputAlloc(a, listed_eq);
    try std.testing.expect(parsed_eq.binds['='] != null);

    // -a appends to the list-ish status strings.
    try std.testing.expectEqual(@as(u8, 0), try runCommand(a, io, &env, &.{ "set", "status-left", "A" }));
    try std.testing.expectEqual(@as(u8, 0), try runCommand(a, io, &env, &.{ "set", "-a", "status-left", "B" }));
    const sl = try captureRun(a, io, &env, &tmp, &.{ "get", "status-left" });
    try std.testing.expectEqualStrings("AB\n", sl);
    try std.testing.expectEqual(@as(u8, 0), try runCommand(a, io, &env, &.{ "bind", "-T", "copy-mode", "v", "copy_up" }));
    const listed_bt = try captureRun(a, io, &env, &tmp, &.{"list"});
    try std.testing.expect(std.mem.indexOf(u8, listed_bt, "bindc_v=copy_up\n") != null);

    try env.put("CLIMUX_CONFIG", try std.fmt.allocPrint(a, "{s}/absent", .{pbuf[0..plen]}));
    try std.testing.expectEqual(@as(u8, 0), try runCommand(a, io, &env, &.{ "unset", "shell" }));
    try std.testing.expectError(error.FileNotFound, tmp.dir.readFileAlloc(io, "absent", a, .limited(1 << 20)));
}

test "runCommand: get/list read settings values" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pbuf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const plen = try tmp.dir.realPath(io, &pbuf);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("CLIMUX_CONFIG", try std.fmt.allocPrint(a, "{s}/settings", .{pbuf[0..plen]}));
    try tmp.dir.writeFile(io, .{ .sub_path = "settings", .data = "prefix=C-z\n" });

    const prefix = try captureRun(a, io, &env, &tmp, &.{ "get", "prefix" });
    try std.testing.expectEqualStrings("C-z\n", prefix);
    const multi = try captureRun(a, io, &env, &tmp, &.{ "get", "prefix", "shell" });
    try std.testing.expectEqualStrings("C-z\n/bin/bash\n", multi);
    const verbose = try captureRun(a, io, &env, &tmp, &.{ "get", "-v", "prefix" });
    try std.testing.expectEqualStrings("prefix=C-z\n", verbose);
    const listed = try captureRun(a, io, &env, &tmp, &.{ "list" });
    try std.testing.expect(std.mem.startsWith(u8, listed, "prefix=C-z\nshell=/bin/bash\n"));
    const which = try captureRun(a, io, &env, &tmp, &.{ "which", "prefix" });
    try std.testing.expect(std.mem.startsWith(u8, which, "prefix=C-z\n# from "));
}

test "runCommand: get runs the autostart hook once, not once per key" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pbuf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const plen = try tmp.dir.realPath(io, &pbuf);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("CLIMUX_CONFIG", try std.fmt.allocPrint(a, "{s}/settings", .{pbuf[0..plen]}));
    try env.put("CLIMUX_AUTOSTART", try std.fmt.allocPrint(a, "{s}/autostart", .{pbuf[0..plen]}));
    const counter = try std.fmt.allocPrint(a, "{s}/hook.count", .{pbuf[0..plen]});
    try tmp.dir.writeFile(io, .{ .sub_path = "autostart", .data = try std.fmt.allocPrint(a, "#!/bin/sh\necho x >> \"{s}\"\n", .{counter}) });

    const got = try captureRun(a, io, &env, &tmp, &.{ "get", "prefix", "shell", "mouse" });
    try std.testing.expect(got.len > 0);
    const count = try tmp.dir.readFileAlloc(io, "hook.count", a, .limited(64));
    try std.testing.expectEqualStrings("x\n", count);
}

test "runCommand: invalid values, unknown keys and argument errors leave the file unchanged" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pbuf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const plen = try tmp.dir.realPath(io, &pbuf);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("CLIMUX_CONFIG", try std.fmt.allocPrint(a, "{s}/settings", .{pbuf[0..plen]}));

    const before = "prefix=C-b\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "settings", .data = before });

    const bad_args = [_][]const []const u8{
        &.{ "set", "prefix", "xyz" },
        &.{ "set", "shell", "bash" },
        &.{ "set", "foo", "x" },
        &.{ "get", "foo" },
        &.{ "unset", "foo" },
        &.{ "set", "prefix" },
        &.{ "set", "prefix", "C-a", "extra" },
        &.{ "bogus" },
    };
    for (bad_args) |args| {
        try std.testing.expectEqual(@as(u8, 1), try runCommand(a, io, &env, args));
        const now = try tmp.dir.readFileAlloc(io, "settings", a, .limited(1 << 20));
        try std.testing.expectEqualStrings(before, now);
    }

    // Read-only dir: the atomic write fails and the old content survives (root bypasses the mode).
    if (std.c.geteuid() != 0) {
        try tmp.dir.createDir(io, "ro", .fromMode(0o700));
        try tmp.dir.writeFile(io, .{ .sub_path = "ro/settings", .data = before });
        var ro = try tmp.dir.openDir(io, "ro", .{});
        defer ro.close(io);
        try ro.setPermissions(io, .fromMode(0o500));
        defer ro.setPermissions(io, .fromMode(0o700)) catch {};
        try env.put("CLIMUX_CONFIG", try std.fmt.allocPrint(a, "{s}/ro/settings", .{pbuf[0..plen]}));
        try std.testing.expectEqual(@as(u8, 1), try runCommand(a, io, &env, &.{ "set", "prefix", "C-c" }));
        const after = try tmp.dir.readFileAlloc(io, "ro/settings", a, .limited(1 << 20));
        try std.testing.expectEqualStrings(before, after);
    }
}

test "runCommand: invalid value prints the documented message" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pbuf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const plen = try tmp.dir.realPath(io, &pbuf);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("CLIMUX_CONFIG", try std.fmt.allocPrint(a, "{s}/settings", .{pbuf[0..plen]}));
    const before = "prefix=C-b\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "settings", .data = before });

    // std.debug.print writes fd 2: point fd 2 at a temp file to capture the message.
    const err_file = try tmp.dir.createFile(io, "stderr", .{});
    defer err_file.close(io);
    const saved = std.c.dup(std.Io.File.stderr().handle);
    try std.testing.expect(saved >= 0);
    const saved_file = std.Io.File{ .handle = saved, .flags = .{ .nonblocking = false } };
    defer saved_file.close(io);
    try std.testing.expect(std.c.dup2(err_file.handle, std.posix.STDERR_FILENO) >= 0);
    defer _ = std.c.dup2(saved, std.posix.STDERR_FILENO);

    const code = try runCommand(a, io, &env, &.{ "set", "prefix", "xyz" });
    _ = std.c.dup2(saved, std.posix.STDERR_FILENO);

    try std.testing.expectEqual(@as(u8, 1), code);
    const msg = try tmp.dir.readFileAlloc(io, "stderr", a, .limited(1 << 20));
    try std.testing.expectEqualStrings("climux: config: invalid 'prefix' value 'xyz' (expected C-<letter>)\n", msg);
    try std.testing.expectEqualStrings(before, try tmp.dir.readFileAlloc(io, "settings", a, .limited(1 << 20)));
}

test "source-file: invalid value reports file and line context" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pbuf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const plen = try tmp.dir.realPath(io, &pbuf);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("CLIMUX_CONFIG", try std.fmt.allocPrint(a, "{s}/settings", .{pbuf[0..plen]}));
    try tmp.dir.writeFile(io, .{ .sub_path = "settings", .data = "prefix=C-b\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "bad.conf", .data = "# comment\n\nprefix=xyz\n" });

    const err_file = try tmp.dir.createFile(io, "stderr2", .{});
    defer err_file.close(io);
    const saved = std.c.dup(std.Io.File.stderr().handle);
    try std.testing.expect(saved >= 0);
    const saved_file = std.Io.File{ .handle = saved, .flags = .{ .nonblocking = false } };
    defer saved_file.close(io);
    try std.testing.expect(std.c.dup2(err_file.handle, std.posix.STDERR_FILENO) >= 0);
    defer _ = std.c.dup2(saved, std.posix.STDERR_FILENO);

    const code = try runCommand(a, io, &env, &.{ "source-file", try std.fmt.allocPrint(a, "{s}/bad.conf", .{pbuf[0..plen]}) });
    _ = std.c.dup2(saved, std.posix.STDERR_FILENO);

    try std.testing.expectEqual(@as(u8, 1), code);
    const msg = try tmp.dir.readFileAlloc(io, "stderr2", a, .limited(1 << 20));
    const expected = try std.fmt.allocPrint(a, "climux: config: {s}/bad.conf:3: invalid 'prefix' value 'xyz' (expected C-<letter>)\n", .{pbuf[0..plen]});
    try std.testing.expectEqualStrings(expected, msg);
}

test "runCommand: no path in env: set fails, get/list print defaults" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();

    try std.testing.expectEqual(@as(u8, 1), try runCommand(a, io, &env, &.{ "set", "prefix", "C-b" }));

    const got = try captureRun(a, io, &env, &tmp, &.{ "get", "prefix" });
    try std.testing.expectEqualStrings("C-a\n", got);
    const shell = try captureRun(a, io, &env, &tmp, &.{ "get", "shell" });
    try std.testing.expectEqualStrings("/bin/bash\n", shell);
    const listed = try captureRun(a, io, &env, &tmp, &.{ "list" });
    try std.testing.expectEqualStrings("prefix=C-a\nshell=/bin/bash\nmouse=on\ncopy-on-select=off\nvisual-bell=off\nhistory-limit=2000\nbase-index=1\ntheme=dark\nborder-style=single\npane-border-status=top\nstatus-position=bottom\nstatus-left=\nstatus-right=\nstatus-interval=15\nstate-interval=60\nresize-policy=smallest\nhook-pane-exit=\nhook-bell=\n", listed);
}

test "bind-key command lines and key tables" {
    const cfg = parseOutput("bind-key x kill-pane\nbind-key -n y new-window\nbind-key -T copy-mode v copy_toggle\nunbind-key x\nset -g prefix C-b\n");
    try std.testing.expect(cfg.binds['x'] == null); // unbound
    try std.testing.expect(cfg.root_binds['y'] != null);
    try std.testing.expectEqual(protocol.Action.new_window, cfg.root_binds['y'].?.action);
    try std.testing.expect(cfg.copy_binds['v'] != null);
    try std.testing.expectEqual(protocol.Action.copy_toggle, cfg.copy_binds['v'].?.action);
    try std.testing.expectEqual(@as(u8, 0x02), cfg.prefix);
}

test "set-environment parseOutputAlloc" {
    const a = std.testing.allocator;
    const cfg = parseOutputAlloc(a, "set-environment -g FOO bar\nsetenv BAZ qux\n");
    defer {
        for (cfg.env) |e| {
            a.free(@constCast(e.name));
            a.free(@constCast(e.value));
        }
        a.free(cfg.env);
    }
    try std.testing.expectEqual(@as(usize, 2), cfg.env.len);
    try std.testing.expectEqualStrings("FOO", cfg.env[0].name);
    try std.testing.expectEqualStrings("bar", cfg.env[0].value);
}

test "parseBool synonyms" {
    try std.testing.expectEqual(true, parseBool("on").?);
    try std.testing.expectEqual(true, parseBool("true").?);
    try std.testing.expectEqual(true, parseBool("1").?);
    try std.testing.expectEqual(true, parseBool("yes").?);
    try std.testing.expectEqual(false, parseBool("off").?);
    try std.testing.expectEqual(false, parseBool("false").?);
    try std.testing.expectEqual(false, parseBool("0").?);
    try std.testing.expectEqual(false, parseBool("no").?);
    try std.testing.expect(parseBool("maybe") == null);
}

test "parse border styles and pane-border-status" {
    try std.testing.expectEqual(@as(?u8, 0), parseBorderStyle("none"));
    try std.testing.expectEqual(@as(?u8, 1), parseBorderStyle("single"));
    try std.testing.expectEqual(@as(?u8, 2), parseBorderStyle("double"));
    try std.testing.expectEqual(@as(?u8, 3), parseBorderStyle("heavy"));
    try std.testing.expectEqual(@as(?u8, 4), parseBorderStyle("active-only"));
    try std.testing.expect(parseBorderStyle("bogus") == null);

    try std.testing.expectEqual(@as(?u8, 0), parsePaneBorderStatus("off"));
    try std.testing.expectEqual(@as(?u8, 1), parsePaneBorderStatus("top"));
    try std.testing.expectEqual(@as(?u8, 2), parsePaneBorderStatus("bottom"));
    try std.testing.expect(parsePaneBorderStatus("side") == null);
}

test "source-file self-reference stops at depth limit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pbuf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const plen = try tmp.dir.realPath(io, &pbuf);
    const path = try std.fmt.allocPrint(a, "{s}/self", .{pbuf[0..plen]});
    try tmp.dir.writeFile(io, .{ .sub_path = "self", .data = try std.fmt.allocPrint(a, "source-file {s}\n", .{path}) });

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    const code = try sourceFile(a, io, &env, path, 0);
    try std.testing.expectEqual(@as(u8, 1), code);
}

test "config: bind Backspace/BSpace map to DEL" {
    const a = parseOutput("bind-key -T copy-mode Backspace copy_exit\n");
    try std.testing.expectEqual(protocol.Action.copy_exit, a.copy_binds[0x7f].?.action);
    const b = parseOutput("bind-key -T copy-mode BSpace copy_left\n");
    try std.testing.expectEqual(protocol.Action.copy_left, b.copy_binds[0x7f].?.action);
    const c = parseOutput("bind-key -T copy-mode BS copy_up\n");
    try std.testing.expectEqual(protocol.Action.copy_up, c.copy_binds[0x7f].?.action);
}

test "fuzz: config parser survives arbitrary lines" {
    const a = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0xc0f1);
    const rnd = prng.random();
    const words = [_][]const u8{
        "bind ",     "unbind ",      "bind-key ",          "unbind-key ", "bindn ",
        "bindc ",    "bindp ",       "set ",               "set-option ", "setw ",
        "set-window-option ",        "setenv ",            "set-environment ",
        "source ",   "source-file ", "prefix",             "shell",       "mouse",
        "copy-on-select ",           "base-index",         "history-limit",
        "theme",     "border-style", "pane-border-status", "status-position",
        "status-left",               "status-right",       "status-interval",
        "env_",      "HOME",         "TERM",
    };
    const alphabet = "= #\t\"'\\-0123456789abcxyzABCXYZ_/@[]():;.,{}~";
    var buf: [1024]u8 = undefined;
    var it: usize = 0;
    while (it < 300) : (it += 1) {
        var n: usize = 0;
        const lines = rnd.intRangeAtMost(usize, 1, 8);
        for (0..lines) |_| {
            if (rnd.boolean()) {
                const w = words[rnd.intRangeLessThan(usize, 0, words.len)];
                @memcpy(buf[n..][0..w.len], w);
                n += w.len;
                if (rnd.boolean()) {
                    buf[n] = '=';
                    n += 1;
                }
            }
            const extra = rnd.intRangeAtMost(usize, 0, 40);
            for (0..extra) |_| {
                buf[n] = alphabet[rnd.intRangeLessThan(usize, 0, alphabet.len)];
                n += 1;
            }
            buf[n] = '\n';
            n += 1;
        }
        const cfg = parseOutputAlloc(a, buf[0..n]);
        for (cfg.env) |e| {
            a.free(@constCast(e.name));
            a.free(@constCast(e.value));
        }
        if (cfg.env.len > 0) a.free(cfg.env);
    }
}

test "fuzz: config line parser never panics on arbitrary bytes" {
    var prng = std.Random.DefaultPrng.init(0xc0f1);
    const rnd = prng.random();
    const alphabet = "= \t\n\r#\"'\\-_abcxyz019:;/[]{}()$`\x00\x1b\x80\xff" ++
        "prefix=C-a\nbind_x=kill-pane\nsetenv FOO bar\nstatus-left=#S ";
    var it: usize = 0;
    while (it < 500) : (it += 1) {
        var buf: [256]u8 = undefined;
        const n = rnd.intRangeAtMost(usize, 0, buf.len);
        for (buf[0..n]) |*b| b.* = alphabet[rnd.intRangeLessThan(usize, 0, alphabet.len)];
        _ = parseOutput(buf[0..n]); // alloc-free path
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        _ = parseOutputAlloc(arena.allocator(), buf[0..n]);
    }
    // pathological shapes: long line, no newline, only separators
    const long = "prefix=" ++ ("x" ** 100_000);
    _ = parseOutput(long);
    _ = parseOutput("=====\n\r\n\r");
    _ = parseOutput("\x00\x00=\x00");
}

test "runCommand: set/unset on a messy settings file keeps it parseable" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pbuf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const plen = try tmp.dir.realPath(io, &pbuf);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("CLIMUX_CONFIG", try std.fmt.allocPrint(a, "{s}/settings", .{pbuf[0..plen]}));

    // duplicate keys, a commented-out key, CRLF line endings, no trailing newline
    try tmp.dir.writeFile(io, .{ .sub_path = "settings", .data = "prefix=C-a\r\n# prefix=C-x\nprefix=C-b\nshell=/bin/sh" });

    try std.testing.expectEqual(@as(u8, 0), try runCommand(a, io, &env, &.{ "set", "prefix", "C-c" }));
    const after_set = try tmp.dir.readFileAlloc(io, "settings", a, .limited(1 << 20));
    const cfg = parseOutput(after_set);
    try std.testing.expectEqual(@as(u8, 0x03), cfg.prefix); // last wins = the appended C-c
    try std.testing.expect(std.mem.indexOf(u8, after_set, "prefix=C-a") == null);
    try std.testing.expect(std.mem.indexOf(u8, after_set, "prefix=C-b") == null);
    try std.testing.expect(std.mem.indexOf(u8, after_set, "# prefix=C-x") != null); // comment untouched
    try std.testing.expect(std.mem.indexOf(u8, after_set, "shell=/bin/sh") != null);

    try std.testing.expectEqual(@as(u8, 0), try runCommand(a, io, &env, &.{ "unset", "shell" }));
    const after_unset = try tmp.dir.readFileAlloc(io, "settings", a, .limited(1 << 20));
    try std.testing.expectEqualStrings("/bin/bash", parseOutput(after_unset).shell); // default restored
    try std.testing.expectEqual(@as(u8, 0x03), parseOutput(after_unset).prefix);
}


test "config: resize-policy and hooks parse" {
    try std.testing.expect(knownKey("resize-policy"));
    try std.testing.expect(knownKey("hook-pane-exit"));
    try std.testing.expect(knownKey("hook-bell"));
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pbuf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const plen = try tmp.dir.realPath(io, &pbuf);
    try tmp.dir.writeFile(io, .{ .sub_path = "config", .data = "resize-policy=latest\nhook-pane-exit=echo bye\nhook-bell=echo bell\n" });
    const cfg_path = try std.fmt.allocPrint(a, "{s}/config", .{pbuf[0..plen]});
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("XDG_CONFIG_HOME", "/nope");
    try env.put("CLIMUX_CONFIG", cfg_path);
    const got = load(a, io, &env);
    try std.testing.expectEqual(@as(u8, 2), got.resize_policy);
    try std.testing.expectEqualStrings("echo bye", got.hook_pane_exit);
    try std.testing.expectEqualStrings("echo bell", got.hook_bell);
}


test "parse follow-focus config" {
    var cfg = Config{};
    applyKv(&cfg, "follow-focus", "off");
    try std.testing.expect(!cfg.follow_focus);
    applyKv(&cfg, "follow-focus", "on");
    try std.testing.expect(cfg.follow_focus);
}

test "parse accessible config" {
    var cfg = Config{};
    applyKv(&cfg, "accessible", "on");
    try std.testing.expect(cfg.accessible);
    applyKv(&cfg, "accessible", "off");
    try std.testing.expect(!cfg.accessible);
}

test "parse reconnect-on-drop config" {
    var cfg = Config{};
    applyKv(&cfg, "reconnect-on-drop", "on");
    try std.testing.expect(cfg.reconnect_on_drop);
    applyKv(&cfg, "reconnect-on-drop", "off");
    try std.testing.expect(!cfg.reconnect_on_drop);
}
