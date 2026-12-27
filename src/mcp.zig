const std = @import("std");
const protocol = @import("protocol.zig");
const client = @import("client.zig");

const Tool = struct { name: []const u8, desc: []const u8, mut: bool };

const tools = [_]Tool{
    .{ .name = "list_panes", .desc = "List sessions/windows/panes as JSON", .mut = false },
    .{ .name = "create_pane", .desc = "Create a new window/pane in a session", .mut = true },
    .{ .name = "send_input", .desc = "Send keys/text to a pane", .mut = true },
    .{ .name = "read_pane_output", .desc = "Capture pane output", .mut = false },
    .{ .name = "close_pane", .desc = "Kill a pane", .mut = true },
    .{ .name = "wait_for_prompt", .desc = "Wait briefly for pane idle", .mut = false },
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

fn runTool(w: *std.Io.Writer, alloc: std.mem.Allocator, sock_path: []const u8, id: std.json.Value, name: []const u8, args: std.json.ObjectMap, read_only: bool) !void {
    for (tools) |t| {
        if (std.mem.eql(u8, t.name, name)) {
            if (read_only and t.mut) { try toolOk(w, id, "denied: read-only mode"); return; }
            break;
        }
    }
    if (std.mem.eql(u8, name, "list_panes")) {
        const out = client.runCommandCapture(alloc, sock_path, .list_json, "") catch |e| { try toolOk(w, id, @errorName(e)); return; };
        try toolOk(w, id, out);
    } else if (std.mem.eql(u8, name, "create_pane")) {
        const session = getStr(args, "session") orelse "default";
        const out = client.runCommandCapture(alloc, sock_path, .new_window, session) catch |e| { try toolOk(w, id, @errorName(e)); return; };
        try toolOk(w, id, out);
    } else if (std.mem.eql(u8, name, "send_input")) {
        const target = getStr(args, "pane") orelse getStr(args, "session") orelse "default";
        const keys = getStr(args, "keys") orelse getStr(args, "text") orelse "";
        const out = client.runCommandCaptureWithDir(alloc, sock_path, .send_keys, target, keys) catch |e| { try toolOk(w, id, @errorName(e)); return; };
        try toolOk(w, id, out);
    } else if (std.mem.eql(u8, name, "read_pane_output")) {
        const target = getStr(args, "pane") orelse "default";
        const lines = getStr(args, "lines") orelse "";
        var dir_buf: [64]u8 = undefined;
        const dir = if (lines.len > 0) (std.fmt.bufPrint(&dir_buf, "-n {s}", .{lines}) catch "") else "";
        const out = client.runCommandCaptureWithDir(alloc, sock_path, .capture_pane, target, dir) catch |e| { try toolOk(w, id, @errorName(e)); return; };
        try toolOk(w, id, out);
    } else if (std.mem.eql(u8, name, "close_pane")) {
        const target = getStr(args, "pane") orelse "default";
        const out = client.runCommandCapture(alloc, sock_path, .kill_pane, target) catch |e| { try toolOk(w, id, @errorName(e)); return; };
        try toolOk(w, id, out);
    } else if (std.mem.eql(u8, name, "wait_for_prompt")) {
        const target = getStr(args, "pane") orelse "default";
        const out = client.runCommandCaptureWithDir(alloc, sock_path, .capture_pane, target, "-n 20") catch |e| { try toolOk(w, id, @errorName(e)); return; };
        try toolOk(w, id, out);
    } else {
        try toolOk(w, id, "unknown tool");
    }
}

pub fn run(io: std.Io, alloc: std.mem.Allocator, sock_path: []const u8, read_only: bool) !void {
    var in_buf: [1024 * 64]u8 = undefined;
    var stdin_r = std.Io.File.stdin().reader(io, &in_buf);
    var out_buf: [1024 * 16]u8 = undefined;
    var stdout_w = std.Io.File.stdout().writer(io, &out_buf);
    const w = &stdout_w.interface;

    while (true) {
        const line = stdin_r.interface.takeDelimiterExclusive('\n') catch |e| switch (e) {
            error.EndOfStream => break,
            else => return e,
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
        if (std.mem.eql(u8, method, "initialize")) {
            try w.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
            try std.json.Stringify.value(id, .{}, w);
            try w.writeAll(",\"result\":{\"protocolVersion\":\"2024-11-05\",\"capabilities\":{\"tools\":{}},\"serverInfo\":{\"name\":\"climux\",\"version\":\"0.1.0\"}}}\n");
            try w.flush();
        } else if (std.mem.eql(u8, method, "notifications/initialized")) {
            // no response
        } else if (std.mem.eql(u8, method, "tools/list")) {
            try w.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
            try std.json.Stringify.value(id, .{}, w);
            try w.writeAll(",\"result\":{\"tools\":[");
            for (tools, 0..) |t, i| {
                if (i > 0) try w.writeByte(',');
                try w.print("{{\"name\":\"{s}\",\"description\":\"{s}\",\"inputSchema\":{{\"type\":\"object\",\"properties\":{{}}}}}}", .{ t.name, t.desc });
            }
            try w.writeAll("]}}\n");
            try w.flush();
        } else if (std.mem.eql(u8, method, "tools/call")) {
            const params_v = obj.get("params") orelse std.json.Value.null;
            const params = switch (params_v) { .object => |o| o, else => std.json.ObjectMap{} };
            const tname = getStr(params, "name") orelse { try sendErr(w, id, -32602, "missing tool name"); continue; };
            const args_v = params.get("arguments") orelse std.json.Value.null;
            const targs = switch (args_v) { .object => |o| o, else => std.json.ObjectMap{} };
            try runTool(w, alloc, sock_path, id, tname, targs, read_only);
        } else if (obj.get("id") != null) {
            try sendErr(w, id, -32601, "Method not found");
        }
    }
}
