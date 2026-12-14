//! The only file touching raw libc beyond std: forkpty spawn, winsize ioctl,
//! unix-socket calls, fd I/O. Everything poll-based on raw fds (plan §Design).
const std = @import("std");
const c = std.c;
const linux = std.os.linux;

extern "c" fn forkpty(amaster: *c_int, name: ?[*:0]u8, termp: ?*const std.posix.termios, winp: ?*const std.posix.winsize) c_int;
extern "c" fn execve(path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) c_int;
extern "c" var environ: [*:null]?[*:0]u8;
extern "c" fn getuid() u32;
extern "c" fn sigprocmask(how: c_int, set: ?*const std.posix.sigset_t, old: ?*std.posix.sigset_t) c_int;
extern "c" fn signal(signum: c_int, handler: usize) usize;
extern "c" fn kill(pid: c_int, sig: c_int) c_int;
extern "c" fn getpid() c_int;
extern "c" fn chdir(path: [*:0]const u8) c_int;

// socket(2) via libc (fallback route chosen in Phase 0 spike: raw fds poll cleanly)
const AF_UNIX: c_int = 1;
const SOCK_STREAM: c_int = 1;
const SOCK_CLOEXEC: c_int = 0o2000000;
extern "c" fn socket(domain: c_int, ty: c_int, protocol: c_int) c_int;
extern "c" fn bind(fd: c_int, addr: *const SockaddrUn, len: u32) c_int;
extern "c" fn listen(fd: c_int, backlog: c_int) c_int;
extern "c" fn accept4(fd: c_int, addr: ?*SockaddrUn, len: ?*u32, flags: c_int) c_int;
extern "c" fn connect(fd: c_int, addr: *const SockaddrUn, len: u32) c_int;
extern "c" fn setsockopt(fd: c_int, level: c_int, optname: c_int, optval: *const anyopaque, optlen: u32) c_int;
extern "c" fn chmod(path: [*:0]const u8, mode: u32) c_int;
extern "c" fn getenv(name: [*:0]const u8) ?[*:0]u8;

const SockaddrUn = extern struct {
    family: u16,
    path: [108]u8,
};

pub const TIOCGWINSZ: u32 = 0x5413;
pub const TIOCSWINSZ: u32 = 0x5414;

pub fn setWinsize(fd: i32, cols: u16, rows: u16) void {
    var ws = std.posix.winsize{ .row = rows, .col = cols, .xpixel = 0, .ypixel = 0 };
    _ = linux.ioctl(@intCast(fd), TIOCSWINSZ, @intFromPtr(&ws));
}
pub fn getWinsize(fd: i32) ?std.posix.winsize {
    var ws = std.posix.winsize{ .row = 0, .col = 0, .xpixel = 0, .ypixel = 0 };
    const rc = linux.ioctl(@intCast(fd), TIOCGWINSZ, @intFromPtr(&ws));
    if (rc != 0 or ws.col == 0 or ws.row == 0) return null;
    return ws;
}

pub const Spawned = struct { pid: i32, fd: i32 };

/// forkpty + exec shell. argv/envp/cwd built BEFORE fork; child touches only
/// async-signal-safe calls between fork and exec (plan §Pane spawn).
pub fn spawnPane(alloc: std.mem.Allocator, shell: []const u8, cols: u16, rows: u16, cwd: ?[]const u8) !Spawned {
    const shell_z = try alloc.dupeZ(u8, shell);
    const cwd_z: ?[:0]u8 = if (cwd) |d| (if (d.len > 0) try alloc.dupeZ(u8, d) else null) else null;
    // argv: [shell, "-i"? no: interactive shells detect tty; plain argv0 fine]
    const argv = try alloc.alloc(?[*:0]const u8, 2);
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
    try env_list.append(alloc, null);
    const envp = env_list.items;

    var ws = std.posix.winsize{ .row = rows, .col = cols, .xpixel = 0, .ypixel = 0 };
    var master: c_int = -1;
    const pid = forkpty(&master, null, null, &ws);
    if (pid == 0) {
        // async-signal-safe only: unblock all signals, reset SIGPIPE, chdir, exec.
        var empty = std.posix.sigemptyset();
        _ = sigprocmask(1, &empty, null); // SIG_UNBLOCK
        _ = signal(13, 0); // SIGPIPE -> SIG_DFL
        if (cwd_z) |cz| _ = chdir(cz.ptr); // ignore failure; bogus cwd => start in server cwd
        _ = execve(shell_z.ptr, @ptrCast(argv.ptr), @ptrCast(envp.ptr));
        c._exit(127);
    }
    if (pid < 0) return error.ForkFailed;
    return .{ .pid = pid, .fd = master };
}

pub fn killPid(pid: i32, sig: i32) void { _ = kill(pid, sig); }

extern "c" fn fork() c_int;
pub fn forkProcess() c_int { return fork(); }
pub fn ignoreSigpipe() void { _ = signal(13, 1); } // SIGPIPE -> SIG_IGN
pub fn envGet(name: [:0]const u8) ?[]const u8 {
    const v = getenv(name.ptr) orelse return null;
    return std.mem.span(v);
}

pub fn socketPath(alloc: std.mem.Allocator) ![]u8 {
    if (envGet("CLIMUX_SOCKET")) |p| {
        if (p.len > 0) return alloc.dupe(u8, p);
    }
    const uid = getuid();
    if (envGet("XDG_RUNTIME_DIR")) |d| {
        if (d.len > 0) return std.fmt.allocPrint(alloc, "{s}/climux-{d}.sock", .{ d, uid });
    }
    return std.fmt.allocPrint(alloc, "/tmp/climux-{d}.sock", .{uid});
}

fn sockaddr(path: []const u8) SockaddrUn {
    var sa = SockaddrUn{ .family = AF_UNIX, .path = [_]u8{0} ** 108 };
    const n = @min(path.len, 107);
    @memcpy(sa.path[0..n], path[0..n]);
    return sa;
}
fn sockLen(path: []const u8) u32 {
    return @intCast(@sizeOf(u16) + @min(path.len, 107));
}

pub fn listenUnix(path: []const u8) !i32 {
    const fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd < 0) return error.SocketFailed;
    errdefer _ = c.close(fd);
    var sa = sockaddr(path);
    if (bind(fd, &sa, sockLen(path)) != 0) return error.BindFailed;
    if (listen(fd, 16) != 0) return error.ListenFailed;
    return fd;
}
pub fn chmodSocket(path: []const u8) void {
    var buf: [256]u8 = undefined;
    if (path.len >= buf.len) return;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    _ = chmod(@ptrCast(&buf), 0o700);
}
pub fn acceptUnix(listener: i32) !i32 {
    var sa: SockaddrUn = undefined;
    var len: u32 = @sizeOf(SockaddrUn);
    const fd = accept4(listener, &sa, &len, SOCK_CLOEXEC);
    if (fd < 0) return error.AcceptFailed;
    return fd;
}
pub fn connectUnix(path: []const u8) !i32 {
    const fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd < 0) return error.SocketFailed;
    var sa = sockaddr(path);
    if (connect(fd, &sa, sockLen(path)) != 0) {
        _ = c.close(fd);
        return error.ConnectFailed;
    }
    return fd;
}

pub const MSG_NOSIGNAL: c_int = 0x4000;
pub fn writeAll(fd: i32, data: []const u8) !void {
    var off: usize = 0;
    while (off < data.len) {
        const n = c.send(fd, data.ptr + off, data.len - off, MSG_NOSIGNAL);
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
            if (std.c.errno(n) == .INTR) continue;
            return error.ReadFailed;
        }
        return @intCast(n);
    }
}

pub fn unlinkPath(path: []const u8) void {
    var buf: [256]u8 = undefined;
    if (path.len >= buf.len) return;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    _ = c.unlink(@ptrCast(&buf));
}
pub fn closeFd(fd: i32) void { _ = c.close(fd); }
pub fn selfExePath(buf: []u8) ?[]u8 {
    const n = c.readlink("/proc/self/exe", buf.ptr, buf.len);
    if (n <= 0) return null;
    return buf[0..@intCast(n)];
}

pub fn readCwd(alloc: std.mem.Allocator, pid: i32) ?[]u8 {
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
}
pub fn myPid() i32 { return getpid(); }
pub fn sleepMs(ms: i32) void {
    _ = std.posix.poll(&[_]std.posix.pollfd{}, ms) catch {};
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

    const sp = try spawnPane(a, "/bin/sh", 97, 31, null);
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
