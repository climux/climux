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
    if (items.len > 0) {
        const c0 = items[0];
        const is_cfg = std.mem.eql(u8, c0, "config") or std.mem.eql(u8, c0, "bind-key") or std.mem.eql(u8, c0, "unbind-key") or std.mem.eql(u8, c0, "source-file") or std.mem.eql(u8, c0, "set-environment") or std.mem.eql(u8, c0, "setenv") or std.mem.eql(u8, c0, "show-environment") or std.mem.eql(u8, c0, "showenv") or std.mem.eql(u8, c0, "update-environment") or std.mem.eql(u8, c0, "set-option") or std.mem.eql(u8, c0, "set") or std.mem.eql(u8, c0, "setw");
        if (is_cfg) {
            const args2 = if (std.mem.eql(u8, c0, "config")) items[1..] else items;
            const code = config.runCommand(init.arena.allocator(), init.io, init.environ_map, args2) catch |e| die(e);
            if (code != 0) std.process.exit(code);
            return;
        }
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
fn runWindowList(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else "default";
    return try client.runCommand(a.alloc, a.sock_path, .list_windows, t);
}
fn runWindowNew(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    const t = if (ctx.positionals.len > 0) ctx.positionals[0] else "default";
    return try client.runCommand(a.alloc, a.sock_path, .new_window, t);
}
fn runWindowKill(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    if (ctx.positionals.len != 1) { std.debug.print("climux: window kill needs TARGET\n", .{}); return 1; }
    return try client.runCommand(a.alloc, a.sock_path, .kill_window, ctx.positionals[0]);
}
fn runWindowSelect(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    if (ctx.positionals.len != 1) { std.debug.print("climux: window select needs TARGET\n", .{}); return 1; }
    return try client.runCommand(a.alloc, a.sock_path, .select_window, ctx.positionals[0]);
}
fn runWindowRename(ctx: *cli.Context) !u8 {
    const a = getApp(ctx);
    if (ctx.positionals.len != 2) { std.debug.print("climux: window rename needs TARGET NEW-NAME\n", .{}); return 1; }
    return try client.runCommandWithDir(a.alloc, a.sock_path, .rename_window, ctx.positionals[0], ctx.positionals[1]);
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
    .commands = &.{ &session_new, &session_list, &session_kill, &session_has, &session_rename, &session_display },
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
    .commands = &.{ &server_kill },
};

const version_cmd = cli.Command{ .name = "version", .about = "Print version", .run = runVersion };

const session_has = cli.Command{ .name = "has", .about = "Exit 0 if session exists", .run = runSessionHas };
const session_rename = cli.Command{ .name = "rename", .about = "Rename session: session rename OLD NEW", .run = runSessionRename };
const session_display = cli.Command{ .name = "display", .about = "Display message/info: session display [TARGET] [MSG]", .run = runSessionDisplay };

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

const window_new = cli.Command{ .name = "new", .about = "Create window in session (default: default)", .run = runWindowNew };
const window_list = cli.Command{ .name = "list", .about = "List windows: window list [SESSION]", .run = runWindowList };
const window_kill = cli.Command{ .name = "kill", .about = "Kill window: window kill TARGET", .run = runWindowKill };
const window_select = cli.Command{ .name = "select", .about = "Select window: window select TARGET", .run = runWindowSelect };
const window_rename = cli.Command{ .name = "rename", .about = "Rename window: window rename TARGET NEW-NAME", .run = runWindowRename };
const window_next = cli.Command{ .name = "next", .about = "Next window: window next [SESSION]", .run = runWindowNext };
const window_prev = cli.Command{ .name = "prev", .about = "Previous window: window prev [SESSION]", .run = runWindowPrev };

const pane_list = cli.Command{ .name = "list", .about = "List panes: pane list [TARGET]", .run = runPaneList };
const pane_kill = cli.Command{ .name = "kill", .about = "Kill pane: pane kill TARGET", .run = runPaneKill };
const pane_select = cli.Command{ .name = "select", .about = "Select pane: pane select TARGET", .run = runPaneSelect };
const pane_send = cli.Command{ .name = "send", .about = "Send text: pane send TARGET TEXT...", .run = runPaneSend };
const pane_capture = cli.Command{ .name = "capture", .about = "Capture pane text: pane capture [TARGET]", .run = runPaneCapture };

const window_cmd = cli.Command{ .name = "window", .about = "Manage windows", .run = runWindow, .on_unknown_command = unknownWindow, .commands = &.{ &window_new, &window_list, &window_kill, &window_select, &window_rename, &window_next, &window_prev } };
const pane_cmd = cli.Command{ .name = "pane", .about = "Manage panes", .run = runPane, .on_unknown_command = unknownPane, .commands = &.{ &pane_list, &pane_kill, &pane_select, &pane_send, &pane_capture } };

const root = cli.Command{
    .name = "climux",
    .about = "Terminal multiplexer",
    .run = runDefault,
    .on_unknown_command = unknownRoot,
    .commands = &.{ &session_cmd, &attach_cmd, &window_cmd, &pane_cmd, &server_cmd, &version_cmd },
};
