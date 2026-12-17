//! Daemon: owns sessions/windows/panes, poll loop over [signalfd, listener,
//! clients..., pane masters...]. Single-threaded; allocations from an arena
//! (shortcut: server-lifetime allocations are never individually freed).
const std = @import("std");
const protocol = @import("protocol.zig");
const layout = @import("layout.zig");
const vt = @import("vt.zig");
const pty = @import("pty.zig");
const state_mod = @import("state.zig");

const c = std.c;
const Tag = protocol.Tag;

extern "c" fn time(t: ?*i64) i64;

// Self-pipe: signal handlers write one byte; the poll loop drains it.
var sig_pipe_w: std.posix.fd_t = -1;
fn onSignal(sig: std.posix.SIG) callconv(.c) void {
    _ = sig;
    if (sig_pipe_w >= 0) {
        const b = [_]u8{1};
        _ = c.write(sig_pipe_w, &b, 1);
    }
}

const Pane = struct {
    id: u32,
    pid: i32,
    fd: i32,
    grid: *vt.Grid,
    session: *Session,
    window: *Window,
    rect: layout.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 }, // last laid-out screen box
    dead: bool = false,
    pipe_fd: i32 = -1,
    border_style: u8 = 0, // 0 = inherit session
    cwd_cache: []u8 = &.{},
    cwd_cache_ts: i64 = 0,
    comm_cache: []u8 = &.{},
    comm_cache_ts: i64 = 0,
};
const Popup = struct {
    pane_id: u32,
    x: u16,
    y: u16,
    w: u16,
    h: u16,
};
const Window = struct {
    tree: *layout.Node,
    active_pane: u32,
    last_pane: u32 = 0,
    zoomed: bool = false,
    sync: bool = false,
    remain_on_exit: u8 = 0, // 0 off, 1 on, 2 failed
    name: []u8 = &.{},
    manual_name: bool = false,
    activity: bool = false,
    bell: bool = false,
    silence: bool = false,
    monitor_activity: bool = true,
    monitor_bell: bool = true,
    monitor_silence: bool = false,
    last_output: i64 = 0,
    popup: ?Popup = null, // floating/modal pane (display-popup)
    layout_preset: u8 = 0, // for cycle
};
// Copy-mode state (server-owned). cursor/anchor use absolute line ids:
// ids < hlen are history lines, ids in [hlen, hlen+g.rows-1] are live grid rows.
const Pos = struct { line: usize, col: usize };
fn posEq(a: Pos, b: Pos) bool {
    return a.line == b.line and a.col == b.col;
}
fn posLt(a: Pos, b: Pos) bool {
    return a.line < b.line or (a.line == b.line and a.col < b.col);
}
const Copy = struct {
    pane: u32,
    offset: usize, // lines back from live (0 = live)
    cursor: Pos,
    want_col: usize = 0,
    anchor: ?Pos = null,
    linewise: bool = false,
    wordwise: bool = false,
    origin_a: Pos = .{ .line = 0, .col = 0 },
    origin_b: Pos = .{ .line = 0, .col = 0 },
    rect: bool = false,
};
const Session = struct {
    name: []u8,
    windows: std.ArrayList(*Window) = .empty,
    active_win: usize = 0,
    last_win: usize = 0,
    cols: u16 = 80,
    rows: u16 = 24,
    copy: ?Copy = null,
    paste_buf: ?[]u8 = null,
    border_drag: bool = false,
    marked_pane: ?u32 = null,
    border_style: u8 = 1,
    last_search: ?[]u8 = null,
    last_search_dir: u8 = 0,
};
const Client = struct {
    fd: i32,
    buf: std.ArrayList(u8) = .empty,
    session_name: ?[]u8 = null,
    attached: bool = false,
    readonly: bool = false,
    cols: u16 = 0, // last hello/resize size, counted only while attached
    rows: u16 = 0,
    greeted: bool = false,
    close_after: bool = false,
    copy_on_select: bool = false,
};

const SelRect = struct { x0: usize, x1: usize, y0: usize, y1: usize };
const VPos = struct { row: usize, col: usize };

fn absCell(g: *vt.Grid, abs_line: usize, col: usize) vt.Cell {
    const hlen: usize = if (g.history) |h| h.len else 0;
    if (abs_line < hlen) {
        const h = &g.history.?;
        if (col >= h.cols) return .{};
        return h.line(abs_line)[col];
    }
    return g.cellAt(col, abs_line - hlen);
}

fn lowerCp(cp: u21) u21 {
    return if (cp >= 'A' and cp <= 'Z') cp + 32 else cp;
}

fn matchAt(g: *vt.Grid, abs_line: usize, col: usize, q: []const u21) bool {
    if (q.len == 0 or col + q.len > g.cols) return false;
    for (q, 0..) |qc, j| {
        const cell = absCell(g, abs_line, col + j);
        const cp = lowerCp(if (cell.cp == 0) ' ' else cell.cp);
        if (cp != qc) return false;
    }
    return true;
}

fn decodeQuery(query: []const u8, out: *[256]u21) usize {
    var qlen: usize = 0;
    var it: std.unicode.Utf8Iterator = .{ .bytes = query, .i = 0 };
    while (it.nextCodepoint()) |cp| {
        if (qlen >= out.len) break;
        out[qlen] = lowerCp(cp);
        qlen += 1;
    }
    return qlen;
}

fn countMatches(g: *vt.Grid, query: []const u8) u16 {
    var qbuf: [256]u21 = undefined;
    const qlen = decodeQuery(query, &qbuf);
    if (qlen == 0) return 0;
    const q = qbuf[0..qlen];
    const total = totalLines(g);
    if (total == 0 or g.cols < qlen) return 0;
    var n: u16 = 0;
    var line: usize = 0;
    while (line < total) : (line += 1) {
        var col: usize = 0;
        while (col + qlen <= g.cols) : (col += 1) {
            if (matchAt(g, line, col, q)) {
                n +|= 1;
            }
        }
    }
    return n;
}

fn searchPane(g: *vt.Grid, query: []const u8, start: Pos, forward: bool) ?Pos {
    var qbuf: [256]u21 = undefined;
    const qlen = decodeQuery(query, &qbuf);
    if (qlen == 0) return null;
    const q = qbuf[0..qlen];
    const total = totalLines(g);
    if (total == 0 or g.cols < qlen) return null;

    var pos = start;
    var steps: usize = 0;
    const max_steps = total * (g.cols - qlen + 1);
    while (steps < max_steps) : (steps += 1) {
        if (forward) {
            pos.col += 1;
            if (pos.col + qlen > g.cols) {
                pos.col = 0;
                if (pos.line + 1 >= total) return null;
                pos.line += 1;
            }
        } else {
            if (pos.col == 0) {
                if (pos.line == 0) return null;
                pos.col = g.cols - qlen;
                pos.line -= 1;
            } else {
                pos.col -= 1;
            }
        }
        if (matchAt(g, pos.line, pos.col, q)) return pos;
    }
    return null;
}

/// Total virtual line count: retained history lines plus live grid rows.
fn totalLines(g: *vt.Grid) usize {
    const hlen: usize = if (g.history) |h| h.len else 0;
    return hlen + g.rows;
}

/// Copy cursor initialized from the pane grid cursor (line ids absolute).
fn initialCopyCursor(g: *vt.Grid) Pos {
    const hlen: usize = if (g.history) |h| h.len else 0;
    return .{
        .line = @min(hlen + g.cy, totalLines(g) - 1),
        .col = @min(g.cx, g.cols - 1),
    };
}

/// Move the copy cursor one line; the viewport scrolls only when the cursor
/// leaves it, so the cursor moves visibly and the view follows at the edges.
fn moveCopyCursor(cp: *Copy, g: *vt.Grid, up: bool) void {
    const hlen: usize = if (g.history) |h| h.len else 0;
    const total = hlen + g.rows;
    if (up) {
        if (cp.cursor.line > 0) cp.cursor.line -= 1;
    } else {
        if (cp.cursor.line < total - 1) cp.cursor.line += 1;
    }
    cp.cursor.col = @min(cp.want_col, if (g.cols > 0) g.cols - 1 else 0);
    const top_id = hlen - @min(cp.offset, hlen);
    if (cp.cursor.line < top_id) {
        cp.offset = @min(cp.offset + (top_id - cp.cursor.line), hlen);
    } else if (cp.cursor.line > top_id + g.rows - 1) {
        cp.offset -|= cp.cursor.line - (top_id + g.rows - 1);
    }
}

/// Selection bounding box (anchor..cursor, inclusive) mapped to copy-viewport
/// coords, clamped to the grid. Rows/cols are viewport indices.
fn selectionRect(g: *vt.Grid, anchor: Pos, cursor: Pos, off: usize, linewise: bool) SelRect {
    const hlen: usize = if (g.history) |h| h.len else 0;
    const top_id: usize = hlen - @min(off, hlen);
    var al = anchor.line;
    if (cursor.line < al) al = cursor.line;
    var bl = anchor.line;
    if (cursor.line > bl) bl = cursor.line;
    var ac = anchor.col;
    if (cursor.col < ac) ac = cursor.col;
    var bc = anchor.col;
    if (cursor.col > bc) bc = cursor.col;
    const y0 = al -| top_id;
    var y1 = bl -| top_id;
    if (y1 >= g.rows) y1 = g.rows - 1;
    if (y1 < y0) y1 = y0;
    var x0 = ac;
    if (x0 >= g.cols) x0 = g.cols - 1;
    var x1 = bc;
    if (x1 >= g.cols) x1 = g.cols - 1;
    if (x1 < x0) x1 = x0;
    if (linewise) {
        x0 = 0;
        x1 = if (g.cols > 0) g.cols - 1 else 0;
    }
    return .{ .x0 = x0, .x1 = x1, .y0 = y0, .y1 = y1 };
}

/// Map an absolute position to copy-viewport coords.
fn viewportPos(g: *vt.Grid, pos: Pos, off: usize) VPos {
    const hlen: usize = if (g.history) |h| h.len else 0;
    const top_id: usize = hlen - @min(off, hlen);
    var y = pos.line -| top_id;
    if (y >= g.rows) y = g.rows - 1;
    var x = pos.col;
    if (x >= g.cols) x = g.cols - 1;
    return .{ .row = y, .col = x };
}

/// Absolute position of a copy-viewport cell.
fn cellPos(g: *vt.Grid, off: usize, row: usize, col: usize) Pos {
    const hlen: usize = if (g.history) |h| h.len else 0;
    const top_id: usize = hlen - @min(off, hlen);
    return .{ .line = top_id + @min(row, g.rows - 1), .col = @min(col, g.cols - 1) };
}

fn setDeadTitle(alloc: std.mem.Allocator, g: *vt.Grid, status: c_int) void {
    if (g.title.len > 0) g.alloc.free(g.title);
    var buf: [32]u8 = undefined;
    const st: u32 = @bitCast(@as(i32, status));
    const sig: u32 = st & 0x7f;
    const msg = if (sig == 0)
        (std.fmt.bufPrint(&buf, "exit {d}", .{(st >> 8) & 0xff}) catch "dead")
    else
        (std.fmt.bufPrint(&buf, "signal {d}", .{sig}) catch "dead");
    g.title = alloc.dupe(u8, msg) catch &.{};
}

fn baseName(path: []const u8) []const u8 {
    if (path.len == 0) return path;
    const end = if (path.len > 1 and path[path.len - 1] == '/') path[0 .. path.len - 1] else path;
    if (std.mem.lastIndexOfScalar(u8, end, '/')) |i| return end[i + 1 ..];
    return end;
}

fn isWordCell(cell: vt.Cell) bool {
    const cp = cell.cp;
    if (cp == 0 or cp <= ' ' or cp == 0x7f) return false;
    if (cp > 0x7f) return true;
    return switch (cp) {
        '!'...'/', ':'...'@', '['...'^', '`', '{'...'~' => false,
        else => true,
    };
}

/// Word (non-space run) around `pos`, clamped to its line.
fn wordBounds(g: *vt.Grid, off: usize, pos: Pos) struct { start: Pos, end: Pos } {
    const hlen: usize = if (g.history) |h| h.len else 0;
    const top_id: usize = hlen - @min(off, hlen);
    const y = pos.line -| top_id;
    if (!isWordCell(g.viewCell(pos.col, y, off))) return .{ .start = pos, .end = pos };
    var x0 = pos.col;
    while (x0 > 0 and isWordCell(g.viewCell(x0 - 1, y, off))) x0 -= 1;
    var x1 = pos.col;
    while (x1 + 1 < g.cols and isWordCell(g.viewCell(x1 + 1, y, off))) x1 += 1;
    return .{ .start = .{ .line = pos.line, .col = x0 }, .end = .{ .line = pos.line, .col = x1 } };
}

fn appendUtf8(out: *std.ArrayList(u8), alloc: std.mem.Allocator, cp: u21) !void {
    var enc: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &enc) catch 1;
    try out.appendSlice(alloc, enc[0..n]);
}

/// Encode a pane-relative mouse event in the protocol the pane app requested.
fn encodeMouse(out: *std.ArrayList(u8), alloc: std.mem.Allocator, g: *vt.Grid, ev: protocol.MouseEvent) !void {
    var b: u32 = 0;
    var release = false;
    switch (ev.kind) {
        protocol.MouseKind.press => b = ev.button,
        protocol.MouseKind.drag => b = 32 + ev.button,
        protocol.MouseKind.motion => b = 32 + 3,
        protocol.MouseKind.release => {
            release = true;
            b = ev.button;
        },
        protocol.MouseKind.wheel_up => b = 64,
        protocol.MouseKind.wheel_down => b = 65,
        else => return,
    }
    if (ev.mods & protocol.MouseMods.shift != 0) b += 4;
    if (ev.mods & protocol.MouseMods.alt != 0) b += 8;
    if (ev.mods & protocol.MouseMods.ctrl != 0) b += 16;
    const x: u32 = @as(u32, ev.x) + 1;
    const y: u32 = @as(u32, ev.y) + 1;
    if (g.mouse_mode & vt.mouse_sgr != 0) {
        var tmp: [40]u8 = undefined;
        const fin: u8 = if (release) 'm' else 'M';
        const str = std.fmt.bufPrint(&tmp, "\x1b[<{d};{d};{d}{c}", .{ b, x, y, fin }) catch return;
        try out.appendSlice(alloc, str);
    } else if (g.mouse_mode & vt.mouse_utf8 != 0) {
        try out.appendSlice(alloc, "\x1b[M");
        try out.append(alloc, @intCast(b + 32));
        try appendUtf8(out, alloc, @intCast(@min(x + 32, 2047)));
        try appendUtf8(out, alloc, @intCast(@min(y + 32, 2047)));
    } else {
        if (release) b = 3;
        try out.appendSlice(alloc, "\x1b[M");
        try out.append(alloc, @intCast(b + 32));
        try out.append(alloc, @intCast(@min(x + 32, 223)));
        try out.append(alloc, @intCast(@min(y + 32, 223)));
    }
}

pub const Server = struct {
    alloc: std.mem.Allocator,
    sessions: std.ArrayList(*Session) = .empty,
    panes: std.ArrayList(*Pane) = .empty,
    clients: std.ArrayList(*Client) = .empty,
    next_pane: u32 = 1,
    served: bool = false,
    shell: []const u8,
    extra_env: []const pty.EnvEntry = &.{},
    exit: bool = false,
    view_scratch: std.ArrayList(vt.Cell) = .empty, // reuse per snapshot viewport
    resp_scratch: std.ArrayList(u8) = .empty, // reuse per PTY read response
    snap_scratch: std.ArrayList(u8) = .empty, // reuse per snapshot payload
    state_path: []const u8 = "", // empty = disabled (tests/default)
    sock_path: []const u8 = "",
    io: std.Io = undefined,

    fn sendFrame(_: *Server, fd: i32, tag: Tag, payload: []const u8) void {
        if (payload.len + 1 > protocol.max_frame) return;
        var hdr: [5]u8 = undefined;
        std.mem.writeInt(u32, hdr[0..4], @intCast(payload.len + 1), .little);
        hdr[4] = @intFromEnum(tag);
        if (payload.len <= 512) {
            var buf: [517]u8 = undefined;
            @memcpy(buf[0..5], &hdr);
            if (payload.len > 0) @memcpy(buf[5..][0..payload.len], payload);
            pty.writeAll(fd, buf[0 .. 5 + payload.len]) catch {};
        } else {
            pty.writeAll(fd, &hdr) catch return;
            pty.writeAll(fd, payload) catch {};
        }
    }
    fn sendText(s: *Server, fd: i32, tag: Tag, text: []const u8) void {
        s.sendFrame(fd, tag, text);
    }
    fn sendFocus(_: *Server, pane: *Pane, focused: bool) void {
        if (pane.dead or pane.fd < 0) return;
        if (!pane.grid.focus_events) return;
        pty.writeAllRaw(pane.fd, if (focused) "\x1b[I" else "\x1b[O") catch {};
    }
    fn findSession(s: *Server, name: []const u8) ?*Session {
        for (s.sessions.items) |sess| if (std.mem.eql(u8, sess.name, name)) return sess;
        return null;
    }

    const Target = struct { sess: *Session, win: ?*Window = null, pane: ?*Pane = null };

    fn resolveTarget(s: *Server, spec: []const u8) ?Target {
        // minimal target syntax: "session", "session:winIdx", "session:winIdx.paneIdx"
        // (win/pane indices are 0-based; empty session means first session)
        var sess_name = spec;
        var win_part: ?[]const u8 = null;
        var pane_part: ?[]const u8 = null;
        if (spec.len > 1 and spec[0] == '.') {
            // ".pane" shorthand => default session active window
            sess_name = "default";
            pane_part = spec[1..];
        } else if (std.mem.indexOfScalar(u8, spec, ':')) |ci| {
            sess_name = spec[0..ci];
            const rest = spec[ci + 1 ..];
            if (std.mem.indexOfScalar(u8, rest, '.')) |di| {
                win_part = rest[0..di];
                pane_part = rest[di + 1 ..];
            } else if (rest.len > 0) {
                win_part = rest;
            }
        }
        var sess_opt = if (sess_name.len == 0)
            (if (s.sessions.items.len > 0) s.sessions.items[0] else return null)
        else
            s.findSession(sess_name);
        if (sess_opt == null) {
            // allow bare numeric index as window index on "default"
            if (sess_name.len > 0 and std.fmt.parseInt(usize, sess_name, 10) catch null != null) {
                sess_opt = s.findSession("default");
                if (sess_opt != null) { win_part = sess_name; }
            }
        }
        const sess = sess_opt orelse return null;
        var t: Target = .{ .sess = sess };
        if (win_part) |wp| {
            const wi = std.fmt.parseInt(usize, wp, 10) catch return null;
            if (wi >= sess.windows.items.len) return null;
            t.win = sess.windows.items[wi];
        } else {
            t.win = activeWindow(sess);
        }
        if (pane_part) |pp| {
            const pi = std.fmt.parseInt(usize, pp, 10) catch return null;
            // pane index: Nth pane in session pane list belonging to target window
            const win = t.win orelse return null;
            var n: usize = 0;
            for (s.panes.items) |p| {
                if (p.session == sess and p.window == win and !p.dead) {
                    if (n == pi) { t.pane = p; break; }
                    n += 1;
                }
            }
            if (t.pane == null) return null;
        } else if (t.win) |win| {
            t.pane = s.findPane(win.active_pane);
        }
        return t;
    }
    fn findPane(s: *Server, id: u32) ?*Pane {
        for (s.panes.items) |p| if (p.id == id) return p;
        return null;
    }
    fn findPaneByPid(s: *Server, pid: i32) ?*Pane {
        for (s.panes.items) |p| if (p.pid == pid) return p;
        return null;
    }
    fn findClientByFd(s: *Server, fd: i32) ?*Client {
        for (s.clients.items) |cl| if (cl.fd == fd) return cl;
        return null;
    }
    fn attachedTo(cl: *Client, sess: *Session) bool {
        if (!cl.attached) return false;
        const name = cl.session_name orelse return false;
        return std.mem.eql(u8, name, sess.name);
    }
    fn anyAttached(s: *Server, sess: *Session) bool {
        for (s.clients.items) |cl| if (attachedTo(cl, sess)) return true;
        return false;
    }
    /// Session size is the smallest attached client; keep the current size
    /// when nobody is attached (a detached session must not shrink to zero).
    fn recomputeSize(s: *Server, sess: *Session) void {
        var cols: u16 = 0;
        var rows: u16 = 0;
        var any = false;
        for (s.clients.items) |cl| {
            if (!attachedTo(cl, sess)) continue;
            if (!any) {
                cols = cl.cols;
                rows = cl.rows;
                any = true;
            } else {
                cols = @min(cols, cl.cols);
                rows = @min(rows, cl.rows);
            }
        }
        if (any) {
            sess.cols = cols;
            sess.rows = rows;
        }
    }
    fn clampSize(v: u16, dflt: u16) u16 {
        if (v == 0) return dflt;
        return @min(v, 500);
    }

    fn newPane(s: *Server, sess: *Session, win: *Window, cols: u16, rows: u16) !*Pane {
        return s.newPaneWithCwd(sess, win, cols, rows, null);
    }

    fn newPaneWithCwd(s: *Server, sess: *Session, win: *Window, cols: u16, rows: u16, cwd: ?[]const u8) !*Pane {
        const sp = try pty.spawnPane(s.alloc, s.shell, @max(cols, 1), @max(rows, 1), cwd, s.extra_env);
        const id = s.next_pane;
        s.next_pane += 1;
        const grid = try vt.Grid.init(s.alloc, @max(cols, 1), @max(rows, 1));
        try grid.enableHistory(); // scrollback lives only in server-side grids
        const p = try s.alloc.create(Pane);
        p.* = .{ .id = id, .pid = sp.pid, .fd = sp.fd, .grid = grid, .session = sess, .window = win };
        try s.panes.append(s.alloc, p);
        return p;
    }

    fn respawnPane(s: *Server, pane: *Pane) !void {
        const cwd = if (!pane.dead and pane.pid > 0) s.paneCwd(pane) else "";
        if (pane.pipe_fd >= 0) { pty.closeFd(pane.pipe_fd); pane.pipe_fd = -1; }
        if (pane.fd >= 0) pty.closeFd(pane.fd);
        if (pane.pid > 0) pty.killPid(pane.pid, 9);
        const sp = try pty.spawnPane(s.alloc, s.shell, @max(pane.rect.w, 1), @max(pane.rect.h, 1), if (cwd.len > 0) cwd else null, s.extra_env);
        pane.pid = sp.pid;
        pane.fd = sp.fd;
        pane.dead = false;
        pane.window.last_output = time(null);
        pane.grid.deinit();
        pane.grid = try vt.Grid.init(s.alloc, @max(pane.rect.w, 1), @max(pane.rect.h, 1));
        try pane.grid.enableHistory();
    }

    fn newWindow(s: *Server, sess: *Session, cols: u16, rows: u16, cwd: ?[]const u8) !*Window {
        const w = try s.alloc.create(Window);
        const p = try s.newPaneWithCwd(sess, w, cols, rows, cwd);
        w.* = .{ .tree = try layout.Node.leaf(s.alloc, p.id), .active_pane = p.id, .last_output = time(null) };
        if (cwd) |d| {
            const bn = baseName(d);
            if (bn.len > 0) w.name = s.alloc.dupe(u8, bn) catch "";
        }
        // back-pointer: pane created with w before w.tree set; fix session/window refs
        p.window = w;
        try sess.windows.append(s.alloc, w);
        return w;
    }
    fn newSession(s: *Server, name: []const u8, cols: u16, rows: u16, cwd: ?[]const u8) !*Session {
        const sess = try s.alloc.create(Session);
        sess.* = .{ .name = try s.alloc.dupe(u8, name), .cols = cols, .rows = rows };
        try s.sessions.append(s.alloc, sess);
        const w = try s.alloc.create(Window);
        const p = try s.newPaneWithCwd(sess, w, cols, rows, cwd);
        w.* = .{ .tree = try layout.Node.leaf(s.alloc, p.id), .active_pane = p.id, .last_output = time(null) };
        if (cwd) |d| {
            const bn = baseName(d);
            if (bn.len > 0) w.name = s.alloc.dupe(u8, bn) catch "";
        }
        p.window = w;
        try sess.windows.append(s.alloc, w);
        sess.active_win = 0;
        return sess;
    }

    fn placedFor(s: *Server, sess: *Session) !std.ArrayList(layout.Placed) {
        var out = std.ArrayList(layout.Placed).empty;
        if (sess.windows.items.len == 0) return out;
        const win = sess.windows.items[@min(sess.active_win, sess.windows.items.len - 1)];
        if (win.zoomed) {
            try out.append(s.alloc, .{ .id = win.active_pane, .rect = .{ .x = 0, .y = 0, .w = sess.cols, .h = sess.rows } });
            return out;
        }
        try layout.compute(win.tree, .{ .x = 0, .y = 0, .w = sess.cols, .h = sess.rows }, &out, s.alloc);
        return out;
    }

    /// Resize PTYs/grids of active window to layout, then snapshot to client.
    fn relayout(s: *Server, sess: *Session) !void {
        const placed = try s.placedFor(sess);
        for (placed.items) |pl| {
            const pane = s.findPane(pl.id) orelse continue;
            pane.rect = pl.rect;
            if (pl.rect.w == 0 or pl.rect.h == 0) continue;
            pane.grid.resize(pl.rect.w, pl.rect.h) catch {};
            pane.grid.cx = @min(pane.grid.cx, @as(usize, pl.rect.w) - 1);
            pane.grid.cy = @min(pane.grid.cy, @as(usize, pl.rect.h) - 1);
            pty.setWinsize(pane.fd, pl.rect.w, pl.rect.h);
        }
        // keep popup sized/positioned (floating)
        if (activeWindow(sess)) |win| {
            if (win.popup) |*pop| {
                if (s.findPane(pop.pane_id)) |p| {
                    pop.w = if (pop.w > 0) @min(pop.w, sess.cols -| 2) else @max(@as(u16, 20), sess.cols * 3 / 4);
                    pop.h = if (pop.h > 0) @min(pop.h, sess.rows -| 2) else @max(@as(u16, 6), sess.rows * 2 / 3);
                    pop.x = (sess.cols -| pop.w) / 2;
                    pop.y = (sess.rows -| pop.h) / 2;
                    p.rect = .{ .x = pop.x, .y = pop.y, .w = pop.w, .h = pop.h };
                    p.grid.resize(@max(pop.w, 1), @max(pop.h, 1)) catch {};
                    pty.setWinsize(p.fd, @max(pop.w, 1), @max(pop.h, 1));
                } else {
                    win.popup = null;
                }
            }
        }
        try s.sendSnapshot(sess);
    }

    fn sendSnapshot(s: *Server, sess: *Session) !void {
        if (!s.anyAttached(sess)) return;
        var placed = try s.placedFor(sess);
        defer placed.deinit(s.alloc);
        var snaps = std.ArrayList(protocol.PaneSnap).empty;
        defer snaps.deinit(s.alloc);
        if (sess.windows.items.len > 0) {
            const win = sess.windows.items[@min(sess.active_win, sess.windows.items.len - 1)];
            for (placed.items) |pl| {
                const pane = s.findPane(pl.id) orelse continue;
                const g = pane.grid;
                const hlen: usize = if (g.history) |h| h.len else 0;
                const off: usize = if (sess.copy) |cp| if (cp.pane == pl.id) @min(cp.offset, hlen) else 0 else 0;
                var cells: []vt.Cell = g.cells;
                if (off > 0) {
                    s.view_scratch.clearRetainingCapacity();
                    try s.view_scratch.ensureTotalCapacity(s.alloc, @as(usize, g.rows) * g.cols);
                    for (0..g.rows) |y| {
                        for (0..g.cols) |x| s.view_scratch.appendAssumeCapacity(g.viewCell(x, y, off));
                    }
                    cells = s.view_scratch.items;
                }
                var copy_view: ?protocol.CopyView = null;
                if (sess.copy) |cp| {
                    if (cp.pane == pl.id) {
                        const click_focus = off == 0 and cp.anchor != null and posEq(cp.anchor.?, cp.cursor);
                        if (!click_focus) {
                            const vp = viewportPos(g, cp.cursor, off);
                            const rect = selectionRect(g, cp.anchor orelse cp.cursor, cp.cursor, off, cp.linewise);
                            copy_view = .{
                                .cursor_row = @intCast(vp.row),
                                .cursor_col = @intCast(vp.col),
                                .sel_row_start = @intCast(rect.y0),
                                .sel_row_end = @intCast(rect.y1),
                                .sel_col_start = @intCast(rect.x0),
                                .sel_col_end = @intCast(rect.x1),
                            };
                        }
                    }
                }
                try snaps.append(s.alloc, .{
                    .id = pl.id, .x = pl.rect.x, .y = pl.rect.y, .w = pl.rect.w, .h = pl.rect.h,
                    .active = pl.id == win.active_pane,
                    .curx = @intCast(g.cx), .cury = @intCast(g.cy),
                    .grid_cols = @intCast(g.cols), .grid_rows = @intCast(g.rows),
                    .cells = cells, .copy_offset = @intCast(off),
                    .mouse_mode = g.mouse_mode,
                    .cur_fg = g.cur_fg, .cur_bg = g.cur_bg, .cur_attrs = g.cur_attrs,
                    .scroll_top = @intCast(g.scroll_top), .scroll_bottom = @intCast(g.scroll_bottom),
                    .saved_cx = @intCast(g.saved_cx), .saved_cy = @intCast(g.saved_cy),
                    .alt = g.alt, .pending_wrap = g.pending_wrap, .saved_main = g.saved_main,
                    .copy_view = copy_view,
                    .links = g.links.items,
                    .title = if (g.title.len > 0) g.title else blk: {
                        const cmd = s.paneComm(pane);
                        break :blk if (cmd.len > 0) cmd else g.title;
                    },
                    .floating = false,
                    .border_style = if (pane.border_style != 0) pane.border_style else sess.border_style,
                    .dead = pane.dead,
                });
            }
            // floating popup pane rendered on top
            if (win.popup) |pop| {
                if (s.findPane(pop.pane_id)) |pane| {
                    const g = pane.grid;
                    const hlen: usize = if (g.history) |h| h.len else 0;
                    const off: usize = if (sess.copy) |cp| if (cp.pane == pane.id) @min(cp.offset, hlen) else 0 else 0;
                    var cells: []vt.Cell = g.cells;
                    if (off > 0) {
                        s.view_scratch.clearRetainingCapacity();
                        try s.view_scratch.ensureTotalCapacity(s.alloc, @as(usize, g.rows) * g.cols);
                        for (0..g.rows) |y| for (0..g.cols) |x| s.view_scratch.appendAssumeCapacity(g.viewCell(x, y, off));
                        cells = s.view_scratch.items;
                    }
                    var copy_view: ?protocol.CopyView = null;
                    if (sess.copy) |cp| {
                        if (cp.pane == pane.id) {
                            const click_focus = off == 0 and cp.anchor != null and posEq(cp.anchor.?, cp.cursor);
                            if (!click_focus) {
                                const vp = viewportPos(g, cp.cursor, off);
                                const rect = selectionRect(g, cp.anchor orelse cp.cursor, cp.cursor, off, cp.linewise);
                                copy_view = .{ .cursor_row = @intCast(vp.row), .cursor_col = @intCast(vp.col), .sel_row_start = @intCast(rect.y0), .sel_row_end = @intCast(rect.y1), .sel_col_start = @intCast(rect.x0), .sel_col_end = @intCast(rect.x1) };
                            }
                        }
                    }
                    try snaps.append(s.alloc, .{
                        .id = pane.id, .x = pane.rect.x, .y = pane.rect.y, .w = pane.rect.w, .h = pane.rect.h,
                        .active = pane.id == win.active_pane,
                        .curx = @intCast(g.cx), .cury = @intCast(g.cy),
                        .grid_cols = @intCast(g.cols), .grid_rows = @intCast(g.rows),
                        .cells = cells, .copy_offset = @intCast(off),
                        .mouse_mode = g.mouse_mode,
                        .cur_fg = g.cur_fg, .cur_bg = g.cur_bg, .cur_attrs = g.cur_attrs,
                        .scroll_top = @intCast(g.scroll_top), .scroll_bottom = @intCast(g.scroll_bottom),
                        .saved_cx = @intCast(g.saved_cx), .saved_cy = @intCast(g.saved_cy),
                        .alt = g.alt, .pending_wrap = g.pending_wrap, .saved_main = g.saved_main,
                        .copy_view = copy_view, .links = g.links.items,
                        .title = if (g.title.len > 0) g.title else blk: {
                            const cmd = s.paneComm(pane);
                            break :blk if (cmd.len > 0) cmd else g.title;
                        },
                        .floating = true, .border_style = if (pane.border_style != 0) pane.border_style else if (sess.border_style == 0) 2 else sess.border_style,
                        .dead = pane.dead,
                    });
                }
            }
        }
        const awin: ?*Window = if (sess.windows.items.len > 0) sess.windows.items[@min(sess.active_win, sess.windows.items.len - 1)] else null;
        const active_cwd: []const u8 = if (awin) |win| (if (s.findPane(win.active_pane)) |ap| s.paneCwd(ap) else "") else "";
        var wnames = std.ArrayList([]const u8).empty;
        defer wnames.deinit(s.alloc);
        var wflags = std.ArrayList(u8).empty;
        defer wflags.deinit(s.alloc);
        for (sess.windows.items) |w| {
            if (!w.manual_name) {
                if (s.findPane(w.active_pane)) |ap| {
                    const cwd = s.paneCwd(ap);
                    const bn = baseName(cwd);
                    if (bn.len > 0 and !std.mem.eql(u8, bn, w.name)) {
                        if (s.alloc.dupe(u8, bn)) |nn| {
                            if (w.name.len > 0) s.alloc.free(w.name);
                            w.name = nn;
                        } else |_| {}
                    }
                }
            }
            try wnames.append(s.alloc, w.name);
            var f: u8 = 0;
            if (w.activity) f |= protocol.WindowFlags.activity;
            if (w.bell) f |= protocol.WindowFlags.bell;
            if (w.silence) f |= protocol.WindowFlags.silence;
            if (w.zoomed) f |= protocol.WindowFlags.zoomed;
            if (w.sync) f |= protocol.WindowFlags.sync;
            if (w.remain_on_exit != 0) f |= protocol.WindowFlags.remain;
            if (w.remain_on_exit == 2) f |= protocol.WindowFlags.remain_failed;
            if (sess.marked_pane) |mp| {
                for (s.panes.items) |p| { if (p.session == sess and p.window == w and p.id == mp) { f |= protocol.WindowFlags.marked; break; } }
            }
            try wflags.append(s.alloc, f);
        }
        var search_active = false;
        var search_matches: u16 = 0;
        if (sess.last_search) |q| {
            if (sess.copy) |cp| {
                if (s.findPane(cp.pane)) |p| {
                    search_active = true;
                    search_matches = countMatches(p.grid, q);
                }
            }
        }
        try protocol.snapshotPayloadInto(s.alloc, &s.snap_scratch, .{
            .cols = sess.cols, .rows = sess.rows,
            .active_win = @intCast(sess.active_win), .win_count = @intCast(sess.windows.items.len),
            .name = sess.name, .panes = snaps.items, .cwd = active_cwd,
            .window_names = wnames.items,
            .window_flags = wflags.items,
            .search_active = search_active,
            .search_matches = search_matches,
        });
        for (s.clients.items) |cl| {
            if (attachedTo(cl, sess)) s.sendFrame(cl.fd, .snapshot, s.snap_scratch.items);
        }
    }

    /// Destroy a pane (optionally killing child), cascade window/session close.
    fn destroyPane(s: *Server, pane: *Pane, kill_child: bool) void {
        const sess = pane.session;
        const win = pane.window;
        if (win.active_pane == pane.id) s.sendFocus(pane, false);
        if (sess.copy) |cp| {
            if (cp.pane == pane.id) sess.copy = null;
        }
        if (sess.marked_pane) |mp| if (mp == pane.id) { sess.marked_pane = null; };
        // floating popup: not in the layout tree
        if (win.popup) |pop| {
            if (pop.pane_id == pane.id) {
                win.popup = null;
                if (pane.pipe_fd >= 0) { pty.closeFd(pane.pipe_fd); pane.pipe_fd = -1; }
                if (pane.fd >= 0) pty.closeFd(pane.fd);
                if (kill_child and pane.pid > 0) pty.killPid(pane.pid, 9);
                if (pane.cwd_cache.len > 0) s.alloc.free(pane.cwd_cache);
                if (pane.comm_cache.len > 0) s.alloc.free(pane.comm_cache);
                pane.grid.deinit();
                for (s.panes.items, 0..) |p, i| { if (p == pane) { _ = s.panes.swapRemove(i); break; } }
                s.alloc.destroy(pane);
                // restore focus
                if (s.findPane(win.active_pane) == null) {
                    var ids = std.ArrayList(u32).empty;
                    defer ids.deinit(s.alloc);
                    layout.collectIds(win.tree, &ids, s.alloc) catch {};
                    if (ids.items.len > 0) win.active_pane = ids.items[0];
                }
                s.relayout(sess) catch {};
                return;
            }
        }
        if (pane.pipe_fd >= 0) { pty.closeFd(pane.pipe_fd); pane.pipe_fd = -1; }
        if (pane.fd >= 0) pty.closeFd(pane.fd);
        if (kill_child and pane.pid > 0) pty.killPid(pane.pid, 9);
        if (pane.cwd_cache.len > 0) s.alloc.free(pane.cwd_cache);
        pane.grid.deinit();
        for (s.panes.items, 0..) |p, i| {
            if (p == pane) { _ = s.panes.swapRemove(i); break; }
        }
        s.alloc.destroy(pane);
        win.zoomed = false;
        var scratch: layout.Node = undefined;
        if (win.tree.kind == .leaf and win.tree.kind.leaf == pane.id) {
            removeWindowWithPanesGone(s, sess, win);
            return;
        }
        if (layout.removeLeaf(win.tree, pane.id, &scratch)) |repl| {
            if (repl != win.tree) win.tree = repl;
        }
        var ids = std.ArrayList(u32).empty;
        defer ids.deinit(s.alloc);
        layout.collectIds(win.tree, &ids, s.alloc) catch {};
        if (ids.items.len == 0) {
            removeWindowWithPanesGone(s, sess, win);
            return;
        }
        var still = false;
        for (ids.items) |id| if (id == win.active_pane) { still = true; };
        if (!still) {
            win.active_pane = ids.items[0];
            if (s.findPane(win.active_pane)) |p| s.sendFocus(p, true);
        }
        s.relayout(sess) catch {};
    }

    fn removeWindowWithPanesGone(s: *Server, sess: *Session, win: *Window) void {
        for (sess.windows.items, 0..) |w, i| {
            if (w == win) {
                const last = sess.windows.items.len - 1;
                if (sess.last_win == last and i != last) sess.last_win = i;
                if (sess.last_win == i) sess.last_win = if (sess.active_win != i) sess.active_win else 0;
                _ = sess.windows.swapRemove(i);
                break;
            }
        }
        if (win.name.len > 0) s.alloc.free(win.name);
        s.alloc.destroy(win);
        if (sess.active_win >= sess.windows.items.len and sess.windows.items.len > 0) sess.active_win = sess.windows.items.len - 1;
        if (sess.last_win >= sess.windows.items.len and sess.windows.items.len > 0) sess.last_win = sess.windows.items.len - 1;
        if (sess.windows.items.len == 0) {
            removeSession(s, sess);
            return;
        }
        s.relayout(sess) catch {};
    }

    fn removeSession(s: *Server, sess: *Session) void {
        // notify and detach every client attached to the dying session
        for (s.clients.items) |cl| {
            if (!attachedTo(cl, sess)) continue;
            s.sendText(cl.fd, .exit, "session closed");
            cl.attached = false;
        }
        for (sess.windows.items) |w| {
            if (w.name.len > 0) s.alloc.free(w.name);
            s.alloc.destroy(w);
        }
        if (sess.paste_buf) |b| s.alloc.free(b);
        if (sess.last_search) |b| s.alloc.free(b);
        s.alloc.free(sess.name);
        for (s.sessions.items, 0..) |ss, i| {
            if (ss == sess) { _ = s.sessions.swapRemove(i); break; }
        }
        s.alloc.destroy(sess);
    }

    /// Kill an entire session: close/kill all its panes, drop window/session.
    fn killSession(s: *Server, sess: *Session) void {
        var doomed = std.ArrayList(*Pane).empty;
        defer doomed.deinit(s.alloc);
        for (s.panes.items) |p| if (p.session == sess) doomed.append(s.alloc, p) catch {};
        for (doomed.items) |p| {
            if (p.pipe_fd >= 0) pty.closeFd(p.pipe_fd);
            pty.closeFd(p.fd);
            pty.killPid(p.pid, 9);
            if (p.cwd_cache.len > 0) s.alloc.free(p.cwd_cache);
            if (p.comm_cache.len > 0) s.alloc.free(p.comm_cache);
            p.grid.deinit();
        }
        // clear pane list entries for this session (no per-pane cascade)
        var i = s.panes.items.len;
        while (i > 0) {
            i -= 1;
            if (s.panes.items[i].session == sess) {
                const p = s.panes.swapRemove(i);
                s.alloc.destroy(p);
            }
        }
        for (sess.windows.items) |w| {
            if (w.name.len > 0) s.alloc.free(w.name);
            s.alloc.destroy(w);
        }
        for (s.sessions.items, 0..) |ss, idx| {
            if (ss == sess) { _ = s.sessions.swapRemove(idx); break; }
        }
        if (sess.paste_buf) |b| s.alloc.free(b);
        if (sess.last_search) |b| s.alloc.free(b);
        for (s.clients.items) |cl| {
            if (!attachedTo(cl, sess)) continue;
            s.sendText(cl.fd, .exit, "session killed");
            cl.attached = false;
        }
        s.alloc.free(sess.name);
        s.alloc.destroy(sess);
    }

    fn applySearch(s: *Server, sess: *Session, query: []const u8, forward: bool) bool {
        const pane = if (sess.copy) |cp| s.findPane(cp.pane) else s.activePane(sess);
        const p = pane orelse return false;
        const g = p.grid;
        const hlen: usize = if (g.history) |h| h.len else 0;
        if (sess.copy == null or sess.copy.?.pane != p.id) {
            const c0 = initialCopyCursor(g);
            sess.copy = .{ .pane = p.id, .offset = 0, .cursor = c0, .want_col = c0.col, .anchor = null };
        }
        if (sess.copy) |*cp| {
            const start = if (forward) cp.cursor else (cp.anchor orelse cp.cursor);
            if (searchPane(g, query, start, forward)) |found| {
                var qlen: usize = 0;
                var it2: std.unicode.Utf8Iterator = .{ .bytes = query, .i = 0 };
                while (it2.nextCodepoint()) |_| qlen += 1;
                cp.anchor = found;
                cp.cursor = .{ .line = found.line, .col = @min(found.col + qlen -| 1, if (g.cols > 0) g.cols - 1 else 0) };
                cp.want_col = cp.cursor.col;
                if (found.line < hlen) {
                    const top = hlen - @min(cp.offset, hlen);
                    const bot = top + g.rows;
                    if (found.line < top or found.line >= bot) cp.offset = @min(hlen - found.line, hlen);
                } else {
                    cp.offset = 0;
                }
                s.sendSnapshot(sess) catch {};
                return true;
            }
        }
        s.sendSnapshot(sess) catch {};
        return false;
    }

    fn expandDisplay(s: *Server, sess: *Session, msg: []const u8, out: *std.ArrayList(u8)) !void {
        var i: usize = 0;
        while (i < msg.len) {
            if (i + 2 <= msg.len and msg[i] == '#' and msg[i + 1] == '{') {
                if (std.mem.indexOfScalarPos(u8, msg, i + 2, '}')) |end| {
                    const key = msg[i + 2 .. end];
                    const win = activeWindow(sess);
                    const pane = s.activePane(sess);
                    if (std.mem.eql(u8, key, "pane_id")) {
                        var b: [16]u8 = undefined;
                        const v = if (pane) |p| std.fmt.bufPrint(&b, "{d}", .{p.id}) catch "0" else "0";
                        try out.appendSlice(s.alloc, v);
                    } else if (std.mem.eql(u8, key, "pane_index")) {
                        var b: [16]u8 = undefined;
                        var idx: usize = 0;
                        if (pane) |p| {
                            if (win) |w| {
                                for (s.panes.items) |pp| {
                                    if (pp.session == sess and pp.window == w) {
                                        if (pp.id == p.id) break;
                                        idx += 1;
                                    }
                                }
                            }
                        }
                        try out.appendSlice(s.alloc, std.fmt.bufPrint(&b, "{d}", .{idx}) catch "0");
                    } else if (std.mem.eql(u8, key, "session_name") or std.mem.eql(u8, key, "client_session")) {
                        try out.appendSlice(s.alloc, sess.name);
                    } else if (std.mem.eql(u8, key, "host") or std.mem.eql(u8, key, "host_short")) {
                        var hb: [std.posix.HOST_NAME_MAX]u8 = undefined;
                        const hn = std.posix.gethostname(&hb) catch "";
                        const dot = std.mem.indexOfScalar(u8, hn, '.') orelse hn.len;
                        try out.appendSlice(s.alloc, if (std.mem.eql(u8, key, "host_short")) hn[0..dot] else hn);
                    } else if (std.mem.eql(u8, key, "pid") or std.mem.eql(u8, key, "server_pid")) {
                        var b: [16]u8 = undefined;
                        try out.appendSlice(s.alloc, std.fmt.bufPrint(&b, "{d}", .{pty.myPid()}) catch "0");
                    } else if (std.mem.eql(u8, key, "version")) {
                        try out.appendSlice(s.alloc, @import("build_options").version);
                    } else if (std.mem.eql(u8, key, "socket_path")) {
                        try out.appendSlice(s.alloc, s.sock_path);
                    } else if (std.mem.eql(u8, key, "window_name")) {
                        try out.appendSlice(s.alloc, if (win) |w| w.name else "");
                    } else if (std.mem.eql(u8, key, "window_index") or std.mem.eql(u8, key, "window_id")) {
                        var b: [16]u8 = undefined;
                        try out.appendSlice(s.alloc, std.fmt.bufPrint(&b, "{d}", .{sess.active_win}) catch "0");
                    } else if (std.mem.eql(u8, key, "window_width")) {
                        var b: [16]u8 = undefined;
                        try out.appendSlice(s.alloc, std.fmt.bufPrint(&b, "{d}", .{sess.cols}) catch "0");
                    } else if (std.mem.eql(u8, key, "window_height")) {
                        var b: [16]u8 = undefined;
                        try out.appendSlice(s.alloc, std.fmt.bufPrint(&b, "{d}", .{sess.rows}) catch "0");
                    } else if (std.mem.eql(u8, key, "pane_title")) {
                        if (pane) |p| {
                            if (p.grid.title.len > 0) try out.appendSlice(s.alloc, p.grid.title)
                            else try out.appendSlice(s.alloc, s.paneComm(p));
                        }
                    } else if (std.mem.eql(u8, key, "pane_width")) {
                        var b: [16]u8 = undefined;
                        const v = if (pane) |p| std.fmt.bufPrint(&b, "{d}", .{p.grid.cols}) catch "0" else "0";
                        try out.appendSlice(s.alloc, v);
                    } else if (std.mem.eql(u8, key, "pane_height")) {
                        var b: [16]u8 = undefined;
                        const v = if (pane) |p| std.fmt.bufPrint(&b, "{d}", .{p.grid.rows}) catch "0" else "0";
                        try out.appendSlice(s.alloc, v);
                    } else if (std.mem.eql(u8, key, "pane_left")) {
                        var b: [16]u8 = undefined;
                        const v = if (pane) |p| std.fmt.bufPrint(&b, "{d}", .{p.rect.x}) catch "0" else "0";
                        try out.appendSlice(s.alloc, v);
                    } else if (std.mem.eql(u8, key, "pane_top")) {
                        var b: [16]u8 = undefined;
                        const v = if (pane) |p| std.fmt.bufPrint(&b, "{d}", .{p.rect.y}) catch "0" else "0";
                        try out.appendSlice(s.alloc, v);
                    } else if (std.mem.eql(u8, key, "pane_at_left")) {
                        const v = if (pane) |p| p.rect.x == 0 else false;
                        try out.appendSlice(s.alloc, if (v) "1" else "0");
                    } else if (std.mem.eql(u8, key, "pane_at_top")) {
                        const v = if (pane) |p| p.rect.y == 0 else false;
                        try out.appendSlice(s.alloc, if (v) "1" else "0");
                    } else if (std.mem.eql(u8, key, "pane_at_right")) {
                        const v = if (pane) |p| (p.rect.x + p.rect.w >= sess.cols) else false;
                        try out.appendSlice(s.alloc, if (v) "1" else "0");
                    } else if (std.mem.eql(u8, key, "pane_at_bottom")) {
                        const v = if (pane) |p| (p.rect.y + p.rect.h >= sess.rows) else false;
                        try out.appendSlice(s.alloc, if (v) "1" else "0");
                    } else if (std.mem.eql(u8, key, "cursor_x")) {
                        var b: [16]u8 = undefined;
                        const v = if (pane) |p| std.fmt.bufPrint(&b, "{d}", .{p.grid.cx}) catch "0" else "0";
                        try out.appendSlice(s.alloc, v);
                    } else if (std.mem.eql(u8, key, "cursor_y")) {
                        var b: [16]u8 = undefined;
                        const v = if (pane) |p| std.fmt.bufPrint(&b, "{d}", .{p.grid.cy}) catch "0" else "0";
                        try out.appendSlice(s.alloc, v);
                    } else if (std.mem.eql(u8, key, "cursor_flag")) {
                        const v = if (pane) |p| p.grid.cursor_visible else false;
                        try out.appendSlice(s.alloc, if (v) "1" else "0");
                    } else if (std.mem.eql(u8, key, "wrap_flag")) {
                        const v = if (pane) |p| p.grid.autowrap else false;
                        try out.appendSlice(s.alloc, if (v) "1" else "0");
                    } else if (std.mem.eql(u8, key, "mouse_any_flag")) {
                        const v = if (pane) |p| p.grid.mouse_mode != 0 else false;
                        try out.appendSlice(s.alloc, if (v) "1" else "0");
                     } else if (std.mem.eql(u8, key, "window_count") or std.mem.eql(u8, key, "session_windows")) {
                        var b: [16]u8 = undefined;
                        try out.appendSlice(s.alloc, std.fmt.bufPrint(&b, "{d}", .{sess.windows.items.len}) catch "0");
                    } else if (std.mem.eql(u8, key, "window_panes")) {
                        var n: usize = 0;
                        if (win) |w| {
                            for (s.panes.items) |p| { if (p.session == sess and p.window == w) n += 1; }
                        }
                        var b: [16]u8 = undefined;
                        try out.appendSlice(s.alloc, std.fmt.bufPrint(&b, "{d}", .{n}) catch "0");
                    } else if (std.mem.eql(u8, key, "window_zoomed") or std.mem.eql(u8, key, "window_zoomed_flag") or std.mem.eql(u8, key, "pane_zoomed")) {
                        const z = if (win) |w| w.zoomed else false;
                        try out.appendSlice(s.alloc, if (z) "1" else "0");
                    } else if (std.mem.eql(u8, key, "window_active")) {
                        const a = if (win) |w| (if (sess.windows.items.len > sess.active_win) sess.windows.items[sess.active_win] == w else false) else false;
                        try out.appendSlice(s.alloc, if (a) "1" else "0");
                    } else if (std.mem.eql(u8, key, "window_last_flag")) {
                        const l = if (win) |w| (if (sess.windows.items.len > sess.last_win) sess.windows.items[sess.last_win] == w else false) else false;
                        try out.appendSlice(s.alloc, if (l) "1" else "0");
                    } else if (std.mem.eql(u8, key, "window_idle")) {
                        var b: [16]u8 = undefined;
                        const v: i64 = if (win) |w| blk: {
                            const now = time(null);
                            break :blk if (w.last_output > 0 and now >= w.last_output) now - w.last_output else 0;
                        } else 0;
                        try out.appendSlice(s.alloc, std.fmt.bufPrint(&b, "{d}", .{v}) catch "0");
                    } else if (std.mem.eql(u8, key, "window_activity") or std.mem.eql(u8, key, "window_activity_flag")) {
                        const v = if (win) |w| w.activity else false;
                        try out.appendSlice(s.alloc, if (v) "1" else "0");
                    } else if (std.mem.eql(u8, key, "window_marked_flag")) {
                        var v = false;
                        if (win) |w| {
                            if (sess.marked_pane) |mp| {
                                for (s.panes.items) |p| {
                                    if (p.session == sess and p.window == w and p.id == mp) { v = true; break; }
                                }
                            }
                        }
                        try out.appendSlice(s.alloc, if (v) "1" else "0");
                    } else if (std.mem.eql(u8, key, "window_bell_flag")) {
                        const v = if (win) |w| w.bell else false;
                        try out.appendSlice(s.alloc, if (v) "1" else "0");
                    } else if (std.mem.eql(u8, key, "window_silence_flag")) {
                        const v = if (win) |w| w.silence else false;
                        try out.appendSlice(s.alloc, if (v) "1" else "0");
                    } else if (std.mem.eql(u8, key, "history_size")) {
                        var b: [16]u8 = undefined;
                        const v = if (pane) |p| blk: {
                            const g = p.grid;
                            break :blk std.fmt.bufPrint(&b, "{d}", .{if (g.history) |h| h.len else 0}) catch "0";
                        } else "0";
                        try out.appendSlice(s.alloc, v);
                    } else if (std.mem.eql(u8, key, "history_limit")) {
                        var b: [16]u8 = undefined;
                        const v = std.fmt.bufPrint(&b, "{d}", .{vt.history_cap}) catch "0";
                        try out.appendSlice(s.alloc, v);
                    } else if (std.mem.eql(u8, key, "pane_active")) {
                        const a = if (pane) |p| (if (win) |w| w.active_pane == p.id else false) else false;
                        try out.appendSlice(s.alloc, if (a) "1" else "0");
                    } else if (std.mem.eql(u8, key, "pane_last")) {
                        const v = if (pane) |p| (if (win) |w| w.last_pane == p.id and w.last_pane != 0 else false) else false;
                        try out.appendSlice(s.alloc, if (v) "1" else "0");
                    } else if (std.mem.eql(u8, key, "pane_dead")) {
                        const d = if (pane) |p| p.dead else false;
                        try out.appendSlice(s.alloc, if (d) "1" else "0");
                    } else if (std.mem.eql(u8, key, "pane_dead_status")) {
                        if (pane) |p| { if (p.dead) try out.appendSlice(s.alloc, p.grid.title); }
                    } else if (std.mem.eql(u8, key, "pane_marked") or std.mem.eql(u8, key, "pane_marked_set")) {
                        const m = if (pane) |p| (if (sess.marked_pane) |mp| mp == p.id else false) else false;
                        try out.appendSlice(s.alloc, if (m) "1" else "0");
                    } else if (std.mem.eql(u8, key, "pane_pipe")) {
                        const v = if (pane) |p| p.pipe_fd >= 0 else false;
                        try out.appendSlice(s.alloc, if (v) "1" else "0");
                    } else if (std.mem.eql(u8, key, "pane_in_mode")) {
                        const v = if (sess.copy) |cp| (if (pane) |p| cp.pane == p.id else false) else false;
                        try out.appendSlice(s.alloc, if (v) "1" else "0");
                    } else if (std.mem.eql(u8, key, "pane_mode")) {
                        const v = if (sess.copy) |cp| (if (pane) |p| cp.pane == p.id else false) else false;
                        try out.appendSlice(s.alloc, if (v) "copy-mode" else "normal");
                    } else if (std.mem.eql(u8, key, "selection_present")) {
                        const v = if (sess.copy) |cp| blk: {
                            if (pane) |p| { if (cp.pane != p.id) break :blk false; } else break :blk false;
                            if (cp.anchor) |a| break :blk !(a.line == cp.cursor.line and a.col == cp.cursor.col);
                            break :blk false;
                        } else false;
                        try out.appendSlice(s.alloc, if (v) "1" else "0");
                    } else if (std.mem.eql(u8, key, "scroll_position") or std.mem.eql(u8, key, "copy_scroll_offset")) {
                        const v: usize = if (sess.copy) |cp| (if (pane) |p| (if (cp.pane == p.id) cp.offset else 0) else 0) else 0;
                        var b: [16]u8 = undefined;
                        try out.appendSlice(s.alloc, std.fmt.bufPrint(&b, "{d}", .{v}) catch "0");
                    } else if (std.mem.eql(u8, key, "search_query") or std.mem.eql(u8, key, "search_string")) {
                        if (sess.last_search) |q| try out.appendSlice(s.alloc, q);
                    } else if (std.mem.eql(u8, key, "search_present")) {
                        try out.appendSlice(s.alloc, if (sess.last_search != null) "1" else "0");
                    } else if (std.mem.eql(u8, key, "alternate_on") or std.mem.eql(u8, key, "pane_in_alternate_screen")) {
                        const v = if (pane) |p| p.grid.alt else false;
                        try out.appendSlice(s.alloc, if (v) "1" else "0");
                    } else if (std.mem.eql(u8, key, "pane_synchronized") or std.mem.eql(u8, key, "window_sync_flag")) {
                        try out.appendSlice(s.alloc, if (win) |w| (if (w.sync) "1" else "0") else "0");
                    } else if (std.mem.eql(u8, key, "pane_pid")) {
                        var b: [16]u8 = undefined;
                        const v = if (pane) |p| std.fmt.bufPrint(&b, "{d}", .{p.pid}) catch "0" else "0";
                        try out.appendSlice(s.alloc, v);
                    } else if (std.mem.eql(u8, key, "pane_current_command") or std.mem.eql(u8, key, "pane_start_command")) {
                        if (pane) |p| {
                            var cb: [64]u8 = undefined;
                            try out.appendSlice(s.alloc, pty.readComm(p.pid, &cb));
                        }
                    } else if (std.mem.eql(u8, key, "session_attached")) {
                        var attached: usize = 0;
                        for (s.clients.items) |ccl| { if (attachedTo(ccl, sess)) attached += 1; }
                        var b: [16]u8 = undefined;
                        try out.appendSlice(s.alloc, std.fmt.bufPrint(&b, "{d}", .{attached}) catch "0");
                    } else if (std.mem.eql(u8, key, "session_many_attached")) {
                        var attached: usize = 0;
                        for (s.clients.items) |ccl| { if (attachedTo(ccl, sess)) attached += 1; }
                        try out.appendSlice(s.alloc, if (attached > 1) "1" else "0");
                    } else if (std.mem.eql(u8, key, "session_activity")) {
                        var b: [16]u8 = undefined;
                        var latest: i64 = 0;
                        for (sess.windows.items) |w| { if (w.last_output > latest) latest = w.last_output; }
                        const now = time(null);
                        const v: i64 = if (latest > 0 and now >= latest) now - latest else 0;
                        try out.appendSlice(s.alloc, std.fmt.bufPrint(&b, "{d}", .{v}) catch "0");
                    } else if (std.mem.eql(u8, key, "session_count")) {
                        var b: [16]u8 = undefined;
                        try out.appendSlice(s.alloc, std.fmt.bufPrint(&b, "{d}", .{s.sessions.items.len}) catch "0");
                    } else if (std.mem.eql(u8, key, "cwd") or std.mem.eql(u8, key, "pane_current_path") or std.mem.eql(u8, key, "pane_path")) {
                        if (pane) |p| try out.appendSlice(s.alloc, s.paneCwd(p));
                    } else if (std.mem.eql(u8, key, "pane_current_path_short")) {
                        if (pane) |p| try out.appendSlice(s.alloc, baseName(s.paneCwd(p)));
                    } else {
                        try out.appendSlice(s.alloc, msg[i .. end + 1]);
                    }
                    i = end + 1;
                    continue;
                }
            }
            try out.append(s.alloc, msg[i]);
            i += 1;
        }
    }

    fn activePane(s: *Server, sess: *Session) ?*Pane {
        if (sess.windows.items.len == 0) return null;
        const win = sess.windows.items[@min(sess.active_win, sess.windows.items.len - 1)];
        return s.findPane(win.active_pane);
    }
    fn activeWindow(sess: *Session) ?*Window {
        if (sess.windows.items.len == 0) return null;
        return sess.windows.items[@min(sess.active_win, sess.windows.items.len - 1)];
    }

    fn doSplit(s: *Server, sess: *Session, vertical: bool, before: bool, full: bool, pct: u8, cwd: ?[]const u8) void {
        const win = activeWindow(sess) orelse return;
        win.zoomed = false;
        // only if active pane has room (checked coarsely via current grid)
        const cur = s.activePane(sess) orelse return;
        if (win.popup) |pop| { if (pop.pane_id == cur.id) return; }
        if (full) {
            if (vertical and sess.cols < 3) return;
            if (!vertical and sess.rows < 3) return;
        } else {
            if (vertical and cur.grid.cols < 3) return;
            if (!vertical and cur.grid.rows < 3) return;
        }
        const cols: u16 = if (full) std.math.cast(u16, sess.cols) orelse 80 else std.math.cast(u16, cur.grid.cols) orelse std.math.maxInt(u16);
        const rows: u16 = if (full) std.math.cast(u16, sess.rows) orelse 24 else std.math.cast(u16, cur.grid.rows) orelse std.math.maxInt(u16);
        const ratio: u16 = if (pct > 0 and pct < 100) @as(u16, pct) * 10 else 500;
        const own_cwd: []const u8 = if (cwd == null) s.paneCwd(cur) else "";
        const np = s.newPaneWithCwd(sess, win, cols, rows, cwd orelse (if (own_cwd.len > 0) own_cwd else null)) catch return;
        np.window = win;
        if (full) {
            const new_leaf = layout.Node.leaf(s.alloc, np.id) catch return;
            const l = if (before) new_leaf else win.tree;
            const r = if (before) win.tree else new_leaf;
            const root = s.alloc.create(layout.Node) catch return;
            root.* = .{ .kind = .{ .split = .{ .vertical = vertical, .ratio = ratio, .left = l, .right = r } } };
            win.tree = root;
        } else {
            _ = layout.splitLeafRatio(win.tree, cur.id, vertical, np.id, before, ratio, s.alloc) catch return;
        }
        const old = win.active_pane;
        win.last_pane = old;
        win.active_pane = np.id;
        if (old != np.id) { if (s.findPane(old)) |p| s.sendFocus(p, false); s.sendFocus(np, true); }
        s.relayout(sess) catch {};
    }

    fn doAction(s: *Server, sess: *Session, act: protocol.Action) void {
        const win = activeWindow(sess) orelse return;
        switch (act) {
            .split_vertical, .split_horizontal => s.doSplit(sess, act == .split_vertical, false, false, 0, null),
            .focus_left, .focus_down, .focus_up, .focus_right => {
                win.zoomed = false; // compute neighbors on the real tree
                const placed = s.placedFor(sess) catch return;
                const dir: u8 = switch (act) { .focus_left => 0, .focus_down => 1, .focus_up => 2, else => 3 };
                const old = win.active_pane;
                if (layout.neighbor(placed.items, win.active_pane, dir)) |nid| win.active_pane = nid;
                if (win.active_pane != old) {
                    win.last_pane = old;
                    if (s.findPane(old)) |p| s.sendFocus(p, false);
                    if (s.findPane(win.active_pane)) |p| s.sendFocus(p, true);
                }
                s.relayout(sess) catch {};
            },
            .resize_left, .resize_down, .resize_up, .resize_right => {
                win.zoomed = false; // a resize key must visibly move a border
                const dir: u8 = switch (act) { .resize_left => 0, .resize_down => 1, .resize_up => 2, else => 3 };
                if (layout.grow(win.tree, win.active_pane, dir, 50)) s.relayout(sess) catch {};
            },
            .zoom_toggle => {
                win.zoomed = !win.zoomed;
                s.relayout(sess) catch {};
            },
            .copy_mode => {
                if (s.activePane(sess)) |p| {
                    // cursor starts at the pane grid cursor; line ids are absolute
                    const c0 = initialCopyCursor(p.grid);
                    sess.copy = .{ .pane = p.id, .offset = 0, .cursor = c0, .want_col = c0.col, .anchor = null };
                    s.sendSnapshot(sess) catch {};
                }
            },
            .copy_exit => {
                sess.copy = null;
                s.sendSnapshot(sess) catch {};
            },
            .copy_cancel => {
                const cp = if (sess.copy) |*cp| cp else return;
                if (cp.anchor != null) {
                    cp.anchor = null;
                    cp.linewise = false;
                    cp.rect = false;
                    cp.wordwise = false;
                    s.sendSnapshot(sess) catch {};
                } else {
                    sess.copy = null;
                    s.sendSnapshot(sess) catch {};
                }
            },
            .copy_left, .copy_right => {
                const cp = if (sess.copy) |*cp| cp else return;
                const pane = s.findPane(cp.pane) orelse {
                    sess.copy = null;
                    return;
                };
                const g = pane.grid;
                if (act == .copy_left) {
                    if (cp.cursor.col > 0) cp.cursor.col -= 1;
                } else {
                    cp.cursor.col = @min(g.cols - 1, cp.cursor.col + 1);
                }
                cp.want_col = cp.cursor.col;
                s.sendSnapshot(sess) catch {};
            },
            .copy_up, .copy_down => {
                const cp = if (sess.copy) |*cp| cp else return;
                const pane = s.findPane(cp.pane) orelse {
                    sess.copy = null;
                    return;
                };
                const g = pane.grid;
                if (act == .copy_down and cp.offset == 0 and cp.anchor == null) {
                    const hlen: usize = if (g.history) |h| h.len else 0;
                    const total = hlen + g.rows;
                    if (cp.cursor.line >= (if (total > 0) total - 1 else 0)) {
                        sess.copy = null;
                        s.sendSnapshot(sess) catch {};
                        return;
                    }
                }
                moveCopyCursor(cp, g, act == .copy_up);
                s.sendSnapshot(sess) catch {};
            },
            .copy_other_end => {
                const cp = if (sess.copy) |*cp| cp else return;
                if (cp.anchor) |a| {
                    cp.anchor = cp.cursor;
                    cp.cursor = a;
                    cp.want_col = cp.cursor.col;
                    const pane = s.findPane(cp.pane) orelse { sess.copy = null; return; };
                    const g = pane.grid;
                    const hlen: usize = if (g.history) |h| h.len else 0;
                    const top_id = hlen - @min(cp.offset, hlen);
                    if (cp.cursor.line < top_id) cp.offset = @min(cp.offset + (top_id - cp.cursor.line), hlen)
                    else if (cp.cursor.line > top_id + g.rows - 1) cp.offset -|= cp.cursor.line - (top_id + g.rows - 1);
                    s.sendSnapshot(sess) catch {};
                }
            },
            .copy_toggle, .copy_toggle_line, .copy_toggle_rect => {
                const cp = if (sess.copy) |*cp| cp else return;
                const want_line = act == .copy_toggle_line;
                const want_rect = act == .copy_toggle_rect;
                if (cp.anchor == null) {
                    cp.anchor = cp.cursor;
                    cp.linewise = want_line;
                    cp.rect = want_rect;
                } else if (posEq(cp.anchor.?, cp.cursor) and cp.linewise == want_line and cp.rect == want_rect) {
                    cp.anchor = null;
                    cp.linewise = false;
                    cp.rect = false;
                } else {
                    cp.anchor = cp.cursor;
                    cp.linewise = want_line;
                    cp.rect = want_rect;
                }
                s.sendSnapshot(sess) catch {};
            },
            .copy_yank => {
                s.yankCopy(sess);
            },
            .copy_yank_line => {
                const cp = if (sess.copy) |*cp| cp else return;
                const pane = s.findPane(cp.pane) orelse { sess.copy = null; return; };
                const g = pane.grid;
                cp.anchor = .{ .line = cp.cursor.line, .col = 0 };
                cp.cursor = .{ .line = cp.cursor.line, .col = if (g.cols > 0) g.cols - 1 else 0 };
                cp.linewise = true;
                cp.rect = false;
                cp.wordwise = false;
                s.yankCopy(sess);
            },
            .copy_yank_end_of_line => {
                const cp = if (sess.copy) |*cp| cp else return;
                const pane = s.findPane(cp.pane) orelse { sess.copy = null; return; };
                const g = pane.grid;
                cp.anchor = cp.cursor;
                var x: usize = 0;
                var endc: usize = cp.cursor.col;
                while (x < g.cols) : (x += 1) {
                    if (isWordCell(absCell(g, cp.cursor.line, x))) endc = x;
                }
                cp.cursor.col = endc;
                cp.linewise = false;
                cp.rect = false;
                cp.wordwise = false;
                s.yankCopy(sess);
            },
            .copy_line_start, .copy_line_first_nonblank, .copy_line_end, .copy_word_next, .copy_word_prev, .copy_word_end, .copy_top, .copy_middle, .copy_bottom => {
                const cp = if (sess.copy) |*cp| cp else return;
                const pane = s.findPane(cp.pane) orelse { sess.copy = null; return; };
                const g = pane.grid;
                const hlen: usize = if (g.history) |h| h.len else 0;
                const top_id = hlen - @min(cp.offset, hlen);
                switch (act) {
                    .copy_line_start => { cp.cursor.col = 0; cp.want_col = 0; },
                    .copy_line_first_nonblank => {
                        cp.cursor.col = 0;
                        var x: usize = 0;
                        while (x < g.cols) : (x += 1) {
                            const cell = absCell(g, cp.cursor.line, x);
                            if (cell.cp != 0 and cell.cp != ' ' and cell.cp != '\t') { cp.cursor.col = x; break; }
                        }
                        cp.want_col = cp.cursor.col;
                    },
                    .copy_line_end => {
                        cp.cursor.col = 0;
                        var x: usize = 0;
                        while (x < g.cols) : (x += 1) {
                            if (isWordCell(absCell(g, cp.cursor.line, x))) cp.cursor.col = x;
                        }
                        cp.want_col = cp.cursor.col;
                    },
                    .copy_word_next, .copy_word_prev, .copy_word_end => {
                        const total = totalLines(g);
                        if (act == .copy_word_prev) {
                            // move left to start of previous word
                            var line = cp.cursor.line;
                            var col = cp.cursor.col;
                            var steps: usize = 0;
                            while (steps < 100000) : (steps += 1) {
                                if (col == 0) {
                                    if (line == 0) break;
                                    line -= 1;
                                    col = g.cols - 1;
                                } else col -= 1;
                                const cell = absCell(g, line, col);
                                const prev_space = col == 0 or !isWordCell(absCell(g, line, col - 1));
                                if (isWordCell(cell) and prev_space) { cp.cursor.line = line; cp.cursor.col = col; break; }
                                if (line == 0 and col == 0) { cp.cursor.line = 0; cp.cursor.col = 0; break; }
                            }
                        } else {
                            // next/end: scan forward
                            var line = cp.cursor.line;
                            var col = cp.cursor.col;
                            const want_end = act == .copy_word_end;
                            var seen_space = false;
                            var steps: usize = 0;
                            while (steps < 100000) : (steps += 1) {
                                col += 1;
                                if (col >= g.cols) { col = 0; if (line + 1 < total) line += 1 else break; }
                                const cell = absCell(g, line, col);
                                const word = isWordCell(cell);
                                if (!word) { seen_space = true; continue; }
                                if (want_end) {
                                    const next_is_word = (col + 1 < g.cols) and isWordCell(absCell(g, line, col + 1));
                                    if (!next_is_word) { cp.cursor.line = line; cp.cursor.col = col; break; }
                                } else if (seen_space or !isWordCell(absCell(g, cp.cursor.line, cp.cursor.col))) {
                                    cp.cursor.line = line; cp.cursor.col = col; break;
                                }
                            }
                        }
                        // keep view following cursor
                        if (cp.cursor.line < top_id) cp.offset = @min(cp.offset + (top_id - cp.cursor.line), hlen)
                        else if (cp.cursor.line > top_id + g.rows - 1) cp.offset -|= cp.cursor.line - (top_id + g.rows - 1);
                    },
                    .copy_top => { cp.cursor.line = top_id; cp.cursor.col = @min(cp.want_col, if (g.cols > 0) g.cols - 1 else 0); },
                    .copy_middle => { cp.cursor.line = top_id + g.rows / 2; cp.cursor.col = @min(cp.want_col, if (g.cols > 0) g.cols - 1 else 0); },
                    .copy_bottom => { cp.cursor.line = top_id + g.rows - 1; cp.cursor.col = @min(cp.want_col, if (g.cols > 0) g.cols - 1 else 0); },
                    else => {},
                }
                if (act != .copy_top and act != .copy_middle and act != .copy_bottom) cp.want_col = cp.cursor.col;
                s.sendSnapshot(sess) catch {};
            },
            .copy_prev_prompt, .copy_next_prompt => {
                const cp = if (sess.copy) |*cp| cp else return;
                const pane = s.findPane(cp.pane) orelse { sess.copy = null; return; };
                const g = pane.grid;
                const marks = g.prompt_marks.items;
                if (marks.len == 0) return;
                const cur = cp.cursor.line;
                var target: ?usize = null;
                if (act == .copy_prev_prompt) {
                    var i: usize = marks.len;
                    while (i > 0) { i -= 1; if (marks[i] < cur) { target = marks[i]; break; } }
                } else {
                    for (marks) |m| { if (m > cur) { target = m; break; } }
                }
                if (target) |t| {
                    const hlen: usize = if (g.history) |h| h.len else 0;
                    const total = hlen + g.rows;
                    cp.cursor.line = @min(t, if (total > 0) total - 1 else 0);
                    cp.cursor.col = @min(cp.want_col, if (g.cols > 0) g.cols - 1 else 0);
                    const top_id = hlen - @min(cp.offset, hlen);
                    if (cp.cursor.line < top_id) cp.offset = @min(cp.offset + (top_id - cp.cursor.line), hlen)
                    else if (cp.cursor.line > top_id + g.rows - 1) cp.offset -|= cp.cursor.line - (top_id + g.rows - 1);
                    s.sendSnapshot(sess) catch {};
                }
            },
            .copy_search_next, .copy_search_prev => {
                const q = sess.last_search orelse return;
                const forward = (act == .copy_search_next) == (sess.last_search_dir == 0);
                _ = s.applySearch(sess, q, forward);
            },
            .copy_page_up, .copy_page_down, .copy_half_page_up, .copy_half_page_down, .copy_home, .copy_end => {
                const cp = if (sess.copy) |*cp| cp else return;
                const pane = s.findPane(cp.pane) orelse {
                    sess.copy = null;
                    return;
                };
                const g = pane.grid;
                const hlen: usize = if (g.history) |h| h.len else 0;
                const half: usize = @max(g.rows / 2, 1);
                if (g.alt) {
                    cp.offset = 0; // no scrollback on the alt screen
                } else switch (act) {
                    .copy_page_up => cp.offset = @min(cp.offset + g.rows, hlen),
                    .copy_page_down => cp.offset -|= g.rows,
                    .copy_half_page_up => cp.offset = @min(cp.offset + half, hlen),
                    .copy_half_page_down => cp.offset -|= half,
                    .copy_home => cp.offset = hlen,
                    .copy_end => cp.offset = 0,
                    else => {},
                }
                const top_id = hlen - @min(cp.offset, hlen);
                const bot_id = top_id + (if (g.rows > 0) g.rows - 1 else 0);
                if (cp.cursor.line < top_id) cp.cursor.line = top_id;
                if (cp.cursor.line > bot_id) cp.cursor.line = bot_id;
                cp.cursor.col = @min(cp.want_col, if (g.cols > 0) g.cols - 1 else 0);
                s.sendSnapshot(sess) catch {};
            },
            .new_window => {
                const old_pane = s.activePane(sess);
                sess.last_win = sess.active_win;
                const cwd = if (old_pane) |p| s.paneCwd(p) else "";
                _ = s.newWindow(sess, sess.cols, sess.rows, if (cwd.len > 0) cwd else null) catch return;
                sess.active_win = sess.windows.items.len - 1;
                if (old_pane) |p| s.sendFocus(p, false);
                if (s.activePane(sess)) |p| s.sendFocus(p, true);
                s.relayout(sess) catch {};
            },
            .kill_pane => {
                if (s.activePane(sess)) |p| s.destroyPane(p, true);
            },
            .kill_window => {
                var ids = std.ArrayList(u32).empty;
                layout.collectIds(win.tree, &ids, s.alloc) catch {};
                // detach window first so cascade doesn't relayout a dying session repeatedly
                for (sess.windows.items, 0..) |w, i| {
                    if (w == win) {
                        const last = sess.windows.items.len - 1;
                        if (sess.last_win == last and i != last) sess.last_win = i;
                        if (sess.last_win == i) sess.last_win = if (sess.active_win != i) sess.active_win else 0;
                        if (sess.active_win == last and i != last) sess.active_win = i;
                        _ = sess.windows.swapRemove(i);
                        break;
                    }
                }
                for (ids.items) |id| {
                    if (s.findPane(id)) |p| {
                        pty.closeFd(p.fd);
                        pty.killPid(p.pid, 9);
                        for (s.panes.items, 0..) |pp, idx| {
                            if (pp == p) {
                                _ = s.panes.swapRemove(idx);
                                break;
                            }
                        }
                    }
                }
                if (sess.windows.items.len == 0) { s.removeSession(sess); return; }
                if (sess.active_win >= sess.windows.items.len) sess.active_win = sess.windows.items.len - 1;
                if (sess.last_win >= sess.windows.items.len) sess.last_win = sess.windows.items.len - 1;
                s.relayout(sess) catch {};
                if (s.activePane(sess)) |p| s.sendFocus(p, true);
            },
            .next_window => {
                if (sess.windows.items.len > 0) {
                    const old_pane = s.activePane(sess);
                    sess.last_win = sess.active_win;
                    sess.active_win = (sess.active_win + 1) % sess.windows.items.len;
                    const aw = sess.windows.items[sess.active_win]; aw.activity = false; aw.bell = false; aw.silence = false;
                    if (old_pane) |p| s.sendFocus(p, false);
                    if (s.activePane(sess)) |p| s.sendFocus(p, true);
                }
                s.relayout(sess) catch {};
            },
            .prev_window => {
                if (sess.windows.items.len > 0) {
                    const old_pane = s.activePane(sess);
                    sess.last_win = sess.active_win;
                    sess.active_win = (sess.active_win + sess.windows.items.len - 1) % sess.windows.items.len;
                    const aw = sess.windows.items[sess.active_win]; aw.activity = false; aw.bell = false; aw.silence = false;
                    if (old_pane) |p| s.sendFocus(p, false);
                    if (s.activePane(sess)) |p| s.sendFocus(p, true);
                }
                s.relayout(sess) catch {};
            },
            .toggle_sync => {
                win.sync = !win.sync;
                s.sendSnapshot(sess) catch {};
            },
            .toggle_remain_on_exit => {
                win.remain_on_exit = @intCast((@as(u16, win.remain_on_exit) + 1) % 3); // off->on->failed
                s.sendSnapshot(sess) catch {};
            },
            .toggle_monitor_activity => {
                win.monitor_activity = !win.monitor_activity;
                if (!win.monitor_activity) win.activity = false;
                s.sendSnapshot(sess) catch {};
            },
            .toggle_monitor_bell => {
                win.monitor_bell = !win.monitor_bell;
                if (!win.monitor_bell) win.bell = false;
                s.sendSnapshot(sess) catch {};
            },
            .toggle_monitor_silence => {
                win.monitor_silence = !win.monitor_silence;
                if (win.monitor_silence) { win.last_output = time(null); win.silence = false; } else win.silence = false;
                s.sendSnapshot(sess) catch {};
            },
            .respawn_pane => {
                if (s.activePane(sess)) |p| {
                    s.respawnPane(p) catch return;
                    if (win.remain_on_exit == 2) win.remain_on_exit = 1;
                    s.relayout(sess) catch {};
                }
            },
            .respawn_window => {
                var ids = std.ArrayList(u32).empty;
                layout.collectIds(win.tree, &ids, s.alloc) catch return;
                for (ids.items) |id| {
                    if (s.findPane(id)) |p| s.respawnPane(p) catch continue;
                }
                if (win.remain_on_exit == 2) win.remain_on_exit = 1;
                s.relayout(sess) catch {};
            },
            .clear_history => {
                if (s.activePane(sess)) |p| {
                    if (p.grid.history) |*h| h.clear();
                    if (sess.copy) |cp| { if (cp.pane == p.id) sess.copy = null; }
                    s.sendSnapshot(sess) catch {};
                }
            },
            .paste_buffer => {
                const buf = sess.paste_buf orelse return;
                if (s.activePane(sess)) |p| {
                    if (!p.dead and p.fd >= 0) {
                        if (p.grid.bracketed_paste) {
                            pty.writeAllRaw(p.fd, "\x1b[200~") catch {};
                            pty.writeAllRaw(p.fd, buf) catch {};
                            pty.writeAllRaw(p.fd, "\x1b[201~") catch {};
                        } else {
                            pty.writeAllRaw(p.fd, buf) catch {};
                        }
                    }
                }
            },
            .mark_pane => {
                if (s.activePane(sess)) |p| {
                    sess.marked_pane = if (sess.marked_pane == p.id) null else p.id;
                }
            },
            .swap_marked => {
                const marked = sess.marked_pane orelse return;
                const active = s.activePane(sess) orelse return;
                if (marked == active.id) return;
                var stack = std.ArrayList(*layout.Node).empty;
                stack.append(s.alloc, win.tree) catch return;
                var found_m = false;
                var found_a = false;
                while (stack.items.len > 0) {
                    const n = stack.pop().?;
                    switch (n.kind) {
                        .leaf => |id| {
                            if (id == marked) { n.kind = .{ .leaf = active.id }; found_m = true; } else if (id == active.id) { n.kind = .{ .leaf = marked }; found_a = true; }
                        },
                        .split => |sp| {
                            stack.append(s.alloc, sp.right) catch {};
                            stack.append(s.alloc, sp.left) catch {};
                        },
                    }
                }
                if (found_m and found_a) s.relayout(sess) catch {};
            },
            .break_pane => {
                const active = s.activePane(sess) orelse return;
                if (win.popup) |pop| { if (pop.pane_id == active.id) return; }
                var ids = std.ArrayList(u32).empty;
                layout.collectIds(win.tree, &ids, s.alloc) catch return;
                if (ids.items.len <= 1) return;
                const replacement = layout.removeLeaf(win.tree, active.id, win.tree) orelse return;
                win.tree = replacement;
                win.zoomed = false;
                var ids2 = std.ArrayList(u32).empty;
                layout.collectIds(win.tree, &ids2, s.alloc) catch {};
                if (ids2.items.len > 0) win.active_pane = ids2.items[0];
                const w = s.alloc.create(Window) catch return;
                w.* = .{ .tree = layout.Node.leaf(s.alloc, active.id) catch return, .active_pane = active.id, .last_output = time(null) };
                active.window = w;
                sess.windows.append(s.alloc, w) catch return;
                sess.last_win = sess.active_win;
                sess.active_win = sess.windows.items.len - 1;
                s.sendFocus(active, true);
                s.relayout(sess) catch {};
            },
            .layout_tiled => {
                var ids = std.ArrayList(u32).empty;
                layout.collectIds(win.tree, &ids, s.alloc) catch return;
                if (ids.items.len <= 1) return;
                win.zoomed = false;
                win.tree = layout.buildTiled(s.alloc, ids.items) catch return;
                win.layout_preset = 0;
                s.relayout(sess) catch {};
            },
            .layout_even_h, .layout_even_v, .layout_main_h, .layout_main_v => {
                var ids = std.ArrayList(u32).empty;
                layout.collectIds(win.tree, &ids, s.alloc) catch return;
                if (ids.items.len <= 1) return;
                const preset: layout.Preset = switch (act) {
                    .layout_even_h => .even_h,
                    .layout_even_v => .even_v,
                    .layout_main_h => .main_h,
                    else => .main_v,
                };
                win.zoomed = false;
                win.tree = layout.buildPreset(s.alloc, preset, ids.items) catch return;
                win.layout_preset = @intFromEnum(preset);
                s.relayout(sess) catch {};
            },
            .layout_next => {
                var ids = std.ArrayList(u32).empty;
                layout.collectIds(win.tree, &ids, s.alloc) catch return;
                if (ids.items.len <= 1) return;
                win.zoomed = false;
                const presets = [_]layout.Preset{ .tiled, .even_h, .even_v, .main_h, .main_v };
                const next = ( @as(usize, win.layout_preset) + 1 ) % presets.len;
                win.tree = layout.buildPreset(s.alloc, presets[next], ids.items) catch return;
                win.layout_preset = @intCast(next);
                s.relayout(sess) catch {};
            },
            .swap_pane_up, .swap_pane_down => {
                var ids = std.ArrayList(u32).empty;
                layout.collectIds(win.tree, &ids, s.alloc) catch return;
                if (ids.items.len <= 1) return;
                var ai: usize = 0;
                var found = false;
                for (ids.items, 0..) |id, i| { if (id == win.active_pane) { ai = i; found = true; break; } }
                if (!found) return;
                const ni: usize = if (act == .swap_pane_up)
                    (if (ai == 0) ids.items.len - 1 else ai - 1)
                else
                    (ai + 1) % ids.items.len;
                const tmp = ids.items[ai]; ids.items[ai] = ids.items[ni]; ids.items[ni] = tmp;
                var idx: usize = 0;
                layout.rewriteIds(win.tree, ids.items, &idx);
                win.active_pane = ids.items[ni];
                s.relayout(sess) catch {};
            },
            .rotate_panes => {
                var ids = std.ArrayList(u32).empty;
                layout.collectIds(win.tree, &ids, s.alloc) catch return;
                if (ids.items.len <= 1) return;
                const first = ids.items[0];
                std.mem.copyForwards(u32, ids.items[0 .. ids.items.len - 1], ids.items[1..]);
                ids.items[ids.items.len - 1] = first;
                var idx: usize = 0;
                layout.rewriteIds(win.tree, ids.items, &idx);
                s.relayout(sess) catch {};
            },
            .last_window => {
                if (sess.windows.items.len == 0) return;
                const target = sess.last_win;
                if (target >= sess.windows.items.len or target == sess.active_win) return;
                const old_pane = s.activePane(sess);
                sess.last_win = sess.active_win;
                sess.active_win = target;
                const aw = sess.windows.items[sess.active_win]; aw.activity = false; aw.bell = false; aw.silence = false;
                if (old_pane) |p| s.sendFocus(p, false);
                if (s.activePane(sess)) |p| s.sendFocus(p, true);
                s.relayout(sess) catch {};
            },
            .last_pane => {
                const awin = activeWindow(sess) orelse return;
                const target = awin.last_pane;
                if (target == 0 or target == awin.active_pane) return;
                if (s.findPane(target)) |p| {
                    if (p.window != awin) return;
                    const old = awin.active_pane;
                    awin.last_pane = old;
                    awin.active_pane = target;
                    if (s.findPane(old)) |op| s.sendFocus(op, false);
                    s.sendFocus(p, true);
                    s.relayout(sess) catch {};
                }
            },
            .close_popup => {
                s.closePopup(sess, win);
            },
            .toggle_popup, .display_popup => {
                // no-payload toggle/default popup shell
                if (win.popup != null) s.closePopup(sess, win) else s.openPopup(sess, win, 0, 0, 0, 0, 0);
            },
            .select_layout => {}, // handled in handleFrame (payload)
            .resize_pane => {}, // handled in handleFrame (needs payload)
            .select_window => {}, // handled in handleFrame (needs payload)
            .rename_window => {}, // handled in handleFrame (needs payload)
            .rename_session => {}, // handled in handleFrame (needs payload)
            .pipe_pane => {}, // handled in handleFrame (needs payload)
            .move_window => {}, // handled in handleFrame (needs payload)
            .swap_window => {}, // handled in handleFrame (needs payload)
            .select_pane => {}, // handled in handleFrame (needs payload)
            .set_border_style => {}, // handled in handleFrame (payload)
            .join_pane => {}, // handled in handleFrame (payload)
        }
    }

    fn popupPane(s: *Server, win: *Window) ?*Pane {
        const pop = win.popup orelse return null;
        return s.findPane(pop.pane_id);
    }

    fn closePopup(s: *Server, sess: *Session, win: *Window) void {
        const pop = win.popup orelse return;
        win.popup = null;
        if (s.findPane(pop.pane_id)) |p| { s.sendFocus(p, false); s.destroyPaneRaw(p, true); }
        // restore focus to a tree pane
        if (s.findPane(win.active_pane) == null) {
            var ids = std.ArrayList(u32).empty;
            layout.collectIds(win.tree, &ids, s.alloc) catch {};
            if (ids.items.len > 0) win.active_pane = ids.items[0];
        }
        if (s.findPane(win.active_pane)) |p| s.sendFocus(p, true);
        s.relayout(sess) catch {};
    }

    fn openPopup(s: *Server, sess: *Session, win: *Window, w_req: u16, h_req: u16, x_req: u16, y_req: u16, style: u8) void {
        if (win.popup != null) { s.closePopup(sess, win); return; } // toggle behavior
        win.zoomed = false;
        const w: u16 = if (w_req > 0) @min(w_req, sess.cols -| 2) else @max(@as(u16, 20), sess.cols * 3 / 4);
        const h: u16 = if (h_req > 0) @min(h_req, sess.rows -| 2) else @max(@as(u16, 6), sess.rows * 2 / 3);
        const x: u16 = if (x_req > 0) @min(x_req, sess.cols -| w) else (sess.cols -| w) / 2;
        const y: u16 = if (y_req > 0) @min(y_req, sess.rows -| h) else (sess.rows -| h) / 2;
        const p = s.newPane(sess, win, w, h) catch return;
        p.window = win;
        p.rect = .{ .x = x, .y = y, .w = w, .h = h };
        p.grid.resize(@max(w, 1), @max(h, 1)) catch {};
        pty.setWinsize(p.fd, @max(w, 1), @max(h, 1));
        if (style != 0) p.border_style = style;
        const old = win.active_pane;
        win.popup = .{ .pane_id = p.id, .x = x, .y = y, .w = w, .h = h };
        win.last_pane = old;
        win.active_pane = p.id;
        if (s.findPane(old)) |op| s.sendFocus(op, false);
        s.sendFocus(p, true);
        s.sendSnapshot(sess) catch {};
    }

    fn joinPaneToWindow(s: *Server, sess: *Session, target_idx: u16) !void {
        if (target_idx >= sess.windows.items.len) return;
        const src_win = activeWindow(sess) orelse return;
        const dst_win = sess.windows.items[target_idx];
        if (src_win == dst_win) return;
        const pane = s.activePane(sess) orelse return;
        if (src_win.popup) |pop| { if (pop.pane_id == pane.id) return; }
        var src_ids = std.ArrayList(u32).empty;
        try layout.collectIds(src_win.tree, &src_ids, s.alloc);
        if (src_ids.items.len <= 1) return; // keep simple: don't remove last pane/window implicitly
        // attach to dst first
        if (!try layout.splitLeaf(dst_win.tree, dst_win.active_pane, true, pane.id, false, s.alloc)) return;
        // detach from src
        const replacement = layout.removeLeaf(src_win.tree, pane.id, src_win.tree) orelse return;
        src_win.tree = replacement;
        pane.window = dst_win;
        var ids2 = std.ArrayList(u32).empty;
        layout.collectIds(src_win.tree, &ids2, s.alloc) catch {};
        if (ids2.items.len > 0) src_win.active_pane = ids2.items[0];
        dst_win.last_pane = dst_win.active_pane;
        dst_win.active_pane = pane.id;
        if (sess.active_win != target_idx) sess.last_win = sess.active_win;
        sess.active_win = target_idx;
        dst_win.activity = false; dst_win.bell = false; dst_win.silence = false;
        s.sendFocus(pane, true);
        try s.relayout(sess);
    }

    /// Destroy a popup pane without touching the layout tree.
    fn destroyPaneRaw(s: *Server, pane: *Pane, kill_child: bool) void {
        const sess = pane.session;
        if (sess.copy) |cp| if (cp.pane == pane.id) { sess.copy = null; };
        if (sess.marked_pane) |mp| if (mp == pane.id) { sess.marked_pane = null; };
        if (pane.pipe_fd >= 0) { pty.closeFd(pane.pipe_fd); pane.pipe_fd = -1; }
        if (pane.fd >= 0) pty.closeFd(pane.fd);
        if (kill_child and pane.pid > 0) pty.killPid(pane.pid, 9);
        for (s.panes.items, 0..) |p, i| {
            if (p == pane) { _ = s.panes.swapRemove(i); break; }
        }
    }

    fn hitPane(s: *Server, sess: *Session, x: u16, y: u16) ?*Pane {
        const win = activeWindow(sess) orelse return null;
        // popup gets priority
        if (win.popup) |pop| {
            if (s.findPane(pop.pane_id)) |p| {
                if (x >= pop.x and x < pop.x + pop.w and y >= pop.y and y < pop.y + pop.h) return p;
            }
        }
        for (s.panes.items) |p| {
            if (p.session != sess or p.window != win) continue;
            const x0: u32 = p.rect.x;
            const y0: u32 = p.rect.y;
            if (x >= x0 and x < x0 + p.rect.w and y >= y0 and y < y0 + p.rect.h) return p;
        }
        return null;
    }

    fn yankCopy(s: *Server, sess: *Session) void {
        const cp = if (sess.copy) |*cp| cp else return;
        if (cp.anchor == null or posEq(cp.anchor.?, cp.cursor)) {
            sess.copy = null;
            s.sendSnapshot(sess) catch {};
            return;
        }
        const pane = s.findPane(cp.pane) orelse { sess.copy = null; return; };
        const g = pane.grid;
        const off: usize = cp.offset;
        const a = cp.anchor.?;
        const b = cp.cursor;
        // order endpoints for linear selection
        const a_first = (a.line < b.line) or (a.line == b.line and a.col <= b.col);
        const s0 = if (a_first) a else b;
        const s1 = if (a_first) b else a;
        const hlen: usize = if (g.history) |h| h.len else 0;
        const top_id: usize = hlen - @min(off, hlen);
        const y0 = s0.line -| top_id;
        var y1 = s1.line -| top_id;
        if (y1 >= g.rows) y1 = g.rows - 1;
        const x0 = @min(if (cp.linewise) 0 else s0.col, if (g.cols > 0) g.cols - 1 else 0);
        const x1 = @min(if (cp.linewise) (if (g.cols > 0) g.cols - 1 else 0) else s1.col, if (g.cols > 0) g.cols - 1 else 0);
        const linear = !cp.linewise and !cp.rect;
        const text = vt.selectionText(g, x0, x1, y0, y1, off, linear) catch return;
        if (sess.paste_buf) |old| s.alloc.free(old);
        sess.paste_buf = text;
        for (s.clients.items) |cl| {
            if (!attachedTo(cl, sess)) continue;
            s.sendFrame(cl.fd, .clipboard, text);
        }
        cp.anchor = null;
        sess.copy = null;
        s.sendSnapshot(sess) catch {};
    }

    fn handleMouse(s: *Server, sess: *Session, ev: protocol.MouseEvent, copy_on_select: bool) !void {
        if (ev.kind == protocol.MouseKind.release) sess.border_drag = false;
        if (sess.border_drag and ev.kind == protocol.MouseKind.drag) {
            if (activeWindow(sess)) |win| {
                if (layout.resizeAtLoose(win.tree, .{ .x = 0, .y = 0, .w = sess.cols, .h = sess.rows }, ev.x, ev.y)) {
                    win.zoomed = false;
                    s.relayout(sess) catch {};
                }
            }
            return;
        }
        const maybe_pane = s.hitPane(sess, ev.x, ev.y);
        if (maybe_pane == null) {
            if (ev.kind == protocol.MouseKind.press) {
                if (activeWindow(sess)) |win| {
                    if (layout.resizeAt(win.tree, .{ .x = 0, .y = 0, .w = sess.cols, .h = sess.rows }, ev.x, ev.y)) {
                        sess.border_drag = true;
                        win.zoomed = false;
                        s.relayout(sess) catch {};
                    }
                }
            }
            return;
        }
        const pane = maybe_pane.?;
        const win = pane.window;
        const g = pane.grid;
        const vp = VPos{ .row = ev.y - pane.rect.y, .col = ev.x - pane.rect.x };
        const shift = ev.mods & protocol.MouseMods.shift != 0;

        // App tracks the mouse: forward (Shift is the local-selection override).
        if (!shift and g.mouse_mode != 0) {
            var out = std.ArrayList(u8).empty;
            defer out.deinit(s.alloc);
            try encodeMouse(&out, s.alloc, g, .{ .kind = ev.kind, .button = ev.button, .mods = ev.mods, .x = @intCast(vp.col), .y = @intCast(vp.row) });
            if (out.items.len > 0) pty.writeAllRaw(pane.fd, out.items) catch {};
            return;
        }
        if (copy_on_select and ev.kind == protocol.MouseKind.release) {
            if (sess.copy) |cp| {
                if (cp.pane == pane.id) {
                    if (cp.anchor) |anch| {
                        if (!posEq(anch, cp.cursor)) {
                            s.yankCopy(sess);
                            return;
                        }
                    }
                }
            }
        }

        if (win.active_pane != pane.id) {
            const old = win.active_pane;
            win.last_pane = old;
            win.active_pane = pane.id;
            if (s.findPane(old)) |p| s.sendFocus(p, false);
            s.sendFocus(pane, true);
        }
        switch (ev.kind) {
            protocol.MouseKind.press => {
                if (ev.button == 2) {
                    if (sess.copy) |*cp| {
                        if (cp.pane == pane.id) {
                            sess.copy = null;
                            try s.sendSnapshot(sess);
                        }
                    }
                    return;
                }
                const off: usize = if (sess.copy) |cp| (if (cp.pane == pane.id) cp.offset else 0) else 0;
                const pos = cellPos(g, off, vp.row, vp.col);
                // A second press on an unextended one-cell selection = double click.
                var dbl = false;
                var triple = false;
                if (sess.copy) |cp| {
                    if (cp.pane == pane.id and cp.anchor != null and posEq(cp.anchor.?, pos) and posEq(cp.cursor, pos)) {
                        dbl = true;
                    } else if (cp.pane == pane.id and cp.anchor != null and !posEq(cp.anchor.?, cp.cursor)) {
                        const wb = wordBounds(g, cp.offset, pos);
                        if (posEq(cp.anchor.?, wb.start) and posEq(cp.cursor, wb.end)) triple = true;
                    }
                }
                if (sess.copy == null or sess.copy.?.pane != pane.id) {
                    sess.copy = .{ .pane = pane.id, .offset = 0, .cursor = pos, .want_col = pos.col, .anchor = pos };
                } else if (sess.copy) |*cp| {
                    cp.cursor = pos;
                    cp.anchor = pos;
                    cp.linewise = false;
                    cp.wordwise = false;
                    cp.want_col = pos.col;
                }
                if (dbl) {
                    if (sess.copy) |*cp| {
                        const wb = wordBounds(g, cp.offset, pos);
                        cp.anchor = wb.start;
                        cp.cursor = wb.end;
                        cp.want_col = wb.end.col;
                        cp.wordwise = true;
                        cp.origin_a = wb.start;
                        cp.origin_b = wb.end;
                    }
                } else if (triple) {
                    if (sess.copy) |*cp| {
                        cp.anchor = .{ .line = pos.line, .col = 0 };
                        cp.cursor = .{ .line = pos.line, .col = g.cols - 1 };
                        cp.want_col = cp.cursor.col;
                        cp.linewise = true;
                        cp.wordwise = false;
                    }
                }
                try s.sendSnapshot(sess);
            },
            protocol.MouseKind.drag => {
                if (sess.copy) |*cp| {
                    if (cp.pane == pane.id) {
                        const p = cellPos(g, cp.offset, vp.row, vp.col);
                        if (cp.wordwise) {
                            const wb = wordBounds(g, cp.offset, p);
                            if (posLt(wb.start, cp.origin_a)) {
                                cp.anchor = wb.start;
                                cp.cursor = cp.origin_b;
                            } else if (posLt(cp.origin_b, wb.end)) {
                                cp.anchor = cp.origin_a;
                                cp.cursor = wb.end;
                            } else {
                                cp.anchor = cp.origin_a;
                                cp.cursor = cp.origin_b;
                            }
                        } else {
                            cp.cursor = p;
                        }
                        cp.want_col = cp.cursor.col;
                        try s.sendSnapshot(sess);
                    }
                }
            },
            protocol.MouseKind.wheel_up, protocol.MouseKind.wheel_down => {
                if (g.alt or g.history == null) return; // no scrollback on the alt screen
                const up = ev.kind == protocol.MouseKind.wheel_up;
                if (sess.copy == null or sess.copy.?.pane != pane.id) {
                    const p0 = cellPos(g, 0, vp.row, vp.col);
                    sess.copy = .{ .pane = pane.id, .offset = 0, .cursor = p0, .want_col = p0.col };
                }
                if (sess.copy) |*cp| {
                    const hlen: usize = if (g.history) |h| h.len else 0;
                    if (up) {
                        cp.offset = @min(cp.offset + 3, hlen);
                    } else {
                        if (cp.offset == 0) { sess.copy = null; try s.sendSnapshot(sess); return; }
                        cp.offset -|= 3;
                    }
                }
                try s.sendSnapshot(sess);
            },
            else => {},
        }
    }

    fn handleHello(s: *Server, cl: *Client, payload: []const u8) !void {
        const h = protocol.parseHello(payload) catch {
            s.sendText(cl.fd, .err, "bad hello");
            return;
        };
        s.served = true;
        cl.greeted = true;
        if (h.name.len > 64) { s.sendText(cl.fd, .err, "name too long"); return; }
        const cols = clampSize(h.cols, 80);
        const rows = clampSize(h.rows, 24);
        switch (h.mode) {
            .attach => {
                const sess = s.findSession(h.name) orelse try s.newSession(h.name, cols, rows, if (h.dir.len > 0) h.dir else null);
                if (h.detach_others) {
                    for (s.clients.items) |c2| {
                        if (c2 == cl or !c2.attached) continue;
                        if (c2.session_name) |sn| {
                            if (std.mem.eql(u8, sn, sess.name)) {
                                s.sendText(c2.fd, .exit, "detached");
                                c2.attached = false;
                                c2.close_after = true;
                            }
                        }
                    }
                }
                cl.session_name = sess.name;
                cl.attached = true;
                cl.readonly = h.readonly;
                cl.copy_on_select = h.copy_on_select;
                cl.cols = cols;
                cl.rows = rows;
                sess.border_style = h.border_style;
                sess.copy = null; // a new attachment always starts live
                s.recomputeSize(sess);
                try s.relayout(sess);
                if (s.activePane(sess)) |p| s.sendFocus(p, true);
            },
            .command => {
                switch (h.cmd) {
                    .list_sessions => {
                        var out = std.ArrayList(u8).empty;
                        defer out.deinit(s.alloc);
                        for (s.sessions.items) |sess| {
                            var attached: usize = 0;
                            for (s.clients.items) |ccl| { if (attachedTo(ccl, sess)) attached += 1; }
                            const is_current = if (cl.session_name) |sn| std.mem.eql(u8, sn, sess.name) else false;
                            try out.appendSlice(s.alloc, sess.name);
                            var tmp: [160]u8 = undefined;
                            const ws: []const u8 = if (sess.windows.items.len == 1) "window" else "windows";
                            const line = if (attached > 1 and is_current)
                                (std.fmt.bufPrint(&tmp, ": {d} {s} (attached:{d}, current) [{d}x{d}]\n", .{ sess.windows.items.len, ws, attached, sess.cols, sess.rows }) catch "")
                            else if (attached > 1)
                                (std.fmt.bufPrint(&tmp, ": {d} {s} (attached:{d}) [{d}x{d}]\n", .{ sess.windows.items.len, ws, attached, sess.cols, sess.rows }) catch "")
                            else if (attached == 1 and is_current)
                                (std.fmt.bufPrint(&tmp, ": {d} {s} (attached, current) [{d}x{d}]\n", .{ sess.windows.items.len, ws, sess.cols, sess.rows }) catch "")
                            else if (attached == 1)
                                (std.fmt.bufPrint(&tmp, ": {d} {s} (attached) [{d}x{d}]\n", .{ sess.windows.items.len, ws, sess.cols, sess.rows }) catch "")
                            else if (is_current)
                                (std.fmt.bufPrint(&tmp, ": {d} {s} (current) [{d}x{d}]\n", .{ sess.windows.items.len, ws, sess.cols, sess.rows }) catch "")
                            else
                                (std.fmt.bufPrint(&tmp, ": {d} {s} [{d}x{d}]\n", .{ sess.windows.items.len, ws, sess.cols, sess.rows }) catch "");
                            try out.appendSlice(s.alloc, line);
                        }
                        if (out.items.len == 0) try out.appendSlice(s.alloc, "no sessions\n");
                        s.sendText(cl.fd, .result, out.items);
                        cl.close_after = true;
                    },
                    .list_clients => {
                        var out = std.ArrayList(u8).empty;
                        defer out.deinit(s.alloc);
                        for (s.clients.items) |ccl| {
                            if (!ccl.attached) continue;
                            const sname = ccl.session_name orelse "(none)";
                            const is_current = ccl == cl;
                            var tmp: [160]u8 = undefined;
                            const line = std.fmt.bufPrint(&tmp, "{s}: fd={d} [{d}x{d}]{s}{s}\n", .{ sname, ccl.fd, ccl.cols, ccl.rows, if (ccl.readonly) " (readonly)" else "", if (is_current) " (current)" else "" }) catch "";
                            try out.appendSlice(s.alloc, line);
                        }
                        if (out.items.len == 0) try out.appendSlice(s.alloc, "no clients\n");
                        s.sendText(cl.fd, .result, out.items);
                        cl.close_after = true;
                    },
                    .show_buffer => {
                        const name = if (h.name.len > 0) h.name else "default";
                        const sess = s.findSession(name) orelse { s.sendText(cl.fd, .err, "no such session"); cl.close_after = true; return; };
                        s.sendText(cl.fd, .result, sess.paste_buf orelse "");
                        cl.close_after = true;
                    },
                    .clear_buffer => {
                        const name = if (h.name.len > 0) h.name else "default";
                        const sess = s.findSession(name) orelse { s.sendText(cl.fd, .err, "no such session"); cl.close_after = true; return; };
                        if (sess.paste_buf) |b| { s.alloc.free(b); sess.paste_buf = null; }
                        s.sendText(cl.fd, .result, "ok");
                        cl.close_after = true;
                    },
                    .detach_session => {
                        const name = if (h.name.len > 0) h.name else "default";
                        const sess = s.findSession(name) orelse { s.sendText(cl.fd, .err, "no such session"); cl.close_after = true; return; };
                        for (s.clients.items) |ccl| {
                            if (!attachedTo(ccl, sess)) continue;
                            s.sendText(ccl.fd, .exit, "detached");
                            ccl.attached = false;
                            ccl.close_after = true;
                        }
                        sess.copy = null;
                        s.recomputeSize(sess);
                        s.relayout(sess) catch {};
                        s.sendText(cl.fd, .result, "ok");
                        cl.close_after = true;
                    },
                    .set_buffer => {
                        const name = if (h.name.len > 0) h.name else "default";
                        const sess = s.findSession(name) orelse { s.sendText(cl.fd, .err, "no such session"); cl.close_after = true; return; };
                        if (sess.paste_buf) |b| s.alloc.free(b);
                        sess.paste_buf = if (h.dir.len > 0) (s.alloc.dupe(u8, h.dir) catch null) else null;
                        s.sendText(cl.fd, .result, "ok");
                        cl.close_after = true;
                    },
                    .has_session => {
                        if (s.findSession(h.name) == null) s.sendText(cl.fd, .err, "no such session") else s.sendText(cl.fd, .result, "ok");
                        cl.close_after = true;
                    },
                    .kill_session => {
                        const sess = s.findSession(h.name) orelse {
                            s.sendText(cl.fd, .err, "no such session");
                            cl.close_after = true;
                            return;
                        };
                        s.killSession(sess);
                        s.sendText(cl.fd, .result, "killed");
                        cl.close_after = true;
                    },
                    .kill_server => {
                        s.sendText(cl.fd, .result, "killing server");
                        cl.close_after = true;
                        s.exit = true;
                    },
                    .new_session => {
                        if (s.findSession(h.name) != null) {
                            s.sendText(cl.fd, .result, "warning: session exists");
                        } else {
                            const cwd: ?[]const u8 = if (h.dir.len > 0) h.dir else null;
                            _ = try s.newSession(h.name, cols, rows, cwd);
                            s.sendText(cl.fd, .result, "created");
                        }
                        cl.close_after = true;
                    },
                    .new_window => {
                        const t = s.resolveTarget(if (h.name.len > 0) h.name else "default") orelse { s.sendText(cl.fd, .err, "no such session"); cl.close_after = true; return; };
                        var cwd: ?[]const u8 = null;
                        var wname: []const u8 = "";
                        if (h.dir.len > 0) {
                            if (std.mem.indexOfScalar(u8, h.dir, 0)) |nul| {
                                cwd = if (nul > 0) h.dir[0..nul] else null;
                                wname = h.dir[nul + 1 ..];
                            } else {
                                cwd = h.dir;
                            }
                        }
                        const win = s.newWindow(t.sess, std.math.cast(u16, t.sess.cols) orelse 80, std.math.cast(u16, t.sess.rows) orelse 24, cwd) catch { s.sendText(cl.fd, .err, "failed"); cl.close_after = true; return; };
                        if (wname.len > 0) {
                            if (win.name.len > 0) s.alloc.free(win.name);
                            win.name = s.alloc.dupe(u8, wname) catch win.name;
                            win.manual_name = true;
                        }
                        t.sess.active_win = t.sess.windows.items.len - 1;
                        s.relayout(t.sess) catch {};
                        s.sendText(cl.fd, .result, "created");
                        cl.close_after = true;
                    },
                    .kill_window, .kill_pane => {
                        const t = s.resolveTarget(h.name) orelse { s.sendText(cl.fd, .err, "no such target"); cl.close_after = true; return; };
                        if (h.cmd == .kill_pane) {
                            const p = t.pane orelse { s.sendText(cl.fd, .err, "no such pane"); cl.close_after = true; return; };
                            s.destroyPane(p, true);
                        } else {
                            const win = t.win orelse { s.sendText(cl.fd, .err, "no such window"); cl.close_after = true; return; };
                            var ids = std.ArrayList(u32).empty;
                            layout.collectIds(win.tree, &ids, s.alloc) catch {};
                            for (t.sess.windows.items, 0..) |w, i| { if (w == win) {
                                const last = t.sess.windows.items.len - 1;
                                if (t.sess.last_win == last and i != last) t.sess.last_win = i;
                                if (t.sess.last_win == i) t.sess.last_win = if (t.sess.active_win != i) t.sess.active_win else 0;
                                if (t.sess.active_win == last and i != last) t.sess.active_win = i;
                                _ = t.sess.windows.swapRemove(i);
                                break;
                            } }
                            for (ids.items) |id| {
                                if (s.findPane(id)) |p| {
                                    pty.closeFd(p.fd);
                                    pty.killPid(p.pid, 9);
                                    for (s.panes.items, 0..) |pp, idx| { if (pp == p) { _ = s.panes.swapRemove(idx); break; } }
                                }
                            }
                            if (t.sess.windows.items.len == 0) { s.removeSession(t.sess); } else {
                                if (t.sess.active_win >= t.sess.windows.items.len) t.sess.active_win = t.sess.windows.items.len - 1;
                                if (t.sess.last_win >= t.sess.windows.items.len) t.sess.last_win = t.sess.windows.items.len - 1;
                                s.relayout(t.sess) catch {};
                            }
                        }
                        s.sendText(cl.fd, .result, "killed");
                        cl.close_after = true;
                    },
                    .select_window => {
                        const t = s.resolveTarget(h.name) orelse { s.sendText(cl.fd, .err, "no such target"); cl.close_after = true; return; };
                        const win = t.win orelse { s.sendText(cl.fd, .err, "no such window"); cl.close_after = true; return; };
                        const old_pane = s.activePane(t.sess);
                        for (t.sess.windows.items, 0..) |w, i| if (w == win) {
                            if (i != t.sess.active_win) t.sess.last_win = t.sess.active_win;
                            t.sess.active_win = i;
                            w.activity = false; w.bell = false; w.silence = false;
                            break;
                        };
                        if (old_pane) |p| s.sendFocus(p, false);
                        if (s.activePane(t.sess)) |p| s.sendFocus(p, true);
                        s.relayout(t.sess) catch {};
                        s.sendSnapshot(t.sess) catch {};
                        s.sendText(cl.fd, .result, "ok");
                        cl.close_after = true;
                    },
                    .select_pane => {
                        const t = s.resolveTarget(h.name) orelse { s.sendText(cl.fd, .err, "no such target"); cl.close_after = true; return; };
                        const p = t.pane orelse { s.sendText(cl.fd, .err, "no such pane"); cl.close_after = true; return; };
                        if (t.win) |win| {
                            if (win.active_pane != p.id) {
                                const old = win.active_pane;
                                win.last_pane = old;
                                if (s.findPane(old)) |op| s.sendFocus(op, false);
                                s.sendFocus(p, true);
                                win.active_pane = p.id;
                            }
                        }
                        s.relayout(t.sess) catch {};
                        s.sendSnapshot(t.sess) catch {};
                        s.sendText(cl.fd, .result, "ok");
                        cl.close_after = true;
                    },
                    .next_window, .prev_window => {
                        const t = s.resolveTarget(if (h.name.len > 0) h.name else "default") orelse { s.sendText(cl.fd, .err, "no such session"); cl.close_after = true; return; };
                        const old_pane = s.activePane(t.sess);
                        const n = t.sess.windows.items.len;
                        if (n > 0) {
                            t.sess.last_win = t.sess.active_win;
                            t.sess.active_win = if (h.cmd == .next_window) (t.sess.active_win + 1) % n else (t.sess.active_win + n - 1) % n;
                            const aw = t.sess.windows.items[t.sess.active_win];
                            aw.activity = false; aw.bell = false; aw.silence = false;
                        }
                        if (old_pane) |p| s.sendFocus(p, false);
                        if (s.activePane(t.sess)) |p| s.sendFocus(p, true);
                        s.relayout(t.sess) catch {};
                        s.sendSnapshot(t.sess) catch {};
                        s.sendText(cl.fd, .result, "ok");
                        cl.close_after = true;
                    },
                    .rename_session => {
                        const sess = s.findSession(h.name) orelse { s.sendText(cl.fd, .err, "no such session"); cl.close_after = true; return; };
                        if (h.dir.len == 0) { s.sendText(cl.fd, .err, "missing name"); cl.close_after = true; return; }
                        if (s.findSession(h.dir) != null) { s.sendText(cl.fd, .err, "session exists"); cl.close_after = true; return; }
                        const nn = s.alloc.dupe(u8, h.dir) catch { s.sendText(cl.fd, .err, "oom"); cl.close_after = true; return; };
                        // update attached clients
                        for (s.clients.items) |ccl| {
                            if (ccl.session_name) |sn| if (std.mem.eql(u8, sn, sess.name)) {
                                const newn = s.alloc.dupe(u8, nn) catch continue;
                                s.alloc.free(sn);
                                ccl.session_name = newn;
                            };
                        }
                        s.alloc.free(sess.name);
                        sess.name = nn;
                        s.sendSnapshot(sess) catch {};
                        s.sendText(cl.fd, .result, "ok");
                        cl.close_after = true;
                    },
                    .rename_window => {
                        const t = s.resolveTarget(h.name) orelse { s.sendText(cl.fd, .err, "no such target"); cl.close_after = true; return; };
                        const win = t.win orelse { s.sendText(cl.fd, .err, "no such window"); cl.close_after = true; return; };
                        const nn = s.alloc.dupe(u8, h.dir) catch { s.sendText(cl.fd, .err, "oom"); cl.close_after = true; return; };
                        if (win.name.len > 0) s.alloc.free(win.name);
                        win.name = nn;
                        win.manual_name = h.dir.len > 0;
                        s.sendSnapshot(t.sess) catch {};
                        s.sendText(cl.fd, .result, "ok");
                        cl.close_after = true;
                    },
                    .list_windows => {
                        const t = s.resolveTarget(if (h.name.len > 0) h.name else "default") orelse { s.sendText(cl.fd, .err, "no such session"); cl.close_after = true; return; };
                        var out = std.ArrayList(u8).empty;
                        defer out.deinit(s.alloc);
                        for (t.sess.windows.items, 0..) |w, i| {
                            var pane_count: usize = 0;
                            var dead_count: usize = 0;
                            var has_marked = false;
                            var has_copy = false;
                            var has_pipe = false;
                            for (s.panes.items) |p| {
                                if (p.session == t.sess and p.window == w) {
                                    if (p.dead) dead_count += 1 else pane_count += 1;
                                    if (t.sess.marked_pane) |mp| { if (mp == p.id) has_marked = true; }
                                    if (t.sess.copy) |cp| { if (cp.pane == p.id) has_copy = true; }
                                    if (p.pipe_fd >= 0) has_pipe = true;
                                }
                            }
                            const is_last = i == t.sess.last_win and t.sess.windows.items.len > 1 and i != t.sess.active_win;
                            var tmp: [384]u8 = undefined;
                            const ps: []const u8 = if (pane_count == 1) "pane" else "panes";
                            const line = if (dead_count > 0)
                                (std.fmt.bufPrint(&tmp, "{d}: {s}{s}{s}{s}{s}{s}{s}{s}{s}{s}{s}{s}{s}{s} ({d} {s}, {d} dead) [{d}x{d}]\n", .{ i, if (w.name.len > 0) w.name else "(unnamed)", if (i == t.sess.active_win) " (active)" else "", if (is_last) " (last)" else "", if (w.zoomed) " (zoomed)" else "", if (w.sync) " (sync)" else "", if (w.activity) " (activity)" else "", if (w.bell) " (bell)" else "", if (w.silence) " (silence)" else "", if (has_marked) " (marked)" else "", if (has_copy) " (copy)" else "", if (has_pipe) " (pipe)" else "", if (w.manual_name) " (named)" else "", if (w.remain_on_exit != 0) " (remain)" else "", if (w.popup != null) " (popup)" else "", pane_count, ps, dead_count, t.sess.cols, t.sess.rows }) catch "")
                            else
                                (std.fmt.bufPrint(&tmp, "{d}: {s}{s}{s}{s}{s}{s}{s}{s}{s}{s}{s}{s}{s}{s} ({d} {s}) [{d}x{d}]\n", .{ i, if (w.name.len > 0) w.name else "(unnamed)", if (i == t.sess.active_win) " (active)" else "", if (is_last) " (last)" else "", if (w.zoomed) " (zoomed)" else "", if (w.sync) " (sync)" else "", if (w.activity) " (activity)" else "", if (w.bell) " (bell)" else "", if (w.silence) " (silence)" else "", if (has_marked) " (marked)" else "", if (has_copy) " (copy)" else "", if (has_pipe) " (pipe)" else "", if (w.manual_name) " (named)" else "", if (w.remain_on_exit != 0) " (remain)" else "", if (w.popup != null) " (popup)" else "", pane_count, ps, t.sess.cols, t.sess.rows }) catch "");
                            try out.appendSlice(s.alloc, line);
                        }
                        if (out.items.len == 0) try out.appendSlice(s.alloc, "no windows\n");
                        s.sendText(cl.fd, .result, out.items);
                        cl.close_after = true;
                    },
                    .list_panes => {
                        const t = s.resolveTarget(if (h.name.len > 0) h.name else "default") orelse { s.sendText(cl.fd, .err, "no such session"); cl.close_after = true; return; };
                        var out = std.ArrayList(u8).empty;
                        defer out.deinit(s.alloc);
                        const win = t.win orelse { s.sendText(cl.fd, .result, "no panes\n"); cl.close_after = true; return; };
                        var win_idx: usize = 0;
                        for (t.sess.windows.items, 0..) |w, i| { if (w == win) { win_idx = i; break; } }
                        var idx: usize = 0;
                        for (s.panes.items) |p| {
                            if (p.session != t.sess or p.window != win) continue;
                            var tmp: [512]u8 = undefined;
                            const title = if (p.grid.title.len > 0) p.grid.title else if (!p.dead and p.pid > 0) s.paneComm(p) else "";
                            const cwd = if (!p.dead and p.pid > 0) s.paneCwd(p) else "";
                            const marked = if (t.sess.marked_pane) |mp| mp == p.id else false;
                            const zoomed = win.zoomed and p.id == win.active_pane;
                            const in_copy = if (t.sess.copy) |cp| cp.pane == p.id else false;
                            const is_last = win.last_pane != 0 and p.id == win.last_pane and p.id != win.active_pane;
                            const dead_s: []const u8 = if (p.dead and p.grid.title.len > 0) p.grid.title else "dead";
                            const show_title = title.len > 0 and !(p.dead and p.grid.title.len > 0);
                            const line = std.fmt.bufPrint(&tmp, "{d}.{d}: pid={d} id={d} [{d}x{d}]{s}{s}{s}{s}{s}{s}{s}{s}{s}{s}{s}{s}{s}{s}\n", .{ win_idx, idx, p.pid, p.id, p.grid.cols, p.grid.rows, if (p.id == win.active_pane) " (active)" else "", if (is_last) " (last)" else "", if (p.dead) " (" else "", if (p.dead) dead_s else "", if (p.dead) ")" else "", if (zoomed) " (zoomed)" else "", if (marked) " (marked)" else "", if (in_copy) " (copy)" else "", if (win.sync) " (sync)" else "", if (p.pipe_fd >= 0) " (pipe)" else "", if (show_title) " " else "", if (show_title) title else "", if (cwd.len > 0) " " else "", if (cwd.len > 0) cwd else "" }) catch
                                (std.fmt.bufPrint(&tmp, "{d}.{d}: pid={d} id={d} [{d}x{d}]{s}{s}{s}{s}{s}{s}{s}{s}{s}{s}\n", .{ win_idx, idx, p.pid, p.id, p.grid.cols, p.grid.rows, if (p.id == win.active_pane) " (active)" else "", if (is_last) " (last)" else "", if (p.dead) " (" else "", if (p.dead) dead_s else "", if (p.dead) ")" else "", if (zoomed) " (zoomed)" else "", if (marked) " (marked)" else "", if (in_copy) " (copy)" else "", if (win.sync) " (sync)" else "", if (p.pipe_fd >= 0) " (pipe)" else "" }) catch "");
                            try out.appendSlice(s.alloc, line);
                            idx += 1;
                        }
                        if (out.items.len == 0) try out.appendSlice(s.alloc, "no panes\n");
                        s.sendText(cl.fd, .result, out.items);
                        cl.close_after = true;
                    },
                    .send_keys => {
                        const t = s.resolveTarget(h.name) orelse { s.sendText(cl.fd, .err, "no such target"); cl.close_after = true; return; };
                        const p = t.pane orelse { s.sendText(cl.fd, .err, "no such pane"); cl.close_after = true; return; };
                        if (!p.dead and h.dir.len > 0) pty.writeAllRaw(p.fd, h.dir) catch {};
                        s.sendText(cl.fd, .result, "ok");
                        cl.close_after = true;
                    },
                    .capture_pane => {
                        const t = s.resolveTarget(h.name) orelse { s.sendText(cl.fd, .err, "no such target"); cl.close_after = true; return; };
                        const p = t.pane orelse { s.sendText(cl.fd, .err, "no such pane"); cl.close_after = true; return; };
                        var out = std.ArrayList(u8).empty;
                        defer out.deinit(s.alloc);
                        const g = p.grid;
                        const hlen: usize = if (g.history) |hist| hist.len else 0;
                        var li: usize = 0;
                        while (li < hlen + g.rows) : (li += 1) {
                            var x: usize = 0;
                            while (x < g.cols) : (x += 1) {
                                const cell = absCell(g, li, x);
                                var ub: [4]u8 = undefined;
                                const cp: u21 = if (cell.cp == 0) ' ' else @intCast(cell.cp);
                                const n = std.unicode.utf8Encode(cp, &ub) catch 0;
                                if (n > 0) try out.appendSlice(s.alloc, ub[0..n]);
                            }
                            while (out.items.len > 0 and out.items[out.items.len - 1] == ' ') _ = out.pop();
                            try out.append(s.alloc, '\n');
                        }
                        while (out.items.len > 0 and out.items[out.items.len - 1] == '\n') _ = out.pop();
                        if (out.items.len > 0) try out.append(s.alloc, '\n');
                        s.sendText(cl.fd, .result, out.items);
                        cl.close_after = true;
                    },
                    .display_message => {
                        const t = s.resolveTarget(if (h.name.len > 0) h.name else "default") orelse { s.sendText(cl.fd, .err, "no such session"); cl.close_after = true; return; };
                        if (h.dir.len > 0) {
                            var out = std.ArrayList(u8).empty;
                            defer out.deinit(s.alloc);
                            s.expandDisplay(t.sess, h.dir, &out) catch {
                                s.sendText(cl.fd, .result, h.dir);
                                cl.close_after = true;
                                return;
                            };
                            s.sendText(cl.fd, .result, out.items);
                        } else {
                            const win = t.win;
                            const wname = if (win) |w| (if (w.name.len > 0) w.name else "(unnamed)") else "(none)";
                            var tmp: [128]u8 = undefined;
                            const msg = std.fmt.bufPrint(&tmp, "{s}:{s}", .{ t.sess.name, wname }) catch t.sess.name;
                            s.sendText(cl.fd, .result, msg);
                        }
                        cl.close_after = true;
                    },
                    .do_action => {
                        const t = s.resolveTarget(if (h.name.len > 0) h.name else "default") orelse { s.sendText(cl.fd, .err, "no such session"); cl.close_after = true; return; };
                        if (h.dir.len == 0) { s.sendText(cl.fd, .err, "missing action"); cl.close_after = true; return; }
                        const act: protocol.Action = @enumFromInt(h.dir[0]);
                        const adir = h.dir;
                        if (act == .resize_pane) {
                            if (adir.len >= 3) {
                                const dir = adir[1];
                                const pct: u16 = @min(@as(u16, adir[2]), 100);
                                const d: u16 = @max(10, pct * 10);
                                const win = activeWindow(t.sess) orelse { s.sendText(cl.fd, .err, "no window"); cl.close_after = true; return; };
                                win.zoomed = false;
                                if (layout.grow(win.tree, win.active_pane, dir, d)) s.relayout(t.sess) catch {};
                            }
                        } else if (act == .select_layout) {
                            const layout_name = adir[1..];
                            const win2 = activeWindow(t.sess) orelse { s.sendText(cl.fd, .err, "no window"); cl.close_after = true; return; };
                            var ids = std.ArrayList(u32).empty;
                            layout.collectIds(win2.tree, &ids, s.alloc) catch {};
                            if (ids.items.len > 0) {
                                if (layout.presetFromName(layout_name)) |preset| {
                                    win2.zoomed = false;
                                    win2.tree = layout.buildPreset(s.alloc, preset, ids.items) catch { s.sendText(cl.fd, .err, "layout failed"); cl.close_after = true; return; };
                                    win2.layout_preset = @intFromEnum(preset);
                                    s.relayout(t.sess) catch {};
                                } else if (layout.parseLayoutString(layout_name, s.alloc)) |tree| {
                                    var ids2 = std.ArrayList(u32).empty;
                                    defer ids2.deinit(s.alloc);
                                    layout.collectIds(tree, &ids2, s.alloc) catch { layout.freeTree(s.alloc, tree); s.sendText(cl.fd, .err, "bad layout"); cl.close_after = true; return; };
                                    var ok = ids2.items.len == ids.items.len;
                                    if (ok) outer: for (ids.items) |id| { for (ids2.items) |id2| { if (id2 == id) continue :outer; } ok = false; break; };
                                    if (ok) {
                                        win2.zoomed = false;
                                        win2.layout_preset = 0;
                                        win2.tree = tree;
                                        s.relayout(t.sess) catch {};
                                    } else { layout.freeTree(s.alloc, tree); s.sendText(cl.fd, .err, "bad layout"); cl.close_after = true; return; }
                                } else |_| { s.sendText(cl.fd, .err, "bad layout"); cl.close_after = true; return; }
                            }
                        } else if (act == .display_popup) {
                            const win2 = activeWindow(t.sess) orelse { s.sendText(cl.fd, .err, "no window"); cl.close_after = true; return; };
                            var w: u16 = 0; var hh: u16 = 0; var px: u16 = 0; var py: u16 = 0; var style: u8 = 0;
                            if (adir.len >= 5) { w = std.mem.readInt(u16, adir[1..3], .little); hh = std.mem.readInt(u16, adir[3..5], .little); }
                            if (adir.len >= 10) { px = std.mem.readInt(u16, adir[5..7], .little); py = std.mem.readInt(u16, adir[7..9], .little); style = adir[9]; }
                            s.openPopup(t.sess, win2, w, hh, px, py, style);
                        } else if (act == .set_border_style) {
                            if (adir.len >= 2) {
                                const st = adir[1];
                                const scope: u8 = if (adir.len >= 3) adir[2] else 0;
                                if (scope == 1) { if (s.activePane(t.sess)) |p| p.border_style = st; }
                                else { if (st <= 4) t.sess.border_style = st; }
                                s.relayout(t.sess) catch {};
                            }
                        } else if (act == .select_pane) {
                            if (adir.len >= 5) {
                                const pane_id = std.mem.readInt(u32, adir[1..5], .little);
                                if (activeWindow(t.sess)) |win2| {
                                    if (s.findPane(pane_id)) |p| if (p.window == win2) {
                                        const old = win2.active_pane; win2.active_pane = pane_id;
                                        if (old != pane_id) { if (s.findPane(old)) |op| s.sendFocus(op, false); s.sendFocus(p, true); }
                                        s.relayout(t.sess) catch {};
                                    };
                                }
                            }
                        } else if (act == .join_pane) {
                            if (adir.len >= 3) {
                                const target_idx = std.mem.readInt(u16, adir[1..3], .little);
                                s.joinPaneToWindow(t.sess, target_idx) catch {};
                            }
                        } else if (act == .move_window) {
                            const target_name = adir[1..];
                            if (target_name.len > 0 and target_name.len <= 64) {
                                const win2 = activeWindow(t.sess) orelse { s.sendText(cl.fd, .err, "no window"); cl.close_after = true; return; };
                                const target = s.findSession(target_name) orelse { s.sendText(cl.fd, .err, "no such session"); cl.close_after = true; return; };
                                if (target != t.sess) {
                                    for (t.sess.windows.items, 0..) |w, i| { if (w == win2) {
                                        _ = t.sess.windows.orderedRemove(i);
                                        if (t.sess.active_win > i) { t.sess.active_win -= 1; } else if (t.sess.active_win == i and t.sess.active_win >= t.sess.windows.items.len and t.sess.windows.items.len > 0) { t.sess.active_win = t.sess.windows.items.len - 1; }
                                        if (t.sess.last_win == i) t.sess.last_win = t.sess.active_win else if (t.sess.last_win > i) t.sess.last_win -= 1;
                                        break;
                                    } }
                                    for (s.panes.items) |pp| if (pp.window == win2) { pp.session = target; };
                                    target.windows.append(s.alloc, win2) catch { s.sendText(cl.fd, .err, "failed"); cl.close_after = true; return; };
                                    target.active_win = target.windows.items.len - 1;
                                    if (t.sess.windows.items.len == 0) { s.removeSession(t.sess); } else {
                                        if (t.sess.active_win >= t.sess.windows.items.len) t.sess.active_win = t.sess.windows.items.len - 1;
                                        if (t.sess.last_win >= t.sess.windows.items.len) t.sess.last_win = t.sess.windows.items.len - 1;
                                        if (s.activePane(t.sess)) |p| s.sendFocus(p, true);
                                        s.relayout(t.sess) catch {};
                                        s.sendSnapshot(t.sess) catch {};
                                    }
                                    if (s.activePane(target)) |p| s.sendFocus(p, true);
                                    s.relayout(target) catch {};
                                    s.sendSnapshot(target) catch {};
                                    s.saveState();
                                }
                            }
                        } else if (act == .swap_window) {
                            if (adir.len >= 5) {
                                const wa: usize = std.mem.readInt(u16, adir[1..3], .little);
                                const wb: usize = std.mem.readInt(u16, adir[3..5], .little);
                                if (wa < t.sess.windows.items.len and wb < t.sess.windows.items.len and wa != wb) {
                                    std.mem.swap(*Window, &t.sess.windows.items[wa], &t.sess.windows.items[wb]);
                                    if (t.sess.active_win == wa) t.sess.active_win = wb else if (t.sess.active_win == wb) t.sess.active_win = wa;
                                    if (t.sess.last_win == wa) t.sess.last_win = wb else if (t.sess.last_win == wb) t.sess.last_win = wa;
                                    s.relayout(t.sess) catch {};
                                    s.sendSnapshot(t.sess) catch {};
                                    s.saveState();
                                }
                            } else if (adir.len >= 3) {
                                const idx = std.mem.readInt(u16, adir[1..3], .little);
                                const a: usize = t.sess.active_win;
                                const b: usize = idx;
                                if (b < t.sess.windows.items.len and a != b) {
                                    std.mem.swap(*Window, &t.sess.windows.items[a], &t.sess.windows.items[b]);
                                    if (t.sess.last_win == a) t.sess.last_win = b else if (t.sess.last_win == b) t.sess.last_win = a;
                                    s.relayout(t.sess) catch {};
                                    s.sendSnapshot(t.sess) catch {};
                                    s.saveState();
                                }
                            }
                        } else if (act == .split_vertical or act == .split_horizontal) {
                            const before = adir.len >= 2 and (adir[1] & 1) != 0;
                            const full = adir.len >= 2 and (adir[1] & 2) != 0;
                            const has_pct = adir.len >= 3 and (adir[1] & 4) != 0;
                            const pct: u8 = if (has_pct) adir[2] else 0;
                            const cwd_off: usize = if (has_pct) 3 else 2;
                            const cwd: ?[]const u8 = if (adir.len > cwd_off and adir[cwd_off..].len > 0) adir[cwd_off..] else null;
                            s.doSplit(t.sess, act == .split_vertical, before, full, pct, cwd);
                        } else {
                            s.doAction(t.sess, act);
                        }
                        s.sendText(cl.fd, .result, "ok");
                        cl.close_after = true;
                    },
                    .none => {
                        s.sendText(cl.fd, .err, "no command");
                        cl.close_after = true;
                    },
                }
            },
        }
    }

    fn handleFrame(s: *Server, cl: *Client, tag: Tag, payload: []const u8) !void {
        if (!cl.greeted) {
            if (tag != .hello) { s.sendText(cl.fd, .err, "expected hello"); cl.close_after = true; return; }
            try s.handleHello(cl, payload);
            return;
        }
        if (cl.readonly) switch (tag) {
            .input, .action, .mouse, .search => return,
            else => {},
        };
        switch (tag) {
            .input => {
                if (cl.session_name) |name| {
                    if (s.findSession(name)) |sess| {
                        if (activeWindow(sess)) |win| {
                            if (win.sync) {
                                for (s.panes.items) |p| {
                                    if (p.session == sess and p.window == win and !p.dead) pty.writeAllRaw(p.fd, payload) catch {};
                                }
                            } else if (s.activePane(sess)) |p| {
                                if (!p.dead) pty.writeAllRaw(p.fd, payload) catch {};
                            }
                        }
                    }
                }
            },
            .resize => {
                if (payload.len < 4) return;
                const cols = clampSize(std.mem.readInt(u16, payload[0..2], .little), 80);
                const rows = clampSize(std.mem.readInt(u16, payload[2..4], .little), 24);
                if (!cl.attached) return;
                cl.cols = cols;
                cl.rows = rows;
                if (cl.session_name) |name| {
                    if (s.findSession(name)) |sess| {
                        s.recomputeSize(sess);
                        try s.relayout(sess);
                    }
                }
            },
            .detach => {
                cl.attached = false;
                if (cl.session_name) |name| {
                    if (s.findSession(name)) |sess| {
                        sess.copy = null;
                        s.recomputeSize(sess);
                        s.relayout(sess) catch {};
                        if (!s.anyAttached(sess)) { if (s.activePane(sess)) |p| s.sendFocus(p, false); }
                    }
                }
                s.saveState();
                cl.close_after = true;
            },
            .action => {
                if (payload.len < 1) return;
                const act: protocol.Action = std.enums.fromInt(protocol.Action, payload[0]) orelse return;
                if (cl.session_name) |name| {
                    if (s.findSession(name)) |sess| {
                        if (act == .select_window) {
                            if (payload.len >= 3) {
                                const idx = std.mem.readInt(u16, payload[1..3], .little);
                                if (idx < sess.windows.items.len and idx != sess.active_win) {
                                    const old_pane = s.activePane(sess);
                                    sess.last_win = sess.active_win;
                                    sess.active_win = idx;
                                    const aw = sess.windows.items[sess.active_win];
                                    aw.activity = false; aw.bell = false; aw.silence = false;
                                    if (old_pane) |p| s.sendFocus(p, false);
                                    if (s.activePane(sess)) |p| s.sendFocus(p, true);
                                    s.relayout(sess) catch {};
                                }
                            }
                        } else if (act == .select_pane) {
                            if (payload.len >= 5) {
                                const pane_id = std.mem.readInt(u32, payload[1..5], .little);
                                const win = activeWindow(sess) orelse return;
                                if (s.findPane(pane_id)) |p| {
                                    if (p.window == win) {
                                        const old = win.active_pane;
                                        if (old != pane_id) win.last_pane = old;
                                        win.active_pane = pane_id;
                                        if (old != pane_id) {
                                            if (s.findPane(old)) |op| s.sendFocus(op, false);
                                            s.sendFocus(p, true);
                                        }
                                        win.zoomed = false;
                                        s.relayout(sess) catch {};
                                    }
                                }
                            }
                        } else if (act == .resize_pane) {
                            if (payload.len >= 3) {
                                const dir = payload[1];
                                const pct: u16 = @min(@as(u16, payload[2]), 100);
                                const d: u16 = @max(10, pct * 10);
                                const win = activeWindow(sess) orelse return;
                                win.zoomed = false;
                                if (layout.grow(win.tree, win.active_pane, dir, d)) s.relayout(sess) catch {};
                            }
                        } else if (act == .rename_window) {
                            if (payload.len >= 3) {
                                const idx = std.mem.readInt(u16, payload[1..3], .little);
                                if (idx < sess.windows.items.len) {
                                    const new_name = payload[3..];
                                    if (new_name.len <= 64) {
                                        const copy = s.alloc.dupe(u8, new_name) catch return;
                                        const win = sess.windows.items[idx];
                                        if (win.name.len > 0) s.alloc.free(win.name);
                                        win.name = copy;
                                        win.manual_name = new_name.len > 0;
                                        s.sendSnapshot(sess) catch {};
                                    }
                                }
                            }
                        } else if (act == .rename_session) {
                            const new_name = payload[1..];
                            if (new_name.len > 0 and new_name.len <= 64) {
                                var ok = true;
                                for (new_name) |ch| {
                                    if (ch < 0x21 or ch == 0x7f) {
                                        ok = false;
                                        break;
                                    }
                                }
                                if (ok and s.findSession(new_name) == null) {
                                    const copy = s.alloc.dupe(u8, new_name) catch return;
                                    for (s.clients.items) |cc| {
                                        if (cc.session_name) |sn| {
                                            if (std.mem.eql(u8, sn, sess.name)) cc.session_name = copy;
                                        }
                                    }
                                    s.alloc.free(sess.name);
                                    sess.name = copy;
                                    s.sendSnapshot(sess) catch {};
                                    s.saveState();
                                }
                            }
                        } else if (act == .pipe_pane) {
                            const path = payload[1..];
                            if (s.activePane(sess)) |p| {
                                if (p.pipe_fd >= 0) { pty.closeFd(p.pipe_fd); p.pipe_fd = -1; }
                                if (path.len > 0 and !std.mem.eql(u8, path, "off")) {
                                    const z = s.alloc.dupeZ(u8, path) catch return;
                                    defer s.alloc.free(z);
                                    const fd2 = pty.openAppend(z.ptr);
                                    if (fd2 >= 0) p.pipe_fd = fd2;
                                }
                            }
                        } else if (act == .move_window) {
                            const target_name = payload[1..];
                            if (target_name.len > 0 and target_name.len <= 64) {
                                const win2 = activeWindow(sess) orelse return;
                                const target = s.findSession(target_name) orelse return; // must exist
                                if (target != sess) {
                                    for (sess.windows.items, 0..) |w, i| {
                                        if (w == win2) {
                                            _ = sess.windows.orderedRemove(i);
                                            if (sess.active_win > i) { sess.active_win -= 1; } else if (sess.active_win == i and sess.active_win >= sess.windows.items.len and sess.windows.items.len > 0) { sess.active_win = sess.windows.items.len - 1; }
                                            if (sess.last_win == i) sess.last_win = sess.active_win else if (sess.last_win > i) sess.last_win -= 1;
                                            break;
                                        }
                                    }
                                    for (s.panes.items) |pp| if (pp.window == win2) { pp.session = target; };
                                    target.windows.append(s.alloc, win2) catch return;
                                    target.active_win = target.windows.items.len - 1;
                                    if (sess.windows.items.len == 0) { s.removeSession(sess); } else {
                                        if (sess.active_win >= sess.windows.items.len) sess.active_win = sess.windows.items.len - 1;
                                        if (sess.last_win >= sess.windows.items.len) sess.last_win = sess.windows.items.len - 1;
                                        if (s.activePane(sess)) |p| s.sendFocus(p, true);
                                        s.relayout(sess) catch {};
                                        s.sendSnapshot(sess) catch {};
                                    }
                                    if (s.activePane(target)) |p| s.sendFocus(p, true);
                                    s.relayout(target) catch {};
                                    s.sendSnapshot(target) catch {};
                                    s.saveState();
                                }
                            }
                        } else if (act == .swap_window) {
                            if (payload.len >= 5) {
                                const wa: usize = std.mem.readInt(u16, payload[1..3], .little);
                                const wb: usize = std.mem.readInt(u16, payload[3..5], .little);
                                if (wa < sess.windows.items.len and wb < sess.windows.items.len and wa != wb) {
                                    std.mem.swap(*Window, &sess.windows.items[wa], &sess.windows.items[wb]);
                                    if (sess.active_win == wa) sess.active_win = wb else if (sess.active_win == wb) sess.active_win = wa;
                                    if (sess.last_win == wa) sess.last_win = wb else if (sess.last_win == wb) sess.last_win = wa;
                                    s.relayout(sess) catch {};
                                    s.sendSnapshot(sess) catch {};
                                    s.saveState();
                                }
                            } else if (payload.len >= 3) {
                                const idx = std.mem.readInt(u16, payload[1..3], .little);
                                const a: usize = sess.active_win;
                                const b: usize = idx;
                                if (b < sess.windows.items.len and a != b) {
                                    std.mem.swap(*Window, &sess.windows.items[a], &sess.windows.items[b]);
                                    if (sess.last_win == a) sess.last_win = b else if (sess.last_win == b) sess.last_win = a;
                                    s.relayout(sess) catch {};
                                    s.sendSnapshot(sess) catch {};
                                    s.saveState();
                                }
                            }
                        } else if (act == .select_layout) {
                            const layout_name = payload[1..];
                            const win2 = activeWindow(sess) orelse return;
                            var ids = std.ArrayList(u32).empty;
                            layout.collectIds(win2.tree, &ids, s.alloc) catch return;
                            if (ids.items.len > 0) {
                                if (layout.presetFromName(layout_name)) |preset| {
                                    win2.zoomed = false;
                                    win2.tree = layout.buildPreset(s.alloc, preset, ids.items) catch return;
                                    win2.layout_preset = @intFromEnum(preset);
                                    s.relayout(sess) catch {};
                                } else if (layout.parseLayoutString(layout_name, s.alloc)) |tree| {
                                    var ids2 = std.ArrayList(u32).empty;
                                    defer ids2.deinit(s.alloc);
                                    layout.collectIds(tree, &ids2, s.alloc) catch { layout.freeTree(s.alloc, tree); return; };
                                    var ok = ids2.items.len == ids.items.len;
                                    if (ok) outer: for (ids.items) |id| { for (ids2.items) |id2| { if (id2 == id) continue :outer; } ok = false; break; };
                                    if (ok) {
                                        win2.zoomed = false;
                                        win2.layout_preset = 0;
                                        win2.tree = tree;
                                        s.relayout(sess) catch {};
                                    } else layout.freeTree(s.alloc, tree);
                                } else |_| {}
                            }
                        } else if (act == .join_pane) {
                            if (payload.len >= 3) {
                                const target_idx = std.mem.readInt(u16, payload[1..3], .little);
                                s.joinPaneToWindow(sess, target_idx) catch {};
                            }
                        } else if (act == .display_popup) {
                            const win2 = activeWindow(sess) orelse return;
                            var w: u16 = 0;
                            var h: u16 = 0;
                            var px: u16 = 0;
                            var py: u16 = 0;
                            var style: u8 = 0;
                            if (payload.len >= 5) {
                                w = std.mem.readInt(u16, payload[1..3], .little);
                                h = std.mem.readInt(u16, payload[3..5], .little);
                            }
                            if (payload.len >= 10) {
                                px = std.mem.readInt(u16, payload[5..7], .little);
                                py = std.mem.readInt(u16, payload[7..9], .little);
                                style = payload[9];
                            }
                            // cmd bytes after offset 10 ignored (shortcut: command popup not wired)
                            s.openPopup(sess, win2, w, h, px, py, style);
                        } else if (act == .set_border_style) {
                            if (payload.len >= 2) {
                                const st = payload[1];
                                const scope: u8 = if (payload.len >= 3) payload[2] else 0; // 0=session 1=pane
                                if (scope == 1) {
                                    if (s.activePane(sess)) |p| p.border_style = st;
                                } else {
                                    if (st <= 4) sess.border_style = st;
                                }
                                s.relayout(sess) catch {};
                            }
                        } else if (act == .split_vertical or act == .split_horizontal) {
                            const before = payload.len >= 2 and (payload[1] & 1) != 0;
                            const full = payload.len >= 2 and (payload[1] & 2) != 0;
                            const has_pct = payload.len >= 3 and (payload[1] & 4) != 0;
                            const pct: u8 = if (has_pct) payload[2] else 0;
                            const cwd_off: usize = if (has_pct) 3 else 2;
                            const cwd: ?[]const u8 = if (payload.len > cwd_off and payload[cwd_off..].len > 0) payload[cwd_off..] else null;
                            s.doSplit(sess, act == .split_vertical, before, full, pct, cwd);
                        } else {
                            s.doAction(sess, act);
                        }
                    }
                }
            },
            .mouse => {
                if (payload.len < 7) return;
                const ev = protocol.MouseEvent{
                    .kind = payload[0],
                    .button = payload[1],
                    .mods = payload[2],
                    .x = std.mem.readInt(u16, payload[3..5], .little),
                    .y = std.mem.readInt(u16, payload[5..7], .little),
                };
                if (cl.session_name) |name| {
                    if (s.findSession(name)) |sess| try s.handleMouse(sess, ev, cl.copy_on_select);
                }
            },
            .search => {
                if (payload.len < 2) return;
                const dir = payload[0];
                const forward = (dir & 1) == 0;
                const query = payload[1..];
                if (query.len == 0) return;
                if (cl.session_name) |name| {
                    if (s.findSession(name)) |sess| {
                        if (sess.last_search) |b| s.alloc.free(b);
                        sess.last_search = s.alloc.dupe(u8, query) catch null;
                        sess.last_search_dir = dir & 1;
                        _ = s.applySearch(sess, query, forward);
                    }
                }
            },
            .hello => try s.handleHello(cl, payload),
            else => { s.sendText(cl.fd, .err, "unknown tag"); cl.close_after = true; },
        }
    }

    fn dropClient(s: *Server, cl: *Client) void {
        if (cl.attached) {
            cl.attached = false;
            if (cl.session_name) |name| {
                if (s.findSession(name)) |sess| {
                    s.recomputeSize(sess);
                    s.relayout(sess) catch {};
                }
            }
        }
        s.saveState();
        pty.closeFd(cl.fd);
        for (s.clients.items, 0..) |c2, i| {
            if (c2 == cl) {
                _ = s.clients.swapRemove(i);
                break;
            }
        }
    }

    fn paneCwd(s: *Server, pane: *Pane) []const u8 {
        const now = time(null);
        if (pane.cwd_cache_ts != 0 and now - pane.cwd_cache_ts < 2) return pane.cwd_cache;
        if (pty.readCwd(s.alloc, pane.pid)) |cwd| {
            if (pane.cwd_cache.len > 0) s.alloc.free(pane.cwd_cache);
            pane.cwd_cache = cwd;
            pane.cwd_cache_ts = now;
            return pane.cwd_cache;
        }
        pane.cwd_cache_ts = now; // avoid retry storm
        return pane.cwd_cache;
    }

    fn paneComm(s: *Server, pane: *Pane) []const u8 {
        const now = time(null);
        if (pane.comm_cache_ts != 0 and now - pane.comm_cache_ts < 2) return pane.comm_cache;
        var cb: [64]u8 = undefined;
        const cmd = pty.readComm(pane.pid, &cb);
        if (cmd.len > 0) {
            if (pane.comm_cache.len > 0) s.alloc.free(pane.comm_cache);
            pane.comm_cache = s.alloc.dupe(u8, cmd) catch pane.comm_cache;
            pane.comm_cache_ts = now;
            return pane.comm_cache;
        }
        pane.comm_cache_ts = now;
        return pane.comm_cache;
    }

    fn saveState(s: *Server) void {
        if (s.state_path.len == 0) return;
        if (s.sessions.items.len == 0) {
            state_mod.unlink(s.io, s.state_path);
            return;
        }
        var sess_out = std.ArrayList(state_mod.Session).empty;
        for (s.sessions.items) |sess| {
            var win_out = std.ArrayList(state_mod.Window).empty;
            for (sess.windows.items) |win| {
                var pane_out = std.ArrayList(state_mod.Pane).empty;
                // collect panes in tree order for stable/complete save
                var ids = std.ArrayList(u32).empty;
                layout.collectIds(win.tree, &ids, s.alloc) catch continue;
                for (ids.items) |id| {
                    const pane = s.findPane(id) orelse continue;
                    var hist_cols: u16 = 0;
                    var hlen: usize = 0;
                    var cells = std.ArrayList(state_mod.Cell).empty;
                    if (pane.grid.history) |*hh| {
                        hist_cols = @intCast(hh.cols);
                        hlen = hh.len;
                        var li: usize = 0;
                        while (li < hh.len) : (li += 1) {
                            const line = hh.line(li);
                            for (line) |cell| {
                                cells.append(s.alloc, .{ .cp = cell.cp, .fg = cell.fg, .bg = cell.bg, .ul = cell.ul, .attrs = cell.attrs }) catch {};
                            }
                        }
                    }
                    // if history exists but alloc failed mid-way, fall back to empty
                    if (hlen > 0 and cells.items.len != hlen * @as(usize, hist_cols)) {
                        cells.clearRetainingCapacity();
                    }
                    const cwd = s.paneCwd(pane);
                    pane_out.append(s.alloc, .{
                        .id = pane.id,
                        .grid_cols = @intCast(pane.grid.cols),
                        .grid_rows = @intCast(pane.grid.rows),
                        .cwd = cwd,
                        .hist_cols = if (cells.items.len == 0) 0 else hist_cols,
                        .hist_cells = if (cells.items.len == 0) &.{} else cells.items,
                    }) catch {};
                }
                var tree_buf = std.ArrayList(u8).empty;
                layout.encode(win.tree, &tree_buf, s.alloc) catch continue;
                win_out.append(s.alloc, .{
                    .zoomed = win.zoomed,
                    .active_pane = win.active_pane,
                    .tree = tree_buf.items,
                    .panes = pane_out.items,
                    .name = win.name,
                }) catch {};
            }
            if (win_out.items.len == 0) continue;
            sess_out.append(s.alloc, .{
                .name = sess.name,
                .cols = sess.cols,
                .rows = sess.rows,
                .active_win = std.math.cast(u16, sess.active_win) orelse 0,
                .windows = win_out.items,
            }) catch {};
        }
        if (sess_out.items.len == 0) {
            state_mod.unlink(s.io, s.state_path);
            return;
        }
        const bytes = state_mod.encode(s.alloc, .{ .sessions = sess_out.items }) catch return;
        state_mod.save(s.io, s.state_path, bytes) catch {};
    }

    fn restoreState(s: *Server) void {
        if (s.state_path.len == 0) return;
        const snap = state_mod.load(s.alloc, s.io, s.state_path) orelse return;
        // snap memory is owned by s.alloc (arena) - no need to free explicitly
        var max_id: u32 = 0;
        for (snap.sessions) |ss| {
            const sess = s.alloc.create(Session) catch continue;
            sess.* = .{
                .name = s.alloc.dupe(u8, ss.name) catch continue,
                .cols = if (ss.cols == 0) 80 else ss.cols,
                .rows = if (ss.rows == 0) 24 else ss.rows,
                .active_win = ss.active_win,
            };
            var any_window = false;
            for (ss.windows) |sw| {
                const win = s.alloc.create(Window) catch continue;
                win.* = .{ .tree = undefined, .active_pane = sw.active_pane, .zoomed = sw.zoomed, .name = s.alloc.dupe(u8, sw.name) catch &.{} };
                var any_pane = false;
                var first_pane_id: u32 = 0;
                for (sw.panes) |sp| {
                    const cwd: ?[]const u8 = if (sp.cwd.len > 0) sp.cwd else null;
                    const grid_cols = if (sp.grid_cols == 0) sess.cols else sp.grid_cols;
                    const grid_rows = if (sp.grid_rows == 0) sess.rows else sp.grid_rows;
                    const pane = s.newPaneWithCwd(sess, win, grid_cols, grid_rows, cwd) catch {
                        std.debug.print("climux: restore: could not respawn pane {d}\n", .{sp.id});
                        continue;
                    };
                    pane.id = sp.id;
                    pane.window = win;
                    if (sp.id > max_id) max_id = sp.id;
                    // refill history
                    if (pane.grid.history) |*hh| {
                        if (sp.hist_cols > 0 and sp.hist_cells.len > 0) {
                            hh.resize(sp.hist_cols) catch {};
                            const hlen = sp.hist_cells.len / @as(usize, sp.hist_cols);
                            var li: usize = 0;
                            while (li < hlen) : (li += 1) {
                                const start = li * @as(usize, sp.hist_cols);
                                const line = sp.hist_cells[start .. start + @as(usize, sp.hist_cols)];
                                // copy into a vt.Cell slice for push
                                const tmp = s.alloc.alloc(vt.Cell, line.len) catch continue;
                                for (line, 0..) |cell, ci| {
                                    tmp[ci] = .{ .cp = @intCast(cell.cp), .fg = cell.fg, .bg = cell.bg, .ul = cell.ul, .attrs = cell.attrs };
                                }
                                hh.push(tmp);
                            }
                        }
                    }
                    if (!any_pane) first_pane_id = pane.id;
                    any_pane = true;
                }
                if (!any_pane) continue;
                const tree = layout.decode(sw.tree, s.alloc) catch blk: {
                    std.debug.print("climux: restore: bad window tree, using first pane\n", .{});
                    break :blk layout.Node.leaf(s.alloc, first_pane_id) catch continue;
                };
                win.tree = tree;
                // ensure active pane exists
                var ids = std.ArrayList(u32).empty;
                layout.collectIds(win.tree, &ids, s.alloc) catch {};
                var active_ok = false;
                for (ids.items) |id| {
                    if (id == win.active_pane) { active_ok = true; break; }
                }
                if (!active_ok) win.active_pane = first_pane_id;
                // drop zoomed if it makes no sense? keep as-is.
                sess.windows.append(s.alloc, win) catch continue;
                any_window = true;
            }
            if (!any_window) continue;
            if (sess.active_win >= sess.windows.items.len) sess.active_win = 0;
            s.sessions.append(s.alloc, sess) catch continue;
        }
        if (max_id >= s.next_pane) s.next_pane = max_id + 1;
    }

    fn reap(s: *Server) void {
        while (true) {
            var status: c_int = 0;
            const pid = c.waitpid(-1, &status, c.W.NOHANG);
            if (pid <= 0) break;
            if (s.findPaneByPid(@intCast(pid))) |p| {
                const should_remain = switch (p.window.remain_on_exit) {
                    0 => false,
                    1 => true,
                    2 => status != 0,
                    else => false,
                };
                if (should_remain and !p.dead) {
                    pty.closeFd(p.fd);
                    p.fd = -1;
                    p.dead = true;
                    setDeadTitle(s.alloc, p.grid, status);
                    p.pid = -1;
                    s.sendSnapshot(p.session) catch {};
                } else {
                    s.destroyPane(p, false);
                }
            }
        }
    }

    pub fn runSocket(s: *Server, sock_path: []const u8) !void {
        s.sock_path = sock_path;
        // ignore SIGPIPE (Linux sends use MSG_NOSIGNAL too); SIGCHLD/SIGWINCH
        // wake the poll loop through a self-pipe (portable, no signalfd).
        pty.ignoreSigpipe();
        var sig_pipe: [2]std.posix.fd_t = undefined;
        if (c.pipe(&sig_pipe) != 0) return error.PipeFailed;
        defer {
            sig_pipe_w = -1;
            _ = c.close(sig_pipe[0]);
            _ = c.close(sig_pipe[1]);
        }
        sig_pipe_w = sig_pipe[1];
        const sa = std.posix.Sigaction{
            .handler = .{ .handler = onSignal },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        std.posix.sigaction(std.posix.SIG.CHLD, &sa, null);
        std.posix.sigaction(std.posix.SIG.WINCH, &sa, null);

        pty.unlinkPath(sock_path);
        const listener = pty.listenUnix(sock_path) catch |e| return e;
        pty.chmodSocket(sock_path);
        s.restoreState();

        var pollfds = std.ArrayList(std.posix.pollfd).empty;
        var kinds = std.ArrayList(u8).empty; // 0 signal pipe,1 listener,2 client,3 pane
        var refs = std.ArrayList(i32).empty; // fd or pane index encoded as fd
        var readbuf: [65536]u8 = undefined;

        while (!s.exit) {
            pollfds.clearRetainingCapacity();
            kinds.clearRetainingCapacity();
            refs.clearRetainingCapacity();
            try pollfds.append(s.alloc, .{ .fd = sig_pipe[0], .events = std.posix.POLL.IN, .revents = 0 });
            try kinds.append(s.alloc, 0); try refs.append(s.alloc, sig_pipe[0]);
            try pollfds.append(s.alloc, .{ .fd = listener, .events = std.posix.POLL.IN, .revents = 0 });
            try kinds.append(s.alloc, 1); try refs.append(s.alloc, listener);
            for (s.clients.items) |cl| {
                try pollfds.append(s.alloc, .{ .fd = cl.fd, .events = std.posix.POLL.IN, .revents = 0 });
                try kinds.append(s.alloc, 2); try refs.append(s.alloc, cl.fd);
            }
            // snapshot pane list (fds) since handlers mutate
            var pane_fds = std.ArrayList(i32).empty;
            for (s.panes.items) |p| if (p.fd >= 0) try pane_fds.append(s.alloc, p.fd);
            for (pane_fds.items) |fd| {
                try pollfds.append(s.alloc, .{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 });
                try kinds.append(s.alloc, 3); try refs.append(s.alloc, fd);
            }

            const nready = std.posix.poll(pollfds.items, 1000) catch continue;
            _ = nready;
            const now = time(null);
            for (s.sessions.items) |sess| {
                for (sess.windows.items, 0..) |w, wi| {
                    const is_active = (sess.windows.items.len > 0 and wi == @min(sess.active_win, sess.windows.items.len - 1));
                    if (!is_active and w.monitor_silence and !w.silence and w.last_output != 0 and (now - w.last_output) >= 30) w.silence = true;
                }
            }
            // walk a copy of kinds/refs
            const ks = try s.alloc.dupe(u8, kinds.items);
            const rs = try s.alloc.dupe(i32, refs.items);
            const revs = try s.alloc.dupe(i16, blk: {
                var tmp = std.ArrayList(i16).empty;
                for (pollfds.items) |pf| try tmp.append(s.alloc, pf.revents);
                break :blk tmp.items;
            });
            for (ks, 0..) |kind, i| {
                if (revs[i] == 0) continue;
                switch (kind) {
                    0 => {
                        // drain the self-pipe; reap() loops waitpid itself
                        var sb: [4096]u8 = undefined;
                        _ = pty.readFd(sig_pipe[0], &sb) catch {};
                        s.reap();
                    },
                    1 => {
                        if (pty.acceptUnix(listener)) |fd| {
                            const cl = s.alloc.create(Client) catch continue;
                            cl.* = .{ .fd = fd };
                            s.clients.append(s.alloc, cl) catch {};
                        } else |_| {}
                    },
                    2 => {
                        const fd = rs[i];
                        const cl = s.findClientByFd(fd) orelse continue;
                        if (revs[i] & std.posix.POLL.ERR != 0 or revs[i] & std.posix.POLL.HUP != 0) {
                            // still try a read below if IN set; else drop
                            if (revs[i] & std.posix.POLL.IN == 0) { s.dropClient(cl); continue; }
                        }
                        const nr = pty.readFd(fd, &readbuf) catch { s.dropClient(cl); continue; };
                        if (nr == 0) { s.dropClient(cl); continue; }
                        cl.buf.appendSlice(s.alloc, readbuf[0..nr]) catch { s.dropClient(cl); continue; };
                        while (true) {
                            const parsed = protocol.parseFrame(cl.buf.items) catch {
                                s.sendText(fd, .err, "bad frame");
                                cl.close_after = true;
                                break;
                            };
                            const f = parsed orelse break;
                            const payload = try s.alloc.dupe(u8, f.payload);
                            const consumed = f.consumed;
                            const tag = f.tag;
                            cl.buf.replaceRange(s.alloc, 0, consumed, &.{}) catch break;
                            s.handleFrame(cl, tag, payload) catch {};
                            if (cl.close_after) break;
                            if (s.exit) break;
                        }
                        if (cl.close_after and s.findClientByFd(fd) != null) {
                            s.dropClient(cl);
                        }
                    },
                    3 => {
                        const fd = rs[i];
                        var pane: ?*Pane = null;
                        for (s.panes.items) |p| if (p.fd == fd) { pane = p; };
                        const p = pane orelse continue;
                        const nr = pty.readFd(fd, &readbuf) catch {
                            s.destroyPane(p, false);
                            continue;
                        };
                        if (nr == 0) { s.destroyPane(p, false); continue; }
                        const data = readbuf[0..nr];
                        const sess = p.session;
                        const win = p.window;
                        const is_active_win = (sess.windows.items.len > 0 and sess.windows.items[@min(sess.active_win, sess.windows.items.len - 1)] == win);
                        if (!is_active_win and win.monitor_activity) win.activity = true;
                        if (!is_active_win and win.monitor_bell and std.mem.indexOfScalar(u8, data, 0x07) != null) win.bell = true;
                        if (win.monitor_silence) win.silence = false;
                        win.last_output = time(null);
                        s.resp_scratch.clearRetainingCapacity();
                        const total_before: u64 = if (p.grid.history) |h| h.total else 0;
                        const sync_before = p.grid.sync_update;
                        p.grid.feed(data, &s.resp_scratch) catch {};
                        if (p.grid.clipboard) |clip| {
                            p.grid.clipboard = null;
                            defer p.grid.alloc.free(clip);
                            for (s.clients.items) |cl| if (attachedTo(cl, sess)) s.sendFrame(cl.fd, .clipboard, clip);
                        }
                        // While scrolled back, keep the viewport anchored: new lines
                        // push the offset up with them. At offset 0 live following.
                        if (p.session.copy) |*cp| {
                            if (cp.pane == p.id and cp.offset > 0) {
                                if (p.grid.history) |h| {
                                    cp.offset = @min(cp.offset + @as(usize, @intCast(h.total - total_before)), h.len);
                                }
                            }
                        }
                        if (s.resp_scratch.items.len > 0) pty.writeAllRaw(fd, s.resp_scratch.items) catch {};
                        if (p.pipe_fd >= 0) {
                            pty.writeAllRaw(p.pipe_fd, data) catch {
                                pty.closeFd(p.pipe_fd);
                                p.pipe_fd = -1;
                            };
                        }
                        // Synchronized update (?2026): suppress incremental pane_output while
                        // active; send a snapshot when sync ends so clients catch up atomically.
                        if (p.grid.sync_update) {
                            // buffered; client will be refreshed on sync end
                        } else if (sync_before) {
                            s.sendSnapshot(sess) catch {};
                        } else {
                            var hdr: [9]u8 = undefined;
                            std.mem.writeInt(u32, hdr[0..4], @intCast(5 + data.len), .little);
                            hdr[4] = @intFromEnum(protocol.Tag.pane_output);
                            std.mem.writeInt(u32, hdr[5..9], p.id, .little);
                            for (s.clients.items) |cl| {
                                if (!attachedTo(cl, sess)) continue;
                                pty.writeAll(cl.fd, &hdr) catch continue;
                                pty.writeAll(cl.fd, data) catch continue;
                            }
                        }
                    },
                    else => {},
                }
                if (s.exit) break;
            }
            if (s.sessions.items.len == 0 and s.clients.items.len == 0 and s.served) break;
            if (s.exit) break;
        }
        // cleanup: close everything, unlink socket
        s.saveState();
        for (s.panes.items) |p| { if (p.pipe_fd >= 0) pty.closeFd(p.pipe_fd); pty.closeFd(p.fd); pty.killPid(p.pid, 9); }
        for (s.clients.items) |cl| pty.closeFd(cl.fd);
        pty.closeFd(listener);
        pty.unlinkPath(sock_path);
    }
};

// --- integration test: real server-start child + raw protocol client ---
fn readFrameTimeout(fd: i32, buf: *std.ArrayList(u8), alloc: std.mem.Allocator, timeout_ms: i32) !?protocol.Parsed {
    var deadline: usize = 0;
    while (true) {
        if (try protocol.parseFrame(buf.items)) |f| {
            const payload = try alloc.dupe(u8, f.payload);
            try buf.replaceRange(alloc, 0, f.consumed, &.{});
            return .{ .tag = f.tag, .payload = payload, .consumed = payload.len };
        }
        var pf = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
        const left: i32 = if (timeout_ms < 0) -1 else @max(0, timeout_ms - @as(i32, @intCast(deadline)));
        if (std.posix.poll(&pf, left) catch 0 == 0) return null;
        var tmp: [8192]u8 = undefined;
        const n = pty.readFd(fd, &tmp) catch return error.Closed;
        if (n == 0) return error.Closed;
        try buf.appendSlice(alloc, tmp[0..n]);
        deadline += 50;
        if (timeout_ms >= 0 and deadline > @as(usize, @intCast(timeout_ms))) return null;
    }
}

// --- shared helpers for the headless integration tests below ---

fn freeSnapshot(alloc: std.mem.Allocator, snap: protocol.Snapshot) void {
    for (snap.panes) |p| {
        alloc.free(p.cells);
        if (p.saved_main) |sm| alloc.free(sm);
    }
    alloc.free(snap.panes);
    if (snap.name.len > 0) alloc.free(snap.name);
    if (snap.cwd.len > 0) alloc.free(snap.cwd);
    for (snap.window_names) |wn| if (wn.len > 0) alloc.free(wn);
    if (snap.window_names.len > 0) alloc.free(snap.window_names);
    if (snap.window_flags.len > 0) alloc.free(snap.window_flags);
}

fn sendTag(alloc: std.mem.Allocator, fd: i32, tag: Tag, payload: []const u8) !void {
    var b = std.ArrayList(u8).empty;
    defer b.deinit(alloc);
    try protocol.appendFrame(alloc, &b, tag, payload);
    try pty.writeAll(fd, b.items);
}

fn sendAction(alloc: std.mem.Allocator, fd: i32, act: protocol.Action) !void {
    try sendTag(alloc, fd, .action, &.{@intFromEnum(act)});
}

fn sendMouse(alloc: std.mem.Allocator, fd: i32, ev: protocol.MouseEvent) !void {
    var p: [7]u8 = undefined;
    p[0] = ev.kind;
    p[1] = ev.button;
    p[2] = ev.mods;
    std.mem.writeInt(u16, p[3..5], ev.x, .little);
    std.mem.writeInt(u16, p[5..7], ev.y, .little);
    try sendTag(alloc, fd, .mouse, &p);
}

fn sendHello(alloc: std.mem.Allocator, fd: i32, name: []const u8, cols: u16, rows: u16) !void {
    const hp = try protocol.helloPayload(alloc, .{ .mode = .attach, .cmd = .none, .cols = cols, .rows = rows, .name = name });
    defer alloc.free(hp);
    try sendTag(alloc, fd, .hello, hp);
}

fn spawnTestServer(path: []const u8) !i32 {
    const pid = pty.forkProcess();
    if (pid == 0) {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        const aa = arena.allocator();
        var srv = Server{ .alloc = aa, .shell = "/bin/sh" };
        srv.runSocket(path) catch {};
        c._exit(0);
    }
    if (pid < 0) return error.ForkFailed;
    return pid;
}

fn spawnTestServerWithState(path: []const u8, state_path: []const u8) !i32 {
    const pid = pty.forkProcess();
    if (pid == 0) {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        const aa = arena.allocator();
        var srv = Server{ .alloc = aa, .shell = "/bin/sh", .state_path = state_path, .io = std.testing.io };
        srv.runSocket(path) catch {};
        c._exit(0);
    }
    if (pid < 0) return error.ForkFailed;
    return pid;
}

fn connectRetry(path: []const u8) !i32 {
    for (0..40) |_| {
        if (pty.connectUnix(path)) |f| {
            return f;
        } else |_| {}
        pty.sleepMs(10);
    }
    return error.ConnectTimeout;
}

fn killServerChild(pid: i32) void {
    pty.killPid(pid, 9);
    var st: c_int = 0;
    _ = c.waitpid(pid, &st, 0);
}

fn waitChildExit(pid: i32, tries: usize) bool {
    var st: c_int = 0;
    for (0..tries) |_| {
        if (c.waitpid(pid, &st, c.W.NOHANG) == pid) return true;
        pty.sleepMs(10);
    }
    return false;
}

/// Children of `pid` still listed in /proc (live or zombie). A killed pane
/// shell that was waitpid-reaped disappears from the list; a zombie stays.
fn childCount(pid: i32) ?usize {
    var path_buf: [64]u8 = undefined;
    const p = std.fmt.bufPrint(&path_buf, "/proc/{d}/task/{d}/children", .{ pid, pid }) catch return null;
    const fd = std.posix.openat(std.posix.AT.FDCWD, p, .{}, 0) catch return null;
    defer _ = c.close(fd);
    var data: [4096]u8 = undefined;
    const n = std.posix.read(fd, &data) catch return null;
    var count: usize = 0;
    var it = std.mem.tokenizeAny(u8, data[0..n], " \n");
    while (it.next()) |_| count += 1;
    return count;
}

fn waitChildCount(pid: i32, want: usize) bool {
    for (0..100) |_| {
        if (childCount(pid)) |n| if (n == want) return true;
        pty.sleepMs(10);
    }
    return false;
}

fn expectChildCount(pid: i32, want: usize) !void {
    // shortcut: /proc children is Linux-only; revisit if a portable child reaper is needed
    if (@import("builtin").os.tag != .linux) return;
    try std.testing.expect(waitChildCount(pid, want));
}

/// Read frames until one with `tag` arrives; others are drained. Caller owns payload.
fn waitFrameTag(alloc: std.mem.Allocator, fd: i32, buf: *std.ArrayList(u8), tag: Tag, guard: usize) !?protocol.Parsed {
    for (0..guard) |_| {
        const f = (try readFrameTimeout(fd, buf, alloc, 3000)) orelse return null;
        if (f.tag == tag) return f;
        alloc.free(f.payload);
    }
    return null;
}

/// Read frames until a snapshot arrives; if `panes` is set, require that pane count.
fn waitSnapshot(alloc: std.mem.Allocator, fd: i32, buf: *std.ArrayList(u8), panes: ?usize) !?protocol.Snapshot {
    for (0..40) |_| {
        const f = (try readFrameTimeout(fd, buf, alloc, 3000)) orelse return null;
        if (f.tag != .snapshot) {
            alloc.free(f.payload);
            continue;
        }
        const snap = protocol.parseSnapshot(alloc, f.payload) catch {
            alloc.free(f.payload);
            continue;
        };
        if (panes == null or snap.panes.len == panes.?) {
            const name = try alloc.dupe(u8, snap.name);
            const cwd = try alloc.dupe(u8, snap.cwd);
            var wnames: []const []const u8 = &.{};
            if (snap.window_names.len > 0) {
                const owned = try alloc.alloc([]const u8, snap.window_names.len);
                for (snap.window_names, 0..) |wn, wi| owned[wi] = try alloc.dupe(u8, wn);
                wnames = owned;
            }
            const wflags: []const u8 = if (snap.window_flags.len > 0) try alloc.dupe(u8, snap.window_flags) else &.{};
            if (snap.window_names.len > 0) alloc.free(snap.window_names);
            if (snap.window_flags.len > 0) alloc.free(snap.window_flags);
            alloc.free(f.payload);
            return .{ .cols = snap.cols, .rows = snap.rows, .active_win = snap.active_win, .win_count = snap.win_count, .name = name, .panes = snap.panes, .cwd = cwd, .window_names = wnames, .window_flags = wflags };
        }
        // snap.name/cwd/window name strings point into f.payload (not allocated).
        for (snap.panes) |p| {
            alloc.free(p.cells);
            if (p.saved_main) |sm| alloc.free(sm);
        }
        alloc.free(snap.panes);
        if (snap.window_names.len > 0) alloc.free(snap.window_names);
        if (snap.window_flags.len > 0) alloc.free(snap.window_flags);
        alloc.free(f.payload);
    }
    return null;
}

/// Like waitSnapshot, but also appends pane_output bytes to accs[pane_id].
fn waitSnapshotAcc(alloc: std.mem.Allocator, fd: i32, buf: *std.ArrayList(u8), panes: ?usize, accs: *[8]std.ArrayList(u8)) !?protocol.Snapshot {
    for (0..40) |_| {
        const f = (try readFrameTimeout(fd, buf, alloc, 3000)) orelse return null;
        if (f.tag == .pane_output and f.payload.len >= 4) {
            const id = std.mem.readInt(u32, f.payload[0..4], .little);
            if (id < accs.len) accs[id].appendSlice(alloc, f.payload[4..]) catch {};
        }
        if (f.tag != .snapshot) {
            alloc.free(f.payload);
            continue;
        }
        const snap = protocol.parseSnapshot(alloc, f.payload) catch {
            alloc.free(f.payload);
            continue;
        };
        if (panes == null or snap.panes.len == panes.?) {
            const name = try alloc.dupe(u8, snap.name);
            const cwd = try alloc.dupe(u8, snap.cwd);
            var wnames: []const []const u8 = &.{};
            if (snap.window_names.len > 0) {
                const owned = try alloc.alloc([]const u8, snap.window_names.len);
                for (snap.window_names, 0..) |wn, wi| owned[wi] = try alloc.dupe(u8, wn);
                wnames = owned;
            }
            const wflags: []const u8 = if (snap.window_flags.len > 0) try alloc.dupe(u8, snap.window_flags) else &.{};
            if (snap.window_names.len > 0) alloc.free(snap.window_names);
            if (snap.window_flags.len > 0) alloc.free(snap.window_flags);
            alloc.free(f.payload);
            return .{ .cols = snap.cols, .rows = snap.rows, .active_win = snap.active_win, .win_count = snap.win_count, .name = name, .panes = snap.panes, .cwd = cwd, .window_names = wnames, .window_flags = wflags };
        }
        // snap.name/cwd/window name strings point into f.payload (not allocated).
        for (snap.panes) |p| {
            alloc.free(p.cells);
            if (p.saved_main) |sm| alloc.free(sm);
        }
        alloc.free(snap.panes);
        if (snap.window_names.len > 0) alloc.free(snap.window_names);
        if (snap.window_flags.len > 0) alloc.free(snap.window_flags);
        alloc.free(f.payload);
    }
    return null;
}

/// Read from fd until the peer closes (EOF) or timeout; discards frames.
fn waitPeerClose(fd: i32, timeout_ms: i32) void {
    var waited: i32 = 0;
    var tmp: [512]u8 = undefined;
    while (waited < timeout_ms) : (waited += 10) {
        var pf = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
        if ((std.posix.poll(&pf, 10) catch 0) > 0) {
            const n = pty.readFd(fd, &tmp) catch return;
            if (n == 0) return;
        }
    }
}

/// Drain pane_output frames until `needle` shows up in this pane's output stream.
fn expectPaneOutput(alloc: std.mem.Allocator, fd: i32, buf: *std.ArrayList(u8), needle: []const u8) !void {
    var acc = std.ArrayList(u8).empty;
    defer acc.deinit(alloc);
    for (0..400) |_| {
        const f = (try readFrameTimeout(fd, buf, alloc, 3000)) orelse break;
        defer alloc.free(f.payload);
        if (f.tag != .pane_output or f.payload.len < 4) continue;
        try acc.appendSlice(alloc, f.payload[4..]);
        if (std.mem.indexOf(u8, acc.items, needle) != null) return;
    }
    return error.OutputTimeout;
}

/// Read and discard frames until the stream goes quiet (short timeout).
fn drainFrames(alloc: std.mem.Allocator, fd: i32, buf: *std.ArrayList(u8)) void {
    while (true) {
        const f = (readFrameTimeout(fd, buf, alloc, 100) catch null) orelse return;
        alloc.free(f.payload);
    }
}

test "integration: attach, echo arithmetic in shell, detach/reattach, server kill" {
    const alloc = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/tmp/climux-test-{d}.sock", .{pty.myPid()}) catch unreachable;

    const pid = pty.forkProcess();
    if (pid == 0) {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        const aa = arena.allocator();
        var srv = Server{ .alloc = aa, .shell = "/bin/sh" };
        srv.runSocket(path) catch {};
        c._exit(0);
    }
    try std.testing.expect(pid > 0);
    defer {
        pty.killPid(pid, 9);
        var st: c_int = 0;
        _ = c.waitpid(pid, &st, 0);
    }

    // wait for socket
    var fd: i32 = -1;
    for (0..40) |_| {
        if (pty.connectUnix(path)) |f| {
            fd = f;
            break;
        } else |_| {}
        pty.sleepMs(50);
    }
    try std.testing.expect(fd >= 0);
    defer pty.closeFd(fd);

    var frame_buf = std.ArrayList(u8).empty;
    defer frame_buf.deinit(alloc);
    const send = struct {
        fn f(a: std.mem.Allocator, sock: i32, tag: Tag, payload: []const u8) !void {
            var b = std.ArrayList(u8).empty;
            defer b.deinit(a);
            try protocol.appendFrame(a, &b, tag, payload);
            try pty.writeAll(sock, b.items);
        }
    }.f;

    const hp = try protocol.helloPayload(alloc, .{ .mode = .attach, .cmd = .none, .cols = 80, .rows = 24, .name = "t1" });
    defer alloc.free(hp);
    try send(alloc, fd, .hello, hp);

    // consume snapshot
    var got_snap = false;
    var guard: usize = 0;
    while (!got_snap and guard < 20) : (guard += 1) {
        const f = (try readFrameTimeout(fd, &frame_buf, alloc, 3000)) orelse break;
        defer alloc.free(f.payload);
        if (f.tag == .snapshot) got_snap = true;
    }
    try std.testing.expect(got_snap);

    try send(alloc, fd, .input, "echo $((40+2))\n");

    var saw42 = false;
    guard = 0;
    while (!saw42 and guard < 40) : (guard += 1) {
        const f = (try readFrameTimeout(fd, &frame_buf, alloc, 3000)) orelse break;
        defer alloc.free(f.payload);
        if (f.tag == .pane_output and f.payload.len > 4 and std.mem.indexOf(u8, f.payload[4..], "42") != null) saw42 = true;
    }
    try std.testing.expect(saw42);

    // multi-client: a second attach (100x30) is accepted, gets a snapshot and
    // shares the pane with the first client
    const fd2 = try pty.connectUnix(path);
    defer pty.closeFd(fd2);
    var buf2 = std.ArrayList(u8).empty;
    defer buf2.deinit(alloc);
    const hp2 = try protocol.helloPayload(alloc, .{ .mode = .attach, .cmd = .none, .cols = 100, .rows = 30, .name = "t1" });
    defer alloc.free(hp2);
    try send(alloc, fd2, .hello, hp2);
    var attach2_snap = false;
    var attach2_err = false;
    guard = 0;
    while (!attach2_snap and guard < 20) : (guard += 1) {
        const f = (try readFrameTimeout(fd2, &buf2, alloc, 3000)) orelse break;
        defer alloc.free(f.payload);
        if (f.tag == .snapshot) attach2_snap = true;
        if (f.tag == .err) attach2_err = true;
    }
    try std.testing.expect(attach2_snap); // no "session already attached"
    try std.testing.expect(!attach2_err);
    // the attach broadcasts a snapshot to the first client too
    const attach1 = (try waitSnapshot(alloc, fd, &frame_buf, null)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, attach1);

    // input from either client reaches the shared pane; pane_output is
    // broadcast to both
    try send(alloc, fd2, .input, "echo $((40+3))\n");
    try expectPaneOutput(alloc, fd, &frame_buf, "43");
    try expectPaneOutput(alloc, fd2, &buf2, "43");
    try send(alloc, fd, .input, "echo $((40+4))\n");
    try expectPaneOutput(alloc, fd, &frame_buf, "44");
    try expectPaneOutput(alloc, fd2, &buf2, "44");

    // a resize from one client broadcasts a snapshot to both; the session is
    // sized to the smallest client. fd grows to 90x25 while fd2 is 100x30, so
    // the min must move 80x24 -> 90x25 (a fresh size, not the pre-resize one).
    var rp: [4]u8 = undefined;
    std.mem.writeInt(u16, rp[0..2], 90, .little);
    std.mem.writeInt(u16, rp[2..4], 25, .little);
    try send(alloc, fd, .resize, &rp);
    const snap_a = (try waitSnapshot(alloc, fd, &frame_buf, null)) orelse return error.SnapshotTimeout;
    try std.testing.expectEqual(@as(u16, 90), snap_a.panes[0].grid_cols);
    try std.testing.expectEqual(@as(u16, 25), snap_a.panes[0].grid_rows);
    freeSnapshot(alloc, snap_a);
    const snap_b = (try waitSnapshot(alloc, fd2, &buf2, null)) orelse return error.SnapshotTimeout;
    try std.testing.expectEqual(@as(u16, 90), snap_b.panes[0].grid_cols);
    try std.testing.expectEqual(@as(u16, 25), snap_b.panes[0].grid_rows);
    freeSnapshot(alloc, snap_b);

    try send(alloc, fd, .input, "stty size\n");
    try expectPaneOutput(alloc, fd, &frame_buf, "25 90");
    try expectPaneOutput(alloc, fd2, &buf2, "25 90");

    // detaching the 90x25 client leaves the 100x30 one attached and receiving
    // output; the PTY grows to the survivor's size
    try send(alloc, fd, .detach, "");
    const grown = (try waitSnapshot(alloc, fd2, &buf2, null)) orelse return error.SnapshotTimeout;
    try std.testing.expectEqual(@as(u16, 100), grown.panes[0].grid_cols);
    try std.testing.expectEqual(@as(u16, 30), grown.panes[0].grid_rows);
    freeSnapshot(alloc, grown);
    try send(alloc, fd2, .input, "stty size\n");
    try expectPaneOutput(alloc, fd2, &buf2, "30 100");

    // the last detach keeps the session alive
    try send(alloc, fd2, .detach, "");
    waitPeerClose(fd2, 2000);

    // re-attach after the last detach: the session survived
    const fd3 = try pty.connectUnix(path);
    defer pty.closeFd(fd3);
    var buf3 = std.ArrayList(u8).empty;
    defer buf3.deinit(alloc);
    try send(alloc, fd3, .hello, hp);
    var snap3_has_42 = false;
    guard = 0;
    while (!snap3_has_42 and guard < 20) : (guard += 1) {
        const f = (try readFrameTimeout(fd3, &buf3, alloc, 3000)) orelse break;
        defer alloc.free(f.payload);
        if (f.tag == .snapshot) {
            const snap = protocol.parseSnapshot(alloc, f.payload) catch continue;
            defer {
                for (snap.panes) |p| {
                    alloc.free(p.cells);
                    if (p.saved_main) |sm| alloc.free(sm);
                }
                alloc.free(snap.panes);
                if (snap.window_names.len > 0) alloc.free(snap.window_names);
                if (snap.window_flags.len > 0) alloc.free(snap.window_flags);
            }
            // precise check: find '4' followed by '2'
            outer: for (snap.panes) |p| {
                for (p.cells[0 .. p.cells.len -| 1], 0..) |cell, idx| {
                    if (cell.cp == '4' and p.cells[idx + 1].cp == '2') {
                        snap3_has_42 = true;
                        break :outer;
                    }
                }
            }
        }
        if (f.tag == .err) break;
    }
    try std.testing.expect(snap3_has_42);

    const kp = try protocol.helloPayload(alloc, .{ .mode = .command, .cmd = .kill_server, .cols = 0, .rows = 0, .name = "" });
    defer alloc.free(kp);
    try send(alloc, fd3, .hello, kp);
    // server child should exit
    var st: c_int = 0;
    var waited: usize = 0;
    var exited = false;
    while (waited <= 100 and !exited) {
        const r = c.waitpid(pid, &st, c.W.NOHANG);
        if (r == pid) {
            exited = true;
        } else {
            pty.sleepMs(50);
            waited += 1;
        }
    }
    try std.testing.expect(exited);
}

test "integration: split twice yields 3 panes, per-pane shell output isolated" {
    const alloc = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/tmp/climux-it-split-{d}.sock", .{pty.myPid()}) catch unreachable;
    const pid = try spawnTestServer(path);
    defer killServerChild(pid);

    const fd = try connectRetry(path);
    defer pty.closeFd(fd);
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);

    try sendHello(alloc, fd, "split", 80, 24);
    var snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);

    try sendAction(alloc, fd, .split_vertical);
    snap = (try waitSnapshot(alloc, fd, &buf, 2)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);

    try sendAction(alloc, fd, .split_horizontal);
    snap = (try waitSnapshot(alloc, fd, &buf, 3)) orelse return error.SnapshotTimeout;
    var active_c: u32 = 0;
    for (snap.panes) |p| if (p.active) {
        active_c = p.id;
    };
    freeSnapshot(alloc, snap);
    try std.testing.expect(active_c != 0); // newest pane active after split

    var accs: [8]std.ArrayList(u8) = undefined;
    for (&accs) |*a| a.* = .empty;
    defer {
        for (&accs) |*a| a.deinit(alloc);
    }

    // C goes to the newest pane, then focus moves to the others and each gets
    // a marker only its own shell can produce (the echoed command line shows
    // the expression, not the result). Output is accumulated the whole time so
    // frames arriving before a focus snapshot are not lost.
    try sendTag(alloc, fd, .input, "echo C$((3+3))\n");
    try sendAction(alloc, fd, .focus_up);
    snap = (try waitSnapshotAcc(alloc, fd, &buf, 3, &accs)) orelse return error.SnapshotTimeout;
    var active_b: u32 = 0;
    for (snap.panes) |p| if (p.active) {
        active_b = p.id;
    };
    freeSnapshot(alloc, snap);
    try std.testing.expect(active_b != active_c);
    try sendTag(alloc, fd, .input, "echo B$((2+2))\n");

    try sendAction(alloc, fd, .focus_left);
    snap = (try waitSnapshotAcc(alloc, fd, &buf, 3, &accs)) orelse return error.SnapshotTimeout;
    var active_a: u32 = 0;
    for (snap.panes) |p| if (p.active) {
        active_a = p.id;
    };
    freeSnapshot(alloc, snap);
    try std.testing.expect(active_a != active_b and active_a != active_c);
    try sendTag(alloc, fd, .input, "echo A$((1+1))\n");

    const pane_ids = [_]u32{ active_a, active_b, active_c };
    const markers = [_][]const u8{ "A2", "B4", "C6" };
    var guard: usize = 0;
    while (guard < 200) : (guard += 1) {
        var all_seen = true;
        for (pane_ids, 0..) |id, i| {
            if (std.mem.indexOf(u8, accs[id].items, markers[i]) == null) all_seen = false;
        }
        if (all_seen) break;
        const f = (try readFrameTimeout(fd, &buf, alloc, 3000)) orelse break;
        defer alloc.free(f.payload);
        if (f.tag != .pane_output or f.payload.len < 4) continue;
        const out_id = std.mem.readInt(u32, f.payload[0..4], .little);
        if (out_id < accs.len) accs[out_id].appendSlice(alloc, f.payload[4..]) catch {};
    }
    for (pane_ids, 0..) |id, i| {
        try std.testing.expect(std.mem.indexOf(u8, accs[id].items, markers[i]) != null);
        for (pane_ids, 0..) |oid, j| {
            if (i == j) continue;
            try std.testing.expect(std.mem.indexOf(u8, accs[oid].items, markers[i]) == null);
        }
    }
}

test "integration: focus changes active pane and input follows focus" {
    const alloc = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/tmp/climux-it-focus-{d}.sock", .{pty.myPid()}) catch unreachable;
    const pid = try spawnTestServer(path);
    defer killServerChild(pid);

    const fd = try connectRetry(path);
    defer pty.closeFd(fd);
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);

    try sendHello(alloc, fd, "focus", 80, 24);
    var snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    const first_id = snap.panes[0].id;
    freeSnapshot(alloc, snap);

    try sendAction(alloc, fd, .split_vertical);
    snap = (try waitSnapshot(alloc, fd, &buf, 2)) orelse return error.SnapshotTimeout;
    var new_id: u32 = 0;
    for (snap.panes) |p| if (p.active) {
        new_id = p.id;
    };
    freeSnapshot(alloc, snap);
    try std.testing.expect(new_id != first_id); // split focuses the new pane

    try sendAction(alloc, fd, .focus_left);
    snap = (try waitSnapshot(alloc, fd, &buf, 2)) orelse return error.SnapshotTimeout;
    var active: u32 = 0;
    for (snap.panes) |p| if (p.active) {
        active = p.id;
    };
    freeSnapshot(alloc, snap);
    try std.testing.expectEqual(first_id, active);

    try sendTag(alloc, fd, .input, "echo F$((5+5))\n");
    var out_new = std.ArrayList(u8).empty;
    defer out_new.deinit(alloc);
    var out_focus = std.ArrayList(u8).empty;
    defer out_focus.deinit(alloc);
    var guard: usize = 0;
    while (guard < 120 and std.mem.indexOf(u8, out_focus.items, "F10") == null) : (guard += 1) {
        const f = (try readFrameTimeout(fd, &buf, alloc, 3000)) orelse break;
        defer alloc.free(f.payload);
        if (f.tag != .pane_output or f.payload.len < 4) continue;
        const out_id = std.mem.readInt(u32, f.payload[0..4], .little);
        if (out_id == active) {
            try out_focus.appendSlice(alloc, f.payload[4..]);
        } else if (out_id == new_id) {
            try out_new.appendSlice(alloc, f.payload[4..]);
        }
    }
    try std.testing.expect(std.mem.indexOf(u8, out_focus.items, "F10") != null);
    try std.testing.expect(std.mem.indexOf(u8, out_new.items, "F10") == null);
}

test "integration: kill cascade closes window+session, server exits, children reaped" {
    const alloc = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/tmp/climux-it-kill-{d}.sock", .{pty.myPid()}) catch unreachable;
    const pid = try spawnTestServer(path);
    defer killServerChild(pid);

    var fd: i32 = try connectRetry(path);
    defer {
        if (fd >= 0) pty.closeFd(fd);
    }
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);

    try sendHello(alloc, fd, "kill", 80, 24);
    var snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);

    try sendAction(alloc, fd, .split_vertical);
    snap = (try waitSnapshot(alloc, fd, &buf, 2)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);
    try expectChildCount(pid, 2);

    try sendAction(alloc, fd, .kill_pane);
    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);
    // the killed shell was waitpid-reaped: a zombie would still be listed
    try expectChildCount(pid, 1);

    try sendAction(alloc, fd, .kill_pane);
    const ef = (try waitFrameTag(alloc, fd, &buf, .exit, 40)) orelse return error.ExitTimeout;
    defer alloc.free(ef.payload);
    try expectChildCount(pid, 0);

    // no sessions and (after close) no clients: server auto-exits and is reaped
    pty.closeFd(fd);
    fd = -1;
    try std.testing.expect(waitChildExit(pid, 100));
}

test "integration: abrupt client death keeps server and session, reattach works" {
    const alloc = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/tmp/climux-it-abrupt-{d}.sock", .{pty.myPid()}) catch unreachable;
    const pid = try spawnTestServer(path);
    defer killServerChild(pid);

    const fd1 = try connectRetry(path);
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);
    try sendHello(alloc, fd1, "abrupt", 80, 24);
    const snap1 = (try waitSnapshot(alloc, fd1, &buf, null)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap1);

    // SIGKILL equivalent: socket closed with no detach frame
    pty.closeFd(fd1);
    buf.clearRetainingCapacity();

    var st: c_int = 0;
    try std.testing.expectEqual(@as(i32, 0), c.waitpid(pid, &st, c.W.NOHANG)); // server survived

    // reattach: single deterministic connect (multi-client attach is live)
    const fd2 = try connectRetry(path);
    try sendHello(alloc, fd2, "abrupt", 80, 24);
    const snap2 = (try waitSnapshot(alloc, fd2, &buf, null)) orelse return error.SnapshotTimeout;
    defer pty.closeFd(fd2);
    freeSnapshot(alloc, snap2);

    // the surviving session still runs its shell
    try sendTag(alloc, fd2, .input, "echo $((6*7))\n");
    var out = std.ArrayList(u8).empty;
    defer out.deinit(alloc);
    var saw42 = false;
    var guard: usize = 0;
    while (guard < 120 and !saw42) : (guard += 1) {
        const f = (try readFrameTimeout(fd2, &buf, alloc, 3000)) orelse break;
        defer alloc.free(f.payload);
        if (f.tag != .pane_output or f.payload.len < 4) continue;
        try out.appendSlice(alloc, f.payload[4..]);
        if (std.mem.indexOf(u8, out.items, "42") != null) saw42 = true;
    }
    try std.testing.expect(saw42);
}

test "integration: rapid attach/detach cycles leave server healthy" {
    const alloc = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/tmp/climux-it-rapid-{d}.sock", .{pty.myPid()}) catch unreachable;
    const pid = try spawnTestServer(path);
    defer killServerChild(pid);

    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);
    for (0..5) |_| {
        const cfd = try connectRetry(path);
        try sendHello(alloc, cfd, "rapid", 80, 24);
        const snap = (try waitSnapshot(alloc, cfd, &buf, null)) orelse return error.SnapshotTimeout;
        freeSnapshot(alloc, snap);
        try sendTag(alloc, cfd, .detach, "");
        waitPeerClose(cfd, 2000); // server processed detach: safe to reconnect
        pty.closeFd(cfd);
    }

    const fd = try connectRetry(path);
    defer pty.closeFd(fd);
    try sendHello(alloc, fd, "rapid", 80, 24);
    const snap = (try waitSnapshot(alloc, fd, &buf, null)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);

    try sendTag(alloc, fd, .input, "echo $((6*7))\n");
    var out = std.ArrayList(u8).empty;
    defer out.deinit(alloc);
    var saw42 = false;
    var guard: usize = 0;
    while (guard < 120 and !saw42) : (guard += 1) {
        const f = (try readFrameTimeout(fd, &buf, alloc, 3000)) orelse break;
        defer alloc.free(f.payload);
        if (f.tag != .pane_output or f.payload.len < 4) continue;
        try out.appendSlice(alloc, f.payload[4..]);
        if (std.mem.indexOf(u8, out.items, "42") != null) saw42 = true;
    }
    try std.testing.expect(saw42);
}

test "integration: resize adjusts split, ratio survives terminal resize, kill fills window" {
    const alloc = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/tmp/climux-it-resize-{d}.sock", .{pty.myPid()}) catch unreachable;
    const pid = try spawnTestServer(path);
    defer killServerChild(pid);

    const fd = try connectRetry(path);
    defer pty.closeFd(fd);
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);

    try sendHello(alloc, fd, "resize", 80, 24);
    var snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);

    try sendAction(alloc, fd, .split_vertical);
    snap = (try waitSnapshot(alloc, fd, &buf, 2)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);

    // resize_right moves the border only when the active pane is the left one
    try sendAction(alloc, fd, .focus_left);
    snap = (try waitSnapshot(alloc, fd, &buf, 2)) orelse return error.SnapshotTimeout;
    var left_id: u32 = 0;
    var right_id: u32 = 0;
    var left_w0: u16 = 0;
    var right_w0: u16 = 0;
    for (snap.panes) |p| {
        if (p.active) {
            left_id = p.id;
            left_w0 = p.w;
            try std.testing.expectEqual(@as(u16, 0), p.x); // focus_left landed on the left pane
        } else {
            right_id = p.id;
            right_w0 = p.w;
        }
    }
    freeSnapshot(alloc, snap);
    try std.testing.expect(left_id != 0 and right_id != 0);
    try std.testing.expectEqual(@as(u16, 80), left_w0 + 1 + right_w0);

    // edge no-op: the left pane has no border to its left, so no snapshot is sent
    try sendAction(alloc, fd, .resize_left);
    var noop_snap = false;
    while (true) {
        const f = (try readFrameTimeout(fd, &buf, alloc, 500)) orelse break;
        defer alloc.free(f.payload);
        if (f.tag == .snapshot) noop_snap = true;
    }
    try std.testing.expect(!noop_snap);

    try sendAction(alloc, fd, .resize_right);
    snap = (try waitSnapshot(alloc, fd, &buf, 2)) orelse return error.SnapshotTimeout;
    var left_w1: u16 = 0;
    var left_h1: u16 = 0;
    var right_w1: u16 = 0;
    for (snap.panes) |p| {
        if (p.id == left_id) {
            left_w1 = p.w;
            left_h1 = p.h;
        } else {
            right_w1 = p.w;
        }
    }
    freeSnapshot(alloc, snap);
    try std.testing.expect(left_w1 > left_w0);
    try std.testing.expect(right_w1 < right_w0);
    try std.testing.expectEqual(@as(u16, 80), left_w1 + 1 + right_w1);

    // stty size in the (active, left) pane reports the new rows/cols
    try sendTag(alloc, fd, .input, "stty size\n");
    var want_buf: [32]u8 = undefined;
    const want = std.fmt.bufPrint(&want_buf, "{d} {d}", .{ left_h1, left_w1 }) catch unreachable;
    var saw_stty = false;
    var guard: usize = 0;
    while (!saw_stty and guard < 40) : (guard += 1) {
        const f = (try readFrameTimeout(fd, &buf, alloc, 3000)) orelse break;
        defer alloc.free(f.payload);
        if (f.tag == .pane_output and f.payload.len > 4 and std.mem.indexOf(u8, f.payload[4..], want) != null) saw_stty = true;
    }
    try std.testing.expect(saw_stty);

    // terminal resize keeps the ratio: left ~55% of the usable width, panes still tile
    var rp: [4]u8 = undefined;
    std.mem.writeInt(u16, rp[0..2], 120, .little);
    std.mem.writeInt(u16, rp[2..4], 30, .little);
    try sendTag(alloc, fd, .resize, &rp);
    snap = (try waitSnapshot(alloc, fd, &buf, 2)) orelse return error.SnapshotTimeout;
    var lx: u16 = 0;
    var lw: u16 = 0;
    var rx: u16 = 0;
    var rw: u16 = 0;
    var lh: u16 = 0;
    var rh: u16 = 0;
    for (snap.panes) |p| {
        if (p.id == left_id) {
            lx = p.x;
            lw = p.w;
            lh = p.h;
        } else {
            rx = p.x;
            rw = p.w;
            rh = p.h;
        }
    }
    freeSnapshot(alloc, snap);
    try std.testing.expectEqual(@as(u16, 0), lx);
    try std.testing.expectEqual(lw + 1, rx);
    try std.testing.expectEqual(@as(u16, 120), lw + 1 + rw);
    try std.testing.expectEqual(@as(u16, 30), lh);
    try std.testing.expectEqual(@as(u16, 30), rh);
    const permille = @as(u32, lw) * 1000 / 119; // 550 after one resize_right, within rounding
    try std.testing.expect(permille >= 525 and permille <= 575);

    // kill the resized pane: survivor fills the window and its stty size matches
    try sendAction(alloc, fd, .kill_pane);
    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    try std.testing.expectEqual(@as(u16, 0), snap.panes[0].x);
    try std.testing.expectEqual(@as(u16, 0), snap.panes[0].y);
    try std.testing.expectEqual(@as(u16, 120), snap.panes[0].w);
    try std.testing.expectEqual(@as(u16, 30), snap.panes[0].h);
    try std.testing.expectEqual(right_id, snap.panes[0].id);
    freeSnapshot(alloc, snap);

    try sendTag(alloc, fd, .input, "stty size\n");
    var saw_stty2 = false;
    guard = 0;
    while (!saw_stty2 and guard < 40) : (guard += 1) {
        const f = (try readFrameTimeout(fd, &buf, alloc, 3000)) orelse break;
        defer alloc.free(f.payload);
        if (f.tag == .pane_output and f.payload.len > 4 and std.mem.indexOf(u8, f.payload[4..], "30 120") != null) saw_stty2 = true;
    }
    try std.testing.expect(saw_stty2);
}

test "integration: zoom toggles active pane to full window and restores layout" {
    const alloc = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/tmp/climux-it-zoom-{d}.sock", .{pty.myPid()}) catch unreachable;
    const pid = try spawnTestServer(path);
    defer killServerChild(pid);

    const fd = try connectRetry(path);
    defer pty.closeFd(fd);
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);

    // 1. attach 80x24, split -> 2 panes
    try sendHello(alloc, fd, "zoom", 80, 24);
    var snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);

    try sendAction(alloc, fd, .split_vertical);
    snap = (try waitSnapshot(alloc, fd, &buf, 2)) orelse return error.SnapshotTimeout;
    var id0: u32 = 0;
    var id1: u32 = 0;
    for (snap.panes, 0..) |p, i| {
        if (i == 0) id0 = p.id else id1 = p.id;
    }
    freeSnapshot(alloc, snap);
    try std.testing.expect(id0 != 0 and id1 != 0 and id0 != id1);

    // 2. zoom -> one pane, active, at the full window rect
    try sendAction(alloc, fd, .zoom_toggle);
    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    try std.testing.expect(snap.panes[0].active);
    try std.testing.expectEqual(@as(u16, 0), snap.panes[0].x);
    try std.testing.expectEqual(@as(u16, 0), snap.panes[0].y);
    try std.testing.expectEqual(@as(u16, 80), snap.panes[0].w);
    try std.testing.expectEqual(@as(u16, 24), snap.panes[0].h);
    freeSnapshot(alloc, snap);

    // 3. the PTY really is the full window size while zoomed
    try sendTag(alloc, fd, .input, "stty size\n");
    var saw_stty = false;
    var guard: usize = 0;
    while (!saw_stty and guard < 40) : (guard += 1) {
        const f = (try readFrameTimeout(fd, &buf, alloc, 3000)) orelse break;
        defer alloc.free(f.payload);
        if (f.tag == .pane_output and f.payload.len > 4 and std.mem.indexOf(u8, f.payload[4..], "24 80") != null) saw_stty = true;
    }
    try std.testing.expect(saw_stty);

    // 4. unzoom -> 2 panes, same ids, still tiling 80 columns
    try sendAction(alloc, fd, .zoom_toggle);
    snap = (try waitSnapshot(alloc, fd, &buf, 2)) orelse return error.SnapshotTimeout;
    var sum_w: u16 = 0;
    var saw0 = false;
    var saw1 = false;
    for (snap.panes) |p| {
        sum_w += p.w;
        if (p.id == id0) saw0 = true;
        if (p.id == id1) saw1 = true;
    }
    freeSnapshot(alloc, snap);
    try std.testing.expect(saw0 and saw1);
    try std.testing.expectEqual(@as(u16, 80), sum_w + 1);

    // 5. zoom then focus_left -> auto-unzoom, left pane active at x == 0
    try sendAction(alloc, fd, .zoom_toggle);
    try sendAction(alloc, fd, .focus_left);
    snap = (try waitSnapshot(alloc, fd, &buf, 2)) orelse return error.SnapshotTimeout;
    var active_x: u16 = 1;
    for (snap.panes) |p| if (p.active) {
        active_x = p.x;
    };
    freeSnapshot(alloc, snap);
    try std.testing.expectEqual(@as(u16, 0), active_x);

    // 6. zoom then split -> auto-unzoom then split -> 3 panes
    try sendAction(alloc, fd, .zoom_toggle);
    try sendAction(alloc, fd, .split_vertical);
    snap = (try waitSnapshot(alloc, fd, &buf, 3)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);

    // 7. zoom then kill -> auto-unzoom then kill -> 2 panes tiled
    try sendAction(alloc, fd, .zoom_toggle);
    try sendAction(alloc, fd, .kill_pane);
    snap = (try waitSnapshot(alloc, fd, &buf, 2)) orelse return error.SnapshotTimeout;
    sum_w = 0;
    for (snap.panes) |p| sum_w += p.w;
    freeSnapshot(alloc, snap);
    try std.testing.expectEqual(@as(u16, 80), sum_w + 1);
}

test "integration: copy-mode scroll composes history viewport and anchors on output" {
    const alloc = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/tmp/climux-it-copy-{d}.sock", .{pty.myPid()}) catch unreachable;
    const pid = try spawnTestServer(path);
    defer killServerChild(pid);

    const fd = try connectRetry(path);
    defer pty.closeFd(fd);
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);

    try sendHello(alloc, fd, "copy", 80, 24);
    var snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);

    // Fill the scrollback, then wait for a trailing marker so the grid is quiet.
    try sendTag(alloc, fd, .input, "seq 1 100; echo MK$((40+2))\n");
    try expectPaneOutput(alloc, fd, &buf, "MK42");
    drainFrames(alloc, fd, &buf);

    try sendAction(alloc, fd, .copy_mode);
    const live = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    defer freeSnapshot(alloc, live);
    try std.testing.expectEqual(@as(u16, 0), live.panes[0].copy_offset);

    // copy_up moves the cursor inside the viewport; the view follows only once
    // the cursor reaches the top edge.
    try sendAction(alloc, fd, .copy_up);
    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    try std.testing.expectEqual(@as(u16, 0), snap.panes[0].copy_offset);
    freeSnapshot(alloc, snap);
    var followed = false;
    for (0..40) |_| {
        try sendAction(alloc, fd, .copy_up);
        snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
        if (snap.panes[0].copy_offset > 0) followed = true;
        freeSnapshot(alloc, snap);
        if (followed) break;
    }
    try std.testing.expect(followed);

    // Page up adds the pane row count; home goes to the oldest, end returns live.
    try sendAction(alloc, fd, .copy_page_up);
    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    try std.testing.expectEqual(@as(u16, 25), snap.panes[0].copy_offset);
    freeSnapshot(alloc, snap);
    try sendAction(alloc, fd, .copy_home);
    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    try std.testing.expect(snap.panes[0].copy_offset > 25);
    freeSnapshot(alloc, snap);
    try sendAction(alloc, fd, .copy_end);
    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    try std.testing.expectEqual(@as(u16, 0), snap.panes[0].copy_offset);
    freeSnapshot(alloc, snap);

    // Scrolled back while output arrives: the offset anchors with the new lines
    // instead of the view jumping to other content.
    try sendAction(alloc, fd, .copy_page_up);
    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    try std.testing.expectEqual(@as(u16, 24), snap.panes[0].copy_offset);
    freeSnapshot(alloc, snap);
    try sendTag(alloc, fd, .input, "seq 200 260; echo MK$((6*7))\n");
    try expectPaneOutput(alloc, fd, &buf, "MK42");
    try sendAction(alloc, fd, .copy_page_down);
    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    try std.testing.expect(snap.panes[0].copy_offset >= 61); // grew by the 61 new lines, then -24
    freeSnapshot(alloc, snap);

    // Exit drops copy state and restores live cells.
    try sendAction(alloc, fd, .copy_exit);
    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    try std.testing.expectEqual(@as(u16, 0), snap.panes[0].copy_offset);
    freeSnapshot(alloc, snap);
}

test "integration: copy-mode selection yank sends clipboard and exits" {
    const alloc = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/tmp/climux-it-yank-{d}.sock", .{pty.myPid()}) catch unreachable;
    const pid = try spawnTestServer(path);
    defer killServerChild(pid);

    const fd = try connectRetry(path);
    defer pty.closeFd(fd);
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);

    try sendHello(alloc, fd, "yank", 80, 24);
    var snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);

    try sendTag(alloc, fd, .input, "printf 'ABCDEFGHIJ\\n'\n");
    try expectPaneOutput(alloc, fd, &buf, "ABCDEFGHIJ");
    drainFrames(alloc, fd, &buf);

    // Cursor starts on the prompt row right below the output. Up one row is the
    // output line; anchor there, then drive on the observed copy view instead of
    // a fixed count: snapshots can lag behind queued pane-output frames, so keep
    // pressing left until the view reports the cursor at col 0, then right x4
    // selects "ABCDE".
    try sendAction(alloc, fd, .copy_mode);
    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);
    try sendAction(alloc, fd, .copy_up);
    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);
    try sendAction(alloc, fd, .copy_toggle);
    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);
    // Hammer left (the server queues one snapshot per action, so reading one
    // snapshot per extra left never catches up), then read until the copy view
    // itself reports the cursor at col 0. Derive the expected text from that
    // view instead of assuming a prompt width.
    for (0..40) |_| try sendAction(alloc, fd, .copy_left);
    var sel: ?protocol.CopyView = null;
    for (0..400) |_| {
        snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
        if (snap.panes[0].copy_view) |cv| {
            if (cv.cursor_col == 0 and cv.sel_col_start == 0) sel = cv;
        }
        freeSnapshot(alloc, snap);
        if (sel != null) break;
    }
    const cv = sel orelse return error.NoCopyView;
    try std.testing.expectEqual(cv.sel_row_start, cv.sel_row_end);
    const end: usize = @min(@as(usize, cv.sel_col_end), 9);
    const expected = "ABCDEFGHIJ"[0 .. end + 1];
    try sendAction(alloc, fd, .copy_yank);

    const clip = (try waitFrameTag(alloc, fd, &buf, .clipboard, 40)) orelse return error.ClipboardTimeout;
    defer alloc.free(clip.payload);
    try std.testing.expectEqualStrings(expected, clip.payload);

    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    try std.testing.expectEqual(@as(u16, 0), snap.panes[0].copy_offset);
    try std.testing.expect(snap.panes[0].copy_view == null);
    freeSnapshot(alloc, snap);

    // y with no selection exits copy mode and sends no clipboard frame.
    try sendAction(alloc, fd, .copy_mode);
    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);
    try sendAction(alloc, fd, .copy_yank);
    var got_clip = false;
    var got_snap = false;
    for (0..40) |_| {
        const f = (try readFrameTimeout(fd, &buf, alloc, 3000)) orelse break;
        alloc.free(f.payload);
        if (f.tag == .clipboard) got_clip = true;
        if (f.tag == .snapshot) {
            got_snap = true;
            break;
        }
    }
    try std.testing.expect(got_snap);
    try std.testing.expect(!got_clip);
}

test "encodeMouse picks SGR, UTF-8 and X10 per tracked mode" {
    const a = std.testing.allocator;
    const g = try vt.Grid.init(a, 10, 4);
    defer g.deinit();
    var out = std.ArrayList(u8).empty;
    defer out.deinit(a);

    g.mouse_mode = vt.mouse_button | vt.mouse_sgr;
    try encodeMouse(&out, a, g, .{ .kind = protocol.MouseKind.press, .button = 0, .mods = 0, .x = 2, .y = 1 });
    try std.testing.expectEqualStrings("\x1b[<0;3;2M", out.items);
    out.clearRetainingCapacity();
    // SGR release keeps the button and uses the final 'm'.
    try encodeMouse(&out, a, g, .{ .kind = protocol.MouseKind.release, .button = 2, .mods = 0, .x = 0, .y = 0 });
    try std.testing.expectEqualStrings("\x1b[<2;1;1m", out.items);
    out.clearRetainingCapacity();
    // Wheel up with shift+ctrl: 64 + 4 + 16.
    try encodeMouse(&out, a, g, .{ .kind = protocol.MouseKind.wheel_up, .button = 3, .mods = protocol.MouseMods.shift | protocol.MouseMods.ctrl, .x = 0, .y = 0 });
    try std.testing.expectEqualStrings("\x1b[<84;1;1M", out.items);
    out.clearRetainingCapacity();

    // X10 form: ESC [ M, button+32, x+33, y+33.
    g.mouse_mode = vt.mouse_button;
    try encodeMouse(&out, a, g, .{ .kind = protocol.MouseKind.press, .button = 0, .mods = 0, .x = 0, .y = 0 });
    try std.testing.expectEqualStrings("\x1b[M\x20\x21\x21", out.items);
    out.clearRetainingCapacity();

    // UTF-8 form (1005) matches X10 for small coordinates.
    g.mouse_mode = vt.mouse_button | vt.mouse_utf8;
    try encodeMouse(&out, a, g, .{ .kind = protocol.MouseKind.press, .button = 0, .mods = 0, .x = 0, .y = 0 });
    try std.testing.expectEqualStrings("\x1b[M\x20\x21\x21", out.items);
}

test "integration: mouse wheel scrolls, drag selects and yanks" {
    const alloc = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/tmp/climux-it-mouse-{d}.sock", .{pty.myPid()}) catch unreachable;
    const pid = try spawnTestServer(path);
    defer killServerChild(pid);

    const fd = try connectRetry(path);
    defer pty.closeFd(fd);
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);

    try sendHello(alloc, fd, "mouse", 80, 24);
    var snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);

    try sendTag(alloc, fd, .input, "seq 1 100; echo MK$((40+2))\n");
    try expectPaneOutput(alloc, fd, &buf, "MK42");
    drainFrames(alloc, fd, &buf);

    // Wheel up without app tracking enters copy mode and scrolls.
    try sendMouse(alloc, fd, .{ .kind = protocol.MouseKind.wheel_up, .button = 3, .mods = 0, .x = 10, .y = 5 });
    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    try std.testing.expect(snap.panes[0].copy_offset > 0);
    freeSnapshot(alloc, snap);

    // Press + drag selects; the snapshot reports the growing selection rect.
    try sendMouse(alloc, fd, .{ .kind = protocol.MouseKind.press, .button = 0, .mods = 0, .x = 0, .y = 5 });
    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);
    try sendMouse(alloc, fd, .{ .kind = protocol.MouseKind.drag, .button = 0, .mods = 0, .x = 5, .y = 5 });
    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    const cv = snap.panes[0].copy_view orelse return error.NoCopyView;
    try std.testing.expectEqual(@as(u16, 0), cv.sel_col_start);
    try std.testing.expectEqual(@as(u16, 5), cv.sel_col_end);
    freeSnapshot(alloc, snap);

    // Yank sends the selected text and returns to live.
    try sendAction(alloc, fd, .copy_yank);
    const clip = (try waitFrameTag(alloc, fd, &buf, .clipboard, 40)) orelse return error.ClipboardTimeout;
    defer alloc.free(clip.payload);
    try std.testing.expect(clip.payload.len > 0);
    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    try std.testing.expectEqual(@as(u16, 0), snap.panes[0].copy_offset);
    try std.testing.expect(snap.panes[0].copy_view == null);
    freeSnapshot(alloc, snap);
}

fn snapContains(snap: protocol.Snapshot, needle: []const u8) bool {    if (needle.len == 0) return true;
    for (snap.panes) |p| {
        if (p.cells.len < needle.len) continue;
        var i: usize = 0;
        while (i + needle.len <= p.cells.len) : (i += 1) {
            var ok = true;
            for (needle, 0..) |ch, j| {
                if (p.cells[i + j].cp != ch) {
                    ok = false;
                    break;
                }
            }
            if (ok) return true;
        }
    }
    return false;
}

test "integration: restart restores session/layout/cwd/scrollback from state file" {
    const alloc = std.testing.allocator;
    var sock_buf: [128]u8 = undefined;
    const sock_a = std.fmt.bufPrint(&sock_buf, "/tmp/climux-it-persist-a-{d}.sock", .{pty.myPid()}) catch unreachable;
    var sock_buf_b: [128]u8 = undefined;
    const sock_b = std.fmt.bufPrint(&sock_buf_b, "/tmp/climux-it-persist-b-{d}.sock", .{pty.myPid()}) catch unreachable;
    var state_buf: [160]u8 = undefined;
    const state_path = std.fmt.bufPrint(&state_buf, "/tmp/climux-it-persist-{d}/state.bin", .{pty.myPid()}) catch unreachable;

    const expected_cwd = pty.readCwd(alloc, pty.myPid()) orelse switch (@import("builtin").os.tag) {
        .linux, .macos => return error.NoCwd,
        else => return error.SkipZigTest,
    };
    defer alloc.free(expected_cwd);

    // Server A: create session, emit marker into scrollback, split, detach, kill.
    const pid_a = try spawnTestServerWithState(sock_a, state_path);
    {
        const fd = try connectRetry(sock_a);
        defer pty.closeFd(fd);
        var buf = std.ArrayList(u8).empty;
        defer buf.deinit(alloc);

        try sendHello(alloc, fd, "persist", 80, 24);
        var snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
        freeSnapshot(alloc, snap);

        // Marker must land in history (scroll off the live grid), then keep a tail marker.
        try sendTag(alloc, fd, .input, "echo RESTORE_MK_77; seq 1 80; echo DONE_77\n");
        try expectPaneOutput(alloc, fd, &buf, "DONE_77");
        drainFrames(alloc, fd, &buf);

        try sendAction(alloc, fd, .split_vertical);
        snap = (try waitSnapshot(alloc, fd, &buf, 2)) orelse return error.SnapshotTimeout;
        freeSnapshot(alloc, snap);

        // Make the marker-bearing pane active so restore + copy mode target it.
        try sendAction(alloc, fd, .focus_left);
        snap = (try waitSnapshot(alloc, fd, &buf, 2)) orelse return error.SnapshotTimeout;
        freeSnapshot(alloc, snap);

        try sendTag(alloc, fd, .detach, "");
        waitPeerClose(fd, 2000);
    }
    killServerChild(pid_a);

    // Server B: same state path restores structure/context, not live processes.
    const pid_b = try spawnTestServerWithState(sock_b, state_path);
    defer killServerChild(pid_b);
    {
        const fd = try connectRetry(sock_b);
        defer pty.closeFd(fd);
        var buf = std.ArrayList(u8).empty;
        defer buf.deinit(alloc);

        try sendHello(alloc, fd, "persist", 80, 24);
        var snap = (try waitSnapshot(alloc, fd, &buf, 2)) orelse return error.SnapshotTimeout;
        try std.testing.expectEqualStrings("persist", snap.name);
        try std.testing.expectEqual(@as(u16, 1), snap.win_count);
        try std.testing.expectEqual(@as(usize, 2), snap.panes.len);
        freeSnapshot(alloc, snap);

        // Restored cwd: pane shell was respawned in the saved cwd.
        try sendTag(alloc, fd, .input, "pwd\n");
        var out = std.ArrayList(u8).empty;
        defer out.deinit(alloc);
        var saw_cwd = false;
        var guard: usize = 0;
        while (guard < 120 and !saw_cwd) : (guard += 1) {
            const f = (try readFrameTimeout(fd, &buf, alloc, 3000)) orelse break;
            defer alloc.free(f.payload);
            if (f.tag != .pane_output or f.payload.len < 4) continue;
            try out.appendSlice(alloc, f.payload[4..]);
            if (std.mem.indexOf(u8, out.items, expected_cwd) != null) saw_cwd = true;
        }
        try std.testing.expect(saw_cwd);

        // Scrollback restored: copy mode can scroll into pre-restart output.
        try sendAction(alloc, fd, .copy_mode);
        snap = (try waitSnapshot(alloc, fd, &buf, 2)) orelse return error.SnapshotTimeout;
        freeSnapshot(alloc, snap);
        var found = false;
        var saw_offset = false;
        var i: usize = 0;
        while (i < 120 and !found) : (i += 1) {
            try sendAction(alloc, fd, .copy_page_up);
            snap = (try waitSnapshot(alloc, fd, &buf, 2)) orelse return error.SnapshotTimeout;
            if (snap.panes[0].copy_offset > 0) saw_offset = true;
            found = snapContains(snap, "RESTORE_MK_77");
            freeSnapshot(alloc, snap);
        }
        try std.testing.expect(saw_offset);
        try std.testing.expect(found);
    }

    // cleanup temp state dir/file
    std.Io.Dir.cwd().deleteFile(std.testing.io, state_path) catch {};
    // remove the temp dir (best-effort)
    var dir_buf: [160]u8 = undefined;
    const dir_path = std.fmt.bufPrint(&dir_buf, "/tmp/climux-it-persist-{d}", .{pty.myPid()}) catch return;
    var z: [161]u8 = undefined;
    @memcpy(z[0..dir_path.len], dir_path);
    z[dir_path.len] = 0;
    _ = std.c.rmdir(@ptrCast(&z));
}

