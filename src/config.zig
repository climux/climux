//! Optional user config hook: a POSIX sh script executed once by the client/argv
//! process for side effects. No key/value parsing. Server never runs it.
const std = @import("std");

pub const Config = struct {
    prefix: u8 = 0x01,
    shell: []const u8 = "/bin/bash",
    mouse: bool = true,
    copy_on_select: bool = false,
    base_index: u16 = 1,
    ambiguous_wide: bool = false,
    theme: []const u8 = "dark",
};

const prefix_key = "prefix=";

/// Path precedence: CLIMUX_CONFIG -> $XDG_CONFIG_HOME/climux/config ->
/// $HOME/.config/climux/config; empty values count as unset. Pure given `env`.
pub fn path(alloc: std.mem.Allocator, env: *const std.process.Environ.Map) !?[]u8 {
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

/// `C-<letter>` (case-insensitive) -> control byte, e.g. `C-a` -> 0x01.
pub fn parsePrefix(v: []const u8) ?u8 {
    if (v.len != 3 or (v[0] != 'C' and v[0] != 'c') or v[1] != '-') return null;
    const ch = std.ascii.toLower(v[2]);
    if (ch < 'a' or ch > 'z') return null;
    return ch - 'a' + 1;
}

/// Session names: 1-64 printable non-space bytes (same rule as main.zig).
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    for (name) |b| if (b < 0x21 or b == 0x7f) return false;
    return true;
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
    ambiguous_width: ?[]const u8 = null,
    theme: ?[]const u8 = null,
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
        } else if (std.mem.startsWith(u8, line, "ambiguous-width=")) {
            const v = line["ambiguous-width=".len..];
            if (v.len > 0) raw.ambiguous_width = v;
        } else if (std.mem.startsWith(u8, line, "theme=")) {
            const v = line["theme=".len..];
            if (v.len > 0) raw.theme = v;
        }
    }
    return raw;
}

fn parseBool(v: []const u8) ?bool {
    if (std.mem.eql(u8, v, "on")) return true;
    if (std.mem.eql(u8, v, "off")) return false;
    return null;
}

/// Reads known key=value lines; last occurrence wins, unknown ignored. Invalid values keep default.
pub fn parseOutput(out: []const u8) Config {
    const raw = parseRaw(out);
    var cfg = Config{};
    if (raw.prefix) |v| {
        if (parsePrefix(v)) |b| cfg.prefix = b;
    }
    if (raw.shell) |v| {
        if (validShell(v)) cfg.shell = v;
    }
    if (raw.mouse) |v| {
        if (parseBool(v)) |b| cfg.mouse = b;
    }
    if (raw.copy_on_select) |v| {
        if (parseBool(v)) |b| cfg.copy_on_select = b;
    }
    if (raw.base_index) |v| {
        cfg.base_index = std.fmt.parseInt(u16, v, 10) catch cfg.base_index;
    }
    if (raw.ambiguous_width) |v| {
        if (std.mem.eql(u8, v, "wide")) cfg.ambiguous_wide = true else if (std.mem.eql(u8, v, "narrow")) cfg.ambiguous_wide = false;
    }
    if (raw.theme) |v| {
        if (std.mem.eql(u8, v, "light") or std.mem.eql(u8, v, "dark")) cfg.theme = v;
    }
    return cfg;
}

fn warn(comptime fmt: []const u8, args: anytype) void {
    std.debug.print("climux: config: " ++ fmt ++ "\n", args);
}

/// Run the config file as a side-effect hook once, and read `mouse=` from it.
/// Hook failure warns and keeps defaults; config is never fatal.
pub fn load(alloc: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map) Config {
    const found = path(alloc, env) catch return .{};
    const cfg_path = found orelse return .{};
    defer alloc.free(cfg_path);
    std.Io.Dir.cwd().access(io, cfg_path, .{}) catch |e| switch (e) {
        error.FileNotFound => return .{}, // absent config is normal: silent
        else => {},
    };
    var cfg: Config = .{};
    if (std.Io.Dir.cwd().readFileAlloc(io, cfg_path, alloc, .limited(1 << 20))) |content| {
        defer alloc.free(content);
        const raw = parseRaw(content);
        if (raw.mouse) |v| {
            if (parseBool(v)) |b| cfg.mouse = b;
        }
        if (raw.copy_on_select) |v| {
            if (parseBool(v)) |b| cfg.copy_on_select = b;
        }
        if (raw.base_index) |v| {
            cfg.base_index = std.fmt.parseInt(u16, v, 10) catch cfg.base_index;
        }
        if (raw.ambiguous_width) |v| {
            if (std.mem.eql(u8, v, "wide")) cfg.ambiguous_wide = true else if (std.mem.eql(u8, v, "narrow")) cfg.ambiguous_wide = false;
        }
        if (raw.theme) |v| {
            if (std.mem.eql(u8, v, "light") or std.mem.eql(u8, v, "dark")) cfg.theme = v;
        }
    } else |_| {}
    var child_env = env.clone(alloc) catch return cfg;
    defer child_env.deinit();
    child_env.put("CLIMUX_HOOK", "1") catch return cfg;
    const argv = [_][]const u8{ "/bin/sh", cfg_path };
    const res = std.process.run(alloc, io, .{
        .argv = &argv,
        .environ_map = &child_env,
        .stdout_limit = .limited(64 * 1024),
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

fn knownKey(key: []const u8) bool {
    return std.mem.eql(u8, key, "prefix") or
        std.mem.eql(u8, key, "shell") or
        std.mem.eql(u8, key, "mouse") or
        std.mem.eql(u8, key, "copy-on-select") or
        std.mem.eql(u8, key, "base-index") or
        std.mem.eql(u8, key, "ambiguous-width") or
        std.mem.eql(u8, key, "theme");
}

fn validValue(key: []const u8, v: []const u8) bool {
    if (std.mem.eql(u8, key, "prefix")) return parsePrefix(v) != null;
    if (std.mem.eql(u8, key, "mouse") or std.mem.eql(u8, key, "copy-on-select")) return parseBool(v) != null;
    if (std.mem.eql(u8, key, "base-index")) {
        const n = std.fmt.parseInt(u16, v, 10) catch return false;
        return n <= 99;
    }
    if (std.mem.eql(u8, key, "ambiguous-width")) return std.mem.eql(u8, v, "wide") or std.mem.eql(u8, v, "narrow");
    if (std.mem.eql(u8, key, "theme")) return std.mem.eql(u8, v, "dark") or std.mem.eql(u8, v, "light");
    return validShell(v) and shellSafe(v);
}

fn unknownKey(key: []const u8) u8 {
    std.debug.print("climux: config: unknown key '{s}' (known: prefix, shell, mouse, copy-on-select, base-index, ambiguous-width, theme)\n", .{key});
    return 1;
}

fn invalidValue(key: []const u8, v: []const u8) void {
    if (std.mem.eql(u8, key, "prefix")) {
        std.debug.print("climux: config: invalid 'prefix' value '{s}' (expected C-<letter>)\n", .{v});
    } else if (std.mem.eql(u8, key, "mouse") or std.mem.eql(u8, key, "copy-on-select")) {
        std.debug.print("climux: config: invalid '{s}' value '{s}' (expected on|off)\n", .{ key, v });
    } else if (std.mem.eql(u8, key, "base-index")) {
        std.debug.print("climux: config: invalid 'base-index' value '{s}' (expected 0-99)\n", .{v});
    } else if (std.mem.eql(u8, key, "ambiguous-width")) {
        std.debug.print("climux: config: invalid 'ambiguous-width' value '{s}' (expected wide|narrow)\n", .{v});
    } else if (std.mem.eql(u8, key, "theme")) {
        std.debug.print("climux: config: invalid 'theme' value '{s}' (expected dark|light)\n", .{v});
    } else {
        std.debug.print("climux: config: invalid 'shell' value '{s}' (absolute path, no whitespace or shell metacharacters)\n", .{v});
    }
}

const config_usage = "usage: climux config set <key> <value> | unset <key> | get <key> | list\n";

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
    const found = try path(alloc, env);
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

    const edited = try editValue(alloc, if (old) |o| o else "", key, value);
    defer alloc.free(edited);
    const content = if (old == null)
        try std.fmt.allocPrint(alloc, "#!/bin/sh\n{s}", .{edited})
    else
        edited;
    defer {
        if (old == null) alloc.free(content);
    }
    if (old) |o| if (std.mem.eql(u8, o, content)) return 0;

    writeFileAtomic(io, cfg_path, content) catch |e| {
        std.debug.print("climux: config: {s}: {s}\n", .{ cfg_path, @errorName(e) });
        return 1;
    };
    return 0;
}

fn show(alloc: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, out: std.Io.File, key: ?[]const u8) !u8 {
    if (key) |k| if (!knownKey(k)) return unknownKey(k);
    const cfg = load(alloc, io, env);
    var buf: [3]u8 = undefined;
    var nbuf: [8]u8 = undefined;
    if (key) |k| {
        if (std.mem.eql(u8, k, "prefix")) {
            try out.writeStreamingAll(io, prefixName(&buf, cfg.prefix));
        } else if (std.mem.eql(u8, k, "mouse")) {
            try out.writeStreamingAll(io, if (cfg.mouse) "on" else "off");
        } else if (std.mem.eql(u8, k, "copy-on-select")) {
            try out.writeStreamingAll(io, if (cfg.copy_on_select) "on" else "off");
        } else if (std.mem.eql(u8, k, "base-index")) {
            try out.writeStreamingAll(io, std.fmt.bufPrint(&nbuf, "{d}", .{cfg.base_index}) catch "1");
        } else if (std.mem.eql(u8, k, "ambiguous-width")) {
            try out.writeStreamingAll(io, if (cfg.ambiguous_wide) "wide" else "narrow");
        } else if (std.mem.eql(u8, k, "theme")) {
            try out.writeStreamingAll(io, cfg.theme);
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
        try out.writeStreamingAll(io, "\nbase-index=");
        try out.writeStreamingAll(io, std.fmt.bufPrint(&nbuf, "{d}", .{cfg.base_index}) catch "0");
        try out.writeStreamingAll(io, "\nambiguous-width=");
        try out.writeStreamingAll(io, if (cfg.ambiguous_wide) "wide" else "narrow");
        try out.writeStreamingAll(io, "\ntheme=");
        try out.writeStreamingAll(io, cfg.theme);
        try out.writeStreamingAll(io, "\n");
    }
    return 0;
}

/// `climux config` CLI. Returns the exit code; never touches the socket.
pub fn runCommand(alloc: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, args: []const []const u8) !u8 {
    return runCommandTo(alloc, io, env, args, std.Io.File.stdout());
}

fn runCommandTo(alloc: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, args: []const []const u8, out: std.Io.File) !u8 {
    if (args.len == 0) return usageErr("");
    const verb = args[0];
    if (std.mem.eql(u8, verb, "set")) {
        if (args.len != 3) return usageErr("set <key> <value>");
        return editKey(alloc, io, env, args[1], args[2]);
    }
    if (std.mem.eql(u8, verb, "unset")) {
        if (args.len != 2) return usageErr("unset <key>");
        return editKey(alloc, io, env, args[1], null);
    }
    if (std.mem.eql(u8, verb, "get")) {
        if (args.len != 2) return usageErr("get <key>");
        return show(alloc, io, env, out, args[1]);
    }
    if (std.mem.eql(u8, verb, "list")) {
        if (args.len != 1) return usageErr("list");
        return show(alloc, io, env, out, null);
    }
    std.debug.print("climux: config: unknown command '{s}'\n", .{verb});
    return usageErr("");
}

test "path precedence: CLIMUX_CONFIG > XDG > HOME, empty treated as unset" {
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();

    try std.testing.expectEqual(@as(?[]u8, null), try path(a, &env));

    try env.put("HOME", "/home/u");
    const p1 = try path(a, &env);
    defer a.free(p1.?);
    try std.testing.expectEqualStrings("/home/u/.config/climux/config", p1.?);

    try env.put("XDG_CONFIG_HOME", "/xdg");
    const p2 = try path(a, &env);
    defer a.free(p2.?);
    try std.testing.expectEqualStrings("/xdg/climux/config", p2.?);

    try env.put("CLIMUX_CONFIG", "/custom/cfg");
    const p3 = try path(a, &env);
    defer a.free(p3.?);
    try std.testing.expectEqualStrings("/custom/cfg", p3.?);

    try env.put("CLIMUX_CONFIG", "");
    const p4 = try path(a, &env);
    defer a.free(p4.?);
    try std.testing.expectEqualStrings("/xdg/climux/config", p4.?);

    try env.put("XDG_CONFIG_HOME", "");
    const p5 = try path(a, &env);
    defer a.free(p5.?);
    try std.testing.expectEqualStrings("/home/u/.config/climux/config", p5.?);

    try env.put("HOME", "");
    try std.testing.expectEqual(@as(?[]u8, null), try path(a, &env));
}

test "parseOutput: known keys, last wins, unknown ignored, defaults" {
    const empty = parseOutput("");
    try std.testing.expectEqual(@as(u8, 0x01), empty.prefix);
    try std.testing.expect(empty.mouse);

    const cfg = parseOutput("foo=bar\nprefix=C-a\nprefix=C-b\n");
    try std.testing.expectEqual(@as(u8, 0x02), cfg.prefix);
}

test "mouse config: parse and validate" {
    try std.testing.expectEqual(@as(?bool, true), parseBool("on"));
    try std.testing.expectEqual(@as(?bool, false), parseBool("off"));
    try std.testing.expectEqual(@as(?bool, null), parseBool("yes"));

    const off = parseOutput("mouse=off\n");
    try std.testing.expect(!off.mouse);
    const on = parseOutput("mouse=off\nmouse=on\n");
    try std.testing.expect(on.mouse);

    try std.testing.expect(knownKey("mouse"));
    try std.testing.expect(validValue("mouse", "on"));
    try std.testing.expect(validValue("mouse", "off"));
    try std.testing.expect(!validValue("mouse", "1"));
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

test "load: runs config as side-effect hook, returns defaults" {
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

    // Hook executes (side effect) but does not configure vars.
    const cfg_path = try std.fmt.allocPrint(a, "{s}/config", .{pbuf[0..plen]});
    const marker = try std.fmt.allocPrint(a, "{s}/config.ran", .{pbuf[0..plen]});
    const script = try std.fmt.allocPrint(a, "#!/bin/sh\n: > \"{s}\"\nprefix=C-b\n", .{marker});
    try tmp.dir.writeFile(io, .{ .sub_path = "config", .data = script });
    try env.put("CLIMUX_CONFIG", cfg_path);
    const cfg = load(a, io, &env);
    try std.testing.expectEqual(@as(u8, 0x01), cfg.prefix);
    try std.testing.expectEqualStrings("/bin/bash", cfg.shell);
    _ = try tmp.dir.statFile(io, "config.ran", .{});

    try tmp.dir.writeFile(io, .{ .sub_path = "bad", .data = "if\n" });
    try env.put("CLIMUX_CONFIG", try std.fmt.allocPrint(a, "{s}/bad", .{pbuf[0..plen]}));
    const bad = load(a, io, &env);
    try std.testing.expectEqual(@as(u8, 0x01), bad.prefix);

    try env.put("CLIMUX_CONFIG", try std.fmt.allocPrint(a, "{s}/nope", .{pbuf[0..plen]}));
    const missing = load(a, io, &env);
    try std.testing.expectEqual(@as(u8, 0x01), missing.prefix);

    // Timeout (2 s) kills the hook: defaults + one warning, never fatal. Adding ~2 s.
    try tmp.dir.writeFile(io, .{ .sub_path = "slow", .data =
        \\#!/bin/sh
        \\sleep 5
    });
    try env.put("CLIMUX_CONFIG", try std.fmt.allocPrint(a, "{s}/slow", .{pbuf[0..plen]}));
    const slow = load(a, io, &env);
    try std.testing.expectEqual(@as(u8, 0x01), slow.prefix);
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

test "editValue output is written; load runs hook and returns defaults" {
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
    var content: []const u8 = "#!/bin/sh\n";
    for (cases) |c| content = try editValue(a, content, c.key, c.value);
    try tmp.dir.writeFile(io, .{ .sub_path = "config", .data = content });
    try env.put("CLIMUX_CONFIG", try std.fmt.allocPrint(a, "{s}/config", .{pbuf[0..plen]}));

    const cfg = load(a, io, &env);
    try std.testing.expectEqual(@as(u8, 0x01), cfg.prefix);
    try std.testing.expectEqualStrings("/bin/bash", cfg.shell);
}

test "load: hook runs but values are not read" {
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
    try env.put("CLIMUX_CONFIG", try std.fmt.allocPrint(a, "{s}/config", .{pbuf[0..plen]}));

    try tmp.dir.writeFile(io, .{ .sub_path = "config", .data = "#!/bin/sh\nshell=/bin/sh\n" });
    const cfg = load(a, io, &env);
    try std.testing.expectEqualStrings("/bin/bash", cfg.shell);
}

test "runCommand: set/unset edit file; get/list return defaults" {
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
    try env.put("CLIMUX_CONFIG", try std.fmt.allocPrint(a, "{s}/config", .{pbuf[0..plen]}));

    // Missing file: set creates it starting with the shebang.
    try std.testing.expectEqual(@as(u8, 0), try runCommand(a, io, &env, &.{ "set", "prefix", "C-b" }));
    const first = try tmp.dir.readFileAlloc(io, "config", a, .limited(1 << 20));
    try std.testing.expectEqualStrings("#!/bin/sh\nprefix=C-b\n", first);

    // Set twice: exactly one line remains.
    try std.testing.expectEqual(@as(u8, 0), try runCommand(a, io, &env, &.{ "set", "prefix", "C-c" }));
    const twice = try tmp.dir.readFileAlloc(io, "config", a, .limited(1 << 20));
    try std.testing.expectEqualStrings("#!/bin/sh\nprefix=C-c\n", twice);

    // Config is a side-effect hook now; get/list do not read file values.
    const got = try captureRun(a, io, &env, &tmp, &.{ "get", "prefix" });
    try std.testing.expectEqualStrings("C-a\n", got);
    const listed = try captureRun(a, io, &env, &tmp, &.{ "list" });
    try std.testing.expectEqualStrings("prefix=C-a\nshell=/bin/bash\nmouse=on\ncopy-on-select=off\nbase-index=1\nambiguous-width=narrow\ntheme=dark\n", listed);

    // Unset removes the line; unset on a missing file is a no-op success.
    try std.testing.expectEqual(@as(u8, 0), try runCommand(a, io, &env, &.{ "unset", "prefix" }));
    const unset = try tmp.dir.readFileAlloc(io, "config", a, .limited(1 << 20));
    try std.testing.expectEqualStrings("#!/bin/sh\n", unset);

    try env.put("CLIMUX_CONFIG", try std.fmt.allocPrint(a, "{s}/absent", .{pbuf[0..plen]}));
    try std.testing.expectEqual(@as(u8, 0), try runCommand(a, io, &env, &.{ "unset", "shell" }));
    try std.testing.expectError(error.FileNotFound, tmp.dir.readFileAlloc(io, "absent", a, .limited(1 << 20)));
}

test "runCommand: get/list return defaults (hook, no file parsing)" {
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
    try env.put("CLIMUX_CONFIG", try std.fmt.allocPrint(a, "{s}/config", .{pbuf[0..plen]}));
    try tmp.dir.writeFile(io, .{ .sub_path = "config", .data =
        \\#!/bin/sh
        \\prefix=C-z
    });

    const prefix = try captureRun(a, io, &env, &tmp, &.{ "get", "prefix" });
    try std.testing.expectEqualStrings("C-a\n", prefix);
    const listed = try captureRun(a, io, &env, &tmp, &.{ "list" });
    try std.testing.expectEqualStrings("prefix=C-a\nshell=/bin/bash\nmouse=on\ncopy-on-select=off\nbase-index=1\nambiguous-width=narrow\ntheme=dark\n", listed);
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
    try env.put("CLIMUX_CONFIG", try std.fmt.allocPrint(a, "{s}/config", .{pbuf[0..plen]}));

    const before = "#!/bin/sh\nprefix=C-b\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "config", .data = before });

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
        const now = try tmp.dir.readFileAlloc(io, "config", a, .limited(1 << 20));
        try std.testing.expectEqualStrings(before, now);
    }

    // Read-only dir: the atomic write fails and the old content survives (root bypasses the mode).
    if (std.c.geteuid() != 0) {
        try tmp.dir.createDir(io, "ro", .fromMode(0o700));
        try tmp.dir.writeFile(io, .{ .sub_path = "ro/config", .data = before });
        var ro = try tmp.dir.openDir(io, "ro", .{});
        defer ro.close(io);
        try ro.setPermissions(io, .fromMode(0o500));
        defer ro.setPermissions(io, .fromMode(0o700)) catch {};
        try env.put("CLIMUX_CONFIG", try std.fmt.allocPrint(a, "{s}/ro/config", .{pbuf[0..plen]}));
        try std.testing.expectEqual(@as(u8, 1), try runCommand(a, io, &env, &.{ "set", "prefix", "C-c" }));
        const after = try tmp.dir.readFileAlloc(io, "ro/config", a, .limited(1 << 20));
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
    try env.put("CLIMUX_CONFIG", try std.fmt.allocPrint(a, "{s}/config", .{pbuf[0..plen]}));
    const before = "#!/bin/sh\nprefix=C-b\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "config", .data = before });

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
    try std.testing.expectEqualStrings(before, try tmp.dir.readFileAlloc(io, "config", a, .limited(1 << 20)));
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
    try std.testing.expectEqualStrings("prefix=C-a\nshell=/bin/bash\nmouse=on\ncopy-on-select=off\nbase-index=1\nambiguous-width=narrow\ntheme=dark\n", listed);
}
