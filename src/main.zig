//! climux entry: argv dispatch to attached client, one-shot commands,
//! or the foreground `server start` daemon. One binary, three roles (plan Option B).
const std = @import("std");
const protocol = @import("protocol.zig");
const pty = @import("pty.zig");
const server_mod = @import("server.zig");
const client = @import("client.zig");

const usage =
    \\usage: climux                     create-or-attach session "default"
    \\       climux session new [NAME]  create then attach
    \\       climux attach [NAME]       attach existing session
    \\       climux session list
    \\       climux session kill NAME
    \\       climux server start
    \\       climux server kill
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
    const alloc = init.gpa;
    var it = std.process.Args.Iterator.init(init.minimal.args);
    const argv0 = it.next() orelse "climux";
    _ = argv0;
    var args = std.ArrayList([]const u8).empty;
    defer args.deinit(alloc);
    while (it.next()) |a| try args.append(alloc, a);
    const items = args.items;

    if (items.len == 0) {
        const sock_path = try pty.socketPath(alloc);
        defer alloc.free(sock_path);
        return client.runAttach(alloc, sock_path, "default");
    }
    const cmd = items[0];
    const rest = items[1..];

    // `server start`: foreground daemon in-process (was the hidden-daemon check)
    if (std.mem.eql(u8, cmd, "server") and rest.len > 0 and std.mem.eql(u8, rest[0], "start")) {
        if (rest.len > 1) return unknownArg(rest[1]);
        const arena_alloc = init.arena.allocator();
        const sock = try pty.socketPath(arena_alloc);
        var srv = server_mod.Server{ .alloc = arena_alloc, .shell = "/bin/bash" };
        try srv.runSocket(sock);
        return 0;
    }

    const sock_path = try pty.socketPath(alloc);
    defer alloc.free(sock_path);

    if (std.mem.eql(u8, cmd, "session")) {
        if (rest.len == 0) return unknownCmd("session");
        const verb = rest[0];
        const r2 = rest[1..];
        if (std.mem.eql(u8, verb, "new")) {
            if (r2.len > 0 and dashName(r2[0])) return unknownArg(r2[0]);
            if (r2.len > 1) return unknownArg(r2[1]);
            const n = if (r2.len == 1) r2[0] else "default";
            if (!validName(n)) {
                std.debug.print("climux: bad session name\n", .{});
                return 1;
            }
            const rc = try client.runCommand(alloc, sock_path, .new_session, n);
            if (rc != 0) return rc;
            return client.runAttach(alloc, sock_path, n);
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
        return client.runAttach(alloc, sock_path, n);
    }
    return unknownCmd(cmd);
}
