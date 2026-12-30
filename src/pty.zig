//! The only file touching raw libc beyond std: forkpty spawn, winsize ioctl,
//! unix-socket calls, fd I/O. Everything poll-based on raw fds (plan §Design).
const std = @import("std");
const c = std.c;
const builtin = @import("builtin");

extern "c" fn forkpty(amaster: *c_int, name: ?[*:0]u8, termp: ?*const std.posix.termios, winp: ?*const std.posix.winsize) c_int;
extern "c" fn execve(path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) c_int;
extern "c" var environ: [*:null]?[*:0]u8;
extern "c" fn getuid() u32;
extern "c" fn sigprocmask(how: c_int, set: ?*const std.posix.sigset_t, old: ?*std.posix.sigset_t) c_int;
extern "c" fn signal(signum: c_int, handler: usize) usize;
extern "c" fn kill(pid: c_int, sig: c_int) c_int;
extern "c" fn getpid() c_int;
extern "c" fn chdir(path: [*:0]const u8) c_int;
extern "c" fn setpgid(pid: c_int, pgid: c_int) c_int;

// socket(2) via libc (fallback route chosen in Phase 0 spike: raw fds poll cleanly)
const AF_UNIX: c_int = 1;
const SOCK_STREAM: c_int = 1;
const un_path_max = @sizeOf(std.posix.sockaddr.un) - @offsetOf(std.posix.sockaddr.un, "path");
const TIOCGWINSZ = std.posix.T.IOCGWINSZ;
const TIOCSWINSZ = std.posix.T.IOCSWINSZ;
extern "c" fn socket(domain: c_int, ty: c_int, protocol: c_int) c_int;
extern "c" fn bind(fd: c_int, addr: *const std.posix.sockaddr.un, len: std.posix.socklen_t) c_int;
extern "c" fn listen(fd: c_int, backlog: c_int) c_int;
extern "c" fn accept(fd: c_int, addr: ?*std.posix.sockaddr.un, len: ?*std.posix.socklen_t) c_int;
extern "c" fn connect(fd: c_int, addr: *const std.posix.sockaddr.un, len: std.posix.socklen_t) c_int;
extern "c" fn chmod(path: [*:0]const u8, mode: u32) c_int;
extern "c" fn umask(mask: c_uint) c_uint;
extern "c" fn pipe(fds: *[2]c_int) c_int;
extern "c" fn getenv(name: [*:0]const u8) ?[*:0]u8;

fn setCloexec(fd: c_int) void {
    _ = std.c.fcntl(fd, @as(c_int, std.posix.F.SETFD), @as(c_int, std.posix.FD_CLOEXEC));
}
fn setNonblock(fd: c_int) void {
    const flags = std.c.fcntl(fd, @as(c_int, std.posix.F.GETFL), @as(c_int, 0));
    if (flags < 0) return;
    var o: std.posix.O = @bitCast(@as(u32, @intCast(flags)));
    o.NONBLOCK = true;
    _ = std.c.fcntl(fd, @as(c_int, std.posix.F.SETFL), @as(c_int, @bitCast(@as(u32, @bitCast(o)))));
}

// std.c.ioctl takes c_int request numbers; truncate wider platform constants.
fn ioctlReq(req: usize) c_int {
    return @bitCast(@as(u32, @truncate(req)));
}

pub fn setWinsize(fd: i32, cols: u16, rows: u16) void {
    var ws = std.posix.winsize{ .row = rows, .col = cols, .xpixel = 0, .ypixel = 0 };
    _ = std.c.ioctl(@intCast(fd), ioctlReq(TIOCSWINSZ), @intFromPtr(&ws));
}
pub fn getWinsize(fd: i32) ?std.posix.winsize {
    var ws = std.posix.winsize{ .row = 0, .col = 0, .xpixel = 0, .ypixel = 0 };
    const rc = std.c.ioctl(@intCast(fd), ioctlReq(TIOCGWINSZ), @intFromPtr(&ws));
    if (rc != 0 or ws.col == 0 or ws.row == 0) return null;
    return ws;
}

pub const Spawned = struct { pid: i32, fd: i32 };

pub const EnvEntry = struct { name: []const u8, value: []const u8, unset: bool = false };

extern "c" fn access(pathname: [*:0]const u8, mode: c_int) c_int;

fn resolveShellPath(alloc: std.mem.Allocator, shell: []const u8) ![:0]u8 {
    if (std.mem.indexOfScalar(u8, shell, '/') != null) return try alloc.dupeZ(u8, shell);
    const path_z = std.c.getenv("PATH") orelse return try alloc.dupeZ(u8, shell);
    const path = std.mem.span(path_z);
    var it = std.mem.tokenizeScalar(u8, path, ':');
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        const cand = try std.fmt.allocPrintSentinel(alloc, "{s}/{s}", .{ dir, shell }, 0);
        if (access(cand.ptr, 1) == 0) return cand; // X_OK
        alloc.free(cand);
    }
    return try alloc.dupeZ(u8, shell);
}

/// forkpty + exec shell. argv/envp/cwd built BEFORE fork; child touches only
/// async-signal-safe calls between fork and exec (plan §Pane spawn).
pub fn spawnPane(alloc: std.mem.Allocator, shell: []const u8, cols: u16, rows: u16, cwd: ?[]const u8, extra_env: []const EnvEntry) !Spawned {
    const shell_z = try resolveShellPath(alloc, shell);
    defer alloc.free(shell_z);
    const cwd_z: ?[:0]u8 = if (cwd) |d| (if (d.len > 0) try alloc.dupeZ(u8, d) else null) else null;
    defer if (cwd_z) |cz| alloc.free(cz);
    // argv: [shell, "-i"? no: interactive shells detect tty; plain argv0 fine]
    const argv = try alloc.alloc(?[*:0]const u8, 2);
    defer alloc.free(argv);
    var owned_env = std.ArrayList([:0]u8).empty;
    defer {
        for (owned_env.items) |x| alloc.free(x);
        owned_env.deinit(alloc);
    }
    argv[0] = shell_z.ptr;
    argv[1] = null;
    // envp: clone environ, set/replace TERM + CLIMUX.
    var env_list = std.ArrayList(?[*:0]const u8).empty;
    defer env_list.deinit(alloc);
    var it: usize = 0;
    var has_term = false;
    var has_climux = false;
    while (environ[it]) |e| : (it += 1) {
        const s: [*:0]const u8 = @ptrCast(e);
        const str = std.mem.span(s);
        if (std.mem.startsWith(u8, str, "TERM=")) { has_term = true; try env_list.append(alloc, "TERM=xterm-256color"); continue; }
        if (std.mem.startsWith(u8, str, "CLIMUX=")) { has_climux = true; try env_list.append(alloc, "CLIMUX=1"); continue; }
        try env_list.append(alloc, s);
    }
    if (!has_term) try env_list.append(alloc, "TERM=xterm-256color");
    if (!has_climux) try env_list.append(alloc, "CLIMUX=1");
    for (extra_env) |e| {
        const prefix = try std.fmt.allocPrint(alloc, "{s}=", .{e.name});
        defer alloc.free(prefix);
        if (e.unset) {
            var i: usize = 0;
            while (i < env_list.items.len) {
                const s: [*:0]const u8 = @ptrCast(env_list.items[i] orelse { i += 1; continue; });
                if (std.mem.startsWith(u8, std.mem.span(s), prefix)) {
                    _ = env_list.orderedRemove(i);
                } else {
                    i += 1;
                }
            }
            continue;
        }
        const entry = try std.fmt.allocPrintSentinel(alloc, "{s}={s}", .{ e.name, e.value }, 0);
        owned_env.append(alloc, entry) catch |e2| {
            alloc.free(entry);
            return e2;
        };
        var replaced = false;
        for (env_list.items) |*itv| {
            const s: [*:0]const u8 = @ptrCast(itv.* orelse continue);
            if (std.mem.startsWith(u8, std.mem.span(s), prefix)) {
                itv.* = entry.ptr;
                replaced = true;
                break;
            }
        }
        if (!replaced) try env_list.append(alloc, entry.ptr);
    }
    try env_list.append(alloc, null);
    const envp = env_list.items;

    var ws = std.posix.winsize{ .row = rows, .col = cols, .xpixel = 0, .ypixel = 0 };
    var master: c_int = -1;
    const pid = forkpty(&master, null, null, &ws);
    if (pid == 0) {
        // async-signal-safe only: unblock all signals, reset SIGPIPE, chdir, exec.
        var empty = std.posix.sigemptyset();
        _ = sigprocmask(std.posix.SIG.UNBLOCK, &empty, null);
        _ = signal(@intFromEnum(std.posix.SIG.PIPE), @intFromPtr(std.posix.SIG.DFL));
        if (cwd_z) |cz| _ = chdir(cz.ptr); // ignore failure; bogus cwd => start in server cwd
        _ = execve(shell_z.ptr, @ptrCast(argv.ptr), @ptrCast(envp.ptr));
        c._exit(127);
    }
    if (pid < 0) return error.ForkFailed;
    setNonblock(master); // input writes must never wedge the server
    return .{ .pid = pid, .fd = master };
}

/// forkpty wrapper for tests that need a child attached to a fresh PTY.
/// Returns `pid == 0, fd == -1` in the child; the parent gets a nonblocking master.
pub fn forkPty(cols: u16, rows: u16) !Spawned {
    var ws = std.posix.winsize{ .row = rows, .col = cols, .xpixel = 0, .ypixel = 0 };
    var master: c_int = -1;
    const pid = forkpty(&master, null, null, &ws);
    if (pid == 0) return .{ .pid = 0, .fd = -1 };
    if (pid < 0) return error.ForkFailed;
    setNonblock(master);
    return .{ .pid = pid, .fd = master };
}

pub fn killPid(pid: i32, sig: i32) void { _ = kill(pid, sig); }

/// Reap a child we own. Best-effort: returns when reaped or on non-EINTR error.
pub fn waitPid(pid: i32) void {
    if (pid <= 0) return;
    var st: c_int = 0;
    while (true) {
        const r = c.waitpid(pid, &st, 0);
        if (r == pid) return;
        if (r < 0) {
            const e = std.c.errno(r);
            if (e == .INTR) continue;
            return;
        }
    }
}

/// Non-blocking reap attempt. Returns true if reaped (or already gone).
pub fn waitPidNoHang(pid: i32) bool {
    if (pid <= 0) return true;
    var st: c_int = 0;
    const r = c.waitpid(pid, &st, c.W.NOHANG);
    if (r == pid) return true;
    if (r < 0) return true;
    return false;
}

extern "c" fn fork() c_int;
pub fn forkProcess() c_int { return fork(); }
pub fn ignoreSigpipe() void { _ = signal(@intFromEnum(std.posix.SIG.PIPE), @intFromPtr(std.posix.SIG.IGN)); }
pub fn envGet(name: [:0]const u8) ?[]const u8 {
    const v = getenv(name.ptr) orelse return null;
    return std.mem.span(v);
}

pub fn socketPath(alloc: std.mem.Allocator) ![]u8 {
    return socketPathNamed(alloc, null, null);
}

/// Resolve socket path. `socket_path` (-S) wins as a full path; `socket_name` (-L)
/// selects `<runtime>/climux-<name>-<uid>.sock`; then CLIMUX_SOCKET; then default.
/// Run /bin/sh -c cmd with timeout and bounded stdout+stderr capture.
pub fn runShellCaptured(alloc: std.mem.Allocator, cmd: []const u8, timeout_ms: u32, max_output: usize) ![]u8 {
    const cmd_z = try alloc.dupeZ(u8, cmd);
    defer alloc.free(cmd_z);
    var fds: [2]c_int = undefined;
    if (c.pipe(&fds) != 0) return error.PipeFailed;
    const read_fd = fds[0];
    const write_fd = fds[1];
    const pid = c.fork();
    if (pid == 0) {
        _ = c.close(read_fd);
        _ = c.dup2(write_fd, 1);
        _ = c.dup2(write_fd, 2);
        if (write_fd > 2) _ = c.close(write_fd);
        _ = setpgid(0, 0);
        const argv = [_:null]?[*:0]const u8{ "/bin/sh", "-c", cmd_z.ptr, null };
        _ = std.c.execve("/bin/sh", @ptrCast(&argv), @ptrCast(std.c.environ));
        std.c._exit(127);
    }
    _ = c.close(write_fd);
    if (pid < 0) {
        _ = c.close(read_fd);
        return error.ForkFailed;
    }
    setNonblock(read_fd);

    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    var buf: [1024]u8 = undefined;
    var waited: u32 = 0;
    var reaped = false;
    while (true) {
        const n = std.c.read(read_fd, &buf, buf.len);
        if (n > 0) {
            const take: usize = @min(@as(usize, @intCast(n)), max_output -| out.items.len);
            if (take > 0) {
                out.appendSlice(alloc, buf[0..take]) catch {};
            } else {
                // cap reached: keep draining to avoid blocking the child, but don't spin
                sleepMs(10);
                waited +|= 10;
            }
            continue;
        }
        if (n == 0) break;
        const e = std.c.errno(n);
        if (e == .INTR) continue;
        if (e != .AGAIN) break;
        var status: c_int = 0;
        const wr = c.waitpid(pid, &status, c.W.NOHANG);
        if (wr == pid) {
            reaped = true;
            while (true) {
                const n2 = std.c.read(read_fd, &buf, buf.len);
                if (n2 <= 0) break;
                const take: usize = @min(@as(usize, @intCast(n2)), max_output -| out.items.len);
                if (take > 0) out.appendSlice(alloc, buf[0..take]) catch {};
            }
            break;
        }
        if (waited >= timeout_ms) {
            killPid(@intCast(-pid), @intCast(@intFromEnum(std.posix.SIG.TERM)));
            sleepMs(100);
            killPid(@intCast(-pid), @intCast(@intFromEnum(std.posix.SIG.KILL)));
            var st2: c_int = 0;
            _ = c.waitpid(pid, &st2, 0);
            reaped = true;
            while (true) {
                const n2 = std.c.read(read_fd, &buf, buf.len);
                if (n2 <= 0) break;
                const take: usize = @min(@as(usize, @intCast(n2)), max_output -| out.items.len);
                if (take > 0) out.appendSlice(alloc, buf[0..take]) catch {};
            }
            break;
        }
        var pfd = [_]std.posix.pollfd{.{ .fd = read_fd, .events = std.posix.POLL.IN, .revents = 0 }};
        const slice: i32 = @intCast(@min(timeout_ms - waited, 20));
        const ready = std.posix.poll(&pfd, slice) catch 0;
        if (ready == 0) waited +|= @as(u32, @intCast(slice));
    }
    _ = c.close(read_fd);
    if (!reaped) {
        var waited2: u32 = 0;
        const grace_ms: u32 = 1000;
        while (waited2 < grace_ms) : (waited2 += 20) {
            var status: c_int = 0;
            const wr = c.waitpid(pid, &status, c.W.NOHANG);
            if (wr == pid) {
                reaped = true;
                break;
            }
            sleepMs(20);
        }
        if (!reaped) {
            killPid(@intCast(-pid), @intCast(@intFromEnum(std.posix.SIG.TERM)));
            sleepMs(100);
            killPid(@intCast(-pid), @intCast(@intFromEnum(std.posix.SIG.KILL)));
            var st2: c_int = 0;
            _ = c.waitpid(pid, &st2, 0);
        }
    }
    return out.toOwnedSlice(alloc);
}

/// Run /bin/sh -c cmd with a timeout. No stdout capture. Returns exit code (or 1).
pub fn runShellStatus(alloc: std.mem.Allocator, cmd: []const u8, timeout_ms: u32) !u8 {
    const cmd_z = try alloc.dupeZ(u8, cmd);
    defer alloc.free(cmd_z);
    const pid = c.fork();
    if (pid == 0) {
        _ = setpgid(0, 0);
        const argv = [_:null]?[*:0]const u8{ "/bin/sh", "-c", cmd_z.ptr, null };
        _ = std.c.execve("/bin/sh", @ptrCast(&argv), @ptrCast(std.c.environ));
        std.c._exit(127);
    }
    if (pid < 0) return error.ForkFailed;
    var waited: u32 = 0;
    while (waited < timeout_ms) {
        var status: c_int = 0;
        const wr = c.waitpid(pid, &status, c.W.NOHANG);
        if (wr == pid) {
            const st: u32 = @bitCast(status);
            if (std.posix.W.IFEXITED(st)) return std.posix.W.EXITSTATUS(st);
            return 1;
        }
        sleepMs(20);
        waited += 20;
    }
    killPid(@intCast(-pid), @intCast(@intFromEnum(std.posix.SIG.TERM)));
    var status: c_int = 0;
    var waited_term: u32 = 0;
    var killed = false;
    while (waited_term < 500) : (waited_term += 20) {
        if (c.waitpid(pid, &status, c.W.NOHANG) == pid) {
            killed = true;
            break;
        }
        sleepMs(20);
    }
    if (!killed) {
        killPid(@intCast(-pid), @intCast(@intFromEnum(std.posix.SIG.KILL)));
        _ = c.waitpid(pid, &status, 0);
    }
    const st: u32 = @bitCast(status);
    if (std.posix.W.IFEXITED(st)) return std.posix.W.EXITSTATUS(st);
    return 1;
}

pub fn socketPathNamed(alloc: std.mem.Allocator, socket_name: ?[]const u8, socket_path: ?[]const u8) ![]u8 {
    const p = try socketPathNamedInner(alloc, socket_name, socket_path);
    errdefer alloc.free(p);
    if (p.len >= un_path_max) return error.SocketPathTooLong; // fail here, not after a doomed server spawn
    return p;
}

fn socketPathNamedInner(alloc: std.mem.Allocator, socket_name: ?[]const u8, socket_path: ?[]const u8) ![]u8 {
    if (socket_path) |p| {
        if (p.len > 0) return alloc.dupe(u8, p);
    }
    const uid = getuid();
    if (socket_name) |name| {
        if (name.len > 0 and validSocketName(name)) {
            if (envGet("XDG_RUNTIME_DIR")) |d| {
                if (d.len > 0) return std.fmt.allocPrint(alloc, "{s}/climux-{s}-{d}.sock", .{ d, name, uid });
            }
            return std.fmt.allocPrint(alloc, "/tmp/climux-{s}-{d}.sock", .{ name, uid });
        }
    }
    if (envGet("CLIMUX_SOCKET")) |p| {
        if (p.len > 0) return alloc.dupe(u8, p);
    }
    if (envGet("XDG_RUNTIME_DIR")) |d| {
        if (d.len > 0) return std.fmt.allocPrint(alloc, "{s}/climux-{d}.sock", .{ d, uid });
    }
    return std.fmt.allocPrint(alloc, "/tmp/climux-{d}.sock", .{uid});
}

pub fn validSocketName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    for (name) |b| {
        if (b == '/' or b == 0 or b < 0x21 or b == 0x7f) return false;
    }
    return true;
}

fn sockaddr(path: []const u8) std.posix.sockaddr.un {
    var sa = std.mem.zeroes(std.posix.sockaddr.un);
    sa.family = @intCast(std.posix.AF.UNIX);
    const n = @min(path.len, sa.path.len - 1);
    @memcpy(sa.path[0..n], path[0..n]);
    if (@hasField(std.posix.sockaddr.un, "len")) sa.len = @intCast(sockLen(path));
    return sa;
}
fn sockLen(path: []const u8) std.posix.socklen_t {
    const n = @min(path.len, un_path_max - 1);
    return @intCast(@offsetOf(std.posix.sockaddr.un, "path") + n + 1);
}

fn openSocket() !c_int {
    const fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return error.SocketFailed;
    setCloexec(fd);
    return fd;
}

pub fn listenUnix(path: []const u8) !i32 {
    if (path.len >= un_path_max) return error.SocketPathTooLong;
    const fd = try openSocket();
    errdefer _ = c.close(fd);
    var sa = sockaddr(path);
    // Private from the instant bind creates it (chmod alone has a race window).
    const old_mask = umask(0o077);
    defer _ = umask(old_mask);
    if (bind(fd, &sa, sockLen(path)) != 0) return error.BindFailed;
    if (listen(fd, 16) != 0) return error.ListenFailed;
    return fd;
}
pub fn chmodSocket(path: []const u8) void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (path.len >= buf.len) return;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    _ = chmod(@ptrCast(&buf), 0o700);
}
pub fn acceptUnix(listener: i32) !i32 {
    var sa: std.posix.sockaddr.un = undefined;
    var len: std.posix.socklen_t = @sizeOf(std.posix.sockaddr.un);
    const fd = accept(listener, &sa, &len);
    if (fd < 0) return error.AcceptFailed;
    setCloexec(fd);
    return fd;
}

extern "c" fn getsockopt(fd: c_int, level: c_int, optname: c_int, optval: *anyopaque, optlen: *std.posix.socklen_t) c_int;

pub fn peerUid(fd: i32) ?u32 {
    switch (builtin.os.tag) {
        .linux => {
            var cred = extern struct { pid: i32, uid: u32, gid: u32 }{ .pid = 0, .uid = 0, .gid = 0 };
            var len: std.posix.socklen_t = @sizeOf(@TypeOf(cred));
            if (getsockopt(fd, std.posix.SOL.SOCKET, 17, @ptrCast(&cred), &len) != 0) return null; // SO_PEERCRED
            return cred.uid;
        },
        else => return null,
    }
}

pub fn peerUidAllowed(fd: i32) bool {
    const uid = peerUid(fd) orelse return true;
    return uid == getuid();
}
pub const SocketState = enum { live, stale, missing, denied, other };

/// Probe a unix socket path without taking ownership. `live` means a listener
/// accepted; `stale` means a socket file exists but no listener (ECONNREFUSED);
/// `missing` means no path; `denied`/`other` are reported but never auto-removed.
pub fn probeSocket(path: []const u8) SocketState {
    if (path.len >= un_path_max) return .other;
    const fd = openSocket() catch return .other;
    var sa = sockaddr(path);
    const rc = connect(fd, &sa, sockLen(path));
    if (rc == 0) {
        _ = c.close(fd);
        return .live;
    }
    const e = std.c.errno(rc);
    _ = c.close(fd);
    return switch (e) {
        .CONNREFUSED => .stale,
        .NOENT, .NOTDIR => .missing,
        .ACCES, .PERM => .denied,
        else => .other,
    };
}

pub fn connectUnix(path: []const u8) !i32 {
    if (path.len >= un_path_max) return error.SocketPathTooLong;
    const fd = try openSocket();
    var sa = sockaddr(path);
    const rc = connect(fd, &sa, sockLen(path));
    if (rc != 0) {
        const e = std.c.errno(rc);
        _ = c.close(fd);
        return switch (e) {
            .CONNREFUSED => error.ConnectionRefused,
            .NOENT, .NOTDIR => error.FileNotFound,
            .ACCES, .PERM => error.PermissionDenied,
            else => error.ConnectFailed,
        };
    }
    return fd;
}

// Platforms without MSG_NOSIGNAL rely on ignoreSigpipe() (see main).
const no_signal: c_int = if (@hasDecl(std.posix.MSG, "NOSIGNAL")) std.posix.MSG.NOSIGNAL else 0;
/// Bound blocking sends so one stalled peer cannot wedge the server forever.
pub fn setSendTimeout(fd: i32, seconds: isize) void {
    const tv = std.posix.timeval{ .sec = seconds, .usec = 0 };
    std.posix.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, std.mem.asBytes(&tv)) catch {};
}
pub fn writeAll(fd: i32, data: []const u8) !void {
    var off: usize = 0;
    while (off < data.len) {
        const n = c.send(fd, data.ptr + off, data.len - off, no_signal);
        if (n < 0) {
            const e = std.c.errno(n);
            if (e == .INTR) continue;
            return error.WriteFailed;
        }
        if (n == 0) return error.WriteFailed;
        off += @intCast(n);
    }
}
pub fn writeAllRaw(fd: i32, data: []const u8) !void {
    var off: usize = 0;
    while (off < data.len) {
        const n = c.write(fd, data.ptr + off, data.len - off);
        if (n < 0) {
            if (std.c.errno(n) == .INTR) continue;
            return error.WriteFailed;
        }
        if (n == 0) return error.WriteFailed;
        off += @intCast(n);
    }
}
/// Returns bytes read (0 = EOF).
pub fn readFd(fd: i32, buf: []u8) !usize {
    while (true) {
        const n = c.read(fd, buf.ptr, buf.len);
        if (n < 0) {
            const e = std.c.errno(n);
            if (e == .INTR) continue;
            if (e == .AGAIN) return error.WouldBlock; // poll said ready but nothing is there
            return error.ReadFailed;
        }
        return @intCast(n);
    }
}
/// Best-effort write to a non-blocking fd: wait up to timeout_ms for room,
/// then drop the rest so a pane that stops reading cannot wedge the server.
/// Returns bytes written (may be less than data.len on timeout/error).
pub fn writeAllWait(fd: i32, data: []const u8, timeout_ms: i32) usize {
    var off: usize = 0;
    while (off < data.len) {
        const n = c.write(fd, data.ptr + off, data.len - off);
        if (n < 0) {
            const e = std.c.errno(n);
            if (e == .INTR) continue;
            if (e != .AGAIN) return off;
            var pfd = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.OUT, .revents = 0 }};
            const ready = std.posix.poll(&pfd, timeout_ms) catch return off;
            if (ready == 0) return off;
            continue;
        }
        if (n == 0) return off;
        off += @intCast(n);
    }
    return off;
}

pub fn unlinkPath(path: []const u8) void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (path.len >= buf.len) return;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    _ = c.unlink(@ptrCast(&buf));
}
pub fn closeFd(fd: i32) void {
    if (fd < 0) return;
    _ = c.close(fd);
}
extern "c" fn _NSGetExecutablePath(buf: [*]u8, bufsize: *u32) c_int;
extern "c" fn sysctl(name: [*]const c_int, namelen: c_uint, oldp: ?*anyopaque, oldlenp: ?*usize, newp: ?*const anyopaque, newlen: usize) c_int;
extern "c" fn proc_name(pid: c_int, buffer: *anyopaque, buffersize: u32) c_int;
extern "c" fn proc_pidinfo(pid: c_int, flavor: c_int, arg: u64, buffer: *anyopaque, buffersize: c_int) c_int;

pub fn selfExePath(buf: []u8) ?[]u8 {
    switch (builtin.os.tag) {
        .linux => {
            const n = c.readlink("/proc/self/exe", buf.ptr, buf.len);
            if (n <= 0 or n >= buf.len) return null;
            return buf[0..@intCast(n)];
        },
        .macos => {
            var size: u32 = @intCast(buf.len);
            if (_NSGetExecutablePath(buf.ptr, &size) != 0) return null;
            const n: usize = @intCast(size);
            if (n == 0 or n > buf.len) return null;
            var z: [4096]u8 = undefined;
            if (n >= z.len) return buf[0..n];
            @memcpy(z[0..n], buf[0..n]);
            z[n] = 0;
            const rn = c.realpath(@ptrCast(&z), buf.ptr);
            if (rn != null) return std.mem.sliceTo(buf[0..buf.len], 0);
            return buf[0..n];
        },
        .freebsd => {
            var mib = [_]c_int{ 1, 14, 12, -1 }; // CTL_KERN, KERN_PROC, KERN_PROC_PATHNAME
            var len: usize = buf.len;
            if (sysctl(&mib, mib.len, buf.ptr, &len, null, 0) != 0 or len == 0) return null;
            const n: usize = if (len > 0 and buf[len - 1] == 0) len - 1 else len;
            if (n > buf.len) return null;
            return buf[0..n];
        },
        else => return null,
    }
}

pub fn readCwd(alloc: std.mem.Allocator, pid: i32) ?[]u8 {
    switch (builtin.os.tag) {
        .linux => {
            var link_buf: [64]u8 = undefined;
            const link = std.fmt.bufPrint(&link_buf, "/proc/{d}/cwd", .{pid}) catch return null;
            var z: [64]u8 = undefined;
            if (link.len >= z.len) return null;
            @memcpy(z[0..link.len], link);
            z[link.len] = 0;
            var out: [4096]u8 = undefined;
            const n = c.readlink(@ptrCast(&z), &out, out.len);
            if (n <= 0) return null;
            return alloc.dupe(u8, out[0..@intCast(n)]) catch null;
        },
        .macos => {
            var raw: [4096]u8 = [_]u8{0} ** 4096;
            const PROC_PIDVNODEPATHINFO: c_int = 9;
            const rc = proc_pidinfo(@intCast(pid), PROC_PIDVNODEPATHINFO, 0, @ptrCast(&raw), @intCast(raw.len));
            if (rc <= 0) return null;
            const limit: usize = @min(@as(usize, @intCast(rc)), raw.len);
            var i: usize = 0;
            while (i + 2 < limit) : (i += 1) {
                if (raw[i] == '/' and (i == 0 or raw[i - 1] == 0)) {
                    const p = std.mem.sliceTo(raw[i..limit], 0);
                    if (p.len > 1) return alloc.dupe(u8, p) catch null;
                }
            }
            return null;
        },
        .freebsd => {
            // Best effort: procfs may be mounted; otherwise fall back to null.
            var link_buf: [64]u8 = undefined;
            const link = std.fmt.bufPrint(&link_buf, "/proc/{d}/cwd", .{pid}) catch return null;
            var z: [64]u8 = undefined;
            if (link.len >= z.len) return null;
            @memcpy(z[0..link.len], link);
            z[link.len] = 0;
            var out: [4096]u8 = undefined;
            const n = c.readlink(@ptrCast(&z), &out, out.len);
            if (n <= 0) return null;
            return alloc.dupe(u8, out[0..@intCast(n)]) catch null;
        },
        else => return null,
    }
}

pub fn readComm(pid: i32, buf: []u8) []const u8 {
    if (pid <= 0) return "";
    switch (builtin.os.tag) {
        .linux => {
            var path_buf: [64]u8 = undefined;
            const path = std.fmt.bufPrint(&path_buf, "/proc/{d}/comm", .{pid}) catch return "";
            var z: [64]u8 = undefined;
            if (path.len >= z.len) return "";
            @memcpy(z[0..path.len], path);
            z[path.len] = 0;
            const fd = std.posix.openatZ(std.posix.AT.FDCWD, @ptrCast(z[0..path.len :0]), .{ .ACCMODE = .RDONLY }, 0) catch return "";
            defer closeFd(fd);
            const n = std.posix.read(fd, buf) catch return "";
            var s: []const u8 = buf[0..n];
            while (s.len > 0 and (s[s.len - 1] == '\n' or s[s.len - 1] == 0)) s = s[0 .. s.len - 1];
            return s;
        },
        .macos => {
            var tmp: [256]u8 = undefined;
            const n = proc_name(@intCast(pid), @ptrCast(&tmp), @intCast(tmp.len));
            if (n <= 0) return "";
            const len: usize = @intCast(@min(@as(c_int, @intCast(buf.len)), n));
            if (len == 0) return "";
            @memcpy(buf[0..len], tmp[0..len]);
            return buf[0..len];
        },
        .freebsd => {
            // kern.proc.pid.<pid> returns struct kinfo_proc; ki_comm is at a
            // stable offset on modern FreeBSD but layout varies. Use sysctl
            // kern.proc.name.<pid> style not available; fall back to procfs.
            var path_buf: [64]u8 = undefined;
            const path = std.fmt.bufPrint(&path_buf, "/proc/{d}/comm", .{pid}) catch return "";
            var z: [64]u8 = undefined;
            if (path.len >= z.len) return "";
            @memcpy(z[0..path.len], path);
            z[path.len] = 0;
            const fd = std.posix.openatZ(std.posix.AT.FDCWD, @ptrCast(z[0..path.len :0]), .{ .ACCMODE = .RDONLY }, 0) catch return "";
            defer closeFd(fd);
            const n = std.posix.read(fd, buf) catch return "";
            var s: []const u8 = buf[0..n];
            while (s.len > 0 and (s[s.len - 1] == '\n' or s[s.len - 1] == 0)) s = s[0 .. s.len - 1];
            return s;
        },
        else => return "",
    }
}
pub fn myPid() i32 { return getpid(); }
pub fn sleepMs(ms: i32) void {
    var fds = [_]std.posix.pollfd{.{ .fd = -1, .events = 0, .revents = 0 }};
    _ = std.posix.poll(&fds, ms) catch {};
}

test "resolveShellPath resolves PATH and preserves absolute paths" {
    const alloc = std.testing.allocator;
    const abs = try resolveShellPath(alloc, "/bin/sh");
    defer alloc.free(abs);
    try std.testing.expectEqualStrings("/bin/sh", abs);

    const rel = try resolveShellPath(alloc, "sh");
    defer alloc.free(rel);
    try std.testing.expect(std.mem.indexOfScalar(u8, rel, '/') != null);
    try std.testing.expect(std.fs.path.isAbsolute(rel));
}

test "selfExePath returns current executable on supported platforms" {
    if (builtin.os.tag != .linux and builtin.os.tag != .macos and builtin.os.tag != .freebsd) return;
    var buf: [4096]u8 = undefined;
    const p = selfExePath(&buf) orelse return error.TestUnexpectedResult;
    try std.testing.expect(p.len > 0);
    try std.testing.expect(std.fs.path.isAbsolute(p));
}

test "phase0 probe: poll listener+pty master, marker, winsize round-trip" {
    // arena: spawnPane retains its argv/envp allocations (leak-tracking test
    // allocator would flag them); arena frees all at scope exit.
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var path_buf: [128]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/tmp/climux-phase0probe-{d}.sock", .{myPid()}) catch unreachable;
    const listener = try listenUnix(path);
    defer closeFd(listener);
    defer unlinkPath(path);

    const sp = try spawnPane(a, "/bin/sh", 97, 31, null, &.{});
    defer closeFd(sp.fd);
    defer {
        killPid(sp.pid, 9);
        var st: c_int = 0;
        _ = c.waitpid(sp.pid, &st, 0);
    }

    // winsize set/get round-trip on the master (criterion :366)
    const ws0_opt = getWinsize(sp.fd);
    try std.testing.expect(ws0_opt != null);
    try std.testing.expectEqual(@as(u16, 97), ws0_opt.?.col);
    try std.testing.expectEqual(@as(u16, 31), ws0_opt.?.row);
    setWinsize(sp.fd, 80, 24);
    const ws1_opt = getWinsize(sp.fd);
    try std.testing.expect(ws1_opt != null);
    try std.testing.expectEqual(@as(u16, 80), ws1_opt.?.col);
    try std.testing.expectEqual(@as(u16, 24), ws1_opt.?.row);

    // marker read from the master (:363) inside ONE poll loop watching both
    // the unix listener and the PTY master (:365)
    try writeAllRaw(sp.fd, "echo PHASE0_MARKER_42\n");
    const client_fd = try connectUnix(path);
    defer closeFd(client_fd);

    var seen_marker = false;
    var seen_listener = false;
    var accepted: i32 = -1;
    defer {
        if (accepted >= 0) closeFd(accepted);
    }
    var acc: [4096]u8 = undefined;
    var acc_len: usize = 0;
    var iter: usize = 0;
    while (iter < 50 and !(seen_marker and seen_listener)) : (iter += 1) {
        var pfds = [_]std.posix.pollfd{
            .{ .fd = listener, .events = std.posix.POLL.IN, .revents = 0 },
            .{ .fd = sp.fd, .events = std.posix.POLL.IN, .revents = 0 },
        };
        const ready = std.posix.poll(&pfds, 100) catch 0;
        if (ready == 0) continue;
        if (pfds[0].revents & std.posix.POLL.IN != 0) {
            seen_listener = true;
            if (accepted < 0) accepted = acceptUnix(listener) catch -1;
        }
        if (pfds[1].revents & std.posix.POLL.IN != 0) {
            var chunk: [512]u8 = undefined;
            const n = readFd(sp.fd, &chunk) catch 0;
            if (n > 0 and acc_len + n <= acc.len) {
                @memcpy(acc[acc_len..][0..n], chunk[0..n]);
                acc_len += n;
            }
            if (std.mem.indexOf(u8, acc[0..acc_len], "PHASE0_MARKER_42") != null) seen_marker = true;
        }
    }
    try std.testing.expect(seen_listener);
    try std.testing.expect(seen_marker);
}

test "socketPathNamed rejects paths that do not fit sun_path" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.SocketPathTooLong, socketPathNamed(a, null, "x" ** 200));
    const p = try socketPathNamed(a, null, "/tmp/x.sock");
    defer a.free(p);
    try std.testing.expectEqualStrings("/tmp/x.sock", p);
}

test "validSocketName" {
    try std.testing.expect(validSocketName("mysock"));
    try std.testing.expect(validSocketName("a-b_c.1"));
    try std.testing.expect(!validSocketName(""));
    try std.testing.expect(!validSocketName("has/slash"));
    try std.testing.expect(!validSocketName("has space"));
}

test "validSocketName edge cases" {
    try std.testing.expect(validSocketName(".."));
    try std.testing.expect(validSocketName("-x"));
    try std.testing.expect(validSocketName(&([_]u8{'a'} ** 64)));
    try std.testing.expect(!validSocketName(&([_]u8{'a'} ** 65)));
    try std.testing.expect(!validSocketName("a\x00b"));
    try std.testing.expect(!validSocketName("a\x7fb"));
}

test "writeAllWait drops the rest when a pipe is full; readFd reports WouldBlock" {
    var fds: [2]c_int = undefined;
    if (pipe(&fds) != 0) return error.SkipZigTest;
    defer _ = c.close(fds[0]);
    defer _ = c.close(fds[1]);
    setNonblock(fds[1]);
    var chunk: [4096]u8 = @splat('x');
    var filled: usize = 0;
    while (true) {
        const n = c.write(fds[1], &chunk, chunk.len);
        if (n <= 0) break;
        filled += @intCast(n);
    }
    try std.testing.expect(filled > 0);
    const wrote = writeAllWait(fds[1], &chunk, 0); // must give up, not block
    try std.testing.expect(wrote < chunk.len);
    setNonblock(fds[0]);
    var drain: [8192]u8 = undefined;
    var got: usize = 0;
    while (true) {
        const n = readFd(fds[0], &drain) catch |e| {
            try std.testing.expectEqual(error.WouldBlock, e);
            break;
        };
        got += n;
    }
    try std.testing.expectEqual(filled, got); // nothing extra was written
}
