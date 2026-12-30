//! climux entry: argv dispatch to attached client, one-shot commands,
//! or the foreground `server start` daemon. One binary, three roles (plan Option B).
const std = @import("std");
const builtin = @import("builtin");
const protocol = @import("protocol.zig");
const config = @import("config.zig");
const state_mod = @import("state.zig");
const pty = @import("pty.zig");
const server_mod = @import("server.zig");
const client = @import("client.zig");
const cli = @import("args");
const mcp = @import("mcp.zig");
const service = @import("service.zig");

const version = @import("build_options").version;

const App = struct {
    init: std.process.Init,
    alloc: std.mem.Allocator,
    sock_path: []const u8 = "",
    cfg: config.Config = .{},
    if_depth: u8 = 0, // nested if-shell guard
    default_target: []const u8 = "default",
};

fn getApp(ctx: *cli.Context) *App {
    return @ptrCast(@alignCast(ctx.userdata.?));
}

pub fn main(init: std.process.Init) void {
    pty.ignoreSigpipe(); // a closed peer must not kill us
    const alloc = init.gpa;
    var it = std.process.Args.Iterator.init(init.minimal.args);
    _ = it.next() orelse "climux";
    var raw = std.ArrayList([]const u8).empty;
    defer raw.deinit(alloc);
    while (it.next()) |a| raw.append(alloc, a) catch oom();
    if (raw.items.len == 1 and (std.mem.eql(u8, raw.items[0], "--version") or std.mem.eql(u8, raw.items[0], "-V") or std.mem.eql(u8, raw.items[0], "-v"))) {
        std.Io.File.stdout().writeStreamingAll(init.io, version ++ "\n") catch |e| die(e);
        std.process.exit(0);
    }

    // Global socket options (-L name, -S path) before command; tmux-style.
    var socket_name: ?[]const u8 = null;
    var socket_path_opt: ?[]const u8 = null;
    var args = std.ArrayList([]const u8).empty;
    defer args.deinit(alloc);
    {
        var i: usize = 0;
        var seen_command = false;
        while (i < raw.items.len) {
            const a = raw.items[i];
            // Global options only before the command; `pane resize -L` must
            // keep its own -L flag instead of being eaten as a socket name.
            if (!seen_command and std.mem.eql(u8, a, "-L")) {
                if (i + 1 >= raw.items.len) {
                    std.debug.print("climux: -L needs a socket name\n", .{});
                    std.process.exit(1);
                }
                socket_name = raw.items[i + 1];
                if (!pty.validSocketName(socket_name.?)) {
                    std.debug.print("climux: bad socket name\n", .{});
                    std.process.exit(1);
                }
                i += 2;
                continue;
            }
            if (!seen_command and std.mem.eql(u8, a, "-S")) {
                if (i + 1 >= raw.items.len) {
                    std.debug.print("climux: -S needs a socket path\n", .{});
                    std.process.exit(1);
                }
                socket_path_opt = raw.items[i + 1];
                i += 2;
                continue;
            }
            args.append(alloc, a) catch oom();
            seen_command = true;
            i += 1;
        }
    }
    // workaround: climux/args recognizes "help" positional but not -h/--help
    // as a help-request. Only rewrite the leading token: subcommand flags like
    // `pane split -h` must keep their own meaning.
    if (args.items.len > 0 and (std.mem.eql(u8, args.items[0], "-h") or std.mem.eql(u8, args.items[0], "--help"))) {
        args.items[0] = "help";
    }
    // args rejects undeclared flags, but the pane/window/session handlers parse
    // their own (-t, -v, -b, -p, -c, -L, --save, ...). Push a "--" so those flags
    // arrive as positionals. Commands with declared flags skip this.
    injectFlagsSep(alloc, &args);
    const items = args.items;

    // config-like commands: edit/show config file. Never touch socket/server.
    if (items.len > 0 and std.mem.eql(u8, items[0], "config")) {
        const code = config.runCommand(init.arena.allocator(), init.io, init.environ_map, items[1..]) catch |e| die(e);
        if (code != 0) std.process.exit(code);
        return;
    }
    if (items.len > 0 and std.mem.eql(u8, items[0], "env")) {
        const code = runEnv(init.arena.allocator(), init.io, init.environ_map, items[1..]) catch |e| die(e);
        if (code != 0) std.process.exit(code);
        return;
    }

    // server start: foreground daemon in-process (no ensureServer).
    if (items.len >= 2 and std.mem.eql(u8, items[0], "server") and std.mem.eql(u8, items[1], "start")) {
        if (items.len > 2) {
            std.debug.print("climux: unknown argument '{s}'\n", .{items[2]});
            std.process.exit(1);
        }
        const arena_alloc = init.arena.allocator();
        const aa = std.heap.smp_allocator; // persistent: freeing allocator (not arena) so caches/temp frees actually reclaim
        const file_cfg = config.read(arena_alloc, init.io, init.environ_map); // values only, no hook
        const shell = if (!std.mem.eql(u8, file_cfg.shell, "/bin/bash")) file_cfg.shell else shellFromEnv(init.environ_map);
        const sock = pty.socketPathNamed(arena_alloc, socket_name, socket_path_opt) catch |e| die(e);
        const base_state = (state_mod.path(arena_alloc, init.environ_map) catch |e| die(e)) orelse "";
        // A server on a non-default socket gets its own state file.
        const scoped = socket_path_opt != null or socket_name != null or init.environ_map.get("CLIMUX_SOCKET") != null;
        const state_path = if (base_state.len > 0 and scoped)
            (state_mod.scopedPath(arena_alloc, base_state, sock) catch base_state)
        else
            base_state;
        var extra_env = std.ArrayList(pty.EnvEntry).empty;
        for (file_cfg.env) |e| extra_env.append(arena_alloc, .{ .name = e.name, .value = e.value }) catch oom();
        var srv = server_mod.Server{ .alloc = aa, .shell = shell, .version = version, .history_limit = @intCast(file_cfg.history_limit), .base_index = file_cfg.base_index, .extra_env = extra_env.items, .state_path = state_path, .state_interval_s = file_cfg.state_interval, .hook_pane_exit = file_cfg.hook_pane_exit, .hook_bell = file_cfg.hook_bell, .resize_policy = file_cfg.resize_policy, .follow_focus = file_cfg.follow_focus, .io = init.io };
        srv.runSocket(sock) catch |e| die(e);
        return;
    }

    // version is handled by the command tree; keep it off the server path
    if (items.len > 0 and std.mem.eql(u8, items[0], "mcp")) {
        var read_only = false;
        var require_approval = false;
        var token: ?[]const u8 = null;
        var allow_list = std.ArrayList([]const u8).empty;
        defer allow_list.deinit(alloc);
        var deny_list = std.ArrayList([]const u8).empty;
        defer deny_list.deinit(alloc);
        var mi: usize = 1;
        while (mi < items.len) : (mi += 1) {
            const arg = items[mi];
            if (std.mem.eql(u8, arg, "--")) continue;
            if (std.mem.eql(u8, arg, "--read-only")) { read_only = true; }
            else if (std.mem.eql(u8, arg, "--require-approval")) { require_approval = true; }
            else if (std.mem.eql(u8, arg, "--allow-tool") and mi + 1 < items.len) { mi += 1; allow_list.append(alloc, items[mi]) catch oom(); }
            else if (std.mem.startsWith(u8, arg, "--allow-tool=")) { allow_list.append(alloc, arg["--allow-tool=".len..]) catch oom(); }
            else if (std.mem.eql(u8, arg, "--deny-tool") and mi + 1 < items.len) { mi += 1; deny_list.append(alloc, items[mi]) catch oom(); }
            else if (std.mem.startsWith(u8, arg, "--deny-tool=")) { deny_list.append(alloc, arg["--deny-tool=".len..]) catch oom(); }
            else if (std.mem.eql(u8, arg, "--token") and mi + 1 < items.len) { mi += 1; token = items[mi]; }
            else if (std.mem.startsWith(u8, arg, "--token=")) { token = arg["--token=".len..]; }
            else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
                std.debug.print("usage: climux mcp [--read-only] [--require-approval] [--allow-tool NAME]... [--deny-tool NAME]... [--token TOKEN]\n", .{});
                return;
            } else {
                std.debug.print("climux: mcp: unknown argument '{s}'\n", .{arg});
                std.process.exit(1);
            }
        }
        if (token) |t| {
            if (t.len == 0) {
                std.debug.print("climux: mcp: --token must not be empty\n", .{});
                std.process.exit(1);
            }
        } else if (init.environ_map.get("CLIMUX_MCP_TOKEN")) |t| {
            if (t.len > 0) token = t;
        }
        const sock = pty.socketPathNamed(alloc, socket_name, socket_path_opt) catch |e| die(e);
        client.ensureServer(alloc, sock) catch |e| die(e);
        const allow: ?[]const []const u8 = if (allow_list.items.len > 0) allow_list.items else null;
        const deny: ?[]const []const u8 = if (deny_list.items.len > 0) deny_list.items else null;
        mcp.run(init.io, alloc, sock, read_only, allow, deny, token, require_approval) catch |e| die(e);
        return;
    }
    const wants_help = items.len > 0 and (std.mem.eql(u8, items[0], "help") or std.mem.eql(u8, items[0], "--help") or std.mem.eql(u8, items[0], "-h"));
    const skip_server = !wants_help and items.len > 0 and (
        std.mem.eql(u8, items[0], "version") or
        std.mem.eql(u8, items[0], "service") or
        std.mem.eql(u8, items[0], "set") or
        std.mem.eql(u8, items[0], "show") or
        std.mem.eql(u8, items[0], "source-file") or
        std.mem.eql(u8, items[0], "completion") or
        std.mem.eql(u8, items[0], "list-commands") or
        (std.mem.eql(u8, items[0], "server") and items.len >= 2 and (std.mem.eql(u8, items[1], "status") or std.mem.eql(u8, items[1], "path") or std.mem.eql(u8, items[1], "restart"))) or
        (std.mem.eql(u8, items[0], "layout") and items.len >= 2 and (std.mem.eql(u8, items[1], "new") or std.mem.eql(u8, items[1], "list")))
    );

    const sock_path = if (wants_help) "" else pty.socketPathNamed(alloc, socket_name, socket_path_opt) catch |e| die(e);
    defer if (!wants_help) alloc.free(sock_path);
    var cfg: config.Config = .{};
    if (!wants_help and !skip_server) {
        client.ensureServer(alloc, sock_path) catch |e| die(e);
        if (init.environ_map.get("CLIMUX_HOOK") == null) {
            cfg = config.load(init.arena.allocator(), init.io, init.environ_map); // hook: server is up
        }
    }
    if (!wants_help and items.len > 0 and std.mem.eql(u8, items[0], "list")) {
        if (items.len == 2 and std.mem.eql(u8, items[1], "--json")) {
            const code = client.runCommand(alloc, sock_path, .list_json, "") catch |e| die(e);
            std.process.exit(code);
        }
        if (items.len > 1 and std.mem.eql(u8, items[1], "--json")) {
            std.debug.print("climux: list --json takes no arguments\n", .{});
            std.process.exit(1);
        }
    }
    var target_buf: [24]u8 = undefined;
    const default_target = if (init.environ_map.get("CLIMUX_PANE")) |p| blk: {
        if (p.len == 0) break :blk "default";
        break :blk std.fmt.bufPrint(&target_buf, "%{s}", .{p}) catch "default";
    } else "default";
    var app: App = .{ .init = init, .alloc = alloc, .sock_path = if (wants_help) &.{} else sock_path, .cfg = cfg, .default_target = default_target };
    var diag: cli.Diag = .{};

    const code = root.executeOpts(alloc, items, .{ .userdata = @ptrCast(&app), .diag = &diag }) catch |e| {
        switch (e) {
            error.UnknownFlag => {
                std.debug.print("climux: unknown flag '{s}'\n", .{diag.arg});
                std.process.exit(1);
            },
            error.MissingValue => {
                std.debug.print("climux: flag '{s}' needs a value\n", .{diag.arg});
                std.process.exit(1);
            },
            error.InvalidValue => {
                std.debug.print("climux: invalid value '{s}' for '{s}'\n", .{ diag.value, diag.arg });
                std.process.exit(1);
            },
            error.MissingRequiredFlag => {
                std.debug.print("climux: missing required flag '{s}'\n", .{diag.arg});
                std.process.exit(1);
            },
            error.UnknownCommand => {
                // lib may have already printed help; keep message clear.
                if (diag.arg.len > 0) std.debug.print("climux: unknown command '{s}'\n", .{diag.arg}) else std.debug.print("climux: unknown command\n", .{});
                std.process.exit(1);
            },
            else => die(e),
        }
    };
    if (code != 0) std.process.exit(code);
}

fn shellFromEnv(env: *std.process.Environ.Map) []const u8 {
    const v = env.get("SHELL") orelse "/bin/bash";
    return if (v.len > 0) v else "/bin/bash";
}

/// Insert "--" before the first handler-owned option so `args` stops parsing it.
fn injectFlagsSep(alloc: std.mem.Allocator, items: *std.ArrayList([]const u8)) void {
    var has_dd = false;
    for (items.items) |a| if (std.mem.eql(u8, a, "--")) { has_dd = true; break; };
    const declared: bool = items.items.len > 0 and (std.mem.eql(u8, items.items[0], "attach") or
        std.mem.eql(u8, items.items[0], "config") or
        std.mem.eql(u8, items.items[0], "env") or
        std.mem.eql(u8, items.items[0], "project") or
        (items.items.len > 1 and std.mem.eql(u8, items.items[0], "session") and std.mem.eql(u8, items.items[1], "new")));
    if (has_dd or declared) return;
    for (items.items, 0..) |a, i| {
        // --help stays a real flag; every other option belongs to the handler
        if (i > 0 and a.len > 1 and a[0] == '-' and !std.mem.eql(u8, a, "--help")) {
            items.insert(alloc, i, "--") catch oom();
            return;
        }
    }
}

fn oom() noreturn {
    std.debug.print("climux: out of memory\n", .{});
    std.process.exit(1);
}

test "projectSessionName is stable and readable" {
    const a = std.testing.allocator;
    const name1 = try projectSessionName(a, "/home/me/src/climux");
    defer a.free(name1);
    const name2 = try projectSessionName(a, "/home/me/src/climux");
    defer a.free(name2);
    try std.testing.expectEqualStrings(name1, name2);
    try std.testing.expect(validName(name1));
    try std.testing.expect(std.mem.startsWith(u8, name1, "climux-"));
}

test "projectSessionName differs for same basename at different paths" {
    const a = std.testing.allocator;
    const a_name = try projectSessionName(a, "/home/me/work/app");
    defer a.free(a_name);
    const b_name = try projectSessionName(a, "/home/me/personal/app");
    defer a.free(b_name);
    try std.testing.expect(!std.mem.eql(u8, a_name, b_name));
    try std.testing.expect(std.mem.startsWith(u8, a_name, "app-"));
    try std.testing.expect(std.mem.startsWith(u8, b_name, "app-"));
}

test "findProjectRoot finds nearest ancestor with .git directory" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pbuf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const plen = try tmp.dir.realPath(io, &pbuf);
    const base = pbuf[0..plen];

    try tmp.dir.createDirPath(io, "repo/src/pkg");
    try tmp.dir.createDirPath(io, "repo/.git");

    const repo = try std.fmt.allocPrint(a, "{s}/repo", .{base});
    defer a.free(repo);
    const nested = try std.fmt.allocPrint(a, "{s}/repo/src/pkg", .{base});
    defer a.free(nested);

    const found = try findProjectRoot(io, a, nested);
    defer a.free(found);
    const expected = try std.Io.Dir.cwd().realPathFileAlloc(io, repo, a);
    defer a.free(expected);
    try std.testing.expectEqualStrings(expected, found);
}

test "findProjectRoot accepts .git worktree file" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pbuf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const plen = try tmp.dir.realPath(io, &pbuf);
    const base = pbuf[0..plen];

    try tmp.dir.createDirPath(io, "wt/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "wt/.git", .data = "gitdir: /tmp/main/.git/worktrees/wt\n" });

    const wt = try std.fmt.allocPrint(a, "{s}/wt", .{base});
    defer a.free(wt);
    const nested = try std.fmt.allocPrint(a, "{s}/wt/sub", .{base});
    defer a.free(nested);

    const found = try findProjectRoot(io, a, nested);
    defer a.free(found);
    const expected = try std.Io.Dir.cwd().realPathFileAlloc(io, wt, a);
    defer a.free(expected);
    try std.testing.expectEqualStrings(expected, found);
}

test "findProjectRoot falls back to start directory without git" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const tmp_root = try std.fmt.bufPrint(&tmp_buf, "/tmp/climux-nogit-{d}", .{pty.myPid()});
    std.Io.Dir.cwd().deleteTree(io, tmp_root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, tmp_root) catch {};
    const plain_path = try std.fmt.allocPrint(a, "{s}/plain/sub", .{tmp_root});
    defer a.free(plain_path);
    try std.Io.Dir.cwd().createDirPath(io, plain_path);

    const plain_real = try std.Io.Dir.cwd().realPathFileAlloc(io, plain_path, a);
    defer a.free(plain_real);
    const found = try findProjectRoot(io, a, plain_real);
    defer a.free(found);
    try std.testing.expectEqualStrings(plain_real, found);
}

test "project session identity is stable across repeated invocation" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pbuf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const plen = try tmp.dir.realPath(io, &pbuf);
    const base = pbuf[0..plen];

    try tmp.dir.createDirPath(io, "repo/sub/dir");
    try tmp.dir.createDirPath(io, "repo/.git");

    const repo = try std.fmt.allocPrint(a, "{s}/repo", .{base});
    defer a.free(repo);
    const nested = try std.fmt.allocPrint(a, "{s}/repo/sub/dir", .{base});
    defer a.free(nested);

    const root1 = try findProjectRoot(io, a, nested);
    defer a.free(root1);
    const root2 = try findProjectRoot(io, a, repo);
    defer a.free(root2);
    try std.testing.expectEqualStrings(root1, root2);

    const name1 = try projectSessionName(a, root1);
    defer a.free(name1);
    const name2 = try projectSessionName(a, root2);
    defer a.free(name2);
    try std.testing.expectEqualStrings(name1, name2);
}

test "project path resolution rejects invalid paths" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().realPathFileAlloc(io, "/no/such/climux-project-path", a));
}


fn die(e: anyerror) noreturn {
    if (e == error.BrokenPipe) std.process.exit(0); // reader went away: not an error
    std.debug.print("climux: {s}\n", .{@errorName(e)});
    std.process.exit(1);
}

fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    for (name) |b| if (b < 0x21 or b == 0x7f or b == ':') return false; // ':' breaks name:value listings
    return true;
}
/// Window/pane labels may contain spaces (auto-names come from cwd), but no control bytes.
fn validLabel(name: []const u8) bool {
    if (name.len > 64) return false;
    for (name) |b| if (b < 0x20 or b == 0x7f) return false;
    return true;
}
fn hasParentRef(path: []const u8) bool {
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |part| if (std.mem.eql(u8, part, "..")) return true;
    return false;
}

fn runAttachLoop(a: *App, name: []const u8, detach_others: bool, readonly: bool) !u8 {
    return runAttachLoopWithDir(a, name, "", detach_others, readonly);
}

fn runAttachLoopWithDir(a: *App, name: []const u8, dir: []const u8, detach_others: bool, readonly: bool) !u8 {
    var target_owned: ?[]u8 = null;
    defer if (target_owned) |s| a.alloc.free(s);
    var target: []const u8 = name;
    var backoff_ms: i32 = 250;
    while (true) {
        var switch_to: ?[]u8 = null;
        const code = client.runAttachWithDir(a.init.io, a.alloc, a.sock_path, target, dir, a.cfg, a.init.environ_map, detach_others, readonly, &switch_to) catch |e| {
            if (!a.cfg.reconnect_on_drop) return e;
            std.debug.print("climux: offline: attach disconnected ({s}); retrying in {d}ms (unsent input may be lost)\n", .{ @errorName(e), backoff_ms });
            pty.sleepMs(backoff_ms);
            backoff_ms = @min(backoff_ms * 2, 5000);
            continue;
        };
        if (switch_to) |s| {
            if (target_owned) |old| a.alloc.free(old);
            target_owned = s;
            target = s;
            backoff_ms = 250;
            continue;
        }
        if (a.cfg.reconnect_on_drop and code != 0) {
            std.debug.print("climux: offline: attach exited ({d}); retrying in {d}ms (unsent input may be lost)\n", .{ code, backoff_ms });
            pty.sleepMs(backoff_ms);
            backoff_ms = @min(backoff_ms * 2, 5000);
            continue;
        }
        return code;
    }
}

fn fnv64(bytes: []const u8) u64 {
    var h: u64 = 0xcbf29ce484222325;
    for (bytes) |b| {
        h ^= b;
        h *%= 0x100000001b3;
    }
    return h;
}

fn projectSessionName(alloc: std.mem.Allocator, canonical_root: []const u8) ![]u8 {
    var hash_buf: [16]u8 = undefined;
    _ = std.fmt.bufPrint(&hash_buf, "{x:0>16}", .{fnv64(canonical_root)}) catch unreachable;

    const base = std.fs.path.basename(canonical_root);
    var name_buf: [64]u8 = undefined;
    var n: usize = 0;
    const max_base: usize = name_buf.len - 1 - hash_buf.len;
    for (base) |ch| {
        if (n >= max_base) break;
        const c: u8 = if (std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == '.') ch else '-';
        if (c < 0x21 or c == 0x7f or c == ':') continue;
        name_buf[n] = c;
        n += 1;
    }
    while (n > 0 and (name_buf[n - 1] == '-' or name_buf[n - 1] == '.')) n -= 1;
    if (n == 0) {
        const fallback = "project";
        @memcpy(name_buf[0..fallback.len], fallback);
        n = fallback.len;
    }
    name_buf[n] = '-';
    n += 1;
    @memcpy(name_buf[n .. n + hash_buf.len], &hash_buf);
    n += hash_buf.len;
    return try alloc.dupe(u8, name_buf[0..n]);
}

fn findProjectRoot(io: std.Io, alloc: std.mem.Allocator, start_path: []const u8) ![]u8 {
    var cur: []u8 = try alloc.dupe(u8, start_path);
    errdefer alloc.free(cur);
    while (true) {
        const git_path = try std.fs.path.join(alloc, &.{ cur, ".git" });
        defer alloc.free(git_path);
        std.Io.Dir.cwd().access(io, git_path, .{}) catch {
            const parent = std.fs.path.dirname(cur) orelse {
                alloc.free(cur);
                return try alloc.dupe(u8, start_path);
            };
            if (std.mem.eql(u8, parent, cur)) {
                alloc.free(cur);
                return try alloc.dupe(u8, start_path);
            }
            const next = try alloc.dupe(u8, parent);
            alloc.free(cur);
            cur = next;
            continue;
        };
        return cur;
    }
}

fn runDefault(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    if (ctx.positionals.len > 0) return unknownRoot(&root, ctx.positionals[0]);
    return try runAttachLoop(a, "default", false, false);
}

fn runVersion(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    try std.Io.File.stdout().writeStreamingAll(a.init.io, version ++ "\n");
    return 0;
}

fn runConfigMigrate(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    var dry_run = false;
    for (ctx.positionals) |p| {
        if (std.mem.eql(u8, p, "--dry-run")) { dry_run = true; }
        else { std.debug.print("climux: unknown argument '{s}'\n", .{p}); return 1; }
    }
    const cfg_path = config.configPath(a.alloc, a.init.environ_map) catch null;
    if (cfg_path == null) {
        std.debug.print("climux: config migrate: no config path\n", .{});
        return 1;
    }
    defer a.alloc.free(cfg_path.?);
    const path = cfg_path.?;
    const io = a.init.io;
    const content = std.Io.Dir.cwd().readFileAlloc(io, path, a.alloc, .limited(1024 * 1024)) catch {
        std.debug.print("climux: config migrate: cannot read {s}\n", .{path});
        return 1;
    };
    defer a.alloc.free(content);
    // "migration": normalize trailing whitespace and ensure trailing newline
    var out = std.ArrayList(u8).empty;
    defer out.deinit(a.alloc);
    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |line| {
        const trimmed = std.mem.trimEnd(u8, line, " \t\r");
        try out.appendSlice(a.alloc, trimmed);
        try out.append(a.alloc, '\n');
    }
    // remove one extra final newline if original didn't have double
    while (out.items.len > 1 and out.items[out.items.len - 1] == '\n' and out.items[out.items.len - 2] == '\n') {
        _ = out.pop();
    }
    if (std.mem.eql(u8, content, out.items)) {
        std.debug.print("climux: config migrate: no changes for {s}\n", .{path});
        return 0;
    }
    std.debug.print("--- {s}\n+++ {s} (migrated)\n", .{path, path});
    std.debug.print("climux: config migrate: would normalize formatting/line endings\n", .{});
    if (dry_run) {
        std.debug.print("climux: config migrate: dry-run (no files changed)\n", .{});
        return 0;
    }
    const bak = std.fmt.allocPrint(a.alloc, "{s}.bak", .{path}) catch return 1;
    defer a.alloc.free(bak);
    const bf = std.Io.Dir.cwd().createFile(io, bak, .{ .truncate = true }) catch {
        std.debug.print("climux: config migrate: cannot write backup {s}\n", .{bak});
        return 1;
    };
    defer bf.close(io);
    bf.writeStreamingAll(io, content) catch return 1;
    const nf = std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true }) catch {
        std.debug.print("climux: config migrate: cannot write {s}\n", .{path});
        return 1;
    };
    defer nf.close(io);
    nf.writeStreamingAll(io, out.items) catch return 1;
    std.debug.print("climux: config migrate: backup {s}\n", .{bak});
    std.debug.print("climux: config migrate: updated {s}\n", .{path});
    return 0;
}

fn runConfig(ctx: *cli.Context) !u8 {
    _ = ctx;
    std.debug.print("climux: unknown command 'config'\n", .{});
    return 1;
}

fn runDoctor(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    var bundle_path: ?[]const u8 = null;
    var i: usize = 0;
    while (i < ctx.positionals.len) : (i += 1) {
        const p = ctx.positionals[i];
        if (std.mem.eql(u8, p, "--bundle")) {
            if (i + 1 >= ctx.positionals.len) { std.debug.print("climux: doctor --bundle needs PATH\n", .{}); return 1; }
            i += 1; bundle_path = ctx.positionals[i];
        } else if (std.mem.startsWith(u8, p, "--bundle=")) {
            bundle_path = p["--bundle=".len..];
        } else {
            std.debug.print("climux: unknown argument '{s}'\n", .{p});
            return 1;
        }
    }
    const io = a.init.io;
    var out = std.ArrayList(u8).empty;
    defer out.deinit(a.alloc);
    var tmpbuf: [512]u8 = undefined;
    try out.appendSlice(a.alloc, "climux doctor\n");
    {
        const line = std.fmt.bufPrint(&tmpbuf, "version: {s}\n", .{version}) catch "version: ?\n";
        try out.appendSlice(a.alloc, line);
    }
    {
        const line = std.fmt.bufPrint(&tmpbuf, "os: {s}\n", .{@tagName(builtin.os.tag)}) catch "os: ?\n";
        try out.appendSlice(a.alloc, line);
    }
    {
        const line = std.fmt.bufPrint(&tmpbuf, "arch: {s}\n", .{@tagName(builtin.cpu.arch)}) catch "arch: ?\n";
        try out.appendSlice(a.alloc, line);
    }
    {
        const line = std.fmt.bufPrint(&tmpbuf, "socket: {s}\n", .{a.sock_path}) catch "socket: ?\n";
        try out.appendSlice(a.alloc, line);
    }
    const server_running = blk: {
        const st = pty.probeSocket(a.sock_path);
        break :blk st == .live;
    };
    try out.appendSlice(a.alloc, if (server_running) "server: running\n" else "server: not-running\n");
    const cfg_path = config.configPath(a.alloc, a.init.environ_map) catch null;
    defer if (cfg_path) |p| a.alloc.free(p);
    if (cfg_path) |p| {
        const line = std.fmt.bufPrint(&tmpbuf, "config: {s}\n", .{p}) catch "config: ?\n";
        try out.appendSlice(a.alloc, line);
    } else {
        try out.appendSlice(a.alloc, "config: (none)\n");
    }
    if (server_running) {
        const r = client.runCommandCapture(a.alloc, a.sock_path, .list_sessions, "") catch null;
        if (r) |res| {
            defer a.alloc.free(res.text);
            try out.appendSlice(a.alloc, "sessions:\n");
            try out.appendSlice(a.alloc, res.text);
            if (res.text.len == 0 or res.text[res.text.len - 1] != '\n') try out.appendSlice(a.alloc, "\n");
        } else {
            try out.appendSlice(a.alloc, "sessions: (unavailable)\n");
        }
    }
    try std.Io.File.stdout().writeStreamingAll(io, out.items);
    if (bundle_path) |bp| {
        const f = std.Io.Dir.cwd().createFile(io, bp, .{ .truncate = true }) catch {
            std.debug.print("climux: doctor: cannot write bundle '{s}'\n", .{bp});
            return 1;
        };
        defer f.close(io);
        f.writeStreamingAll(io, out.items) catch {
            std.debug.print("climux: doctor: cannot write bundle '{s}'\n", .{bp});
            return 1;
        };
        std.debug.print("climux: doctor: wrote bundle {s}\n", .{bp});
    }
    return 0;
}

fn runListCommands(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    try printCommandTree(a.init.io, &root, 0);
    return 0;
}
fn printCommandTree(io: std.Io, cmd: *const cli.Command, depth: usize) !void {
    var ind: [64]u8 = undefined;
    const indent = ind[0..@min(depth * 2, ind.len)];
    @memset(indent, ' ');
    var line: [512]u8 = undefined;
    const s = std.fmt.bufPrint(&line, "{s}{s}  {s}\n", .{ indent, cmd.name, cmd.about }) catch return;
    try std.Io.File.stdout().writeStreamingAll(io, s);
    for (cmd.commands) |sub| try printCommandTree(io, sub, depth + 1);
}

// env: thin wrapper over env_<NAME> config keys.
fn runEnv(alloc: std.mem.Allocator, io: std.Io, env_map: *const std.process.Environ.Map, args: []const []const u8) !u8 {
    if (args.len == 0) {
        std.debug.print("usage: climux env list|set NAME VALUE|unset NAME\n", .{});
        return 1;
    }
    if (std.mem.eql(u8, args[0], "list")) {
        const cfg = config.read(alloc, io, env_map);
        var line: [640]u8 = undefined;
        for (cfg.env) |e| {
            const s = std.fmt.bufPrint(&line, "{s}={s}\n", .{ e.name, e.value }) catch continue;
            try std.Io.File.stdout().writeStreamingAll(io, s);
        }
        return 0;
    }
    if (args.len < 2) {
        std.debug.print("usage: climux env list|set NAME VALUE|unset NAME\n", .{});
        return 1;
    }
    const key = try std.fmt.allocPrint(alloc, "env_{s}", .{args[1]});
    defer alloc.free(key);
    if (std.mem.eql(u8, args[0], "set")) {
        if (args.len != 3) {
            std.debug.print("usage: climux env set NAME VALUE\n", .{});
            return 1;
        }
        return try config.runCommand(alloc, io, env_map, &.{ "set", key, args[2] });
    }
    if (std.mem.eql(u8, args[0], "unset")) {
        return try config.runCommand(alloc, io, env_map, &.{ "unset", key });
    }
    std.debug.print("usage: climux env list|set NAME VALUE|unset NAME\n", .{});
    return 1;
}

fn runCompletion(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    if (ctx.positionals.len != 1) {
        std.debug.print("usage: climux completion bash|zsh\n", .{});
        return 1;
    }
    var out = std.ArrayList(u8).empty;
    defer out.deinit(a.alloc);
    const shell = ctx.positionals[0];
    if (std.mem.eql(u8, shell, "bash")) {
        try out.appendSlice(a.alloc, "_climux() {\n    local cur\n    cur=\"${COMP_WORDS[COMP_CWORD]}\"\n    if [ \"$COMP_CWORD\" -eq 1 ]; then\n        COMPREPLY=( $(compgen -W \"");
        for (root.commands) |cmd| {
            try out.appendSlice(a.alloc, cmd.name);
            try out.append(a.alloc, ' ');
        }
        try out.appendSlice(a.alloc, "\" -- \"$cur\") )\n        return\n    fi\n    case \"${COMP_WORDS[1]}\" in\n");
        for (root.commands) |cmd| {
            if (cmd.commands.len == 0) continue;
            try out.appendSlice(a.alloc, "        ");
            try out.appendSlice(a.alloc, cmd.name);
            try out.appendSlice(a.alloc, ") COMPREPLY=( $(compgen -W \"");
            for (cmd.commands) |sub| {
                try out.appendSlice(a.alloc, sub.name);
                try out.append(a.alloc, ' ');
            }
            try out.appendSlice(a.alloc, "\" -- \"$cur\") );;\n");
        }
        try out.appendSlice(a.alloc, "    esac\n}\ncomplete -F _climux climux\n");
    } else if (std.mem.eql(u8, shell, "zsh")) {
        try out.appendSlice(a.alloc, "#compdef climux\n_climux() {\n    local -a cmds\n    cmds=(");
        for (root.commands) |cmd| {
            try out.appendSlice(a.alloc, cmd.name);
            try out.append(a.alloc, ' ');
        }
        try out.appendSlice(a.alloc, ")\n    compadd -a cmds\n}\ncompdef _climux climux\n");
    } else {
        std.debug.print("usage: climux completion bash|zsh\n", .{});
        return 1;
    }
    try std.Io.File.stdout().writeStreamingAll(a.init.io, out.items);
    return 0;
}

fn runSourceFile(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    if (ctx.positionals.len != 1) {
        std.debug.print("climux: source-file needs PATH\n", .{});
        return 1;
    }
    return try config.runCommand(a.alloc, a.init.io, a.init.environ_map, &.{ "source-file", ctx.positionals[0] });
}
fn runSetAlias(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    if (ctx.positionals.len != 2) {
        std.debug.print("climux: set needs KEY VALUE\n", .{});
        return 1;
    }
    return try config.runCommand(a.alloc, a.init.io, a.init.environ_map, &.{ "set", ctx.positionals[0], ctx.positionals[1] });
}
fn runShowAlias(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    if (ctx.positionals.len == 0) return try config.runCommand(a.alloc, a.init.io, a.init.environ_map, &.{"list"});
    for (ctx.positionals) |k| {
        const rc = try config.runCommand(a.alloc, a.init.io, a.init.environ_map, &.{ "get", k });
        if (rc != 0) return rc;
    }
    return 0;
}

fn runWaitFor(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    if (ctx.positionals.len == 0 or ctx.positionals.len > 2) {
        std.debug.print("climux: wait-for NAME [lock|unlock]\n", .{});
        return 1;
    }
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(a.alloc);
    try buf.appendSlice(a.alloc, ctx.positionals[0]);
    if (ctx.positionals.len == 2) {
        try buf.append(a.alloc, ';');
        try buf.appendSlice(a.alloc, ctx.positionals[1]);
    }
    return try client.runCommandWithDir(a.alloc, a.sock_path, .wait_for, "", buf.items);
}

fn splitCommandLine(line: []const u8, out: [][]const u8, truncated: *bool) usize {
    truncated.* = false;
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
            out[n] = line[start..i];
            n += 1;
            if (i < line.len) i += 1;
        } else {
            const start = i;
            while (i < line.len and line[i] != ' ' and line[i] != '\t') i += 1;
            out[n] = line[start..i];
            n += 1;
        }
    }
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
    if (i < line.len) truncated.* = true;
    return n;
}

fn runIfShell(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    if (ctx.positionals.len < 2 or ctx.positionals.len > 3) {
        std.debug.print("climux: if-shell CONDITION THEN-COMMAND [ELSE-COMMAND]\n", .{});
        return 1;
    }
    if (a.if_depth >= 8) {
        std.debug.print("climux: if-shell nested too deep\n", .{});
        return 1;
    }
    const status = pty.runShellStatus(a.alloc, ctx.positionals[0], 2000) catch 1;
    const ok = status == 0;
    const branch: []const u8 = if (ok) ctx.positionals[1] else if (ctx.positionals.len == 3) ctx.positionals[2] else return 0;
    var toks: [32][]const u8 = undefined;
    var truncated = false;
    const n = splitCommandLine(branch, &toks, &truncated);
    if (truncated) {
        std.debug.print("climux: if-shell: branch command has too many tokens (max 32)\n", .{});
        return 1;
    }
    if (n == 0) return 0;
    a.if_depth += 1;
    defer a.if_depth -= 1;
    var branch_args = std.ArrayList([]const u8).empty;
    defer branch_args.deinit(a.alloc);
    branch_args.appendSlice(a.alloc, toks[0..n]) catch return 1;
    injectFlagsSep(a.alloc, &branch_args); // same rewrite as the top-level path
    var diag: cli.Diag = .{};
    return try root.executeOpts(a.alloc, branch_args.items, .{ .userdata = @ptrCast(a), .diag = &diag });
}

fn runShell(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    var background = false;
    var started = false;
    var cmd = std.ArrayList(u8).empty;
    defer cmd.deinit(a.alloc);
    for (ctx.positionals) |p| {
        if (!started and (std.mem.eql(u8, p, "-b") or std.mem.eql(u8, p, "--background"))) {
            background = true;
            continue;
        }
        started = true;
        if (cmd.items.len > 0) try cmd.append(a.alloc, ' ');
        try cmd.appendSlice(a.alloc, p);
    }
    if (cmd.items.len == 0) {
        std.debug.print("climux: run-shell [-b] CMD...\n", .{});
        return 1;
    }
    if (background) {
        _ = std.process.spawn(a.init.io, .{ .argv = &.{ "/bin/sh", "-c", cmd.items } }) catch return 1;
        return 0;
    }
    const status = pty.runShellStatus(a.alloc, cmd.items, 30_000) catch 1;
    return status;
}

fn runProject(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    if (ctx.positionals.len > 1) {
        std.debug.print("climux: unknown argument '{s}'\n", .{ctx.positionals[1]});
        return 1;
    }
    const raw = if (ctx.positionals.len == 1) ctx.positionals[0] else ".";
    const start = std.Io.Dir.cwd().realPathFileAlloc(a.init.io, raw, a.alloc) catch |e| {
        std.debug.print("climux: bad path '{s}': {s}\n", .{ raw, @errorName(e) });
        return 1;
    };
    defer a.alloc.free(start);
    const root_path = findProjectRoot(a.init.io, a.alloc, start) catch |e| {
        std.debug.print("climux: project: {s}\n", .{@errorName(e)});
        return 1;
    };
    defer a.alloc.free(root_path);
    const name = projectSessionName(a.alloc, root_path) catch |e| {
        std.debug.print("climux: project: {s}\n", .{@errorName(e)});
        return 1;
    };
    defer a.alloc.free(name);
    if (ctx.flagBool("detached")) {
        return try client.runCommandWithDir(a.alloc, a.sock_path, .new_session, name, root_path);
    }
    return try runAttachLoopWithDir(a, name, root_path, ctx.flagBool("detach-others"), ctx.flagBool("readonly"));
}

extern "c" fn fork() c_int;
extern "c" fn execvp(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;
extern "c" fn waitpid(pid: c_int, status: *c_int, options: c_int) c_int;
extern "c" fn _exit(status: c_int) noreturn;

fn runAttach(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    if (ctx.positionals.len > 1) {
        std.debug.print("climux: unknown argument '{s}'\n", .{ctx.positionals[1]});
        return 1;
    }
    const n = if (ctx.positionals.len == 1) ctx.positionals[0] else "default";
    if (client.parseSshTarget(n)) |t| {
        var host_buf: [512:0]u8 = undefined;
        const host_z: [*:0]const u8 = if (t.user) |u|
            (std.fmt.bufPrintZ(&host_buf, "{s}@{s}", .{ u, t.host }) catch { std.debug.print("climux: bad ssh target\n", .{}); return 1; })
        else
            (std.fmt.bufPrintZ(&host_buf, "{s}", .{t.host}) catch { std.debug.print("climux: bad ssh target\n", .{}); return 1; });
        var port_buf: [16:0]u8 = undefined;
        const port_z: ?[*:0]const u8 = if (t.port) |p| (std.fmt.bufPrintZ(&port_buf, "{d}", .{p}) catch null) else null;
        const session_z: [*:0]const u8 = "default";
        var argv: [12:null]?[*:0]const u8 = [_:null]?[*:0]const u8{null} ** 12;
        var ai: usize = 0;
        argv[ai] = "ssh"; ai += 1;
        if (port_z) |pz| { argv[ai] = "-p"; ai += 1; argv[ai] = pz; ai += 1; }
        argv[ai] = host_z; ai += 1;
        argv[ai] = "-t"; ai += 1;
        argv[ai] = "climux"; ai += 1;
        argv[ai] = "attach"; ai += 1;
        if (ctx.flagBool("detach-others")) { argv[ai] = "--detach-others"; ai += 1; }
        if (ctx.flagBool("readonly")) { argv[ai] = "--readonly"; ai += 1; }
        argv[ai] = session_z; ai += 1;
        argv[ai] = null;
        const pid = fork();
        if (pid == 0) {
            _ = execvp("ssh", @ptrCast(&argv));
            _exit(127);
        }
        if (pid < 0) {
            std.debug.print("climux: ssh fork failed\n", .{});
            return 1;
        }
        var st: c_int = 0;
        _ = waitpid(pid, &st, 0);
        const u: u32 = @bitCast(st);
        if ((u & 0x7f) == 0) return @intCast((u >> 8) & 0xff);
        return 1;
    }
    if (!validName(n)) {
        std.debug.print("climux: bad session name\n", .{});
        return 1;
    }
    return try runAttachLoop(a, n, ctx.flagBool("detach-others"), ctx.flagBool("readonly"));
}

fn runSessionNew(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    if (ctx.positionals.len > 1) {
        std.debug.print("climux: unknown argument '{s}'\n", .{ctx.positionals[1]});
        return 1;
    }
    const n = if (ctx.positionals.len == 1) ctx.positionals[0] else "default";
    if (!validName(n)) {
        std.debug.print("climux: bad session name\n", .{});
        return 1;
    }
    var dir_owned: ?[]u8 = null;
    defer if (dir_owned) |b| a.alloc.free(b);
    var dir: []const u8 = ctx.flag("directory") orelse "";
    const wt = ctx.flag("worktree") orelse "";
    if (wt.len > 0) {
        if (wt[0] == '-' or hasParentRef(wt)) {
            std.debug.print("climux: bad worktree name '{s}'\n", .{wt});
            return 1;
        }
        var safe: [128]u8 = undefined;
        var sn: usize = 0;
        for (wt) |ch| { if (sn >= safe.len) break; safe[sn] = if (std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == '.' or ch == '/') ch else '-'; sn += 1; }
        const base = try std.fmt.allocPrint(a.alloc, ".climux-worktrees/{s}", .{safe[0..sn]});
        dir_owned = base;
        std.Io.Dir.cwd().access(a.init.io, base, .{}) catch {
            var ok = false;
            if (std.process.run(a.alloc, a.init.io, .{ .argv = &.{ "git", "worktree", "add", "--", base, wt } })) |r| {
                defer a.alloc.free(r.stdout);
                defer a.alloc.free(r.stderr);
                ok = switch (r.term) { .exited => |code| code == 0, else => false };
            } else |_| {}
            if (!ok) {
                if (std.process.run(a.alloc, a.init.io, .{ .argv = &.{ "git", "worktree", "add", "-b", safe[0..sn], "--", base, wt } })) |r| {
                    defer a.alloc.free(r.stdout);
                    defer a.alloc.free(r.stderr);
                    ok = switch (r.term) { .exited => |code| code == 0, else => false };
                } else |_| {}
            }
            if (!ok) {
                std.debug.print("climux: failed to create git worktree for '{s}'\n", .{wt});
                return 1;
            }
        };
        dir = base;
    }
    const dir_arg: []const u8 = if (dir.len == 0) "" else (std.Io.Dir.cwd().realPathFileAlloc(a.init.io, dir, a.alloc) catch |e| {
        std.debug.print("climux: bad directory '{s}': {s}\n", .{ dir, @errorName(e) });
        return 1;
    });
    defer if (dir_arg.len > 0) a.alloc.free(dir_arg);
    const rc = try client.runCommandWithDir(a.alloc, a.sock_path, .new_session, n, dir_arg);
    if (rc != 0) return rc;
    if (wt.len > 0) {
        const gname = try std.fmt.allocPrint(a.alloc, "wt:{s}", .{wt});
        defer a.alloc.free(gname);
        _ = client.runCommandWithDir(a.alloc, a.sock_path, .group_session, n, gname) catch 0;
    }
    const attach = ctx.flagBool("attach") or ctx.flagBool("detach-others") or ctx.flagBool("attach-or-create");
    if (attach) return try runAttachLoop(a, n, ctx.flagBool("detach-others"), ctx.flagBool("readonly"));
    return 0;
}

fn runSessionList(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    if (ctx.positionals.len > 1) {
        std.debug.print("climux: unknown argument '{s}'\n", .{ctx.positionals[1]});
        return 1;
    }
    if (ctx.positionals.len == 1) {
        if (client.parseSshTarget(ctx.positionals[0])) |t| {
            // Unified view: show local sessions first, then remote.
            std.debug.print("== local ==\n", .{});
            _ = client.runCommand(a.alloc, a.sock_path, .list_sessions, "") catch |e| {
                std.debug.print("(local unavailable: {s})\n", .{@errorName(e)});
            };
            std.debug.print("== remote {s} ==\n", .{ctx.positionals[0]});
            var host_buf: [512:0]u8 = undefined;
            const host_z: [*:0]const u8 = if (t.user) |u|
                (std.fmt.bufPrintZ(&host_buf, "{s}@{s}", .{ u, t.host }) catch return 1)
            else
                (std.fmt.bufPrintZ(&host_buf, "{s}", .{t.host}) catch return 1);
            var port_buf: [16:0]u8 = undefined;
            const port_z: ?[*:0]const u8 = if (t.port) |p| (std.fmt.bufPrintZ(&port_buf, "{d}", .{p}) catch null) else null;
            var argv: [8:null]?[*:0]const u8 = [_:null]?[*:0]const u8{null} ** 8;
            var ai: usize = 0;
            argv[ai] = "ssh"; ai += 1;
            if (port_z) |pz| { argv[ai] = "-p"; ai += 1; argv[ai] = pz; ai += 1; }
            argv[ai] = host_z; ai += 1;
            argv[ai] = "climux"; ai += 1;
            argv[ai] = "session"; ai += 1;
            argv[ai] = "list"; ai += 1;
            argv[ai] = null;
            const pid = fork();
            if (pid == 0) {
                _ = execvp("ssh", @ptrCast(&argv));
                _exit(127);
            }
            if (pid < 0) return 1;
            var st: c_int = 0;
            _ = waitpid(pid, &st, 0);
            const u: u32 = @bitCast(st);
            if ((u & 0x7f) == 0) return @intCast((u >> 8) & 0xff);
            return 1;
        }
        std.debug.print("climux: unknown argument '{s}'\n", .{ctx.positionals[0]});
        return 1;
    }
    return try client.runCommand(a.alloc, a.sock_path, .list_sessions, "");
}

fn runSessionKill(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    if (ctx.positionals.len != 1) {
        std.debug.print("climux: session kill needs NAME\n", .{});
        return 1;
    }
    if (!validName(ctx.positionals[0])) {
        std.debug.print("climux: bad session name\n", .{});
        return 1;
    }
    const clean = ctx.flagBool("clean-worktree");
    const wt_dir = ctx.flag("directory") orelse "";
    if (clean) {
        if (wt_dir.len == 0) { std.debug.print("climux: --clean-worktree requires -d <worktree-dir>\n", .{}); return 1; }
        const r = std.process.run(a.alloc, a.init.io, .{ .argv = &.{ "git", "-C", wt_dir, "status", "--porcelain" } }) catch { std.debug.print("climux: cannot check worktree\n", .{}); return 1; };
        defer a.alloc.free(r.stdout);
        defer a.alloc.free(r.stderr);
        if (switch (r.term) { .exited => |code| code != 0, else => true }) {
            std.debug.print("climux: cannot check worktree\n", .{});
            return 1;
        }
        if (std.mem.trim(u8, r.stdout, " \t\r\n").len > 0) {
            std.debug.print("climux: worktree has uncommitted changes; not removing\n", .{});
            return 1;
        }
    }
    const rc = try client.runCommand(a.alloc, a.sock_path, .kill_session, ctx.positionals[0]);
    if (rc != 0) return rc;
    if (clean) {
        const r2 = std.process.run(a.alloc, a.init.io, .{ .argv = &.{ "git", "worktree", "remove", wt_dir } }) catch { std.debug.print("climux: worktree remove failed\n", .{}); return 1; };
        defer a.alloc.free(r2.stdout);
        defer a.alloc.free(r2.stderr);
        if (switch (r2.term) { .exited => |code| code != 0, else => true }) {
            std.debug.print("climux: worktree remove failed\n", .{});
            return 1;
        }
    }
    return 0;
}

fn runServerKill(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    if (ctx.positionals.len > 0) {
        std.debug.print("climux: unknown argument '{s}'\n", .{ctx.positionals[0]});
        return 1;
    }
    return try client.runCommand(a.alloc, a.sock_path, .kill_server, "");
}

fn runServerRestart(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    if (ctx.positionals.len > 0) {
        std.debug.print("climux: unknown argument '{s}'\n", .{ctx.positionals[0]});
        return 1;
    }
    if (client.serverRunning(a.sock_path)) {
        std.debug.print("climux: restart: respawning server (running pane processes restart; layout/history/grid restored)\n", .{});
        client.stopServer(a.alloc, a.sock_path);
        var i: usize = 0;
        while (i < 80) : (i += 1) {
            pty.sleepMs(50);
            if (!client.serverRunning(a.sock_path)) break;
        }
    }
    client.ensureServer(a.alloc, a.sock_path) catch |e| {
        std.debug.print("climux: restart failed: {s}\n", .{@errorName(e)});
        return 1;
    };
    return 0;
}

fn runServerRestore(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    if (ctx.positionals.len > 0) {
        std.debug.print("climux: unknown argument '{s}'\n", .{ctx.positionals[0]});
        return 1;
    }
    client.ensureServer(a.alloc, a.sock_path) catch |e| {
        std.debug.print("climux: restore failed: {s}\n", .{@errorName(e)});
        return 1;
    };
    return try client.runCommand(a.alloc, a.sock_path, .restore_state, "");
}

fn runServerReload(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    if (ctx.positionals.len > 0) {
        std.debug.print("climux: unknown argument '{s}'\n", .{ctx.positionals[0]});
        return 1;
    }
    return try client.runCommand(a.alloc, a.sock_path, .reload_config, "");
}

fn runSessionHas(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    if (ctx.positionals.len != 1) { std.debug.print("climux: session has needs NAME\n", .{}); return 1; }
    return try client.runCommand(a.alloc, a.sock_path, .has_session, ctx.positionals[0]);
}
fn runSessionRename(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    if (ctx.positionals.len != 2) { std.debug.print("climux: session rename needs OLD NEW\n", .{}); return 1; }
    if (!validName(ctx.positionals[1])) { std.debug.print("climux: invalid session name '{s}' (1-64 chars, no spaces or control bytes)\n", .{ctx.positionals[1]}); return 1; }
    return try client.runCommandWithDir(a.alloc, a.sock_path, .rename_session, ctx.positionals[0], ctx.positionals[1]);
}

fn runSessionGroup(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    if (ctx.positionals.len < 1 or ctx.positionals.len > 2) {
        std.debug.print("climux: session group NAME [GROUP] (no GROUP clears)\n", .{});
        return 1;
    }
    const grp = if (ctx.positionals.len == 2) ctx.positionals[1] else "";
    return try client.runCommandWithDir(a.alloc, a.sock_path, .group_session, ctx.positionals[0], grp);
}
fn runSessionName(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else a.default_target;
    return try client.runCommandWithDir(a.alloc, a.sock_path, .display_message, t, "#{session_name}");
}
fn runSessionDetach(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else a.default_target;
    return try client.runCommand(a.alloc, a.sock_path, .detach_session, t);
}
fn runWindowList(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else a.default_target;
    return try client.runCommand(a.alloc, a.sock_path, .list_windows, t);
}
fn runWindowNew(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    var t: []const u8 = a.default_target;
    var cwd: []const u8 = "";
    var cwd_owned: ?[]u8 = null;
    defer if (cwd_owned) |b| a.alloc.free(b);
    var wname: []const u8 = "";
    var i: usize = 0;
    const pos = ctx.positionals;
    while (i < pos.len) : (i += 1) {
        const p = pos[i];
        if (std.mem.eql(u8, p, "-n") and i + 1 < pos.len) { i += 1; wname = pos[i]; }
        else if (std.mem.eql(u8, p, "-c") and i + 1 < pos.len) { i += 1; cwd = pos[i]; }
        else if (std.mem.eql(u8, p, "-t") and i + 1 < pos.len) { i += 1; t = pos[i]; }
        else if (p.len > 0 and p[0] != '-') t = p;
    }
    if (cwd.len > 0) {
        cwd_owned = std.Io.Dir.cwd().realPathFileAlloc(a.init.io, cwd, a.alloc) catch |e| {
            std.debug.print("climux: bad directory '{s}': {s}\n", .{ cwd, @errorName(e) });
            return 1;
        };
        cwd = cwd_owned.?;
    }
    if (wname.len > 0) {
        if (!validLabel(wname)) { std.debug.print("climux: invalid window name (<=64 chars, no control bytes)\n", .{}); return 1; }
        var buf = std.ArrayList(u8).empty;
        defer buf.deinit(a.alloc);
        try buf.appendSlice(a.alloc, cwd);
        try buf.append(a.alloc, 0);
        try buf.appendSlice(a.alloc, wname);
        return try client.runCommandWithDir(a.alloc, a.sock_path, .new_window, t, buf.items);
    }
    if (cwd.len > 0) return try client.runCommandWithDir(a.alloc, a.sock_path, .new_window, t, cwd);
    return try client.runCommand(a.alloc, a.sock_path, .new_window, t);
}
fn runWindowKill(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else a.default_target;
    return try client.runCommand(a.alloc, a.sock_path, .kill_window, t);
}
fn runWindowId(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else a.default_target;
    return try client.runCommandWithDir(a.alloc, a.sock_path, .display_message, t, "#{window_index}");
}
fn runWindowName(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else a.default_target;
    return try client.runCommandWithDir(a.alloc, a.sock_path, .display_message, t, "#{window_name}");
}
fn runWindowSelect(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else a.default_target;
    return try client.runCommand(a.alloc, a.sock_path, .select_window, t);
}
fn runWindowRename(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    if (ctx.positionals.len < 1 or ctx.positionals.len > 2) { std.debug.print("climux: window rename needs TARGET [NEW-NAME]\n", .{}); return 1; }
    const new_name = if (ctx.positionals.len == 2) ctx.positionals[1] else "";
    if (!validLabel(new_name)) { std.debug.print("climux: invalid window name (<=64 chars, no control bytes)\n", .{}); return 1; }
    return try client.runCommandWithDir(a.alloc, a.sock_path, .rename_window, ctx.positionals[0], new_name);
}
fn runWindowNext(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else a.default_target;
    return try client.runCommand(a.alloc, a.sock_path, .next_window, t);
}
fn runWindowPrev(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else a.default_target;
    return try client.runCommand(a.alloc, a.sock_path, .prev_window, t);
}
fn runPaneList(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else a.default_target;
    return try client.runCommand(a.alloc, a.sock_path, .list_panes, t);
}
fn runPaneKill(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else a.default_target;
    return try client.runCommand(a.alloc, a.sock_path, .kill_pane, t);
}
fn runPaneSelect(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else a.default_target;
    return try client.runCommand(a.alloc, a.sock_path, .select_pane, t);
}
fn runPaneSend(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    var t: []const u8 = a.default_target;
    var text = std.ArrayList(u8).empty;
    defer text.deinit(a.alloc);
    var i: usize = 0;
    const pos = ctx.positionals;
    while (i < pos.len) : (i += 1) {
        const p = pos[i];
        if (std.mem.eql(u8, p, "-t")) {
            if (i + 1 >= pos.len) { std.debug.print("climux: -t needs a value\n", .{}); return 1; }
            i += 1;
            t = pos[i];
            continue;
        }
        if (std.mem.eql(u8, p, "-l")) continue; // literal (default)
        if (text.items.len > 0) try text.append(a.alloc, ' ');
        try text.appendSlice(a.alloc, p);
    }
    if (text.items.len == 0) { std.debug.print("climux: pane send needs TEXT (or -t TARGET TEXT)\n", .{}); return 1; }
    return try client.runCommandWithDir(a.alloc, a.sock_path, .send_keys, t, text.items);
}
fn runPaneCapture(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    var t: []const u8 = a.default_target;
    var s_start: i32 = 0;
    var s_end: i32 = 2147483647;
    var have_range = false;
    var save_path: []const u8 = "";
    var esc = false;
    var i: usize = 0;
    const pos = ctx.positionals;
    while (i < pos.len) : (i += 1) {
        const p = pos[i];
        if (std.mem.eql(u8, p, "-e") or std.mem.eql(u8, p, "--escape")) { esc = true; }
        else if (std.mem.eql(u8, p, "-t")) {
            if (i + 1 >= pos.len) { std.debug.print("climux: -t needs a value\n", .{}); return 1; }
            i += 1;
            if (pos[i].len == 0) { std.debug.print("climux: -t needs a non-empty target\n", .{}); return 1; }
            t = pos[i];
        } else if (std.mem.eql(u8, p, "-S") or std.mem.eql(u8, p, "--start")) {
            if (i + 1 >= pos.len) { std.debug.print("climux: {s} needs a value\n", .{p}); return 1; }
            i += 1;
            s_start = std.fmt.parseInt(i32, pos[i], 10) catch { std.debug.print("climux: pane capture: invalid start '{s}'\n", .{pos[i]}); return 1; };
            have_range = true;
        } else if (std.mem.eql(u8, p, "-E") or std.mem.eql(u8, p, "--end")) {
            if (i + 1 >= pos.len) { std.debug.print("climux: {s} needs a value\n", .{p}); return 1; }
            i += 1;
            s_end = std.fmt.parseInt(i32, pos[i], 10) catch { std.debug.print("climux: pane capture: invalid end '{s}'\n", .{pos[i]}); return 1; };
            have_range = true;
        } else if (std.mem.eql(u8, p, "--save") or std.mem.eql(u8, p, "-f")) {
            if (i + 1 >= pos.len) { std.debug.print("climux: {s} needs a value\n", .{p}); return 1; }
            i += 1;
            if (pos[i].len == 0) { std.debug.print("climux: {s} needs a non-empty path\n", .{p}); return 1; }
            save_path = pos[i];
            have_range = true;
        } else if (std.mem.eql(u8, p, "--")) { continue; }
        else if (p.len > 0 and p[0] == '-') {
            std.debug.print("climux: pane capture: unknown option '{s}'\n", .{p});
            return 1;
        } else if (p.len > 0) t = p;
    }
    if (!have_range and !esc) return try client.runCommand(a.alloc, a.sock_path, .capture_pane, t);
    var dir = std.ArrayList(u8).empty;
    defer dir.deinit(a.alloc);
    try dir.append(a.alloc, if (esc) 1 else 0); // flags
    var b: [4]u8 = undefined;
    std.mem.writeInt(i32, &b, s_start, .little); try dir.appendSlice(a.alloc, &b);
    std.mem.writeInt(i32, &b, s_end, .little); try dir.appendSlice(a.alloc, &b);
    if (save_path.len > 0) try dir.appendSlice(a.alloc, save_path);
    return try client.runCommandWithDir(a.alloc, a.sock_path, .capture_pane, t, dir.items);
}
fn runPaneWaitIdle(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    var t: []const u8 = a.default_target;
    var timeout_ms: u32 = 5000;
    var i: usize = 0;
    const pos = ctx.positionals;
    while (i < pos.len) : (i += 1) {
        const p = pos[i];
        if (std.mem.eql(u8, p, "--timeout")) {
            if (i + 1 >= pos.len) { std.debug.print("climux: --timeout needs a value\n", .{}); return 1; }
            i += 1;
            timeout_ms = std.fmt.parseInt(u32, pos[i], 10) catch { std.debug.print("climux: invalid timeout '{s}'\n", .{pos[i]}); return 1; };
        } else if (std.mem.startsWith(u8, p, "--timeout=")) {
            timeout_ms = std.fmt.parseInt(u32, p["--timeout=".len..], 10) catch { std.debug.print("climux: invalid timeout '{s}'\n", .{p}); return 1; };
        } else if (std.mem.eql(u8, p, "--")) {
            continue;
        } else if (p.len > 0 and p[0] != '-') {
            t = p;
        }
    }
    if (timeout_ms > 600000) timeout_ms = 600000;
    var tbuf: [16]u8 = undefined;
    const ts = std.fmt.bufPrint(&tbuf, "{d}", .{timeout_ms}) catch "5000";
    return try client.runCommandWithDir(a.alloc, a.sock_path, .wait_idle, t, ts);
}
fn runEvents(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    if (ctx.positionals.len > 0) {
        std.debug.print("climux: events takes no arguments\n", .{});
        return 1;
    }
    return try client.runEvents(a.alloc, a.sock_path);
}
fn runPaneId(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else a.default_target;
    return try client.runCommandWithDir(a.alloc, a.sock_path, .display_message, t, "#{pane_id}");
}
fn runPaneTitle(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else a.default_target;
    return try client.runCommandWithDir(a.alloc, a.sock_path, .display_message, t, "#{pane_title}");
}
fn runPaneRename(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    if (ctx.positionals.len < 1 or ctx.positionals.len > 2) { std.debug.print("climux: pane rename needs TARGET [NEW-NAME]\n", .{}); return 1; }
    const new_name = if (ctx.positionals.len == 2) ctx.positionals[1] else "";
    if (!validLabel(new_name)) { std.debug.print("climux: invalid pane name (<=64 chars, no control bytes)\n", .{}); return 1; }
    return try client.runCommandWithDir(a.alloc, a.sock_path, .rename_pane, ctx.positionals[0], new_name);
}
fn runPanePath(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else a.default_target;
    return try client.runCommandWithDir(a.alloc, a.sock_path, .display_message, t, "#{pane_current_path}");
}
fn runPanePid(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else a.default_target;
    return try client.runCommandWithDir(a.alloc, a.sock_path, .display_message, t, "#{pane_pid}");
}
fn runPaneSwap(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    var t: []const u8 = a.default_target;
    var up = false;
    for (ctx.positionals) |p| {
        if (std.mem.eql(u8, p, "-U") or std.mem.eql(u8, p, "up")) up = true
        else if (std.mem.eql(u8, p, "-D") or std.mem.eql(u8, p, "down")) up = false
        else if (p.len > 0 and p[0] != '-') t = p;
    }
    const act: protocol.Action = if (up) .swap_pane_up else .swap_pane_down;
    const payload = [_]u8{@intFromEnum(act)};
    return try client.runAction(a.alloc, a.sock_path, t, &payload);
}
fn runPaneResize(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    var t: []const u8 = a.default_target;
    var dir: u8 = 3;
    var pct: u8 = 5;
    var zoom = false;
    var have_pct = false;
    var have_target = false;
    var i: usize = 0;
    const pos = ctx.positionals;
    while (i < pos.len) : (i += 1) {
        const p = pos[i];
        if (std.mem.eql(u8, p, "-L")) dir = 0
        else if (std.mem.eql(u8, p, "-D")) dir = 1
        else if (std.mem.eql(u8, p, "-U")) dir = 2
        else if (std.mem.eql(u8, p, "-R")) dir = 3
        else if (std.mem.eql(u8, p, "-Z")) { zoom = true; }
        else if (std.mem.eql(u8, p, "-t")) {
            if (i + 1 >= pos.len) { std.debug.print("climux: -t needs a value\n", .{}); return 1; }
            i += 1;
            if (pos[i].len == 0) { std.debug.print("climux: -t needs a non-empty target\n", .{}); return 1; }
            t = pos[i];
            have_target = true;
        } else if (std.mem.eql(u8, p, "--")) { continue; }
        else if (p.len > 0 and p[0] != '-') {
            if (!have_pct) {
                const v = std.fmt.parseInt(u8, p, 10) catch {
                    std.debug.print("climux: pane resize: invalid percent '{s}'\n", .{p});
                    return 1;
                };
                if (v == 0 or v > 100) {
                    std.debug.print("climux: pane resize: percent out of range (1-100): '{s}'\n", .{p});
                    return 1;
                }
                pct = v;
                have_pct = true;
            } else if (!have_target) {
                t = p;
                have_target = true;
            } else {
                std.debug.print("climux: pane resize: too many arguments\n", .{});
                return 1;
            }
        }
    }
    if (zoom) {
        const payload = [_]u8{@intFromEnum(protocol.Action.zoom_toggle)};
        return try client.runAction(a.alloc, a.sock_path, t, &payload);
    }
    const payload = [_]u8{ @intFromEnum(protocol.Action.resize_pane), dir, pct };
    return try client.runAction(a.alloc, a.sock_path, t, &payload);
}
fn runPaneSplit(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    var t: []const u8 = a.default_target;
    var vertical = true;
    var before = false;
    var full = false;
    var pct: u8 = 0;
    var cwd: ?[]const u8 = null;
    var cwd_owned: ?[]u8 = null;
    defer if (cwd_owned) |b| a.alloc.free(b);
    var i: usize = 0;
    const pos = ctx.positionals;
    while (i < pos.len) : (i += 1) {
        const p = pos[i];
        if (std.mem.eql(u8, p, "-v")) { vertical = false; }
        else if (std.mem.eql(u8, p, "-h")) { vertical = true; }
        else if (std.mem.eql(u8, p, "-b")) { before = true; }
        else if (std.mem.eql(u8, p, "-f")) { full = true; }
        else if (std.mem.eql(u8, p, "-p")) {
            if (i + 1 >= pos.len) { std.debug.print("climux: -p needs a value\n", .{}); return 1; }
            i += 1;
            const v = std.fmt.parseInt(u8, pos[i], 10) catch {
                std.debug.print("climux: pane split: invalid percent '{s}'\n", .{pos[i]});
                return 1;
            };
            if (v == 0 or v >= 100) {
                std.debug.print("climux: pane split: percent out of range (1-99): '{s}'\n", .{pos[i]});
                return 1;
            }
            pct = v;
        }
        else if (std.mem.eql(u8, p, "-c")) {
            if (i + 1 >= pos.len) { std.debug.print("climux: -c needs a value\n", .{}); return 1; }
            i += 1;
            cwd = pos[i];
        }
        else if (std.mem.eql(u8, p, "-t")) {
            if (i + 1 >= pos.len) { std.debug.print("climux: -t needs a value\n", .{}); return 1; }
            i += 1;
            t = pos[i];
        }
        else if (std.mem.eql(u8, p, "--")) { continue; }
        else if (p.len > 0 and p[0] != '-') t = p;
    }
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(a.alloc);
    try buf.append(a.alloc, @intFromEnum(if (vertical) protocol.Action.split_vertical else protocol.Action.split_horizontal));
    var flags: u8 = 0;
    if (before) flags |= 1;
    if (full) flags |= 2;
    if (pct > 0) flags |= 4;
    try buf.append(a.alloc, flags);
    if (pct > 0) try buf.append(a.alloc, pct);
    if (cwd) |c| {
        cwd_owned = std.Io.Dir.cwd().realPathFileAlloc(a.init.io, c, a.alloc) catch |e| {
            std.debug.print("climux: bad directory '{s}': {s}\n", .{ c, @errorName(e) });
            return 1;
        };
        try buf.appendSlice(a.alloc, cwd_owned.?);
    }
    return try client.runAction(a.alloc, a.sock_path, t, buf.items);
}
fn runPaneBreak(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else a.default_target;
    const payload = [_]u8{@intFromEnum(protocol.Action.break_pane)};
    return try client.runAction(a.alloc, a.sock_path, t, &payload);
}
fn runPaneJoin(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    var explicit_dst: ?[]const u8 = null;
    var pos_args: [2][]const u8 = undefined;
    var pos_n: usize = 0;
    var i: usize = 0;
    const pos = ctx.positionals;
    while (i < pos.len) : (i += 1) {
        const p = pos[i];
        if (std.mem.eql(u8, p, "-t")) {
            if (i + 1 >= pos.len) { std.debug.print("climux: -t needs a value\n", .{}); return 1; }
            i += 1;
            if (pos[i].len == 0) { std.debug.print("climux: -t needs a non-empty target\n", .{}); return 1; }
            explicit_dst = pos[i];
        }
        else if (std.mem.eql(u8, p, "--")) { continue; }
        else if (p.len > 0 and p[0] != '-') {
            if (pos_n >= pos_args.len) {
                std.debug.print("climux: pane join: too many arguments\n", .{});
                return 1;
            }
            pos_args[pos_n] = p;
            pos_n += 1;
        }
    }
    if (explicit_dst != null and pos_n > 1) {
        std.debug.print("climux: pane join: too many arguments\n", .{});
        return 1;
    }
    const d = explicit_dst orelse (if (pos_n > 0) pos_args[0] else {
        std.debug.print("usage: climux pane join -t DST [SRC]\n", .{});
        return 2;
    });
    const src: []const u8 = if (explicit_dst != null)
        (if (pos_n > 0) pos_args[0] else a.default_target)
    else if (pos_n > 1) pos_args[1] else a.default_target;
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(a.alloc);
    try buf.append(a.alloc, @intFromEnum(protocol.Action.join_pane));
    try buf.appendSlice(a.alloc, d);
    return try client.runAction(a.alloc, a.sock_path, src, buf.items);
}
fn runPaneRespawn(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else a.default_target;
    const payload = [_]u8{@intFromEnum(protocol.Action.respawn_pane)};
    return try client.runAction(a.alloc, a.sock_path, t, &payload);
}
fn runPanePipe(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    var t: []const u8 = a.default_target;
    var path: []const u8 = "";
    var i: usize = 0;
    const pos = ctx.positionals;
    while (i < pos.len) : (i += 1) {
        const p = pos[i];
        if (std.mem.eql(u8, p, "-t")) {
            if (i + 1 >= pos.len) { std.debug.print("climux: -t needs a value\n", .{}); return 1; }
            i += 1;
            t = pos[i];
        }
        else if (p.len > 0 and p[0] != '-') {
            if (path.len == 0) path = p
            else {
                std.debug.print("climux: pane pipe: too many arguments\n", .{});
                return 1;
            }
        }
    }
    // usage: pane pipe [-t TARGET] [PATH]  (empty PATH stops)
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(a.alloc);
    try buf.append(a.alloc, @intFromEnum(protocol.Action.pipe_pane));
    try buf.appendSlice(a.alloc, path);
    return try client.runAction(a.alloc, a.sock_path, t, buf.items);
}
fn runLayoutSelect(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const name = if (ctx.positionals.len > 0) ctx.positionals[0] else "tiled";
    const t = if (ctx.positionals.len > 1) ctx.positionals[1] else a.default_target;
    if (std.mem.eql(u8, name, "next") or std.mem.eql(u8, name, "prev")) {
        const payload = [_]u8{@intFromEnum(if (std.mem.eql(u8, name, "prev")) protocol.Action.layout_prev else protocol.Action.layout_next)};
        return try client.runAction(a.alloc, a.sock_path, t, &payload);
    }
    if (std.mem.eql(u8, name, "flip-h") or std.mem.eql(u8, name, "flip-v")) {
        const payload = [_]u8{@intFromEnum(if (std.mem.eql(u8, name, "flip-v")) protocol.Action.mirror_v else protocol.Action.mirror_h)};
        return try client.runAction(a.alloc, a.sock_path, t, &payload);
    }
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(a.alloc);
    try buf.append(a.alloc, @intFromEnum(protocol.Action.select_layout));
    try buf.appendSlice(a.alloc, name);
    return try client.runAction(a.alloc, a.sock_path, t, buf.items);
}
fn runWindowLast(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else a.default_target;
    const payload = [_]u8{@intFromEnum(protocol.Action.last_window)};
    return try client.runAction(a.alloc, a.sock_path, t, &payload);
}
fn runWindowMove(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    if (ctx.positionals.len < 1) { std.debug.print("climux: window move needs DST-SESSION [SRC-TARGET]\n", .{}); return 1; }
    const dst = ctx.positionals[0];
    const src = if (ctx.positionals.len > 1) ctx.positionals[1] else a.default_target;
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(a.alloc);
    try buf.append(a.alloc, @intFromEnum(protocol.Action.move_window));
    try buf.appendSlice(a.alloc, dst);
    return try client.runAction(a.alloc, a.sock_path, src, buf.items);
}
fn runWindowSwap(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    if (ctx.positionals.len < 1) { std.debug.print("climux: window swap needs INDEX [INDEX2] [TARGET]\n", .{}); return 1; }
    const idx0 = std.fmt.parseInt(u16, ctx.positionals[0], 10) catch { std.debug.print("climux: window swap: bad index\n", .{}); return 1; };
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(a.alloc);
    try buf.append(a.alloc, @intFromEnum(protocol.Action.swap_window));
    var b0: [2]u8 = undefined;
    std.mem.writeInt(u16, &b0, idx0, .little);
    try buf.appendSlice(a.alloc, &b0);
    if (ctx.positionals.len >= 2) {
        if (std.fmt.parseInt(u16, ctx.positionals[1], 10)) |idx1| {
            var b1: [2]u8 = undefined;
            std.mem.writeInt(u16, &b1, idx1, .little);
            try buf.appendSlice(a.alloc, &b1);
            const t = if (ctx.positionals.len > 2) ctx.positionals[2] else a.default_target;
            return try client.runAction(a.alloc, a.sock_path, t, buf.items);
        } else |_| {}
    }
    const t = if (ctx.positionals.len > 1) ctx.positionals[1] else a.default_target;
    return try client.runAction(a.alloc, a.sock_path, t, buf.items);
}
fn runPaneLast(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else a.default_target;
    const payload = [_]u8{@intFromEnum(protocol.Action.last_pane)};
    return try client.runAction(a.alloc, a.sock_path, t, &payload);
}
fn runPaneCopyMode(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else a.default_target;
    const payload = [_]u8{@intFromEnum(protocol.Action.copy_mode)};
    return try client.runAction(a.alloc, a.sock_path, t, &payload);
}
fn runPanePaste(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else a.default_target;
    const payload = [_]u8{@intFromEnum(protocol.Action.paste_buffer)};
    return try client.runAction(a.alloc, a.sock_path, t, &payload);
}
fn runPaneCopyExit(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else a.default_target;
    const payload = [_]u8{@intFromEnum(protocol.Action.copy_exit)};
    return try client.runAction(a.alloc, a.sock_path, t, &payload);
}
fn runPaneSearchNext(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else a.default_target;
    const payload = [_]u8{@intFromEnum(protocol.Action.copy_search_next)};
    return try client.runAction(a.alloc, a.sock_path, t, &payload);
}
fn runPaneSearchPrev(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else a.default_target;
    const payload = [_]u8{@intFromEnum(protocol.Action.copy_search_prev)};
    return try client.runAction(a.alloc, a.sock_path, t, &payload);
}
fn runWindowRespawn(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else a.default_target;
    const payload = [_]u8{@intFromEnum(protocol.Action.respawn_window)};
    return try client.runAction(a.alloc, a.sock_path, t, &payload);
}
fn runWindowMonitor(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const kind = if (ctx.positionals.len > 0) ctx.positionals[0] else "activity";
    const t = if (ctx.positionals.len > 1) ctx.positionals[1] else a.default_target;
    const act: protocol.Action = if (std.mem.eql(u8, kind, "bell")) .toggle_monitor_bell
        else .toggle_monitor_activity;
    const payload = [_]u8{@intFromEnum(act)};
    return try client.runAction(a.alloc, a.sock_path, t, &payload);
}
fn runWindowRemain(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else a.default_target;
    const payload = [_]u8{@intFromEnum(protocol.Action.toggle_remain_on_exit)};
    return try client.runAction(a.alloc, a.sock_path, t, &payload);
}
fn runWindowSync(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else a.default_target;
    const payload = [_]u8{@intFromEnum(protocol.Action.toggle_sync)};
    return try client.runAction(a.alloc, a.sock_path, t, &payload);
}
fn runWindowRotate(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else a.default_target;
    const payload = [_]u8{@intFromEnum(protocol.Action.rotate_panes)};
    return try client.runAction(a.alloc, a.sock_path, t, &payload);
}
fn runPaneZoom(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else a.default_target;
    const payload = [_]u8{@intFromEnum(protocol.Action.zoom_toggle)};
    return try client.runAction(a.alloc, a.sock_path, t, &payload);
}
fn runPaneClear(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else a.default_target;
    const payload = [_]u8{@intFromEnum(protocol.Action.clear_history)};
    return try client.runAction(a.alloc, a.sock_path, t, &payload);
}

fn unknownSession(cmd: *const cli.Command, name: []const u8) anyerror!u8 {
    std.debug.print("climux: unknown command 'session {s}'\n", .{name});
    try cmd.printHelp();
    return 1;
}

fn unknownServer(cmd: *const cli.Command, name: []const u8) anyerror!u8 {
    std.debug.print("climux: unknown command 'server {s}'\n", .{name});
    try cmd.printHelp();
    return 1;
}

fn unknownRoot(cmd: *const cli.Command, name: []const u8) anyerror!u8 {
    std.debug.print("climux: unknown command '{s}'\n", .{name});
    try cmd.printHelp();
    return 1;
}

const session_new = cli.Command{
    .name = "new",
    .about = "Create session",
    .run = runSessionNew,
    .flags = &.{
        .{ .name = "attach", .short = 'a', .kind = .bool, .about = "Attach after creating" },
        .{ .name = "attach-or-create", .short = 'A', .kind = .bool, .about = "Attach if exists, else create and attach" },
        .{ .name = "directory", .short = 'd', .kind = .string, .about = "Start directory" },
        .{ .name = "worktree", .short = 'w', .kind = .string, .about = "Create/use git worktree for branch" },
        .{ .name = "detach-others", .kind = .bool, .about = "Detach other clients when attaching" },
        .{ .name = "readonly", .kind = .bool, .about = "Attach read-only (no input/control)" },
    },
};

const session_list = cli.Command{ .name = "list", .about = "List sessions", .run = runSessionList };
const session_kill = cli.Command{
    .name = "kill",
    .about = "Kill session NAME",
    .run = runSessionKill,
    .flags = &.{
        .{ .name = "clean-worktree", .kind = .bool, .about = "Remove git worktree if clean" },
        .{ .name = "directory", .short = 'd', .kind = .string, .about = "Worktree directory to remove" },
    },
};

fn runSession(ctx: *cli.Context) !u8 {
    _ = ctx;
    std.debug.print("climux: unknown command 'session'\n", .{});
    try session_cmd.printHelp();
    return 1;
}

const session_cmd = cli.Command{
    .name = "session",
    .about = "Manage sessions",
    .run = runSession,
    .on_unknown_command = unknownSession,
    .commands = &.{ &session_new, &session_list, &session_kill, &session_has, &session_rename, &session_name_cmd, &session_group_cmd, &session_detach },
};

const attach_cmd = cli.Command{
    .name = "attach",
    .about = "Attach existing session",
    .run = runAttach,
    .flags = &.{
        .{ .name = "detach-others", .short = 'd', .kind = .bool, .about = "Detach other attached clients" },
        .{ .name = "readonly", .short = 'r', .kind = .bool, .about = "Attach read-only (no input/control)" },
    },
};

const project_cmd = cli.Command{
    .name = "project",
    .about = "Attach/create session for project directory",
    .run = runProject,
    .flags = &.{
        .{ .name = "detach-others", .short = 'd', .kind = .bool, .about = "Detach other attached clients" },
        .{ .name = "readonly", .short = 'r', .kind = .bool, .about = "Attach read-only (no input/control)" },
        .{ .name = "detached", .kind = .bool, .about = "Create/ensure session without attaching" },
    },
};

const server_kill = cli.Command{ .name = "kill", .about = "Stop server", .run = runServerKill };
const server_restart = cli.Command{ .name = "restart", .about = "Restart server", .run = runServerRestart };
const server_restore = cli.Command{ .name = "restore", .about = "Restore persisted sessions", .run = runServerRestore };
const server_reload = cli.Command{ .name = "reload", .about = "Reload config in clients", .run = runServerReload };
const server_path = cli.Command{ .name = "path", .about = "Print socket path", .run = runServerPath };
const server_status = cli.Command{ .name = "status", .about = "Check if server is running", .run = runServerStatus };
const server_info_cmd = cli.Command{ .name = "info", .about = "Show server version, pid and counts", .run = runServerInfo };
const service_install_cmd = cli.Command{ .name = "install", .about = "Install and enable the systemd user service", .run = runServiceInstall };
const service_uninstall_cmd = cli.Command{ .name = "uninstall", .about = "Disable and remove the systemd user service", .run = runServiceUninstall };
const service_status_cmd = cli.Command{ .name = "status", .about = "Show service install and server run state", .run = runServiceStatus };

fn runServiceInstall(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    if (ctx.positionals.len > 0) { std.debug.print("climux: unknown argument '{s}'\n", .{ctx.positionals[0]}); return 1; }
    var exe_buf: [4096]u8 = undefined;
    const exe = pty.selfExePath(&exe_buf) orelse { std.debug.print("climux: service: cannot determine executable path\n", .{}); return 1; };
    return try service.install(a.alloc, a.init.io, a.init.environ_map, exe);
}
fn runServiceUninstall(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    if (ctx.positionals.len > 0) { std.debug.print("climux: unknown argument '{s}'\n", .{ctx.positionals[0]}); return 1; }
    return try service.uninstall(a.alloc, a.init.io, a.init.environ_map);
}
fn runServiceStatus(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    if (ctx.positionals.len > 0) { std.debug.print("climux: unknown argument '{s}'\n", .{ctx.positionals[0]}); return 1; }
    return try service.status(a.alloc, a.init.io, a.init.environ_map, a.sock_path);
}
fn runService(ctx: *cli.Context) !u8 {
    _ = ctx;
    std.debug.print("climux: unknown command 'service'\n", .{});
    try service_cmd.printHelp();
    return 1;
}

fn runServerPath(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    try std.Io.File.stdout().writeStreamingAll(a.init.io, a.sock_path);
    try std.Io.File.stdout().writeStreamingAll(a.init.io, "\n");
    return 0;
}
fn runServerStatus(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const fd = pty.connectUnix(a.sock_path) catch {
        std.debug.print("not running {s}\n", .{a.sock_path});
        return 1;
    };
    pty.closeFd(fd);
    std.debug.print("running {s}\n", .{a.sock_path});
    return 0;
}
fn runServerInfo(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    return try client.runCommand(a.alloc, a.sock_path, .server_info, "");
}
fn runClientList(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    return try client.runCommand(a.alloc, a.sock_path, .list_clients, "");
}
fn runBufferList(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else a.default_target;
    return try client.runCommand(a.alloc, a.sock_path, .list_buffers, t);
}
fn runBufferSave(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    if (ctx.positionals.len == 0) { std.debug.print("climux: buffer save needs PATH [TARGET]\n", .{}); return 1; }
    const t = if (ctx.positionals.len > 1) ctx.positionals[1] else a.default_target;
    return try client.runCommandWithDir(a.alloc, a.sock_path, .save_buffer, t, ctx.positionals[0]);
}
fn runBufferLoad(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    if (ctx.positionals.len == 0) { std.debug.print("climux: buffer load needs PATH [TARGET]\n", .{}); return 1; }
    const t = if (ctx.positionals.len > 1) ctx.positionals[1] else a.default_target;
    return try client.runCommandWithDir(a.alloc, a.sock_path, .load_buffer, t, ctx.positionals[0]);
}
fn runBufferClear(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else a.default_target;
    return try client.runCommand(a.alloc, a.sock_path, .clear_buffer, t);
}
fn runBufferShow(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else a.default_target;
    return try client.runCommand(a.alloc, a.sock_path, .show_buffer, t);
}

fn runLayoutNew(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    if (ctx.positionals.len != 2) {
        std.debug.print("climux: layout new needs NAME SHELL_SCRIPT_PATH\n", .{});
        return 1;
    }
    const name = ctx.positionals[0];
    const script = ctx.positionals[1];
    if (!config.validLayoutName(name)) {
        std.debug.print("climux: layout: invalid name '{s}'\n", .{name});
        return 1;
    }
    if (!config.validLayoutPath(script)) {
        std.debug.print("climux: layout: bad script path\n", .{});
        return 1;
    }
    std.Io.Dir.cwd().access(a.init.io, script, .{}) catch {
        std.debug.print("climux: layout: script not found: {s}\n", .{script});
        return 1;
    };
    config.layoutSet(a.alloc, a.init.io, a.init.environ_map, name, script) catch |e| {
        std.debug.print("climux: layout: {s}\n", .{@errorName(e)});
        return 1;
    };
    return 0;
}

fn runLayoutList(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const content = try config.layoutListContent(a.alloc, a.init.io, a.init.environ_map) orelse return 0;
    defer a.alloc.free(content);
    try std.Io.File.stdout().writeStreamingAll(a.init.io, content);
    return 0;
}
fn runLayoutUse(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    if (ctx.positionals.len != 1) {
        std.debug.print("climux: layout use needs NAME\n", .{});
        return 1;
    }
    const name = ctx.positionals[0];
    const script = config.layoutGet(a.alloc, a.init.io, a.init.environ_map, name) catch |e| {
        std.debug.print("climux: layout: {s}\n", .{@errorName(e)});
        return 1;
    };
    if (script == null) {
        std.debug.print("climux: layout: unknown layout '{s}'\n", .{name});
        return 1;
    }
    defer a.alloc.free(script.?);
    return try config.runHookPath(a.alloc, a.init.io, a.init.environ_map, script.?);
}

fn unknownLayout(cmd: *const cli.Command, name: []const u8) anyerror!u8 {
    std.debug.print("climux: unknown command 'layout {s}'\n", .{name});
    try cmd.printHelp();
    return 1;
}
fn runLayoutGroup(ctx: *cli.Context) !u8 {
    _ = ctx;
    std.debug.print("climux: unknown command 'layout'\n", .{});
    try layout_cmd.printHelp();
    return 1;
}

fn runServer(ctx: *cli.Context) !u8 {
    _ = ctx;
    std.debug.print("climux: unknown command 'server'\n", .{});
    try server_cmd.printHelp();
    return 1;
}

const server_cmd = cli.Command{
    .name = "server",
    .about = "Manage server",
    .run = runServer,
    .on_unknown_command = unknownServer,
    .commands = &.{ &server_kill, &server_restart, &server_restore, &server_reload, &server_path, &server_status, &server_info_cmd },
};

const client_list_cmd = cli.Command{ .name = "list", .about = "List attached clients", .run = runClientList };
fn runClient(ctx: *cli.Context) !u8 { _ = ctx; std.debug.print("climux: unknown command 'client'\n", .{}); try client_cmd.printHelp(); return 1; }
fn unknownClient(cmd: *const cli.Command, name: []const u8) anyerror!u8 { std.debug.print("climux: unknown command 'client {s}'\n", .{name}); try cmd.printHelp(); return 1; }
const client_cmd = cli.Command{ .name = "client", .about = "Manage clients", .run = runClient, .on_unknown_command = unknownClient, .commands = &.{ &client_list_cmd } };

const buffer_list_cmd = cli.Command{ .name = "list", .about = "List paste buffers: buffer list [TARGET]", .run = runBufferList };
const buffer_show_cmd = cli.Command{ .name = "show", .about = "Show paste buffer: buffer show [TARGET]", .run = runBufferShow };
const buffer_save_cmd = cli.Command{ .name = "save", .about = "Save paste buffer: buffer save PATH [TARGET]", .run = runBufferSave };
const buffer_load_cmd = cli.Command{ .name = "load", .about = "Load paste buffer: buffer load PATH [TARGET]", .run = runBufferLoad };
const buffer_clear_cmd = cli.Command{ .name = "clear", .about = "Clear paste buffer: buffer clear [TARGET]", .run = runBufferClear };
fn runBuffer(ctx: *cli.Context) !u8 { _ = ctx; std.debug.print("climux: unknown command 'buffer'\n", .{}); try buffer_cmd.printHelp(); return 1; }
fn unknownBuffer(cmd: *const cli.Command, name: []const u8) anyerror!u8 { std.debug.print("climux: unknown command 'buffer {s}'\n", .{name}); try cmd.printHelp(); return 1; }
const buffer_cmd = cli.Command{ .name = "buffer", .about = "Manage paste buffers", .run = runBuffer, .on_unknown_command = unknownBuffer, .commands = &.{ &buffer_list_cmd, &buffer_show_cmd, &buffer_save_cmd, &buffer_load_cmd, &buffer_clear_cmd } };

const layout_new = cli.Command{ .name = "new", .about = "Register layout: layout new NAME SHELL_SCRIPT_PATH", .run = runLayoutNew };
const layout_use = cli.Command{ .name = "use", .about = "Apply layout: layout use NAME", .run = runLayoutUse };
const layout_list = cli.Command{ .name = "list", .about = "List registered layouts", .run = runLayoutList };
const layout_cmd = cli.Command{
    .name = "layout",
    .about = "Manage layouts",
    .run = runLayoutGroup,
    .on_unknown_command = unknownLayout,
    .commands = &.{ &layout_new, &layout_use, &layout_list },
};

const version_cmd = cli.Command{ .name = "version", .about = "Print version", .run = runVersion };
const doctor_cmd = cli.Command{ .name = "doctor", .about = "Print diagnostics (use --bundle PATH to export)", .run = runDoctor };
const config_migrate_cmd = cli.Command{ .name = "migrate", .about = "Migrate config (dry-run diff + backup): config migrate [--dry-run]", .run = runConfigMigrate };
fn unknownConfig(cmd: *const cli.Command, name: []const u8) anyerror!u8 { std.debug.print("climux: unknown command 'config {s}'\n", .{name}); try cmd.printHelp(); return 1; }
const config_cmd = cli.Command{ .name = "config", .about = "Config management", .run = runConfig, .on_unknown_command = unknownConfig, .commands = &.{ &config_migrate_cmd } };
const run_shell_cmd = cli.Command{ .name = "run-shell", .about = "Run a shell command: run-shell CMD...", .run = runShell };
const list_commands_cmd = cli.Command{ .name = "list-commands", .about = "Print all commands", .run = runListCommands };
const completion_cmd = cli.Command{ .name = "completion", .about = "Print a shell completion script: completion bash|zsh", .run = runCompletion };
const wait_for_cmd = cli.Command{ .name = "wait-for", .about = "Wait for a channel: wait-for NAME [lock|unlock]", .run = runWaitFor };
const if_shell_cmd = cli.Command{ .name = "if-shell", .about = "Run a command if a shell condition holds: if-shell COND THEN [ELSE]", .run = runIfShell };
const source_file_top_cmd = cli.Command{ .name = "source-file", .about = "Load a config file: source-file PATH", .run = runSourceFile };
const set_alias_cmd = cli.Command{ .name = "set", .about = "Set a config key: set KEY VALUE", .run = runSetAlias };
const show_alias_cmd = cli.Command{ .name = "show", .about = "Show config: show [KEY...]", .run = runShowAlias };
// tmux-style top-level aliases
const kill_server_alias = cli.Command{ .name = "kill-server", .about = "Stop server", .run = runServerKill };
const events_cmd = cli.Command{ .name = "events", .about = "Stream server events as JSON lines", .run = runEvents };
const ls_alias = cli.Command{ .name = "ls", .about = "List sessions", .run = runSessionList };
const list_sessions_alias = cli.Command{ .name = "list-sessions", .about = "List sessions", .run = runSessionList };
const detach_client_alias = cli.Command{ .name = "detach-client", .about = "Detach attached clients", .run = runSessionDetach };

const session_has = cli.Command{ .name = "has", .about = "Exit 0 if session exists", .run = runSessionHas };
const session_rename = cli.Command{ .name = "rename", .about = "Rename session: session rename OLD NEW", .run = runSessionRename };
const session_name_cmd = cli.Command{ .name = "name", .about = "Print session name: session name [TARGET]", .run = runSessionName };
const session_group_cmd = cli.Command{ .name = "group", .about = "Set/clear a session group: session group NAME [GROUP]", .run = runSessionGroup };
const session_detach = cli.Command{ .name = "detach", .about = "Detach attached clients: session detach [TARGET]", .run = runSessionDetach };

fn unknownWindow(cmd: *const cli.Command, name: []const u8) anyerror!u8 {
    std.debug.print("climux: unknown command 'window {s}'\n", .{name});
    try cmd.printHelp();
    return 1;
}
fn unknownPane(cmd: *const cli.Command, name: []const u8) anyerror!u8 {
    std.debug.print("climux: unknown command 'pane {s}'\n", .{name});
    try cmd.printHelp();
    return 1;
}
fn runWindow(ctx: *cli.Context) !u8 { _ = ctx; std.debug.print("climux: unknown command 'window'\n", .{}); try window_cmd.printHelp(); return 1; }
fn runPane(ctx: *cli.Context) !u8 { _ = ctx; std.debug.print("climux: unknown command 'pane'\n", .{}); try pane_cmd.printHelp(); return 1; }

const window_new = cli.Command{ .name = "new", .about = "Create window: window new [-n NAME] [-c DIR] [-t TARGET] [SESSION]", .run = runWindowNew };
const window_list = cli.Command{ .name = "list", .about = "List windows: window list [SESSION]", .run = runWindowList };
const window_kill = cli.Command{ .name = "kill", .about = "Kill window: window kill [TARGET]", .run = runWindowKill };
const window_select = cli.Command{ .name = "select", .about = "Select window: window select [TARGET]", .run = runWindowSelect };
const window_id = cli.Command{ .name = "id", .about = "Print active window index: window id [TARGET]", .run = runWindowId };
const window_name_cmd = cli.Command{ .name = "name", .about = "Print active window name: window name [TARGET]", .run = runWindowName };
const window_rename = cli.Command{ .name = "rename", .about = "Rename window: window rename TARGET [NEW-NAME]", .run = runWindowRename };
const window_next = cli.Command{ .name = "next", .about = "Next window: window next [SESSION]", .run = runWindowNext };
const window_prev = cli.Command{ .name = "prev", .about = "Previous window: window prev [SESSION]", .run = runWindowPrev };
const window_last = cli.Command{ .name = "last", .about = "Select last window: window last [SESSION]", .run = runWindowLast };
const window_respawn = cli.Command{ .name = "respawn", .about = "Respawn window panes: window respawn [TARGET]", .run = runWindowRespawn };
const window_monitor = cli.Command{ .name = "monitor", .about = "Toggle monitor flag: window monitor <activity|bell> [TARGET]", .run = runWindowMonitor };
const window_remain = cli.Command{ .name = "remain", .about = "Cycle remain-on-exit mode (off/on/failed): window remain [TARGET]", .run = runWindowRemain };
const window_sync = cli.Command{ .name = "sync", .about = "Toggle synchronize-panes: window sync [TARGET]", .run = runWindowSync };
const window_rotate = cli.Command{ .name = "rotate", .about = "Rotate panes: window rotate [TARGET]", .run = runWindowRotate };
const window_layout = cli.Command{ .name = "layout", .about = "Select layout: window layout NAME [TARGET] (tiled|even-h|even-v|main-h|main-v|next|<layout-string>)", .run = runLayoutSelect };
const window_move = cli.Command{ .name = "move", .about = "Move active window to session: window move DST-SESSION [SRC-TARGET]", .run = runWindowMove };
const window_swap = cli.Command{ .name = "swap", .about = "Swap windows: window swap INDEX [TARGET] or window swap A B [TARGET]", .run = runWindowSwap };

const pane_last = cli.Command{ .name = "last", .about = "Select last pane: pane last [TARGET]", .run = runPaneLast };
const pane_zoom = cli.Command{ .name = "zoom", .about = "Toggle pane zoom: pane zoom [TARGET]", .run = runPaneZoom };
const pane_clear = cli.Command{ .name = "clear", .about = "Clear pane history: pane clear [TARGET]", .run = runPaneClear };
const pane_copy_mode = cli.Command{ .name = "copy-mode", .about = "Enter copy mode: pane copy-mode [TARGET]", .run = runPaneCopyMode };
const pane_paste = cli.Command{ .name = "paste", .about = "Paste last copy buffer: pane paste [TARGET]", .run = runPanePaste };
const pane_copy_exit = cli.Command{ .name = "copy-exit", .about = "Exit copy mode: pane copy-exit [TARGET]", .run = runPaneCopyExit };
const pane_search_next = cli.Command{ .name = "search-next", .about = "Repeat last copy-mode search: pane search-next [TARGET]", .run = runPaneSearchNext };
const pane_search_prev = cli.Command{ .name = "search-prev", .about = "Repeat last copy-mode search backward: pane search-prev [TARGET]", .run = runPaneSearchPrev };

const pane_swap = cli.Command{ .name = "swap", .about = "Swap pane: pane swap [-U|-D] [TARGET]", .run = runPaneSwap };
const pane_resize = cli.Command{ .name = "resize", .about = "Resize pane: pane resize [-L|-R|-U|-D|-Z] [PCT] [TARGET]", .run = runPaneResize };
const pane_split = cli.Command{ .name = "split", .about = "Split pane: pane split [-h|-v] [-b] [-f] [-p PCT] [-c DIR] [-t TARGET] [TARGET]", .run = runPaneSplit };
const pane_break = cli.Command{ .name = "break", .about = "Break pane to window: pane break [TARGET]", .run = runPaneBreak };
const pane_join = cli.Command{ .name = "join", .about = "Join pane into target window: pane join -t DST [SRC]", .run = runPaneJoin };
const pane_pipe = cli.Command{ .name = "pipe", .about = "Pipe pane output to file: pane pipe [-t TARGET] [PATH] (empty stops)", .run = runPanePipe };
const pane_respawn = cli.Command{ .name = "respawn", .about = "Respawn pane: pane respawn [TARGET]", .run = runPaneRespawn };

const pane_list = cli.Command{ .name = "list", .about = "List panes: pane list [TARGET]", .run = runPaneList };
const pane_kill = cli.Command{ .name = "kill", .about = "Kill pane: pane kill [TARGET]", .run = runPaneKill };
const pane_select = cli.Command{ .name = "select", .about = "Select pane: pane select [TARGET]", .run = runPaneSelect };
const pane_send = cli.Command{ .name = "send", .about = "Send text: pane send [-t TARGET] TEXT...", .run = runPaneSend };
const pane_capture = cli.Command{ .name = "capture", .about = "Capture pane text: pane capture [TARGET]", .run = runPaneCapture };
const pane_id = cli.Command{ .name = "id", .about = "Print active pane id: pane id [TARGET]", .run = runPaneId };
const pane_wait_idle = cli.Command{ .name = "wait-idle", .about = "Wait for pane output to settle: pane wait-idle [--timeout MS] [TARGET]", .run = runPaneWaitIdle };
const pane_title = cli.Command{ .name = "title", .about = "Print active pane title: pane title [TARGET]", .run = runPaneTitle };
const pane_rename = cli.Command{ .name = "rename", .about = "Rename pane: pane rename TARGET [NEW-NAME]", .run = runPaneRename };
const pane_path = cli.Command{ .name = "path", .about = "Print active pane path: pane path [TARGET]", .run = runPanePath };
const pane_pid = cli.Command{ .name = "pid", .about = "Print active pane pid: pane pid [TARGET]", .run = runPanePid };

const window_cmd = cli.Command{ .name = "window", .about = "Manage windows", .run = runWindow, .on_unknown_command = unknownWindow, .commands = &.{ &window_new, &window_list, &window_kill, &window_select, &window_id, &window_name_cmd, &window_rename, &window_next, &window_prev, &window_last, &window_respawn, &window_monitor, &window_remain, &window_sync, &window_rotate, &window_layout, &window_move, &window_swap } };
const pane_cmd = cli.Command{ .name = "pane", .about = "Manage panes", .run = runPane, .on_unknown_command = unknownPane, .commands = &.{ &pane_list, &pane_kill, &pane_select, &pane_send, &pane_capture, &pane_id, &pane_title, &pane_rename, &pane_path, &pane_pid, &pane_swap, &pane_resize, &pane_split, &pane_break, &pane_join, &pane_pipe, &pane_respawn, &pane_last, &pane_zoom, &pane_clear, &pane_copy_mode, &pane_paste, &pane_copy_exit, &pane_search_next, &pane_search_prev, &pane_wait_idle } };

const service_cmd = cli.Command{
    .name = "service",
    .about = "Manage systemd user service",
    .run = runService,
    .on_unknown_command = unknownService,
    .commands = &.{ &service_install_cmd, &service_uninstall_cmd, &service_status_cmd },
};

fn unknownService(cmd: *const cli.Command, name: []const u8) anyerror!u8 { std.debug.print("climux: unknown command 'service {s}'\n", .{name}); try cmd.printHelp(); return 1; }

const root = cli.Command{
    .name = "climux",
    .about = "Terminal multiplexer",
    .run = runDefault,
    .on_unknown_command = unknownRoot,
    .commands = &.{ &session_cmd, &attach_cmd, &project_cmd, &window_cmd, &pane_cmd, &client_cmd, &buffer_cmd, &server_cmd, &layout_cmd, &version_cmd, &doctor_cmd, &config_cmd, &run_shell_cmd, &list_commands_cmd, &completion_cmd, &wait_for_cmd, &if_shell_cmd, &source_file_top_cmd, &set_alias_cmd, &show_alias_cmd, &kill_server_alias, &ls_alias, &list_sessions_alias, &detach_client_alias, &events_cmd, &service_cmd },
};
