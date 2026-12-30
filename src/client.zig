//! Attached client: raw mode, Ctrl-A prefix keymap, poll loop, compositor.
//! Also one-shot commands and detached-server spawning (libc externs here
//! only for daemon spawn; PTY/socket primitives live in pty.zig).
const std = @import("std");
const protocol = @import("protocol.zig");
const vt = @import("vt.zig");
const pty = @import("pty.zig");
const config = @import("config.zig");

const c = std.c;

extern "c" fn fork() c_int;
extern "c" fn setsid() c_int;
extern "c" fn open(path: [*:0]const u8, flags: c_int, mode: u32) c_int;
extern "c" fn dup2(old: c_int, new: c_int) c_int;
extern "c" fn execve(path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) c_int;
extern "c" var environ: [*:null]?[*:0]u8;
extern "c" fn signal(signum: c_int, handler: usize) usize;
extern "c" fn pipe(fds: *[2]c_int) c_int;
extern "c" fn isatty(fd: c_int) c_int;
extern "c" fn getenv(name: [*:0]const u8) ?[*:0]u8;

extern "c" fn cfmakeraw(t: *std.posix.termios) void;

var saved_termios: std.posix.termios = undefined;
var saved_valid = false;
var winch_w: c_int = -1;

fn onWinch(sig: c_int) callconv(.c) void {
    _ = sig;
    if (winch_w >= 0) {
        var b: [1]u8 = .{1};
        _ = c.write(winch_w, &b, 1);
    }
}
fn onFatal(sig: c_int) callconv(.c) void {
    if (saved_valid) std.posix.tcsetattr(0, .NOW, saved_termios) catch {};
    c._exit(128 + @as(c_int, @intCast(sig & 0x3f)));
}
fn installSignals(pipe_w: c_int) void {
    winch_w = pipe_w;
    _ = signal(@intFromEnum(std.posix.SIG.WINCH), @intFromPtr(&onWinch));
    _ = signal(@intFromEnum(std.posix.SIG.INT), @intFromPtr(&onFatal));
    _ = signal(@intFromEnum(std.posix.SIG.TERM), @intFromPtr(&onFatal));
    _ = signal(@intFromEnum(std.posix.SIG.HUP), @intFromPtr(&onFatal));
}

fn makeRaw() bool {
    if (isatty(0) == 0) return false;
    saved_termios = std.posix.tcgetattr(0) catch return false;
    var t = saved_termios;
    cfmakeraw(&t); // sets VMIN=1, VTIME=0 and all raw flags per libc
    std.posix.tcsetattr(0, .NOW, t) catch return false;
    saved_valid = true;
    return true;
}
fn restoreTermios() void {
    if (saved_valid) {
        std.posix.tcsetattr(0, .NOW, saved_termios) catch {};
        saved_valid = false;
    }
    _ = c.write(1, "\x1b]2;\x07\x1b[0 q\x1b[?25h\x1b[0m\r\n", "\x1b]2;\x07\x1b[0 q\x1b[?25h\x1b[0m\r\n".len);
}

pub fn spawnDetachedServer(sock_path: []const u8, custom: bool) void {
    var exe_buf: [256]u8 = undefined;
    const exe = pty.selfExePath(&exe_buf) orelse return;
    var exe_z: [exe_buf.len + 1]u8 = undefined; // room for the NUL even at max path length
    @memcpy(exe_z[0..exe.len], exe);
    exe_z[exe.len] = 0;
    var sock_z: [256]u8 = undefined;
    if (sock_path.len >= sock_z.len) return;
    @memcpy(sock_z[0..sock_path.len], sock_path);
    sock_z[sock_path.len] = 0;
    const pid = fork();
    if (pid != 0) return; // parent (or fork failed): caller retries connect
    _ = setsid();
    const devnull = open("/dev/null", 2, 0); // O_RDWR
    if (devnull >= 0) {
        _ = dup2(devnull, 0);
        _ = dup2(devnull, 1);
        _ = dup2(devnull, 2);
    }
    pty.ignoreSigpipe();
    _ = signal(@intFromEnum(std.posix.SIG.WINCH), 1); // SIGWINCH ignore in daemon
    if (custom) {
        const argv = [_]?[*:0]const u8{ @ptrCast(&exe_z), "-S", @ptrCast(&sock_z), "server", "start", null };
        _ = execve(@ptrCast(&exe_z), @ptrCast(&argv), @ptrCast(environ));
    } else {
        const argv = [_]?[*:0]const u8{ @ptrCast(&exe_z), "server", "start", null };
        _ = execve(@ptrCast(&exe_z), @ptrCast(&argv), @ptrCast(environ));
    }
    c._exit(127);
}

pub fn serverRunning(path: []const u8) bool {
    if (pty.connectUnix(path)) |fd| {
        pty.closeFd(fd);
        return true;
    } else |_| {
        return false;
    }
}

pub fn stopServer(alloc: std.mem.Allocator, sock_path: []const u8) void {
    const fd = pty.connectUnix(sock_path) catch return;
    defer pty.closeFd(fd);
    sendHello(alloc, fd, .{ .mode = .command, .cmd = .kill_server, .cols = 0, .rows = 0, .name = "", .dir = "" }) catch return;
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);
    var tmp: [256]u8 = undefined;
    while (true) {
        if (protocol.parseFrame(buf.items) catch null) |f| {
            if (f.tag == .result or f.tag == .err) return;
            buf.replaceRange(alloc, 0, f.consumed, &.{}) catch return;
            continue;
        }
        const n = pty.readFd(fd, &tmp) catch return;
        if (n == 0) return;
        buf.appendSlice(alloc, tmp[0..n]) catch return;
    }
}

/// Connect, spawning the daemon if needed. Only a proven-stale socket file
/// (no listener, ECONNREFUSED) is removed; a live server is never unlinked.
pub fn ensureServer(alloc: std.mem.Allocator, path: []const u8) !void {
    const def = pty.socketPathNamed(alloc, null, null) catch null;
    defer if (def) |d| alloc.free(d);
    const custom = if (def) |d| !std.mem.eql(u8, d, path) else true;
    var spawned = false;
    var attempt: usize = 0;
    while (attempt < 40) : (attempt += 1) {
        switch (pty.probeSocket(path)) {
            .live => return,
            .stale => {
                if (!spawned) {
                    pty.unlinkPath(path);
                    spawnDetachedServer(path, custom);
                    spawned = true;
                }
            },
            .missing => {
                if (!spawned) {
                    spawnDetachedServer(path, custom);
                    spawned = true;
                }
            },
            .denied, .other => {
                if (!spawned) return error.NoServer;
            },
        }
        pty.sleepMs(50);
    }
    return error.NoServer;
}

fn sendFrame(alloc: std.mem.Allocator, fd: i32, tag: protocol.Tag, payload: []const u8) !void {
    var stack = std.heap.stackFallback(4096, alloc);
    const a = stack.get();
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(a);
    try protocol.appendFrame(a, &buf, tag, payload);
    try pty.writeAll(fd, buf.items);
}

fn sendHello(alloc: std.mem.Allocator, fd: i32, h: protocol.Hello) !void {
    const p = try protocol.helloPayload(alloc, h);
    defer alloc.free(p);
    try sendFrame(alloc, fd, .hello, p);
}

fn collectClientEnv(alloc: std.mem.Allocator, env: *const std.process.Environ.Map) !?[]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    for (protocol.client_env_names) |name| {
        const value = env.get(name) orelse continue;
        if (std.mem.indexOfScalar(u8, value, 0) != null) {
            out.deinit(alloc);
            return null;
        }
        if (out.items.len + name.len + 1 + value.len + 1 > protocol.max_client_env) {
            out.deinit(alloc);
            return null;
        }
        try out.appendSlice(alloc, name);
        try out.append(alloc, '=');
        try out.appendSlice(alloc, value);
        try out.append(alloc, 0);
    }
    return try out.toOwnedSlice(alloc);
}

/// Build the OSC 52 sequence that hands `text` to the outer terminal.

fn clipboardSeq(alloc: std.mem.Allocator, text: []const u8) ![]u8 {
    const enc = std.base64.standard.Encoder;
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, "\x1b]52;c;");
    const b64 = try out.addManyAsSlice(alloc, enc.calcSize(text.len));
    _ = enc.encode(b64, text);
    try out.append(alloc, 0x07);
    return out.toOwnedSlice(alloc);
}

/// Yank text to the system clipboard: the X/Wayland helpers first (terminals
/// like st ignore OSC 52 unless configured) and OSC 52 last, so a terminal that
/// supports it keeps the text after the helper exits.
fn writeClipboard(io: std.Io, alloc: std.mem.Allocator, text: []const u8) !void {
    copyExternal(io, text);
    const seq = try clipboardSeq(alloc, text);
    defer alloc.free(seq);
    try pty.writeAllRaw(1, seq);
}

fn copyExternal(io: std.Io, text: []const u8) void {
    const tries = [_][]const []const u8{
        &.{ "xclip", "-selection", "clipboard", "-in" },
        &.{ "xsel", "-b", "-i" },
        &.{"wl-copy"},
    };
    for (tries) |argv| {
        var child = std.process.spawn(io, .{
            .argv = argv,
            .stdin = .pipe,
            .stdout = .ignore,
            .stderr = .ignore,
        }) catch continue;
        if (child.stdin) |in| {
            in.writeStreamingAll(io, text) catch {};
            in.close(io);
            child.stdin = null;
        }
        const pid_raw = child.id orelse continue;
        const pid: c_int = @intCast(pid_raw);
        var waited: i32 = 0;
        var done = false;
        var ok = false;
        while (waited < 2000) : (waited += 50) {
            var status: c_int = 0;
            const rc = c.waitpid(pid, &status, c.W.NOHANG);
            if (rc == pid) {
                done = true;
                const st: u32 = @bitCast(status);
                ok = c.W.IFEXITED(st) and c.W.EXITSTATUS(st) == 0;
                break;
            }
            if (rc < 0) {
                done = true;
                break;
            }
            pty.sleepMs(50);
        }
        if (!done) {
            pty.killPid(pid, @intCast(@intFromEnum(std.posix.SIG.TERM)));
            var status: c_int = 0;
            _ = c.waitpid(pid, &status, 0);
        }
        child.id = null;
        if (ok) return;
    }
}


fn queryCommand(alloc: std.mem.Allocator, sock_path: []const u8, cmd: protocol.CmdKind, name: []const u8) ![]u8 {
    try ensureServer(alloc, sock_path);
    const fd = try pty.connectUnix(sock_path);
    defer pty.closeFd(fd);
    try sendHello(alloc, fd, .{ .mode = .command, .cmd = cmd, .cols = 0, .rows = 0, .name = name });
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);
    var tmp: [8192]u8 = undefined;
    while (true) {
        if (try protocol.parseFrame(buf.items)) |f| {
            switch (f.tag) {
                .result => return try alloc.dupe(u8, f.payload),
                .err => return error.CommandFailed,
                else => {},
            }
            try buf.replaceRange(alloc, 0, f.consumed, &.{});
            continue;
        }
        const n = pty.readFd(fd, &tmp) catch return error.CommandFailed;
        if (n == 0) return error.CommandFailed;
        try buf.appendSlice(alloc, tmp[0..n]);
    }
}

/// One-shot command (session new/list/kill, server kill). Returns process exit code.
pub fn runCommand(alloc: std.mem.Allocator, sock_path: []const u8, cmd: protocol.CmdKind, name: []const u8) !u8 {
    return runCommandWithDir(alloc, sock_path, cmd, name, "");
}

pub fn runCommandWithDir(alloc: std.mem.Allocator, sock_path: []const u8, cmd: protocol.CmdKind, name: []const u8, dir: []const u8) !u8 {
    try ensureServer(alloc, sock_path);
    const fd = try pty.connectUnix(sock_path);
    defer pty.closeFd(fd);
    try sendHello(alloc, fd, .{ .mode = .command, .cmd = cmd, .cols = 0, .rows = 0, .name = name, .dir = dir });
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);
    var tmp: [8192]u8 = undefined;
    while (true) {
        if (try protocol.parseFrame(buf.items)) |f| {
            switch (f.tag) {
                .result => {
                    if (f.payload.len > 0) {
                        try pty.writeAllRaw(1, f.payload);
                        if (f.payload[f.payload.len - 1] != '\n') try pty.writeAllRaw(1, "\n");
                    }
                    return 0;
                },
                .err => {
                    std.debug.print("climux: {s}\n", .{f.payload});
                    return 1;
                },
                else => {},
            }
            try buf.replaceRange(alloc, 0, f.consumed, &.{});
            continue;
        }
        const n = pty.readFd(fd, &tmp) catch return 1;
        if (n == 0) return 1;
        try buf.appendSlice(alloc, tmp[0..n]);
    }
}

pub fn runCommandCapture(alloc: std.mem.Allocator, sock_path: []const u8, cmd: protocol.CmdKind, name: []const u8) !CommandCapture {
    return runCommandCaptureWithDir(alloc, sock_path, cmd, name, "");
}

pub const CommandCapture = struct { ok: bool, text: []u8 };

pub fn runCommandCaptureWithDir(alloc: std.mem.Allocator, sock_path: []const u8, cmd: protocol.CmdKind, name: []const u8, dir: []const u8) !CommandCapture {
    try ensureServer(alloc, sock_path);
    const fd = try pty.connectUnix(sock_path);
    defer pty.closeFd(fd);
    try sendHello(alloc, fd, .{ .mode = .command, .cmd = cmd, .cols = 0, .rows = 0, .name = name, .dir = dir });
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);
    var tmp: [8192]u8 = undefined;
    while (true) {
        if (try protocol.parseFrame(buf.items)) |f| {
            switch (f.tag) {
                .result => return .{ .ok = true, .text = try alloc.dupe(u8, f.payload) },
                .err => return .{ .ok = false, .text = try alloc.dupe(u8, f.payload) },
                else => {},
            }
            try buf.replaceRange(alloc, 0, f.consumed, &.{});
            continue;
        }
        const n = pty.readFd(fd, &tmp) catch return error.CommandFailed;
        if (n == 0) return error.CommandFailed;
        try buf.appendSlice(alloc, tmp[0..n]);
    }
}

pub fn runAction(alloc: std.mem.Allocator, sock_path: []const u8, target: []const u8, action_payload: []const u8) !u8 {
    return runCommandWithDir(alloc, sock_path, .do_action, target, action_payload);
}

/// Stream server events as JSON lines until disconnected.
pub fn runEvents(alloc: std.mem.Allocator, sock_path: []const u8) !u8 {
    try ensureServer(alloc, sock_path);
    const fd = try pty.connectUnix(sock_path);
    defer pty.closeFd(fd);
    try sendHello(alloc, fd, .{ .mode = .command, .cmd = .events, .cols = 0, .rows = 0, .name = "" });
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);
    var tmp: [8192]u8 = undefined;
    while (true) {
        if (try protocol.parseFrame(buf.items)) |f| {
            switch (f.tag) {
                .event => {
                    try pty.writeAllRaw(1, f.payload);
                    if (f.payload.len == 0 or f.payload[f.payload.len - 1] != '\n') try pty.writeAllRaw(1, "\n");
                },
                .err => {
                    std.debug.print("climux: {s}\n", .{f.payload});
                    return 1;
                },
                else => {},
            }
            try buf.replaceRange(alloc, 0, f.consumed, &.{});
            continue;
        }
        const n = pty.readFd(fd, &tmp) catch return 1;
        if (n == 0) return 0;
        try buf.appendSlice(alloc, tmp[0..n]);
    }
}

// ---- rendering ----
const PaneState = struct {
    id: u32,
    x: u16,
    y: u16,
    w: u16,
    h: u16,
    active: bool,
    grid: *vt.Grid,
    copy_offset: u32 = 0, // > 0: cells are the copy-mode viewport, suppress output
    copy_view: ?protocol.CopyView = null, // selection rect + copy cursor (viewport coords)
    mouse_mode: u8 = 0, // app-requested mouse tracking bits (vt.mouse_*)
    bracketed_paste: bool = false,
    title: []const u8 = "",
    border_style: u8 = 1,
    reverse_video: bool = false, // DECSCNM
    cursor_style: u8 = 0, // DECSCUSR
    cursor_blink: bool = true, // ?12
    palette: [256]u32 = [_]u32{0} ** 256, // OSC 4 overrides (0 = terminal default)
    kitty_flags: u16 = 0, // kitty keyboard protocol flags
    dead: bool = false,
};

fn freeSnapshot(alloc: std.mem.Allocator, s: protocol.Snapshot) void {
    for (s.panes) |p| {
        alloc.free(p.cells);
        if (p.saved_main) |sm| alloc.free(sm);
        for (p.links) |lnk| alloc.free(lnk);
        if (p.links.len > 0) alloc.free(p.links);
        if (p.images.len > 0) alloc.free(p.images);
        for (p.image_data) |imd| alloc.free(imd.data);
        if (p.image_data.len > 0) alloc.free(p.image_data);
    }
    alloc.free(s.panes);
    if (s.window_names.len > 0) alloc.free(s.window_names);
    if (s.window_flags.len > 0) alloc.free(s.window_flags);
    for (s.links) |lnk| alloc.free(lnk);
    if (s.links.len > 0) alloc.free(s.links);
}

extern "c" fn gethostname(name: [*]u8, len: usize) c_int;

fn hostName(buf: []u8) []const u8 {
    if (buf.len == 0) return "";
    if (gethostname(buf.ptr, buf.len) != 0) return "?";
    const n = std.mem.indexOfScalar(u8, buf, 0) orelse buf.len;
    const dot = std.mem.indexOfScalar(u8, buf[0..n], '.') orelse n;
    return buf[0..dot];
}

fn shortenHome(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    const home_c = getenv("HOME") orelse return try alloc.dupe(u8, path);
    const home = std.mem.span(home_c);
    if (home.len > 1 and std.mem.startsWith(u8, path, home) and (path.len == home.len or path[home.len] == '/')) {
        return std.fmt.allocPrint(alloc, "~{s}", .{path[home.len..]});
    }
    return try alloc.dupe(u8, path);
}

fn statusSgr(theme: []const u8) []const u8 {
    if (std.mem.eql(u8, theme, "light")) return "\x1b[0;30;47m";
    if (std.mem.eql(u8, theme, "high-contrast")) return "\x1b[0;1;97;44m";
    return "\x1b[0;7m"; // dark/default
}
fn borderAccent(theme: []const u8, active: bool) []const u8 {
    if (std.mem.eql(u8, theme, "high-contrast")) return if (active) "\x1b[0;1;96m" else "\x1b[0;37m";
    if (!active) return "\x1b[0;90m";
    if (std.mem.eql(u8, theme, "light")) return "\x1b[0;35m";
    return "\x1b[0;35m";
}


/// Hand a hyperlink to the system opener. Only known schemes are passed on.
fn openUri(io: std.Io, uri: []const u8) void {
    if (!(std.mem.startsWith(u8, uri, "http://") or std.mem.startsWith(u8, uri, "https://") or
        std.mem.startsWith(u8, uri, "mailto:") or std.mem.startsWith(u8, uri, "ftp://"))) return;
    var child = std.process.spawn(io, .{ .argv = &.{ "xdg-open", uri }, .stdout = .ignore, .stderr = .ignore }) catch return;
    _ = child.wait(io) catch {};
}

/// Map a palette-index color through the pane's OSC 4 overrides.
fn resolvePalette(pal: *const [256]u32, col: u32) u32 {
    if (col == vt.default_color or vt.isRgb(col)) return col;
    const o = pal[col & 0xff];
    return if (o != 0) o else col;
}

/// True for C0 control bytes that have no legacy-key ambiguity (not Tab/BS/LF/CR/ESC).
fn isUnambiguousCtrl(b: u8) bool {
    return (b >= 0x01 and b <= 0x07) or b == 0x0b or b == 0x0c or (b >= 0x0e and b <= 0x1a) or (b >= 0x1c and b <= 0x1f);
}

/// Encode a key for the kitty keyboard protocol when the app enabled
/// "disambiguate escape codes" (flag 1) or "report all keys as escape codes"
/// (flag 8). True when `b` was encoded.
fn kittyKey(out: *std.ArrayList(u8), alloc: std.mem.Allocator, flags: u16, b: u8, next: ?u8) bool {
    const disambiguate = flags & 1 != 0;
    const all_keys = flags & 8 != 0;
    if (!disambiguate and !all_keys) return false;
    var tmp: [16]u8 = undefined;
    if (b == 0x1b) { // Alt+key, but never the start of a function-key sequence
        const n = next orelse return false;
        if (n == '[' or n == 'O' or n == 0x1b) return false;
        const base: u16 = switch (n) {
            0x0d => 13,
            0x09 => 9,
            0x7f, 0x08 => 127,
            else => n,
        };
        const s = std.fmt.bufPrint(&tmp, "\x1b[{d};3u", .{base}) catch return false;
        out.appendSlice(alloc, s) catch return false;
        return true;
    }
    // Unmodified Enter/Tab/Backspace stay legacy bytes unless flag 8 asks for
    // every key as CSI u (flag 1 only disambiguates them when modified).
    if (all_keys and (b == 0x0d or b == 0x09 or b == 0x7f or b == 0x08)) {
        const cp: u16 = switch (b) {
            0x0d => 13,
            0x09 => 9,
            else => 127,
        };
        const s = std.fmt.bufPrint(&tmp, "\x1b[{d}u", .{cp}) catch return false;
        out.appendSlice(alloc, s) catch return false;
        return true;
    }
    if (b >= 0x01 and b <= 0x1a and b != '\t' and b != '\r' and b != '\n' and b != 0x08) { // Ctrl+letter
        if (!all_keys) return false; // flag 1 only: unambiguous, keep legacy byte
        const s = std.fmt.bufPrint(&tmp, "\x1b[{d};5u", .{@as(u16, b) + 96}) catch return false;
        out.appendSlice(alloc, s) catch return false;
        return true;
    }
    if (all_keys and b >= 0x20 and b < 0x7f) { // printable ASCII key
        const s = std.fmt.bufPrint(&tmp, "\x1b[{d}u", .{b}) catch return false;
        out.appendSlice(alloc, s) catch return false;
        return true;
    }
    return false;
}

/// Best-effort legacy byte encoding of a kitty `CSI num;mods u` key event
/// (used when the outer terminal speaks the disambiguated protocol but the
/// rest of the input pipeline is byte-based). Null when unmappable.
fn kittyToLegacy(out: *[3]u8, num: u32, mods_raw: u8) ?[]const u8 {
    const mask: u8 = if (mods_raw == 0) 0 else mods_raw - 1;
    const shift = mask & 1 != 0;
    const alt = mask & 2 != 0;
    const ctrl = mask & 4 != 0;
    if (num == 9 and shift and !ctrl and !alt) { // Shift+Tab
        out[0] = 0x1b;
        out[1] = '[';
        out[2] = 'Z';
        return out[0..3];
    }
    var base: u8 = switch (num) {
        9 => '\t',
        13 => '\r',
        27 => 0x1b,
        32 => ' ',
        127 => 0x7f,
        else => blk: {
            if (num < 32 or num > 126) return null;
            break :blk @intCast(num);
        },
    };
    if (ctrl) base = ctrlByte(base);
    if (shift and !ctrl) base = std.ascii.toUpper(base);
    var n: usize = 0;
    if (alt) {
        out[0] = 0x1b;
        n = 1;
    }
    out[n] = base;
    return out[0 .. n + 1];
}

fn ctrlByte(ch: u8) u8 {
    return switch (ch) {
        'a'...'z' => ch - 'a' + 1,
        'A'...'Z' => ch - 'A' + 1,
        '@', '2' => 0,
        '[', '3' => 27,
        '\\', '4' => 28,
        ']', '5' => 29,
        '^', '6' => 30,
        '_', '7' => 31,
        '?', '8' => 127,
        else => ch & 0x1f,
    };
}

const OuterKeys = struct {
    n: usize, // decoded bytes at buf[0..n]
    tail: usize, // incomplete sequence kept at buf[n..][0..tail] for the next read
};

/// Rewrite the outer terminal's kitty CSI-u and modifyOtherKeys
/// (`CSI 27;mod;code~`) sequences to legacy bytes in place. A sequence cut off
/// by the read boundary is left at buf[n..] so the caller can prepend it to
/// the next chunk instead of forwarding a broken fragment to the pane.
fn decodeOuterKeys(buf: []u8) OuterKeys {
    const max_carry = 64;
    var r: usize = 0;
    var w: usize = 0;
    while (r < buf.len) {
        if (buf[r] == 0x1b) {
            if (r + 1 == buf.len) break; // lone trailing ESC: may open a sequence next read
            if (buf[r + 1] == '[') {
                var k = r + 2;
                var params = [_]u32{0} ** 3;
                var np: usize = 0;
                var cur: u32 = 0;
                var ok = true;
                while (k < buf.len and buf[k] >= 0x20 and buf[k] <= 0x3f) : (k += 1) {
                    const ch = buf[k];
                    if (ch >= '0' and ch <= '9') {
                        cur = cur *| 10 +| (ch - '0');
                    } else if (ch == ';') {
                        if (np == params.len) { ok = false; break; }
                        params[np] = cur;
                        np += 1;
                        cur = 0;
                    } else {
                        ok = false;
                        break;
                    }
                }
                if (k == buf.len) break; // no final byte yet: carry the fragment
                if (ok and np < params.len) {
                    params[np] = cur;
                    np += 1;
                    var num: u32 = 0;
                    var m: u32 = 1;
                    var have = false;
                    if (buf[k] == 'u') {
                        num = params[0];
                        if (np >= 2) m = params[1];
                        have = true;
                    } else if (buf[k] == '~' and np == 3 and params[0] == 27) {
                        // modifyOtherKeys: CSI 27 ; modifier ; code ~
                        num = params[2];
                        m = params[1];
                        have = true;
                    }
                    if (have) {
                        var dec: [3]u8 = undefined;
                        if (kittyToLegacy(&dec, num, @intCast(@min(m, 255)))) |bytes| {
                            std.mem.copyForwards(u8, buf[w..][0..bytes.len], bytes);
                            w += bytes.len;
                            r = k + 1;
                            continue;
                        }
                        // recognized but unmappable: pass through unchanged
                        std.mem.copyForwards(u8, buf[w..][0 .. k + 1 - r], buf[r .. k + 1]);
                        w += k + 1 - r;
                        r = k + 1;
                        continue;
                    }
                }
            }
        }
        buf[w] = buf[r];
        w += 1;
        r += 1;
    }
    const tail = buf.len - r;
    // A lone ESC is forwarded at once (panes use it as a key); only a
    // fragment that already opened a CSI sequence is worth carrying.
    if (tail > 1 and tail <= max_carry) {
        std.mem.copyForwards(u8, buf[w..][0..tail], buf[r..]);
        return .{ .n = w, .tail = tail };
    }
    // Nothing carried: flush the rest verbatim.
    std.mem.copyForwards(u8, buf[w..], buf[r..]);
    return .{ .n = w + tail, .tail = 0 };
}

/// DECSCUSR cursor shape adjusted by ?12 (0 = terminal default).
fn cursorShape(style: u8, blink: bool) u8 {
    if (style == 0) return if (blink) 0 else 2; // default blinking, or steady block
    if (!blink and style % 2 == 1) return style + 1; // blinking -> steady variant
    return style;
}

/// Cursor-aware line editing shared by the prompts.
fn leInsert(list: *std.ArrayList(u8), cursor: *usize, alloc: std.mem.Allocator, byte: u8) void {
    list.insert(alloc, cursor.*, byte) catch return;
    cursor.* += 1;
}
fn leBackspace(list: *std.ArrayList(u8), cursor: *usize) void {
    if (cursor.* == 0) return;
    const start = prevCp(list.items, cursor.*);
    for (0..cursor.* - start) |_| _ = list.orderedRemove(start);
    cursor.* = start;
}
fn leDeleteAt(list: *std.ArrayList(u8), cursor: *usize) void {
    if (cursor.* >= list.items.len) return;
    const end = nextCp(list.items, cursor.*);
    for (0..end - cursor.*) |_| _ = list.orderedRemove(cursor.*);
}
fn leDeleteWord(list: *std.ArrayList(u8), cursor: *usize) void {
    var i = cursor.*;
    while (i > 0 and list.items[i - 1] == ' ') i -= 1;
    while (i > 0 and list.items[i - 1] != ' ') i -= 1;
    for (0..cursor.* - i) |_| _ = list.orderedRemove(i);
    cursor.* = i;
}
fn leKillToEnd(list: *std.ArrayList(u8), cursor: usize) void {
    list.shrinkRetainingCapacity(cursor);
}

/// Previous/next UTF-8 codepoint boundary.
fn prevCp(buf: []const u8, i: usize) usize {
    var j: usize = i -| 1;
    while (j > 0 and (buf[j] & 0xC0) == 0x80) j -= 1;
    return j;
}
fn nextCp(buf: []const u8, i: usize) usize {
    if (i >= buf.len) return i;
    var j: usize = i + 1;
    while (j < buf.len and (buf[j] & 0xC0) == 0x80) j += 1;
    return j;
}

/// Recover the window index from a status tab label like " 2:vim!Z ".
fn windowIndexFromLabel(label: []const u8, base_index: u16) ?u16 {
    const t = std.mem.trimStart(u8, label, " ");
    var i: usize = 0;
    while (i < t.len and std.ascii.isDigit(t[i])) i += 1;
    if (i == 0) return null;
    const n = std.fmt.parseInt(u16, t[0..i], 10) catch return null;
    return if (n >= base_index) n - base_index else n;
}

/// Cached output of one `#(...)` status command.
const StatusCmd = struct { cmd: []u8, out: []u8 };

/// Walk history (newest first) from idx until an entry contains query; updates target+cursor.
fn histStep(history: anytype, query: []const u8, idx: *usize, target: *std.ArrayList(u8), cursor: *usize, alloc: std.mem.Allocator) void {
    if (query.len == 0) return;
    while (idx.* < history.len) {
        const h: []const u8 = history[history.len - 1 - idx.*];
        if (std.mem.indexOf(u8, h, query) != null) {
            target.clearRetainingCapacity();
            target.appendSlice(alloc, h) catch {};
            cursor.* = target.items.len;
            return;
        }
        idx.* += 1;
    }
}

/// First line of a command's output, without the trailing CR.
fn statusFirstLine(s: []const u8) []const u8 {
    const line = s[0 .. std.mem.indexOfScalar(u8, s, '\n') orelse s.len];
    return std.mem.trimEnd(u8, line, "\r");
}

/// Length of `buf` with a trailing incomplete UTF-8 sequence dropped, so a
/// byte-budgeted copy never emits half a codepoint.
fn trimIncompleteUtf8(buf: []const u8) usize {
    if (buf.len == 0) return 0;
    var j = buf.len - 1;
    while (j > 0 and (buf[j] & 0xC0) == 0x80) j -= 1;
    const seq_len = std.unicode.utf8ByteSequenceLength(buf[j]) catch return j;
    if (j + seq_len <= buf.len and std.unicode.utf8ValidateSlice(buf[j..])) return buf.len;
    return j;
}
/// Append the part of `text` that fits in the remaining columns (on a UTF-8 boundary).
fn appendClipped(out: *std.ArrayList(u8), alloc: std.mem.Allocator, text: []const u8, col_used: *usize, cols: usize) !void {
    const avail = cols -| col_used.*;
    var take: usize = @min(text.len, avail);
    while (take > 0 and take < text.len and (text[take] & 0xC0) == 0x80) take -= 1;
    try out.appendSlice(alloc, text[0..take]);
    col_used.* += take;
}

fn containsIgnoreCase(hay: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > hay.len) return false;
    var i: usize = 0;
    while (i + needle.len <= hay.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(hay[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn lowerAscii(cp: u21) u21 {
    return if (cp >= 'A' and cp <= 'Z') cp + 32 else cp;
}
fn decodeSearchQ(query: []const u8, out: *[256]u21, case_sensitive: bool) usize {
    var qlen: usize = 0;
    var it: std.unicode.Utf8Iterator = .{ .bytes = query, .i = 0 };
    while (it.nextCodepoint()) |cp| {
        if (qlen >= out.len) break;
        out[qlen] = if (case_sensitive) cp else lowerAscii(cp);
        qlen += 1;
    }
    return qlen;
}

fn drawPaneRows(out: *std.ArrayList(u8), alloc: std.mem.Allocator, p: PaneState, yoff: u16, search_query: []const u8, search_case: bool) !void {
    if (p.w == 0 or p.h == 0) return;
    var qbuf: [256]u21 = undefined;
    const qlen = decodeSearchQ(search_query, &qbuf, search_case);
    const q = qbuf[0..qlen];
    var marks = [_]bool{false} ** 512;
    var last: ?vt.Cell = null;
    var last_link: u16 = 0;
    var cup: [32]u8 = undefined;
    for (0..p.h) |dy| {
        const s = std.fmt.bufPrint(&cup, "\x1b[{d};{d}H", .{ p.y + @as(u16, @intCast(dy)) + 1 + yoff, p.x + 1 }) catch continue;
        try out.appendSlice(alloc, s);
        last = null;
        if (last_link != 0) { try out.appendSlice(alloc, "\x1b]8;;\x07"); last_link = 0; }
        const gw: usize = @min(p.grid.cols, p.w);
        const mlen: usize = @min(gw, marks.len);
        if (q.len > 0) {
            @memset(marks[0..mlen], false);
            var col: usize = 0;
            while (col + q.len <= gw) : (col += 1) {
                var ok = true;
                for (q, 0..) |qc, j| {
                    const x = col + j;
                    const cell = p.grid.cellAt(x, dy);
                    if (cell.cp == 0 and x > 0 and vt.cpWidth(p.grid.cellAt(x - 1, dy).cp) == 2) { ok = false; break; }
                    const raw: u21 = if (cell.cp == 0) ' ' else cell.cp;
                    const cpv = if (search_case) raw else lowerAscii(raw);
                    if (cpv != qc) { ok = false; break; }
                }
                if (ok) {
                    for (q, 0..) |_, j| {
                        const x = col + j;
                        if (x < mlen) marks[x] = true;
                        const w = vt.cpWidth(p.grid.cellAt(x, dy).cp);
                        if (w == 2 and x + 1 < mlen) marks[x + 1] = true;
                    }
                    col += q.len;
                }
            }
        }
        for (0..gw) |dx| {
            var cell = p.grid.cellAt(dx, dy);
            if (cell.cp == 0 and dx > 0) continue; // wide-char continuation: the lead already covers 2 columns
            var in_sel = false;
            if (p.copy_view) |sv| {
                if (dy >= sv.sel_row_start and dy <= sv.sel_row_end) {
                    in_sel = if (!sv.linear)
                        (dx >= sv.sel_col_start and dx <= sv.sel_col_end)
                    else if (sv.sel_row_start == sv.sel_row_end)
                        (dx >= sv.sel_col_start and dx <= sv.sel_col_end)
                    else if (dy == sv.sel_row_start)
                        (dx >= sv.sel_col_start)
                    else if (dy == sv.sel_row_end)
                        (dx <= sv.sel_col_end)
                    else
                        true;
                    if (in_sel) cell.attrs |= vt.attr_reverse;
                }
            }
            if (!in_sel and q.len > 0 and dx < mlen and marks[dx]) {
                cell.attrs |= vt.attr_underline | vt.attr_bold;
            }
            if (p.reverse_video) { // DECSCNM: swap colors (a cell's own reverse SGR then cancels out)
                const f = cell.fg;
                cell.fg = cell.bg;
                cell.bg = f;
            }
            cell.fg = resolvePalette(&p.palette, cell.fg);
            cell.bg = resolvePalette(&p.palette, cell.bg);
            cell.ul = resolvePalette(&p.palette, cell.ul);
            if (cell.link != 0) cell.attrs |= vt.attr_underline; // hyperlinks are underlined
            if (cell.link != last_link) {
                if (cell.link == 0) {
                    try out.appendSlice(alloc, "\x1b]8;;\x07");
                } else {
                    const lid: usize = cell.link - 1;
                    if (lid < p.grid.links.items.len) {
                        try out.appendSlice(alloc, "\x1b]8;");
                        try out.appendSlice(alloc, p.grid.links.items[lid]);
                        try out.appendSlice(alloc, "\x07");
                    } else {
                        try out.appendSlice(alloc, "\x1b]8;;\x07");
                    }
                }
                last_link = cell.link;
            }
            try vt.sgrFor(out, alloc, cell, &last);
            var enc: [4]u8 = undefined;
            const cp: u21 = if (cell.cp == 0) ' ' else cell.cp;
            const e = std.unicode.utf8Encode(cp, &enc) catch {
                try out.append(alloc, '?');
                continue;
            };
            try out.appendSlice(alloc, enc[0..e]);
        }
        if (p.w > gw) {
            try out.appendSlice(alloc, "\x1b[0m");
            for (gw..p.w) |_| try out.append(alloc, ' ');
        }
    }
    if (last_link != 0) try out.appendSlice(alloc, "\x1b]8;;\x07");
}

/// Best-effort: does the outer terminal speak the kitty graphics protocol?
/// A synchronous query mid-render is not possible, so this is env-based.
fn outerKittyImages() bool {
    if (getenv("KITTY_WINDOW_ID") != null) return true;
    const term = if (getenv("TERM")) |t| std.mem.span(t) else "";
    // foot speaks sixel, not the kitty graphics protocol: never list it here
    for ([_][]const u8{ "kitty", "ghostty", "wezterm" }) |n| {
        if (std.mem.indexOf(u8, term, n) != null) return true;
    }
    const tp = if (getenv("TERM_PROGRAM")) |t| std.mem.span(t) else "";
    return std.mem.eql(u8, tp, "WezTerm") or std.mem.eql(u8, tp, "ghostty") or std.mem.eql(u8, tp, "kitty");
}

/// Re-emit one stored image at the cursor, chunked at kitty's 4096-byte limit.
fn emitKittyImage(out: *std.ArrayList(u8), alloc: std.mem.Allocator, d: vt.ImageData, cols: u16, rows: u16, pid: u32, crop_y: u32, crop_h: u32, iid: u32) !void {
    if (d.data.len == 0) return;
    var off: usize = 0;
    var first = true;
    while (off < d.data.len) {
        const n = @min(@as(usize, 4096), d.data.len - off);
        const more = off + n < d.data.len;
        if (first) {
            var crop_buf: [48]u8 = undefined;
            const crop: []const u8 = if (crop_h > 0) (std.fmt.bufPrint(&crop_buf, ",y={d},h={d}", .{ crop_y, crop_h }) catch "") else "";
            var hdr: [160]u8 = undefined;
            const h = try std.fmt.bufPrint(&hdr, "\x1b_Ga=T,f={d},s={d},v={d},i={d},p={d},c={d},r={d},q=2,C=1{s}{s};", .{ d.format, d.src_w, d.src_h, iid, pid, cols, rows, crop, if (more) ",m=1" else "" });
            try out.appendSlice(alloc, h);
            first = false;
        } else {
            try out.appendSlice(alloc, if (more) "\x1b_Gm=1;" else "\x1b_Gm=0;");
        }
        try out.appendSlice(alloc, d.data[off..][0..n]);
        try out.appendSlice(alloc, "\x1b\\");
        off += n;
    }
}

/// Best-effort sixel detection (no synchronous DA1 query mid-render).
fn outerSixel() bool {
    const term = if (getenv("TERM")) |t| std.mem.span(t) else "";
    for ([_][]const u8{ "sixel", "mlterm", "foot", "yaft" }) |n| {
        if (std.mem.indexOf(u8, term, n) != null) return true;
    }
    return false;
}

/// Draw pane images over the just-written rows, clipped to each pane rect.
/// Without an image protocol, leave a visible placeholder instead.
fn drawImagePlaceholder(out: *std.ArrayList(u8), alloc: std.mem.Allocator, ps: []const u8, maxw: u16) !void {
    try out.appendSlice(alloc, ps);
    const label = "[img]";
    const n = @min(label.len, maxw);
    try out.appendSlice(alloc, "\x1b[7m");
    try out.appendSlice(alloc, label[0..n]);
    try out.appendSlice(alloc, "\x1b[0m");
}

fn drawImages(cl: *Client, out: *std.ArrayList(u8), yoff: u16, kitty: bool, sixel: bool) !void {
    const alloc = cl.alloc;
    var any = false;
    for (cl.panes.items) |p| {
        if (p.grid.images.items.len > 0) any = true;
    }
    if (!any) return;
    if (!kitty and !sixel) {
        for (cl.panes.items) |p| {
            for (p.grid.images.items) |im| {
                if (im.line >= p.h or im.col >= p.w or im.hidden >= im.rows) continue;
                var pos: [32]u8 = undefined;
                const ps = std.fmt.bufPrint(&pos, "\x1b[{d};{d}H", .{ p.y + @as(u16, @intCast(im.line)) + 1 + yoff, p.x + im.col + 1 }) catch continue;
                try drawImagePlaceholder(out, alloc, ps, p.w - im.col);
            }
        }
        return;
    }
    if (kitty) try out.appendSlice(alloc, "\x1b_Ga=d,d=A\x1b\\"); // drop the previous frame's placements
    var anon_iid: u32 = 0x40000000;
    for (cl.panes.items) |p| {
        for (p.grid.images.items) |im| {
            if (im.line >= p.h or im.col >= p.w) continue;
            const data = blk: {
                for (p.grid.image_data.items) |imd| {
                    if (imd.id == im.id) break :blk imd;
                }
                continue;
            };
            if (data.data.len == 0) continue;
            var pos: [32]u8 = undefined;
            const ps = std.fmt.bufPrint(&pos, "\x1b[{d};{d}H", .{ p.y + @as(u16, @intCast(im.line)) + 1 + yoff, p.x + im.col + 1 }) catch continue;
            if (data.format == vt.sixel_format) {
                if (!sixel or im.hidden > 0) continue;
                // Sixel has no delete protocol: clear covered cells before painting to avoid smear.
                const row: u16 = @intCast(im.line);
                const cols = @min(im.cols, p.w - im.col);
                const rows = @min(im.rows - im.hidden, p.h - row);
                if (cols == 0 or rows == 0) continue;
                try out.appendSlice(alloc, "\x1b[0m");
                var rr: u16 = 0;
                while (rr < rows) : (rr += 1) {
                    var cpos: [32]u8 = undefined;
                    const cps = std.fmt.bufPrint(&cpos, "\x1b[{d};{d}H", .{ p.y + row + rr + 1 + yoff, p.x + im.col + 1 }) catch continue;
                    try out.appendSlice(alloc, cps);
                    var cc: u16 = 0;
                    while (cc < cols) : (cc += 1) try out.append(alloc, ' ');
                }
                try out.appendSlice(alloc, ps);
                try out.appendSlice(alloc, "\x1bPq");
                try out.appendSlice(alloc, data.data);
                try out.appendSlice(alloc, "\x1b\\");
            } else {
                if (im.hidden >= im.rows) continue;
                if (!kitty) {
                    // kitty-format image, but the outer terminal has no kitty graphics: mark it
                    try drawImagePlaceholder(out, alloc, ps, p.w - im.col);
                    continue;
                }
                const row: u16 = @intCast(im.line);
                const cols = @min(im.cols, p.w - im.col);
                const rows = @min(im.rows - im.hidden, p.h - row);
                if (cols == 0 or rows == 0) continue;
                var crop_y: u32 = 0;
                var crop_h: u32 = 0;
                if (im.hidden > 0) {
                    if (data.src_h == 0) continue; // no pixel height: cannot crop, skip
                    const row_px: u32 = data.src_h / im.rows;
                    if (row_px == 0) continue; // source shorter than the requested rows: cannot crop
                    crop_y = im.hidden * row_px;
                    crop_h = rows * row_px;
                }
                const pid: u32 = if (im.placement != 0) im.placement else 1;
                const iid: u32 = if (data.id != 0) data.id else blk: { anon_iid +%= 1; break :blk anon_iid; };
                try out.appendSlice(alloc, ps);
                try emitKittyImage(out, alloc, data, cols, rows, pid, crop_y, crop_h, iid);
            }
        }
    }
}

test "drawPaneRows: CUP origin, SGR dedupe, padding" {
    const a = std.testing.allocator;
    const g = try vt.Grid.init(a, 4, 2);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("hi\x1b[38;5;200mZZ", &resp);

    var out = std.ArrayList(u8).empty;
    defer out.deinit(a);
    try drawPaneRows(&out, a, .{ .id = 1, .x = 2, .y = 1, .w = 6, .h = 2, .active = true, .grid = g }, 0, "", false);

    // pane origin is absolute: row y+1, col x+1
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\x1b[2;3H") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "hi") != null);
    // identical consecutive cells emit one SGR
    const sgr = ";38;5;200";
    const first = std.mem.indexOf(u8, out.items, sgr);
    try std.testing.expect(first != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items[first.? + sgr.len ..], sgr) == null);
    // plain cells get reset only (no color code); rows padded to p.w
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\x1b[3;3H\x1b[0m    \x1b[0m  ") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "ZZ\x1b[0m  \x1b[3;3H") != null);
}

test "drawImages clips to the pane and chunks the payload" {
    const a = std.testing.allocator;
    const g = try vt.Grid.init(a, 4, 2);
    defer g.deinit();
    const data = try a.alloc(u8, 4097);
    @memset(data, 'A');
    try g.image_data.append(a, .{ .id = 9, .format = 100, .src_w = 8, .src_h = 16, .data = data });
    try g.images.append(a, .{ .id = 9, .line = 1, .col = 1, .cols = 3, .rows = 1 });
    try g.images.append(a, .{ .id = 9, .line = 1, .col = 3, .cols = 3, .rows = 1 }); // starts outside w=3
    var cl = Client{ .alloc = a };
    defer cl.panes.deinit(a);
    try cl.panes.append(a, .{ .id = 1, .x = 2, .y = 1, .w = 3, .h = 2, .active = true, .grid = g });
    var out = std.ArrayList(u8).empty;
    defer out.deinit(a);
    try drawImages(&cl, &out, 0, true, false);
    try std.testing.expect(std.mem.startsWith(u8, out.items, "\x1b_Ga=d,d=A\x1b\\"));
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\x1b[3;4H") != null); // pane y+row, x+col
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\x1b_Ga=T,f=100,s=8,v=16,i=9,p=1,c=2,r=1,q=2,C=1,m=1;") != null); // clipped, chunk 1
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\x1b_Gm=0;") != null); // last chunk
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.items, "\x1b_Ga=T"));
    out.clearRetainingCapacity();
    try drawImages(&cl, &out, 0, false, false); // no image protocol: placeholder
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\x1b[3;4H\x1b[7m[i\x1b[0m") != null); // clipped to 2 cells
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.items, "[i"));
    out.clearRetainingCapacity();
    try drawImages(&cl, &out, 0, false, true); // sixel only: a kitty-format image falls back to the placeholder
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\x1b[3;4H\x1b[7m[i\x1b[0m") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\x1b_G") == null);
}

test "drawImages gives id-less images unique kitty ids" {
    const a = std.testing.allocator;
    const g = try vt.Grid.init(a, 8, 4);
    defer g.deinit();
    const data = try a.dupe(u8, "AAAA");
    try g.image_data.append(a, .{ .id = 0, .format = 100, .src_w = 8, .src_h = 16, .data = data });
    try g.images.append(a, .{ .id = 0, .line = 0, .col = 0, .cols = 1, .rows = 1 });
    try g.images.append(a, .{ .id = 0, .line = 1, .col = 0, .cols = 1, .rows = 1 });
    var cl = Client{ .alloc = a };
    defer cl.panes.deinit(a);
    try cl.panes.append(a, .{ .id = 1, .x = 0, .y = 0, .w = 8, .h = 4, .active = true, .grid = g });
    var out = std.ArrayList(u8).empty;
    defer out.deinit(a);
    try drawImages(&cl, &out, 0, true, false);
    // two placements must not share the same kitty image id slot
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, out.items, "\x1b_Ga=T"));
    const first = std.mem.indexOf(u8, out.items, ",i=") orelse return error.TestExpectedEqual;
    const tail = out.items[first + 3 ..];
    const second_rel = std.mem.indexOf(u8, tail, ",i=") orelse return error.TestExpectedEqual;
    const id1_end = std.mem.indexOfScalar(u8, out.items[first + 3 ..], ',') orelse return error.TestExpectedEqual;
    const id1 = out.items[first + 3 .. first + 3 + id1_end];
    const second = first + 3 + second_rel;
    const id2_end = std.mem.indexOfScalar(u8, out.items[second + 3 ..], ',') orelse return error.TestExpectedEqual;
    const id2 = out.items[second + 3 .. second + 3 + id2_end];
    try std.testing.expect(!std.mem.eql(u8, id1, id2));
}

test "drawImages emits sixel payloads only when supported" {
    const a = std.testing.allocator;
    const g = try vt.Grid.init(a, 4, 2);
    defer g.deinit();
    const data = try a.dupe(u8, "\"1;1;8;16#0;2;0;0;0#0~~");
    try g.image_data.append(a, .{ .id = 3, .format = vt.sixel_format, .src_w = 8, .src_h = 16, .data = data });
    try g.images.append(a, .{ .id = 3, .line = 0, .col = 0, .cols = 1, .rows = 1 });
    var cl = Client{ .alloc = a };
    defer cl.panes.deinit(a);
    try cl.panes.append(a, .{ .id = 1, .x = 0, .y = 0, .w = 4, .h = 2, .active = true, .grid = g });
    var out = std.ArrayList(u8).empty;
    defer out.deinit(a);
    try drawImages(&cl, &out, 0, false, true);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\x1b[1;1H") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\x1bPq\"1;1;8;16#0;2;0;0;0#0~~\x1b\\") != null);
    out.clearRetainingCapacity();
    try drawImages(&cl, &out, 0, true, false); // kitty only: sixel payload is not written
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\x1bPq") == null);
}

test "drawImages crops a partially scrolled image" {
    const a = std.testing.allocator;
    const g = try vt.Grid.init(a, 4, 3);
    defer g.deinit();
    const data = try a.dupe(u8, "AAAA");
    try g.image_data.append(a, .{ .id = 4, .format = 100, .src_w = 8, .src_h = 32, .data = data });
    try g.images.append(a, .{ .id = 4, .line = 0, .col = 0, .cols = 2, .rows = 2, .hidden = 1 });
    var cl = Client{ .alloc = a };
    defer cl.panes.deinit(a);
    try cl.panes.append(a, .{ .id = 1, .x = 0, .y = 0, .w = 4, .h = 3, .active = true, .grid = g });
    var out = std.ArrayList(u8).empty;
    defer out.deinit(a);
    try drawImages(&cl, &out, 0, true, false);
    // one hidden row of two 16px rows: source y=16, h=16, one row shown
    try std.testing.expect(std.mem.indexOf(u8, out.items, ",c=2,r=1,q=2,C=1,y=16,h=16;") != null);
    // placeholder path: a partially hidden image still marks the cell, a fully hidden one draws nothing
    out.clearRetainingCapacity();
    try drawImages(&cl, &out, 0, false, false);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "[img") != null);
    g.images.items[0].hidden = 2;
    out.clearRetainingCapacity();
    try drawImages(&cl, &out, 0, false, false);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "[img") == null);
    // source shorter than the requested rows leaves no pixel row height: skip instead of drawing uncropped
    g.images.items[0].hidden = 1;
    g.images.items[0].rows = 40;
    out.clearRetainingCapacity();
    try drawImages(&cl, &out, 0, true, false);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\x1b_Ga=T") == null); // only the frame clear
}

test "tab start keeps the active tab visible" {
    var cl = Client{ .alloc = std.testing.allocator };
    cl.win_count = 10;
    cl.win = 8;
    cl.base_index = 1;
    cl.cols = 12;
    try std.testing.expectEqual(@as(u16, 5), cl.tabStart(0)); // 4 tabs of " n " fit
    cl.cols = 80;
    try std.testing.expectEqual(@as(u16, 0), cl.tabStart(0)); // everything fits
    cl.win = 0;
    cl.cols = 1;
    try std.testing.expectEqual(@as(u16, 0), cl.tabStart(0)); // never hides the active tab
    cl.win = 8;
    cl.cols = 12;
    cl.tab_scroll = -2;
    try std.testing.expectEqual(@as(u16, 3), cl.tabStart(0)); // manual scroll shows earlier tabs
    cl.tab_scroll = 5;
    try std.testing.expectEqual(@as(u16, 5), cl.tabStart(0)); // clamped: active stays visible
}

test "#h shortens the hostname at the first dot" {
    try std.testing.expectEqualStrings("box", Client.hostShort("box.example.com"));
    try std.testing.expectEqualStrings("box", Client.hostShort("box"));
    try std.testing.expectEqualStrings("", Client.hostShort(""));
}

test "normalizeStatusTokens maps long forms to short ones" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("#S #W x", Client.normalizeStatusTokens(&buf, "#{session_name} #{window_name} x"));
    try std.testing.expectEqualStrings("#F", Client.normalizeStatusTokens(&buf, "#{pane_current_path}"));
    try std.testing.expectEqualStrings("abc", Client.normalizeStatusTokens(&buf, "a#{bogus}bc")); // unknown dropped
    try std.testing.expectEqualStrings("##", Client.normalizeStatusTokens(&buf, "##"));
}

test "commandView scrolls to keep the cursor visible" {
    const a = std.testing.allocator;
    var cl = Client{ .alloc = a };
    defer cl.command_query.deinit(a);
    cl.cols = 20; // avail = 19
    try cl.command_query.appendSlice(a, "0123456789012345678901234"); // 25 chars
    cl.command_cursor = 25; // end
    const v = cl.commandView();
    try std.testing.expectEqual(@as(usize, 6), v.start); // 25 - 19
    try std.testing.expectEqual(@as(usize, 25), v.end);
    cl.command_cursor = 0;
    try std.testing.expectEqual(@as(usize, 0), cl.commandView().start);
}

test "command prompt line editing" {
    const a = std.testing.allocator;
    var cl = Client{ .alloc = a };
    defer cl.command_query.deinit(a);
    cl.cmdInsert(a, 'a');
    cl.cmdInsert(a, 'b');
    cl.cmdInsert(a, 'c');
    try std.testing.expectEqualStrings("abc", cl.command_query.items);
    cl.command_cursor = 1;
    cl.cmdInsert(a, 'X'); // aXbc
    try std.testing.expectEqualStrings("aXbc", cl.command_query.items);
    cl.cmdBackspace(); // abc, cursor 1
    try std.testing.expectEqualStrings("abc", cl.command_query.items);
    try std.testing.expectEqual(@as(usize, 1), cl.command_cursor);
    cl.cmdDeleteAt(); // ac
    try std.testing.expectEqualStrings("ac", cl.command_query.items);
    cl.command_cursor = 2;
    cl.cmdInsert(a, ' ');
    cl.cmdInsert(a, 'd'); // "ac d"
    cl.cmdDeleteWord(); // "ac "
    try std.testing.expectEqualStrings("ac ", cl.command_query.items);
    try std.testing.expectEqual(@as(usize, 3), cl.command_cursor);
    cl.command_cursor = 1;
    cl.cmdKillToEnd(); // "a"
    try std.testing.expectEqualStrings("a", cl.command_query.items);
}

test "command history recalls older commands" {
    const a = std.testing.allocator;
    var cl = Client{ .alloc = a };
    defer {
        for (cl.command_history.items) |h| a.free(h);
        cl.command_history.deinit(a);
        cl.command_query.deinit(a);
    }
    cl.pushCommandHistory(a, "split");
    cl.pushCommandHistory(a, "split"); // consecutive duplicate ignored
    cl.pushCommandHistory(a, "new-window");
    try std.testing.expectEqual(@as(usize, 2), cl.command_history.items.len);
    try std.testing.expect(cl.recallCommand(a, true));
    try std.testing.expectEqualStrings("new-window", cl.command_query.items);
    try std.testing.expect(cl.recallCommand(a, true));
    try std.testing.expectEqualStrings("split", cl.command_query.items);
    try std.testing.expect(!cl.recallCommand(a, true)); // oldest
    try std.testing.expect(cl.recallCommand(a, false));
    try std.testing.expectEqualStrings("new-window", cl.command_query.items);
    try std.testing.expect(cl.recallCommand(a, false));
    try std.testing.expectEqualStrings("", cl.command_query.items); // back to the draft
    for (0..60) |i| {
        var nb: [8]u8 = undefined;
        const lbl = std.fmt.bufPrint(&nb, "c{d}", .{i}) catch unreachable;
        cl.pushCommandHistory(a, lbl);
    }
    try std.testing.expectEqual(max_prompt_history, cl.command_history.items.len); // capped
    try std.testing.expectEqualStrings("c10", cl.command_history.items[0]);
}

test "reverse history search walks older matches" {
    const a = std.testing.allocator;
    var cl = Client{ .alloc = a };
    defer {
        for (cl.command_history.items) |h| a.free(h);
        cl.command_history.deinit(a);
        cl.command_query.deinit(a);
        cl.hist_query.deinit(a);
        cl.hist_saved.deinit(a);
    }
    cl.pushCommandHistory(a, "split");
    cl.pushCommandHistory(a, "new-window");
    cl.pushCommandHistory(a, "split-h");
    cl.hist_query.appendSlice(a, "split") catch {};
    cl.histSearchRestart(a);
    try std.testing.expectEqualStrings("split-h", cl.command_query.items);
    cl.hist_idx += 1;
    cl.histSearchStep(a);
    try std.testing.expectEqualStrings("split", cl.command_query.items);
    cl.hist_idx += 1;
    cl.histSearchStep(a); // no older match: keeps the last one
    try std.testing.expectEqualStrings("split", cl.command_query.items);
}

test "status command output keeps only the first line" {
    try std.testing.expectEqualStrings("hi there", statusFirstLine("hi there\nsecond\n"));
    try std.testing.expectEqualStrings("crlf", statusFirstLine("crlf\r\nx"));
    try std.testing.expectEqualStrings("", statusFirstLine(""));
    try std.testing.expectEqualStrings("one", statusFirstLine("one"));
}

test "windowIndexFromLabel parses tab labels" {
    try std.testing.expectEqual(@as(?u16, 0), windowIndexFromLabel(" 0:bash ", 0));
    try std.testing.expectEqual(@as(?u16, 2), windowIndexFromLabel(" 3:vim!Z ", 1));
    try std.testing.expectEqual(@as(?u16, 1), windowIndexFromLabel(" 1# ", 0)); // unnamed window
    try std.testing.expectEqual(@as(?u16, null), windowIndexFromLabel("no digits", 0));
}

test "search history recalls older queries" {
    const a = std.testing.allocator;
    var cl = Client{ .alloc = a };
    defer {
        for (cl.search_history.items) |h| a.free(h);
        cl.search_history.deinit(a);
        cl.search_query.deinit(a);
    }
    try cl.search_query.appendSlice(a, "one");
    cl.pushSearchHistory(a);
    cl.search_query.clearRetainingCapacity();
    try cl.search_query.appendSlice(a, "two");
    cl.pushSearchHistory(a);
    cl.search_query.clearRetainingCapacity();
    try cl.search_query.appendSlice(a, "draft");
    try std.testing.expect(cl.recallSearch(a, true));
    try std.testing.expectEqualStrings("two", cl.search_query.items);
    try std.testing.expect(cl.recallSearch(a, true));
    try std.testing.expectEqualStrings("one", cl.search_query.items);
    try std.testing.expect(!cl.recallSearch(a, true)); // oldest
    try std.testing.expect(cl.recallSearch(a, false));
    try std.testing.expectEqualStrings("two", cl.search_query.items);
    try std.testing.expect(cl.recallSearch(a, false));
    try std.testing.expectEqualStrings("", cl.search_query.items); // back to the draft
    try std.testing.expect(!cl.recallSearch(a, false));
    // capped
    for (0..60) |i| {
        var nb: [8]u8 = undefined;
        const lbl = std.fmt.bufPrint(&nb, "q{d}", .{i}) catch unreachable;
        cl.search_query.clearRetainingCapacity();
        cl.search_query.appendSlice(a, lbl) catch {};
        cl.pushSearchHistory(a);
    }
    try std.testing.expectEqual(max_prompt_history, cl.search_history.items.len);
    try std.testing.expectEqualStrings("q10", cl.search_history.items[0]);
}

test "trimIncompleteUtf8 drops only a partial trailing codepoint" {
    const e = "\u{4E00}"; // 3 bytes
    try std.testing.expectEqual(@as(usize, 0), trimIncompleteUtf8(""));
    try std.testing.expectEqual(@as(usize, 1), trimIncompleteUtf8("a"));
    try std.testing.expectEqual(@as(usize, 4), trimIncompleteUtf8("a" ++ e));
    try std.testing.expectEqual(@as(usize, 1), trimIncompleteUtf8("a" ++ e[0..2]));
    try std.testing.expectEqual(@as(usize, 0), trimIncompleteUtf8(e[0..1]));
    try std.testing.expectEqual(@as(usize, 1), trimIncompleteUtf8("a" ++ "\xff")); // invalid lead dropped
}

test "snapUnchanged compares snapshot hashes" {
    var cl = Client{ .alloc = std.testing.allocator };
    try std.testing.expect(!cl.snapUnchanged("x")); // first ever
    cl.got_snapshot = true;
    try std.testing.expect(cl.snapUnchanged("x"));
    try std.testing.expect(!cl.snapUnchanged("y"));
    try std.testing.expect(cl.snapUnchanged("y"));
}

test "statusPad saturates when the mode label does not fit" {
    try std.testing.expectEqual(@as(usize, 0), Client.statusPad(4, 11, 0)); // avail < label: no underflow
    try std.testing.expectEqual(@as(usize, 3), Client.statusPad(20, 11, 6));
    try std.testing.expectEqual(@as(usize, 0), Client.statusPad(0, 0, 0));
}

/// Copy-mode key decoder: vi keys plus the common CSI/SS3 forms. Pure, so it is
/// unit-tested without a terminal. A trailing lone ESC is resolved by `flush`
/// at the end of each stdin read (a sequence split across reads is misread as
/// exit; terminals normally deliver it whole).
const CopyInput = struct {
    state: enum { normal, esc, csi, ss3, g } = .normal,
    param: u32 = 0,
    count: u32 = 0, // vi count prefix (5j); consumed by takeCount

    fn takeCount(self: *CopyInput) u32 {
        const cnt = self.count;
        self.count = 0;
        return @max(cnt, 1);
    }

    fn feed(self: *CopyInput, b: u8) ?protocol.Action {
        switch (self.state) {
            .normal => switch (b) {
                '1'...'9' => {
                    self.count = @min(self.count *| 10 +| (b - '0'), 999);
                    return null;
                },
                'q', 0x03, 0x07 => return .copy_exit, // q / Ctrl-C / Ctrl-G
                'c' => return .copy_cancel,
                'k', 0x10, 'K', 0x19 => return .copy_up, // k / Ctrl-P / Ctrl-Y
                'j', 0x0e, 'J' => return .copy_down, // j / Ctrl-N
                'b', 0x02 => return .copy_page_up,      // b / Ctrl-B
                'f', ' ', 0x06 => return .copy_page_down, // f / Space / Ctrl-F
                0x15 => return .copy_half_page_up, // Ctrl-U
                0x04 => return .copy_half_page_down, // Ctrl-D
                'g' => { self.state = .g; return null; },
                'G' => return .copy_end,
                'h', 0x7f, 0x08 => return .copy_left, // h / Backspace
                'l' => return .copy_right,
                'v' => return .copy_toggle,
                'V' => return .copy_toggle_line,
                'r' => return .copy_toggle_rect,
                'o' => return .copy_other_end,
                0x16 => return .copy_toggle_rect, // Ctrl-V
                '{' => return .copy_paragraph_prev,
                '}' => return .copy_paragraph_next,
                '%' => return .copy_match_bracket,
                '*' => return .copy_search_word,
                '#' => return .copy_search_word_back,
                '0' => if (self.count > 0) {
                    self.count = @min(self.count *| 10, 999);
                    return null;
                } else return .copy_line_start,
                '^' => return .copy_line_first_nonblank,
                '$', 0x05 => return .copy_line_end, // $ / Ctrl-E
                'w' => return .copy_word_next,
                'W' => return .copy_big_word_next,
                'B' => return .copy_big_word_prev,
                'e' => return .copy_word_end,
                'E' => return .copy_big_word_end,
                'H' => return .copy_top,
                'M' => return .copy_middle,
                'L' => return .copy_bottom,
                'A' => return .copy_search_case_toggle,
                'n' => return .copy_search_next,
                'N' => return .copy_search_prev,
                'y', '\r' => return .copy_yank,
                'Y' => return .copy_yank_line,
                'D', 0x0b => return .copy_yank_end_of_line, // D / Ctrl-K
                0x1b => {
                    self.state = .esc;
                    return null;
                },
                else => return null,
            },
            .esc => {
                self.state = .normal;
                self.param = 0;
                switch (b) {
                    '[' => self.state = .csi,
                    'O' => self.state = .ss3,
                    else => return .copy_cancel,
                }
                return null;
            },
            .g => {
                self.state = .normal;
                return switch (b) {
                    'g' => .copy_home,
                    'e' => .copy_word_end_prev,
                    'E' => .copy_big_word_end_prev,
                    else => null,
                };
            },
            .csi => {
                if (b >= 0x40 and b <= 0x7e) {
                    self.state = .normal;
                    const prm = self.param;
                    self.param = 0;
                    return switch (b) {
                        'A' => .copy_up,
                        'B' => .copy_down,
                        'H' => .copy_home,
                        'F' => .copy_end,
                        'D' => .copy_left,
                        'C' => .copy_right,
                        '~' => switch (prm) {
                            1 => .copy_home,
                            4 => .copy_end,
                            5 => .copy_page_up,
                            6 => .copy_page_down,
                            else => null,
                        },
                        else => null,
                    };
                }
                if (b >= '0' and b <= '9') self.param = self.param *| 10 +| @as(u32, b - '0');
                return null;
            },
            .ss3 => {
                self.state = .normal;
                return switch (b) {
                    'A' => .copy_up,
                    'B' => .copy_down,
                    'H' => .copy_home,
                    'F' => .copy_end,
                    'D' => .copy_left,
                    'C' => .copy_right,
                    else => null,
                };
            },
        }
    }
    fn flush(self: *CopyInput) ?protocol.Action {
        if (self.state != .esc) return null;
        self.state = .normal;
        return .copy_cancel;
    }
};

/// Count repetitions for an action, consuming any pending count. A
/// non-repeatable action drops the count so it cannot leak into the next key.
fn takeRepeat(ci: *CopyInput, act: protocol.Action) u32 {
    if (!countRepeatable(act)) {
        _ = ci.takeCount();
        return 1;
    }
    return ci.takeCount();
}

/// Motions that honor a vi count prefix in copy mode.
fn countRepeatable(act: protocol.Action) bool {
    return switch (act) {
        .copy_up, .copy_down, .copy_left, .copy_right,
        .copy_word_next, .copy_word_prev, .copy_word_end,
        .copy_big_word_next, .copy_big_word_prev, .copy_big_word_end,
        .copy_page_up, .copy_page_down, .copy_half_page_up, .copy_half_page_down,
        .copy_line_start, .copy_line_end, .copy_line_first_nonblank => true,
        else => false,
    };
}

fn copyAction(seq: []const u8) ?protocol.Action {
    var ci = CopyInput{};
    var got: ?protocol.Action = null;
    for (seq) |b| {
        if (ci.feed(b)) |a| got = a;
    }
    if (ci.flush()) |a| got = a;
    return got;
}

test "CopyInput maps copy-mode keys and escape forms" {
    try std.testing.expectEqual(protocol.Action.copy_exit, copyAction("q").?);
    try std.testing.expectEqual(protocol.Action.copy_exit, copyAction("\x03").?);
    try std.testing.expectEqual(protocol.Action.copy_exit, copyAction("\x07").?);
    try std.testing.expectEqual(protocol.Action.copy_cancel, copyAction("c").?);
    try std.testing.expectEqual(protocol.Action.copy_up, copyAction("k").?);
    try std.testing.expectEqual(protocol.Action.copy_down, copyAction("j").?);
    try std.testing.expectEqual(protocol.Action.copy_up, copyAction("\x10").?);
    try std.testing.expectEqual(protocol.Action.copy_down, copyAction("\x0e").?);
    try std.testing.expectEqual(protocol.Action.copy_page_up, copyAction("b").?);
    try std.testing.expectEqual(protocol.Action.copy_page_up, copyAction("\x02").?);
    try std.testing.expectEqual(protocol.Action.copy_page_down, copyAction("f").?);
    try std.testing.expectEqual(protocol.Action.copy_page_down, copyAction(" ").?);
    try std.testing.expectEqual(protocol.Action.copy_page_down, copyAction("\x06").?);
    try std.testing.expectEqual(protocol.Action.copy_half_page_up, copyAction("\x15").?);
    try std.testing.expectEqual(protocol.Action.copy_half_page_down, copyAction("\x04").?);
    try std.testing.expectEqual(protocol.Action.copy_home, copyAction("gg").?);
    try std.testing.expect(copyAction("g") == null); // prefix
    try std.testing.expectEqual(protocol.Action.copy_word_end_prev, copyAction("ge").?);
    try std.testing.expectEqual(protocol.Action.copy_big_word_end_prev, copyAction("gE").?);
    try std.testing.expectEqual(protocol.Action.copy_paragraph_prev, copyAction("{").?);
    try std.testing.expectEqual(protocol.Action.copy_paragraph_next, copyAction("}").?);
    try std.testing.expectEqual(protocol.Action.copy_end, copyAction("G").?);
    try std.testing.expectEqual(protocol.Action.copy_left, copyAction("h").?);
    try std.testing.expectEqual(protocol.Action.copy_left, copyAction("\x7f").?);
    try std.testing.expectEqual(protocol.Action.copy_right, copyAction("l").?);
    try std.testing.expectEqual(protocol.Action.copy_word_next, copyAction("w").?);
    try std.testing.expectEqual(protocol.Action.copy_big_word_next, copyAction("W").?);
    try std.testing.expectEqual(protocol.Action.copy_big_word_prev, copyAction("B").?);
    try std.testing.expectEqual(protocol.Action.copy_word_end, copyAction("e").?);
    try std.testing.expectEqual(protocol.Action.copy_big_word_end, copyAction("E").?);
    try std.testing.expectEqual(protocol.Action.copy_toggle, copyAction("v").?);
    try std.testing.expectEqual(protocol.Action.copy_toggle_line, copyAction("V").?);
    try std.testing.expectEqual(protocol.Action.copy_toggle_rect, copyAction("r").?);
    try std.testing.expectEqual(protocol.Action.copy_toggle_rect, copyAction("\x16").?);
    try std.testing.expectEqual(protocol.Action.copy_line_end, copyAction("\x05").?);
    try std.testing.expectEqual(protocol.Action.copy_other_end, copyAction("o").?);
    try std.testing.expectEqual(protocol.Action.copy_yank, copyAction("y").?);
    try std.testing.expectEqual(protocol.Action.copy_yank, copyAction("\r").?);
    try std.testing.expectEqual(protocol.Action.copy_yank_end_of_line, copyAction("D").?);
    try std.testing.expectEqual(protocol.Action.copy_yank_end_of_line, copyAction("\x0b").?);
    try std.testing.expectEqual(protocol.Action.copy_search_next, copyAction("n").?);
    try std.testing.expectEqual(protocol.Action.copy_search_prev, copyAction("N").?);
    try std.testing.expectEqual(protocol.Action.copy_up, copyAction("\x1b[A").?);
    try std.testing.expectEqual(protocol.Action.copy_up, copyAction("\x1bOA").?);
    try std.testing.expectEqual(protocol.Action.copy_down, copyAction("\x1b[B").?);
    try std.testing.expectEqual(protocol.Action.copy_left, copyAction("\x1b[D").?);
    try std.testing.expectEqual(protocol.Action.copy_right, copyAction("\x1b[C").?);
    try std.testing.expectEqual(protocol.Action.copy_left, copyAction("\x1bOD").?);
    try std.testing.expectEqual(protocol.Action.copy_right, copyAction("\x1bOC").?);
    try std.testing.expectEqual(protocol.Action.copy_home, copyAction("\x1b[H").?);
    try std.testing.expectEqual(protocol.Action.copy_end, copyAction("\x1b[F").?);
    try std.testing.expectEqual(protocol.Action.copy_page_up, copyAction("\x1b[5~").?);
    try std.testing.expectEqual(protocol.Action.copy_page_down, copyAction("\x1b[6~").?);
    try std.testing.expectEqual(protocol.Action.copy_home, copyAction("\x1b[1~").?);
    try std.testing.expectEqual(protocol.Action.copy_end, copyAction("\x1b[4~").?);
    try std.testing.expect(copyAction("J") == .copy_down);
    try std.testing.expect(copyAction("A") == .copy_search_case_toggle);
    try std.testing.expect(copyAction("\x19") == .copy_up); // Ctrl-Y
    try std.testing.expect(copyAction("K") == .copy_up);
    try std.testing.expect(copyAction("\x1b[9~") == null); // unknown CSI
    try std.testing.expect(copyAction("z") == null); // unbound key
    // Lone ESC resolves to cancel (clear selection / exit) at the end of a read.
    var ci = CopyInput{};
    try std.testing.expect(ci.feed(0x1b) == null);
    try std.testing.expectEqual(protocol.Action.copy_cancel, ci.flush().?);
    // ESC followed by unknown key cancels (does not exit copy mode).
    var ci2 = CopyInput{};
    try std.testing.expect(ci2.feed(0x1b) == null);
    try std.testing.expectEqual(protocol.Action.copy_cancel, ci2.feed('x').?);
}

test "copy and menu CSI parameters saturate" {
    var ci = CopyInput{};
    for ("\x1b[4294967296") |ch| _ = ci.feed(ch);
    var mi = MenuInput{};
    for ("\x1b[4294967296") |ch| _ = mi.feed(ch);
}

test "containsIgnoreCase finds substrings" {
    try std.testing.expect(containsIgnoreCase("Hello World", "wor"));
    try std.testing.expect(containsIgnoreCase("abc", ""));
    try std.testing.expect(!containsIgnoreCase("abc", "d"));
    try std.testing.expect(!containsIgnoreCase("ab", "abc"));
}

test "completeCommand completes unique and shared prefixes" {
    const a = std.testing.allocator;
    var out = std.ArrayList(u8).empty;
    defer out.deinit(a);
    try std.testing.expect(completeCommand(&out, a, "deta")); // unique
    try std.testing.expectEqualStrings("detach ", out.items);
    out.clearRetainingCapacity();
    try std.testing.expect(completeCommand(&out, a, "kill-")); // several: common prefix only
    try std.testing.expectEqualStrings("kill-", out.items);
    out.clearRetainingCapacity();
    try std.testing.expect(!completeCommand(&out, a, "zzz"));
    try std.testing.expectEqual(@as(usize, 0), out.items.len);
}

test "count prefix accumulates for copy motions" {
    var ci = CopyInput{};
    _ = ci.feed('1');
    _ = ci.feed('2');
    try std.testing.expectEqual(protocol.Action.copy_down, ci.feed('j').?);
    try std.testing.expectEqual(@as(u32, 12), ci.takeCount());
    try std.testing.expectEqual(@as(u32, 1), ci.takeCount()); // consumed
    _ = ci.feed('0'); // no count: line start
    try std.testing.expectEqual(@as(u32, 1), ci.takeCount());
    _ = ci.feed('1');
    _ = ci.feed('0');
    try std.testing.expectEqual(@as(u32, 10), ci.takeCount());
    for ("9999") |b| _ = ci.feed(b);
    try std.testing.expectEqual(@as(u32, 999), ci.takeCount()); // capped
    try std.testing.expect(countRepeatable(.copy_down));
    try std.testing.expect(!countRepeatable(.copy_yank));
}

test "a count does not leak past a non-repeatable copy action" {
    var ci = CopyInput{};
    _ = ci.feed('3');
    try std.testing.expectEqual(@as(u32, 3), takeRepeat(&ci, .copy_down));
    _ = ci.feed('5');
    try std.testing.expectEqual(@as(u32, 1), takeRepeat(&ci, .copy_yank)); // dropped
    try std.testing.expectEqual(@as(u32, 1), takeRepeat(&ci, .copy_down)); // not 5
    _ = ci.feed('2');
    try std.testing.expectEqual(@as(u32, 1), takeRepeat(&ci, .copy_toggle));
    try std.testing.expectEqual(@as(u32, 1), takeRepeat(&ci, .copy_left));
}

test "kittyKey encodes Ctrl and Alt keys only when enabled" {
    const a = std.testing.allocator;
    var out = std.ArrayList(u8).empty;
    defer out.deinit(a);
    try std.testing.expect(!kittyKey(&out, a, 0, 0x01, null)); // flag off
    // flag 1 (disambiguate): unambiguous ctrl letters stay as legacy bytes so
    // non-kitty-aware apps (e.g. lua REPL) keep working when a stale kitty flag
    // is left on by a shell.
    try std.testing.expect(!kittyKey(&out, a, 1, 0x01, null)); // Ctrl-a
    try std.testing.expect(!kittyKey(&out, a, 1, 0x03, null)); // Ctrl-c
    try std.testing.expect(!kittyKey(&out, a, 1, 0x04, null)); // Ctrl-d
    try std.testing.expect(!kittyKey(&out, a, 1, 0x1a, null)); // Ctrl-z
    // flag 8 (report all keys): ctrl letters become CSI u.
    try std.testing.expect(kittyKey(&out, a, 8, 0x01, null)); // Ctrl-a
    try std.testing.expectEqualStrings("\x1b[97;5u", out.items);
    out.clearRetainingCapacity();
    try std.testing.expect(kittyKey(&out, a, 8, 0x03, null)); // Ctrl-c
    try std.testing.expectEqualStrings("\x1b[99;5u", out.items);
    out.clearRetainingCapacity();
    try std.testing.expect(kittyKey(&out, a, 1, 0x1b, 'x')); // Alt-x
    try std.testing.expectEqualStrings("\x1b[120;3u", out.items);
    out.clearRetainingCapacity();
    try std.testing.expect(!kittyKey(&out, a, 1, 0x1b, '[')); // arrow sequence stays raw
    try std.testing.expect(!kittyKey(&out, a, 1, '\r', null)); // Enter stays raw
    try std.testing.expect(!kittyKey(&out, a, 1, 'a', null)); // plain key stays raw
}

test "kittyKey flag 8 reports all ASCII keys and control keys" {
    const a = std.testing.allocator;
    var out = std.ArrayList(u8).empty;
    defer out.deinit(a);
    // flag 8 alone: printable keys become CSI u, sequences are not encoded here.
    try std.testing.expect(kittyKey(&out, a, 8, 'a', null));
    try std.testing.expectEqualStrings("\x1b[97u", out.items);
    out.clearRetainingCapacity();
    try std.testing.expect(kittyKey(&out, a, 8, ' ', null));
    try std.testing.expectEqualStrings("\x1b[32u", out.items);
    out.clearRetainingCapacity();
    try std.testing.expect(kittyKey(&out, a, 8, '\r', null)); // Enter as CSI u under flag 8
    try std.testing.expectEqualStrings("\x1b[13u", out.items);
    out.clearRetainingCapacity();
    try std.testing.expect(kittyKey(&out, a, 8, 0x7f, null)); // Backspace
    try std.testing.expectEqualStrings("\x1b[127u", out.items);
    out.clearRetainingCapacity();
    try std.testing.expect(!kittyKey(&out, a, 8, 0x1b, null)); // bare Esc waits for the next byte
    try std.testing.expectEqual(@as(usize, 0), out.items.len);
    try std.testing.expect(kittyKey(&out, a, 8, 0x1b, 0x0d)); // Alt+Enter keeps its code point
    try std.testing.expectEqualStrings("\x1b[13;3u", out.items);
}

test "kittyToLegacy maps disambiguated keys back to legacy bytes" {
    var out: [3]u8 = undefined;
    try std.testing.expectEqualStrings("\x1b", kittyToLegacy(&out, 27, 1).?);
    try std.testing.expectEqualStrings("\r", kittyToLegacy(&out, 13, 1).?);
    try std.testing.expectEqualStrings("\t", kittyToLegacy(&out, 9, 1).?);
    try std.testing.expectEqualStrings("\x1b[Z", kittyToLegacy(&out, 9, 2).?); // Shift+Tab
    try std.testing.expectEqualStrings("\x7f", kittyToLegacy(&out, 127, 1).?);
    try std.testing.expectEqualStrings("\t", kittyToLegacy(&out, 105, 5).?); // Ctrl+I
    try std.testing.expectEqualStrings("\r", kittyToLegacy(&out, 109, 5).?); // Ctrl+M
    try std.testing.expectEqualStrings("\x1b", kittyToLegacy(&out, 91, 5).?); // Ctrl+[
    try std.testing.expectEqualStrings(&[_]u8{0x01}, kittyToLegacy(&out, 97, 5).?); // Ctrl+A
    try std.testing.expectEqualStrings("a", kittyToLegacy(&out, 97, 1).?);
    try std.testing.expectEqualStrings("A", kittyToLegacy(&out, 97, 2).?); // Shift+A
    try std.testing.expectEqualStrings("\x1ba", kittyToLegacy(&out, 97, 3).?); // Alt+A
    try std.testing.expectEqualStrings(&[_]u8{0x01}, kittyToLegacy(&out, 97, 6).?); // Ctrl+Shift+A
    try std.testing.expectEqualStrings("\x1b\x01", kittyToLegacy(&out, 97, 7).?); // Ctrl+Alt+A
    try std.testing.expectEqual(@as(?[]const u8, null), kittyToLegacy(&out, 57344, 1)); // unmappable
}

test "decodeOuterKeys rewrites complete CSI-u sequences in place" {
    var buf: [64]u8 = undefined;
    const cases = [_]struct { in: []const u8, out: []const u8, tail: []const u8 }{
        .{ .in = "ab\x1b[13u", .out = "ab\r", .tail = "" },
        .{ .in = "\x1b[27u", .out = "\x1b", .tail = "" },
        .{ .in = "\x1b[9;2u", .out = "\x1b[Z", .tail = "" },
        .{ .in = "\x1b[97;5u", .out = "\x01", .tail = "" },
        .{ .in = "\x1b[1;5A", .out = "\x1b[1;5A", .tail = "" }, // arrow: not CSI u, untouched
        .{ .in = "\x1b[1", .out = "", .tail = "\x1b[1" }, // incomplete: carried
        .{ .in = "ab\x1b", .out = "ab\x1b", .tail = "" }, // lone ESC: forwarded at once
        .{ .in = "x\x1b[57344uy", .out = "x\x1b[57344uy", .tail = "" }, // unmappable: kept
        .{ .in = "\x1b[27u\x1b[13u", .out = "\x1b\r", .tail = "" },
        .{ .in = "\x1b[27;5;97~", .out = "\x01", .tail = "" }, // modifyOtherKeys Ctrl-A
        .{ .in = "\x1b[27;1;13~", .out = "\r", .tail = "" }, // modifyOtherKeys Enter
        .{ .in = "\x1b[27;2;9~", .out = "\x1b[Z", .tail = "" }, // modifyOtherKeys Shift-Tab
        .{ .in = "a\x1b[27;5;9", .out = "a", .tail = "\x1b[27;5;9" }, // split: carried
    };
    for (cases) |cs| {
        @memcpy(buf[0..cs.in.len], cs.in);
        const dec = decodeOuterKeys(buf[0..cs.in.len]);
        try std.testing.expectEqualSlices(u8, cs.out, buf[0..dec.n]);
        try std.testing.expectEqualSlices(u8, cs.tail, buf[dec.n..][0..dec.tail]);
    }
    // A sequence split across reads decodes once the remainder arrives.
    @memcpy(buf[0..6], "\x1b[97;5");
    var dec = decodeOuterKeys(buf[0..6]);
    try std.testing.expectEqual(@as(usize, 0), dec.n);
    try std.testing.expectEqualSlices(u8, "\x1b[97;5", buf[0..dec.tail]);
    const carried = buf[0..dec.tail];
    const next = "u";
    std.mem.copyForwards(u8, buf[carried.len..][0..next.len], next);
    dec = decodeOuterKeys(buf[0 .. carried.len + next.len]);
    try std.testing.expectEqualSlices(u8, "\x01", buf[0..dec.n]); // Ctrl+A
    try std.testing.expectEqual(@as(usize, 0), dec.tail);
}

test "linkAt returns the URI under a pane cell" {
    const a = std.testing.allocator;
    var cl = Client{ .alloc = a };
    defer cl.panes.deinit(a);
    const g = try vt.Grid.init(a, 4, 1);
    try cl.panes.append(a, .{ .id = 1, .x = 2, .y = 1, .w = 4, .h = 1, .active = true, .grid = g });
    defer {
        for (cl.panes.items) |p| p.grid.deinit();
    }
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("\x1b]8;;https://x\x07A", &resp);
    try std.testing.expectEqualStrings("https://x", cl.linkAt(2, 1).?);
    try std.testing.expect(cl.linkAt(2, 0) == null); // outside the pane
    try std.testing.expect(cl.linkAt(3, 1) == null); // blank cell
}

test "resolvePalette maps overridden indexes only" {
    var pal = [_]u32{0} ** 256;
    pal[1] = vt.rgbColor(255, 0, 0);
    try std.testing.expectEqual(vt.rgbColor(255, 0, 0), resolvePalette(&pal, 1));
    try std.testing.expectEqual(@as(u32, 2), resolvePalette(&pal, 2)); // not overridden
    try std.testing.expectEqual(vt.default_color, resolvePalette(&pal, vt.default_color));
    const rgb = vt.rgbColor(1, 2, 3);
    try std.testing.expectEqual(rgb, resolvePalette(&pal, rgb));
}

test "cursorShape honors DECSCUSR and ?12" {
    try std.testing.expectEqual(@as(u8, 0), cursorShape(0, true));
    try std.testing.expectEqual(@as(u8, 2), cursorShape(0, false));
    try std.testing.expectEqual(@as(u8, 1), cursorShape(1, true));
    try std.testing.expectEqual(@as(u8, 2), cursorShape(1, false));
    try std.testing.expectEqual(@as(u8, 3), cursorShape(3, true));
    try std.testing.expectEqual(@as(u8, 4), cursorShape(3, false));
    try std.testing.expectEqual(@as(u8, 6), cursorShape(6, false));
}

test "drawPaneRows underlines hyperlink cells" {
    const a = std.testing.allocator;
    const g = try vt.Grid.init(a, 3, 1);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("\x1b]8;;http://x\x07A", &resp);
    var out = std.ArrayList(u8).empty;
    defer out.deinit(a);
    try drawPaneRows(&out, a, .{ .id = 1, .x = 0, .y = 0, .w = 3, .h = 1, .active = true, .grid = g }, 0, "", false);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\x1b]8;;http://x\x07") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, ";4") != null); // underline SGR
}

test "drawPaneRows applies DECSCNM by swapping colors" {
    const a = std.testing.allocator;
    const g = try vt.Grid.init(a, 1, 1);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("\x1b[31;44mA", &resp);
    var out = std.ArrayList(u8).empty;
    defer out.deinit(a);
    try drawPaneRows(&out, a, .{ .id = 1, .x = 0, .y = 0, .w = 1, .h = 1, .active = true, .grid = g, .reverse_video = true }, 0, "", false);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\x1b[0;34;41m") != null); // fg<->bg
}

test "drawPaneRows highlights search matches" {
    const a = std.testing.allocator;
    const g = try vt.Grid.init(a, 5, 1);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("hello", &resp);
    var plain = std.ArrayList(u8).empty;
    defer plain.deinit(a);
    try drawPaneRows(&plain, a, .{ .id = 1, .x = 0, .y = 0, .w = 5, .h = 1, .active = true, .grid = g }, 0, "", false);
    var hi = std.ArrayList(u8).empty;
    defer hi.deinit(a);
    try drawPaneRows(&hi, a, .{ .id = 1, .x = 0, .y = 0, .w = 5, .h = 1, .active = true, .grid = g }, 0, "ell", false);
    try std.testing.expect(std.mem.indexOf(u8, hi.items, "h") != null);
    try std.testing.expect(std.mem.indexOf(u8, hi.items, "o") != null);
    try std.testing.expect(!std.mem.eql(u8, plain.items, hi.items)); // match styling applied
}

test "fuzz: mouse, copy, menu and paste parsers do not panic" {
    const a = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x9e3779b9);
    const rnd = prng.random();
    const alphabet = "\x1b[<M m;~0123456789ABCDHFqjkfbdyYvVr%*# \\x20\\x7f\\x08\\x00\\xff";
    var it: usize = 0;
    while (it < 500) : (it += 1) {
        var chunk: [32]u8 = undefined;
        const n = rnd.intRangeAtMost(usize, 1, chunk.len);
        for (chunk[0..n]) |*b| b.* = alphabet[rnd.intRangeLessThan(usize, 0, alphabet.len)];
        _ = parseMouseAt(chunk[0..n]);
        var ci = CopyInput{};
        for (chunk[0..n]) |b| _ = ci.feed(b);
        _ = ci.flush();
        var mi = MenuInput{};
        for (chunk[0..n]) |b| _ = mi.feed(b);
        _ = mi.flush();
        var cl = Client{ .alloc = a };
        defer cl.paste_buf.deinit(a);
        var out = std.ArrayList(u8).empty;
        defer out.deinit(a);
        filterPaste(&cl, a, -1, chunk[0..n], &out);
    }
}

test "clipboardSeq encodes OSC 52 with base64" {
    const a = std.testing.allocator;
    const seq = try clipboardSeq(a, "hi");
    defer a.free(seq);
    try std.testing.expectEqualStrings("\x1b]52;c;aGk=\x07", seq);
}

/// Semantic mouse event forwarded to the server (Tag.mouse payload).
const MouseEvent = protocol.MouseEvent;
const mouse_press = protocol.MouseKind.press;
const mouse_release = protocol.MouseKind.release;
const mouse_drag = protocol.MouseKind.drag;
const mouse_motion = protocol.MouseKind.motion;
const mouse_wheel_up = protocol.MouseKind.wheel_up;
const mouse_wheel_down = protocol.MouseKind.wheel_down;
const mouse_wheel_left = protocol.MouseKind.wheel_left;
const mouse_wheel_right = protocol.MouseKind.wheel_right;

/// Parse one complete mouse report at the start of `b`: SGR (\x1b[<b;x;yM/m)
/// or the X10/UTF-8 form (\x1b[M b x y). Null when incomplete or not a report.
fn isIncompleteMouse(b: []const u8) bool {
    if (b.len < 3 or b[0] != 0x1b or b[1] != '[') return false;
    if (b[2] == 'M') return b.len < 6; // X10: button + x + y
    if (b[2] != '<') return false;
    for (b[3..]) |ch| {
        if (ch == 'M' or ch == 'm') return false;
        if (!(ch == ';' or (ch >= '0' and ch <= '9'))) return false;
    }
    return b.len < 48;
}

fn parseMouseAt(b: []const u8) ?struct { ev: MouseEvent, len: usize } {
    if (b.len < 3 or b[0] != 0x1b or b[1] != '[') return null;
    if (b[2] == '<') {
        var i: usize = 3;
        var vals = [3]u32{ 0, 0, 0 };
        var vi: usize = 0;
        while (i < b.len) : (i += 1) {
            const ch = b[i];
            if (ch >= '0' and ch <= '9') {
                vals[vi] = vals[vi] *| 10 +| (ch - '0');
            } else if (ch == ';') {
                if (vi == 2) return null;
                vi += 1;
            } else if ((ch == 'M' or ch == 'm') and vi == 2) {
                return .{ .ev = mouseEvent(vals[0], vals[1] -| 1, vals[2] -| 1, ch == 'm'), .len = i + 1 };
            } else return null;
        }
        return null;
    }
    if (b[2] == 'M') {
        if (b.len < 6) return null;
        const button: u32 = b[3] -| 32;
        // X10 coordinates are raw bytes (+32); UTF-8 (1005) mouse is not supported.
        return .{ .ev = mouseEvent(button, @as(u32, b[4]) -| 33, @as(u32, b[5]) -| 33, false), .len = 6 };
    }
    return null;
}

fn mouseEvent(raw: u32, x: u32, y: u32, sgr_release: bool) MouseEvent {
    var mods: u8 = 0;
    if (raw & 4 != 0) mods |= 1; // shift
    if (raw & 8 != 0) mods |= 2; // alt
    if (raw & 16 != 0) mods |= 4; // ctrl
    const low: u8 = @intCast(raw & 3);
    var kind: u8 = undefined;
    var button: u8 = low;
    if (raw & 64 != 0) {
        kind = switch (low) {
            0 => mouse_wheel_up,
            1 => mouse_wheel_down,
            2 => mouse_wheel_left,
            else => mouse_wheel_right,
        };
        button = 3;
    } else if (sgr_release) {
        kind = mouse_release;
    } else if (low == 3) {
        kind = if (raw & 32 != 0) mouse_motion else mouse_release;
        button = 3;
    } else if (raw & 32 != 0) {
        kind = mouse_drag;
    } else {
        kind = mouse_press;
    }
    return .{
        .kind = kind,
        .button = button,
        .mods = mods,
        .x = @intCast(@min(x, std.math.maxInt(u16))),
        .y = @intCast(@min(y, std.math.maxInt(u16))),
    };
}

fn sendSearch(alloc: std.mem.Allocator, fd: i32, dir: u8, query: []const u8) !void {
    var p = std.ArrayList(u8).empty;
    defer p.deinit(alloc);
    try p.append(alloc, dir);
    try p.appendSlice(alloc, query);
    try sendFrame(alloc, fd, .search, p.items);
}

const ExecResult = enum { none, detach };

fn parsePaneId(s: []const u8) ?u32 {
    const t = if (s.len > 1 and s[0] == '%') s[1..] else s;
    return std.fmt.parseInt(u32, t, 10) catch null;
}

fn runSelf(alloc: std.mem.Allocator, io: std.Io, argv: []const []const u8) void {
    var exe_buf: [256]u8 = undefined;
    const exe = pty.selfExePath(&exe_buf) orelse return;
    var list = std.ArrayList([]const u8).empty;
    defer list.deinit(alloc);
    list.append(alloc, exe) catch return;
    list.appendSlice(alloc, argv) catch return;
    const res = std.process.run(alloc, io, .{ .argv = list.items }) catch return;
    alloc.free(res.stdout);
    alloc.free(res.stderr);
}

fn runSelfOnSocket(alloc: std.mem.Allocator, io: std.Io, sock_path: []const u8, argv: []const []const u8) void {
    var list = std.ArrayList([]const u8).empty;
    defer list.deinit(alloc);
    list.append(alloc, "-S") catch return;
    list.append(alloc, sock_path) catch return;
    list.appendSlice(alloc, argv) catch return;
    runSelf(alloc, io, list.items);
}

fn execCommandLine(alloc: std.mem.Allocator, cl: *Client, io: std.Io, fd: i32, sock_path: []const u8, line: []const u8) !ExecResult {
    // trim
    var s = line;
    while (s.len > 0 and s[0] == ' ') s = s[1..];
    while (s.len > 0 and s[s.len - 1] == ' ') s = s[0 .. s.len - 1];
    if (s.len == 0) return .none;

    // tokenize (simple whitespace split)
    var toks = std.ArrayList([]const u8).empty;
    defer toks.deinit(alloc);
    var i: usize = 0;
    while (i < s.len) {
        while (i < s.len and s[i] == ' ') i += 1;
        if (i >= s.len) break;
        const start = i;
        while (i < s.len and s[i] != ' ') i += 1;
        try toks.append(alloc, s[start..i]);
    }
    var t = toks.items;
    if (t.len == 0) return .none;
    if (t[0].len > 1 and t[0][0] == ':') t[0] = t[0][1..];

    if (std.mem.eql(u8, t[0], "detach") or std.mem.eql(u8, t[0], "detach-client") or std.mem.eql(u8, t[0], "det") or std.mem.eql(u8, t[0], "d") or std.mem.eql(u8, t[0], "quit")) return .detach;
    if (std.mem.eql(u8, t[0], "next") or std.mem.eql(u8, t[0], "next-window") or std.mem.eql(u8, t[0], "nextw")) { const one = [_]u8{@intFromEnum(protocol.Action.next_window)}; sendFrame(alloc, fd, .action, &one) catch {}; return .none; }
    if (std.mem.eql(u8, t[0], "prev") or std.mem.eql(u8, t[0], "previous") or std.mem.eql(u8, t[0], "previous-window") or std.mem.eql(u8, t[0], "prev-window") or std.mem.eql(u8, t[0], "prevw")) { const one = [_]u8{@intFromEnum(protocol.Action.prev_window)}; sendFrame(alloc, fd, .action, &one) catch {}; return .none; }
    if (std.mem.eql(u8, t[0], "last") or std.mem.eql(u8, t[0], "last-window") or std.mem.eql(u8, t[0], "lastw")) { const one = [_]u8{@intFromEnum(protocol.Action.last_window)}; sendFrame(alloc, fd, .action, &one) catch {}; return .none; }
    if (std.mem.eql(u8, t[0], "new-window") or std.mem.eql(u8, t[0], "neww")) {
        var name: ?[]const u8 = null;
        var cwd: ?[]const u8 = null;
        var ni: usize = 1;
        while (ni < t.len) : (ni += 1) {
            if (std.mem.eql(u8, t[ni], "-n") and ni + 1 < t.len) { name = t[ni + 1]; ni += 1; continue; }
            if (std.mem.eql(u8, t[ni], "-c") and ni + 1 < t.len) { cwd = t[ni + 1]; ni += 1; continue; }
            if (t[ni].len > 0 and t[ni][0] != '-' and name == null) { name = t[ni]; }
        }
        if (name != null or cwd != null) {
            if (cl.name.len > 0) {
                var argv = std.ArrayList([]const u8).empty;
                defer argv.deinit(alloc);
                argv.appendSlice(alloc, &.{ "-S", sock_path, "window", "new", "-t", cl.name }) catch return .none;
                if (name) |n| argv.appendSlice(alloc, &.{ "-n", n }) catch return .none;
                if (cwd) |cw| argv.appendSlice(alloc, &.{ "-c", cw }) catch return .none;
                runSelf(alloc, io, argv.items);
                return .none;
            }
        }
        const one = [_]u8{@intFromEnum(protocol.Action.new_window)}; sendFrame(alloc, fd, .action, &one) catch {}; return .none;
    }
    if (std.mem.eql(u8, t[0], "select-window") or std.mem.eql(u8, t[0], "selectw")) {
        if (t.len >= 2 and (std.mem.eql(u8, t[1], "-l") or std.mem.eql(u8, t[1], "last"))) {
            const one = [_]u8{@intFromEnum(protocol.Action.last_window)}; sendFrame(alloc, fd, .action, &one) catch {};
        } else if (t.len >= 2 and (std.mem.eql(u8, t[1], "-n") or std.mem.eql(u8, t[1], "next"))) {
            const one = [_]u8{@intFromEnum(protocol.Action.next_window)}; sendFrame(alloc, fd, .action, &one) catch {};
        } else if (t.len >= 2 and (std.mem.eql(u8, t[1], "-p") or std.mem.eql(u8, t[1], "prev") or std.mem.eql(u8, t[1], "previous"))) {
            const one = [_]u8{@intFromEnum(protocol.Action.prev_window)}; sendFrame(alloc, fd, .action, &one) catch {};
        } else if (t.len >= 2) {
            const idx = std.fmt.parseInt(u16, t[1], 10) catch return .none;
            var p: [3]u8 = undefined;
            p[0] = @intFromEnum(protocol.Action.select_window);
            std.mem.writeInt(u16, p[1..3], idx, .little);
            sendFrame(alloc, fd, .action, &p) catch {};
        }
        return .none;
    }
    if (std.mem.eql(u8, t[0], "swap-window") or std.mem.eql(u8, t[0], "swapw")) {
        if (t.len >= 3) {
            const a = std.fmt.parseInt(u16, t[1], 10) catch return .none;
            const b = std.fmt.parseInt(u16, t[2], 10) catch return .none;
            var p: [5]u8 = undefined;
            p[0] = @intFromEnum(protocol.Action.swap_window);
            std.mem.writeInt(u16, p[1..3], a, .little);
            std.mem.writeInt(u16, p[3..5], b, .little);
            sendFrame(alloc, fd, .action, &p) catch {};
        } else if (t.len >= 2) {
            const idx = std.fmt.parseInt(u16, t[1], 10) catch return .none;
            var p: [3]u8 = undefined;
            p[0] = @intFromEnum(protocol.Action.swap_window);
            std.mem.writeInt(u16, p[1..3], idx, .little);
            sendFrame(alloc, fd, .action, &p) catch {};
        }
        return .none;
    }
    if (std.mem.eql(u8, t[0], "move-window") or std.mem.eql(u8, t[0], "movew")) {
        var target: ?[]const u8 = null;
        if (t.len >= 3 and std.mem.eql(u8, t[1], "-t")) target = t[2] else if (t.len >= 2 and !std.mem.eql(u8, t[1], "-t")) target = t[1];
        if (target) |tn| {
            if (cl.name.len > 0) {
                const argv = [_][]const u8{ "-S", sock_path, "window", "move", tn, cl.name };
                runSelf(alloc, io, &argv);
            }
        }
        return .none;
    }
    if (std.mem.eql(u8, t[0], "select-pane") or std.mem.eql(u8, t[0], "selectp")) {
        if (t.len >= 2 and (std.mem.eql(u8, t[1], "-l") or std.mem.eql(u8, t[1], "last"))) {
            const one = [_]u8{@intFromEnum(protocol.Action.last_pane)}; sendFrame(alloc, fd, .action, &one) catch {};
        } else if (t.len >= 2) {
            if (parsePaneId(t[1])) |pid| {
                var p: [5]u8 = undefined;
                p[0] = @intFromEnum(protocol.Action.select_pane);
                std.mem.writeInt(u32, p[1..5], pid, .little);
                sendFrame(alloc, fd, .action, &p) catch {};
            }
        }
        return .none;
    }
    if (std.mem.eql(u8, t[0], "kill-window") or std.mem.eql(u8, t[0], "killw") or std.mem.eql(u8, t[0], "close-window")) { const one = [_]u8{@intFromEnum(protocol.Action.kill_window)}; sendFrame(alloc, fd, .action, &one) catch {}; return .none; }
    if (std.mem.eql(u8, t[0], "kill-pane") or std.mem.eql(u8, t[0], "killp") or std.mem.eql(u8, t[0], "close-pane")) { const one = [_]u8{@intFromEnum(protocol.Action.kill_pane)}; sendFrame(alloc, fd, .action, &one) catch {}; return .none; }
    if (std.mem.eql(u8, t[0], "kill-session") or std.mem.eql(u8, t[0], "kill-ses")) {
        const target = if (t.len >= 2) t[1] else (if (cl.name.len > 0) cl.name else return .none);
        const argv = [_][]const u8{ "-S", sock_path, "session", "kill", target };
        runSelf(alloc, io, &argv);
        return .none;
    }
    if (std.mem.eql(u8, t[0], "respawn-pane") or std.mem.eql(u8, t[0], "respawnp") or std.mem.eql(u8, t[0], "respawn")) { const one = [_]u8{@intFromEnum(protocol.Action.respawn_pane)}; sendFrame(alloc, fd, .action, &one) catch {}; return .none; }
    if (std.mem.eql(u8, t[0], "respawn-window") or std.mem.eql(u8, t[0], "respawnw")) { const one = [_]u8{@intFromEnum(protocol.Action.respawn_window)}; sendFrame(alloc, fd, .action, &one) catch {}; return .none; }
    if (std.mem.eql(u8, t[0], "zoom") or std.mem.eql(u8, t[0], "zoom-pane") or std.mem.eql(u8, t[0], "toggle-zoom") or std.mem.eql(u8, t[0], "resizez")) { const one = [_]u8{@intFromEnum(protocol.Action.zoom_toggle)}; sendFrame(alloc, fd, .action, &one) catch {}; return .none; }
    if (std.mem.eql(u8, t[0], "sync") or std.mem.eql(u8, t[0], "sync-panes") or std.mem.eql(u8, t[0], "synchronize-panes")) { const one = [_]u8{@intFromEnum(protocol.Action.toggle_sync)}; sendFrame(alloc, fd, .action, &one) catch {}; return .none; }
    if (std.mem.eql(u8, t[0], "clear") or std.mem.eql(u8, t[0], "clear-history") or std.mem.eql(u8, t[0], "clearhist") or std.mem.eql(u8, t[0], "clear-pane")) { const one = [_]u8{@intFromEnum(protocol.Action.clear_history)}; sendFrame(alloc, fd, .action, &one) catch {}; return .none; }
    if (std.mem.eql(u8, t[0], "paste-buffer") or std.mem.eql(u8, t[0], "pasteb") or std.mem.eql(u8, t[0], "paste")) { const one = [_]u8{@intFromEnum(protocol.Action.paste_buffer)}; sendFrame(alloc, fd, .action, &one) catch {}; return .none; }
    if (std.mem.eql(u8, t[0], "last-pane") or std.mem.eql(u8, t[0], "lastp")) { const one = [_]u8{@intFromEnum(protocol.Action.last_pane)}; sendFrame(alloc, fd, .action, &one) catch {}; return .none; }
    if (std.mem.eql(u8, t[0], "swap-pane") or std.mem.eql(u8, t[0], "swapp")) {
        var up = false;
        if (t.len >= 2) up = std.mem.eql(u8, t[1], "-U") or std.mem.eql(u8, t[1], "up");
        const one = [_]u8{@intFromEnum(if (up) protocol.Action.swap_pane_up else protocol.Action.swap_pane_down)};
        sendFrame(alloc, fd, .action, &one) catch {};
        return .none;
    }
    if (std.mem.eql(u8, t[0], "break-pane") or std.mem.eql(u8, t[0], "breakp")) { const one = [_]u8{@intFromEnum(protocol.Action.break_pane)}; sendFrame(alloc, fd, .action, &one) catch {}; return .none; }
    if (std.mem.eql(u8, t[0], "join-pane") or std.mem.eql(u8, t[0], "joinp") or std.mem.eql(u8, t[0], "join")) {
        var dst: ?[]const u8 = null;
        var j: usize = 1;
        while (j < t.len) : (j += 1) {
            if (std.mem.eql(u8, t[j], "-t") and j + 1 < t.len) { j += 1; dst = t[j]; }
            else if (dst == null and t[j].len > 0 and t[j][0] != '-') dst = t[j];
        }
        if (dst) |d| {
            var p = std.ArrayList(u8).empty;
            defer p.deinit(alloc);
            p.append(alloc, @intFromEnum(protocol.Action.join_pane)) catch return .none;
            p.appendSlice(alloc, d) catch return .none;
            sendFrame(alloc, fd, .action, p.items) catch {};
        }
        return .none;
    }
    if (std.mem.eql(u8, t[0], "rotate-window") or std.mem.eql(u8, t[0], "rotate") or std.mem.eql(u8, t[0], "rotatew")) { const one = [_]u8{@intFromEnum(protocol.Action.rotate_panes)}; sendFrame(alloc, fd, .action, &one) catch {}; return .none; }
    if (std.mem.eql(u8, t[0], "next-layout") or std.mem.eql(u8, t[0], "layout-next")) { const one = [_]u8{@intFromEnum(protocol.Action.layout_next)}; sendFrame(alloc, fd, .action, &one) catch {}; return .none; }
    if (std.mem.eql(u8, t[0], "prev-layout") or std.mem.eql(u8, t[0], "layout-prev")) { const one = [_]u8{@intFromEnum(protocol.Action.layout_prev)}; sendFrame(alloc, fd, .action, &one) catch {}; return .none; }
    if (std.mem.eql(u8, t[0], "select-layout") or std.mem.eql(u8, t[0], "layout")) {
        if (t.len >= 2 and (std.mem.eql(u8, t[1], "-n") or std.mem.eql(u8, t[1], "next"))) {
            const one = [_]u8{@intFromEnum(protocol.Action.layout_next)};
            sendFrame(alloc, fd, .action, &one) catch {};
            return .none;
        }
        const name = if (t.len >= 2) t[1] else "tiled";
        var p = std.ArrayList(u8).empty;
        defer p.deinit(alloc);
        p.append(alloc, @intFromEnum(protocol.Action.select_layout)) catch return .none;
        p.appendSlice(alloc, name) catch return .none;
        sendFrame(alloc, fd, .action, p.items) catch {};
        return .none;
    }
    if (std.mem.eql(u8, t[0], "mouse") or std.mem.eql(u8, t[0], "toggle-mouse")) {
        cl.mouse = !cl.mouse;
        const seq = if (cl.mouse) "\x1b[?1000h\x1b[?1002h\x1b[?1006h" else "\x1b[?1000l\x1b[?1002l\x1b[?1003l\x1b[?1006l";
        pty.writeAllRaw(1, seq) catch {};
        cl.drawAll() catch {};
        return .none;
    }
    if (std.mem.eql(u8, t[0], "source-file") or std.mem.eql(u8, t[0], "source")) {
        if (t.len >= 2) {
            const name_start = t[1].ptr - s.ptr;
            const path = s[name_start..];
            const argv = [_][]const u8{ "config", "source-file", path };
            runSelf(alloc, io, &argv);
        }
        return .none;
    }
    if (std.mem.eql(u8, t[0], "resize-pane") or std.mem.eql(u8, t[0], "resizep")) {
        var dir: u8 = 3;
        var pct: u8 = 10;
        var ri: usize = 1;
        while (ri < t.len) : (ri += 1) {
            const a = t[ri];
            if (std.mem.eql(u8, a, "-Z")) {
                const one = [_]u8{@intFromEnum(protocol.Action.zoom_toggle)};
                sendFrame(alloc, fd, .action, &one) catch {};
                return .none;
            } else if (std.mem.eql(u8, a, "-L") or std.mem.eql(u8, a, "left")) dir = 0
            else if (std.mem.eql(u8, a, "-D") or std.mem.eql(u8, a, "down")) dir = 1
            else if (std.mem.eql(u8, a, "-U") or std.mem.eql(u8, a, "up")) dir = 2
            else if (std.mem.eql(u8, a, "-R") or std.mem.eql(u8, a, "right")) dir = 3
            else {
                var sv = a;
                if (sv.len > 0 and sv[sv.len - 1] == '%') sv = sv[0 .. sv.len - 1];
                pct = std.fmt.parseInt(u8, sv, 10) catch pct;
            }
        }
        var p: [3]u8 = undefined;
        p[0] = @intFromEnum(protocol.Action.resize_pane);
        p[1] = dir;
        p[2] = pct;
        sendFrame(alloc, fd, .action, &p) catch {};
        return .none;
    }
    if (std.mem.eql(u8, t[0], "split") or std.mem.eql(u8, t[0], "split-window") or std.mem.eql(u8, t[0], "splitw") or std.mem.eql(u8, t[0], "split-pane") or std.mem.eql(u8, t[0], "splitp") or std.mem.eql(u8, t[0], "vsplit") or std.mem.eql(u8, t[0], "hsplit")) {
        var horizontal = std.mem.eql(u8, t[0], "hsplit");
        var cwd: ?[]const u8 = null;
        var si: usize = 1;
        while (si < t.len) : (si += 1) {
            const a = t[si];
            if (std.mem.eql(u8, a, "-h")) { horizontal = true; continue; }
            if (std.mem.eql(u8, a, "-v")) { horizontal = false; continue; }
            if (std.mem.eql(u8, a, "-c") and si + 1 < t.len) { cwd = t[si + 1]; si += 1; continue; }
        }
        const act: protocol.Action = if (horizontal) .split_horizontal else .split_vertical;
        if (cwd) |cw| {
            var p = std.ArrayList(u8).empty;
            defer p.deinit(alloc);
            p.append(alloc, @intFromEnum(act)) catch return .none;
            p.append(alloc, 0) catch return .none; // flags
            p.appendSlice(alloc, cw) catch return .none;
            sendFrame(alloc, fd, .action, p.items) catch {};
        } else {
            const one = [_]u8{@intFromEnum(act)};
            sendFrame(alloc, fd, .action, &one) catch {};
        }
        return .none;
    }

    if (std.mem.eql(u8, t[0], "rename") or std.mem.eql(u8, t[0], "rename-window") or std.mem.eql(u8, t[0], "renamew")) {
        const name = if (t.len >= 2) blk: {
            const name_start = t[1].ptr - s.ptr;
            break :blk s[name_start..];
        } else "";
        var p = std.ArrayList(u8).empty;
        defer p.deinit(alloc);
        try p.append(alloc, @intFromEnum(protocol.Action.rename_window));
        var b2: [2]u8 = undefined;
        std.mem.writeInt(u16, &b2, cl.win, .little);
        try p.appendSlice(alloc, &b2);
        try p.appendSlice(alloc, name);
        sendFrame(alloc, fd, .action, p.items) catch {};
        return .none;
    }

    if (std.mem.eql(u8, t[0], "rename-session")) {
        if (t.len >= 2) {
            const name_start = t[1].ptr - s.ptr;
            const name = s[name_start..];
            var p = std.ArrayList(u8).empty;
            defer p.deinit(alloc);
            try p.append(alloc, @intFromEnum(protocol.Action.rename_session));
            try p.appendSlice(alloc, name);
            sendFrame(alloc, fd, .action, p.items) catch {};
        }
        return .none;
    }

    if (std.mem.eql(u8, t[0], "window")) {
        if (t.len >= 2) {
            if (std.mem.eql(u8, t[1], "close") or std.mem.eql(u8, t[1], "kill")) {
                const one = [_]u8{@intFromEnum(protocol.Action.kill_window)};
                sendFrame(alloc, fd, .action, &one) catch {};
                return .none;
            } else if (std.mem.eql(u8, t[1], "new")) {
                const one = [_]u8{@intFromEnum(protocol.Action.new_window)};
                sendFrame(alloc, fd, .action, &one) catch {};
                return .none;
            } else if (std.mem.eql(u8, t[1], "next")) {
                const one = [_]u8{@intFromEnum(protocol.Action.next_window)};
                sendFrame(alloc, fd, .action, &one) catch {};
                return .none;
            } else if (std.mem.eql(u8, t[1], "prev") or std.mem.eql(u8, t[1], "previous")) {
                const one = [_]u8{@intFromEnum(protocol.Action.prev_window)};
                sendFrame(alloc, fd, .action, &one) catch {};
                return .none;
            } else if (std.mem.eql(u8, t[1], "rename")) {
                if (t.len >= 3) {
                    // join rest as name
                    const name_start = t[2].ptr - s.ptr;
                    const name = s[name_start..];
                    var p = std.ArrayList(u8).empty;
                    defer p.deinit(alloc);
                    try p.append(alloc, @intFromEnum(protocol.Action.rename_window));
                    var b2: [2]u8 = undefined;
                    std.mem.writeInt(u16, &b2, cl.win, .little);
                    try p.appendSlice(alloc, &b2);
                    try p.appendSlice(alloc, name);
                    sendFrame(alloc, fd, .action, p.items) catch {};
                }
                return .none;
            } else if (std.mem.eql(u8, t[1], "move")) {
                if (t.len >= 3) {
                    var p = std.ArrayList(u8).empty;
                    defer p.deinit(alloc);
                    try p.append(alloc, @intFromEnum(protocol.Action.move_window));
                    try p.appendSlice(alloc, t[2]);
                    sendFrame(alloc, fd, .action, p.items) catch {};
                }
                return .none;
            } else if (std.mem.eql(u8, t[1], "sync")) {
                const one = [_]u8{@intFromEnum(protocol.Action.toggle_sync)};
                sendFrame(alloc, fd, .action, &one) catch {};
                return .none;
            } else if (std.mem.eql(u8, t[1], "remain-on-exit") or std.mem.eql(u8, t[1], "remain")) {
                const one = [_]u8{@intFromEnum(protocol.Action.toggle_remain_on_exit)};
                sendFrame(alloc, fd, .action, &one) catch {};
                return .none;
            } else if (std.mem.eql(u8, t[1], "last")) {
                const one = [_]u8{@intFromEnum(protocol.Action.last_window)};
                sendFrame(alloc, fd, .action, &one) catch {};
                return .none;
            } else if (std.mem.eql(u8, t[1], "select") and t.len >= 3 and std.mem.eql(u8, t[2], "-l")) {
                const one = [_]u8{@intFromEnum(protocol.Action.last_window)};
                sendFrame(alloc, fd, .action, &one) catch {};
                return .none;
            } else if (std.mem.eql(u8, t[1], "select")) {
                if (t.len >= 3) {
                    const idx = std.fmt.parseInt(u16, t[2], 10) catch return .none;
                    var p: [3]u8 = undefined;
                    p[0] = @intFromEnum(protocol.Action.select_window);
                    std.mem.writeInt(u16, p[1..3], idx, .little);
                    sendFrame(alloc, fd, .action, &p) catch {};
                }
                return .none;
            } else if (std.mem.eql(u8, t[1], "respawn")) {
                const one = [_]u8{@intFromEnum(protocol.Action.respawn_window)};
                sendFrame(alloc, fd, .action, &one) catch {};
                return .none;
            } else if (std.mem.eql(u8, t[1], "rotate")) {
                const one = [_]u8{@intFromEnum(protocol.Action.rotate_panes)};
                sendFrame(alloc, fd, .action, &one) catch {};
                return .none;
            } else if (std.mem.eql(u8, t[1], "monitor")) {
                const kind = if (t.len >= 3) t[2] else "activity";
                const act: protocol.Action = if (std.mem.eql(u8, kind, "bell")) .toggle_monitor_bell
                    else .toggle_monitor_activity;
                const one = [_]u8{@intFromEnum(act)};
                sendFrame(alloc, fd, .action, &one) catch {};
                return .none;
            } else if (std.mem.eql(u8, t[1], "layout")) {
                const name = if (t.len >= 3) t[2] else "tiled";
                if (std.mem.eql(u8, name, "next")) {
                    const one = [_]u8{@intFromEnum(protocol.Action.layout_next)};
                    sendFrame(alloc, fd, .action, &one) catch {};
                } else {
                    var buf = std.ArrayList(u8).empty;
                    defer buf.deinit(alloc);
                    buf.append(alloc, @intFromEnum(protocol.Action.select_layout)) catch return .none;
                    buf.appendSlice(alloc, name) catch return .none;
                    sendFrame(alloc, fd, .action, buf.items) catch {};
                }
                return .none;
            }
        }
        return .none;
    }

    if (std.mem.eql(u8, t[0], "pane")) {
        if (t.len >= 2) {
            if (std.mem.eql(u8, t[1], "select")) {
                if (t.len >= 3) {
                    if (parsePaneId(t[2])) |pid| {
                        var p: [5]u8 = undefined;
                        p[0] = @intFromEnum(protocol.Action.select_pane);
                        std.mem.writeInt(u32, p[1..5], pid, .little);
                        sendFrame(alloc, fd, .action, &p) catch {};
                    }
                }
            } else if (std.mem.eql(u8, t[1], "respawn")) {
                const one = [_]u8{@intFromEnum(protocol.Action.respawn_pane)};
                sendFrame(alloc, fd, .action, &one) catch {};
            } else if (std.mem.eql(u8, t[1], "swap")) {
                const up = t.len >= 3 and (std.mem.eql(u8, t[2], "-U") or std.mem.eql(u8, t[2], "up"));
                const one = [_]u8{@intFromEnum(if (up) protocol.Action.swap_pane_up else protocol.Action.swap_pane_down)};
                sendFrame(alloc, fd, .action, &one) catch {};
            } else if (std.mem.eql(u8, t[1], "break")) {
                const one = [_]u8{@intFromEnum(protocol.Action.break_pane)};
                sendFrame(alloc, fd, .action, &one) catch {};
            } else if (std.mem.eql(u8, t[1], "rotate")) {
                const one = [_]u8{@intFromEnum(protocol.Action.rotate_panes)};
                sendFrame(alloc, fd, .action, &one) catch {};
            } else if (std.mem.eql(u8, t[1], "resize")) {
                var dir: u8 = 3;
                var pct: u8 = 10;
                var ri: usize = 2;
                while (ri < t.len) : (ri += 1) {
                    const a = t[ri];
                    if (std.mem.eql(u8, a, "-L") or std.mem.eql(u8, a, "left")) dir = 0
                    else if (std.mem.eql(u8, a, "-D") or std.mem.eql(u8, a, "down")) dir = 1
                    else if (std.mem.eql(u8, a, "-U") or std.mem.eql(u8, a, "up")) dir = 2
                    else if (std.mem.eql(u8, a, "-R") or std.mem.eql(u8, a, "right")) dir = 3
                    else {
                        var sv = a;
                        if (sv.len > 0 and sv[sv.len - 1] == '%') sv = sv[0 .. sv.len - 1];
                        pct = std.fmt.parseInt(u8, sv, 10) catch pct;
                    }
                }
                var p: [3]u8 = undefined;
                p[0] = @intFromEnum(protocol.Action.resize_pane);
                p[1] = dir;
                p[2] = pct;
                sendFrame(alloc, fd, .action, &p) catch {};
            } else if (std.mem.eql(u8, t[1], "split")) {
                var vertical = true;
                for (t[2..]) |a| { if (std.mem.eql(u8, a, "-v")) vertical = false; if (std.mem.eql(u8, a, "-h")) vertical = true; }
                const one = [_]u8{@intFromEnum(if (vertical) protocol.Action.split_vertical else protocol.Action.split_horizontal)};
                sendFrame(alloc, fd, .action, &one) catch {};
            } else if (std.mem.eql(u8, t[1], "select")) {
                if (t.len >= 3 and std.mem.eql(u8, t[2], "-l")) {
                    const one = [_]u8{@intFromEnum(protocol.Action.last_pane)};
                    sendFrame(alloc, fd, .action, &one) catch {};
                } else {
                    var id: ?u32 = null;
                    var si: usize = 2;
                    while (si < t.len) : (si += 1) {
                        if (std.mem.eql(u8, t[si], "-t") and si + 1 < t.len) { si += 1; id = parsePaneId(t[si]); }
                        else if (t[si].len > 0 and t[si][0] != '-') id = parsePaneId(t[si]);
                    }
                    if (id) |pid| {
                        var buf = std.ArrayList(u8).empty;
                        defer buf.deinit(alloc);
                        buf.append(alloc, @intFromEnum(protocol.Action.select_pane)) catch return .none;
                        var b: [4]u8 = undefined;
                        std.mem.writeInt(u32, &b, pid, .little);
                        buf.appendSlice(alloc, &b) catch return .none;
                        sendFrame(alloc, fd, .action, buf.items) catch {};
                    }
                }
            } else if (std.mem.eql(u8, t[1], "kill")) {
                const one = [_]u8{@intFromEnum(protocol.Action.kill_pane)};
                sendFrame(alloc, fd, .action, &one) catch {};
            } else if (std.mem.eql(u8, t[1], "zoom")) {
                const one = [_]u8{@intFromEnum(protocol.Action.zoom_toggle)};
                sendFrame(alloc, fd, .action, &one) catch {};
            } else if (std.mem.eql(u8, t[1], "clear")) {
                const one = [_]u8{@intFromEnum(protocol.Action.clear_history)};
                sendFrame(alloc, fd, .action, &one) catch {};
            } else if (std.mem.eql(u8, t[1], "last")) {
                const one = [_]u8{@intFromEnum(protocol.Action.last_pane)};
                sendFrame(alloc, fd, .action, &one) catch {};
            }
        }
        return .none;
    }

    if (std.mem.eql(u8, t[0], "session")) {
        if (t.len >= 2) {
            if (std.mem.eql(u8, t[1], "close") or std.mem.eql(u8, t[1], "detach")) {
                return .detach;
            } else if (std.mem.eql(u8, t[1], "rename")) {
                if (t.len >= 3) {
                    const name_start = t[2].ptr - s.ptr;
                    const name = s[name_start..];
                    var p = std.ArrayList(u8).empty;
                    defer p.deinit(alloc);
                    try p.append(alloc, @intFromEnum(protocol.Action.rename_session));
                    try p.appendSlice(alloc, name);
                    sendFrame(alloc, fd, .action, p.items) catch {};
                }
                return .none;
            } else if (std.mem.eql(u8, t[1], "kill")) {
                // kill current if no name, else one-shot
                if (t.len == 2) {
                    // kill current session by name via one-shot
                    if (cl.name.len > 0) {
                        const argv = [_][]const u8{ "-S", sock_path, "session", "kill", cl.name };
                        runSelf(alloc, io, &argv);
                    }
                } else {
                    runSelfOnSocket(alloc, io, sock_path, t);
                }
                return .none;
            }
        }
        // session new/list etc: run as climux command
        runSelfOnSocket(alloc, io, sock_path, t);
        return .none;
    }

    if (std.mem.eql(u8, t[0], "config") or std.mem.eql(u8, t[0], "server")) {
        runSelfOnSocket(alloc, io, sock_path, t);
        return .none;
    }

    // fallback: try as climux command
    runSelfOnSocket(alloc, io, sock_path, t);
    return .none;
}

fn sendMouse(alloc: std.mem.Allocator, fd: i32, ev: MouseEvent) !void {
    var p: [7]u8 = undefined;
    p[0] = ev.kind;
    p[1] = ev.button;
    p[2] = ev.mods;
    std.mem.writeInt(u16, p[3..5], ev.x, .little);
    std.mem.writeInt(u16, p[5..7], ev.y, .little);
    try sendFrame(alloc, fd, .mouse, &p);
}


test "isIncompleteMouse carries split X10 and SGR reports" {
    try std.testing.expect(isIncompleteMouse("\x1b[M"));
    try std.testing.expect(isIncompleteMouse("\x1b[M\x20\x21"));
    try std.testing.expect(!isIncompleteMouse("\x1b[M\x20\x21\x21"));
    try std.testing.expect(isIncompleteMouse("\x1b[<0;10"));
    try std.testing.expect(!isIncompleteMouse("\x1b[<0;10;5M"));
}

test "filterPaste caps a never-ending paste" {
    const a = std.testing.allocator;
    var cl = Client{ .alloc = a };
    defer cl.paste_buf.deinit(a);
    var out = std.ArrayList(u8).empty;
    defer out.deinit(a);
    filterPaste(&cl, a, -1, "\x1b[200~", &out);
    try std.testing.expect(cl.paste_capturing);
    const chunk = try a.alloc(u8, 1 << 20);
    defer a.free(chunk);
    @memset(chunk, 'x');
    var written: usize = 0;
    while (written < max_paste + chunk.len) : (written += chunk.len) filterPaste(&cl, a, -1, chunk, &out);
    try std.testing.expectEqual(max_paste, cl.paste_buf.items.len);
    filterPaste(&cl, a, -1, "\x1b[201~", &out); // end marker is still detected after the cap
    try std.testing.expect(!cl.paste_capturing);
}

test "fuzz: bracketed paste parsing is independent of read splits" {
    const a = std.testing.allocator;
    const Frag = [_][]const u8{ "\x1b[200~", "\x1b[201~", "\x1b[20", "0~", "\x1b[", "\x1b", "a", "xy", "\x1b[201" };

    const check = struct {
        fn run(alloc: std.mem.Allocator, stream: []const u8, splits: []const usize) !void {
            var cl = Client{ .alloc = alloc };
            defer cl.paste_buf.deinit(alloc);
            var out = std.ArrayList(u8).empty;
            defer out.deinit(alloc);
            var start: usize = 0;
            for (splits) |sp| {
                filterPaste(&cl, alloc, -1, stream[start..sp], &out);
                start = sp;
            }
            filterPaste(&cl, alloc, -1, stream[start..], &out);

            var whole = Client{ .alloc = alloc };
            defer whole.paste_buf.deinit(alloc);
            var whole_out = std.ArrayList(u8).empty;
            defer whole_out.deinit(alloc);
            filterPaste(&whole, alloc, -1, stream, &whole_out);

            try std.testing.expectEqualSlices(u8, whole_out.items, out.items);
            try std.testing.expectEqualSlices(u8, whole.paste_buf.items, cl.paste_buf.items);
            try std.testing.expectEqual(whole.paste_state, cl.paste_state);
            try std.testing.expectEqual(whole.paste_capturing, cl.paste_capturing);
        }
    };

    var prng = std.Random.DefaultPrng.init(0x9a5e);
    const rnd = prng.random();
    var it: usize = 0;
    while (it < 500) : (it += 1) {
        var stream = std.ArrayList(u8).empty;
        defer stream.deinit(a);
        const n = rnd.intRangeAtMost(usize, 1, 30);
        for (0..n) |_| try stream.appendSlice(a, Frag[rnd.intRangeLessThan(usize, 0, Frag.len)]);
        var splits = std.ArrayList(usize).empty;
        defer splits.deinit(a);
        var pos: usize = 0;
        while (pos < stream.items.len) {
            pos += rnd.intRangeAtMost(usize, 1, 8);
            if (pos >= stream.items.len) break;
            // a call ending right after ESC flushes it by design, so skip that split
            if (stream.items[pos - 1] == 0x1b) continue;
            try splits.append(a, pos);
        }
        try check.run(a, stream.items, splits.items);
    }
}

test "parseMouseAt parses X10 release" {
    const rel = parseMouseAt("\x1b[M\x23\x21\x21").?; // 0x23-32 = 3 => release
    try std.testing.expectEqual(@as(u8, mouse_release), rel.ev.kind);
    try std.testing.expectEqual(@as(u16, 0), rel.ev.x);
    try std.testing.expectEqual(@as(u16, 0), rel.ev.y);
}
test "parseMouseAt reads X10 coordinates as raw bytes" {
    const r = parseMouseAt("\x1b[M\x20\xA1\xA2").?; // high coordinate bytes are not UTF-8
    try std.testing.expectEqual(@as(u16, 0xA1 - 33), r.ev.x);
    try std.testing.expectEqual(@as(u16, 0xA2 - 33), r.ev.y);
    try std.testing.expectEqual(@as(usize, 6), r.len);
}

test "parseMouseAt parses SGR modifiers/release/drag" {
    const mods = parseMouseAt("\x1b[<60;2;3M").?; // drag+shift+alt+ctrl
    try std.testing.expectEqual(@as(u8, mouse_drag), mods.ev.kind);
    try std.testing.expect(mods.ev.mods & 1 != 0);
    try std.testing.expect(mods.ev.mods & 2 != 0);
    try std.testing.expect(mods.ev.mods & 4 != 0);
    const rel = parseMouseAt("\x1b[<0;2;3m").?;
    try std.testing.expectEqual(@as(u8, mouse_release), rel.ev.kind);
    const wheel = parseMouseAt("\x1b[<65;1;1M").?;
    try std.testing.expectEqual(@as(u8, mouse_wheel_down), wheel.ev.kind);
    const hleft = parseMouseAt("\x1b[<66;1;1M").?;
    try std.testing.expectEqual(@as(u8, mouse_wheel_left), hleft.ev.kind);
    const hright = parseMouseAt("\x1b[<67;1;1M").?;
    try std.testing.expectEqual(@as(u8, mouse_wheel_right), hright.ev.kind);
}
test "parseMouseAt parses SGR, X10 and rejects non-mouse" {
    const p = parseMouseAt("\x1b[<0;10;5M").?;
    try std.testing.expectEqual(mouse_press, p.ev.kind);
    try std.testing.expectEqual(@as(u8, 0), p.ev.button);
    try std.testing.expectEqual(@as(u16, 9), p.ev.x);
    try std.testing.expectEqual(@as(u16, 4), p.ev.y);
    try std.testing.expectEqual(@as(usize, 10), p.len);
    const r = parseMouseAt("\x1b[<2;1;1m").?;
    try std.testing.expectEqual(mouse_release, r.ev.kind);
    try std.testing.expectEqual(@as(u8, 2), r.ev.button);
    const w = parseMouseAt("\x1b[<64;1;1M").?;
    try std.testing.expectEqual(mouse_wheel_up, w.ev.kind);
    const d = parseMouseAt("\x1b[<32;3;4M").?;
    try std.testing.expectEqual(mouse_drag, d.ev.kind);
    // X10: button 0 at 1-based (1,1) -> 0-based (0,0)
    const x = parseMouseAt("\x1b[M\x20\x21\x21").?;
    try std.testing.expectEqual(mouse_press, x.ev.kind);
    try std.testing.expectEqual(@as(u16, 0), x.ev.x);
    try std.testing.expectEqual(@as(u16, 0), x.ev.y);
    try std.testing.expectEqual(@as(usize, 6), x.len);
    try std.testing.expect(parseMouseAt("\x1b[<0;10") == null);
    try std.testing.expect(parseMouseAt("\x1b[A") == null);
    try std.testing.expect(parseMouseAt("ab") == null);
}

// ---- popup menu (docs/plans/popup-menu.md) ----

const Rect = struct { x: u16, y: u16, w: u16, h: u16 };

const MenuItem = struct {
    label: []const u8,
    action: ?protocol.Action = null,
    detach: bool = false,
};

const Menu = struct {
    items: []const MenuItem,
    selected: usize = 0,
    x: u16,
    y: u16,
    hint: []const u8 = "",
};

const HintMatch = struct {
    text: []u8,
    x: u16,
    y: u16,
};

const menu_items = [_]MenuItem{
    .{ .label = "Split vertical", .action = .split_vertical },
    .{ .label = "Split horizontal", .action = .split_horizontal },
    .{ .label = "New window", .action = .new_window },
    .{ .label = "Next window", .action = .next_window },
    .{ .label = "Previous window", .action = .prev_window },
    .{ .label = "Zoom", .action = .zoom_toggle },
    .{ .label = "Copy mode", .action = .copy_mode },
    .{ .label = "Paste buffer", .action = .paste_buffer },
    .{ .label = "Respawn pane", .action = .respawn_pane },
    .{ .label = "Kill pane", .action = .kill_pane },
    .{ .label = "Kill window", .action = .kill_window },
    .{ .label = "Detach", .action = null, .detach = true },
};

/// Pure menu geometry: the box is sized to the longest label + 2 for the
/// borders and item count + 2 for the top/bottom borders, then clamped
/// fully inside 0..cols x 0..(rows+1) (the status row is a valid menu area).
fn menuLayout(m: Menu, cols: u16, rows: u16) Rect {
    if (m.items.len == 0) return .{ .x = 0, .y = 0, .w = 0, .h = 0 };
    var max_len: usize = m.hint.len;
    for (m.items) |it| {
        const shown = if (std.mem.indexOfScalar(u8, it.label, '\t')) |ix| it.label[0..ix] else it.label;
        if (shown.len > max_len) max_len = shown.len;
    }
    const natural_w: usize = max_len + 2;
    const natural_h: usize = m.items.len + 2;
    const total_rows: u16 = rows +| 1;
    const w: u16 = @intCast(@min(natural_w, @as(usize, cols)));
    const h: u16 = @intCast(@min(natural_h, @as(usize, total_rows)));
    const x: u16 = if (w > 0) @intCast(@min(m.x, cols - w)) else 0;
    const y: u16 = if (h > 0) @intCast(@min(m.y, total_rows - h)) else 0;
    return .{ .x = x, .y = y, .w = w, .h = h };
}

/// First visible menu row, so the selected item stays inside the box.
fn menuStart(m: *const Menu, max_rows: usize) usize {
    if (max_rows == 0 or m.items.len <= max_rows or m.selected < max_rows) return 0;
    return @min(m.selected - max_rows + 1, m.items.len - max_rows);
}

fn drawMenu(out: *std.ArrayList(u8), alloc: std.mem.Allocator, m: *const Menu, rect: Rect) !void {
    if (rect.w < 2 or rect.h < 2 or m.items.len == 0) return;
    var cup: [32]u8 = undefined;
    const inner: usize = @as(usize, rect.w) - 2;
    var s = std.fmt.bufPrint(&cup, "\x1b[{d};{d}H", .{ rect.y + 1, rect.x + 1 }) catch return;
    try out.appendSlice(alloc, s);
    try out.appendSlice(alloc, "\x1b[0m┌");
    for (0..inner) |_| try out.appendSlice(alloc, "─");
    try out.appendSlice(alloc, "┐");
    const max_rows: usize = @min(@as(usize, rect.h) - 2, m.items.len);
    const start = menuStart(m, max_rows);
    var i: usize = 0;
    while (i < max_rows) : (i += 1) {
        s = std.fmt.bufPrint(&cup, "\x1b[{d};{d}H", .{ rect.y + 1 + @as(u16, @intCast(i + 1)), rect.x + 1 }) catch continue;
        try out.appendSlice(alloc, s);
        try out.appendSlice(alloc, "\x1b[0m│");
        const sel = start + i == m.selected;
        if (sel) try out.appendSlice(alloc, "\x1b[0;7m");
        const label = m.items[start + i].label;
        const shown = if (std.mem.indexOfScalar(u8, label, '\t')) |ix| label[0..ix] else label;
        const n: usize = @min(shown.len, inner);
        try out.appendSlice(alloc, shown[0..n]);
        for (n..inner) |_| try out.append(alloc, ' ');
        if (sel) try out.appendSlice(alloc, "\x1b[0m");
        try out.appendSlice(alloc, "│");
    }
    const bottom_row: u16 = rect.y + 1 + @as(u16, @intCast(max_rows + 1));
    s = std.fmt.bufPrint(&cup, "\x1b[{d};{d}H", .{ bottom_row, rect.x + 1 }) catch return;
    try out.appendSlice(alloc, s);
    try out.appendSlice(alloc, "\x1b[0m└");
    if (m.hint.len > 0 and m.hint.len + 2 <= inner) {
        try out.appendSlice(alloc, " ");
        try out.appendSlice(alloc, m.hint);
        try out.appendSlice(alloc, " ");
        const used = m.hint.len + 2;
        for (0..inner - used) |_| try out.appendSlice(alloc, "─");
    } else {
        for (0..inner) |_| try out.appendSlice(alloc, "─");
    }
    try out.appendSlice(alloc, "┘\x1b[0m");
}

const MenuCmd = enum { up, down, home, end, page_up, page_down, activate, cancel };

const MenuInput = struct {
    state: enum { normal, esc, csi, ss3 } = .normal,
    param: u32 = 0,

    fn feed(self: *MenuInput, b: u8) ?MenuCmd {
        switch (self.state) {
            .normal => switch (b) {
                'j' => return .down,
                'k' => return .up,
                'g' => return .home,
                'G' => return .end,
                '\r', '\n' => return .activate,
                'q' => return .cancel,
                0x1b => {
                    self.state = .esc;
                    return null;
                },
                else => return null,
            },
            .esc => {
                self.state = .normal;
                self.param = 0;
                switch (b) {
                    '[' => self.state = .csi,
                    'O' => self.state = .ss3,
                    else => return .cancel,
                }
                return null;
            },
            .csi => {
                if (b >= 0x40 and b <= 0x7e) {
                    self.state = .normal;
                    const prm = self.param;
                    self.param = 0;
                    return switch (b) {
                        'A' => .up,
                        'B' => .down,
                        'H' => .home,
                        'F' => .end,
                        '~' => switch (prm) {
                            1, 7 => .home,
                            4, 8 => .end,
                            5 => .page_up,
                            6 => .page_down,
                            else => null,
                        },
                        else => null,
                    };
                }
                if (b >= '0' and b <= '9') self.param = self.param *| 10 +| (b - '0');
                return null;
            },
            .ss3 => {
                self.state = .normal;
                return switch (b) {
                    'A' => .up,
                    'B' => .down,
                    'H' => .home,
                    'F' => .end,
                    else => null,
                };
            },
        }
    }

    fn flush(self: *MenuInput) ?MenuCmd {
        if (self.state != .esc) return null;
        self.state = .normal;
        return .cancel;
    }
};

const MenuResolve = union(enum) {
    action: protocol.Action,
    detach,
};

fn resolveMenuItem(m: *const Menu, idx: usize) ?MenuResolve {
    if (idx >= m.items.len) return null;
    const item = m.items[idx];
    if (item.action) |a| return .{ .action = a };
    return .{ .detach = {} };
}

test "parseMouseAt saturates huge SGR numbers" {
    const r = parseMouseAt("\x1b[<4294967296;4294967296;4294967296M");
    try std.testing.expect(r != null);
}

test "attention inbox reports numeric unread count" {
    const flags = [_]u8{ 0, protocol.WindowFlags.bell, protocol.WindowFlags.activity, protocol.WindowFlags.bell | protocol.WindowFlags.activity, 0 };
    try std.testing.expectEqual(@as(usize, 3), Client.attentionCount(&flags));
    try std.testing.expectEqual(@as(usize, 0), Client.attentionCount(&[_]u8{}));
    var buf: [24]u8 = undefined;
    try std.testing.expectEqualStrings("", Client.attentionLabel(0, &buf));
    try std.testing.expectEqualStrings("[!3] ", Client.attentionLabel(3, &buf));
}

test "session menu filters by typed query" {
    const a = std.testing.allocator;
    var cl = Client{ .alloc = a };
    defer {
        for (cl.menu_owned_labels.items) |s| a.free(s);
        cl.menu_owned_labels.deinit(a);
        cl.menu_owned_items.deinit(a);
        cl.menu_filter.deinit(a);
    }
    for ([_][]const u8{ "main", "work", "dev" }) |name| {
        try cl.menu_owned_labels.append(a, try a.dupe(u8, name));
    }
    cl.menu = .{ .items = &.{}, .selected = 0, .x = 0, .y = 0 };
    cl.menu_kind = .sessions;
    try cl.menu_filter.appendSlice(a, "ma");
    cl.filterSessionMenu();
    try std.testing.expectEqual(@as(usize, 1), cl.menu.?.items.len);
    try std.testing.expectEqualStrings("main", cl.menu.?.items[0].label);
    cl.menu_filter.clearRetainingCapacity();
    cl.filterSessionMenu();
    try std.testing.expectEqual(@as(usize, 3), cl.menu.?.items.len);
}

test "fuzzy filter matches subsequence and ranks word starts" {
    try std.testing.expect(Client.fuzzyScore("ma", "main") != null);
    try std.testing.expect(Client.fuzzyScore("mn", "main") != null);
    try std.testing.expect(Client.fuzzyScore("xyz", "main") == null);
    const a = std.testing.allocator;
    var cl = Client{ .alloc = a };
    defer {
        for (cl.menu_owned_labels.items) |s| a.free(s);
        cl.menu_owned_labels.deinit(a);
        cl.menu_owned_items.deinit(a);
        cl.menu_filter.deinit(a);
    }
    for ([_][]const u8{ "my-main", "main", "admin" }) |name| {
        try cl.menu_owned_labels.append(a, try a.dupe(u8, name));
    }
    cl.menu = .{ .items = &.{}, .selected = 0, .x = 0, .y = 0 };
    try cl.menu_filter.appendSlice(a, "mn");
    cl.filterSessionMenu();
    try std.testing.expectEqual(@as(usize, 3), cl.menu.?.items.len);
    try std.testing.expectEqualStrings("main", cl.menu.?.items[0].label);
    cl.menu_filter.clearRetainingCapacity();
    try cl.menu_filter.appendSlice(a, "m-x");
    cl.filterSessionMenu();
    try std.testing.expectEqual(@as(usize, 0), cl.menu.?.items.len);
}

test "session picker renders metadata and hides hashed project name" {
    const a = std.testing.allocator;
    const meta = Client.SessionMeta{
        .name = "myproj-a1b2c3d4",
        .windows = 2,
        .attached = 1,
        .current = false,
        .root = "/home/u/code/myproj",
    };
    const label = try Client.buildSessionLabel(a, meta, false, "/home/u");
    defer a.free(label);
    const shown = label[0 .. std.mem.indexOfScalar(u8, label, '\t') orelse label.len];
    try std.testing.expect(std.mem.indexOf(u8, shown, "~/code/myproj") != null);
    try std.testing.expect(std.mem.indexOf(u8, shown, "2w") != null);
    try std.testing.expect(std.mem.indexOf(u8, shown, "attached") != null);
    try std.testing.expect(std.mem.indexOf(u8, shown, "a1b2c3d4") == null);
    const real = label[(std.mem.lastIndexOfScalar(u8, label, '\t') orelse 0) + 1 ..];
    try std.testing.expectEqualStrings("myproj-a1b2c3d4", real);
}

test "session picker renders session without project metadata" {
    const a = std.testing.allocator;
    const meta = Client.SessionMeta{ .name = "scratch", .windows = 1, .attached = 0, .current = false, .root = "" };
    const label = try Client.buildSessionLabel(a, meta, false, "/home/u");
    defer a.free(label);
    const shown = label[0 .. std.mem.indexOfScalar(u8, label, '\t') orelse label.len];
    try std.testing.expect(std.mem.indexOf(u8, shown, "scratch") != null);
    try std.testing.expect(std.mem.indexOf(u8, shown, "1w") != null);
    try std.testing.expect(std.mem.indexOf(u8, shown, "attached") == null);
}

test "session picker distinguishes same-basename projects" {
    const a = std.testing.allocator;
    const m1 = Client.SessionMeta{ .name = "app-11111111", .windows = 1, .attached = 0, .root = "/home/u/work/a/app" };
    const m2 = Client.SessionMeta{ .name = "app-22222222", .windows = 1, .attached = 0, .root = "/home/u/work/b/app" };
    const l1 = try Client.buildSessionLabel(a, m1, false, "/home/u");
    defer a.free(l1);
    const l2 = try Client.buildSessionLabel(a, m2, false, "/home/u");
    defer a.free(l2);
    const s1 = l1[0 .. std.mem.indexOfScalar(u8, l1, '\t') orelse l1.len];
    const s2 = l2[0 .. std.mem.indexOfScalar(u8, l2, '\t') orelse l2.len];
    try std.testing.expect(std.mem.indexOf(u8, s1, "~/work/a/app") != null);
    try std.testing.expect(std.mem.indexOf(u8, s2, "~/work/b/app") != null);
    try std.testing.expect(!std.mem.eql(u8, s1, s2));
}

test "session picker keeps fuzzy filtering and sorts pins first" {
    const a = std.testing.allocator;
    var cl = Client{ .alloc = a };
    defer {
        for (cl.menu_owned_labels.items) |s| a.free(s);
        cl.menu_owned_labels.deinit(a);
        cl.menu_owned_items.deinit(a);
        cl.menu_filter.deinit(a);
    }
    try cl.menu_owned_labels.append(a, try a.dupe(u8, "  ~/work/app  1w\tapp-11111111"));
    try cl.menu_owned_labels.append(a, try a.dupe(u8, "* ~/work/zeta  1w\tzeta-22222222"));
    try cl.menu_owned_labels.append(a, try a.dupe(u8, "  ~/work/other  1w\tother-33333333"));
    cl.menu = .{ .items = &.{}, .selected = 0, .x = 0, .y = 0 };
    cl.menu_filter.clearRetainingCapacity();
    cl.filterSessionMenu();
    try std.testing.expectEqual(@as(usize, 3), cl.menu.?.items.len);
    try std.testing.expect(std.mem.startsWith(u8, cl.menu.?.items[0].label, "* "));

    try cl.menu_filter.appendSlice(a, "app");
    cl.filterSessionMenu();
    try std.testing.expectEqual(@as(usize, 1), cl.menu.?.items.len);
    try std.testing.expect(std.mem.indexOf(u8, cl.menu.?.items[0].label, "app-11111111") != null);

    cl.menu_filter.clearRetainingCapacity();
    try cl.menu_filter.appendSlice(a, "zeta");
    cl.filterSessionMenu();
    try std.testing.expectEqual(@as(usize, 1), cl.menu.?.items.len);
    try std.testing.expect(std.mem.startsWith(u8, cl.menu.?.items[0].label, "* "));
}

test "session picker pin toggle persists across reload" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pbuf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const plen = try tmp.dir.realPath(io, &pbuf);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("XDG_CONFIG_HOME", try std.fmt.allocPrint(a, "{s}", .{pbuf[0..plen]}));

    Client.togglePinnedSession(a, io, &env, "proj-a");
    var pins1 = config.readPinnedSessions(a, io, &env);
    defer {
        for (pins1.items) |s| a.free(s);
        pins1.deinit(a);
    }
    try std.testing.expectEqual(@as(usize, 1), pins1.items.len);
    try std.testing.expectEqualStrings("proj-a", pins1.items[0]);

    // persisted file exists and reloads
    var pins_reload = config.readPinnedSessions(a, io, &env);
    defer {
        for (pins_reload.items) |s| a.free(s);
        pins_reload.deinit(a);
    }
    try std.testing.expectEqual(@as(usize, 1), pins_reload.items.len);
    try std.testing.expectEqualStrings("proj-a", pins_reload.items[0]);

    Client.togglePinnedSession(a, io, &env, "proj-a");
    var pins2 = config.readPinnedSessions(a, io, &env);
    defer {
        for (pins2.items) |s| a.free(s);
        pins2.deinit(a);
    }
    try std.testing.expectEqual(@as(usize, 0), pins2.items.len);
}

test "menuStart keeps the selected item visible" {
    var items: [10]MenuItem = undefined;
    for (&items, 0..) |*it2, i| it2.* = .{ .label = if (i == 0) "a" else "b" };
    var m = Menu{ .items = &items, .selected = 0, .x = 0, .y = 0 };
    try std.testing.expectEqual(@as(usize, 0), menuStart(&m, 5));
    m.selected = 4;
    try std.testing.expectEqual(@as(usize, 0), menuStart(&m, 5));
    m.selected = 5;
    try std.testing.expectEqual(@as(usize, 1), menuStart(&m, 5));
    m.selected = 9;
    try std.testing.expectEqual(@as(usize, 5), menuStart(&m, 5));
    try std.testing.expectEqual(@as(usize, 0), menuStart(&m, 0));
}

test "menuLayout clamps anchor and size" {
    const m = Menu{ .items = &menu_items, .x = 0, .y = 0 };
    const r0 = menuLayout(m, 80, 24);
    try std.testing.expectEqual(@as(u16, 0), r0.x);
    try std.testing.expectEqual(@as(u16, 0), r0.y);
    // width = longest label + 2 borders, height = items + 2 borders
    try std.testing.expectEqual(@as(u16, 18), r0.w); // "Split horizontal" = 16
    try std.testing.expectEqual(@as(u16, 14), r0.h); // 12 items + 2

    // anchor bottom-right clamps fully inside cols x (rows+1)
    const m2 = Menu{ .items = &menu_items, .x = 200, .y = 200 };
    const r2 = menuLayout(m2, 80, 24);
    try std.testing.expectEqual(@as(u16, 62), r2.x); // 80-18
    try std.testing.expectEqual(@as(u16, 11), r2.y); // 25-14

    // terminal narrower than box clamps width/position
    const r3 = menuLayout(m2, 10, 5);
    try std.testing.expectEqual(@as(u16, 10), r3.w);
    try std.testing.expectEqual(@as(u16, 6), r3.h); // rows+1 = 6
    try std.testing.expectEqual(@as(u16, 0), r3.x);
    try std.testing.expectEqual(@as(u16, 0), r3.y);

    // zero items => zero rect
    const empty = Menu{ .items = &.{}, .x = 5, .y = 5 };
    const r4 = menuLayout(empty, 80, 24);
    try std.testing.expectEqual(@as(u16, 0), r4.w);
    try std.testing.expectEqual(@as(u16, 0), r4.h);
}

test "MenuInput maps keys and ESC forms" {
    var mi = MenuInput{};
    try std.testing.expectEqual(MenuCmd.down, mi.feed('j').?);
    try std.testing.expectEqual(MenuCmd.up, mi.feed('k').?);
    try std.testing.expectEqual(MenuCmd.activate, mi.feed('\r').?);
    try std.testing.expectEqual(MenuCmd.activate, mi.feed('\n').?);
    try std.testing.expectEqual(MenuCmd.cancel, mi.feed('q').?);
    try std.testing.expectEqual(MenuCmd.home, mi.feed('g').?);
    try std.testing.expectEqual(MenuCmd.end, mi.feed('G').?);
    var pg = MenuInput{};
    for ("\x1b[5") |ch| _ = pg.feed(ch);
    try std.testing.expectEqual(MenuCmd.page_up, pg.feed('~').?);
    // arrows
    try std.testing.expect(mi.feed(0x1b) == null);
    try std.testing.expect(mi.feed('[') == null);
    try std.testing.expectEqual(MenuCmd.up, mi.feed('A').?);
    try std.testing.expect(mi.feed(0x1b) == null);
    try std.testing.expect(mi.feed('[') == null);
    try std.testing.expectEqual(MenuCmd.down, mi.feed('B').?);
    // SS3 arrows
    try std.testing.expect(mi.feed(0x1b) == null);
    try std.testing.expect(mi.feed('O') == null);
    try std.testing.expectEqual(MenuCmd.up, mi.feed('A').?);
    // lone ESC resolves to cancel on flush
    var mi2 = MenuInput{};
    try std.testing.expect(mi2.feed(0x1b) == null);
    try std.testing.expectEqual(MenuCmd.cancel, mi2.flush().?);
    // ESC followed by unknown => cancel
    var mi3 = MenuInput{};
    _ = mi3.feed(0x1b);
    try std.testing.expectEqual(MenuCmd.cancel, mi3.feed('x').?);
    // unknown key
    try std.testing.expect(mi.feed('z') == null);
}

test "drawMenu renders bordered box with selection" {
    const a = std.testing.allocator;
    const items = [_]MenuItem{ .{ .label = "One" }, .{ .label = "Two" } };
    const m = Menu{ .items = &items, .selected = 1, .x = 0, .y = 0 };
    const rect = menuLayout(m, 20, 10);
    var out = std.ArrayList(u8).empty;
    defer out.deinit(a);
    try drawMenu(&out, a, &m, rect);
    // positioned at 1;1
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\x1b[1;1H") != null);
    // borders
    try std.testing.expect(std.mem.indexOf(u8, out.items, "┌") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "┘") != null);
    // selected row has reverse video and label
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\x1b[0;7mTwo") != null);
    // unselected row has label without reverse immediately before it
    try std.testing.expect(std.mem.indexOf(u8, out.items, "│One") != null);
}

test "resolveMenuItem maps detach and actions" {
    const detach = resolveMenuItem(&Menu{ .items = &menu_items, .selected = 0, .x = 0, .y = 0 }, 11).?;
    switch (detach) {
        .detach => {},
        .action => return error.TestUnexpectedResult,
    }
    const act = resolveMenuItem(&Menu{ .items = &menu_items, .selected = 0, .x = 0, .y = 0 }, 0).?;
    switch (act) {
        .action => |a| try std.testing.expectEqual(protocol.Action.split_vertical, a),
        .detach => return error.TestUnexpectedResult,
    }
    try std.testing.expect(resolveMenuItem(&Menu{ .items = &menu_items, .selected = 0, .x = 0, .y = 0 }, 99) == null);
}

const max_prompt_history: usize = 50; // search/command recall entries kept

const help_lines = [_][]const u8{
    " climux keys (prefix + key)  ",
    " c new  n/p/Tab next/prev win",
    " 0-9 win  ,/$ rename win/ses ",
    " \\ - split v/h      . move   ",
    " h/j/k/l arrows focus        ",
    " H/J/K/L resize (repeatable) ",
    " z zoom  o rotate  space lay ",
    " [ copy  ] paste  / search   ",
    " : cmd  q panes  s/w ses/win u hints",
    " ! break  {/} swap  ; last-p ",
    " d detach  R respawn  x/&kill",
    " Ctrl-L redraw  mouse: click ",
    "      (any key to close)     ",
};

const prompt_commands = [_][]const u8{
    "break-pane", "clear-history", "copy-mode", "detach", "display-panes",
    "join-pane", "kill-pane", "kill-session", "kill-window", "last-pane",
    "last-window", "layout", "layout-next", "layout-prev", "move-window", "new-window",
    "next-window", "paste-buffer", "previous-window", "refresh",
    "rename-session", "rename-window", "resize-pane", "respawn-pane",
    "respawn-window", "rotate-window", "select-layout", "select-pane",
    "select-window", "source-file", "split-pane", "split-window",
    "swap-pane", "swap-window", "synchronize-panes", "zoom-pane",
};

fn commonPrefix(a: []const u8, b: []const u8) []const u8 {
    var n: usize = 0;
    while (n < a.len and n < b.len and a[n] == b[n]) n += 1;
    return a[0..n];
}

/// Complete `word` against the prompt command names into `out`.
/// True when at least one command matches; a unique match gets a trailing space.
fn completeCommand(out: *std.ArrayList(u8), alloc: std.mem.Allocator, word: []const u8) bool {
    var common: []const u8 = "";
    var matches: usize = 0;
    for (prompt_commands) |cmd| {
        if (!std.mem.startsWith(u8, cmd, word)) continue;
        matches += 1;
        common = if (matches == 1) cmd else commonPrefix(common, cmd);
    }
    if (matches == 0) return false;
    out.appendSlice(alloc, common) catch return false;
    if (matches == 1) out.append(alloc, ' ') catch {};
    return true;
}

const Client = struct {
    alloc: std.mem.Allocator,
    panes: std.ArrayList(PaneState) = .empty,
    draw_buf: std.ArrayList(u8) = .empty,
    name: []u8 = &.{},
    cwd: []u8 = &.{},
    cols: u16 = 0,
    rows: u16 = 0, // effective (excl. status row)
    win: u16 = 0,
    win_count: u16 = 0,
    clients: u16 = 0, // attached clients, from the snapshot
    win_names: std.ArrayList([]u8) = .empty,
    win_flags: std.ArrayList(u8) = .empty,
    prefix: bool = false,
    prefix_repeat: bool = false,
    prefix_byte: u8 = 0x01,
    prefix_seq: u8 = 0, // 0 none,1 esc,2 csi,3 ss3
    prefix_param: u8 = 0,
    binds: [256]?config.BindAction = [_]?config.BindAction{null} ** 256,
    root_binds: [256]?config.BindAction = [_]?config.BindAction{null} ** 256,
    copy_binds: [256]?config.BindAction = [_]?config.BindAction{null} ** 256,
    base_index: u16 = 1,
    copy_mode: bool = false,
    copy_input: CopyInput = .{},
    motion_on: bool = false, // outer terminal any-motion (1003) reporting state
    outer_images: ?bool = null, // outer terminal speaks kitty graphics (lazy)
    outer_sixel: ?bool = null, // outer terminal speaks sixel (lazy)
    mouse: bool = true,
    accessible: bool = false,
    theme: []const u8 = "dark",
    pane_border_status: u8 = 1,
    status_top: bool = false,
    status_left: []const u8 = "",
    status_right: []const u8 = "",
    status_interval: u16 = 15,
    status_cmds: std.ArrayList(StatusCmd) = .empty, // `#(...)` output, refreshed per status-interval
    readonly: bool = false,
    got_snapshot: bool = false,
    visual_bell: bool = false, // flash the status row instead of BEL
    flash: bool = false, // status row drawn inverted for the visual bell
    last_snap_hash: u64 = 0, // skip redrawing an identical snapshot
    early_err: ?[]u8 = null,
    menu: ?Menu = null,
    menu_input: MenuInput = .{},
    menu_kind: enum { none, actions, sessions, windows, window_tab, buffers } = .none,
    menu_window: u16 = 0,
    menu_owned_items: std.ArrayList(MenuItem) = .empty,
    menu_owned_labels: std.ArrayList([]u8) = .empty,
    menu_filter: std.ArrayList(u8) = .empty, // session picker type-to-filter query
    last_tab_click: ?u16 = null, // double-click detection for window tabs
    drag_tab_from: ?u16 = null, // window tab being dragged to reorder
    tab_scroll: i16 = 0, // manual shift of the tab strip (negative = earlier tabs)
    search_mode: bool = false,
    search_esc: u8 = 0, // 1=ESC, 2=ESC[ while recalling search history
    search_history: std.ArrayList([]u8) = .empty,
    search_hist_idx: usize = 0,
    search_query: std.ArrayList(u8) = .empty,
    search_cursor: usize = 0, // edit position inside search_query
    search_active: bool = false,
    search_matches: u16 = 0,
    search_reverse: bool = false,
    search_case: bool = false, // case-sensitive search (copy mode 'A')
    pane_pick_mode: bool = false,
    pane_pick_val: u32 = 0,
    pane_pick_len: u8 = 0,
    pane_pick_buf: [32]u8 = undefined, // title filter
    pane_pick_qlen: u8 = 0,
    hint_mode: bool = false,
    hint_filter: [4]u8 = undefined,
    hint_filter_len: u8 = 0,
    hint_matches: std.ArrayList(HintMatch) = .empty,
    help_mode: bool = false,
    help_off: usize = 0, // first help line shown
    confirm_mode: bool = false,
    confirm_action: protocol.Action = .kill_pane,
    confirm_msg: []const u8 = "",
    rename_mode: bool = false,
    rename_win: u16 = 0,
    rename_query: std.ArrayList(u8) = .empty,
    rename_cursor: usize = 0, // edit position inside rename_query
    rename_esc: u8 = 0, // 1=ESC, 2=ESC[ while editing the rename prompt
    command_mode: bool = false,
    command_esc: u8 = 0, // 1=ESC, 2=ESC[ while recalling command history
    command_history: std.ArrayList([]u8) = .empty,
    command_hist_idx: usize = 0,
    command_query: std.ArrayList(u8) = .empty,
    command_cursor: usize = 0, // edit position inside command_query
    last_command: std.ArrayList(u8) = .empty,
    hist_search: bool = false,
    hist_query: std.ArrayList(u8) = .empty,
    hist_saved: std.ArrayList(u8) = .empty,
    hist_idx: usize = 0,

    paste_capturing: bool = false,
    paste_state: u8 = 0,
    kitty_seq: u8 = 0, // outer-terminal escape sequence in flight: 0 none,1 esc,2 csi,3 ss3,4 osc,5 dcs,6 osc-esc,7 dcs-esc
    paste_tail: [6]u8 = [_]u8{0} ** 6, // rolling tail for the end marker while capped
    paste_buf: std.ArrayList(u8) = .empty,
    mouse_carry: std.ArrayList(u8) = .empty,
    kitty_carry: std.ArrayList(u8) = .empty, // partial CSI-u sequence carried across reads

    fn menuRect(self: *const Client) ?Rect {
        const m = self.menu orelse return null;
        return menuLayout(m, self.cols, self.rows);
    }

    fn clearMenu(self: *Client) void {
        for (self.menu_owned_labels.items) |s| self.alloc.free(s);
        self.menu_owned_labels.clearRetainingCapacity();
        self.menu_owned_items.clearRetainingCapacity();
        self.menu_filter.clearRetainingCapacity();
        self.menu = null;
        self.menu_input = .{};
        self.menu_kind = .none;
    }

    fn clearHints(self: *Client) void {
        for (self.hint_matches.items) |m| self.alloc.free(m.text);
        self.hint_matches.clearRetainingCapacity();
        self.hint_mode = false;
        self.hint_filter_len = 0;
    }

    fn hintLabel(n: usize, buf: *[2]u8) []const u8 {
        const letters = "abcdefghijklmnopqrstuvwxyz";
        if (n < letters.len) { buf[0] = letters[n]; return buf[0..1]; }
        const a = (n - letters.len) / letters.len;
        const b = (n - letters.len) % letters.len;
        if (a >= letters.len) return buf[0..0];
        buf[0] = letters[a]; buf[1] = letters[b]; return buf[0..2];
    }

    fn addHint(self: *Client, text: []const u8, x: u16, y: u16) void {
        if (self.hint_matches.items.len >= 52) return;
        for (self.hint_matches.items) |m| if (std.mem.eql(u8, m.text, text)) return;
        const dup = self.alloc.dupe(u8, text) catch return;
        self.hint_matches.append(self.alloc, .{ .text = dup, .x = x, .y = y }) catch { self.alloc.free(dup); };
    }

    fn scanHints(self: *Client) void {
        self.clearHints();
        const p = self.activePane() orelse return;
        const rows: usize = @min(@as(usize, p.h), @as(usize, self.rows -| @as(u16, if (self.status_top) 1 else 0)));
        var y: usize = 0;
        while (y < rows) : (y += 1) {
            var line_buf: [1024]u8 = undefined;
            var n: usize = 0;
            var x: usize = 0;
            while (x < p.w and n < line_buf.len) : (x += 1) {
                const cell = if (p.copy_offset > 0) p.grid.viewCell(x, y, p.copy_offset) else p.grid.cellAt(x, y);
                line_buf[n] = if (cell.cp > 0 and cell.cp < 0x7f) @intCast(cell.cp) else ' ';
                n += 1;
            }
            const line = line_buf[0..n];
            var i: usize = 0;
            while (i < line.len) : (i += 1) {
                // URL
                if (i + 8 <= line.len and (std.mem.startsWith(u8, line[i..], "https://") or std.mem.startsWith(u8, line[i..], "http://"))) {
                    var j = i;
                    while (j < line.len and line[j] > ' ' and line[j] != '"' and line[j] != '\'' and line[j] != ')' and line[j] != ']' and line[j] != '>') : (j += 1) {}
                    if (j > i + 8) self.addHint(line[i..j], @intCast(@min(i, std.math.maxInt(u16))), @intCast(@min(y, std.math.maxInt(u16))));
                    i = j;
                    continue;
                }
                // IPv4
                if (std.ascii.isDigit(line[i])) {
                    var j = i; var dots: u8 = 0; var ok = true;
                    while (j < line.len and (std.ascii.isDigit(line[j]) or line[j] == '.')) : (j += 1) { if (line[j] == '.') dots += 1; }
                    if (dots == 3 and j - i >= 7) {
                        // crude validate
                        for (line[i..j]) |ch| { if (!std.ascii.isDigit(ch) and ch != '.') { ok = false; break; } }
                        if (ok) self.addHint(line[i..j], @intCast(@min(i, std.math.maxInt(u16))), @intCast(@min(y, std.math.maxInt(u16))));
                    }
                    if (j > i) { i = j; continue; }
                }
                // path-like token with / or .ext(:line)
                if (line[i] == '/' or line[i] == '.' or std.ascii.isAlphanumeric(line[i])) {
                    var j = i;
                    while (j < line.len and line[j] > ' ' and line[j] != '"' and line[j] != '\'' and line[j] != '(' and line[j] != ')' and line[j] != '[' and line[j] != ']') : (j += 1) {}
                    const tok = line[i..j];
                    const has_slash = std.mem.indexOfScalar(u8, tok, '/') != null;
                    const has_colon = std.mem.indexOfScalar(u8, tok, ':');
                    const looks_path = has_slash and tok.len >= 3;
                    const looks_hash = tok.len >= 7 and tok.len <= 40 and blk: {
                        for (tok) |ch| if (!std.ascii.isHex(ch)) break :blk false;
                        break :blk std.mem.indexOfAny(u8, tok, "abcdef") != null;
                    };
                    if (looks_path or looks_hash) {
                        _ = has_colon;
                        self.addHint(tok, @intCast(@min(i, std.math.maxInt(u16))), @intCast(@min(y, std.math.maxInt(u16))));
                    }
                    if (j > i) { i = j - 1; }
                }
            }
        }
        if (self.hint_matches.items.len > 0) self.hint_mode = true;
    }

    /// Case-insensitive subsequence match; prefers contiguous and word-start hits.
    fn fuzzyScore(query: []const u8, cand: []const u8) ?i32 {
        if (query.len == 0) return 0;
        var qi: usize = 0;
        var score: i32 = 0;
        var last: usize = 0;
        var matched = false;
        for (cand, 0..) |ch, i| {
            if (qi >= query.len) break;
            if (std.ascii.toLower(ch) != std.ascii.toLower(query[qi])) continue;
            score += 1;
            if (matched and i == last + 1) score += 8;
            if (i == 0 or cand[i - 1] == '-' or cand[i - 1] == '_' or cand[i - 1] == '/' or cand[i - 1] == ' ' or cand[i - 1] == ':') score += 6;
            last = i;
            qi += 1;
            matched = true;
        }
        if (qi < query.len) return null;
        score -= @intCast(cand.len);
        return score;
    }

    const SessionMeta = struct {
        name: []const u8,
        windows: usize = 0,
        attached: usize = 0,
        current: bool = false,
        root: []const u8 = "",
    };

    fn parseSessionMeta(line: []const u8) ?SessionMeta {
        // name \t windows \t attached \t current \t root
        const t1 = std.mem.indexOfScalar(u8, line, '\t') orelse return null;
        const rest1 = line[t1 + 1 ..];
        const t2 = std.mem.indexOfScalar(u8, rest1, '\t') orelse return null;
        const rest2 = rest1[t2 + 1 ..];
        const t3 = std.mem.indexOfScalar(u8, rest2, '\t') orelse return null;
        const rest3 = rest2[t3 + 1 ..];
        const t4 = std.mem.indexOfScalar(u8, rest3, '\t') orelse return null;
        const name = line[0..t1];
        if (name.len == 0) return null;
        return .{
            .name = name,
            .windows = std.fmt.parseInt(usize, rest1[0..t2], 10) catch 0,
            .attached = std.fmt.parseInt(usize, rest2[0..t3], 10) catch 0,
            .current = rest3[0..t4].len > 0 and rest3[0] == '1',
            .root = rest3[t4 + 1 ..],
        };
    }

    fn shortenHomePath(alloc: std.mem.Allocator, path: []const u8, home: []const u8) ![]u8 {
        if (home.len > 0 and std.mem.startsWith(u8, path, home)) {
            if (path.len == home.len) return try alloc.dupe(u8, "~");
            if (path[home.len] == '/') return try std.fmt.allocPrint(alloc, "~{s}", .{path[home.len..]});
        }
        return try alloc.dupe(u8, path);
    }

    fn isPinnedName(pins: []const []const u8, name: []const u8) bool {
        for (pins) |p| if (std.mem.eql(u8, p, name)) return true;
        return false;
    }

    fn togglePinnedSession(alloc: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, name: []const u8) void {
        var pins = config.readPinnedSessions(alloc, io, env);
        defer {
            for (pins.items) |s| alloc.free(s);
            pins.deinit(alloc);
        }
        var found = false;
        var i: usize = 0;
        while (i < pins.items.len) {
            if (std.mem.eql(u8, pins.items[i], name)) {
                alloc.free(pins.items[i]);
                _ = pins.orderedRemove(i);
                found = true;
            } else {
                i += 1;
            }
        }
        if (!found) {
            if (alloc.dupe(u8, name)) |dup| {
                pins.append(alloc, dup) catch alloc.free(dup);
            } else |_| {}
        }
        config.writePinnedSessions(alloc, io, env, pins.items);
    }

    fn buildSessionLabel(alloc: std.mem.Allocator, meta: SessionMeta, pinned: bool, home: []const u8) ![]u8 {
        const display_path = if (meta.root.len > 0) meta.root else meta.name;
        const shortened = try shortenHomePath(alloc, display_path, home);
        defer alloc.free(shortened);
        var out = std.ArrayList(u8).empty;
        errdefer out.deinit(alloc);
        try out.appendSlice(alloc, if (pinned) "* " else "  ");
        try out.appendSlice(alloc, shortened);
        var tmp: [48]u8 = undefined;
        const ws = std.fmt.bufPrint(&tmp, "  {d}w", .{meta.windows}) catch "  0w";
        try out.appendSlice(alloc, ws);
        if (meta.attached > 0) try out.appendSlice(alloc, "  attached");
        // hidden real session name
        try out.append(alloc, '\t');
        try out.appendSlice(alloc, meta.name);
        return try out.toOwnedSlice(alloc);
    }

    /// Rebuild the visible items from the labels using the filter query.
    fn filterSessionMenu(self: *Client) void {
        self.menu_owned_items.clearRetainingCapacity();
        const q = self.menu_filter.items;
        const Scored = struct { score: i32, idx: usize, pinned: bool, label: []const u8 };
        var scored = std.ArrayList(Scored).empty;
        defer scored.deinit(self.alloc);
        for (self.menu_owned_labels.items, 0..) |name, idx| {
            const shown = if (std.mem.indexOfScalar(u8, name, '\t')) |ix| name[0..ix] else name;
            const sc = fuzzyScore(q, shown) orelse continue;
            const pinned = std.mem.startsWith(u8, shown, "* ");
            scored.append(self.alloc, .{ .score = sc, .idx = idx, .pinned = pinned, .label = name }) catch {};
        }
        // Stable insertion sort: pinned first, then higher score, then original order.
        var i: usize = 1;
        while (i < scored.items.len) : (i += 1) {
            const cur = scored.items[i];
            var j = i;
            while (j > 0) : (j -= 1) {
                const prev = scored.items[j - 1];
                const better = (cur.pinned and !prev.pinned) or
                    (cur.pinned == prev.pinned and (cur.score > prev.score or (cur.score == prev.score and cur.idx < prev.idx)));
                if (!better) break;
                scored.items[j] = prev;
            }
            scored.items[j] = cur;
        }
        for (scored.items) |sc| {
            self.menu_owned_items.append(self.alloc, .{ .label = sc.label }) catch {};
        }
        if (self.menu) |*m| {
            m.items = self.menu_owned_items.items;
            m.selected = 0;
        }
    }

    fn openWindowTabMenu(self: *Client, win_idx: u16, anchor_x: u16, anchor_y: u16) !void {
        self.clearMenu();
        const labels = [_][]const u8{ "Rename", "New window", "Close" };
        for (labels) |name| {
            const dup = try self.alloc.dupe(u8, name);
            errdefer self.alloc.free(dup);
            try self.menu_owned_labels.append(self.alloc, dup);
        }
        for (self.menu_owned_labels.items) |name| {
            try self.menu_owned_items.append(self.alloc, .{ .label = name });
        }
        self.menu = .{ .items = self.menu_owned_items.items, .selected = 0, .x = anchor_x, .y = anchor_y };
        self.menu_input = .{};
        self.menu_kind = .window_tab;
        self.menu_window = win_idx;
    }

    fn rebuildSessionMenu(self: *Client, io: std.Io, env: *const std.process.Environ.Map, sock_path: []const u8) !void {
        const raw = queryCommand(self.alloc, sock_path, .list_sessions, "meta") catch return;
        defer self.alloc.free(raw);

        var pins = config.readPinnedSessions(self.alloc, io, env);
        defer {
            for (pins.items) |s| self.alloc.free(s);
            pins.deinit(self.alloc);
        }
        const home = env.get("HOME") orelse "";

        var new_labels = std.ArrayList([]u8).empty;
        errdefer {
            for (new_labels.items) |s| self.alloc.free(s);
            new_labels.deinit(self.alloc);
        }
        var it = std.mem.splitScalar(u8, raw, '\n');
        while (it.next()) |line| {
            if (line.len == 0) continue;
            const meta = parseSessionMeta(line) orelse continue;
            const pinned = isPinnedName(pins.items, meta.name);
            const label = buildSessionLabel(self.alloc, meta, pinned, home) catch continue;
            try new_labels.append(self.alloc, label);
        }

        for (self.menu_owned_labels.items) |s| self.alloc.free(s);
        self.menu_owned_labels.deinit(self.alloc);
        self.menu_owned_labels = new_labels;
        self.menu_owned_items.clearRetainingCapacity();
    }

    fn refreshSessionMenu(self: *Client, io: std.Io, env: *const std.process.Environ.Map, sock_path: []const u8) !void {
        var sel_buf: [128]u8 = undefined;
        var sel_len: usize = 0;
        if (self.menu) |m| {
            if (m.selected < m.items.len) {
                const label = m.items[m.selected].label;
                const real = if (std.mem.lastIndexOfScalar(u8, label, '\t')) |ix| label[ix + 1 ..] else label;
                sel_len = @min(real.len, sel_buf.len);
                @memcpy(sel_buf[0..sel_len], real[0..sel_len]);
            }
        }
        const sel = sel_buf[0..sel_len];

        try self.rebuildSessionMenu(io, env, sock_path);
        self.filterSessionMenu();
        if (self.menu) |*m| {
            m.hint = "ctrl-p pin";
            if (sel.len > 0) {
                for (m.items, 0..) |mi, i| {
                    const real = if (std.mem.lastIndexOfScalar(u8, mi.label, '\t')) |ix| mi.label[ix + 1 ..] else mi.label;
                    if (std.mem.eql(u8, real, sel)) {
                        m.selected = i;
                        break;
                    }
                }
            }
            if (m.selected >= m.items.len and m.items.len > 0) m.selected = m.items.len - 1;
        }
    }

    fn openSessionMenu(self: *Client, io: std.Io, env: *const std.process.Environ.Map, sock_path: []const u8, anchor_x: u16, anchor_y: u16) !void {
        self.clearMenu();
        try self.rebuildSessionMenu(io, env, sock_path);
        if (self.menu_owned_labels.items.len == 0) return;
        self.menu = .{ .items = &.{}, .selected = 0, .x = anchor_x, .y = anchor_y, .hint = "ctrl-p pin" };
        self.menu_filter.clearRetainingCapacity();
        self.filterSessionMenu();
        // select current session if present
        for (self.menu.?.items, 0..) |mi, i| {
            const real = if (std.mem.lastIndexOfScalar(u8, mi.label, '\t')) |ix| mi.label[ix + 1 ..] else mi.label;
            if (std.mem.eql(u8, real, self.name)) {
                self.menu.?.selected = i;
                break;
            }
        }
        self.menu_input = .{};
        self.menu_kind = .sessions;
    }

    /// Window chooser: one filtered row per window, Enter selects.
    fn openWindowMenu(self: *Client, anchor_x: u16, anchor_y: u16) !void {
        self.clearMenu();
        if (self.win_count == 0) return;
        var tbuf: [96]u8 = undefined;
        for (0..@as(usize, self.win_count)) |wi| {
            const t = self.tabText(@intCast(wi), &tbuf);
            const dup = try self.alloc.dupe(u8, t);
            errdefer self.alloc.free(dup);
            try self.menu_owned_labels.append(self.alloc, dup);
        }
        self.menu = .{ .items = &.{}, .selected = 0, .x = anchor_x, .y = anchor_y };
        self.menu_filter.clearRetainingCapacity();
        self.filterSessionMenu();
        if (self.win < self.menu.?.items.len) self.menu.?.selected = self.win;
        self.menu_input = .{};
        self.menu_kind = .windows;
    }

    fn attentionCount(flags: []const u8) usize {
    var n: usize = 0;
    for (flags) |wf| {
        if (wf & (protocol.WindowFlags.bell | protocol.WindowFlags.activity) != 0) n += 1;
    }
    return n;
}

fn attentionLabel(attn: usize, buf: []u8) []const u8 {
    if (attn == 0) return "";
    return std.fmt.bufPrint(buf, "[!{d}] ", .{attn}) catch "[!] ";
}

/// #h: hostname up to the first dot (tmux short form).
fn hostShort(h: []const u8) []const u8 {
    return h[0 .. std.mem.indexOfScalar(u8, h, '.') orelse h.len];
}

fn openBufferMenuImpl(self: *Client, sock_path: []const u8, anchor_x: u16, anchor_y: u16) !void {
    self.clearMenu();
    const raw: []const u8 = queryCommand(self.alloc, sock_path, .list_buffers, self.name) catch return;
    defer self.alloc.free(raw);
    var it = std.mem.splitScalar(u8, raw, '\n');
    while (it.next()) |line| {
        if (line.len == 0 or std.mem.startsWith(u8, line, "no buffers")) continue;
        const dup = try self.alloc.dupe(u8, line);
        errdefer self.alloc.free(dup);
        try self.menu_owned_labels.append(self.alloc, dup);
    }
    if (self.menu_owned_labels.items.len == 0) return;
    for (self.menu_owned_labels.items) |l| {
        try self.menu_owned_items.append(self.alloc, .{ .label = l });
    }
    self.menu = .{ .items = self.menu_owned_items.items, .selected = 0, .x = anchor_x, .y = anchor_y };
    self.menu_input = .{};
    self.menu_kind = .buffers;
}

fn utf8Cols(s: []const u8) usize {
        var w: usize = 0;
        var it: std.unicode.Utf8Iterator = .{ .bytes = s, .i = 0 };
        while (it.nextCodepoint()) |cp| {
            w += if (cp >= 0x1100 and (cp <= 0x115F or // Hangul Jamo
                (cp >= 0x2E80 and cp <= 0xA4CF and cp != 0x303F) or // CJK/Radicals/Yi
                (cp >= 0xAC00 and cp <= 0xD7A3) or // Hangul Syllables
                (cp >= 0xF900 and cp <= 0xFAFF) or // CJK Compat Ideographs
                (cp >= 0xFE10 and cp <= 0xFE19) or // Vertical forms
                (cp >= 0xFE30 and cp <= 0xFE6F) or // CJK Compat Forms
                (cp >= 0xFF00 and cp <= 0xFF60) or // Fullwidth Forms
                (cp >= 0xFFE0 and cp <= 0xFFE6) or
                (cp >= 0x20000 and cp <= 0x2FFFD) or
                (cp >= 0x30000 and cp <= 0x3FFFD))) 2 else 1;
        }
        return w;
    }

    fn statusCmdOut(self: *const Client, cmd: []const u8) ?[]const u8 {
        for (self.status_cmds.items) |e| if (std.mem.eql(u8, e.cmd, cmd)) return e.out;
        return null;
    }

    /// Run (or re-run) every `#(...)` command in the status templates. Drawing
    /// only reads the cache, so a slow command can never block the UI mid-frame.
    fn refreshStatusCmds(self: *Client, io: std.Io) void {
        _ = io;
        for ([_][]const u8{ self.status_left, self.status_right }) |tpl| {
            var i: usize = 0;
            while (i + 1 < tpl.len) : (i += 1) {
                if (tpl[i] != '#' or tpl[i + 1] != '(') continue;
                const j = std.mem.indexOfScalarPos(u8, tpl, i + 2, ')') orelse break;
                const cmd = tpl[i + 2 .. j];
                if (cmd.len > 0 and self.statusCmdOut(cmd) == null) {
                    const cmd_dup = self.alloc.dupe(u8, cmd) catch return;
                    const o = self.alloc.dupe(u8, "") catch { self.alloc.free(cmd_dup); return; };
                    self.status_cmds.append(self.alloc, .{ .cmd = cmd_dup, .out = o }) catch { self.alloc.free(cmd_dup); self.alloc.free(o); return; };
                }
                i = j;
            }
        }
        for (self.status_cmds.items) |*e| {
            const raw = pty.runShellCaptured(self.alloc, e.cmd, 2000, 4096) catch continue;
            defer self.alloc.free(raw);
            const copy = self.alloc.dupe(u8, statusFirstLine(raw)) catch continue;
            self.alloc.free(e.out);
            e.out = copy;
        }
    }

    fn statusLeftWidth(self: *const Client) usize {
        if (self.status_left.len == 0) return utf8Cols(self.name) + 3; // "[name] "
        var w: usize = 0;
        var i: usize = 0;
        while (i < self.status_left.len) {
            if (i + 1 < self.status_left.len and self.status_left[i] == '#') {
                const tok = self.status_left[i + 1];
                if (tok == '(') {
                    if (std.mem.indexOfScalarPos(u8, self.status_left, i + 2, ')')) |j| {
                        if (self.statusCmdOut(self.status_left[i + 2 .. j])) |o| w += utf8Cols(o);
                        i = j + 1;
                        continue;
                    }
                }
                if (tok == 'S') { w += utf8Cols(self.name); i += 2; continue; }
                if (tok == 'C') { var cb0: [8]u8 = undefined; const cs0: []const u8 = std.fmt.bufPrint(&cb0, "{d}", .{self.clients}) catch "0"; w += cs0.len; i += 2; continue; }
                if (tok == 'W') { const wname: []const u8 = if (self.win < self.win_names.items.len) self.win_names.items[self.win] else ""; w += utf8Cols(wname); i += 2; continue; }
                if (tok == 'I') { var ibuf: [8]u8 = undefined; const txt: []const u8 = std.fmt.bufPrint(&ibuf, "{d}", .{self.win + self.base_index}) catch "0"; w += txt.len; i += 2; continue; }
                if (tok == 'P') { var pbuf: [8]u8 = undefined; const pid: u32 = if (self.activePane()) |ap| ap.id else 0; const txt: []const u8 = std.fmt.bufPrint(&pbuf, "{d}", .{pid}) catch "0"; w += txt.len; i += 2; continue; }
                if (tok == 'H' or tok == 'h') { var hbuf: [64]u8 = undefined; const hn = hostName(&hbuf); w += utf8Cols(if (tok == 'h') hostShort(hn) else hn); i += 2; continue; }
                if (tok == 'F') { w += utf8Cols(self.cwd); i += 2; continue; }
                if (tok == 'D') { const d = if (std.mem.lastIndexOfScalar(u8, self.cwd, '/')) |ix| self.cwd[ix + 1 ..] else self.cwd; w += utf8Cols(d); i += 2; continue; }
                if (tok == 'T') { const tt = if (self.activePane()) |ap| ap.title else ""; w += utf8Cols(tt); i += 2; continue; }
                if (tok == '#') { w += 1; i += 2; continue; }
            }
            const b = self.status_left[i];
            const len: usize = if (b < 0x80) 1 else if (b < 0xE0) 2 else if (b < 0xF0) 3 else 4;
            i += @min(len, self.status_left.len - i);
            w += 1;
        }
        return w;
    }

    fn hitWindowTab(self: *const Client, x: u16, y: u16) ?u16 {
        const srow: u16 = if (self.status_top) 0 else self.rows;
        if (y != srow) return null;
        const base_x: u16 = @intCast(@min(self.statusLeftWidth(), @as(usize, std.math.maxInt(u16))));
        var tab_x: u16 = base_x;
        const start = self.tabStart(base_x);
        var wi: u16 = 0;
        while (wi < self.win_count) : (wi += 1) {
            var tbuf: [96]u8 = undefined;
            const wname: []const u8 = if (wi < self.win_names.items.len and self.win_names.items[wi].len > 0) self.win_names.items[wi] else "";
            const flag: u8 = if (wi < self.win_flags.items.len) self.win_flags.items[wi] else 0;
            const mark: []const u8 = if (flag & protocol.WindowFlags.bell != 0) "!" else if (flag & protocol.WindowFlags.activity != 0) "#" else "";
            const zmark: []const u8 = if (flag & protocol.WindowFlags.zoomed != 0) "Z" else "";
            const smark: []const u8 = if (flag & protocol.WindowFlags.sync != 0) "S" else "";
            const rmark: []const u8 = if (flag & protocol.WindowFlags.remain_failed != 0) "X" else if (flag & protocol.WindowFlags.remain != 0) "R" else "";
            const wnum = wi + self.base_index;
            const t = if (wname.len > 0)
                (std.fmt.bufPrint(&tbuf, " {d}:{s}{s}{s}{s}{s} ", .{ wnum, wname, mark, zmark, smark, rmark }) catch " ? ")
            else
                (std.fmt.bufPrint(&tbuf, " {d}{s}{s}{s}{s} ", .{ wnum, mark, zmark, smark, rmark }) catch " ? ");
            const w: u16 = @intCast(@min(t.len, @as(usize, std.math.maxInt(u16))));
            if (wi < start) continue;
            if (x >= tab_x and x < tab_x +| w) return wi;
            tab_x +|= w;
        }
        return null;
    }

    fn menuItemAt(self: *const Client, x: u16, y: u16) ?usize {
        const rect = self.menuRect() orelse return null;
        if (rect.w < 2 or rect.h < 2) return null;
        if (x < rect.x + 1 or x +| 1 >= rect.x + rect.w) return null;
        if (y < rect.y + 1) return null;
        const row: usize = y - (rect.y + 1);
        const max_rows: usize = @min(@as(usize, rect.h) - 2, self.menu.?.items.len);
        if (row >= max_rows) return null;
        return menuStart(&self.menu.?, max_rows) + row;
    }

    fn activePane(self: *const Client) ?PaneState {
        for (self.panes.items) |p| if (p.active) return p;
        return if (self.panes.items.len > 0) self.panes.items[0] else null;
    }

    fn paneAt(self: *Client, x: u16, y: u16) ?PaneState {
        for (self.panes.items) |p| {
            if (x >= p.x and x < p.x + p.w and y >= p.y and y < p.y + p.h) return p;
        }
        return null;
    }
    /// Place the cursor at (cx, cy) inside pane `p`, clamped to its box.
    fn placeCursorAt(out: *std.ArrayList(u8), alloc: std.mem.Allocator, p: PaneState, cx_in: usize, cy_in: usize, yoff: u16) !void {
        var tmp: [32]u8 = undefined;
        const cx: u16 = @intCast(@min(cx_in, @as(usize, @max(p.w, 1)) - 1));
        const cy: u16 = @intCast(@min(cy_in, @as(usize, @max(p.h, 1)) - 1));
        const s = std.fmt.bufPrint(&tmp, "\x1b[{d};{d}H", .{ p.y + cy + 1 + yoff, p.x + cx + 1 }) catch return;
        try out.appendSlice(alloc, s);
    }
    /// Append cursor placement + show for `p`: copy cursor when a copy view is
    /// present, hidden while a copy viewport has no view, live cursor otherwise.
    fn cursorSeq(out: *std.ArrayList(u8), alloc: std.mem.Allocator, p: PaneState, yoff: u16) !void {
        if (p.copy_view) |sv| {
            try placeCursorAt(out, alloc, p, sv.cursor_col, sv.cursor_row, yoff);
            try out.appendSlice(alloc, "\x1b[2 q\x1b[?25h"); // steady block in copy mode
        } else if (p.copy_offset == 0) {
            try placeCursorAt(out, alloc, p, p.grid.cx, p.grid.cy, yoff);
            var cbuf: [24]u8 = undefined;
            const cs = std.fmt.bufPrint(&cbuf, "\x1b[{d} q\x1b[?25h", .{cursorShape(p.cursor_style, p.cursor_blink)}) catch "\x1b[0 q\x1b[?25h";
            try out.appendSlice(alloc, cs);
        }
    }
    fn covered(self: *Client, x: u16, y: u16) bool {
        for (self.panes.items) |p| {
            if (x >= p.x and x < p.x +% p.w and y >= p.y and y < p.y +% p.h) return true;
        }
        return false;
    }
    fn adjacentToActive(self: *Client, x: u16, y: u16) bool {
        const a = self.activePane() orelse return false;
        const near_x = (x + 1 == a.x) or (x == a.x +% a.w);
        const near_y = (y + 1 == a.y) or (y == a.y +% a.h);
        const in_y = y >= a.y and y < a.y +% a.h;
        const in_x = x >= a.x and x < a.x +% a.w;
        return (near_x and in_y) or (near_y and in_x);
    }
/// Map long-form status tokens (`#{session_name}`) to the short ones the row expands.
/// Unknown keys are dropped. Returns a slice of `out`.
fn normalizeStatusTokens(out: []u8, src: []const u8) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < src.len and n < out.len) {
        if (src[i] == '#' and i + 1 < src.len and src[i + 1] == '{') {
            const close = std.mem.indexOfScalarPos(u8, src, i + 2, '}') orelse {
                out[n] = src[i];
                n += 1;
                i += 1;
                continue;
            };
            const key = src[i + 2 .. close];
            const tok: u8 = if (std.mem.eql(u8, key, "session_name")) 'S'
                else if (std.mem.eql(u8, key, "window_name")) 'W'
                else if (std.mem.eql(u8, key, "window_index")) 'I'
                else if (std.mem.eql(u8, key, "pane_id") or std.mem.eql(u8, key, "pane_index")) 'P'
                else if (std.mem.eql(u8, key, "pane_title")) 'T'
                else if (std.mem.eql(u8, key, "host") or std.mem.eql(u8, key, "hostname")) 'H'
                else if (std.mem.eql(u8, key, "pane_current_path") or std.mem.eql(u8, key, "cwd")) 'F'
                else 0;
            if (tok != 0 and n + 2 <= out.len) {
                out[n] = '#';
                out[n + 1] = tok;
                n += 2;
            }
            i = close + 1;
            continue;
        }
        out[n] = src[i];
        n += 1;
        i += 1;
    }
    return out[0..n];
}

/// Space left for the mode label and right text; saturates so a narrow terminal cannot underflow.
fn statusPad(avail: usize, label_len: usize, show: usize) usize {
    return avail -| label_len -| show;
}

    /// One status-row window tab, formatted into `tbuf`.
    fn tabText(self: *const Client, widx: u16, tbuf: []u8) []const u8 {
        const wname: []const u8 = if (widx < self.win_names.items.len and self.win_names.items[widx].len > 0) self.win_names.items[widx] else "";
        const flag: u8 = if (widx < self.win_flags.items.len) self.win_flags.items[widx] else 0;
        const mark: []const u8 = if (flag & protocol.WindowFlags.bell != 0) "!" else if (flag & protocol.WindowFlags.activity != 0) "#" else "";
        const zmark: []const u8 = if (flag & protocol.WindowFlags.zoomed != 0) "Z" else "";
        const smark: []const u8 = if (flag & protocol.WindowFlags.sync != 0) "S" else "";
        const rmark: []const u8 = if (flag & protocol.WindowFlags.remain_failed != 0) "X" else if (flag & protocol.WindowFlags.remain != 0) "R" else "";
        const wnum = widx + self.base_index;
        return if (wname.len > 0)
            (std.fmt.bufPrint(tbuf, " {d}:{s}{s}{s}{s}{s} ", .{ wnum, wname, mark, zmark, smark, rmark }) catch " ? ")
        else
            (std.fmt.bufPrint(tbuf, " {d}{s}{s}{s}{s} ", .{ wnum, mark, zmark, smark, rmark }) catch " ? ");
    }
    /// URI of the hyperlink under a screen cell, if any (copy viewport excluded).
    fn linkAt(self: *Client, x: u16, y: u16) ?[]const u8 {
        const my = if (self.status_top) y -| 1 else y;
        for (self.panes.items) |p| {
            if (p.copy_view != null) continue;
            if (x < p.x or x >= p.x + p.w or my < p.y or my >= p.y + p.h) continue;
            const cell = p.grid.cellAt(x - p.x, my - p.y);
            if (cell.link == 0) return null;
            const lid: usize = cell.link - 1;
            if (lid >= p.grid.links.items.len) return null;
            const stored = p.grid.links.items[lid]; // "params;uri"
            return if (std.mem.indexOfScalar(u8, stored, ';')) |ix| stored[ix + 1 ..] else stored;
        }
        return null;
    }

    /// First visible tab: walk back from the active tab while the tabs fit.
    fn tabStart(self: *const Client, col_used: usize) u16 {
        if (self.win >= self.win_count) return 0;
        var tbuf: [96]u8 = undefined;
        var total: usize = col_used + self.tabText(self.win, &tbuf).len;
        var start: u16 = self.win;
        while (start > 0) {
            const w = self.tabText(start - 1, &tbuf).len;
            if (total + w > self.cols) break;
            total += w;
            start -= 1;
        }
        const shifted = @as(i32, start) + self.tab_scroll;
        return @intCast(std.math.clamp(shifted, 0, @as(i32, start)));
    }

    fn pushCommandHistory(self: *Client, alloc: std.mem.Allocator, line: []const u8) void {
        if (line.len == 0) return;
        const dup = alloc.dupe(u8, line) catch return;
        if (self.command_history.items.len > 0 and std.mem.eql(u8, self.command_history.items[self.command_history.items.len - 1], dup)) {
            alloc.free(dup);
        } else {
            if (self.command_history.items.len >= max_prompt_history) {
                alloc.free(self.command_history.items[0]);
                _ = self.command_history.orderedRemove(0);
            }
            self.command_history.append(alloc, dup) catch alloc.free(dup);
        }
        self.command_hist_idx = 0;
    }
    fn cmdInsert(self: *Client, alloc: std.mem.Allocator, byte: u8) void {
        leInsert(&self.command_query, &self.command_cursor, alloc, byte);
    }
    fn cmdBackspace(self: *Client) void {
        leBackspace(&self.command_query, &self.command_cursor);
    }
    fn cmdDeleteAt(self: *Client) void {
        leDeleteAt(&self.command_query, &self.command_cursor);
    }
    fn cmdDeleteWord(self: *Client) void {
        leDeleteWord(&self.command_query, &self.command_cursor);
    }
    fn cmdKillToEnd(self: *Client) void {
        leKillToEnd(&self.command_query, self.command_cursor);
    }
    /// Visible window of the command prompt, scrolled so the cursor stays inside.
    fn commandView(self: *const Client) struct { start: usize, end: usize } {
        const avail: usize = @max(self.cols, 1) -| 1;
        if (avail == 0) return .{ .start = 0, .end = 0 };
        const items = self.command_query.items;
        var start: usize = if (self.command_cursor >= avail) self.command_cursor - avail else 0;
        while (start > 0 and start < items.len and (items[start] & 0xC0) == 0x80) start -= 1;
        var end: usize = @min(items.len, start + avail);
        while (end > start and end < items.len and (items[end] & 0xC0) == 0x80) end -= 1;
        return .{ .start = start, .end = end };
    }

    /// Up/down through old commands; true when the query changed. Empty at idx 0 (the draft).
    fn recallCommand(self: *Client, alloc: std.mem.Allocator, up: bool) bool {
        if (up) {
            if (self.command_hist_idx >= self.command_history.items.len) return false;
            self.command_hist_idx += 1;
        } else {
            if (self.command_hist_idx == 0) return false;
            self.command_hist_idx -= 1;
        }
        self.command_query.clearRetainingCapacity();
        if (self.command_hist_idx > 0) {
            const h = self.command_history.items[self.command_history.items.len - self.command_hist_idx];
            self.command_query.appendSlice(alloc, h) catch {};
        }
        self.command_cursor = self.command_query.items.len;
        return true;
    }

    fn histSearchRestart(self: *Client, alloc: std.mem.Allocator) void {
        self.hist_idx = 0;
        self.histSearchStep(alloc);
    }

    /// Show the newest history entry (at/older than hist_idx) containing hist_query.
    fn histSearchStep(self: *Client, alloc: std.mem.Allocator) void {
        histStep(self.command_history.items, self.hist_query.items, &self.hist_idx, &self.command_query, &self.command_cursor, alloc);
    }

    fn searchHistStep(self: *Client, alloc: std.mem.Allocator) void {
        histStep(self.search_history.items, self.hist_query.items, &self.hist_idx, &self.search_query, &self.search_cursor, alloc);
    }

    fn searchHistCancel(self: *Client, alloc: std.mem.Allocator) void {
        self.hist_search = false;
        self.search_query.clearRetainingCapacity();
        self.search_query.appendSlice(alloc, self.hist_saved.items) catch {};
        self.search_cursor = self.search_query.items.len;
    }

    fn histSearchCancel(self: *Client, alloc: std.mem.Allocator) void {
        self.hist_search = false;
        self.command_query.clearRetainingCapacity();
        self.command_query.appendSlice(alloc, self.hist_saved.items) catch {};
        self.command_cursor = self.command_query.items.len;
    }

    fn searchDirBits(self: *Client) u8 {
        return (if (self.search_reverse) @as(u8, 1) else 0) | (if (self.search_case) @as(u8, 2) else 0);
    }

    fn pushSearchHistory(self: *Client, alloc: std.mem.Allocator) void {
        if (self.search_query.items.len == 0) return;
        const dup = alloc.dupe(u8, self.search_query.items) catch return;
        if (self.search_history.items.len > 0 and std.mem.eql(u8, self.search_history.items[self.search_history.items.len - 1], dup)) {
            alloc.free(dup);
        } else {
            if (self.search_history.items.len >= max_prompt_history) {
                alloc.free(self.search_history.items[0]);
                _ = self.search_history.orderedRemove(0);
            }
            self.search_history.append(alloc, dup) catch alloc.free(dup);
        }
        self.search_hist_idx = 0;
    }
    /// Up/down through old queries; true when the query changed. Empty at idx 0 (the draft).
    fn recallSearch(self: *Client, alloc: std.mem.Allocator, up: bool) bool {
        if (up) {
            if (self.search_hist_idx >= self.search_history.items.len) return false;
            self.search_hist_idx += 1;
        } else {
            if (self.search_hist_idx == 0) return false;
            self.search_hist_idx -= 1;
        }
        self.search_query.clearRetainingCapacity();
        if (self.search_hist_idx > 0) {
            const h = self.search_history.items[self.search_history.items.len - self.search_hist_idx];
            self.search_query.appendSlice(alloc, h) catch {};
        }
        self.search_cursor = self.search_query.items.len;
        return true;
    }

    fn drawAll(self: *Client) !void {
        if (self.cols == 0 or self.rows == 0) return;
        if (self.draw_buf.capacity > 4 * 1024 * 1024) self.draw_buf.clearAndFree(self.alloc);
        self.draw_buf.clearRetainingCapacity();
        var out = self.draw_buf;
        defer self.draw_buf = out;
        const yoff: u16 = if (self.status_top) 1 else 0;
        try out.appendSlice(self.alloc, "\x1b[?2026h\x1b[?25l\x1b[2J\x1b[H\x1b[0m"); // synchronized update: no flicker on the full repaint
        const sq: []const u8 = if (self.search_active) self.search_query.items else "";
        for (self.panes.items) |p| try drawPaneRows(&out, self.alloc, p, yoff, sq, self.search_case);
        const outer_images = self.outer_images orelse blk: {
            const v = outerKittyImages();
            self.outer_images = v;
            break :blk v;
        };
        const outer_sixel = self.outer_sixel orelse blk: {
            const v = outerSixel();
            self.outer_sixel = v;
            break :blk v;
        };
        try drawImages(self, &out, yoff, outer_images, outer_sixel);
        // borders in uncovered gaps (pane-border-lines/style + indicators)
        var tmp: [32]u8 = undefined;
        if (!self.accessible) {
        const bchars = struct {
            fn get(style: u8) struct { h: []const u8, v: []const u8, x: []const u8 } {
                return switch (style) {
                    2 => .{ .h = "═", .v = "║", .x = "╬" },
                    3 => .{ .h = "━", .v = "┃", .x = "╋" },
                    else => .{ .h = "─", .v = "│", .x = "┼" },
                };
            }
        }.get;
        for (0..self.rows) |yy| {
            const y: u16 = @intCast(yy);
            for (0..self.cols) |xx| {
                const x: u16 = @intCast(xx);
                if (self.covered(x, y)) continue;
                const l = x > 0 and self.covered(x - 1, y);
                const r = x + 1 < self.cols and self.covered(x + 1, y);
                const u = y > 0 and self.covered(x, y - 1);
                const d = y + 1 < self.rows and self.covered(x, y + 1);
                var ch: ?[]const u8 = null;
                // pick style from adjacent active pane, else any adjacent pane
                var style: u8 = 1;
                for (self.panes.items) |p| {
                    const near_x = (x + 1 == p.x) or (x == p.x +% p.w);
                    const near_y = (y + 1 == p.y) or (y == p.y +% p.h);
                    const in_y = y >= p.y and y < p.y +% p.h;
                    const in_x = x >= p.x and x < p.x +% p.w;
                    if ((near_x and in_y) or (near_y and in_x)) { style = p.border_style; if (p.active) break; }
                }
                if (style == 0) continue;
                if (style == 4 and !self.adjacentToActive(x, y)) continue;
                const draw_style: u8 = if (style == 4) 1 else style;
                const bc = bchars(draw_style);
                if (l and r and u and d) ch = bc.x else if (l and r) ch = bc.v else if (u and d) ch = bc.h else continue;
                const s = std.fmt.bufPrint(&tmp, "\x1b[{d};{d}H", .{ y + 1 + yoff, x + 1 }) catch continue;
                try out.appendSlice(self.alloc, s);
                try out.appendSlice(self.alloc, borderAccent(self.theme, self.adjacentToActive(x, y)));
                try out.appendSlice(self.alloc, ch.?);
            }
        }
        }
        // pane titles on border gap (pane-border-status)
        if (self.pane_border_status != 0 and !self.accessible) {
            for (self.panes.items) |p| {
                if (p.w == 0 or p.h == 0) continue;
                const by: u16 = if (self.pane_border_status == 2)
                    (if (p.y + p.h < self.rows) p.y + p.h else continue)
                else
                    (if (p.y == 0) continue else p.y - 1);
                if (self.covered(p.x, by)) continue;
                var tbuf: [96]u8 = undefined;
                const title = if (p.title.len > 0) p.title else "";
                const indicator: []const u8 = if (p.active) "*" else "-";
                const zoomed = p.active and self.win < self.win_flags.items.len and (self.win_flags.items[self.win] & protocol.WindowFlags.zoomed != 0);
                const z: []const u8 = if (zoomed) "Z" else "";
                const cm: []const u8 = if (p.copy_view != null) "C" else "";
                const flags = std.fmt.bufPrint(tbuf[64..], "{s}{s}{s}", .{ indicator, z, cm }) catch "";
                const label = if (title.len > 0)
                    (std.fmt.bufPrint(tbuf[0..64], " #{d} {s} {s} ", .{ p.id, title, flags }) catch continue)
                else
                    (std.fmt.bufPrint(tbuf[0..64], " #{d} {s} ", .{ p.id, flags }) catch continue);
                var maxb: usize = @min(label.len, @as(usize, p.w));
                while (maxb > 0 and maxb < label.len and (label[maxb] & 0xC0) == 0x80) maxb -= 1;
                const sx = std.fmt.bufPrint(&tmp, "\x1b[{d};{d}H", .{ by + 1 + yoff, p.x + 1 }) catch continue;
                try out.appendSlice(self.alloc, sx);
                try out.appendSlice(self.alloc, if (p.active) "\x1b[0;1;7;32m" else "\x1b[0;2;37m");
                try out.appendSlice(self.alloc, label[0..maxb]);
                try out.appendSlice(self.alloc, "\x1b[0m");
            }
        }
        for (self.panes.items) |p| {
            if (!p.dead or p.w < 10 or p.h < 1) continue;
            var dbuf: [96]u8 = undefined;
            const msg: []const u8 = if (p.title.len > 0) blk: {
                var tlen: usize = @min(p.title.len, 24);
                while (tlen > 0 and tlen < p.title.len and (p.title[tlen] & 0xC0) == 0x80) tlen -= 1;
                break :blk (std.fmt.bufPrint(&dbuf, " pane dead ({s}) - respawn: prefix+R ", .{p.title[0..tlen]}) catch " pane dead - respawn: prefix+R ");
            } else " pane dead - respawn: prefix+R ";
            var mw: usize = @min(msg.len, @as(usize, p.w));
            while (mw > 0 and mw < msg.len and (msg[mw] & 0xC0) == 0x80) mw -= 1;
            const mx: u16 = p.x + (p.w -| @as(u16, @intCast(mw))) / 2;
            const my: u16 = p.y + @min(p.h / 2, p.h -| 1);
            const ps = std.fmt.bufPrint(&tmp, "\x1b[{d};{d}H", .{ my + 1 + yoff, mx + 1 }) catch continue;
            try out.appendSlice(self.alloc, ps);
            try out.appendSlice(self.alloc, "\x1b[0;7;31m");
            try out.appendSlice(self.alloc, msg[0..mw]);
            try out.appendSlice(self.alloc, "\x1b[0m");
        }
        if (self.pane_pick_mode) {
            for (self.panes.items, 0..) |p, pi| {
                if (p.w == 0 or p.h == 0) continue;
                var idbuf: [96]u8 = undefined;
                const tshow = p.title[0..@min(p.title.len, @as(usize, 24))];
                const star: []const u8 = if (p.active) "*" else "";
                const dead: []const u8 = if (p.dead) " dead" else "";
                const idx = pi + @as(usize, self.base_index);
                const label = if (tshow.len > 0)
                    (std.fmt.bufPrint(&idbuf, " {d}[{d}]:{s}{s}{s} {d}x{d} ", .{ p.id, idx, tshow, star, dead, p.w, p.h }) catch std.fmt.bufPrint(&idbuf, " {d}[{d}]{s}{s} {d}x{d} ", .{ p.id, idx, star, dead, p.w, p.h }) catch continue)
                else
                    (std.fmt.bufPrint(&idbuf, " {d}[{d}]{s}{s} {d}x{d} ", .{ p.id, idx, star, dead, p.w, p.h }) catch continue);
                var lw: usize = @min(label.len, @as(usize, p.w));
                while (lw > 0 and lw < label.len and (label[lw] & 0xC0) == 0x80) lw -= 1;
                const lx: u16 = p.x + (p.w -| @as(u16, @intCast(lw))) / 2;
                const ly: u16 = p.y + p.h / 2;
                const ps = std.fmt.bufPrint(&tmp, "\x1b[{d};{d}H", .{ ly + 1 + yoff, lx + 1 }) catch continue;
                try out.appendSlice(self.alloc, ps);
                try out.appendSlice(self.alloc, "\x1b[1;7m");
                try out.appendSlice(self.alloc, label[0..lw]);
                try out.appendSlice(self.alloc, "\x1b[0m");
            }
        }
        if (self.help_mode) {
            const hlines = help_lines;
            var mw: usize = 0;
            for (hlines) |ln| { if (ln.len > mw) mw = ln.len; }
            const total_rows: u16 = self.rows +| 1;
            const bw: u16 = @intCast(@min(mw + 2, @as(usize, self.cols)));
            const bh: u16 = @intCast(@min(hlines.len + 2, @as(usize, total_rows)));
            const bx: u16 = if (bw > 0) @intCast((@as(usize, self.cols) -| @as(usize, bw)) / 2) else 0;
            const by: u16 = if (bh > 0) @intCast((@as(usize, total_rows) -| @as(usize, bh)) / 2) else 0;
            var cup2: [32]u8 = undefined;
            const innerw: usize = @as(usize, bw) -| 2;
            var ps2 = std.fmt.bufPrint(&cup2, "\x1b[{d};{d}H", .{ by + 1, bx + 1 }) catch "";
            try out.appendSlice(self.alloc, ps2);
            try out.appendSlice(self.alloc, "\x1b[0m┌");
            for (0..innerw) |_| try out.appendSlice(self.alloc, "─");
            try out.appendSlice(self.alloc, "┐");
            var li: usize = 0;
            const max_rows_h: usize = @min(@as(usize, bh) -| 2, hlines.len);
            while (li < max_rows_h) : (li += 1) {
                ps2 = std.fmt.bufPrint(&cup2, "\x1b[{d};{d}H", .{ by + 1 + @as(u16, @intCast(li + 1)), bx + 1 }) catch continue;
                try out.appendSlice(self.alloc, ps2);
                try out.appendSlice(self.alloc, "\x1b[0m│");
                const hidx = li + self.help_off;
                const ln: []const u8 = if (hidx < hlines.len) hlines[hidx] else "";
                var n: usize = @min(ln.len, innerw);
                while (n > 0 and n < ln.len and (ln[n] & 0xC0) == 0x80) n -= 1;
                try out.appendSlice(self.alloc, ln[0..n]);
                const more = self.help_off + max_rows_h < hlines.len;
                for (n..innerw) |px| {
                    if (more and li + 1 == max_rows_h and px + 1 == innerw) {
                        try out.appendSlice(self.alloc, "▼");
                    } else try out.append(self.alloc, ' ');
                }
                try out.appendSlice(self.alloc, "│");
            }
            ps2 = std.fmt.bufPrint(&cup2, "\x1b[{d};{d}H", .{ by + 1 + @as(u16, @intCast(max_rows_h + 1)), bx + 1 }) catch "";
            try out.appendSlice(self.alloc, ps2);
            try out.appendSlice(self.alloc, "\x1b[0m└");
            for (0..innerw) |_| try out.appendSlice(self.alloc, "─");
            try out.appendSlice(self.alloc, "┘");
        }
        // status row
        const srow: u16 = if (self.status_top) 1 else self.rows +| 1;
        const st = statusSgr(self.theme);
        const s = std.fmt.bufPrint(&tmp, "\x1b[{d};1H{s}", .{ srow, st }) catch "";
        try out.appendSlice(self.alloc, s);
        if (self.flash) try out.appendSlice(self.alloc, "\x1b[7m"); // visual bell
        var line: [512]u8 = undefined;
        // session name / status-left
        var col_used: usize = 0;
        if (self.status_left.len > 0) {
            var i: usize = 0;
            while (i < self.status_left.len and col_used < self.cols) {
                if (i + 1 < self.status_left.len and self.status_left[i] == '#') {
                    const tok = self.status_left[i + 1];
                    if (tok == '(') {
                        if (std.mem.indexOfScalarPos(u8, self.status_left, i + 2, ')')) |j| {
                            if (self.statusCmdOut(self.status_left[i + 2 .. j])) |o| try appendClipped(&out, self.alloc, o, &col_used, self.cols);
                            i = j + 1;
                            continue;
                        }
                    }
                    if (tok == 'S') {
                        try appendClipped(&out, self.alloc, self.name, &col_used, self.cols);
                        i += 2;
                        continue;
                    } else if (tok == 'C') {
                        var cb1: [8]u8 = undefined;
                        const cs1: []const u8 = std.fmt.bufPrint(&cb1, "{d}", .{self.clients}) catch "0";
                        try appendClipped(&out, self.alloc, cs1, &col_used, self.cols);
                        i += 2;
                        continue;
                    } else if (tok == 'W') {
                        const wname: []const u8 = if (self.win < self.win_names.items.len) self.win_names.items[self.win] else "";
                        try appendClipped(&out, self.alloc, wname, &col_used, self.cols);
                        i += 2;
                        continue;
                    } else if (tok == 'I') {
                        var ibuf: [8]u8 = undefined;
                        const is = std.fmt.bufPrint(&ibuf, "{d}", .{self.win + self.base_index}) catch "0";
                        try appendClipped(&out, self.alloc, is, &col_used, self.cols);
                        i += 2;
                        continue;
                    } else if (tok == 'P') {
                        var pbuf: [8]u8 = undefined;
                        const pid: u32 = if (self.activePane()) |ap| ap.id else 0;
                        const ps = std.fmt.bufPrint(&pbuf, "{d}", .{pid}) catch "0";
                        try appendClipped(&out, self.alloc, ps, &col_used, self.cols);
                        i += 2;
                        continue;
                    } else if (tok == 'H' or tok == 'h') {
                        var hbuf: [64]u8 = undefined;
                        const hn = hostName(&hbuf);
                        const shown = if (tok == 'h') hostShort(hn) else hn;
                        try appendClipped(&out, self.alloc, shown, &col_used, self.cols);
                        i += 2;
                        continue;
                    } else if (tok == 'F') {
                        try appendClipped(&out, self.alloc, self.cwd, &col_used, self.cols);
                        i += 2;
                        continue;
                    } else if (tok == 'D') {
                        const d = if (std.mem.lastIndexOfScalar(u8, self.cwd, '/')) |ix| self.cwd[ix + 1 ..] else self.cwd;
                        try appendClipped(&out, self.alloc, d, &col_used, self.cols);
                        i += 2;
                        continue;
                    } else if (tok == 'T') {
                        const tt = if (self.activePane()) |ap| ap.title else "";
                        try appendClipped(&out, self.alloc, tt, &col_used, self.cols);
                        i += 2;
                        continue;
                    } else if (tok == '#') {
                        try out.append(self.alloc, '#');
                        col_used += 1;
                        i += 2;
                        continue;
                    }
                }
                try out.append(self.alloc, self.status_left[i]);
                col_used += 1;
                i += 1;
            }
        } else {
            const name_text = std.fmt.bufPrint(&line, "[{s}] ", .{self.name}) catch "[?] ";
            try appendClipped(&out, self.alloc, name_text, &col_used, self.cols);
        }
        if (col_used >= self.cols) {
            // left side overflowed: put an ellipsis in the last column and stop
            const es = std.fmt.bufPrint(&tmp, "\x1b[{d};{d}H…", .{ srow, self.cols }) catch "";
            try out.appendSlice(self.alloc, es);
            col_used = self.cols;
        }
        // window tabs: active is normal video, others inverse.
        // Scroll horizontally so the active tab stays visible.
        var widx: u16 = self.tabStart(col_used);
        while (widx < self.win_count and col_used < self.cols) : (widx += 1) {
            var tbuf: [96]u8 = undefined;
            const t = self.tabText(widx, &tbuf);
            if (widx == self.win) {
                try out.appendSlice(self.alloc, "\x1b[0m");
                try appendClipped(&out, self.alloc, t, &col_used, self.cols);
                try out.appendSlice(self.alloc, "\x1b[0;7m");
            } else {
                try appendClipped(&out, self.alloc, t, &col_used, self.cols);
            }
            if (col_used >= self.cols) break;
        }
        // + tab
        if (col_used + 3 <= self.cols) {
            const plus = " + ";
            try out.appendSlice(self.alloc, plus);
            col_used += plus.len;
        }
        var copy_off: u32 = 0;
        var copy_sel = false;
        var copy_cr: u16 = 0;
        var copy_cc: u16 = 0;
        var copy_top = false;
        const in_copy = blk: { for (self.panes.items) |p| { if (p.copy_view) |cv| { copy_off = p.copy_offset; copy_sel = !(cv.sel_row_start == cv.sel_row_end and cv.sel_col_start == cv.sel_col_end and cv.sel_row_start == cv.cursor_row and cv.sel_col_start == cv.cursor_col); copy_cr = cv.cursor_row; copy_cc = cv.cursor_col; copy_top = cv.at_top; break :blk true; } } break :blk false; };
        const mouse_on = if (self.activePane()) |ap| ap.mouse_mode != 0 else false;
        const dead_pane = if (self.activePane()) |ap| ap.dead else false;
        const zoomed = if (self.win < self.win_flags.items.len) (self.win_flags.items[self.win] & protocol.WindowFlags.zoomed != 0) else false;
        const synced = if (self.win < self.win_flags.items.len) (self.win_flags.items[self.win] & protocol.WindowFlags.sync != 0) else false;
        const remain_failed = if (self.win < self.win_flags.items.len) (self.win_flags.items[self.win] & protocol.WindowFlags.remain_failed != 0) else false;
        const remain_on = if (self.win < self.win_flags.items.len) (self.win_flags.items[self.win] & protocol.WindowFlags.remain != 0) else false;
        var cbuf: [64]u8 = undefined;
        var cdraw: [96]u8 = undefined;
        const selm: []const u8 = if (copy_sel) " SEL" else "";
        const csm: []const u8 = if (self.search_case) " Aa" else "";
        const edge: []const u8 = if (copy_top) " TOP" else if (copy_off == 0) " BOT" else "";
        const copy_label: []const u8 = if (in_copy) blk: {
            if (self.search_active) {
                const q = self.search_query.items;
                const qmax: usize = 12;
                const qshow = q[0..@min(q.len, qmax)];
                const qmore: []const u8 = if (q.len > qmax) "~" else "";
                const dir: u8 = if (self.search_reverse) '?' else '/';
                const hs: []const u8 = if (self.search_matches == 1) "hit" else "hits";
                break :blk (std.fmt.bufPrint(&cbuf, "[copy +{d} {c}{s}{s} {d} {s}{s}{s}] ", .{ copy_off, dir, qshow, qmore, self.search_matches, hs, selm, csm }) catch "[copy] ");
            }
            if (copy_off > 0) break :blk (std.fmt.bufPrint(&cbuf, "[copy +{d} {d}:{d}{s}{s}] ", .{ copy_off, copy_cr +| 1, copy_cc +| 1, selm, edge }) catch "[copy] ");
            break :blk (std.fmt.bufPrint(&cbuf, "[copy {d}:{d}{s}{s}] ", .{ copy_cr +| 1, copy_cc +| 1, selm, edge }) catch "[copy] ");
        } else "[copy] ";
        const copy_draw: []const u8 = if (in_copy) blk: {
            if (self.search_active) {
                const q = self.search_query.items;
                const qmax: usize = 12;
                const qshow = q[0..@min(q.len, qmax)];
                const qmore: []const u8 = if (q.len > qmax) "~" else "";
                const dir: u8 = if (self.search_reverse) '?' else '/';
                const hs: []const u8 = if (self.search_matches == 1) "hit" else "hits";
                break :blk (std.fmt.bufPrint(&cdraw, "\x1b[1m[copy +{d} {c}{s}{s} {d} {s}{s}{s}]\x1b[22m ", .{ copy_off, dir, qshow, qmore, self.search_matches, hs, selm, csm }) catch "\x1b[1m[copy]\x1b[22m ");
            }
            if (copy_off > 0) break :blk (std.fmt.bufPrint(&cdraw, "\x1b[1m[copy +{d} {d}:{d}{s}{s}]\x1b[22m ", .{ copy_off, copy_cr +| 1, copy_cc +| 1, selm, edge }) catch "\x1b[1m[copy]\x1b[22m ");
            break :blk (std.fmt.bufPrint(&cdraw, "\x1b[1m[copy {d}:{d}{s}{s}]\x1b[22m ", .{ copy_cr +| 1, copy_cc +| 1, selm, edge }) catch "\x1b[1m[copy]\x1b[22m ");
        } else "\x1b[1m[copy]\x1b[22m ";
        var mlbuf: [48]u8 = undefined;
        var mdrbuf: [96]u8 = undefined;
        var mll: usize = 0;
        var mdr: usize = 0;
        const attn = Client.attentionCount(self.win_flags.items);
        const mode_label: []const u8 = if (self.prefix) "[prefix] " else if (in_copy) copy_label else if (self.readonly) "[RO] " else blk: {
            if (dead_pane) { const t = "[dead] "; @memcpy(mlbuf[mll..][0..t.len], t); mll += t.len; const d = "\x1b[1m[dead]\x1b[22m "; @memcpy(mdrbuf[mdr..][0..d.len], d); mdr += d.len; }
            if (remain_failed) { const t = "[remain-failed] "; @memcpy(mlbuf[mll..][0..t.len], t); mll += t.len; const d = "\x1b[2m[remain-failed]\x1b[22m "; @memcpy(mdrbuf[mdr..][0..d.len], d); mdr += d.len; }
            else if (remain_on) { const t = "[remain] "; @memcpy(mlbuf[mll..][0..t.len], t); mll += t.len; const d = "\x1b[2m[remain]\x1b[22m "; @memcpy(mdrbuf[mdr..][0..d.len], d); mdr += d.len; }
            if (attn > 0) {
                var abuf: [24]u8 = undefined;
                var adraw: [48]u8 = undefined;
                const t = Client.attentionLabel(attn, &abuf);
                if (mll + t.len <= mlbuf.len) { @memcpy(mlbuf[mll..][0..t.len], t); mll += t.len; }
                const d = std.fmt.bufPrint(&adraw, "\x1b[1;33m[!{d}]\x1b[22;39m ", .{attn}) catch "\x1b[1;33m[!]\x1b[22;39m ";
                if (mdr + d.len <= mdrbuf.len) { @memcpy(mdrbuf[mdr..][0..d.len], d); mdr += d.len; }
            }
            if (zoomed) { const t = "[zoom] "; @memcpy(mlbuf[mll..][0..t.len], t); mll += t.len; const d = "\x1b[1m[zoom]\x1b[22m "; @memcpy(mdrbuf[mdr..][0..d.len], d); mdr += d.len; }
            if (synced) { const t = "[sync] "; @memcpy(mlbuf[mll..][0..t.len], t); mll += t.len; const d = "\x1b[1m[sync]\x1b[22m "; @memcpy(mdrbuf[mdr..][0..d.len], d); mdr += d.len; }
            if (mouse_on) { const t = "[mouse] "; @memcpy(mlbuf[mll..][0..t.len], t); mll += t.len; const d = "\x1b[2m[mouse]\x1b[22m "; @memcpy(mdrbuf[mdr..][0..d.len], d); mdr += d.len; }
            break :blk mlbuf[0..mll];
        };
        const mode_draw: []const u8 = if (self.prefix) "\x1b[1;7m[prefix]\x1b[22;27m " else if (in_copy) copy_draw else if (self.readonly) "\x1b[1m[RO]\x1b[22m " else mdrbuf[0..mdr];
        var rbuf: [256]u8 = undefined;
        var rlen: usize = 0;
        var nbuf: [256]u8 = undefined;
        const right_src: []const u8 = if (self.status_right.len > 0) normalizeStatusTokens(&nbuf, self.status_right) else self.cwd;
        if (self.status_right.len > 0) {
            var i: usize = 0;
            while (i < right_src.len and rlen < rbuf.len) {
                if (i + 1 < right_src.len and right_src[i] == '#') {
                    const tok = right_src[i + 1];
                    if (tok == '(') {
                        if (std.mem.indexOfScalarPos(u8, right_src, i + 2, ')')) |j| {
                            if (self.statusCmdOut(right_src[i + 2 .. j])) |o| {
                                const n = @min(o.len, rbuf.len - rlen);
                                @memcpy(rbuf[rlen..][0..n], o[0..n]);
                                rlen += n;
                            }
                            i = j + 1;
                            continue;
                        }
                    }
                    if (tok == 'S') {
                        const n = @min(self.name.len, rbuf.len - rlen);
                        @memcpy(rbuf[rlen..][0..n], self.name[0..n]);
                        rlen += n;
                        i += 2;
                        continue;
                    } else if (tok == 'C') {
                        var cb2: [8]u8 = undefined;
                        const cs2: []const u8 = std.fmt.bufPrint(&cb2, "{d}", .{self.clients}) catch "0";
                        const n = @min(cs2.len, rbuf.len - rlen);
                        @memcpy(rbuf[rlen..][0..n], cs2[0..n]);
                        rlen += n;
                        i += 2;
                        continue;
                    } else if (tok == 'W') {
                        const wname: []const u8 = if (self.win < self.win_names.items.len) self.win_names.items[self.win] else "";
                        const n = @min(wname.len, rbuf.len - rlen);
                        @memcpy(rbuf[rlen..][0..n], wname[0..n]);
                        rlen += n;
                        i += 2;
                        continue;
                    } else if (tok == 'I') {
                        var ibuf: [8]u8 = undefined;
                        const is = std.fmt.bufPrint(&ibuf, "{d}", .{self.win + self.base_index}) catch "0";
                        const n = @min(is.len, rbuf.len - rlen);
                        @memcpy(rbuf[rlen..][0..n], is[0..n]);
                        rlen += n;
                        i += 2;
                        continue;
                    } else if (tok == 'P') {
                        var pbuf: [8]u8 = undefined;
                        const pid: u32 = if (self.activePane()) |ap| ap.id else 0;
                        const ps = std.fmt.bufPrint(&pbuf, "{d}", .{pid}) catch "0";
                        const n = @min(ps.len, rbuf.len - rlen);
                        @memcpy(rbuf[rlen..][0..n], ps[0..n]);
                        rlen += n;
                        i += 2;
                        continue;
                    } else if (tok == 'H' or tok == 'h') {
                        var hbuf: [64]u8 = undefined;
                        const hn = hostName(&hbuf);
                        const shown = if (tok == 'h') hostShort(hn) else hn;
                        const n = @min(shown.len, rbuf.len - rlen);
                        @memcpy(rbuf[rlen..][0..n], shown[0..n]);
                        rlen += n;
                        i += 2;
                        continue;
                    } else if (tok == 'F') {
                        const n = @min(self.cwd.len, rbuf.len - rlen);
                        @memcpy(rbuf[rlen..][0..n], self.cwd[0..n]);
                        rlen += n;
                        i += 2;
                        continue;
                    } else if (tok == 'D') {
                        const d = if (std.mem.lastIndexOfScalar(u8, self.cwd, '/')) |ix| self.cwd[ix + 1 ..] else self.cwd;
                        const n = @min(d.len, rbuf.len - rlen);
                        @memcpy(rbuf[rlen..][0..n], d[0..n]);
                        rlen += n;
                        i += 2;
                        continue;
                    } else if (tok == 'T') {
                        const tt = if (self.activePane()) |ap| ap.title else "";
                        const n = @min(tt.len, rbuf.len - rlen);
                        @memcpy(rbuf[rlen..][0..n], tt[0..n]);
                        rlen += n;
                        i += 2;
                        continue;
                    } else if (tok == '#') {
                        if (rlen < rbuf.len) {
                            rbuf[rlen] = '#';
                            rlen += 1;
                        }
                        i += 2;
                        continue;
                    }
                }
                rbuf[rlen] = right_src[i];
                rlen += 1;
                i += 1;
            }
        } else {
            const n = @min(self.cwd.len, rbuf.len);
            @memcpy(rbuf[0..n], self.cwd[0..n]);
            rlen = n;
        }
        rlen = trimIncompleteUtf8(rbuf[0..rlen]);
        const right = rbuf[0..rlen];
        if (right.len > 0 and col_used + 1 < self.cols) {
            const avail: usize = @as(usize, self.cols) - col_used;
            // trim from the right by display width on codepoint boundaries
            var show_cols: usize = 0;
            var start: usize = right.len;
            if (avail > mode_label.len) {
                const max_show: usize = avail - mode_label.len - 1;
                while (start > 0) {
                    var j: usize = start - 1;
                    while (j > 0 and (right[j] & 0xC0) == 0x80) j -= 1;
                    const w = utf8Cols(right[j..start]);
                    if (w == 0 or show_cols + w > max_show) break; // truncated tail or no room
                    start = j;
                    show_cols += w;
                }
            }
            // make room for a leading ellipsis when the head is hidden
            if (start > 0 and show_cols > 0) {
                var j = start + 1;
                while (j < right.len and (right[j] & 0xC0) == 0x80) j += 1;
                const end = @min(j, right.len);
                show_cols -= @min(show_cols, utf8Cols(right[start..end]));
                start = end;
            }
            const ell: []const u8 = if (start > 0 and start < right.len) "…" else "";
            const ell_w: usize = if (ell.len > 0) 1 else 0; // "…" is one column
            const show_slice = right[start..];
            const pad = statusPad(avail, mode_label.len, show_cols + ell_w);
            for (0..pad) |_| try out.append(self.alloc, ' ');
            if (avail > mode_label.len) {
                try out.appendSlice(self.alloc, mode_draw);
                try out.appendSlice(self.alloc, ell);
                try out.appendSlice(self.alloc, show_slice);
            }
        } else if (col_used < self.cols) {
            const avail: usize = @as(usize, self.cols) - col_used;
            if (mode_label.len > 0 and avail > mode_label.len) {
                const pad = avail - mode_label.len;
                for (0..pad) |_| try out.append(self.alloc, ' ');
                try out.appendSlice(self.alloc, mode_draw);
            } else {
                for (0..avail) |_| try out.append(self.alloc, ' ');
            }
        }
        try out.appendSlice(self.alloc, "\x1b[0m");
        if (self.search_mode) {
            const msg = "\x1b[0;1m";
            var pbuf: [192]u8 = undefined;
            const prompt: []const u8 = if (self.hist_search)
                (std.fmt.bufPrint(&pbuf, "(reverse-i-search)`{s}': ", .{self.hist_query.items}) catch "(reverse-i-search): ")
            else
                (std.fmt.bufPrint(&pbuf, "{c}", .{@as(u8, if (self.search_reverse) '?' else '/')}) catch "?");
            const sr = std.fmt.bufPrint(&tmp, "\x1b[{d};1H{s}", .{ srow, msg }) catch "";
            try out.appendSlice(self.alloc, sr);
            try out.appendSlice(self.alloc, prompt);
            const pw = utf8Cols(prompt);
            var qend: usize = @min(self.search_query.items.len, self.cols -| pw);
            while (qend > 0 and qend < self.search_query.items.len and (self.search_query.items[qend] & 0xC0) == 0x80) qend -= 1;
            try out.appendSlice(self.alloc, self.search_query.items[0..qend]);
            var used: usize = pw + utf8Cols(self.search_query.items[0..qend]);
            if (self.search_active) {
                var mbuf: [32]u8 = undefined;
                const ms = if (self.search_matches == 0) "  [no matches]" else std.fmt.bufPrint(&mbuf, "  [{d} matches]", .{self.search_matches}) catch "  [matches]";
                if (used + ms.len <= self.cols) {
                    try out.appendSlice(self.alloc, ms);
                    used += ms.len;
                }
            }
            if (used < self.cols) for (used..self.cols) |_| try out.append(self.alloc, ' ');
            try out.appendSlice(self.alloc, "\x1b[0m");
        } else if (self.rename_mode) {
            const msg = "\x1b[0;1m";
            const prompt = "rename (empty=auto): ";
            const sr = std.fmt.bufPrint(&tmp, "\x1b[{d};1H{s}", .{ srow, msg }) catch "";
            try out.appendSlice(self.alloc, sr);
            const avail: usize = self.cols;
            var prompt_end: usize = @min(prompt.len, avail);
            while (prompt_end > 0 and prompt_end < prompt.len and (prompt[prompt_end] & 0xC0) == 0x80) prompt_end -= 1;
            const prompt_show = prompt[0..prompt_end];
            try out.appendSlice(self.alloc, prompt_show);
            const left = avail -| utf8Cols(prompt_show);
            var qend: usize = @min(self.rename_query.items.len, left);
            while (qend > 0 and qend < self.rename_query.items.len and (self.rename_query.items[qend] & 0xC0) == 0x80) qend -= 1;
            const qshow = self.rename_query.items[0..qend];
            try out.appendSlice(self.alloc, qshow);
            const used: usize = utf8Cols(prompt_show) + utf8Cols(qshow);
            if (used < self.cols) for (used..self.cols) |_| try out.append(self.alloc, ' ');
            try out.appendSlice(self.alloc, "\x1b[0m");
        } else if (self.command_mode) {
            const msg = "\x1b[0;1m";
            const sr = std.fmt.bufPrint(&tmp, "\x1b[{d};1H{s}", .{ srow, msg }) catch "";
            try out.appendSlice(self.alloc, sr);
            var hpbuf: [192]u8 = undefined;
            const prompt: []const u8 = if (self.hist_search)
                (std.fmt.bufPrint(&hpbuf, "(reverse-i-search)`{s}': ", .{self.hist_query.items}) catch "(reverse-i-search): ")
            else
                ":";
            try out.appendSlice(self.alloc, prompt);
            const cv = self.commandView();
            const shown = self.command_query.items[cv.start..cv.end];
            try out.appendSlice(self.alloc, shown);
            const used: usize = utf8Cols(prompt) + utf8Cols(shown);
            if (used < self.cols) for (used..self.cols) |_| try out.append(self.alloc, ' ');
            try out.appendSlice(self.alloc, "\x1b[0m");
        } else if (self.confirm_mode) {
            const msg = "\x1b[0;1m";
            const sr = std.fmt.bufPrint(&tmp, "\x1b[{d};1H{s}{s}", .{ srow, msg, self.confirm_msg }) catch "";
            try out.appendSlice(self.alloc, sr);
            const used: usize = self.confirm_msg.len;
            if (used < self.cols) for (used..self.cols) |_| try out.append(self.alloc, ' ');
            try out.appendSlice(self.alloc, "\x1b[0m");
        } else if (self.pane_pick_mode) {
            const msg = "\x1b[0;1m";
            var pbuf: [64]u8 = undefined;
            const prompt = if (self.pane_pick_qlen > 0)
                (std.fmt.bufPrint(&pbuf, "display-panes: {s}", .{self.pane_pick_buf[0..self.pane_pick_qlen]}) catch "display-panes")
            else if (self.pane_pick_len > 0)
                (std.fmt.bufPrint(&pbuf, "display-panes: {d}", .{self.pane_pick_val}) catch "display-panes")
            else
                "display-panes (type pane id or title, Enter, Esc cancels, Ctrl-u clears)";
            const sr = std.fmt.bufPrint(&tmp, "\x1b[{d};1H{s}", .{ srow, msg }) catch "";
            try out.appendSlice(self.alloc, sr);
            try out.appendSlice(self.alloc, prompt);
            const used: usize = prompt.len;
            if (used < self.cols) for (used..self.cols) |_| try out.append(self.alloc, ' ');
            try out.appendSlice(self.alloc, "\x1b[0m");
        } else if (self.hint_mode) {
            const msg = "\x1b[0;1m";
            var pbuf: [96]u8 = undefined;
            const prompt = if (self.hint_filter_len > 0)
                (std.fmt.bufPrint(&pbuf, "hint: {s}", .{self.hint_filter[0..self.hint_filter_len]}) catch "hint:")
            else
                "hint (type label, Esc cancels)";
            const sr = std.fmt.bufPrint(&tmp, "\x1b[{d};1H{s}", .{ srow, msg }) catch "";
            try out.appendSlice(self.alloc, sr);
            try out.appendSlice(self.alloc, prompt);
            const used: usize = prompt.len;
            if (used < self.cols) for (used..self.cols) |_| try out.append(self.alloc, ' ');
            try out.appendSlice(self.alloc, "\x1b[0m");
        }
        if (self.hint_mode) {
            const ap = self.activePane();
            const hyoff: u16 = if (self.status_top) 1 else 0;
            const px: u16 = if (ap) |p| p.x else 0;
            const py: u16 = if (ap) |p| p.y else 0;
            var hi: usize = 0;
            while (hi < self.hint_matches.items.len) : (hi += 1) {
                const hm = self.hint_matches.items[hi];
                var lbuf: [2]u8 = undefined;
                const lab = Client.hintLabel(hi, &lbuf);
                if (self.hint_filter_len > 0 and !std.mem.startsWith(u8, lab, self.hint_filter[0..self.hint_filter_len])) continue;
                const row: u16 = hyoff + py + hm.y + 1;
                const col: u16 = px + hm.x + 1;
                if (row == 0 or row > self.rows or col == 0 or col > self.cols) continue;
                const seq = std.fmt.bufPrint(&tmp, "\x1b[{d};{d}H\x1b[30;43;1m{s}\x1b[0m", .{ row, col, lab }) catch continue;
                try out.appendSlice(self.alloc, seq);
            }
        }
        if (self.menu) |*m| {
            const rect = menuLayout(m.*, self.cols, self.rows);
            try drawMenu(&out, self.alloc, m, rect);
        } else if (self.search_mode) {
            var qend: usize = @min(self.search_query.items.len, self.cols -| 1);
            while (qend > 0 and qend < self.search_query.items.len and (self.search_query.items[qend] & 0xC0) == 0x80) qend -= 1;
            const sc = @min(self.search_cursor, qend);
            var hpbuf: [192]u8 = undefined;
            const pw: usize = if (self.hist_search)
                (utf8Cols(std.fmt.bufPrint(&hpbuf, "(reverse-i-search)`{s}': ", .{self.hist_query.items}) catch "(reverse-i-search): "))
            else
                1;
            const cur_col: u16 = @intCast(@min(pw + 1 + utf8Cols(self.search_query.items[0..sc]), @as(usize, self.cols)));
            const cs = std.fmt.bufPrint(&tmp, "\x1b[{d};{d}H\x1b[?25h", .{ srow, cur_col }) catch "";
            try out.appendSlice(self.alloc, cs);
        } else if (self.rename_mode) {
            const prompt_len: usize = @min(utf8Cols("rename (empty=auto): "), @as(usize, self.cols));
            var qend: usize = @min(self.rename_query.items.len, @as(usize, self.cols) -| prompt_len);
            while (qend > 0 and qend < self.rename_query.items.len and (self.rename_query.items[qend] & 0xC0) == 0x80) qend -= 1;
            const rc = @min(self.rename_cursor, qend);
            const cur_col: u16 = @intCast(@min(1 + prompt_len + utf8Cols(self.rename_query.items[0..rc]), @as(usize, self.cols)));
            const cs = std.fmt.bufPrint(&tmp, "\x1b[{d};{d}H\x1b[?25h", .{ srow, cur_col }) catch "";
            try out.appendSlice(self.alloc, cs);
        } else if (self.command_mode) {
            const cv = self.commandView();
            const cc = @min(self.command_cursor, cv.end);
            var hpbuf: [192]u8 = undefined;
            const pw: usize = if (self.hist_search)
                utf8Cols(std.fmt.bufPrint(&hpbuf, "(reverse-i-search)`{s}': ", .{self.hist_query.items}) catch "(reverse-i-search): ")
            else
                1;
            const cur_col: u16 = @intCast(@min(pw + 1 + utf8Cols(self.command_query.items[cv.start..cc]), @as(usize, self.cols)));
            const cs = std.fmt.bufPrint(&tmp, "\x1b[{d};{d}H\x1b[?25h", .{ srow, cur_col }) catch "";
            try out.appendSlice(self.alloc, cs);
        } else if (self.confirm_mode) {
            // no cursor
        } else if (self.activePane()) |ap| {
            try cursorSeq(&out, self.alloc, ap, yoff);
        }
        try out.appendSlice(self.alloc, "\x1b[?2026l");
        try pty.writeAllRaw(1, out.items);
    }
    fn drawPane(self: *Client, id: u32) !void {
        for (self.panes.items) |p| {
            if (p.id != id) continue;
            var out = std.ArrayList(u8).empty;
            defer out.deinit(self.alloc);
            const yoff: u16 = if (self.status_top) 1 else 0;
            try out.appendSlice(self.alloc, "\x1b[?2026h\x1b[?25l");
            const sq: []const u8 = if (self.search_active) self.search_query.items else "";
            try drawPaneRows(&out, self.alloc, p, yoff, sq, self.search_case);
            const is_active = if (self.activePane()) |ap| ap.id == p.id else false;
            if (is_active) try cursorSeq(&out, self.alloc, p, yoff);
            try out.appendSlice(self.alloc, "\x1b[?2026l");
            try pty.writeAllRaw(1, out.items);
            return;
        }
    }
    /// True when this snapshot payload is byte-identical to the last one applied.
    fn snapUnchanged(self: *Client, payload: []const u8) bool {
        const h = std.hash.Wyhash.hash(0, payload);
        if (self.got_snapshot and h == self.last_snap_hash) return true;
        self.last_snap_hash = h;
        return false;
    }

    fn applySnapshot(self: *Client, payload: []const u8) !void {
        if (self.snapUnchanged(payload)) return;
        const snap = try protocol.parseSnapshot(self.alloc, payload);
        defer freeSnapshot(self.alloc, snap);
        self.cols = snap.cols;
        self.rows = snap.rows;
        self.win = snap.active_win;
        self.win_count = snap.win_count;
        for (self.win_names.items) |n| self.alloc.free(n);
        self.win_names.clearRetainingCapacity();
        for (snap.window_names) |wn| {
            const dup = try self.alloc.dupe(u8, wn);
            errdefer self.alloc.free(dup);
            try self.win_names.append(self.alloc, dup);
        }
        self.win_flags.clearRetainingCapacity();
        try self.win_flags.appendSlice(self.alloc, snap.window_flags);
        const new_name = try self.alloc.dupe(u8, snap.name);
        if (self.name.len > 0) self.alloc.free(self.name);
        self.name = new_name;
        const new_cwd = try shortenHome(self.alloc, snap.cwd);
        if (self.cwd.len > 0) self.alloc.free(self.cwd);
        self.cwd = new_cwd;
        var tbuf: [256]u8 = undefined;
        const wname_t = if (self.win < self.win_names.items.len) self.win_names.items[self.win] else "";
        if (std.fmt.bufPrint(&tbuf, "\x1b]2;{s}:{s} - climux\x07", .{ self.name, wname_t })) |tseq| {
            pty.writeAllRaw(1, tseq) catch {};
        } else |_| {}
        var old_panes = self.panes;
        self.panes = .empty;
        errdefer {
            for (self.panes.items) |p| { if (p.title.len > 0) self.alloc.free(p.title); p.grid.deinit(); }
            self.panes.deinit(self.alloc);
            self.panes = old_panes;
        }
        for (snap.panes) |sp| {
            var reused: ?PaneState = null;
            for (old_panes.items, 0..) |*op, oi| {
                if (op.id == sp.id and op.grid.cols == @max(sp.grid_cols, 1) and op.grid.rows == @max(sp.grid_rows, 1)) {
                    reused = op.*;
                    _ = old_panes.swapRemove(oi);
                    break;
                }
            }
            const g = if (reused) |rp| rp.grid else try vt.Grid.init(self.alloc, @max(sp.grid_cols, 1), @max(sp.grid_rows, 1));
            errdefer g.deinit(); // also covers a reused grid: it is not in self.panes until the append succeeds
            if (sp.cells.len == g.cells.len) @memcpy(g.cells, sp.cells);
            g.cx = sp.curx;
            g.cy = sp.cury;
            g.cur_fg = sp.cur_fg;
            g.cur_bg = sp.cur_bg;
            g.cur_attrs = sp.cur_attrs;
            if (sp.grid_rows > 0) {
                g.scroll_top = sp.scroll_top;
                g.scroll_bottom = sp.scroll_bottom;
            }
            g.saved_cx = sp.saved_cx;
            g.saved_cy = sp.saved_cy;
            g.alt = sp.alt;
            g.pending_wrap = sp.pending_wrap;
            if (sp.saved_main) |sm| {
                if (g.saved_main) |old_sm| {
                    if (old_sm.len == sm.len) {
                        @memcpy(old_sm, sm);
                    } else {
                        self.alloc.free(old_sm);
                        const copy = try self.alloc.alloc(vt.Cell, sm.len);
                        @memcpy(copy, sm);
                        g.saved_main = copy;
                    }
                } else {
                    const copy = try self.alloc.alloc(vt.Cell, sm.len);
                    @memcpy(copy, sm);
                    g.saved_main = copy;
                }
            } else if (g.saved_main) |sm| {
                self.alloc.free(sm);
                g.saved_main = null;
            }
            for (g.links.items) |lnk| self.alloc.free(lnk);
            g.links.clearRetainingCapacity();
            g.images.clearRetainingCapacity();
            for (sp.images) |im| g.images.append(g.alloc, im) catch {};
            for (g.image_data.items) |imd| self.alloc.free(imd.data);
            g.image_data.clearRetainingCapacity();
            for (sp.image_data) |imd| {
                const dup = try self.alloc.dupe(u8, imd.data);
                errdefer self.alloc.free(dup);
                try g.image_data.append(g.alloc, .{ .id = imd.id, .format = imd.format, .src_w = imd.src_w, .src_h = imd.src_h, .data = dup });
            }
            for (sp.links) |lnk| {
                const dup = try self.alloc.dupe(u8, lnk);
                errdefer self.alloc.free(dup);
                try g.links.append(self.alloc, dup);
            }
            if (reused) |rp| { if (rp.title.len > 0) self.alloc.free(rp.title); }
            const tdup = try self.alloc.dupe(u8, sp.title);
            errdefer self.alloc.free(tdup);
            try self.panes.append(self.alloc, .{ .id = sp.id, .x = sp.x, .y = sp.y, .w = sp.w, .h = sp.h, .active = sp.active, .grid = g, .copy_offset = sp.copy_offset, .copy_view = sp.copy_view, .mouse_mode = sp.mouse_mode, .bracketed_paste = sp.bracketed_paste, .title = tdup, .border_style = sp.border_style, .reverse_video = sp.reverse_video, .cursor_style = sp.cursor_style, .cursor_blink = sp.cursor_blink, .palette = sp.palette, .kitty_flags = sp.kitty_flags, .dead = sp.dead });
        }
        for (old_panes.items) |p| { if (p.title.len > 0) self.alloc.free(p.title); p.grid.deinit(); }
        old_panes.deinit(self.alloc);
        // Any-motion reporting on the outer terminal only while some pane app
        // asked for it (1003 floods the socket otherwise).
        var want_motion = false;
        if (self.mouse) {
            for (self.panes.items) |p| {
                if (p.mouse_mode & vt.mouse_motion != 0) want_motion = true;
            }
        }
        if (want_motion != self.motion_on) {
            self.motion_on = want_motion;
            pty.writeAllRaw(1, if (want_motion) "\x1b[?1003h" else "\x1b[?1003l") catch {};
        }
        self.search_active = snap.search_active;
        self.search_matches = snap.search_matches;
        self.clients = snap.clients;
        var in_copy = false;
        for (self.panes.items) |p| {
            if (p.copy_view != null or p.copy_offset > 0) { in_copy = true; break; }
        }
        if (!in_copy) self.copy_input = .{};
        self.copy_mode = in_copy;
        self.got_snapshot = true;
        try self.drawAll();
    }
};

fn termSize() struct { cols: u16, rows: u16 } {
    if (pty.getWinsize(0)) |ws| {
        if (ws.col > 1 and ws.row > 1) return .{ .cols = ws.col, .rows = ws.row - 1 };
    }
    return .{ .cols = 80, .rows = 23 };
}

fn flushPaste(cl: *Client, alloc: std.mem.Allocator, fd: i32) void {
    const payload = cl.paste_buf.items;
    if (cl.search_mode) {
        for (payload) |b| { if (b >= 0x20 and b != 0x7f) leInsert(&cl.search_query, &cl.search_cursor, alloc, b); }
        if (cl.search_query.items.len > 0) sendSearch(alloc, fd, cl.searchDirBits(), cl.search_query.items) catch {};
        cl.drawAll() catch {};
    } else if (cl.rename_mode) {
        for (payload) |b| { if (b >= 0x20 and b != 0x7f) leInsert(&cl.rename_query, &cl.rename_cursor, alloc, b); }
        cl.drawAll() catch {};
    } else if (cl.command_mode) {
        for (payload) |b| { if (b >= 0x20 and b != 0x7f) cl.cmdInsert(alloc, b); }
        cl.drawAll() catch {};
    } else if (cl.menu == null and !cl.help_mode and !cl.confirm_mode and !cl.copy_mode and !cl.pane_pick_mode) {
        cl.prefix = false; // a paste cancels a pending prefix
        cl.prefix_repeat = false;
        if (cl.readonly) {
            // readonly: do not forward input
        } else {
            const want_bracket = if (cl.activePane()) |ap| ap.bracketed_paste else false;
            if (want_bracket) {
                var stack = std.heap.stackFallback(4096, alloc);
                const a = stack.get();
                var buf = std.ArrayList(u8).empty;
                defer buf.deinit(a);
                buf.appendSlice(a, "\x1b[200~") catch return;
                buf.appendSlice(a, payload) catch return;
                buf.appendSlice(a, "\x1b[201~") catch return;
                sendFrame(alloc, fd, .input, buf.items) catch {};
            } else {
                sendFrame(alloc, fd, .input, payload) catch {};
            }
        }
    }
    cl.paste_buf.clearRetainingCapacity();
    cl.paste_capturing = false;
    cl.paste_state = 0;
}

const max_paste = protocol.max_frame - 64; // anything more could not be sent as one input frame

fn filterPaste(cl: *Client, alloc: std.mem.Allocator, fd: i32, chunk: []const u8, out: *std.ArrayList(u8)) void {
    // Detect ESC[200~ ... ESC[201~. State: 0 normal,1 esc,2 [,3 2,4 0,5 0(start),6 ~
    for (chunk) |byte| {
        if (cl.paste_capturing) {
            if (cl.paste_buf.items.len < max_paste) cl.paste_buf.append(alloc, byte) catch {};
            std.mem.copyForwards(u8, cl.paste_tail[0..5], cl.paste_tail[1..6]);
            cl.paste_tail[5] = byte;
            if (std.mem.eql(u8, &cl.paste_tail, "\x1b[201~")) {
                if (std.mem.endsWith(u8, cl.paste_buf.items, "\x1b[201~")) cl.paste_buf.shrinkRetainingCapacity(cl.paste_buf.items.len - 6);
                flushPaste(cl, alloc, fd);
            }
            continue;
        }
        switch (cl.paste_state) {
            0 => if (byte == 0x1b) { cl.paste_state = 1; } else { out.append(alloc, byte) catch {}; },
            1 => if (byte == '[') { cl.paste_state = 2; } else { out.append(alloc, 0x1b) catch {}; out.append(alloc, byte) catch {}; cl.paste_state = 0; },
            2 => if (byte == '2') { cl.paste_state = 3; } else { out.appendSlice(alloc, "\x1b[") catch {}; out.append(alloc, byte) catch {}; cl.paste_state = 0; },
            3 => if (byte == '0') { cl.paste_state = 4; } else { out.appendSlice(alloc, "\x1b[2") catch {}; out.append(alloc, byte) catch {}; cl.paste_state = 0; },
            4 => if (byte == '0') { cl.paste_state = 5; } else { out.appendSlice(alloc, "\x1b[20") catch {}; out.append(alloc, byte) catch {}; cl.paste_state = 0; },
            5 => if (byte == '~') {
                cl.paste_capturing = true;
                cl.paste_state = 0;
                cl.paste_tail = [_]u8{0} ** 6;
                cl.paste_buf.clearRetainingCapacity();
            } else { out.appendSlice(alloc, "\x1b[200") catch {}; out.append(alloc, byte) catch {}; cl.paste_state = 0; },
            else => { out.append(alloc, byte) catch {}; cl.paste_state = 0; },
        }
    }
    // Flush only a lone ESC (state 1). States 2-5 may be a split paste marker;
    // keep them pending so the next read can complete/cancel the sequence.
    if (!cl.paste_capturing and cl.paste_state == 1) {
        out.append(alloc, 0x1b) catch {};
        cl.paste_state = 0;
    }
}

pub const SshTarget = struct {
    user: ?[]const u8 = null,
    host: []const u8 = "",
    port: ?u16 = null,
};

pub fn parseSshTarget(s: []const u8) ?SshTarget {
    if (!std.mem.startsWith(u8, s, "ssh://")) return null;
    const rest = s["ssh://".len..];
    if (rest.len == 0) return null;
    var user: ?[]const u8 = null;
    var hostport = rest;
    if (std.mem.indexOfScalar(u8, rest, '@')) |at| {
        user = rest[0..at];
        hostport = rest[at + 1 ..];
        if (user.?.len == 0) return null;
    }
    if (hostport.len == 0) return null;
    var host = hostport;
    var port: ?u16 = null;
    if (std.mem.lastIndexOfScalar(u8, hostport, ':')) |colon| {
        if (std.mem.indexOfScalar(u8, hostport, ']') == null) {
            const ps = hostport[colon + 1 ..];
            if (ps.len > 0) {
                port = std.fmt.parseInt(u16, ps, 10) catch return null;
                host = hostport[0..colon];
            }
        }
    }
    if (host.len == 0) return null;
    return .{ .user = user, .host = host, .port = port };
}

test "parseSshTarget parses ssh:// targets" {
    const t = parseSshTarget("ssh://alice@example.com:2222").?;
    try std.testing.expectEqualStrings("alice", t.user.?);
    try std.testing.expectEqualStrings("example.com", t.host);
    try std.testing.expectEqual(@as(u16, 2222), t.port.?);
    const t2 = parseSshTarget("ssh://myhost").?;
    try std.testing.expect(t2.user == null);
    try std.testing.expectEqualStrings("myhost", t2.host);
    try std.testing.expect(t2.port == null);
    try std.testing.expect(parseSshTarget("not-ssh://x") == null);
    try std.testing.expect(parseSshTarget("ssh://") == null);
}

pub fn runAttach(io: std.Io, alloc: std.mem.Allocator, sock_path: []const u8, name: []const u8, cfg: config.Config, env: *const std.process.Environ.Map, detach_others: bool, readonly: bool, switch_to: *?[]u8) !u8 {
    return runAttachWithDir(io, alloc, sock_path, name, "", cfg, env, detach_others, readonly, switch_to);
}

pub fn runAttachWithDir(io: std.Io, alloc: std.mem.Allocator, sock_path: []const u8, name: []const u8, dir: []const u8, cfg: config.Config, env: *const std.process.Environ.Map, detach_others: bool, readonly: bool, switch_to: *?[]u8) !u8 {
    switch_to.* = null;
    try ensureServer(alloc, sock_path);
    const fd = try pty.connectUnix(sock_path);
    defer pty.closeFd(fd);
    const client_env = try collectClientEnv(alloc, env);
    defer if (client_env) |ce| if (ce.len > 0) alloc.free(ce);
    const sz = termSize();
    try sendHello(alloc, fd, .{ .mode = .attach, .cmd = .none, .cols = sz.cols, .rows = sz.rows, .name = name, .dir = dir, .detach_others = detach_others, .readonly = readonly, .copy_on_select = cfg.copy_on_select, .border_style = cfg.border_style, .env = client_env });

    var pipefds: [2]c_int = .{ -1, -1 };
    if (pipe(&pipefds) != 0) return error.PipeFailed;
    defer {
        pty.closeFd(pipefds[0]);
        pty.closeFd(pipefds[1]);
    }
    installSignals(pipefds[1]);
    const raw = makeRaw();
    defer if (raw) restoreTermios();
    // Mouse reporting from the outer terminal; restored on every exit path.
    if (cfg.mouse) pty.writeAllRaw(1, "\x1b[?1000h\x1b[?1002h\x1b[?1006h") catch {};
    defer if (cfg.mouse) pty.writeAllRaw(1, "\x1b[?1000l\x1b[?1002l\x1b[?1003l\x1b[?1006l") catch {};
    // Bracketed paste from outer terminal so pane apps (nvim etc.) keep formatting.
    pty.writeAllRaw(1, "\x1b[?2004h") catch {};
    defer pty.writeAllRaw(1, "\x1b[?2004l") catch {};
    // Kitty keyboard protocol (disambiguate flag, pushed so we pop on exit):
    // Esc/Enter/Tab/modified keys arrive unambiguously, see decodeOuterKeys.
    var outer_kitty = true;
    pty.writeAllRaw(1, "\x1b[=1u") catch {
        outer_kitty = false;
    };
    defer if (outer_kitty) pty.writeAllRaw(1, "\x1b[<u") catch {};
    // Drop kitty image placements so they don't outlive the client.
    defer if (outerKittyImages()) pty.writeAllRaw(1, "\x1b_Ga=d,d=A\x1b\\") catch {};

    var cl = Client{ .alloc = alloc, .name = try alloc.dupe(u8, ""), .prefix_byte = cfg.prefix, .mouse = cfg.mouse, .base_index = cfg.base_index, .theme = cfg.theme, .pane_border_status = cfg.pane_border_status, .status_top = cfg.status_position == 1, .status_left = cfg.status_left, .status_right = cfg.status_right, .status_interval = cfg.status_interval, .visual_bell = cfg.visual_bell, .accessible = cfg.accessible, .binds = cfg.binds, .root_binds = cfg.root_binds, .copy_binds = cfg.copy_binds };
    cl.readonly = readonly;
    defer {
        for (cl.panes.items) |p| { if (p.title.len > 0) alloc.free(p.title); p.grid.deinit(); }
        cl.panes.deinit(alloc);
        for (cl.win_names.items) |n| alloc.free(n);
        cl.win_names.deinit(alloc);
        cl.win_flags.deinit(alloc);
        if (cl.name.len > 0) alloc.free(cl.name);
        if (cl.cwd.len > 0) alloc.free(cl.cwd);
        if (cl.early_err) |e| alloc.free(e);
        cl.clearMenu();
        cl.menu_owned_items.deinit(alloc);
        cl.menu_owned_labels.deinit(alloc);
        cl.menu_filter.deinit(alloc);
        cl.search_query.deinit(alloc);
        for (cl.search_history.items) |h| alloc.free(h);
        cl.search_history.deinit(alloc);
        cl.rename_query.deinit(alloc);
        cl.command_query.deinit(alloc);
        for (cl.command_history.items) |h| alloc.free(h);
        cl.command_history.deinit(alloc);
        cl.last_command.deinit(alloc);
        cl.hist_query.deinit(alloc);
        cl.hist_saved.deinit(alloc);
        cl.paste_buf.deinit(alloc);
        cl.mouse_carry.deinit(alloc);
        cl.kitty_carry.deinit(alloc);
        cl.draw_buf.deinit(alloc);
        for (cl.status_cmds.items) |e| { alloc.free(e.cmd); alloc.free(e.out); }
        cl.status_cmds.deinit(alloc);
    }
    var inbuf = std.ArrayList(u8).empty;
    defer inbuf.deinit(alloc);
    var resp_buf = std.ArrayList(u8).empty;
    defer resp_buf.deinit(alloc);
    var readbuf: [65536]u8 = undefined;
    var stdinbuf: [8192]u8 = undefined;
    var exit_msg: ?[]const u8 = null;
    defer if (exit_msg) |m| alloc.free(m); // "" is a no-op in Allocator.free
    cl.refreshStatusCmds(io);

    outer: while (exit_msg == null) {
        var pfds = [_]std.posix.pollfd{
            .{ .fd = 0, .events = std.posix.POLL.IN, .revents = 0 },
            .{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 },
            .{ .fd = pipefds[0], .events = std.posix.POLL.IN, .revents = 0 },
        };
        var timeout_ms: i32 = if (cl.status_interval == 0) -1 else @as(i32, @min(cl.status_interval, @as(u16, 3600))) * 1000;
        if (cl.prefix and cl.prefix_repeat) timeout_ms = if (timeout_ms < 0) 500 else @min(timeout_ms, 500);
        const prc = std.posix.poll(&pfds, timeout_ms) catch continue;
        if (prc == 0) {
            if (cl.prefix and cl.prefix_repeat) { cl.prefix = false; cl.prefix_repeat = false; }
            if (cl.status_interval != 0) cl.refreshStatusCmds(io);
            if (cl.got_snapshot) {
                cl.drawAll() catch {};
                sendFrame(alloc, fd, .ping, "") catch {};
            }
            continue;
        }
        // WINCH
        if (pfds[2].revents & std.posix.POLL.IN != 0) {
            var b: [64]u8 = undefined;
            _ = pty.readFd(pipefds[0], &b) catch {};
            const ns = termSize();
            var rp: [4]u8 = undefined;
            std.mem.writeInt(u16, rp[0..2], ns.cols, .little);
            std.mem.writeInt(u16, rp[2..4], ns.rows, .little);
            sendFrame(alloc, fd, .resize, &rp) catch {};
        }
        // stdin -> keymap
        if (pfds[0].revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR | std.posix.POLL.NVAL) != 0) {
            const n = pty.readFd(0, &stdinbuf) catch 0;
            if (n == 0) {
                // stdin EOF (headless): detach cleanly instead of spinning
                sendFrame(alloc, fd, .detach, "") catch {};
                break;
            }
            var combined = std.ArrayList(u8).empty;
            defer combined.deinit(alloc);
            if (cl.mouse_carry.items.len > 0) {
                combined.appendSlice(alloc, cl.mouse_carry.items) catch {};
                cl.mouse_carry.clearRetainingCapacity();
            }
            combined.appendSlice(alloc, stdinbuf[0..n]) catch {};
            var paste_filtered = std.ArrayList(u8).empty;
            defer paste_filtered.deinit(alloc);
            filterPaste(&cl, alloc, fd, combined.items, &paste_filtered);
            const inbytes = paste_filtered.items;
            // Mouse reports are terminal events, not keys: strip them from the
            // chunk (in place) before the copy/prefix machines see the bytes.
            var keptbuf: [stdinbuf.len + 64]u8 = undefined; // + a carried mouse prefix
            var kept: usize = 0;
            var mi: usize = 0;
            while (mi < inbytes.len) {
                if (!cl.mouse) {
                    if (kept < keptbuf.len) { keptbuf[kept] = inbytes[mi]; kept += 1; }
                    mi += 1;
                    continue;
                }
                if (parseMouseAt(inbytes[mi..])) |m| {
                    if (cl.menu != null) {
                        // Menu owns all mouse input while open.
                        if (m.ev.kind == mouse_motion or m.ev.kind == mouse_drag) {
                            if (cl.menuItemAt(m.ev.x, m.ev.y)) |idx| {
                                if (cl.menu) |*menu| menu.selected = idx;
                                cl.drawAll() catch {};
                            }
                        } else if (m.ev.kind == mouse_press) {
                            if (cl.menuItemAt(m.ev.x, m.ev.y)) |idx| {
                                if (cl.menu) |*menu| menu.selected = idx;
                                if (cl.menu_kind == .sessions) {
                                    if (cl.menu) |menu| {
                                        if (idx < menu.items.len) {
                                            const full = menu.items[idx].label;
                                            const target = full[0 .. std.mem.indexOfScalar(u8, full, '\t') orelse full.len];
                                            if (!std.mem.eql(u8, target, cl.name)) {
                                                switch_to.* = try alloc.dupe(u8, target);
                                            }
                                        }
                                    }
                                    cl.clearMenu();
                                    if (switch_to.* != null) {
                                        sendFrame(alloc, fd, .detach, "") catch {};
                                        exit_msg = "";
                                        break :outer;
                                    }
                                    cl.drawAll() catch {};
                                } else if (cl.menu_kind == .windows) {
                                    if (cl.menu) |menu| {
                                        if (idx < menu.items.len) {
                                            if (windowIndexFromLabel(menu.items[idx].label, cl.base_index)) |wn| {
                                                var p: [3]u8 = undefined;
                                                p[0] = @intFromEnum(protocol.Action.select_window);
                                                std.mem.writeInt(u16, p[1..3], wn, .little);
                                                sendFrame(alloc, fd, .action, &p) catch {};
                                            }
                                        }
                                    }
                                    cl.clearMenu();
                                    cl.drawAll() catch {};
                                } else if (cl.menu_kind == .window_tab) {
                                    const win_idx = cl.menu_window;
                                    cl.clearMenu();
                                    if (idx == 2) {
                                        var p: [3]u8 = undefined;
                                        p[0] = @intFromEnum(protocol.Action.select_window);
                                        std.mem.writeInt(u16, p[1..3], win_idx, .little);
                                        sendFrame(alloc, fd, .action, &p) catch {};
                                        const one = [_]u8{@intFromEnum(protocol.Action.kill_window)};
                                        sendFrame(alloc, fd, .action, &one) catch {};
                                    } else if (idx == 1) {
                                        const one = [_]u8{@intFromEnum(protocol.Action.new_window)};
                                        sendFrame(alloc, fd, .action, &one) catch {};
                                    } else if (idx == 0) {
                                        cl.rename_mode = true;
                                        cl.rename_win = win_idx;
                                        cl.rename_query.clearRetainingCapacity();
                                        if (win_idx < cl.win_names.items.len) {
                                            cl.rename_query.appendSlice(alloc, cl.win_names.items[win_idx]) catch {};
                                        }
                                        cl.rename_cursor = cl.rename_query.items.len;
                                    }
                                    cl.drawAll() catch {};
                                } else if (cl.menu_kind == .buffers) {
                                    if (cl.menu) |menu| {
                                        if (idx < menu.items.len) {
                                            const label = menu.items[idx].label;
                                            const colon = std.mem.indexOfScalar(u8, label, ':') orelse label.len;
                                            const bn = std.fmt.parseInt(u8, label[0..colon], 10) catch 0;
                                            const pb = [_]u8{ @intFromEnum(protocol.Action.paste_buffer_n), bn };
                                            sendFrame(alloc, fd, .action, &pb) catch {};
                                        }
                                    }
                                    cl.clearMenu();
                                    cl.drawAll() catch {};
                                } else if (cl.menu) |*menu| {
                                    if (resolveMenuItem(menu, idx)) |res| {
                                        cl.clearMenu();
                                        switch (res) {
                                            .action => |act| {
                                                const one = [_]u8{@intFromEnum(act)};
                                                sendFrame(alloc, fd, .action, &one) catch {};
                                                if (act == .copy_mode) {
                                                    cl.copy_mode = true;
                                                    cl.copy_input = .{};
                                                }
                                            },
                                            .detach => {
                                                sendFrame(alloc, fd, .detach, "") catch {};
                                                exit_msg = "";
                                                break :outer;
                                            },
                                        }
                                        cl.drawAll() catch {};
                                    } else {
                                        cl.clearMenu();
                                        cl.drawAll() catch {};
                                    }
                                }
                            } else {
                                cl.clearMenu();
                                cl.drawAll() catch {};
                            }
                        } else if (m.ev.kind == mouse_wheel_up or m.ev.kind == mouse_wheel_down) {
                            cl.clearMenu();
                            cl.drawAll() catch {};
                        }
                        // releases/others: ignored while menu open
                    } else {
                        // Click on session name in status row opens session picker.
                        const name_end: u16 = @intCast(@min(cl.name.len + 1, @as(usize, std.math.maxInt(u16))));
                        // Compute "+" tab position (must match drawStatus layout).
                        var plus_x: u16 = @intCast(@min(cl.statusLeftWidth(), @as(usize, std.math.maxInt(u16))));
                        const tab_first = cl.tabStart(plus_x);
                        var wi: u16 = 0;
                        while (wi < cl.win_count) : (wi += 1) {
                            var tbuf: [96]u8 = undefined;
                            const wname: []const u8 = if (wi < cl.win_names.items.len and cl.win_names.items[wi].len > 0) cl.win_names.items[wi] else "";
                            const flag: u8 = if (wi < cl.win_flags.items.len) cl.win_flags.items[wi] else 0;
                            const mark: []const u8 = if (flag & protocol.WindowFlags.bell != 0) "!" else if (flag & protocol.WindowFlags.activity != 0) "#" else "";
                            const zmark: []const u8 = if (flag & protocol.WindowFlags.zoomed != 0) "Z" else "";
                            const smark: []const u8 = if (flag & protocol.WindowFlags.sync != 0) "S" else "";
                            const rmark: []const u8 = if (flag & protocol.WindowFlags.remain_failed != 0) "X" else if (flag & protocol.WindowFlags.remain != 0) "R" else "";
                            const wnum = wi + cl.base_index;
                            const t = if (wname.len > 0)
                                (std.fmt.bufPrint(&tbuf, " {d}:{s}{s}{s}{s}{s} ", .{ wnum, wname, mark, zmark, smark, rmark }) catch " ? ")
                            else
                                (std.fmt.bufPrint(&tbuf, " {d}{s}{s}{s}{s} ", .{ wnum, mark, zmark, smark, rmark }) catch " ? ");
                            if (wi >= tab_first) plus_x +|= @intCast(@min(t.len, @as(usize, std.math.maxInt(u16))));
                        }
                        const on_status = m.ev.y == (if (cl.status_top) @as(u16, 0) else cl.rows);
                        const hit_tab = if (on_status) cl.hitWindowTab(m.ev.x, m.ev.y) else null;
                        if (m.ev.kind == mouse_press and hit_tab == null) cl.last_tab_click = null;
                        if (m.ev.kind == mouse_release) cl.drag_tab_from = null;
                        if (m.ev.kind == mouse_press and on_status and m.ev.x >= 1 and m.ev.x <= name_end) {
                            cl.openSessionMenu(io, env, sock_path, m.ev.x, m.ev.y) catch {};
                            cl.drawAll() catch {};
                        } else if ((m.ev.kind == mouse_press or m.ev.kind == mouse_drag) and m.ev.button == 0 and hit_tab != null) {
                            // left click/drag on window tab => activate; a second click renames
                            var renamed = false;
                            if (m.ev.kind == mouse_drag and cl.drag_tab_from != null and cl.drag_tab_from.? != hit_tab.?) {
                                var pd: [5]u8 = undefined;
                                pd[0] = @intFromEnum(protocol.Action.swap_window);
                                std.mem.writeInt(u16, pd[1..3], cl.drag_tab_from.?, .little);
                                std.mem.writeInt(u16, pd[3..5], hit_tab.?, .little);
                                sendFrame(alloc, fd, .action, &pd) catch {};
                                cl.drag_tab_from = hit_tab.?;
                            }
                            if (m.ev.kind == mouse_press) {
                                cl.drag_tab_from = hit_tab.?;
                                if (cl.last_tab_click != null and cl.last_tab_click.? == hit_tab.?) {
                                    cl.last_tab_click = null;
                                    cl.rename_mode = true;
                                    cl.rename_win = hit_tab.?;
                                    cl.rename_query.clearRetainingCapacity();
                                    if (hit_tab.? < cl.win_names.items.len) cl.rename_query.appendSlice(alloc, cl.win_names.items[hit_tab.?]) catch {};
                                    cl.rename_cursor = cl.rename_query.items.len;
                                    cl.drawAll() catch {};
                                    renamed = true;
                                } else {
                                    cl.last_tab_click = hit_tab.?;
                                }
                            }
                            if (!renamed) {
                                var p: [3]u8 = undefined;
                                p[0] = @intFromEnum(protocol.Action.select_window);
                                std.mem.writeInt(u16, p[1..3], hit_tab.?, .little);
                                sendFrame(alloc, fd, .action, &p) catch {};
                            }
                        } else if (m.ev.kind == mouse_press and m.ev.button == 1 and hit_tab != null) {
                            // middle click on window tab => close
                            var p: [3]u8 = undefined;
                            p[0] = @intFromEnum(protocol.Action.select_window);
                            std.mem.writeInt(u16, p[1..3], hit_tab.?, .little);
                            sendFrame(alloc, fd, .action, &p) catch {};
                            const one = [_]u8{@intFromEnum(protocol.Action.kill_window)};
                            sendFrame(alloc, fd, .action, &one) catch {};
                        } else if (m.ev.kind == mouse_press and m.ev.button == 2 and hit_tab != null) {
                            // right click on window tab => menu
                            cl.openWindowTabMenu(hit_tab.?, m.ev.x, m.ev.y) catch {};
                            cl.drawAll() catch {};
                        } else if (m.ev.kind == mouse_press and m.ev.button == 2 and on_status) {
                            cl.clearMenu();
                            cl.menu = .{ .items = &menu_items, .selected = 0, .x = m.ev.x, .y = m.ev.y };
                            cl.menu_input = .{};
                            cl.menu_kind = .actions;
                            cl.drawAll() catch {};
                        } else if (m.ev.kind == mouse_press and m.ev.button == 1 and on_status) {
                            const one = [_]u8{@intFromEnum(protocol.Action.new_window)};
                            sendFrame(alloc, fd, .action, &one) catch {};
                        } else if (m.ev.kind == mouse_press and m.ev.button == 0 and on_status and m.ev.x >= plus_x and m.ev.x < plus_x +| 4) {
                            const one = [_]u8{@intFromEnum(protocol.Action.new_window)};
                            sendFrame(alloc, fd, .action, &one) catch {};
                        } else if (on_status and (m.ev.kind == mouse_wheel_up or m.ev.kind == mouse_wheel_down) and m.ev.x >= plus_x -| 4 and m.ev.x < plus_x) {
                            if (m.ev.kind == mouse_wheel_up) cl.tab_scroll -|= 1 else cl.tab_scroll +|= 1;
                            cl.drawAll() catch {};
                        } else if (on_status and (m.ev.kind == mouse_wheel_up or m.ev.kind == mouse_wheel_down) and m.ev.x >= 1 and m.ev.x <= name_end) {
                            // wheel over the session name cycles sessions
                            const sraw: []const u8 = queryCommand(alloc, sock_path, .list_sessions, "") catch "";
                            defer alloc.free(sraw);
                            var names: [64][]const u8 = undefined;
                            var nn: usize = 0;
                            var nit = std.mem.splitScalar(u8, sraw, '\n');
                            while (nit.next()) |ln| {
                                if (ln.len == 0) continue;
                                const colon = std.mem.indexOf(u8, ln, ":") orelse ln.len;
                                if (colon > 0 and nn < names.len) {
                                    names[nn] = ln[0..colon];
                                    nn += 1;
                                }
                            }
                            if (nn > 1) {
                                var cur: usize = 0;
                                for (names[0..nn], 0..) |nm, k| {
                                    if (std.mem.eql(u8, nm, cl.name)) {
                                        cur = k;
                                        break;
                                    }
                                }
                                const next = if (m.ev.kind == mouse_wheel_up) (cur + nn - 1) % nn else (cur + 1) % nn;
                                if (next != cur) {
                                    switch_to.* = try alloc.dupe(u8, names[next]);
                                    sendFrame(alloc, fd, .detach, "") catch {};
                                    exit_msg = "";
                                    break :outer;
                                }
                            }
                        } else if (on_status and (m.ev.kind == mouse_wheel_up or m.ev.kind == mouse_wheel_down)) {
                            const act: protocol.Action = if (m.ev.kind == mouse_wheel_up) .prev_window else .next_window;
                            const one = [_]u8{@intFromEnum(act)};
                            sendFrame(alloc, fd, .action, &one) catch {};
                        } else if (!on_status) {
                            var opened = false;
                            if (m.ev.kind == mouse_press and m.ev.button == 0 and (m.ev.mods & protocol.MouseMods.ctrl) != 0) {
                                if (cl.linkAt(m.ev.x, m.ev.y)) |uri| {
                                    openUri(io, uri);
                                    opened = true;
                                }
                            }
                            if (!opened) {
                                var ev = m.ev;
                                if (cl.status_top) ev.y -|= 1;
                                try sendMouse(alloc, fd, ev);
                            }
                        }
                    }
                    mi += m.len;
                } else if (isIncompleteMouse(inbytes[mi..])) {
                    cl.mouse_carry.appendSlice(alloc, inbytes[mi..]) catch {};
                    break;
                } else {
                    if (kept < keptbuf.len) { keptbuf[kept] = inbytes[mi]; kept += 1; }
                    mi += 1;
                }
            }
            // Undo the outer terminal's kitty CSI-u encoding before the
            // byte-based prefix/copy/prompt machines see the keys. When the pane
            // requested kitty keyboard, keep raw CSI-u so Ctrl+I/Tab etc stay distinct.
            var keybuf: []const u8 = keptbuf[0..kept];
            var ktmp = std.ArrayList(u8).empty; // holds kitty_carry + this read when decoding
            defer ktmp.deinit(alloc);
            if (outer_kitty) {
                const pane_kitty = if (cl.activePane()) |ap| ap.kitty_flags != 0 else false;
                const local_mode = cl.copy_mode or cl.search_mode or cl.command_mode or cl.rename_mode or cl.pane_pick_mode or cl.hint_mode or cl.hist_search or cl.menu != null or cl.prefix;
                var kb: []u8 = keptbuf[0..kept];
                if (cl.kitty_carry.items.len > 0) {
                    ktmp.appendSlice(alloc, cl.kitty_carry.items) catch {};
                    ktmp.appendSlice(alloc, kb) catch {};
                    cl.kitty_carry.clearRetainingCapacity();
                    kb = ktmp.items;
                }
                if (!(pane_kitty and !local_mode)) {
                    const dec = decodeOuterKeys(kb);
                    kept = dec.n;
                    if (dec.tail > 0) cl.kitty_carry.appendSlice(alloc, kb[dec.n..][0..dec.tail]) catch {};
                    keybuf = kb[0..kept];
                } else {
                    // Pane wants raw kitty sequences, but climux must still intercept
                    // its prefix (otherwise kitty-enabled fullscreen apps break prefix).
                    var probe: [128]u8 = undefined;
                    const plen = @min(kb.len, probe.len);
                    @memcpy(probe[0..plen], kb[0..plen]);
                    const pdec = decodeOuterKeys(probe[0..plen]);
                    if (pdec.n == 1 and pdec.tail == 0 and (probe[0] == cl.prefix_byte or isUnambiguousCtrl(probe[0]))) {
                        kb[0] = probe[0];
                        kept = 1;
                        keybuf = kb[0..1];
                    } else {
                        keybuf = kb;
                        kept = kb.len;
                    }
                }
            }
            var fwd = std.ArrayList(u8).empty;
            defer fwd.deinit(alloc);
            var actions = std.ArrayList(u8).empty;
            defer actions.deinit(alloc);
            var ki: usize = 0;
            while (ki < kept) : (ki += 1) {
                const byte = keybuf[ki];
                if (cl.rename_mode) {
                    if (cl.rename_esc == 1) {
                        cl.rename_esc = if (byte == '[') 2 else 0;
                        if (cl.rename_esc == 0) { cl.rename_mode = false; cl.drawAll() catch {}; }
                        continue;
                    }
                    if (cl.rename_esc == 2) {
                        cl.rename_esc = 0;
                        switch (byte) {
                            'C' => { cl.rename_cursor = nextCp(cl.rename_query.items, cl.rename_cursor); cl.drawAll() catch {}; },
                            'D' => { cl.rename_cursor = prevCp(cl.rename_query.items, cl.rename_cursor); cl.drawAll() catch {}; },
                            'H' => { cl.rename_cursor = 0; cl.drawAll() catch {}; },
                            'F' => { cl.rename_cursor = cl.rename_query.items.len; cl.drawAll() catch {}; },
                            else => { cl.rename_mode = false; cl.drawAll() catch {}; },
                        }
                        continue;
                    }
                    switch (byte) {
                        0x1b => { cl.rename_esc = 1; },
                        0x03, 0x07 => {
                            cl.rename_mode = false;
                            cl.drawAll() catch {};
                        },
                        0x04 => { // Ctrl-D: delete at cursor, or cancel when empty
                            if (cl.rename_query.items.len == 0) {
                                cl.rename_mode = false;
                            } else {
                                leDeleteAt(&cl.rename_query, &cl.rename_cursor);
                            }
                            cl.drawAll() catch {};
                        },
                        '\r', '\n' => {
                            var p = std.ArrayList(u8).empty;
                            defer p.deinit(alloc);
                            p.append(alloc, @intFromEnum(protocol.Action.rename_window)) catch {};
                            var b2: [2]u8 = undefined;
                            std.mem.writeInt(u16, &b2, cl.rename_win, .little);
                            p.appendSlice(alloc, &b2) catch {};
                            p.appendSlice(alloc, cl.rename_query.items) catch {};
                            sendFrame(alloc, fd, .action, p.items) catch {};
                            cl.rename_mode = false;
                            cl.drawAll() catch {};
                        },
                        0x01 => { // Ctrl-A home
                            cl.rename_cursor = 0;
                            cl.drawAll() catch {};
                        },
                        0x05 => { // Ctrl-E end
                            cl.rename_cursor = cl.rename_query.items.len;
                            cl.drawAll() catch {};
                        },
                        0x15 => { // Ctrl-U clear
                            if (cl.rename_query.items.len > 0) {
                                cl.rename_query.clearRetainingCapacity();
                                cl.rename_cursor = 0;
                                cl.drawAll() catch {};
                            }
                        },
                        0x17 => { // Ctrl-W delete word
                            if (cl.rename_query.items.len > 0) {
                                leDeleteWord(&cl.rename_query, &cl.rename_cursor);
                                cl.drawAll() catch {};
                            }
                        },
                        0x0e => { // Ctrl-N clear
                            if (cl.rename_query.items.len > 0) {
                                cl.rename_query.clearRetainingCapacity();
                                cl.rename_cursor = 0;
                                cl.drawAll() catch {};
                            }
                        },
                        0x0c => { cl.drawAll() catch {}; },
                        0x7f, 0x08 => {
                            if (cl.rename_cursor > 0) {
                                leBackspace(&cl.rename_query, &cl.rename_cursor);
                                cl.drawAll() catch {};
                            }
                        },
                        else => {
                            if (byte >= 0x20 and byte < 0x7f) {
                                leInsert(&cl.rename_query, &cl.rename_cursor, alloc, byte);
                                cl.drawAll() catch {};
                            }
                        },
                    }
                    continue;
                }
                if (cl.command_mode) {
                    if (cl.command_esc == 1) { // after ESC: Up/Down are ESC [ A/B
                        cl.command_esc = if (byte == '[') 2 else 0;
                        if (cl.command_esc == 0) { cl.command_mode = false; cl.drawAll() catch {}; }
                        continue;
                    }
                    if (cl.command_esc == 2) {
                        cl.command_esc = 0;
                        switch (byte) {
                            'A', 'B' => { if (cl.recallCommand(alloc, byte == 'A')) cl.drawAll() catch {}; },
                            'C' => { cl.command_cursor = nextCp(cl.command_query.items, cl.command_cursor); cl.drawAll() catch {}; },
                            'D' => { cl.command_cursor = prevCp(cl.command_query.items, cl.command_cursor); cl.drawAll() catch {}; },
                            'H' => { cl.command_cursor = 0; cl.drawAll() catch {}; },
                            'F' => { cl.command_cursor = cl.command_query.items.len; cl.drawAll() catch {}; },
                            else => { cl.command_mode = false; cl.drawAll() catch {}; },
                        }
                        continue;
                    }
                    if (cl.hist_search) {
                        if (byte == 0x12) { // Ctrl-R again: older match
                            cl.hist_idx += 1;
                            cl.histSearchStep(alloc);
                            cl.drawAll() catch {};
                            continue;
                        } else if (byte == 0x7f or byte == 0x08) {
                            if (cl.hist_query.items.len > 0) {
                                const np = prevCp(cl.hist_query.items, cl.hist_query.items.len);
                                cl.hist_query.shrinkRetainingCapacity(np);
                                cl.histSearchRestart(alloc);
                            }
                            cl.drawAll() catch {};
                            continue;
                        } else if (byte >= 0x20 and byte < 0x7f) {
                            cl.hist_query.append(alloc, byte) catch {};
                            cl.histSearchRestart(alloc);
                            cl.drawAll() catch {};
                            continue;
                        } else if (byte == 0x1b) {
                            cl.histSearchCancel(alloc); // then fall through to normal ESC handling
                        } else if (byte == '\r' or byte == '\n') {
                            cl.hist_search = false; // accept the match and submit it
                        } else {
                            cl.hist_search = false; // accept the match, handle the key normally
                        }
                    }
                    switch (byte) {
                        0x1b => { cl.command_esc = 1; },
                        0x03, 0x07 => {
                            cl.command_mode = false;
                            cl.hist_search = false;
                            cl.drawAll() catch {};
                        },
                        0x04 => { // Ctrl-D: delete at cursor, or cancel when empty
                            if (cl.command_query.items.len == 0) {
                                cl.command_mode = false;
                                cl.hist_search = false;
                            } else {
                                cl.cmdDeleteAt();
                            }
                            cl.drawAll() catch {};
                        },
                        '\r', '\n' => {
                            const line = cl.command_query.items;
                            if (line.len == 0) {
                                cl.command_mode = false;
                                cl.hist_search = false;
                                cl.drawAll() catch {};
                                continue;
                            }
                            cl.last_command.clearRetainingCapacity();
                            cl.last_command.appendSlice(alloc, line) catch {};
                            cl.pushCommandHistory(alloc, line);
                            cl.command_mode = false;
                            if (std.mem.eql(u8, line, "refresh") or std.mem.eql(u8, line, "redraw") or std.mem.eql(u8, line, "refresh-client")) {
                                cl.drawAll() catch {};
                                continue;
                            }
                            if (std.mem.eql(u8, line, "copy") or std.mem.eql(u8, line, "copy-mode")) {
                                try actions.append(alloc, @intFromEnum(protocol.Action.copy_mode));
                                cl.copy_mode = true;
                                cl.copy_input = .{};
                                cl.drawAll() catch {};
                                continue;
                            }
                            if (std.mem.eql(u8, line, "display-panes") or std.mem.eql(u8, line, "displayp") or std.mem.eql(u8, line, "choose-pane") or std.mem.eql(u8, line, "list-panes") or std.mem.eql(u8, line, "lsp")) {
                                cl.pane_pick_mode = true;
                                cl.drawAll() catch {};
                                continue;
                            }
                            if (std.mem.eql(u8, line, "choose-session") or std.mem.eql(u8, line, "choose-tree") or std.mem.eql(u8, line, "sessions") or std.mem.eql(u8, line, "list-sessions") or std.mem.eql(u8, line, "ls")) {
                                cl.openSessionMenu(io, env, sock_path, 1, cl.rows) catch {};
                                cl.drawAll() catch {};
                                continue;
                            }
                            if (std.mem.eql(u8, line, "choose-window") or std.mem.eql(u8, line, "choosew")) {
                                cl.openWindowMenu(1, cl.rows) catch {};
                                cl.drawAll() catch {};
                                continue;
                            }
                            const cmd_res = execCommandLine(alloc, &cl, io, fd, sock_path, line) catch ExecResult.none;
                            if (cmd_res == .detach) {
                                if (fwd.items.len > 0) try sendFrame(alloc, fd, .input, fwd.items);
                                sendFrame(alloc, fd, .detach, "") catch {};
                                exit_msg = "";
                                break :outer;
                            }
                            cl.drawAll() catch {};
                        },

                        0x01 => { // Ctrl-A home
                            cl.command_cursor = 0;
                            cl.drawAll() catch {};
                        },
                        0x05 => { // Ctrl-E end
                            cl.command_cursor = cl.command_query.items.len;
                            cl.drawAll() catch {};
                        },
                        0x0b => { // Ctrl-K kill to end
                            cl.cmdKillToEnd();
                            cl.drawAll() catch {};
                        },
                        0x15 => { // Ctrl-U clear
                            if (cl.command_query.items.len > 0) {
                                cl.command_query.clearRetainingCapacity();
                                cl.command_cursor = 0;
                                cl.drawAll() catch {};
                            }
                        },
                        0x17 => { // Ctrl-W delete word
                            if (cl.command_query.items.len > 0) {
                                cl.cmdDeleteWord();
                                cl.drawAll() catch {};
                            }
                        },
                        '\t' => { // complete the first word
                            if (std.mem.indexOfScalar(u8, cl.command_query.items, ' ') == null) {
                                var done = std.ArrayList(u8).empty;
                                defer done.deinit(alloc);
                                if (completeCommand(&done, alloc, cl.command_query.items)) {
                                    cl.command_query.clearRetainingCapacity();
                                    cl.command_query.appendSlice(alloc, done.items) catch {};
                                    cl.command_cursor = cl.command_query.items.len;
                                }
                                cl.drawAll() catch {};
                            }
                        },
                        0x10 => { // Ctrl-P older command
                            if (cl.recallCommand(alloc, true)) cl.drawAll() catch {};
                        },
                        0x12 => { // Ctrl-R reverse history search
                            if (cl.command_history.items.len > 0) {
                                if (!cl.hist_search) {
                                    cl.hist_saved.clearRetainingCapacity();
                                    cl.hist_saved.appendSlice(alloc, cl.command_query.items) catch {};
                                    cl.hist_query.clearRetainingCapacity();
                                    cl.hist_idx = 0;
                                    cl.hist_search = true;
                                } else {
                                    cl.hist_idx += 1;
                                }
                                cl.histSearchStep(alloc);
                                cl.drawAll() catch {};
                            }
                        },
                        0x0e => { // Ctrl-N newer command, else clear the line
                            if (!cl.recallCommand(alloc, false) and cl.command_query.items.len > 0) {
                                cl.command_query.clearRetainingCapacity();
                                cl.command_cursor = 0;
                            }
                            cl.drawAll() catch {};
                        },
                        0x0c => { cl.drawAll() catch {}; },
                        0x7f, 0x08 => {
                            if (cl.command_cursor > 0) {
                                cl.cmdBackspace();
                                cl.drawAll() catch {};
                            }
                        },
                        else => {
                            if (byte >= 0x20 and byte < 0x7f) {
                                cl.cmdInsert(alloc, byte);
                                cl.drawAll() catch {};
                            }
                        },
                    }
                    continue;
                }
                if (cl.help_mode) {
                    switch (byte) {
                        'j', 0x0e, 'f', ' ' => cl.help_off = @min(cl.help_off + 1, help_lines.len - 1),
                        'k', 0x10, 'b' => cl.help_off -|= 1,
                        'g' => cl.help_off = 0,
                        'G' => cl.help_off = help_lines.len - 1,
                        else => {
                            cl.help_mode = false;
                            cl.help_off = 0;
                        },
                    }
                    cl.drawAll() catch {};
                    continue;
                }
                if (cl.confirm_mode) {
                    cl.confirm_mode = false;
                    if (byte == 'y' or byte == 'Y') {
                        const one = [_]u8{@intFromEnum(cl.confirm_action)};
                        sendFrame(alloc, fd, .action, &one) catch {};
                    }
                    cl.drawAll() catch {};
                    continue;
                }
                if (cl.hint_mode) {
                    if (byte == 0x1b or byte == 0x03 or byte == 0x07) {
                        cl.clearHints();
                        cl.drawAll() catch {};
                        continue;
                    }
                    if (byte == 0x7f or byte == 0x08) {
                        if (cl.hint_filter_len > 0) cl.hint_filter_len -= 1;
                        cl.drawAll() catch {};
                        continue;
                    }
                    if (byte >= 'a' and byte <= 'z' and cl.hint_filter_len < cl.hint_filter.len) {
                        cl.hint_filter[cl.hint_filter_len] = byte;
                        cl.hint_filter_len += 1;
                        var found: ?usize = null;
                        var ambig = false;
                        var i: usize = 0;
                        while (i < cl.hint_matches.items.len) : (i += 1) {
                            var lbuf: [2]u8 = undefined;
                            const lab = Client.hintLabel(i, &lbuf);
                            if (std.mem.eql(u8, lab, cl.hint_filter[0..cl.hint_filter_len])) {
                                if (found == null) found = i else { ambig = true; break; }
                            } else if (std.mem.startsWith(u8, lab, cl.hint_filter[0..cl.hint_filter_len])) ambig = true;
                        }
                        if (found != null and !ambig) {
                            const txt = cl.hint_matches.items[found.?].text;
                            if (std.mem.startsWith(u8, txt, "http://") or std.mem.startsWith(u8, txt, "https://") or std.mem.startsWith(u8, txt, "mailto:")) openUri(io, txt);
                            writeClipboard(io, alloc, txt) catch {};
                            cl.clearHints();
                            cl.drawAll() catch {};
                        } else {
                            var any = false;
                            i = 0;
                            while (i < cl.hint_matches.items.len) : (i += 1) {
                                var lbuf: [2]u8 = undefined;
                                const lab = Client.hintLabel(i, &lbuf);
                                if (std.mem.startsWith(u8, lab, cl.hint_filter[0..cl.hint_filter_len])) { any = true; break; }
                            }
                            if (!any and cl.hint_filter_len > 0) cl.hint_filter_len -= 1;
                            cl.drawAll() catch {};
                        }
                        continue;
                    }
                    continue;
                }
                if (cl.pane_pick_mode) {
                    if (byte == 0x1b or byte == 0x03 or byte == 0x07 or byte == 'q' or (byte == 0x04 and cl.pane_pick_len == 0)) {
                        cl.pane_pick_mode = false;
                        cl.pane_pick_val = 0; cl.pane_pick_len = 0; cl.pane_pick_qlen = 0;
                        cl.drawAll() catch {};
                        continue;
                    }
                    if ((byte == 0x7f or byte == 0x08) and cl.pane_pick_qlen > 0) {
                        cl.pane_pick_qlen -= 1;
                        cl.drawAll() catch {};
                        continue;
                    }
                    if ((byte == 0x7f or byte == 0x08) and cl.pane_pick_len > 0) {
                        cl.pane_pick_val /= 10;
                        cl.pane_pick_len -= 1;
                        cl.drawAll() catch {};
                        continue;
                    }
                    if (byte == 0x15 and (cl.pane_pick_len > 0 or cl.pane_pick_qlen > 0)) { // Ctrl-U clear
                        cl.pane_pick_val = 0;
                        cl.pane_pick_len = 0;
                        cl.pane_pick_qlen = 0;
                        cl.drawAll() catch {};
                        continue;
                    }
                    if (byte >= '0' and byte <= '9' and cl.pane_pick_len < 6) {
                        cl.pane_pick_val = cl.pane_pick_val * 10 + (byte - '0');
                        cl.pane_pick_len += 1;
                        var exact = false;
                        var ambig = false;
                        var vbuf: [8]u8 = undefined;
                        const vs = std.fmt.bufPrint(&vbuf, "{d}", .{cl.pane_pick_val}) catch "";
                        for (cl.panes.items) |p| {
                            var pbuf: [8]u8 = undefined;
                            const ps = std.fmt.bufPrint(&pbuf, "{d}", .{p.id}) catch continue;
                            if (std.mem.eql(u8, ps, vs)) exact = true
                            else if (ps.len > vs.len and std.mem.startsWith(u8, ps, vs)) ambig = true;
                        }
                        if (exact and !ambig) {
                            for (cl.panes.items) |p| {
                                if (p.id == cl.pane_pick_val) {
                                    var pb = [_]u8{ @intFromEnum(protocol.Action.select_pane), 0, 0, 0, 0 };
                                    std.mem.writeInt(u32, pb[1..5], p.id, .little);
                                    sendFrame(alloc, fd, .action, &pb) catch {};
                                    break;
                                }
                            }
                            cl.pane_pick_mode = false;
                            cl.pane_pick_val = 0; cl.pane_pick_len = 0; cl.pane_pick_qlen = 0;
                        }
                        cl.drawAll() catch {};
                        continue;
                    }
                    if ((byte == '\r' or byte == '\n') and (cl.pane_pick_len > 0 or cl.pane_pick_qlen > 0)) {
                        var chosen: ?u32 = if (cl.pane_pick_len > 0) cl.pane_pick_val else null;
                        if (cl.pane_pick_qlen > 0) {
                            const q = cl.pane_pick_buf[0..cl.pane_pick_qlen];
                            for (cl.panes.items) |p| {
                                if (containsIgnoreCase(p.title, q)) {
                                    chosen = p.id;
                                    break;
                                }
                            }
                        }
                        if (chosen) |cid| {
                            for (cl.panes.items) |p| {
                                if (p.id == cid) {
                                    var pb = [_]u8{ @intFromEnum(protocol.Action.select_pane), 0, 0, 0, 0 };
                                    std.mem.writeInt(u32, pb[1..5], p.id, .little);
                                    sendFrame(alloc, fd, .action, &pb) catch {};
                                    break;
                                }
                            }
                        }
                        cl.pane_pick_mode = false;
                        cl.pane_pick_val = 0; cl.pane_pick_len = 0; cl.pane_pick_qlen = 0;
                        cl.drawAll() catch {};
                        continue;
                    }
                    if (byte >= 0x20 and byte < 0x7f and cl.pane_pick_qlen < cl.pane_pick_buf.len) {
                        cl.pane_pick_buf[cl.pane_pick_qlen] = byte;
                        cl.pane_pick_qlen += 1;
                        cl.drawAll() catch {};
                        continue;
                    }
                    // unknown key: ignore
                    continue;
                }
                if (cl.search_mode) {
                    if (cl.search_esc == 1) { // after ESC: Up/Down are ESC [ A/B
                        cl.search_esc = if (byte == '[') 2 else 0;
                        if (cl.search_esc == 0) { cl.search_mode = false; cl.drawAll() catch {}; }
                        continue;
                    }
                    if (cl.search_esc == 2) {
                        cl.search_esc = 0;
                        switch (byte) {
                            'A', 'B' => {
                                if (cl.recallSearch(alloc, byte == 'A')) {
                                    if (cl.search_query.items.len > 0) sendSearch(alloc, fd, cl.searchDirBits(), cl.search_query.items) catch {} else { cl.search_active = false; cl.search_matches = 0; }
                                    cl.drawAll() catch {};
                                }
                            },
                            'C' => { cl.search_cursor = nextCp(cl.search_query.items, cl.search_cursor); cl.drawAll() catch {}; },
                            'D' => { cl.search_cursor = prevCp(cl.search_query.items, cl.search_cursor); cl.drawAll() catch {}; },
                            'H' => { cl.search_cursor = 0; cl.drawAll() catch {}; },
                            'F' => { cl.search_cursor = cl.search_query.items.len; cl.drawAll() catch {}; },
                            else => { cl.search_mode = false; cl.drawAll() catch {}; },
                        }
                        continue;
                    }
                    if (cl.hist_search) {
                        if (byte == 0x12) { // Ctrl-R again: older match
                            cl.hist_idx += 1;
                            cl.searchHistStep(alloc);
                            if (cl.search_query.items.len > 0) sendSearch(alloc, fd, cl.searchDirBits(), cl.search_query.items) catch {} else { cl.search_active = false; cl.search_matches = 0; }
                            cl.drawAll() catch {};
                            continue;
                        } else if (byte == 0x7f or byte == 0x08) {
                            if (cl.hist_query.items.len > 0) {
                                const np = prevCp(cl.hist_query.items, cl.hist_query.items.len);
                                cl.hist_query.shrinkRetainingCapacity(np);
                                cl.hist_idx = 0;
                                cl.searchHistStep(alloc);
                            }
                            if (cl.search_query.items.len > 0) sendSearch(alloc, fd, cl.searchDirBits(), cl.search_query.items) catch {} else { cl.search_active = false; cl.search_matches = 0; }
                            cl.drawAll() catch {};
                            continue;
                        } else if (byte >= 0x20 and byte < 0x7f) {
                            cl.hist_query.append(alloc, byte) catch {};
                            cl.hist_idx = 0;
                            cl.searchHistStep(alloc);
                            if (cl.search_query.items.len > 0) sendSearch(alloc, fd, cl.searchDirBits(), cl.search_query.items) catch {} else { cl.search_active = false; cl.search_matches = 0; }
                            cl.drawAll() catch {};
                            continue;
                        } else if (byte == 0x1b) {
                            cl.searchHistCancel(alloc);
                            if (cl.search_query.items.len > 0) sendSearch(alloc, fd, cl.searchDirBits(), cl.search_query.items) catch {} else { cl.search_active = false; cl.search_matches = 0; }
                        } else {
                            cl.hist_search = false; // accept the match and handle the key normally
                        }
                    }
                    switch (byte) {
                        0x1b => { cl.search_esc = 1; },
                        0x03, 0x07 => {
                            cl.search_mode = false;
                            cl.hist_search = false;
                            cl.drawAll() catch {};
                        },
                        0x04 => { // Ctrl-D: delete at cursor, or cancel when empty
                            if (cl.search_query.items.len == 0) {
                                cl.search_mode = false;
                            } else {
                                leDeleteAt(&cl.search_query, &cl.search_cursor);
                                if (cl.search_query.items.len > 0) sendSearch(alloc, fd, cl.searchDirBits(), cl.search_query.items) catch {} else { cl.search_active = false; cl.search_matches = 0; }
                            }
                            cl.drawAll() catch {};
                        },
                        '\r', '\n' => {
                            if (cl.search_query.items.len > 0) {
                                cl.pushSearchHistory(alloc);
                                sendSearch(alloc, fd, cl.searchDirBits(), cl.search_query.items) catch {};
                                cl.copy_mode = true;
                                cl.copy_input = .{};
                            }
                            cl.search_mode = false;
                            cl.hist_search = false;
                            cl.drawAll() catch {};
                        },
                        0x01 => { // Ctrl-A home
                            cl.search_cursor = 0;
                            cl.drawAll() catch {};
                        },
                        0x05 => { // Ctrl-E end
                            cl.search_cursor = cl.search_query.items.len;
                            cl.drawAll() catch {};
                        },
                        0x15 => { // Ctrl-U clear
                            if (cl.search_query.items.len > 0) {
                                cl.search_query.clearRetainingCapacity();
                                cl.search_cursor = 0;
                                cl.search_active = false;
                                cl.search_matches = 0;
                                cl.drawAll() catch {};
                            }
                        },
                        0x17 => { // Ctrl-W delete word
                            if (cl.search_query.items.len > 0) {
                                leDeleteWord(&cl.search_query, &cl.search_cursor);
                                if (cl.search_query.items.len > 0) sendSearch(alloc, fd, cl.searchDirBits(), cl.search_query.items) catch {} else { cl.search_active = false; cl.search_matches = 0; }
                                cl.drawAll() catch {};
                            }
                        },
                        0x0e => { // Ctrl-N clear
                            if (cl.search_query.items.len > 0) {
                                cl.search_query.clearRetainingCapacity();
                                cl.search_cursor = 0;
                                cl.drawAll() catch {};
                            }
                        },
                        0x12 => { // Ctrl-R reverse history search
                            if (cl.search_history.items.len > 0) {
                                cl.hist_saved.clearRetainingCapacity();
                                cl.hist_saved.appendSlice(alloc, cl.search_query.items) catch {};
                                cl.hist_query.clearRetainingCapacity();
                                cl.hist_idx = 0;
                                cl.hist_search = true;
                                cl.searchHistStep(alloc);
                                cl.drawAll() catch {};
                            }
                        },
                        0x0c => { cl.drawAll() catch {}; },
                        0x7f, 0x08 => {
                            if (cl.search_cursor > 0) {
                                leBackspace(&cl.search_query, &cl.search_cursor);
                                if (cl.search_query.items.len > 0) sendSearch(alloc, fd, cl.searchDirBits(), cl.search_query.items) catch {} else { cl.search_active = false; cl.search_matches = 0; }
                                cl.drawAll() catch {};
                            }
                        },
                        else => {
                            if (byte >= 0x20 and byte < 0x7f) {
                                leInsert(&cl.search_query, &cl.search_cursor, alloc, byte);
                                sendSearch(alloc, fd, cl.searchDirBits(), cl.search_query.items) catch {};
                                cl.drawAll() catch {};
                            }
                        },
                    }
                    continue;
                }
                if (cl.menu != null) {
                    if ((cl.menu_kind == .sessions or cl.menu_kind == .windows) and cl.menu_input.state == .normal) { // type to filter, but never mid escape sequence
                        if (byte == 0x7f or byte == 0x08) {
                            if (cl.menu_filter.items.len > 0) {
                                var fi: usize = cl.menu_filter.items.len - 1;
                                while (fi > 0 and (cl.menu_filter.items[fi] & 0xC0) == 0x80) fi -= 1;
                                cl.menu_filter.shrinkRetainingCapacity(fi);
                                cl.filterSessionMenu();
                                cl.drawAll() catch {};
                            }
                            continue;
                        }
                        if (byte >= 0x20 and byte < 0x7f) {
                            cl.menu_filter.append(alloc, byte) catch {};
                            cl.filterSessionMenu();
                            cl.drawAll() catch {};
                            continue;
                        }
                    }
                    if (cl.menu_kind == .windows and byte == 0x18) { // Ctrl-X: kill the selected window
                        if (cl.menu) |menu| {
                            if (menu.selected < menu.items.len) {
                                if (windowIndexFromLabel(menu.items[menu.selected].label, cl.base_index)) |wn| {
                                    var kp: [3]u8 = undefined;
                                    kp[0] = @intFromEnum(protocol.Action.kill_window);
                                    std.mem.writeInt(u16, kp[1..3], wn, .little);
                                    sendFrame(alloc, fd, .action, &kp) catch {};
                                }
                            }
                        }
                        cl.clearMenu();
                        cl.drawAll() catch {};
                        continue;
                    }
                    if (cl.menu_kind == .sessions and byte == 0x10) { // Ctrl-P: pin/unpin selected session
                        if (cl.menu) |menu| {
                            if (menu.selected < menu.items.len) {
                                const label = menu.items[menu.selected].label;
                                const real = if (std.mem.lastIndexOfScalar(u8, label, '\t')) |ix| label[ix + 1 ..] else label;
                                if (real.len > 0) Client.togglePinnedSession(alloc, io, env, real);
                            }
                        }
                        cl.refreshSessionMenu(io, env, sock_path) catch {};
                        cl.drawAll() catch {};
                        continue;
                    }
                    if (cl.menu_input.feed(byte)) |cmd| {
                        switch (cmd) {
                            .up => {
                                if (cl.menu) |*menu| {
                                    const n_items = menu.items.len;
                                    if (n_items > 0) {
                                        if (menu.selected == 0) menu.selected = n_items - 1 else menu.selected -= 1;
                                    }
                                }
                                cl.drawAll() catch {};
                            },
                            .down => {
                                if (cl.menu) |*menu| {
                                    const n_items = menu.items.len;
                                    if (n_items > 0) menu.selected = (menu.selected + 1) % n_items;
                                }
                                cl.drawAll() catch {};
                            },
                            .home => {
                                if (cl.menu) |*menu| menu.selected = 0;
                                cl.drawAll() catch {};
                            },
                            .end => {
                                if (cl.menu) |*menu| {
                                    const n_items = menu.items.len;
                                    if (n_items > 0) menu.selected = n_items - 1;
                                }
                                cl.drawAll() catch {};
                            },
                            .page_up => {
                                if (cl.menu) |*menu| {
                                    const n_items = menu.items.len;
                                    if (n_items > 0) menu.selected = (menu.selected + n_items - (5 % n_items)) % n_items;
                                }
                                cl.drawAll() catch {};
                            },
                            .page_down => {
                                if (cl.menu) |*menu| {
                                    const n_items = menu.items.len;
                                    if (n_items > 0) menu.selected = (menu.selected + 5) % n_items;
                                }
                                cl.drawAll() catch {};
                            },
                            .cancel => {
                                cl.clearMenu();
                                cl.drawAll() catch {};
                            },
                            .activate => {
                                if (cl.menu) |*menu| {
                                    const idx = menu.selected;
                                    if (cl.menu_kind == .sessions) {
                                        if (idx < menu.items.len) {
                                            const label = menu.items[idx].label;
                                            const target = if (std.mem.lastIndexOfScalar(u8, label, '\t')) |ix| label[ix + 1 ..] else label;
                                            if (target.len > 0 and !std.mem.eql(u8, target, cl.name)) {
                                                switch_to.* = try alloc.dupe(u8, target);
                                            }
                                        }
                                        cl.clearMenu();
                                        if (switch_to.* != null) {
                                            if (fwd.items.len > 0) try sendFrame(alloc, fd, .input, fwd.items);
                                            sendFrame(alloc, fd, .detach, "") catch {};
                                            exit_msg = "";
                                            break :outer;
                                        }
                                        cl.drawAll() catch {};
                                    } else if (cl.menu_kind == .windows) {
                                        const lbl = if (idx < menu.items.len) menu.items[idx].label else "";
                                        const wn = windowIndexFromLabel(lbl, cl.base_index);
                                        cl.clearMenu();
                                        if (wn) |widx| {
                                            var p: [3]u8 = undefined;
                                            p[0] = @intFromEnum(protocol.Action.select_window);
                                            std.mem.writeInt(u16, p[1..3], widx, .little);
                                            sendFrame(alloc, fd, .action, &p) catch {};
                                        }
                                        cl.drawAll() catch {};
                                    } else if (cl.menu_kind == .buffers) {
                                        if (idx < menu.items.len) {
                                            const label = menu.items[idx].label;
                                            const colon = std.mem.indexOfScalar(u8, label, ':') orelse label.len;
                                            const bn = std.fmt.parseInt(u8, label[0..colon], 10) catch 0;
                                            const pb = [_]u8{ @intFromEnum(protocol.Action.paste_buffer_n), bn };
                                            sendFrame(alloc, fd, .action, &pb) catch {};
                                        }
                                        cl.clearMenu();
                                        cl.drawAll() catch {};
                                    } else if (cl.menu_kind == .window_tab) {
                                        const win_idx = cl.menu_window;
                                        cl.clearMenu();
                                        if (idx == 2) {
                                            // Close
                                            var p: [3]u8 = undefined;
                                            p[0] = @intFromEnum(protocol.Action.select_window);
                                            std.mem.writeInt(u16, p[1..3], win_idx, .little);
                                            sendFrame(alloc, fd, .action, &p) catch {};
                                            const one = [_]u8{@intFromEnum(protocol.Action.kill_window)};
                                            sendFrame(alloc, fd, .action, &one) catch {};
                                        } else if (idx == 1) {
                                            const one = [_]u8{@intFromEnum(protocol.Action.new_window)};
                                            sendFrame(alloc, fd, .action, &one) catch {};
                                        } else if (idx == 0) {
                                            // Rename
                                            cl.rename_mode = true;
                                            cl.rename_win = win_idx;
                                            cl.rename_query.clearRetainingCapacity();
                                            if (win_idx < cl.win_names.items.len) {
                                                cl.rename_query.appendSlice(alloc, cl.win_names.items[win_idx]) catch {};
                                            }
                                            cl.rename_cursor = cl.rename_query.items.len;
                                        }
                                        cl.drawAll() catch {};
                                    } else if (resolveMenuItem(menu, idx)) |res| {
                                        cl.clearMenu();
                                        switch (res) {
                                            .action => |act| {
                                                try actions.append(alloc, @intFromEnum(act));
                                                if (act == .copy_mode) {
                                                    cl.copy_mode = true;
                                                    cl.copy_input = .{};
                                                }
                                            },
                                            .detach => {
                                                if (fwd.items.len > 0) try sendFrame(alloc, fd, .input, fwd.items);
                                                try sendFrame(alloc, fd, .detach, "");
                                                exit_msg = "";
                                                break :outer;
                                            },
                                        }
                                        cl.drawAll() catch {};
                                    } else {
                                        cl.clearMenu();
                                        cl.drawAll() catch {};
                                    }
                                }
                            },
                        }
                    }
                    continue;
                }
                if (cl.copy_mode) {
                    if (byte == '/' or byte == '?') {
                        cl.search_mode = true; cl.search_cursor = cl.search_query.items.len; cl.hist_search = false;
                        cl.search_reverse = byte == '?';
                        cl.drawAll() catch {};
                        continue;
                    }
                    if ((byte == 'n' or byte == 'N') and cl.search_query.items.len > 0) {
                        sendSearch(alloc, fd, if (byte == 'n') 0 else 1, cl.search_query.items) catch {};
                        continue;
                    }
                    if (byte == 0x0c) { cl.drawAll() catch {}; continue; }
                    if (cl.copy_binds[byte]) |ba| {
                        switch (ba) {
                            .action => |act| {
                                try actions.append(alloc, @intFromEnum(act));
                                if (act == .copy_exit or act == .copy_yank or act == .copy_yank_line or act == .copy_yank_end_of_line) cl.copy_mode = false;
                            },
                            else => {},
                        }
                        continue;
                    }
                    // Copy-mode keys never reach the pane; they become actions.
                    if (cl.copy_input.feed(byte)) |act| {
                        if (act == .copy_search_case_toggle) { // client-local: no server round trip
                            _ = cl.copy_input.takeCount(); // a count does not carry over to the next key
                            cl.search_case = !cl.search_case;
                            cl.drawAll() catch {};
                            continue;
                        }
                        const rep: u32 = takeRepeat(&cl.copy_input, act);
                        for (0..rep) |_| try actions.append(alloc, @intFromEnum(act));
                        if (act == .copy_exit or act == .copy_yank or act == .copy_yank_line or act == .copy_yank_end_of_line) cl.copy_mode = false;
                    }
                    continue;
                }
                if (cl.prefix_seq != 0) {
                    var reprocess = false;
                    switch (cl.prefix_seq) {
                        1 => { // ESC after prefix
                            cl.prefix_param = 0;
                            if (byte == '[') { cl.prefix_seq = 2; }
                            else if (byte == 'O') { cl.prefix_seq = 3; }
                            else { cl.prefix_seq = 0; try fwd.append(alloc, 0x1b); reprocess = true; } // bare ESC/Alt: forward ESC, reprocess
                        },
                        2 => { // CSI
                            if (byte >= '0' and byte <= '9') {
                                cl.prefix_param = cl.prefix_param *| 10 +| (byte - '0');
                            } else if (byte == ';') {
                                cl.prefix_param = 0; // keep last param simple: next digits are modifier
                            } else if (byte >= 0x40 and byte <= 0x7e) {
                                const shift = cl.prefix_param == 2;
                                cl.prefix_seq = 0; cl.prefix_param = 0;
                                const act: ?protocol.Action = switch (byte) {
                                    'A' => if (shift) .resize_up else .focus_up,
                                    'B' => if (shift) .resize_down else .focus_down,
                                    'C' => if (shift) .resize_right else .focus_right,
                                    'D' => if (shift) .resize_left else .focus_left,
                                    else => null,
                                };
                                if (act) |a| {
                                    try actions.append(alloc, @intFromEnum(a));
                                    if (shift) { cl.prefix_repeat = true; } else { cl.prefix = false; cl.prefix_repeat = false; cl.drawAll() catch {}; }
                                } else { cl.prefix = false; cl.prefix_repeat = false; cl.drawAll() catch {}; }
                            } else { cl.prefix_seq = 0; cl.prefix_param = 0; cl.prefix = false; cl.prefix_repeat = false; cl.drawAll() catch {}; }
                        },
                        3 => { // SS3
                            cl.prefix_seq = 0; cl.prefix_param = 0;
                            const act: ?protocol.Action = switch (byte) {
                                'A' => .focus_up,
                                'B' => .focus_down,
                                'C' => .focus_right,
                                'D' => .focus_left,
                                else => null,
                            };
                            if (act) |a| try actions.append(alloc, @intFromEnum(a));
                            cl.prefix = false; cl.prefix_repeat = false; cl.drawAll() catch {};
                        },
                        else => { cl.prefix_seq = 0; cl.prefix_param = 0; },
                    }
                    if (!reprocess) continue;
                }
                if (cl.prefix) {
                    cl.prefix = false;
                    cl.prefix_repeat = false;
                    cl.drawAll() catch {};
                    var keep_prefix = false;
                    if (byte == 0x0c) { // Ctrl-L refresh
                        cl.drawAll() catch {};
                        continue;
                    }
                    if (byte == cl.prefix_byte) {
                        try fwd.append(alloc, byte);
                    } else if (cl.binds[byte]) |ba| {
                        switch (ba) {
                            .detach => {
                                if (fwd.items.len > 0) try sendFrame(alloc, fd, .input, fwd.items);
                                try sendFrame(alloc, fd, .detach, "");
                                exit_msg = "";
                                break :outer;
                            },
                            .search => {
                                cl.search_mode = true; cl.search_cursor = cl.search_query.items.len; cl.hist_search = false;
                                cl.search_reverse = false;
                                cl.drawAll() catch {};
                            },
                            .command => {
                                cl.command_mode = true;
                                cl.command_query.clearRetainingCapacity();
                                cl.command_query.appendSlice(alloc, cl.last_command.items) catch {};
                                cl.command_cursor = cl.command_query.items.len;
                                cl.drawAll() catch {};
                            },
                            .session_menu => {
                                cl.openSessionMenu(io, env, sock_path, 1, cl.rows) catch {};
                                cl.drawAll() catch {};
                            },
                            .pane_pick => {
                                cl.pane_pick_mode = true;
                                cl.drawAll() catch {};
                            },
                            .action => |act| {
                                try actions.append(alloc, @intFromEnum(act));
                                if (act == .copy_mode) {
                                    cl.copy_mode = true;
                                    cl.copy_input = .{};
                                }
                                keep_prefix = switch (act) {
                                    .resize_left, .resize_down, .resize_up, .resize_right => true,
                                    else => false,
                                };
                            },
                        }
                    } else switch (byte) {
                        0x1b => { cl.prefix_seq = 1; cl.prefix = true; cl.prefix_repeat = false; cl.drawAll() catch {}; },
                        'd' => {
                            if (fwd.items.len > 0) try sendFrame(alloc, fd, .input, fwd.items);
                            try sendFrame(alloc, fd, .detach, "");
                            exit_msg = "";
                            break :outer;
                        },
                        '\\' => try actions.append(alloc, @intFromEnum(protocol.Action.split_vertical)),
                        '-' => try actions.append(alloc, @intFromEnum(protocol.Action.split_horizontal)),
                        'h' => try actions.append(alloc, @intFromEnum(protocol.Action.focus_left)),
                        'j' => try actions.append(alloc, @intFromEnum(protocol.Action.focus_down)),
                        'k' => try actions.append(alloc, @intFromEnum(protocol.Action.focus_up)),
                        'l' => try actions.append(alloc, @intFromEnum(protocol.Action.focus_right)),
                        'H' => { try actions.append(alloc, @intFromEnum(protocol.Action.resize_left)); keep_prefix = true; },
                        'J' => { try actions.append(alloc, @intFromEnum(protocol.Action.resize_down)); keep_prefix = true; },
                        'K' => { try actions.append(alloc, @intFromEnum(protocol.Action.resize_up)); keep_prefix = true; },
                        'L' => { try actions.append(alloc, @intFromEnum(protocol.Action.resize_right)); keep_prefix = true; },
                        'c' => try actions.append(alloc, @intFromEnum(protocol.Action.new_window)),
                        'n' => try actions.append(alloc, @intFromEnum(protocol.Action.next_window)),
                        '\t' => try actions.append(alloc, @intFromEnum(protocol.Action.next_window)),
                        'p' => try actions.append(alloc, @intFromEnum(protocol.Action.prev_window)),
                        'x' => { cl.confirm_mode = true; cl.confirm_action = .kill_pane; cl.confirm_msg = "kill pane? (y/n)"; cl.drawAll() catch {}; },
                        '&' => { cl.confirm_mode = true; cl.confirm_action = .kill_window; cl.confirm_msg = "kill window? (y/n)"; cl.drawAll() catch {}; },
                        '!' => try actions.append(alloc, @intFromEnum(protocol.Action.break_pane)),
                        'z' => try actions.append(alloc, @intFromEnum(protocol.Action.zoom_toggle)),
                        ' ' => try actions.append(alloc, @intFromEnum(protocol.Action.layout_next)),
                        'o' => try actions.append(alloc, @intFromEnum(protocol.Action.rotate_panes)),
                        'R' => try actions.append(alloc, @intFromEnum(protocol.Action.respawn_pane)),
                        's' => {
                            cl.openSessionMenu(io, env, sock_path, 1, cl.rows) catch {};
                            cl.drawAll() catch {};
                        },
                        'w' => {
                            cl.openWindowMenu(1, cl.rows) catch {};
                            cl.drawAll() catch {};
                        },
                        'u' => {
                            cl.scanHints();
                            cl.drawAll() catch {};
                        },
                        'b' => try actions.append(alloc, @intFromEnum(protocol.Action.next_attention)),
                        '=' => {
                            Client.openBufferMenuImpl(&cl, sock_path, 1, cl.rows) catch {};
                            cl.drawAll() catch {};
                        },
                        '?' => { cl.help_mode = true; cl.help_off = 0; cl.drawAll() catch {}; },
                        '{' => try actions.append(alloc, @intFromEnum(protocol.Action.swap_pane_up)),
                        '}' => try actions.append(alloc, @intFromEnum(protocol.Action.swap_pane_down)),
                        ';' => try actions.append(alloc, @intFromEnum(protocol.Action.last_pane)),
                        ',' => {
                            cl.rename_mode = true;
                            cl.rename_win = cl.win;
                            cl.rename_query.clearRetainingCapacity();
                            if (cl.win < cl.win_names.items.len) {
                                cl.rename_query.appendSlice(alloc, cl.win_names.items[cl.win]) catch {};
                            }
                            cl.rename_cursor = cl.rename_query.items.len;
                            cl.drawAll() catch {};
                        },
                        '$' => {
                            cl.command_mode = true;
                            cl.command_query.clearRetainingCapacity();
                            cl.command_query.appendSlice(alloc, "rename-session ") catch {};
                            cl.command_query.appendSlice(alloc, cl.name) catch {};
                            cl.command_cursor = cl.command_query.items.len;
                            cl.drawAll() catch {};
                        },
                        '.' => {
                            cl.command_mode = true;
                            cl.command_query.clearRetainingCapacity();
                            cl.command_query.appendSlice(alloc, "move-window -t ") catch {};
                            cl.command_cursor = cl.command_query.items.len;
                            cl.drawAll() catch {};
                        },
                        'q' => {
                            cl.pane_pick_mode = true;
                            cl.pane_pick_val = 0; cl.pane_pick_len = 0;
                            cl.drawAll() catch {};
                        },
                        '[' => {
                            try actions.append(alloc, @intFromEnum(protocol.Action.copy_mode));
                            cl.copy_mode = true;
                            cl.copy_input = .{};
                        },
                        ']' => try actions.append(alloc, @intFromEnum(protocol.Action.paste_buffer)),
                        '/' => {
                            cl.search_mode = true; cl.search_cursor = cl.search_query.items.len; cl.hist_search = false;
                            cl.search_reverse = false;
                            cl.drawAll() catch {};
                        },
                        ':' => {
                            cl.command_mode = true;
                            cl.command_query.clearRetainingCapacity();
                            cl.command_query.appendSlice(alloc, cl.last_command.items) catch {};
                            cl.drawAll() catch {};
                        },
                        '0'...'9' => {
                            const wn: u16 = @intCast(byte - '0');
                            const idx = if (wn >= @as(u16, cl.base_index)) wn - @as(u16, cl.base_index) else wn;
                            var sel: [3]u8 = undefined;
                            sel[0] = @intFromEnum(protocol.Action.select_window);
                            std.mem.writeInt(u16, sel[1..3], idx, .little);
                            try sendFrame(alloc, fd, .action, &sel);
                        },
                        else => try fwd.append(alloc, byte),
                    }
                    if (keep_prefix) { cl.prefix = true; cl.prefix_repeat = true; cl.drawAll() catch {}; }
                } else if (cl.root_binds[byte]) |ba| {
                    switch (ba) {
                        .detach => {
                            if (fwd.items.len > 0) try sendFrame(alloc, fd, .input, fwd.items);
                            try sendFrame(alloc, fd, .detach, "");
                            exit_msg = "";
                            break :outer;
                        },
                        .search => { cl.search_mode = true; cl.search_cursor = cl.search_query.items.len; cl.search_reverse = false; cl.hist_search = false; cl.drawAll() catch {}; },
                        .command => { cl.command_mode = true; cl.command_query.clearRetainingCapacity(); cl.command_query.appendSlice(alloc, cl.last_command.items) catch {}; cl.drawAll() catch {}; },
                        .session_menu => { cl.openSessionMenu(io, env, sock_path, 1, cl.rows) catch {}; cl.drawAll() catch {}; },
                        .pane_pick => { cl.pane_pick_mode = true; cl.pane_pick_val = 0; cl.pane_pick_len = 0; cl.drawAll() catch {}; },
                        .action => |act| {
                            try actions.append(alloc, @intFromEnum(act));
                            if (act == .copy_mode) { cl.copy_mode = true; cl.copy_input = .{}; }
                        },
                    }
                } else if (byte == cl.prefix_byte) {
                    cl.prefix = true;
                    cl.drawAll() catch {};
                } else {
                    const kflags = if (cl.activePane()) |ap| ap.kitty_flags else 0;
                    if (cl.kitty_seq != 0) {
                        // Inside a sequence from the outer terminal: forward raw
                        // so kitty flag 8 never re-encodes its bytes.
                        try fwd.append(alloc, byte);
                        cl.kitty_seq = switch (cl.kitty_seq) {
                            1 => switch (byte) {
                                '[' => 2,
                                'O' => 3,
                                ']' => 4,
                                'P' => 5,
                                else => 0,
                            },
                            2, 3 => if (byte >= 0x40 and byte <= 0x7e) 0 else cl.kitty_seq,
                            4 => switch (byte) {
                                0x07 => 0,
                                0x1b => 6,
                                else => 4,
                            },
                            5 => if (byte == 0x1b) 7 else 5,
                            6 => if (byte == '\\') 0 else 4,
                            7 => if (byte == '\\') 0 else 5,
                            else => 0,
                        };
                    } else if (byte == 0x1b) {
                        if (kittyKey(&fwd, alloc, kflags, byte, if (ki + 1 < kept) keybuf[ki + 1] else null)) {
                            if (ki + 1 < kept) ki += 1; // Alt+key consumed both bytes
                        } else {
                            try fwd.append(alloc, byte);
                            cl.kitty_seq = 1;
                        }
                    } else if (!kittyKey(&fwd, alloc, kflags, byte, null)) {
                        try fwd.append(alloc, byte);
                    }
                }
            }
            if (cl.menu != null) {
                if (cl.menu_input.flush()) |cmd| {
                    if (cmd == .cancel) {
                        cl.clearMenu();
                        cl.drawAll() catch {};
                    }
                }
            }
            if (cl.rename_mode and cl.rename_esc == 1) { // lone ESC at the end of the read
                cl.rename_esc = 0;
                cl.rename_mode = false;
                cl.drawAll() catch {};
            }
            if (cl.command_mode and cl.command_esc == 1) { // lone ESC at the end of the read
                cl.command_esc = 0;
                cl.command_mode = false;
                cl.drawAll() catch {};
            }
            if (cl.search_mode and cl.search_esc == 1) { // lone ESC at the end of the read
                cl.search_esc = 0;
                cl.search_mode = false;
                cl.drawAll() catch {};
            }
            if (cl.copy_mode) {
                // Resolve a trailing lone ESC at the end of this read.
                if (cl.copy_input.flush()) |act| {
                    try actions.append(alloc, @intFromEnum(act));
                    if (act == .copy_exit or act == .copy_yank or act == .copy_yank_line or act == .copy_yank_end_of_line) cl.copy_mode = false;
                }
            }
            if (cl.prefix_seq == 1) { // lone ESC after prefix: forward it
                cl.prefix_seq = 0;
                cl.prefix = false; cl.prefix_repeat = false;
                try fwd.append(alloc, 0x1b);
            }
            if (fwd.items.len > 0) sendFrame(alloc, fd, .input, fwd.items) catch {};
            for (actions.items) |a| {
                const one = [_]u8{a};
                sendFrame(alloc, fd, .action, &one) catch {};
            }
        }
        // socket -> render
        if (pfds[1].revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR) != 0) {
            const nr = pty.readFd(fd, &readbuf) catch {
                if (!cl.got_snapshot and cl.early_err != null) break;
                exit_msg = cl.early_err orelse "";
                break;
            };
            if (nr == 0) {
                exit_msg = cl.early_err orelse "";
                break;
            }
            try inbuf.appendSlice(alloc, readbuf[0..nr]);
            while (try protocol.parseFrame(inbuf.items)) |f| {
                const payload = try alloc.dupe(u8, f.payload);
                defer alloc.free(payload);
                const tag = f.tag;
                const consumed = f.consumed;
                try inbuf.replaceRange(alloc, 0, consumed, &.{});
                if (inbuf.items.len == 0 and inbuf.capacity > 64 * 1024) inbuf.clearAndFree(alloc);
                switch (tag) {
                    .pong => {},
                    .snapshot => cl.applySnapshot(payload) catch {},
                    .pane_output => {
                        if (payload.len >= 4) {
                            const pid = std.mem.readInt(u32, payload[0..4], .little);
                            for (cl.panes.items) |*p| {
                                if (p.id == pid) {
                                    // A copy-mode viewport owns this pane until a live
                                    // snapshot arrives; feeding output would corrupt it.
                                    if (p.copy_offset > 0 or p.copy_view != null) break;
                                    resp_buf.clearRetainingCapacity();
                                    // resp (DSR replies) already written to the PTY by the server; ignore here.
                                    p.grid.feed(payload[4..], &resp_buf) catch {};
                                    if (cl.menu != null) {
                                        cl.drawAll() catch {};
                                    } else {
                                        cl.drawPane(pid) catch {};
                                    }
                                    break;
                                }
                            }
                        }
                    },
                    .err => {
                        if (!cl.got_snapshot) {
                            cl.early_err = try alloc.dupe(u8, payload);
                            exit_msg = "";
                        } else {
                            try pty.writeAllRaw(1, "\x1b[0m");
                        }
                    },
                    .exit => {
                        exit_msg = alloc.dupe(u8, payload) catch "";
                    },
                    .clipboard => writeClipboard(io, alloc, payload) catch {},
                    .bell => {
                        if (cl.visual_bell) {
                            cl.flash = true;
                            cl.drawAll() catch {};
                            pty.sleepMs(80);
                            cl.flash = false;
                            cl.drawAll() catch {};
                        } else pty.writeAllRaw(1, "\x07") catch {};
                    },
                    .reload_config => {
                        const new_cfg = config.read(alloc, io, env);
                        cl.binds = new_cfg.binds;
                        cl.copy_binds = new_cfg.copy_binds;
                        cl.root_binds = new_cfg.root_binds;
                        cl.prefix_byte = new_cfg.prefix;
                        cl.visual_bell = new_cfg.visual_bell;
                        cl.mouse = new_cfg.mouse;
                        cl.theme = new_cfg.theme;
                        cl.pane_border_status = new_cfg.pane_border_status;
                        cl.status_top = new_cfg.status_position == 1;
                        cl.status_left = new_cfg.status_left;
                        cl.status_right = new_cfg.status_right;
                        cl.status_interval = new_cfg.status_interval;
                        cl.base_index = new_cfg.base_index;
                        cl.drawAll() catch {};
                    },
                    else => {},
                }
                if (exit_msg != null) break;
            }
        }
    }
    if (cl.early_err) |e| {
        if (!cl.got_snapshot) {
            std.debug.print("climux: {s}\n", .{e});
            return 1;
        }
    }
    if (exit_msg) |m| {
        if (m.len > 0 and cl.got_snapshot) std.debug.print("\r\nclimux: {s}\r\n", .{m});
    }
    return 0;
}
