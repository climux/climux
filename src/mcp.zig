const std = @import("std");
const protocol = @import("protocol.zig");
const client = @import("client.zig");

const Tool = struct { name: []const u8, desc: []const u8, mut: bool, schema: []const u8 };

const tools = [_]Tool{
    .{ .name = "list_panes", .desc = "List sessions/windows/panes as JSON", .mut = false, .schema = "{\"type\":\"object\",\"additionalProperties\":false,\"properties\":{}}" },
    .{ .name = "create_pane", .desc = "Create a new window/pane in a session", .mut = true, .schema = "{\"type\":\"object\",\"additionalProperties\":false,\"properties\":{\"session\":{\"type\":\"string\",\"minLength\":1},\"cwd\":{\"type\":\"string\"}},\"required\":[]}" },
    .{ .name = "send_input", .desc = "Send keys/text to a pane", .mut = true, .schema = "{\"type\":\"object\",\"additionalProperties\":false,\"properties\":{\"pane\":{\"type\":\"string\",\"minLength\":1},\"session\":{\"type\":\"string\",\"minLength\":1},\"keys\":{\"type\":\"string\"},\"text\":{\"type\":\"string\"}},\"required\":[]}" },
    .{ .name = "read_pane_output", .desc = "Capture pane output", .mut = false, .schema = "{\"type\":\"object\",\"additionalProperties\":false,\"properties\":{\"pane\":{\"type\":\"string\",\"minLength\":1},\"lines\":{\"type\":\"integer\",\"minimum\":1,\"maximum\":2000}},\"required\":[]}" },
    .{ .name = "close_pane", .desc = "Kill a pane", .mut = true, .schema = "{\"type\":\"object\",\"additionalProperties\":false,\"properties\":{\"pane\":{\"type\":\"string\",\"minLength\":1}},\"required\":[]}" },
    .{ .name = "wait_for_prompt", .desc = "Wait briefly for pane idle", .mut = false, .schema = "{\"type\":\"object\",\"additionalProperties\":false,\"properties\":{\"pane\":{\"type\":\"string\",\"minLength\":1},\"timeout_ms\":{\"type\":\"integer\",\"minimum\":0,\"maximum\":600000}},\"required\":[]}" },
    .{ .name = "split_pane", .desc = "Split a pane horizontally or vertically", .mut = true, .schema = "{\"type\":\"object\",\"additionalProperties\":false,\"properties\":{\"pane\":{\"type\":\"string\",\"minLength\":1},\"session\":{\"type\":\"string\",\"minLength\":1},\"direction\":{\"type\":\"string\",\"enum\":[\"horizontal\",\"vertical\"]},\"cwd\":{\"type\":\"string\"},\"percent\":{\"type\":\"integer\",\"minimum\":1,\"maximum\":99}},\"required\":[\"direction\"]}" },
    .{ .name = "resize_pane", .desc = "Resize a pane by direction/percent", .mut = true, .schema = "{\"type\":\"object\",\"additionalProperties\":false,\"properties\":{\"pane\":{\"type\":\"string\",\"minLength\":1},\"session\":{\"type\":\"string\",\"minLength\":1},\"direction\":{\"type\":\"string\",\"enum\":[\"left\",\"right\",\"up\",\"down\"]},\"percent\":{\"type\":\"integer\",\"minimum\":1,\"maximum\":100}},\"required\":[\"direction\"]}" },
    .{ .name = "rename_pane", .desc = "Rename a pane title", .mut = true, .schema = "{\"type\":\"object\",\"additionalProperties\":false,\"properties\":{\"pane\":{\"type\":\"string\",\"minLength\":1},\"session\":{\"type\":\"string\",\"minLength\":1},\"name\":{\"type\":\"string\",\"minLength\":1,\"maxLength\":64}},\"required\":[\"name\"]}" },
    .{ .name = "zoom_pane", .desc = "Toggle pane zoom", .mut = true, .schema = "{\"type\":\"object\",\"additionalProperties\":false,\"properties\":{\"pane\":{\"type\":\"string\",\"minLength\":1},\"session\":{\"type\":\"string\",\"minLength\":1}},\"required\":[]}" },
    .{ .name = "send_signal", .desc = "Send a control key or OS signal to a pane", .mut = true, .schema = "{\"type\":\"object\",\"additionalProperties\":false,\"properties\":{\"pane\":{\"type\":\"string\",\"minLength\":1},\"session\":{\"type\":\"string\",\"minLength\":1},\"signal\":{\"type\":\"string\",\"enum\":[\"ctrl_c\",\"ctrl_d\",\"ctrl_z\",\"sigint\",\"sigterm\",\"sighup\",\"sigkill\"]}},\"required\":[\"signal\"]}" },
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

fn getInt(obj: std.json.ObjectMap, key: []const u8) ?i64 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .integer => |n| n,
        .float => |f| if (std.math.isFinite(f) and @floor(f) == f) @as(i64, @intFromFloat(f)) else null,
        .string => |ss| std.fmt.parseInt(i64, ss, 10) catch null,
        else => null,
    };
}

fn argType(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => "string",
        .integer, .float, .number_string => "number",
        .bool => "boolean",
        .object => "object",
        .array => "array",
        .null => "null",
    };
}

fn requireStr(args: std.json.ObjectMap, key: []const u8) ![]const u8 {
    const v = args.get(key) orelse return error.Missing;
    return switch (v) { .string => |ss| ss, else => error.BadType };
}


fn toolOk(w: *std.Io.Writer, id: std.json.Value, text: []const u8) !void {
    try w.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
    try std.json.Stringify.value(id, .{}, w);
    try w.writeAll(",\"result\":{\"content\":[{\"type\":\"text\",\"text\":");
    try std.json.Stringify.value(text, .{}, w);
    try w.writeAll("}]}}\n");
    try w.flush();
}

fn toolFail(w: *std.Io.Writer, id: std.json.Value, text: []const u8) !void {
    try w.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
    try std.json.Stringify.value(id, .{}, w);
    try w.writeAll(",\"result\":{\"isError\":true,\"content\":[{\"type\":\"text\",\"text\":");
    try std.json.Stringify.value(text, .{}, w);
    try w.writeAll("}]}}\n");
    try w.flush();
}

fn redactText(alloc: std.mem.Allocator, text: []const u8, patterns: []const []const u8) ![]u8 {
    if (patterns.len == 0) return try alloc.dupe(u8, text);
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < text.len) {
        var matched = false;
        for (patterns) |pat| {
            if (pat.len == 0) continue;
            if (i + pat.len <= text.len and std.mem.eql(u8, text[i .. i + pat.len], pat)) {
                try out.appendSlice(alloc, "[REDACTED]");
                i += pat.len;
                matched = true;
                break;
            }
        }
        if (!matched) {
            try out.append(alloc, text[i]);
            i += 1;
        }
    }
    return try out.toOwnedSlice(alloc);
}

fn finishTool(w: *std.Io.Writer, alloc: std.mem.Allocator, id: std.json.Value, r: client.CommandCapture, redact: []const []const u8) !void {
    defer alloc.free(r.text);
    const text = redactText(alloc, r.text, redact) catch r.text;
    const owned = text.ptr != r.text.ptr;
    defer if (owned) alloc.free(text);
    if (r.ok) try toolOk(w, id, text) else try toolFail(w, id, text);
}

fn toolAllowed(allow: ?[]const []const u8, deny: ?[]const []const u8, name: []const u8) bool {
    if (deny) |dlist| {
        for (dlist) |d| if (std.mem.eql(u8, d, name)) return false;
    }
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

fn tokenEql(a: []const u8, b: []const u8) bool {
    if (a.len != b.len or a.len == 0) return false;
    var diff: u8 = 0;
    for (a, b) |x, y| diff |= x ^ y;
    return diff == 0;
}

const parse_err_line = "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32700,\"message\":\"Parse error\"}}\n";

/// Reads one newline-delimited line (delimiter consumed). Returns null at EOF.
/// A line longer than the reader buffer is drained to the newline and reported
/// as a JSON-RPC parse error, returning an empty slice so the caller continues.
fn readLine(r: *std.Io.Reader, err_w: *std.Io.Writer) !?[]u8 {
    return r.takeDelimiter('\n') catch |e| switch (e) {
        error.StreamTooLong => {
            _ = r.discardDelimiterInclusive('\n') catch {};
            try err_w.writeAll(parse_err_line);
            try err_w.flush();
            return "";
        },
        error.ReadFailed => return error.ReadFailed,
    };
}

fn runTool(w: *std.Io.Writer, io: std.Io, alloc: std.mem.Allocator, sock_path: []const u8, id: std.json.Value, name: []const u8, args: std.json.ObjectMap, read_only: bool, allow: ?[]const []const u8, deny: ?[]const []const u8, redact: []const []const u8, require_approval: bool, approved: bool) !void {
    var known = false;
    for (tools) |t| {
        if (std.mem.eql(u8, t.name, name)) {
            known = true;
            if (read_only and t.mut) { try toolFail(w, id, "denied: read-only mode"); return; }
            break;
        }
    }
    if (!known or !toolAllowed(allow, deny, name)) {
        if (read_only) { try toolFail(w, id, "denied: unknown or disallowed tool in read-only mode"); return; }
        try toolFail(w, id, "denied: unknown or disallowed tool"); return;
    }
    for (tools) |t| {
        if (std.mem.eql(u8, t.name, name)) {
            if (require_approval and t.mut and !approved) { try toolFail(w, id, "approval required: set _meta.approved=true to run mutating tool"); return; }
            break;
        }
    }
    if (std.mem.eql(u8, name, "list_panes")) {
        const r = client.runCommandCapture(alloc, sock_path, .list_json, "") catch |e| { try toolFail(w, id, @errorName(e)); return; };
        try finishTool(w, alloc, id, r, redact);
    } else if (std.mem.eql(u8, name, "create_pane")) {
        const session = getStr(args, "session") orelse "default";
        const dir_in = getStr(args, "cwd") orelse "";
        const dir: []const u8 = if (dir_in.len == 0) "" else blk: {
            if (std.fs.path.isAbsolute(dir_in)) break :blk dir_in;
            break :blk std.Io.Dir.cwd().realPathFileAlloc(io, dir_in, alloc) catch {
                try toolFail(w, id, "invalid cwd (relative to mcp server cwd); use an absolute path");
                return;
            };
        };
        defer if (dir_in.len > 0 and !std.fs.path.isAbsolute(dir_in)) alloc.free(dir);
        const r = client.runCommandCaptureWithDir(alloc, sock_path, .new_window, session, dir) catch |e| { try toolFail(w, id, @errorName(e)); return; };
        try finishTool(w, alloc, id, r, redact);
    } else if (std.mem.eql(u8, name, "send_input")) {
        const target = getStr(args, "pane") orelse getStr(args, "session") orelse "default";
        const keys = getStr(args, "keys") orelse getStr(args, "text") orelse "";
        const r = client.runCommandCaptureWithDir(alloc, sock_path, .send_keys, target, keys) catch |e| { try toolFail(w, id, @errorName(e)); return; };
        try finishTool(w, alloc, id, r, redact);
    } else if (std.mem.eql(u8, name, "read_pane_output")) {
        const target = getStr(args, "pane") orelse "default";
        var dir_buf: [9]u8 = undefined;
        dir_buf[0] = 0; // plain
        const nlines: i32 = if (args.get("lines")) |_| blk: {
            const v = getInt(args, "lines") orelse {
                try toolFail(w, id, "invalid argument: lines must be an integer");
                return;
            };
            if (v <= 0 or v > 2000) {
                try toolFail(w, id, "invalid argument: lines out of range (1-2000)");
                return;
            }
            break :blk @intCast(v);
        } else 0;
        const start: i32 = if (nlines > 0) -nlines else 0;
        std.mem.writeInt(i32, dir_buf[1..5], start, .little);
        std.mem.writeInt(i32, dir_buf[5..9], -1, .little);
        const r = client.runCommandCaptureWithDir(alloc, sock_path, .capture_pane, target, dir_buf[0..]) catch |e| { try toolFail(w, id, @errorName(e)); return; };
        try finishTool(w, alloc, id, r, redact);
    } else if (std.mem.eql(u8, name, "close_pane")) {
        const target = getStr(args, "pane") orelse "default";
        const r = client.runCommandCapture(alloc, sock_path, .kill_pane, target) catch |e| { try toolFail(w, id, @errorName(e)); return; };
        try finishTool(w, alloc, id, r, redact);
    } else if (std.mem.eql(u8, name, "wait_for_prompt")) {
        const target = getStr(args, "pane") orelse "default";
        const timeout_ms: i64 = if (args.get("timeout_ms")) |_| blk: {
            const v = getInt(args, "timeout_ms") orelse {
                try toolFail(w, id, "invalid argument: timeout_ms must be an integer");
                return;
            };
            if (v < 0 or v > 600000) {
                try toolFail(w, id, "invalid argument: timeout_ms out of range (0-600000)");
                return;
            }
            break :blk v;
        } else 2000;
        var tbuf: [16]u8 = undefined;
        const ts = std.fmt.bufPrint(&tbuf, "{d}", .{timeout_ms}) catch "2000";
        {
            const r = client.runCommandCaptureWithDir(alloc, sock_path, .wait_idle, target, ts) catch |e| { try toolFail(w, id, @errorName(e)); return; };
            defer alloc.free(r.text);
            if (!r.ok) { try toolFail(w, id, r.text); return; }
        }
        var dir_buf: [9]u8 = undefined;
        dir_buf[0] = 0;
        std.mem.writeInt(i32, dir_buf[1..5], -20, .little);
        std.mem.writeInt(i32, dir_buf[5..9], -1, .little);
        const r = client.runCommandCaptureWithDir(alloc, sock_path, .capture_pane, target, dir_buf[0..]) catch |e| { try toolFail(w, id, @errorName(e)); return; };
        try finishTool(w, alloc, id, r, redact);
    } else if (std.mem.eql(u8, name, "split_pane")) {
        const target = getStr(args, "pane") orelse getStr(args, "session") orelse "default";
        const direction = requireStr(args, "direction") catch |e| {
            try toolFail(w, id, if (e == error.Missing) "missing argument: direction" else "invalid argument: direction must be a string");
            return;
        };
        const vertical = if (std.mem.eql(u8, direction, "vertical")) true
            else if (std.mem.eql(u8, direction, "horizontal")) false
            else {
                try toolFail(w, id, "invalid argument: direction must be \"horizontal\" or \"vertical\"");
                return;
            };
        const percent: u8 = if (args.get("percent")) |_| blk: {
            const v = getInt(args, "percent") orelse {
                try toolFail(w, id, "invalid argument: percent must be an integer");
                return;
            };
            if (v < 1 or v > 99) {
                try toolFail(w, id, "invalid argument: percent out of range (1-99)");
                return;
            }
            break :blk @intCast(v);
        } else 0;
        const cwd = getStr(args, "cwd") orelse "";
        if (args.get("cwd")) |_| {
            if (argType(args, "cwd") == null or !std.mem.eql(u8, argType(args, "cwd").?, "string")) {
                try toolFail(w, id, "invalid argument: cwd must be a string");
                return;
            }
        }
        var payload = std.ArrayList(u8).empty;
        defer payload.deinit(alloc);
        try payload.append(alloc, @intFromEnum(if (vertical) protocol.Action.split_vertical else protocol.Action.split_horizontal));
        var flags: u8 = 0;
        if (percent != 0) flags |= 4;
        try payload.append(alloc, flags);
        if (percent != 0) try payload.append(alloc, percent);
        if (cwd.len > 0) try payload.appendSlice(alloc, cwd);
        const r = client.runCommandCaptureWithDir(alloc, sock_path, .do_action, target, payload.items) catch |e| { try toolFail(w, id, @errorName(e)); return; };
        try finishTool(w, alloc, id, r, redact);
    } else if (std.mem.eql(u8, name, "resize_pane")) {
        const target = getStr(args, "pane") orelse getStr(args, "session") orelse "default";
        const direction = requireStr(args, "direction") catch |e| {
            try toolFail(w, id, if (e == error.Missing) "missing argument: direction" else "invalid argument: direction must be a string");
            return;
        };
        const dir: u8 = if (std.mem.eql(u8, direction, "left")) 0
            else if (std.mem.eql(u8, direction, "down")) 1
            else if (std.mem.eql(u8, direction, "up")) 2
            else if (std.mem.eql(u8, direction, "right")) 3
            else {
                try toolFail(w, id, "invalid argument: direction must be one of left,right,up,down");
                return;
            };
        const percent: u8 = if (args.get("percent")) |_| blk: {
            const v = getInt(args, "percent") orelse {
                try toolFail(w, id, "invalid argument: percent must be an integer");
                return;
            };
            if (v < 1 or v > 100) {
                try toolFail(w, id, "invalid argument: percent out of range (1-100)");
                return;
            }
            break :blk @intCast(v);
        } else 10;
        const payload = [_]u8{ @intFromEnum(protocol.Action.resize_pane), dir, percent };
        const r = client.runCommandCaptureWithDir(alloc, sock_path, .do_action, target, &payload) catch |e| { try toolFail(w, id, @errorName(e)); return; };
        try finishTool(w, alloc, id, r, redact);
    } else if (std.mem.eql(u8, name, "rename_pane")) {
        const target = getStr(args, "pane") orelse getStr(args, "session") orelse "default";
        const new_name = requireStr(args, "name") catch |e| {
            try toolFail(w, id, if (e == error.Missing) "missing argument: name" else "invalid argument: name must be a string");
            return;
        };
        if (new_name.len == 0 or new_name.len > 64) {
            try toolFail(w, id, "invalid argument: name length must be 1-64");
            return;
        }
        const r = client.runCommandCaptureWithDir(alloc, sock_path, .rename_pane, target, new_name) catch |e| { try toolFail(w, id, @errorName(e)); return; };
        try finishTool(w, alloc, id, r, redact);
    } else if (std.mem.eql(u8, name, "zoom_pane")) {
        const target = getStr(args, "pane") orelse getStr(args, "session") orelse "default";
        const payload = [_]u8{@intFromEnum(protocol.Action.zoom_toggle)};
        const r = client.runCommandCaptureWithDir(alloc, sock_path, .do_action, target, &payload) catch |e| { try toolFail(w, id, @errorName(e)); return; };
        try finishTool(w, alloc, id, r, redact);
    } else if (std.mem.eql(u8, name, "send_signal")) {
        const target = getStr(args, "pane") orelse getStr(args, "session") orelse "default";
        const sig = requireStr(args, "signal") catch |e| {
            try toolFail(w, id, if (e == error.Missing) "missing argument: signal" else "invalid argument: signal must be a string");
            return;
        };
        if (std.mem.eql(u8, sig, "ctrl_c")) {
            const r = client.runCommandCaptureWithDir(alloc, sock_path, .send_keys, target, "\x03") catch |e| { try toolFail(w, id, @errorName(e)); return; };
            try finishTool(w, alloc, id, r, redact);
        } else if (std.mem.eql(u8, sig, "ctrl_d")) {
            const r = client.runCommandCaptureWithDir(alloc, sock_path, .send_keys, target, "\x04") catch |e| { try toolFail(w, id, @errorName(e)); return; };
            try finishTool(w, alloc, id, r, redact);
        } else if (std.mem.eql(u8, sig, "ctrl_z")) {
            const r = client.runCommandCaptureWithDir(alloc, sock_path, .send_keys, target, "\x1a") catch |e| { try toolFail(w, id, @errorName(e)); return; };
            try finishTool(w, alloc, id, r, redact);
        } else if (std.mem.eql(u8, sig, "sigint") or std.mem.eql(u8, sig, "sigterm") or std.mem.eql(u8, sig, "sighup") or std.mem.eql(u8, sig, "sigkill")) {
            const r = client.runCommandCaptureWithDir(alloc, sock_path, .signal_pane, target, sig) catch |e| { try toolFail(w, id, @errorName(e)); return; };
            try finishTool(w, alloc, id, r, redact);
        } else {
            try toolFail(w, id, "invalid argument: signal must be one of ctrl_c,ctrl_d,ctrl_z,sigint,sigterm,sighup,sigkill");
            return;
        }
    }
}

pub fn run(io: std.Io, alloc: std.mem.Allocator, sock_path: []const u8, read_only: bool, allow: ?[]const []const u8, deny: ?[]const []const u8, token: ?[]const u8, require_approval: bool) !void {
    if (token) |t| {
        if (t.len == 0) return error.InvalidToken;
    }
    var in_buf: [1024 * 64]u8 = undefined;
    var stdin_r = std.Io.File.stdin().reader(io, &in_buf);
    var out_buf: [1024 * 16]u8 = undefined;
    var stdout_w = std.Io.File.stdout().writer(io, &out_buf);
    const w = &stdout_w.interface;
    var initialized = false;

    while (true) {
        const line = (try readLine(&stdin_r.interface, w)) orelse break;
        if (line.len == 0) continue;
        var parsed = std.json.parseFromSlice(std.json.Value, alloc, line, .{}) catch {
            try w.writeAll(parse_err_line);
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
                if (!tokenEql(got, want)) {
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
                if (read_only and t.mut) continue;
                if (!toolAllowed(allow, deny, t.name)) continue;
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
            const redact_patterns: []const []const u8 = if (token) |t| &[_][]const u8{t} else &.{};
            const approved = blk: {
                const meta_v = params.get("_meta") orelse break :blk false;
                const meta = switch (meta_v) { .object => |o| o, else => break :blk false };
                const av = meta.get("approved") orelse break :blk false;
                break :blk switch (av) { .bool => |b| b, else => false };
            };
            try runTool(w, io, alloc, sock_path, id, tname, targs, read_only, allow, deny, redact_patterns, require_approval, approved);
        } else if (obj.get("id") != null) {
            try sendErr(w, id, -32601, "Method not found");
        }
    }
}


test "mcp readLine consumes newline, handles oversized line and EOF" {
    // Normal multi-line input, blank line, and a final line without newline.
    const fixed_buf = "{\"a\":1}\n\n{\"b\":2}\nlast";
    var r_fixed = std.Io.Reader.fixed(fixed_buf);
    var out_buf: [256]u8 = undefined;
    var out_w = std.Io.Writer.fixed(&out_buf);
    try std.testing.expectEqualStrings("{\"a\":1}", (try readLine(&r_fixed, &out_w)).?);
    try std.testing.expectEqualStrings("", (try readLine(&r_fixed, &out_w)).?);
    try std.testing.expectEqualStrings("{\"b\":2}", (try readLine(&r_fixed, &out_w)).?);
    try std.testing.expectEqualStrings("last", (try readLine(&r_fixed, &out_w)).?);
    try std.testing.expect((try readLine(&r_fixed, &out_w)) == null);
    try std.testing.expectEqual(@as(usize, 0), out_w.buffered().len);

    // Oversized line (> reader buffer): parse error emitted, line drained, next line readable.
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        const f = try tmp.dir.createFile(io, "in", .{});
        defer f.close(io);
        var big: [200]u8 = undefined;
        @memset(big[0..150], 'x');
        big[150] = '\n';
        const tail = "{\"id\":2}\n";
        @memcpy(big[151 .. 151 + tail.len], tail);
        try f.writeStreamingAll(io, big[0 .. 151 + tail.len]);
    }
    const in_file = try tmp.dir.openFile(io, "in", .{});
    defer in_file.close(io);
    var small_buf: [64]u8 = undefined;
    var fr = in_file.reader(io, &small_buf);
    var err_buf: [256]u8 = undefined;
    var err_w = std.Io.Writer.fixed(&err_buf);
    try std.testing.expectEqualStrings("", (try readLine(&fr.interface, &err_w)).?);
    try std.testing.expectEqualStrings(parse_err_line, err_w.buffered());
    try std.testing.expectEqualStrings("{\"id\":2}", (try readLine(&fr.interface, &err_w)).?);
    try std.testing.expect((try readLine(&fr.interface, &err_w)) == null);
}

test "mcp new tool arg validation returns isError" {
    const alloc = std.testing.allocator;
    const id = std.json.Value{ .number_string = "1" };

    const cases = [_]struct { name: []const u8, args: []const u8, needle: []const u8 }{
        .{ .name = "split_pane", .args = "{}", .needle = "missing argument: direction" },
        .{ .name = "split_pane", .args = "{\"direction\":\"diagonal\"}", .needle = "direction must be" },
        .{ .name = "resize_pane", .args = "{}", .needle = "missing argument: direction" },
        .{ .name = "resize_pane", .args = "{\"direction\":\"left\",\"percent\":0}", .needle = "percent out of range" },
        .{ .name = "rename_pane", .args = "{}", .needle = "missing argument: name" },
        .{ .name = "rename_pane", .args = "{\"name\":\"\"}", .needle = "name length" },
        .{ .name = "read_pane_output", .args = "{\"lines\":0}", .needle = "lines out of range" },
        .{ .name = "wait_for_prompt", .args = "{\"timeout_ms\":-1}", .needle = "timeout_ms out of range" },
        .{ .name = "send_signal", .args = "{}", .needle = "missing argument: signal" },
        .{ .name = "send_signal", .args = "{\"signal\":\"boom\"}", .needle = "signal must be one of" },
    };

    for (cases) |tc| {
        var out: [1024]u8 = undefined;
        var out_fw = std.Io.Writer.fixed(&out);
        var args_parsed = try std.json.parseFromSlice(std.json.Value, alloc, tc.args, .{});
        defer args_parsed.deinit();
        try runTool(&out_fw, std.testing.io, alloc, "/nonexistent", id, tc.name, args_parsed.value.object, false, null, null, &.{}, false, false);
        const got = out_fw.buffered();
        try std.testing.expect(std.mem.indexOf(u8, got, "\"isError\":true") != null);
        try std.testing.expect(std.mem.indexOf(u8, got, tc.needle) != null);
    }

    // valid args pass validation and reach command dispatch (socket error, not arg error)
    const ok_cases = [_]struct { name: []const u8, args: []const u8 }{
        .{ .name = "split_pane", .args = "{\"direction\":\"vertical\"}" },
        .{ .name = "resize_pane", .args = "{\"direction\":\"left\",\"percent\":10}" },
        .{ .name = "rename_pane", .args = "{\"name\":\"n\"}" },
        .{ .name = "zoom_pane", .args = "{}" },
        .{ .name = "send_signal", .args = "{\"signal\":\"ctrl_c\"}" },
        .{ .name = "send_signal", .args = "{\"signal\":\"sigterm\"}" },
    };
    for (ok_cases) |tc| {
        var out: [1024]u8 = undefined;
        var out_fw = std.Io.Writer.fixed(&out);
        var args_parsed = try std.json.parseFromSlice(std.json.Value, alloc, tc.args, .{});
        defer args_parsed.deinit();
        try runTool(&out_fw, std.testing.io, alloc, "/nonexistent", id, tc.name, args_parsed.value.object, false, null, null, &.{}, false, false);
        const got = out_fw.buffered();
        try std.testing.expect(std.mem.indexOf(u8, got, "\"isError\":true") != null);
        try std.testing.expect(std.mem.indexOf(u8, got, "invalid argument") == null);
        try std.testing.expect(std.mem.indexOf(u8, got, "missing argument") == null);
    }
}

test "mcp allowlist filters tools and token lookup reads _meta" {
    try std.testing.expect(toolAllowed(null, null, "list_panes"));
    const allow = [_][]const u8{ "list_panes", "read_pane_output" };
    try std.testing.expect(toolAllowed(&allow, null, "list_panes"));
    try std.testing.expect(!toolAllowed(&allow, null, "close_pane"));
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"_meta\":{\"token\":\"abc\"}}", .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try std.testing.expectEqualStrings("abc", requestToken(obj).?);
    try std.testing.expect(requestToken(null) == null);
    
    // Denied/unknown tools must report isError rather than an empty success.
    var out: [1024]u8 = undefined;
    var out_fw = std.Io.Writer.fixed(&out);
    var args_parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{}", .{});
    defer args_parsed.deinit();
    try runTool(&out_fw, std.testing.io, std.testing.allocator, "/nonexistent", std.json.Value{ .number_string = "1" }, "close_pane", args_parsed.value.object, true, null, null, &.{}, false, false);
    try std.testing.expect(std.mem.indexOf(u8, out_fw.buffered(), "\"isError\":true") != null);
}
