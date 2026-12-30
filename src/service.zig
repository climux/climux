//! systemd user service for the climux daemon: install/uninstall/status.
const std = @import("std");
const pty = @import("pty.zig");

pub const unit_name = "climux.service";

/// $XDG_CONFIG_HOME/systemd/user/climux.service -> ~/.config/systemd/user/climux.service
pub fn unitPath(alloc: std.mem.Allocator, env: *const std.process.Environ.Map) !?[]u8 {
    if (env.get("XDG_CONFIG_HOME")) |d| {
        if (d.len > 0) return try std.fmt.allocPrint(alloc, "{s}/systemd/user/{s}", .{ d, unit_name });
    }
    if (env.get("HOME")) |h| {
        if (h.len > 0) return try std.fmt.allocPrint(alloc, "{s}/.config/systemd/user/{s}", .{ h, unit_name });
    }
    return null;
}

fn quoteExecPath(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    var need_quote = false;
    for (path) |ch| {
        if (!(std.ascii.isAlphanumeric(ch) or ch == '/' or ch == '.' or ch == '_' or ch == '-' or ch == '+' or ch == '=' or ch == ':' or ch == '@' or ch == ',')) {
            need_quote = true;
            break;
        }
    }
    if (!need_quote) return alloc.dupe(u8, path);
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    try out.append(alloc, '"');
    for (path) |ch| {
        if (ch == '%') {
            try out.appendSlice(alloc, "%%");
        } else if (ch == '"' or ch == '\\') {
            try out.append(alloc, '\\');
            try out.append(alloc, ch);
        } else {
            try out.append(alloc, ch);
        }
    }
    try out.append(alloc, '"');
    return out.toOwnedSlice(alloc);
}

pub fn unitContent(alloc: std.mem.Allocator, exe_path: []const u8) ![]u8 {
    const quoted = try quoteExecPath(alloc, exe_path);
    defer alloc.free(quoted);
    return std.fmt.allocPrint(alloc,
        \\[Unit]
        \\Description=climux terminal multiplexer server
        \\After=default.target
        \\
        \\[Service]
        \\Type=simple
        \\ExecStart={s} server start
        \\Restart=on-failure
        \\
        \\[Install]
        \\WantedBy=default.target
        \\
    , .{quoted});
}

fn runSystemctl(alloc: std.mem.Allocator, io: std.Io, args: []const []const u8) ?u8 {
    var argv = std.ArrayList([]const u8).empty;
    defer argv.deinit(alloc);
    argv.append(alloc, "systemctl") catch return null;
    argv.appendSlice(alloc, &.{ "--user" }) catch return null;
    argv.appendSlice(alloc, args) catch return null;
    const res = std.process.run(alloc, io, .{
        .argv = argv.items,
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
    }) catch return null;
    defer alloc.free(res.stdout);
    defer alloc.free(res.stderr);
    if (res.stderr.len > 0) std.debug.print("{s}", .{res.stderr});
    if (res.stdout.len > 0) std.debug.print("{s}", .{res.stdout});
    return switch (res.term) {
        .exited => |c| c,
        else => 255,
    };
}

pub fn install(alloc: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, exe_path: []const u8) !u8 {
    const path = (try unitPath(alloc, env)) orelse {
        std.debug.print("climux: service: set HOME or XDG_CONFIG_HOME\n", .{});
        return 1;
    };
    defer alloc.free(path);
    const content = try unitContent(alloc, exe_path);
    defer alloc.free(content);
    var atomic = try std.Io.Dir.cwd().createFileAtomic(io, path, .{ .make_path = true, .replace = true });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, content);
    try atomic.replace(io);
    std.debug.print("installed {s}\n", .{path});
    if (runSystemctl(alloc, io, &.{ "daemon-reload" })) |code| {
        if (code != 0) {
            std.debug.print("climux: service: unit written to {s} but daemon-reload failed\n", .{path});
            return 1;
        }
    } else {
        std.debug.print("climux: systemctl not found; run `systemctl --user enable --now {s}`\n", .{unit_name});
        return 0;
    }
    if (runSystemctl(alloc, io, &.{ "enable", "--now", unit_name })) |code| {
        if (code == 0) return 0;
        std.debug.print("climux: service: unit written to {s} but enable failed\n", .{path});
        return 1;
    }
    std.debug.print("climux: systemctl not found; run `systemctl --user enable --now {s}`\n", .{unit_name});
    return 0;
}

pub fn uninstall(alloc: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map) !u8 {
    const path = (try unitPath(alloc, env)) orelse {
        std.debug.print("climux: service: set HOME or XDG_CONFIG_HOME\n", .{});
        return 1;
    };
    defer alloc.free(path);
    _ = runSystemctl(alloc, io, &.{ "disable", "--now", unit_name });
    std.Io.Dir.cwd().deleteFile(io, path) catch |e| switch (e) {
        error.FileNotFound => {
            std.debug.print("not installed\n", .{});
            return 0;
        },
        else => return e,
    };
    _ = runSystemctl(alloc, io, &.{ "daemon-reload" });
    std.debug.print("uninstalled {s}\n", .{path});
    return 0;
}

pub fn status(alloc: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, sock_path: []const u8) !u8 {
    const path = (try unitPath(alloc, env)) orelse {
        std.debug.print("climux: service: set HOME or XDG_CONFIG_HOME\n", .{});
        return 1;
    };
    defer alloc.free(path);
    const installed = if (std.Io.Dir.cwd().access(io, path, .{})) |_| true else |_| false;
    const running = if (pty.connectUnix(sock_path)) |fd| blk: {
        pty.closeFd(fd);
        break :blk true;
    } else |_| false;
    std.debug.print("service: {s} ({s})\n", .{ if (installed) "installed" else "not installed", path });
    std.debug.print("server: {s} ({s})\n", .{ if (running) "running" else "stopped", sock_path });
    return if (installed and running) 0 else 1;
}

test "service unit path and content" {
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", "/home/u");
    const p1 = (try unitPath(a, &env)).?;
    defer a.free(p1);
    try std.testing.expectEqualStrings("/home/u/.config/systemd/user/climux.service", p1);
    try env.put("XDG_CONFIG_HOME", "/xdg");
    const p2 = (try unitPath(a, &env)).?;
    defer a.free(p2);
    try std.testing.expectEqualStrings("/xdg/systemd/user/climux.service", p2);
    const content = try unitContent(a, "/usr/bin/climux");
    defer a.free(content);
    try std.testing.expect(std.mem.indexOf(u8, content, "ExecStart=/usr/bin/climux server start") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "WantedBy=default.target") != null);
    const quoted = try unitContent(a, "/tmp/my app/climux%1");
    defer a.free(quoted);
    try std.testing.expect(std.mem.indexOf(u8, quoted, "ExecStart=\"/tmp/my app/climux%%1\" server start") != null);
}
