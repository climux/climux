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

const usage =
    \\usage: climux                     create-or-attach session "default"
    \\       climux session new [NAME] [-a|--attach] [-d DIR]  create session (-a attach, -d dir)
    \\       climux attach [NAME]       attach existing session
    \\       climux session list
    \\       climux session kill NAME
    \\       climux server start
    \\       climux server kill
    \\       climux config set KEY VALUE
    \\       climux config unset KEY
    \\       climux config get KEY
    \\       climux config list
    \\       climux version
    \\       climux help
    \\
;

const App = struct {
    init: std.process.Init,
    alloc: std.mem.Allocator,
    sock_path: []u8 = &.{},
    cfg: config.Config = .{},
    code: u8 = 0,
};

fn getApp(ctx: *cli.Context) *App {
    return @ptrCast(@alignCast(ctx.userdata.?));
}

pub fn main(init: std.process.Init) void {
    pty.ignoreSigpipe(); // Darwin has no MSG_NOSIGNAL; a closed peer must not kill us
    const alloc = init.gpa;
    var it = std.process.Args.Iterator.init(init.minimal.args);
    _ = it.next() orelse "climux";
    var args = std.ArrayList([]const u8).empty;
    defer args.deinit(alloc);
    while (it.next()) |a| args.append(alloc, a) catch oom();
    const items = args.items;

    // config: edits or shows the config file. Never touches socket/server.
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

    if (items.len > 0 and (std.mem.eql(u8, items[0], "help") or std.mem.eql(u8, items[0], "--help") or std.mem.eql(u8, items[0], "-h"))) {
        std.Io.File.stdout().writeStreamingAll(init.io, usage) catch |e| die(e);
        return;
    }

    // server start: foreground daemon in-process (no ensureServer).
    if (items.len >= 2 and std.mem.eql(u8, items[0], "server") and std.mem.eql(u8, items[1], "start")) {
        if (items.len > 2) {
            std.debug.print("climux: unknown argument '{s}'\n", .{items[2]});
            std.process.exit(1);
        }
        const shell = shellFromEnv(init.environ_map);
        const arena_alloc = init.arena.allocator();
        const sock = pty.socketPath(arena_alloc) catch |e| die(e);
        const state_path = (state_mod.path(arena_alloc, init.environ_map) catch |e| die(e)) orelse "";
        var srv = server_mod.Server{ .alloc = arena_alloc, .shell = shell, .state_path = state_path, .io = init.io };
        srv.runSocket(sock) catch |e| die(e);
        return;
    }

    const sock_path = pty.socketPath(alloc) catch |e| die(e);
    defer alloc.free(sock_path);
    client.ensureServer(alloc, sock_path) catch |e| die(e);
    if (init.environ_map.get("CLIMUX_HOOK") == null) {
        _ = config.load(init.arena.allocator(), init.io, init.environ_map); // hook: server is up
    }
    var app: App = .{ .init = init, .alloc = alloc, .sock_path = sock_path, .cfg = .{} };

    root.executeWith(alloc, items, @ptrCast(&app)) catch |e| {
        switch (e) {
            error.UnknownFlag, error.MissingValue, error.UnknownCommand, error.InvalidValue => {
                std.debug.print("climux: {s}\n", .{@errorName(e)});
                std.process.exit(1);
            },
            else => die(e),
        }
    };
    if (app.code != 0) std.process.exit(app.code);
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

fn runAttachLoop(a: *App, name: []const u8) !void {
    var target_owned: ?[]u8 = null;
    defer if (target_owned) |s| a.alloc.free(s);
    var target: []const u8 = name;
    while (true) {
        var switch_to: ?[]u8 = null;
        const code = try client.runAttach(a.init.io, a.alloc, a.sock_path, target, a.cfg.prefix, &switch_to);
        if (switch_to) |s| {
            if (target_owned) |old| a.alloc.free(old);
            target_owned = s;
            target = s;
            continue;
        }
        a.code = code;
        return;
    }
}

fn runDefault(ctx: *cli.Context) !void {
    const a = getApp(ctx);
    if (ctx.positionals.len > 0) {
        std.debug.print("climux: unknown command '{s}'\n{s}", .{ ctx.positionals[0], usage });
        a.code = 1;
        return;
    }
    try runAttachLoop(a, "default");
}

fn runVersion(ctx: *cli.Context) !void {
    const a = getApp(ctx);
    try std.Io.File.stdout().writeStreamingAll(a.init.io, version ++ "\n");
}

fn runAttach(ctx: *cli.Context) !void {
    const a = getApp(ctx);
    if (ctx.positionals.len > 1) {
        std.debug.print("climux: unknown argument '{s}'\n", .{ctx.positionals[1]});
        a.code = 1;
        return;
    }
    const n = if (ctx.positionals.len == 1) ctx.positionals[0] else "default";
    if (!validName(n)) {
        std.debug.print("climux: bad session name\n", .{});
        a.code = 1;
        return;
    }
    try runAttachLoop(a, n);
}

fn runSessionNew(ctx: *cli.Context) !void {
    const a = getApp(ctx);
    if (ctx.positionals.len > 1) {
        std.debug.print("climux: unknown argument '{s}'\n", .{ctx.positionals[1]});
        a.code = 1;
        return;
    }
    const n = if (ctx.positionals.len == 1) ctx.positionals[0] else "default";
    if (!validName(n)) {
        std.debug.print("climux: bad session name\n", .{});
        a.code = 1;
        return;
    }
    const dir = ctx.flag("directory") orelse "";
    const dir_arg: []const u8 = if (dir.len == 0) "" else (std.Io.Dir.cwd().realPathFileAlloc(a.init.io, dir, a.alloc) catch |e| {
        std.debug.print("climux: bad directory '{s}': {s}\n", .{ dir, @errorName(e) });
        a.code = 1;
        return;
    });
    const rc = try client.runCommandWithDir(a.alloc, a.sock_path, .new_session, n, dir_arg);
    if (rc != 0) {
        a.code = rc;
        return;
    }
    if (ctx.flagBool("attach")) try runAttachLoop(a, n);
}

fn runSessionList(ctx: *cli.Context) !void {
    const a = getApp(ctx);
    if (ctx.positionals.len > 0) {
        std.debug.print("climux: unknown argument '{s}'\n", .{ctx.positionals[0]});
        a.code = 1;
        return;
    }
    a.code = try client.runCommand(a.alloc, a.sock_path, .list_sessions, "");
}

fn runSessionKill(ctx: *cli.Context) !void {
    const a = getApp(ctx);
    if (ctx.positionals.len == 0) {
        std.debug.print("climux: session kill needs NAME\n", .{});
        a.code = 1;
        return;
    }
    if (ctx.positionals.len > 1) {
        std.debug.print("climux: unknown argument '{s}'\n", .{ctx.positionals[1]});
        a.code = 1;
        return;
    }
    if (!validName(ctx.positionals[0])) {
        a.code = 1;
        return;
    }
    a.code = try client.runCommand(a.alloc, a.sock_path, .kill_session, ctx.positionals[0]);
}

fn runServerKill(ctx: *cli.Context) !void {
    const a = getApp(ctx);
    if (ctx.positionals.len > 0) {
        std.debug.print("climux: unknown argument '{s}'\n", .{ctx.positionals[0]});
        a.code = 1;
        return;
    }
    a.code = try client.runCommand(a.alloc, a.sock_path, .kill_server, "");
}

const session_new = cli.Command{
    .name = "new",
    .about = "Create session",
    .run = runSessionNew,
    .flags = &.{
        .{ .name = "attach", .short = 'a', .kind = .bool, .about = "Attach after creating" },
        .{ .name = "directory", .short = 'd', .kind = .string, .about = "Start directory" },
    },
};

const session_list = cli.Command{ .name = "list", .about = "List sessions", .run = runSessionList };
const session_kill = cli.Command{ .name = "kill", .about = "Kill session NAME", .run = runSessionKill };

fn runSession(ctx: *cli.Context) !void {
    const a = getApp(ctx);
    if (ctx.positionals.len > 0) {
        std.debug.print("climux: unknown command 'session {s}'\n{s}", .{ ctx.positionals[0], usage });
    } else {
        std.debug.print("climux: unknown command 'session'\n{s}", .{usage});
    }
    a.code = 1;
}

const session_cmd = cli.Command{
    .name = "session",
    .about = "Manage sessions",
    .run = runSession,
    .commands = &.{ &session_new, &session_list, &session_kill },
};

const attach_cmd = cli.Command{ .name = "attach", .about = "Attach existing session", .run = runAttach };

const server_kill = cli.Command{ .name = "kill", .about = "Stop server", .run = runServerKill };

fn runServer(ctx: *cli.Context) !void {
    const a = getApp(ctx);
    if (ctx.positionals.len > 0) {
        std.debug.print("climux: unknown command 'server {s}'\n{s}", .{ ctx.positionals[0], usage });
    } else {
        std.debug.print("climux: unknown command 'server'\n{s}", .{usage});
    }
    a.code = 1;
}

const server_cmd = cli.Command{
    .name = "server",
    .about = "Manage server",
    .run = runServer,
    .commands = &.{ &server_kill },
};

const version_cmd = cli.Command{ .name = "version", .about = "Print version", .run = runVersion };

const root = cli.Command{
    .name = "climux",
    .about = "Terminal multiplexer",
    .run = runDefault,
    .commands = &.{ &session_cmd, &attach_cmd, &server_cmd, &version_cmd },
};
