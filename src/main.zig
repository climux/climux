//! climux entry: argv dispatch to attached client, one-shot commands,
//! or the foreground `server start` daemon. One binary, three roles (plan Option B).
const std = @import("std");
const protocol = @import("protocol.zig");
const config = @import("config.zig");
const state_mod = @import("state.zig");
const pty = @import("pty.zig");
const server_mod = @import("server.zig");
const client = @import("client.zig");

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

pub fn main(init: std.process.Init) void {
    const code = run(init) catch |e| {
        std.debug.print("climux: {s}\n", .{@errorName(e)});
        std.process.exit(1);
    };
    if (code != 0) std.process.exit(code);
}

fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    for (name) |b| if (b < 0x21 or b == 0x7f) return false;
    return true;
}

fn unknownArg(a: []const u8) u8 {
    std.debug.print("climux: unknown argument '{s}'\n{s}", .{ a, usage });
    return 1;
}

fn unknownCmd(c: []const u8) u8 {
    std.debug.print("climux: unknown command '{s}'\n{s}", .{ c, usage });
    return 1;
}

fn dashName(n: []const u8) bool {
    return n.len > 0 and n[0] == '-';
}

fn run(init: std.process.Init) !u8 {
    pty.ignoreSigpipe(); // Darwin has no MSG_NOSIGNAL; a closed peer must not kill us
    const alloc = init.gpa;
    var it = std.process.Args.Iterator.init(init.minimal.args);
    const argv0 = it.next() orelse "climux";
    _ = argv0;
    var args = std.ArrayList([]const u8).empty;
    defer args.deinit(alloc);
    while (it.next()) |a| try args.append(alloc, a);
    const items = args.items;

    // `config`: edits or shows the config file. `set`/`unset` never evaluate it;
    // `get`/`list` evaluate inside runCommand. No subcommand touches the socket.
    if (items.len > 0 and std.mem.eql(u8, items[0], "config")) {
        return config.runCommand(init.arena.allocator(), init.io, init.environ_map, items[1..]);
    }

    if (items.len > 0 and std.mem.eql(u8, items[0], "version")) {
        if (items.len > 1) return unknownArg(items[1]);
        try std.Io.File.stdout().writeStreamingAll(init.io, version ++ "\n");
        return 0;
    }

    if (items.len > 0 and (std.mem.eql(u8, items[0], "help") or std.mem.eql(u8, items[0], "--help") or std.mem.eql(u8, items[0], "-h"))) {
        try std.Io.File.stdout().writeStreamingAll(init.io, usage);
        return 0;
    }

    const shell = blk: {
        const v = init.environ_map.get("SHELL") orelse "/bin/bash";
        break :blk if (v.len > 0) v else "/bin/bash";
    };

    // `server start`: foreground daemon in-process.
    if (items.len > 0 and std.mem.eql(u8, items[0], "server") and
        items.len > 1 and std.mem.eql(u8, items[1], "start"))
    {
        if (items.len > 2) return unknownArg(items[2]);
        const arena_alloc = init.arena.allocator();
        const sock = try pty.socketPath(arena_alloc);
        const state_path = (try state_mod.path(arena_alloc, init.environ_map)) orelse "";
        var srv = server_mod.Server{ .alloc = arena_alloc, .shell = shell, .state_path = state_path, .io = init.io };
        try srv.runSocket(sock);
        return 0;
    }

    const sock_path = try pty.socketPath(alloc);
    defer alloc.free(sock_path);
    try client.ensureServer(alloc, sock_path);
    if (init.environ_map.get("CLIMUX_HOOK") == null) {
        _ = config.load(init.arena.allocator(), init.io, init.environ_map); // hook: server is up
    }
    const cfg = config.Config{};

    if (items.len == 0) {
        var target_owned: ?[]u8 = null;
        defer if (target_owned) |s| alloc.free(s);
        var target: []const u8 = "default";
        while (true) {
            var switch_to: ?[]u8 = null;
            const code = try client.runAttach(init.io, alloc, sock_path, target, cfg.prefix, &switch_to);
            if (switch_to) |s| {
                if (target_owned) |old| alloc.free(old);
                target_owned = s;
                target = s;
                continue;
            }
            return code;
        }
    }
    const cmd = items[0];
    const rest = items[1..];

    if (std.mem.eql(u8, cmd, "session")) {
        if (rest.len == 0) return unknownCmd("session");
        const verb = rest[0];
        const r2 = rest[1..];
        if (std.mem.eql(u8, verb, "new")) {
            var n: []const u8 = "default";
            var do_attach = false;
            var name_set = false;
            var dir: []const u8 = "";
            var i: usize = 0;
            while (i < r2.len) : (i += 1) {
                const a = r2[i];
                if (std.mem.eql(u8, a, "-a") or std.mem.eql(u8, a, "--attach")) {
                    do_attach = true;
                } else if (std.mem.eql(u8, a, "-d") or std.mem.eql(u8, a, "--directory")) {
                    i += 1;
                    if (i >= r2.len) {
                        std.debug.print("climux: session new: -d needs a directory\n", .{});
                        return 1;
                    }
                    dir = r2[i];
                } else if (dashName(a)) {
                    return unknownArg(a);
                } else {
                    if (name_set) return unknownArg(a);
                    n = a;
                    name_set = true;
                }
            }
            if (!validName(n)) {
                std.debug.print("climux: bad session name\n", .{});
                return 1;
            }
            const dir_arg: []const u8 = if (dir.len == 0) "" else (std.Io.Dir.cwd().realPathFileAlloc(init.io, dir, alloc) catch |e| {
                std.debug.print("climux: bad directory '{s}': {s}\n", .{ dir, @errorName(e) });
                return 1;
            });
            const rc = try client.runCommandWithDir(alloc, sock_path, .new_session, n, dir_arg);
            if (rc != 0) return rc;
            if (!do_attach) return 0;
            var target_owned: ?[]u8 = null;
            defer if (target_owned) |s| alloc.free(s);
            var target: []const u8 = n;
            while (true) {
                var switch_to: ?[]u8 = null;
                const code = try client.runAttach(init.io, alloc, sock_path, target, cfg.prefix, &switch_to);
                if (switch_to) |s| {
                    if (target_owned) |old| alloc.free(old);
                    target_owned = s;
                    target = s;
                    continue;
                }
                return code;
            }
        }
        if (std.mem.eql(u8, verb, "list")) {
            if (r2.len > 0) return unknownArg(r2[0]);
            return client.runCommand(alloc, sock_path, .list_sessions, "");
        }
        if (std.mem.eql(u8, verb, "kill")) {
            if (r2.len == 0) {
                std.debug.print("climux: session kill needs NAME\n", .{});
                return 1;
            }
            if (dashName(r2[0])) return unknownArg(r2[0]);
            if (r2.len > 1) return unknownArg(r2[1]);
            if (!validName(r2[0])) return 1;
            return client.runCommand(alloc, sock_path, .kill_session, r2[0]);
        }
        std.debug.print("climux: unknown command 'session {s}'\n{s}", .{ verb, usage });
        return 1;
    }
    if (std.mem.eql(u8, cmd, "server")) {
        if (rest.len == 0) return unknownCmd("server");
        if (std.mem.eql(u8, rest[0], "kill")) {
            if (rest.len > 1) return unknownArg(rest[1]);
            return client.runCommand(alloc, sock_path, .kill_server, "");
        }
        std.debug.print("climux: unknown command 'server {s}'\n{s}", .{ rest[0], usage });
        return 1;
    }
    if (std.mem.eql(u8, cmd, "attach")) {
        if (rest.len > 0 and dashName(rest[0])) return unknownArg(rest[0]);
        if (rest.len > 1) return unknownArg(rest[1]);
        const n = if (rest.len == 1) rest[0] else "default";
        if (!validName(n)) {
            std.debug.print("climux: bad session name\n", .{});
            return 1;
        }
        var target_owned: ?[]u8 = null;
        defer if (target_owned) |s| alloc.free(s);
        var target: []const u8 = n;
        while (true) {
            var switch_to: ?[]u8 = null;
            const code = try client.runAttach(init.io, alloc, sock_path, target, cfg.prefix, &switch_to);
            if (switch_to) |s| {
                if (target_owned) |old| alloc.free(old);
                target_owned = s;
                target = s;
                continue;
            }
            return code;
        }
    }
    return unknownCmd(cmd);
}
