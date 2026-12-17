//! climux entry: argv dispatch to attached client, one-shot commands,
//! or the foreground `server start` daemon. One binary, three roles (plan Option B).
const std = @import("std");
const protocol = @import("protocol.zig");
const config = @import("config.zig");
const state_mod = @import("state.zig");
const pty = @import("pty.zig");
const server_mod = @import("server.zig");
const client = @import("client.zig");
const cli = @import("args");

const version = @import("build_options").version;

const App = struct {
    init: std.process.Init,
    alloc: std.mem.Allocator,
    sock_path: []const u8 = "",
    cfg: config.Config = .{},
};

fn getApp(ctx: *cli.Context) *App {
    return @ptrCast(@alignCast(ctx.userdata.?));
}

pub fn main(init: std.process.Init) void {
    pty.ignoreSigpipe(); // Darwin has no MSG_NOSIGNAL; a closed peer must not kill us
    const alloc = init.gpa;
    var it = std.process.Args.Iterator.init(init.minimal.args);
    _ = it.next() orelse "climux";
    var raw = std.ArrayList([]const u8).empty;
    defer raw.deinit(alloc);
    while (it.next()) |a| raw.append(alloc, a) catch oom();
    if (raw.items.len == 1 and (std.mem.eql(u8, raw.items[0], "--version") or std.mem.eql(u8, raw.items[0], "-V") or std.mem.eql(u8, raw.items[0], "-v"))) {
        std.debug.print("{s}\n", .{version});
        std.process.exit(0);
    }

    // Global socket options (-L name, -S path) before command; tmux-style.
    var socket_name: ?[]const u8 = null;
    var socket_path_opt: ?[]const u8 = null;
    var args = std.ArrayList([]const u8).empty;
    defer args.deinit(alloc);
    {
        var i: usize = 0;
        while (i < raw.items.len) {
            const a = raw.items[i];
            if (std.mem.eql(u8, a, "-L")) {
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
            if (std.mem.eql(u8, a, "-S")) {
                if (i + 1 >= raw.items.len) {
                    std.debug.print("climux: -S needs a socket path\n", .{});
                    std.process.exit(1);
                }
                socket_path_opt = raw.items[i + 1];
                i += 2;
                continue;
            }
            args.append(alloc, a) catch oom();
            i += 1;
        }
    }
    // workaround: climux/args recognizes "help" positional but not -h/--help as help-request.
    for (args.items) |*a| {
        if (std.mem.eql(u8, a.*, "-h") or std.mem.eql(u8, a.*, "--help")) a.* = "help";
    }
    const items = args.items;

    // config-like commands: edit/show config file. Never touch socket/server.
    if (items.len > 0 and std.mem.eql(u8, items[0], "config")) {
        const code = config.runCommand(init.arena.allocator(), init.io, init.environ_map, items[1..]) catch |e| die(e);
        if (code != 0) std.process.exit(code);
        return;
    }

    if (items.len > 0 and (std.mem.eql(u8, items[0], "version"))) {
        if (items.len > 1) {
            std.debug.print("climux: unknown argument '{s}'\n", .{items[1]});
            std.process.exit(1);
        }
        std.Io.File.stdout().writeStreamingAll(init.io, version ++ "\n") catch |e| die(e);
        return;
    }

    // server start: foreground daemon in-process (no ensureServer).
    if (items.len >= 2 and std.mem.eql(u8, items[0], "server") and std.mem.eql(u8, items[1], "start")) {
        if (items.len > 2) {
            std.debug.print("climux: unknown argument '{s}'\n", .{items[2]});
            std.process.exit(1);
        }
        const arena_alloc = init.arena.allocator();
        const file_cfg = config.read(arena_alloc, init.io, init.environ_map); // values only, no hook
        const shell = if (!std.mem.eql(u8, file_cfg.shell, "/bin/bash")) file_cfg.shell else shellFromEnv(init.environ_map);
        const sock = pty.socketPathNamed(arena_alloc, socket_name, socket_path_opt) catch |e| die(e);
        const state_path = (state_mod.path(arena_alloc, init.environ_map) catch |e| die(e)) orelse "";
        var extra_env = std.ArrayList(pty.EnvEntry).empty;
        for (file_cfg.env) |e| extra_env.append(arena_alloc, .{ .name = e.name, .value = e.value }) catch oom();
        var srv = server_mod.Server{ .alloc = arena_alloc, .shell = shell, .extra_env = extra_env.items, .state_path = state_path, .io = init.io };
        srv.runSocket(sock) catch |e| die(e);
        return;
    }

    const wants_help = blk: {
        for (items) |a| if (std.mem.eql(u8, a, "help") or std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) break :blk true;
        break :blk false;
    };

    const sock_path = if (wants_help) "" else pty.socketPathNamed(alloc, socket_name, socket_path_opt) catch |e| die(e);
    defer if (!wants_help) alloc.free(sock_path);
    var cfg: config.Config = .{};
    if (!wants_help) {
        client.ensureServer(alloc, sock_path) catch |e| die(e);
        if (init.environ_map.get("CLIMUX_HOOK") == null) {
            cfg = config.load(init.arena.allocator(), init.io, init.environ_map); // hook: server is up
        }
    }
    var app: App = .{ .init = init, .alloc = alloc, .sock_path = if (wants_help) &.{} else sock_path, .cfg = cfg };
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

fn oom() noreturn {
    std.debug.print("climux: out of memory\n", .{});
    std.process.exit(1);
}

fn die(e: anyerror) noreturn {
    std.debug.print("climux: {s}\n", .{@errorName(e)});
    std.process.exit(1);
}

fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    for (name) |b| if (b < 0x21 or b == 0x7f) return false;
    return true;
}

fn runAttachLoop(a: *App, name: []const u8, detach_others: bool, readonly: bool) !u8 {
    var target_owned: ?[]u8 = null;
    defer if (target_owned) |s| a.alloc.free(s);
    var target: []const u8 = name;
    while (true) {
        var switch_to: ?[]u8 = null;
        const code = try client.runAttach(a.init.io, a.alloc, a.sock_path, target, a.cfg, detach_others, readonly, &switch_to);
        if (switch_to) |s| {
            if (target_owned) |old| a.alloc.free(old);
            target_owned = s;
            target = s;
            continue;
        }
        return code;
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

fn runAttach(ctx: *cli.Context) !u8 {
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
    const dir = ctx.flag("directory") orelse "";
    const dir_arg: []const u8 = if (dir.len == 0) "" else (std.Io.Dir.cwd().realPathFileAlloc(a.init.io, dir, a.alloc) catch |e| {
        std.debug.print("climux: bad directory '{s}': {s}\n", .{ dir, @errorName(e) });
        return 1;
    });
    const rc = try client.runCommandWithDir(a.alloc, a.sock_path, .new_session, n, dir_arg);
    if (rc != 0) return rc;
    const attach = ctx.flagBool("attach") or ctx.flagBool("attach-or-create");
    if (attach) return try runAttachLoop(a, n, ctx.flagBool("detach-others"), ctx.flagBool("readonly"));
    return 0;
}

fn runSessionList(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    if (ctx.positionals.len > 0) {
        std.debug.print("climux: unknown argument '{s}'\n", .{ctx.positionals[0]});
        return 1;
    }
    return try client.runCommand(a.alloc, a.sock_path, .list_sessions, "");
}

fn runSessionClients(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    if (ctx.positionals.len > 0) {
        std.debug.print("climux: unknown argument '{s}'\n", .{ctx.positionals[0]});
        return 1;
    }
    return try client.runCommand(a.alloc, a.sock_path, .list_clients, "");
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
    return try client.runCommand(a.alloc, a.sock_path, .kill_session, ctx.positionals[0]);
}

fn runServerKill(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    if (ctx.positionals.len > 0) {
        std.debug.print("climux: unknown argument '{s}'\n", .{ctx.positionals[0]});
        return 1;
    }
    return try client.runCommand(a.alloc, a.sock_path, .kill_server, "");
}

fn runSessionHas(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    if (ctx.positionals.len != 1) { std.debug.print("climux: session has needs NAME\n", .{}); return 1; }
    return try client.runCommand(a.alloc, a.sock_path, .has_session, ctx.positionals[0]);
}
fn runSessionRename(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    if (ctx.positionals.len != 2) { std.debug.print("climux: session rename needs OLD NEW\n", .{}); return 1; }
    return try client.runCommandWithDir(a.alloc, a.sock_path, .rename_session, ctx.positionals[0], ctx.positionals[1]);
}

fn runSessionDisplay(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else "default";
    const msg = if (ctx.positionals.len > 1) ctx.positionals[1] else "";
    return try client.runCommandWithDir(a.alloc, a.sock_path, .display_message, t, msg);
}
fn runSessionName(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else "default";
    return try client.runCommandWithDir(a.alloc, a.sock_path, .display_message, t, "#{session_name}");
}
fn runSessionBuffer(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else "default";
    return try client.runCommand(a.alloc, a.sock_path, .show_buffer, t);
}
fn runSessionBufferClear(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else "default";
    return try client.runCommand(a.alloc, a.sock_path, .clear_buffer, t);
}
fn runSessionDetach(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else "default";
    return try client.runCommand(a.alloc, a.sock_path, .detach_session, t);
}
fn runSessionBufferSet(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    if (ctx.positionals.len < 1) { std.debug.print("climux: session buffer-set needs TEXT [TARGET]\n", .{}); return 1; }
    const text = ctx.positionals[0];
    const t = if (ctx.positionals.len > 1) ctx.positionals[1] else "default";
    return try client.runCommandWithDir(a.alloc, a.sock_path, .set_buffer, t, text);
}
fn runWindowList(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else "default";
    return try client.runCommand(a.alloc, a.sock_path, .list_windows, t);
}
fn runWindowNew(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    var t: []const u8 = "default";
    var cwd: []const u8 = "";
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
    if (wname.len > 0) {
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
    if (ctx.positionals.len != 1) { std.debug.print("climux: window kill needs TARGET\n", .{}); return 1; }
    return try client.runCommand(a.alloc, a.sock_path, .kill_window, ctx.positionals[0]);
}
fn runWindowId(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else "default";
    return try client.runCommandWithDir(a.alloc, a.sock_path, .display_message, t, "#{window_index}");
}
fn runWindowName(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else "default";
    return try client.runCommandWithDir(a.alloc, a.sock_path, .display_message, t, "#{window_name}");
}
fn runWindowSelect(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    if (ctx.positionals.len != 1) { std.debug.print("climux: window select needs TARGET\n", .{}); return 1; }
    return try client.runCommand(a.alloc, a.sock_path, .select_window, ctx.positionals[0]);
}
fn runWindowRename(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    if (ctx.positionals.len < 1 or ctx.positionals.len > 2) { std.debug.print("climux: window rename needs TARGET [NEW-NAME]\n", .{}); return 1; }
    const new_name = if (ctx.positionals.len == 2) ctx.positionals[1] else "";
    return try client.runCommandWithDir(a.alloc, a.sock_path, .rename_window, ctx.positionals[0], new_name);
}
fn runWindowNext(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else "default";
    return try client.runCommand(a.alloc, a.sock_path, .next_window, t);
}
fn runWindowPrev(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else "default";
    return try client.runCommand(a.alloc, a.sock_path, .prev_window, t);
}
fn runPaneList(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else "default";
    return try client.runCommand(a.alloc, a.sock_path, .list_panes, t);
}
fn runPaneKill(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    if (ctx.positionals.len != 1) { std.debug.print("climux: pane kill needs TARGET\n", .{}); return 1; }
    return try client.runCommand(a.alloc, a.sock_path, .kill_pane, ctx.positionals[0]);
}
fn runPaneSelect(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    if (ctx.positionals.len != 1) { std.debug.print("climux: pane select needs TARGET\n", .{}); return 1; }
    return try client.runCommand(a.alloc, a.sock_path, .select_pane, ctx.positionals[0]);
}
fn runPaneSend(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    if (ctx.positionals.len < 2) { std.debug.print("climux: pane send needs TARGET TEXT...\n", .{}); return 1; }
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(a.alloc);
    for (ctx.positionals[1..], 0..) |p, i| { if (i > 0) try buf.append(a.alloc, ' '); try buf.appendSlice(a.alloc, p); }
    return try client.runCommandWithDir(a.alloc, a.sock_path, .send_keys, ctx.positionals[0], buf.items);
}
fn runPaneCapture(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else "default";
    return try client.runCommand(a.alloc, a.sock_path, .capture_pane, t);
}
fn runPaneId(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else "default";
    return try client.runCommandWithDir(a.alloc, a.sock_path, .display_message, t, "#{pane_id}");
}
fn runPaneTitle(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else "default";
    return try client.runCommandWithDir(a.alloc, a.sock_path, .display_message, t, "#{pane_title}");
}
fn runPanePath(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else "default";
    return try client.runCommandWithDir(a.alloc, a.sock_path, .display_message, t, "#{pane_current_path}");
}
fn runPanePid(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else "default";
    return try client.runCommandWithDir(a.alloc, a.sock_path, .display_message, t, "#{pane_pid}");
}
fn runPaneSwap(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    var t: []const u8 = "default";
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
    var t: []const u8 = "default";
    var dir: u8 = 3;
    var pct: u8 = 5;
    var zoom = false;
    var i: usize = 0;
    const pos = ctx.positionals;
    while (i < pos.len) : (i += 1) {
        const p = pos[i];
        if (std.mem.eql(u8, p, "-L")) dir = 0
        else if (std.mem.eql(u8, p, "-D")) dir = 1
        else if (std.mem.eql(u8, p, "-U")) dir = 2
        else if (std.mem.eql(u8, p, "-R")) dir = 3
        else if (std.mem.eql(u8, p, "-Z")) { zoom = true; }
        else if ((std.mem.eql(u8, p, "-t")) and i + 1 < pos.len) { i += 1; t = pos[i]; }
        else if (p.len > 0 and p[0] != '-') {
            // could be target or percent
            if (std.fmt.parseInt(u8, p, 10)) |v| { pct = v; } else |_| { t = p; }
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
    var t: []const u8 = "default";
    var vertical = true;
    var before = false;
    var full = false;
    var pct: u8 = 0;
    var cwd: ?[]const u8 = null;
    var i: usize = 0;
    const pos = ctx.positionals;
    while (i < pos.len) : (i += 1) {
        const p = pos[i];
        if (std.mem.eql(u8, p, "-v")) { vertical = false; }
        else if (std.mem.eql(u8, p, "-h")) { vertical = true; }
        else if (std.mem.eql(u8, p, "-b")) { before = true; }
        else if (std.mem.eql(u8, p, "-f")) { full = true; }
        else if (std.mem.eql(u8, p, "-p") and i + 1 < pos.len) { i += 1; pct = std.fmt.parseInt(u8, pos[i], 10) catch 0; }
        else if (std.mem.eql(u8, p, "-c") and i + 1 < pos.len) { i += 1; cwd = pos[i]; }
        else if (std.mem.eql(u8, p, "-t") and i + 1 < pos.len) { i += 1; t = pos[i]; }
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
    if (cwd) |c| try buf.appendSlice(a.alloc, c);
    return try client.runAction(a.alloc, a.sock_path, t, buf.items);
}
fn runPaneBreak(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else "default";
    const payload = [_]u8{@intFromEnum(protocol.Action.break_pane)};
    return try client.runAction(a.alloc, a.sock_path, t, &payload);
}
fn runPaneRespawn(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else "default";
    const payload = [_]u8{@intFromEnum(protocol.Action.respawn_pane)};
    return try client.runAction(a.alloc, a.sock_path, t, &payload);
}
fn runLayout(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const name = if (ctx.positionals.len > 0) ctx.positionals[0] else "tiled";
    const t = if (ctx.positionals.len > 1) ctx.positionals[1] else "default";
    if (std.mem.eql(u8, name, "next")) {
        const payload = [_]u8{@intFromEnum(protocol.Action.layout_next)};
        return try client.runAction(a.alloc, a.sock_path, t, &payload);
    }
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(a.alloc);
    try buf.append(a.alloc, @intFromEnum(protocol.Action.select_layout));
    try buf.appendSlice(a.alloc, name);
    return try client.runAction(a.alloc, a.sock_path, t, buf.items);
}
fn runPopup(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    var w: u16 = 0; var h: u16 = 0; var px: u16 = 0; var py: u16 = 0; var style: u8 = 0;
    var t: []const u8 = "default";
    var i: usize = 0;
    const pos = ctx.positionals;
    while (i < pos.len) : (i += 1) {
        const p = pos[i];
        if ((std.mem.eql(u8, p, "-w") or std.mem.eql(u8, p, "-h") or std.mem.eql(u8, p, "-x") or std.mem.eql(u8, p, "-y")) and i + 1 < pos.len) {
            i += 1;
            const v = std.fmt.parseInt(u16, pos[i], 10) catch 0;
            if (std.mem.eql(u8, p, "-w")) w = v else if (std.mem.eql(u8, p, "-h")) h = v else if (std.mem.eql(u8, p, "-x")) px = v else py = v;
        } else if (std.mem.eql(u8, p, "-t") and i + 1 < pos.len) { i += 1; t = pos[i]; }
        else if (std.mem.eql(u8, p, "-B")) { style = 2; }
    }
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(a.alloc);
    try buf.append(a.alloc, @intFromEnum(protocol.Action.display_popup));
    var tmp2: [2]u8 = undefined;
    std.mem.writeInt(u16, &tmp2, w, .little); try buf.appendSlice(a.alloc, &tmp2);
    std.mem.writeInt(u16, &tmp2, h, .little); try buf.appendSlice(a.alloc, &tmp2);
    std.mem.writeInt(u16, &tmp2, px, .little); try buf.appendSlice(a.alloc, &tmp2);
    std.mem.writeInt(u16, &tmp2, py, .little); try buf.appendSlice(a.alloc, &tmp2);
    try buf.append(a.alloc, style);
    return try client.runAction(a.alloc, a.sock_path, t, buf.items);
}
fn runWindowLast(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else "default";
    const payload = [_]u8{@intFromEnum(protocol.Action.last_window)};
    return try client.runAction(a.alloc, a.sock_path, t, &payload);
}
fn runWindowMove(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    if (ctx.positionals.len < 1) { std.debug.print("climux: window move needs DST-SESSION [SRC-TARGET]\n", .{}); return 1; }
    const dst = ctx.positionals[0];
    const src = if (ctx.positionals.len > 1) ctx.positionals[1] else "default";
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
            const t = if (ctx.positionals.len > 2) ctx.positionals[2] else "default";
            return try client.runAction(a.alloc, a.sock_path, t, buf.items);
        } else |_| {}
    }
    const t = if (ctx.positionals.len > 1) ctx.positionals[1] else "default";
    return try client.runAction(a.alloc, a.sock_path, t, buf.items);
}
fn runPaneLast(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else "default";
    const payload = [_]u8{@intFromEnum(protocol.Action.last_pane)};
    return try client.runAction(a.alloc, a.sock_path, t, &payload);
}
fn runPaneCopyMode(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else "default";
    const payload = [_]u8{@intFromEnum(protocol.Action.copy_mode)};
    return try client.runAction(a.alloc, a.sock_path, t, &payload);
}
fn runPanePaste(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else "default";
    const payload = [_]u8{@intFromEnum(protocol.Action.paste_buffer)};
    return try client.runAction(a.alloc, a.sock_path, t, &payload);
}
fn runPaneCopyExit(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else "default";
    const payload = [_]u8{@intFromEnum(protocol.Action.copy_exit)};
    return try client.runAction(a.alloc, a.sock_path, t, &payload);
}
fn runPaneSearchNext(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else "default";
    const payload = [_]u8{@intFromEnum(protocol.Action.copy_search_next)};
    return try client.runAction(a.alloc, a.sock_path, t, &payload);
}
fn runPaneSearchPrev(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else "default";
    const payload = [_]u8{@intFromEnum(protocol.Action.copy_search_prev)};
    return try client.runAction(a.alloc, a.sock_path, t, &payload);
}
fn runWindowRespawn(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else "default";
    const payload = [_]u8{@intFromEnum(protocol.Action.respawn_window)};
    return try client.runAction(a.alloc, a.sock_path, t, &payload);
}
fn runWindowMonitor(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const kind = if (ctx.positionals.len > 0) ctx.positionals[0] else "activity";
    const t = if (ctx.positionals.len > 1) ctx.positionals[1] else "default";
    const act: protocol.Action = if (std.mem.eql(u8, kind, "bell")) .toggle_monitor_bell
        else if (std.mem.eql(u8, kind, "silence")) .toggle_monitor_silence
        else .toggle_monitor_activity;
    const payload = [_]u8{@intFromEnum(act)};
    return try client.runAction(a.alloc, a.sock_path, t, &payload);
}
fn runWindowRemain(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else "default";
    const payload = [_]u8{@intFromEnum(protocol.Action.toggle_remain_on_exit)};
    return try client.runAction(a.alloc, a.sock_path, t, &payload);
}
fn runWindowSync(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else "default";
    const payload = [_]u8{@intFromEnum(protocol.Action.toggle_sync)};
    return try client.runAction(a.alloc, a.sock_path, t, &payload);
}
fn runWindowRotate(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else "default";
    const payload = [_]u8{@intFromEnum(protocol.Action.rotate_panes)};
    return try client.runAction(a.alloc, a.sock_path, t, &payload);
}
fn runPaneZoom(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else "default";
    const payload = [_]u8{@intFromEnum(protocol.Action.zoom_toggle)};
    return try client.runAction(a.alloc, a.sock_path, t, &payload);
}
fn runPanePipe(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const path = if (ctx.positionals.len > 0) ctx.positionals[0] else "off";
    const t = if (ctx.positionals.len > 1) ctx.positionals[1] else "default";
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(a.alloc);
    try buf.append(a.alloc, @intFromEnum(protocol.Action.pipe_pane));
    try buf.appendSlice(a.alloc, path);
    return try client.runAction(a.alloc, a.sock_path, t, buf.items);
}
fn runPaneMark(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else "default";
    const payload = [_]u8{@intFromEnum(protocol.Action.mark_pane)};
    return try client.runAction(a.alloc, a.sock_path, t, &payload);
}
fn runPaneSwapMarked(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else "default";
    const payload = [_]u8{@intFromEnum(protocol.Action.swap_marked)};
    return try client.runAction(a.alloc, a.sock_path, t, &payload);
}
fn runPaneJoin(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const idx: u16 = if (ctx.positionals.len > 0) (std.fmt.parseInt(u16, ctx.positionals[0], 10) catch 0) else 0;
    const t = if (ctx.positionals.len > 1) ctx.positionals[1] else "default";
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(a.alloc);
    try buf.append(a.alloc, @intFromEnum(protocol.Action.join_pane));
    var b: [2]u8 = undefined;
    std.mem.writeInt(u16, &b, idx, .little);
    try buf.appendSlice(a.alloc, &b);
    return try client.runAction(a.alloc, a.sock_path, t, buf.items);
}
fn runPaneClear(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else "default";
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
        .{ .name = "detach-others", .kind = .bool, .about = "Detach other clients when attaching" },
        .{ .name = "readonly", .kind = .bool, .about = "Attach read-only (no input/control)" },
    },
};

const session_list = cli.Command{ .name = "list", .about = "List sessions", .run = runSessionList };
const session_kill = cli.Command{ .name = "kill", .about = "Kill session NAME", .run = runSessionKill };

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
    .commands = &.{ &session_new, &session_list, &session_kill, &session_has, &session_rename, &session_display, &session_name_cmd, &session_clients, &session_buffer, &session_buffer_clear, &session_detach, &session_buffer_set },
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

const server_kill = cli.Command{ .name = "kill", .about = "Stop server", .run = runServerKill };
const server_path = cli.Command{ .name = "path", .about = "Print socket path", .run = runServerPath };
const server_status = cli.Command{ .name = "status", .about = "Check if server is running", .run = runServerStatus };

fn runServerPath(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    std.debug.print("{s}\n", .{a.sock_path});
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
    .commands = &.{ &server_kill, &server_path, &server_status },
};

const version_cmd = cli.Command{ .name = "version", .about = "Print version", .run = runVersion };

const session_has = cli.Command{ .name = "has", .about = "Exit 0 if session exists", .run = runSessionHas };
const session_rename = cli.Command{ .name = "rename", .about = "Rename session: session rename OLD NEW", .run = runSessionRename };
const session_display = cli.Command{ .name = "display", .about = "Display message/info: session display [TARGET] [MSG]", .run = runSessionDisplay };
const session_name_cmd = cli.Command{ .name = "name", .about = "Print session name: session name [TARGET]", .run = runSessionName };
const session_clients = cli.Command{ .name = "clients", .about = "List attached clients", .run = runSessionClients };
const session_buffer = cli.Command{ .name = "buffer", .about = "Show last paste buffer: session buffer [TARGET]", .run = runSessionBuffer };
const session_buffer_clear = cli.Command{ .name = "buffer-clear", .about = "Clear last paste buffer: session buffer-clear [TARGET]", .run = runSessionBufferClear };
const session_detach = cli.Command{ .name = "detach", .about = "Detach attached clients: session detach [TARGET]", .run = runSessionDetach };
const session_buffer_set = cli.Command{ .name = "buffer-set", .about = "Set paste buffer: session buffer-set TEXT [TARGET]", .run = runSessionBufferSet };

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
const window_kill = cli.Command{ .name = "kill", .about = "Kill window: window kill TARGET", .run = runWindowKill };
const window_select = cli.Command{ .name = "select", .about = "Select window: window select TARGET", .run = runWindowSelect };
const window_id = cli.Command{ .name = "id", .about = "Print active window index: window id [TARGET]", .run = runWindowId };
const window_name_cmd = cli.Command{ .name = "name", .about = "Print active window name: window name [TARGET]", .run = runWindowName };
const window_rename = cli.Command{ .name = "rename", .about = "Rename window: window rename TARGET [NEW-NAME]", .run = runWindowRename };
const window_next = cli.Command{ .name = "next", .about = "Next window: window next [SESSION]", .run = runWindowNext };
const window_prev = cli.Command{ .name = "prev", .about = "Previous window: window prev [SESSION]", .run = runWindowPrev };
const window_last = cli.Command{ .name = "last", .about = "Select last window: window last [SESSION]", .run = runWindowLast };
const window_respawn = cli.Command{ .name = "respawn", .about = "Respawn window panes: window respawn [TARGET]", .run = runWindowRespawn };
const window_monitor = cli.Command{ .name = "monitor", .about = "Toggle monitor flag: window monitor <activity|bell|silence> [TARGET]", .run = runWindowMonitor };
const window_remain = cli.Command{ .name = "remain", .about = "Cycle remain-on-exit mode (off/on/failed): window remain [TARGET]", .run = runWindowRemain };
const window_sync = cli.Command{ .name = "sync", .about = "Toggle synchronize-panes: window sync [TARGET]", .run = runWindowSync };
const window_rotate = cli.Command{ .name = "rotate", .about = "Rotate panes: window rotate [TARGET]", .run = runWindowRotate };
const window_layout = cli.Command{ .name = "layout", .about = "Select layout: window layout NAME [TARGET] (tiled|even-h|even-v|main-h|main-v|next|<layout-string>)", .run = runLayout };
const window_popup = cli.Command{ .name = "popup", .about = "Toggle popup: window popup [-w N] [-h N] [-x N] [-y N] [-t TARGET]", .run = runPopup };
const window_move = cli.Command{ .name = "move", .about = "Move active window to session: window move DST-SESSION [SRC-TARGET]", .run = runWindowMove };
const window_swap = cli.Command{ .name = "swap", .about = "Swap windows: window swap INDEX [TARGET] or window swap A B [TARGET]", .run = runWindowSwap };

const pane_last = cli.Command{ .name = "last", .about = "Select last pane: pane last [TARGET]", .run = runPaneLast };
const pane_zoom = cli.Command{ .name = "zoom", .about = "Toggle pane zoom: pane zoom [TARGET]", .run = runPaneZoom };
const pane_pipe = cli.Command{ .name = "pipe", .about = "Pipe pane output to file: pane pipe <path|off> [TARGET]", .run = runPanePipe };
const pane_mark = cli.Command{ .name = "mark", .about = "Mark active pane: pane mark [TARGET]", .run = runPaneMark };
const pane_swap_marked = cli.Command{ .name = "swap-marked", .about = "Swap active pane with marked pane: pane swap-marked [TARGET]", .run = runPaneSwapMarked };
const pane_join = cli.Command{ .name = "join", .about = "Join active pane to window index: pane join <WIN-INDEX> [TARGET]", .run = runPaneJoin };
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
const pane_respawn = cli.Command{ .name = "respawn", .about = "Respawn pane: pane respawn [TARGET]", .run = runPaneRespawn };

const pane_list = cli.Command{ .name = "list", .about = "List panes: pane list [TARGET]", .run = runPaneList };
const pane_kill = cli.Command{ .name = "kill", .about = "Kill pane: pane kill TARGET", .run = runPaneKill };
const pane_select = cli.Command{ .name = "select", .about = "Select pane: pane select TARGET", .run = runPaneSelect };
const pane_send = cli.Command{ .name = "send", .about = "Send text: pane send TARGET TEXT...", .run = runPaneSend };
const pane_capture = cli.Command{ .name = "capture", .about = "Capture pane text: pane capture [TARGET]", .run = runPaneCapture };
const pane_id = cli.Command{ .name = "id", .about = "Print active pane id: pane id [TARGET]", .run = runPaneId };
const pane_title = cli.Command{ .name = "title", .about = "Print active pane title: pane title [TARGET]", .run = runPaneTitle };
const pane_path = cli.Command{ .name = "path", .about = "Print active pane path: pane path [TARGET]", .run = runPanePath };
const pane_pid = cli.Command{ .name = "pid", .about = "Print active pane pid: pane pid [TARGET]", .run = runPanePid };

const window_cmd = cli.Command{ .name = "window", .about = "Manage windows", .run = runWindow, .on_unknown_command = unknownWindow, .commands = &.{ &window_new, &window_list, &window_kill, &window_select, &window_id, &window_name_cmd, &window_rename, &window_next, &window_prev, &window_last, &window_respawn, &window_monitor, &window_remain, &window_sync, &window_rotate, &window_layout, &window_popup, &window_move, &window_swap } };
const pane_cmd = cli.Command{ .name = "pane", .about = "Manage panes", .run = runPane, .on_unknown_command = unknownPane, .commands = &.{ &pane_list, &pane_kill, &pane_select, &pane_send, &pane_capture, &pane_id, &pane_title, &pane_path, &pane_pid, &pane_swap, &pane_resize, &pane_split, &pane_break, &pane_respawn, &pane_last, &pane_zoom, &pane_pipe, &pane_mark, &pane_swap_marked, &pane_join, &pane_clear, &pane_copy_mode, &pane_paste, &pane_copy_exit, &pane_search_next, &pane_search_prev } };

const root = cli.Command{
    .name = "climux",
    .about = "Terminal multiplexer",
    .run = runDefault,
    .on_unknown_command = unknownRoot,
    .commands = &.{ &session_cmd, &attach_cmd, &window_cmd, &pane_cmd, &server_cmd, &version_cmd },
};
