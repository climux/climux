//! Optional user config: a POSIX sh script evaluated once by the client/argv
//! process. The server never evaluates it (plan §Config).
const std = @import("std");

pub const Config = struct {
    prefix: u8 = 0x01,
    default_session: []const u8 = "default",
    shell: []const u8 = "/bin/bash",
};

const prefix_key = "prefix=";
const session_key = "default_session=";
const shell_key = "shell=";
const known_keys = "prefix, default_session, shell";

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
    default_session: ?[]const u8 = null,
    shell: ?[]const u8 = null,
};

fn parseRaw(out: []const u8) Raw {
    var raw = Raw{};
    var lines = std.mem.splitScalar(u8, out, '\n');
    while (lines.next()) |line| {
        // An empty value counts as unset (the eval always prints every key).
        if (std.mem.startsWith(u8, line, prefix_key)) {
            const v = line[prefix_key.len..];
            if (v.len > 0) raw.prefix = v;
        } else if (std.mem.startsWith(u8, line, session_key)) {
            const v = line[session_key.len..];
            if (v.len > 0) raw.default_session = v;
        } else if (std.mem.startsWith(u8, line, shell_key)) {
            const v = line[shell_key.len..];
            if (v.len > 0) raw.shell = v;
        }
    }
    return raw;
}

/// Reads only `prefix=` / `default_session=` / `shell=` lines; last occurrence
/// wins, unknown lines ignored. Invalid values keep the default.
pub fn parseOutput(out: []const u8) Config {
    const raw = parseRaw(out);
    var cfg = Config{};
    if (raw.prefix) |v| {
        if (parsePrefix(v)) |b| cfg.prefix = b;
    }
    if (raw.default_session) |v| {
        if (validName(v)) cfg.default_session = v;
    }
    if (raw.shell) |v| {
        if (validShell(v)) cfg.shell = v;
    }
    return cfg;
}

fn warn(comptime fmt: []const u8, args: anytype) void {
    std.debug.print("climux: config: " ++ fmt ++ "\n", args);
}

/// Evaluate the config once. The only side effect: `/bin/sh` runs the file
/// with the path as `$1` (never interpolated). Any failure warns once and
/// keeps the defaults; config is never fatal.
pub fn load(alloc: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map) Config {
    const found = path(alloc, env) catch return .{};
    const cfg_path = found orelse return .{};
    defer alloc.free(cfg_path);
    std.Io.Dir.cwd().access(io, cfg_path, .{}) catch |e| switch (e) {
        error.FileNotFound => return .{}, // absent config is normal: silent
        else => {},
    };
    const script =
        ". \"$1\"; printf 'prefix=%s\\n' \"${prefix-}\"; printf 'default_session=%s\\n' \"${default_session-}\"; printf 'shell=%s\\n' \"${shell-}\"";
    const argv = [_][]const u8{ "/bin/sh", "-c", script, "sh", cfg_path };
    const res = std.process.run(alloc, io, .{
        .argv = &argv,
        .stdout_limit = .limited(64 * 1024),
        .timeout = .{ .duration = .{ .raw = std.Io.Duration.fromSeconds(2), .clock = .awake } },
    }) catch |e| {
        warn("evaluation error: {s}", .{@errorName(e)});
        return .{};
    };
    defer alloc.free(res.stdout);
    defer alloc.free(res.stderr);
    const code: u8 = switch (res.term) {
        .exited => |c| c,
        else => 255,
    };
    if (code != 0) {
        warn("evaluation failed (exit {d})", .{code});
        return .{};
    }
    const raw = parseRaw(res.stdout);
    var cfg = Config{};
    if (raw.prefix) |v| {
        if (parsePrefix(v)) |b| {
            cfg.prefix = b;
        } else {
            warn("bad value for 'prefix': '{s}'", .{v});
        }
    }
    if (raw.default_session) |v| {
        if (validName(v)) {
            cfg.default_session = alloc.dupe(u8, v) catch return cfg;
        } else {
            warn("bad value for 'default_session': '{s}'", .{v});
        }
    }
    if (raw.shell) |v| {
        if (validShell(v)) {
            cfg.shell = alloc.dupe(u8, v) catch return cfg;
        } else {
            warn("bad value for 'shell': '{s}'", .{v});
        }
    }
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
        std.mem.eql(u8, key, "default_session") or
        std.mem.eql(u8, key, "shell");
}

fn validValue(key: []const u8, v: []const u8) bool {
    if (std.mem.eql(u8, key, "prefix")) return parsePrefix(v) != null;
    if (std.mem.eql(u8, key, "default_session")) return validName(v) and shellSafe(v);
    return validShell(v) and shellSafe(v);
}

fn unknownKey(key: []const u8) u8 {
    std.debug.print("climux: config: unknown key '{s}' (known: {s})\n", .{ key, known_keys });
    return 1;
}

fn invalidValue(key: []const u8, v: []const u8) void {
    if (std.mem.eql(u8, key, "prefix")) {
        std.debug.print("climux: config: invalid 'prefix' value '{s}' (expected C-<letter>)\n", .{v});
    } else if (std.mem.eql(u8, key, "default_session")) {
        std.debug.print("climux: config: invalid 'default_session' value '{s}' (1-64 printable non-space bytes, no shell metacharacters)\n", .{v});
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
    if (key) |k| {
        if (std.mem.eql(u8, k, "prefix")) {
            try out.writeStreamingAll(io, prefixName(&buf, cfg.prefix));
        } else if (std.mem.eql(u8, k, "default_session")) {
            try out.writeStreamingAll(io, cfg.default_session);
        } else {
            try out.writeStreamingAll(io, cfg.shell);
        }
        try out.writeStreamingAll(io, "\n");
    } else {
        try out.writeStreamingAll(io, "prefix=");
        try out.writeStreamingAll(io, prefixName(&buf, cfg.prefix));
        try out.writeStreamingAll(io, "\ndefault_session=");
        try out.writeStreamingAll(io, cfg.default_session);
        try out.writeStreamingAll(io, "\nshell=");
        try out.writeStreamingAll(io, cfg.shell);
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
    try std.testing.expectEqualStrings("default", empty.default_session);

    const cfg = parseOutput("foo=bar\nprefix=C-a\ndefault_session=work\nprefix=C-b\n");
    try std.testing.expectEqual(@as(u8, 0x02), cfg.prefix);
    try std.testing.expectEqualStrings("work", cfg.default_session);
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

test "load: /bin/sh eval of CLIMUX_CONFIG, syntax error keeps defaults" {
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

    try tmp.dir.writeFile(io, .{ .sub_path = "config", .data =
        \\#!/bin/sh
        \\prefix=C-b
        \\default_session=work
    });
    try env.put("CLIMUX_CONFIG", try std.fmt.allocPrint(a, "{s}/config", .{pbuf[0..plen]}));
    const cfg = load(a, io, &env);
    try std.testing.expectEqual(@as(u8, 0x02), cfg.prefix);
    try std.testing.expectEqualStrings("work", cfg.default_session);

    try tmp.dir.writeFile(io, .{ .sub_path = "bad", .data = "if\n" });
    try env.put("CLIMUX_CONFIG", try std.fmt.allocPrint(a, "{s}/bad", .{pbuf[0..plen]}));
    const bad = load(a, io, &env);
    try std.testing.expectEqual(@as(u8, 0x01), bad.prefix);
    try std.testing.expectEqualStrings("default", bad.default_session);

    try env.put("CLIMUX_CONFIG", try std.fmt.allocPrint(a, "{s}/nope", .{pbuf[0..plen]}));
    const missing = load(a, io, &env);
    try std.testing.expectEqual(@as(u8, 0x01), missing.prefix);
    try std.testing.expectEqualStrings("default", missing.default_session);

    // Timeout (2 s) kills the eval: defaults + one warning, never fatal. Adding ~2 s.
    try tmp.dir.writeFile(io, .{ .sub_path = "slow", .data =
        \\#!/bin/sh
        \\sleep 5
    });
    try env.put("CLIMUX_CONFIG", try std.fmt.allocPrint(a, "{s}/slow", .{pbuf[0..plen]}));
    const slow = load(a, io, &env);
    try std.testing.expectEqual(@as(u8, 0x01), slow.prefix);
    try std.testing.expectEqualStrings("default", slow.default_session);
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
        "#!/bin/sh\nprefix=C-a\n# keep me\nexport prefix=old\n  prefix=indented\n[ -n \"$x\" ] && prefix=C-z\ndefault_session=work\n",
        "prefix", "C-b");
    defer a.free(out);
    try std.testing.expectEqualStrings(
        "#!/bin/sh\n# keep me\nexport prefix=old\n  prefix=indented\n[ -n \"$x\" ] && prefix=C-z\ndefault_session=work\nprefix=C-b\n",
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

test "editValue output, sourced by /bin/sh, yields the written values" {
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
        .{ .key = "default_session", .value = "work" },
        .{ .key = "shell", .value = "/bin/sh" },
    };
    var content: []const u8 = "#!/bin/sh\n";
    for (cases) |c| content = try editValue(a, content, c.key, c.value);
    try tmp.dir.writeFile(io, .{ .sub_path = "config", .data = content });
    try env.put("CLIMUX_CONFIG", try std.fmt.allocPrint(a, "{s}/config", .{pbuf[0..plen]}));

    const cfg = load(a, io, &env);
    try std.testing.expectEqual(@as(u8, 0x02), cfg.prefix);
    try std.testing.expectEqualStrings("work", cfg.default_session);
    try std.testing.expectEqualStrings("/bin/sh", cfg.shell);
}

test "load: shell from file, invalid shell keeps default" {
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
    const ok = load(a, io, &env);
    try std.testing.expectEqualStrings("/bin/sh", ok.shell);

    try tmp.dir.writeFile(io, .{ .sub_path = "config", .data = "#!/bin/sh\nshell=bash\n" });
    const bad = load(a, io, &env);
    try std.testing.expectEqualStrings("/bin/bash", bad.shell);
}

test "runCommand: set/get/list/unset on a temp config" {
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

    const got = try captureRun(a, io, &env, &tmp, &.{ "get", "prefix" });
    try std.testing.expectEqualStrings("C-c\n", got);
    const listed = try captureRun(a, io, &env, &tmp, &.{ "list" });
    try std.testing.expectEqualStrings("prefix=C-c\ndefault_session=default\nshell=/bin/bash\n", listed);

    // Unset removes the line; unset on a missing file is a no-op success.
    try std.testing.expectEqual(@as(u8, 0), try runCommand(a, io, &env, &.{ "unset", "prefix" }));
    const unset = try tmp.dir.readFileAlloc(io, "config", a, .limited(1 << 20));
    try std.testing.expectEqualStrings("#!/bin/sh\n", unset);

    try env.put("CLIMUX_CONFIG", try std.fmt.allocPrint(a, "{s}/absent", .{pbuf[0..plen]}));
    try std.testing.expectEqual(@as(u8, 0), try runCommand(a, io, &env, &.{ "unset", "shell" }));
    try std.testing.expectError(error.FileNotFound, tmp.dir.readFileAlloc(io, "absent", a, .limited(1 << 20)));
}

test "runCommand: get/list reflect conditional assignments from the file" {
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
        \\enabled=1
        \\[ "$enabled" = 1 ] && prefix=C-z
        \\if [ -n "$1" ]; then
        \\  default_session=cond
        \\fi
    });

    const prefix = try captureRun(a, io, &env, &tmp, &.{ "get", "prefix" });
    try std.testing.expectEqualStrings("C-z\n", prefix);
    const session = try captureRun(a, io, &env, &tmp, &.{ "get", "default_session" });
    try std.testing.expectEqualStrings("cond\n", session);
    const listed = try captureRun(a, io, &env, &tmp, &.{ "list" });
    try std.testing.expectEqualStrings("prefix=C-z\ndefault_session=cond\nshell=/bin/bash\n", listed);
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
        &.{ "set", "default_session", "a b" },
        &.{ "set", "default_session", "a$(touch /tmp/x)" },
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
    const session = try captureRun(a, io, &env, &tmp, &.{ "get", "default_session" });
    try std.testing.expectEqualStrings("default\n", session);
    const shell = try captureRun(a, io, &env, &tmp, &.{ "get", "shell" });
    try std.testing.expectEqualStrings("/bin/bash\n", shell);
    const listed = try captureRun(a, io, &env, &tmp, &.{ "list" });
    try std.testing.expectEqualStrings("prefix=C-a\ndefault_session=default\nshell=/bin/bash\n", listed);
}
