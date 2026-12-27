const std = @import("std");
const protocol = @import("protocol.zig");
const client = @import("client.zig");

const Tool = struct { name: []const u8, desc: []const u8, mut: bool, schema: []const u8 };

const tools = [_]Tool{
    .{ .name = "list_panes", .desc = "List sessions/windows/panes as JSON", .mut = false, .schema = "{\"type\":\"object\",\"properties\":{}}" },
    .{ .name = "create_pane", .desc = "Create a new window/pane in a session", .mut = true, .schema = "{\"type\":\"object\",\"properties\":{\"session\":{\"type\":\"string\"},\"cwd\":{\"type\":\"string\"}}}" },
    .{ .name = "send_input", .desc = "Send keys/text to a pane", .mut = true, .schema = "{\"type\":\"object\",\"properties\":{\"pane\":{\"type\":\"string\"},\"keys\":{\"type\":\"string\"}},\"required\":[\"keys\"]}" },
    .{ .name = "read_pane_output", .desc = "Capture pane output", .mut = false, .schema = "{\"type\":\"object\",\"properties\":{\"pane\":{\"type\":\"string\"},\"lines\":{\"type\":\"string\"}}}" },
    .{ .name = "close_pane", .desc = "Kill a pane", .mut = true, .schema = "{\"type\":\"object\",\"properties\":{\"pane\":{\"type\":\"string\"}}}" },
    .{ .name = "wait_for_prompt", .desc = "Wait briefly for pane idle", .mut = false, .schema = "{\"type\":\"object\",\"properties\":{\"pane\":{\"type\":\"string\"}}}" },
};

fn sendErr(w: *std.Io.Writer, id: std.json.Value, code: i32, msg: []const u8) !void {
    try w.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
    try std.json.Stringify.value(id, .{}, w);
    try w.print(",\"error\":{{\"code\":{d},\"message\":", .{code});
    try std.json.Stringify.value(msg, .{}, w);
    try w.writeAll("}}\n");
    try w.flush();
}

fn getStr(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) { .string => |ss| ss, else => null };
}

fn toolOk(w: *std.Io.Writer, id: std.json.Value, text: []const u8) !void {
    try w.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
    try std.json.Stringify.value(id, .{}, w);
    try w.writeAll(",\"result\":{\"content\":[{\"type\":\"text\",\"text\":");
    try std.json.Stringify.value(text, .{}, w);
    try w.writeAll("}]}}\n");
    try w.flush();
}

fn toolAllowed(allow: ?[]const []const u8, name: []const u8) bool {
    const list = allow orelse return true;
    for (list) |a| if (std.mem.eql(u8, a, name)) return true;
    return false;
}

fn requestToken(params: ?std.json.ObjectMap) ?[]const u8 {
    const p = params orelse return null;
    const meta_v = p.get("_meta") orelse return null;
    const meta = switch (meta_v) { .object => |o| o, else => return null };
    return getStr(meta, "token");
}

fn runTool(w: *std.Io.Writer, alloc: std.mem.Allocator, sock_path: []const u8, id: std.json.Value, name: []const u8, args: std.json.ObjectMap, read_only: bool, allow: ?[]const []const u8) !void {
    var known = false;
    for (tools) |t| {
        if (std.mem.eql(u8, t.name, name)) {
            known = true;
            if (read_only and t.mut) { try toolOk(w, id, "denied: read-only mode"); return; }
            break;
        }
    }
    if (!known or !toolAllowed(allow, name)) {
        if (read_only) { try toolOk(w, id, "denied: unknown or disallowed tool in read-only mode"); return; }
        try toolOk(w, id, "denied: unknown or disallowed tool"); return;
    }
    if (std.mem.eql(u8, name, "list_panes")) {
        const r = client.runCommandCapture(alloc, sock_path, .list_json, "") catch |e| { try toolOk(w, id, @errorName(e)); return; };
        try toolOk(w, id, r.text);
    } else if (std.mem.eql(u8, name, "create_pane")) {
        const session = getStr(args, "session") orelse "default";
        const dir = getStr(args, "cwd") orelse "";
        const r = client.runCommandCaptureWithDir(alloc, sock_path, .new_window, session, dir) catch |e| { try toolOk(w, id, @errorName(e)); return; };
        try toolOk(w, id, r.text);
    } else if (std.mem.eql(u8, name, "send_input")) {
        const target = getStr(args, "pane") orelse getStr(args, "session") orelse "default";
        const keys = getStr(args, "keys") orelse getStr(args, "text") orelse "";
        const r = client.runCommandCaptureWithDir(alloc, sock_path, .send_keys, target, keys) catch |e| { try toolOk(w, id, @errorName(e)); return; };
        try toolOk(w, id, r.text);
    } else if (std.mem.eql(u8, name, "read_pane_output")) {
        const target = getStr(args, "pane") orelse "default";
        const lines_s = getStr(args, "lines") orelse "";
        var dir_buf: [9]u8 = undefined;
        dir_buf[0] = 0; // plain
        const nlines: i32 = if (lines_s.len > 0) (std.fmt.parseInt(i32, lines_s, 10) catch 0) else 0;
        const start: i32 = if (nlines > 0) -nlines else 0;
        std.mem.writeInt(i32, dir_buf[1..5], start, .little);
        std.mem.writeInt(i32, dir_buf[5..9], -1, .little);
        const r = client.runCommandCaptureWithDir(alloc, sock_path, .capture_pane, target, dir_buf[0..]) catch |e| { try toolOk(w, id, @errorName(e)); return; };
        try toolOk(w, id, r.text);
    } else if (std.mem.eql(u8, name, "close_pane")) {
        const target = getStr(args, "pane") orelse "default";
        const r = client.runCommandCapture(alloc, sock_path, .kill_pane, target) catch |e| { try toolOk(w, id, @errorName(e)); return; };
        try toolOk(w, id, r.text);
    } else if (std.mem.eql(u8, name, "wait_for_prompt")) {
        const target = getStr(args, "pane") orelse "default";
        var dir_buf: [9]u8 = undefined;
        dir_buf[0] = 0;
        std.mem.writeInt(i32, dir_buf[1..5], -20, .little);
        std.mem.writeInt(i32, dir_buf[5..9], -1, .little);
        const r = client.runCommandCaptureWithDir(alloc, sock_path, .capture_pane, target, dir_buf[0..]) catch |e| { try toolOk(w, id, @errorName(e)); return; };
        try toolOk(w, id, r.text);
    }
}

pub fn run(io: std.Io, alloc: std.mem.Allocator, sock_path: []const u8, read_only: bool, allow: ?[]const []const u8, token: ?[]const u8) !void {
    var in_buf: [1024 * 64]u8 = undefined;
    var stdin_r = std.Io.File.stdin().reader(io, &in_buf);
    var out_buf: [1024 * 16]u8 = undefined;
    var stdout_w = std.Io.File.stdout().writer(io, &out_buf);
    const w = &stdout_w.interface;
    var initialized = false;

    while (true) {
        const line = stdin_r.interface.takeDelimiterExclusive('\n') catch |e| switch (e) {
            error.EndOfStream => break,
            else => break,
        };
        if (line.len == 0) continue;
        var parsed = std.json.parseFromSlice(std.json.Value, alloc, line, .{}) catch {
            try w.writeAll("{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32700,\"message\":\"Parse error\"}}\n");
            try w.flush();
            continue;
        };
        defer parsed.deinit();
        const rootv = parsed.value;
        if (rootv != .object) continue;
        const obj = rootv.object;
        const id = obj.get("id") orelse .null;
        const method = getStr(obj, "method") orelse continue;
        const params_v = obj.get("params") orelse std.json.Value.null;
        const params_obj: ?std.json.ObjectMap = switch (params_v) { .object => |o| o, else => null };
        if (token) |want| {
            if (!std.mem.eql(u8, method, "notifications/initialized")) {
                const got = requestToken(params_obj) orelse "";
                if (!std.mem.eql(u8, got, want)) {
                    if (obj.get("id") != null) try sendErr(w, id, -32001, "unauthorized");
                    continue;
                }
            }
        }
        if (std.mem.eql(u8, method, "initialize")) {
            initialized = true;
            try w.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
            try std.json.Stringify.value(id, .{}, w);
            try w.writeAll(",\"result\":{\"protocolVersion\":\"2024-11-05\",\"capabilities\":{\"tools\":{}},\"serverInfo\":{\"name\":\"climux\",\"version\":\"0.1.0\"}}}\n");
            try w.flush();
        } else if (std.mem.eql(u8, method, "notifications/initialized")) {
            // no response
        } else if (std.mem.eql(u8, method, "ping")) {
            try w.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
            try std.json.Stringify.value(id, .{}, w);
            try w.writeAll(",\"result\":{}}\n");
            try w.flush();
        } else if (std.mem.eql(u8, method, "tools/list")) {
            if (!initialized) { try sendErr(w, id, -32002, "Server not initialized"); continue; }
            try w.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
            try std.json.Stringify.value(id, .{}, w);
            try w.writeAll(",\"result\":{\"tools\":[");
            var first = true;
            for (tools) |t| {
                if (!toolAllowed(allow, t.name)) continue;
                if (!first) try w.writeByte(',');
                first = false;
                try w.print("{{\"name\":\"{s}\",\"description\":\"{s}\",\"inputSchema\":{s}}}", .{ t.name, t.desc, t.schema });
            }
            try w.writeAll("]}}\n");
            try w.flush();
        } else if (std.mem.eql(u8, method, "tools/call")) {
            if (!initialized) { try sendErr(w, id, -32002, "Server not initialized"); continue; }
            const params = params_obj orelse std.json.ObjectMap{};
            const tname = getStr(params, "name") orelse { try sendErr(w, id, -32602, "missing tool name"); continue; };
            const args_v = params.get("arguments") orelse std.json.Value.null;
            const targs = switch (args_v) { .object => |o| o, else => std.json.ObjectMap{} };
            try runTool(w, alloc, sock_path, id, tname, targs, read_only, allow);
        } else if (obj.get("id") != null) {
            try sendErr(w, id, -32601, "Method not found");
        }
    }
}


test "mcp allowlist filters tools and token lookup reads _meta" {
    try std.testing.expect(toolAllowed(null, "list_panes"));
    const allow = [_][]const u8{ "list_panes", "read_pane_output" };
    try std.testing.expect(toolAllowed(&allow, "list_panes"));
    try std.testing.expect(!toolAllowed(&allow, "close_pane"));
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"_meta\":{\"token\":\"abc\"}}", .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try std.testing.expectEqualStrings("abc", requestToken(obj).?);
    try std.testing.expect(requestToken(null) == null);
}
