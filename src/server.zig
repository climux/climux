//! Daemon: owns sessions/windows/panes, poll loop over [signalfd, listener,
//! clients..., pane masters...]. Single-threaded.
//! Memory: persistent objects use a freeing allocator (s.alloc); temp work uses
//! short-lived arenas (e.g. saveState) so RSS stays bounded.
const std = @import("std");
const protocol = @import("protocol.zig");
const layout = @import("layout.zig");
const vt = @import("vt.zig");
const pty = @import("pty.zig");
const state_mod = @import("state.zig");


const c = std.c;
const Tag = protocol.Tag;

extern "c" fn time(t: ?*i64) i64;
extern "c" var environ: [*:null]?[*:0]u8;
extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;

fn exitCodeOf(status_raw: c_int) i32 {
    const st: u32 = @bitCast(status_raw);
    if (c.W.IFEXITED(st)) return @intCast(c.W.EXITSTATUS(st));
    if (c.W.IFSIGNALED(st)) return -@as(i32, @intCast(@intFromEnum(c.W.TERMSIG(st))));
    return 0;
}

fn nowMs() i64 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &ts) != 0) return 0;
    return @as(i64, @intCast(ts.sec)) * 1000 + @divTrunc(@as(i64, @intCast(ts.nsec)), 1_000_000);
}

// Self-pipe: signal handlers write one byte; the poll loop drains it.
var sig_pipe_w: std.posix.fd_t = -1;
var sig_exit: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
var sig_reload: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
fn onSignal(sig: std.posix.SIG) callconv(.c) void {
    if (sig == std.posix.SIG.TERM or sig == std.posix.SIG.INT or sig == std.posix.SIG.HUP) sig_exit.store(true, .release);
    if (sig == std.posix.SIG.USR1) sig_reload.store(true, .release);
    if (sig_pipe_w >= 0) {
        const b = [_]u8{1};
        _ = c.write(sig_pipe_w, &b, 1);
    }
}

pub const PaneState = enum(u8) {
    alive, // PTY + process running
    disconnected, // PTY master disconnected/closed; process disposition pending
    zombie, // process exited and reaped; final disposition pending
    dead, // remain-on-exit: process exited, PTY closed, pane kept for respawn
};

const Pane = struct {
    id: u32,
    pid: i32,
    fd: i32,
    grid: *vt.Grid,
    session: *Session,
    window: *Window,
    rect: layout.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 }, // last laid-out screen box
    state: PaneState = .alive,
    dead: bool = false,
    border_style: u8 = 0, // 0 = inherit session
    pipe_fd: std.posix.fd_t = -1,
    cwd_cache: []u8 = &.{},
    cwd_cache_ts: i64 = 0,
    comm_cache: []u8 = &.{},
    comm_cache_ts: i64 = 0,
    sync_started_ms: i64 = 0,
    last_output_ms: i64 = 0,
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
    monitor_activity: bool = true,
    monitor_bell: bool = true,
    last_output: i64 = 0,
    layout_preset: u8 = 0, // for cycle
    layout_saved: [5]?[]u8 = [_]?[]u8{null} ** 5,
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
    drop_seen: u64 = 0, // history drops already applied to absolute line ids
};
fn histDrops(g: *vt.Grid) u64 {
    if (g.history) |h| return h.total - h.len;
    return 0;
}
fn syncCopyHistory(cp: *Copy, g: *vt.Grid) void {
    const drops = histDrops(g);
    if (drops <= cp.drop_seen) return;
    const delta: usize = @intCast(@min(drops - cp.drop_seen, std.math.maxInt(usize)));
    cp.drop_seen = drops;
    cp.cursor.line -|= delta;
    if (cp.anchor) |a| cp.anchor = .{ .line = a.line -| delta, .col = a.col };
    cp.origin_a.line -|= delta;
    cp.origin_b.line -|= delta;
}
const Session = struct {
    name: []u8,
    group: []u8 = &.{}, // session group (empty = none)
    root: []u8 = &.{}, // creation/project dir (empty = unknown)
    windows: std.ArrayList(*Window) = .empty,
    active_win: usize = 0,
    last_win: usize = 0,
    cols: u16 = 80,
    rows: u16 = 24,
    copy: ?Copy = null,
    buffers: std.ArrayList([]u8) = .empty, // paste buffers, oldest first (newest last)
    border_drag: bool = false,
    border_style: u8 = 1,
    last_search: ?[]u8 = null,
    last_search_dir: u8 = 0,
    last_search_case: bool = false,
    last_snap_hash: u64 = 0, // skip sending an identical snapshot
    client_env: std.ArrayList(pty.EnvEntry) = .empty, // present allowlisted vars from last attaching client
    has_client_env: bool = false, // attach sent an env block (even empty = unset all)
};
const max_buffers: usize = 20;

/// wait-for channel: a name, a lock state and the fds parked on it.
const Channel = struct {
    name: []u8,
    locked: bool = false,
    waiters: std.ArrayList(i32) = .empty,
};

fn pushBuffer(sess: *Session, alloc: std.mem.Allocator, data: []const u8) void {
    if (data.len == 0) return;
    if (bufferAt(sess, 0)) |top| {
        if (std.mem.eql(u8, top, data)) return; // dedupe consecutive identical yanks
    }
    const copy = alloc.dupe(u8, data) catch return;
    if (sess.buffers.items.len >= max_buffers) {
        alloc.free(sess.buffers.items[0]);
        _ = sess.buffers.orderedRemove(0);
    }
    sess.buffers.append(alloc, copy) catch {
        alloc.free(copy);
        return;
    };
}
/// 0 = newest.
fn bufferAt(sess: *Session, n: usize) ?[]u8 {
    if (n >= sess.buffers.items.len) return null;
    return sess.buffers.items[sess.buffers.items.len - 1 - n];
}
fn freeBuffers(sess: *Session, alloc: std.mem.Allocator) void {
    for (sess.buffers.items) |b| alloc.free(b);
    sess.buffers.deinit(alloc);
}

fn channelGet(s: *Server, name: []const u8) !*Channel {
    for (s.channels.items) |*ch| {
        if (std.mem.eql(u8, ch.name, name)) return ch;
    }
    const nm = try s.alloc.dupe(u8, name);
    errdefer s.alloc.free(nm);
    try s.channels.append(s.alloc, .{ .name = nm });
    return &s.channels.items[s.channels.items.len - 1];
}

fn wakeWaiters(s: *Server, ch: *Channel) void {
    for (ch.waiters.items) |wfd| {
        for (s.clients.items) |wcl| {
            if (wcl.fd != wfd) continue;
            s.sendText(wfd, .result, "ok");
            wcl.close_after = true;
            break;
        }
    }
    ch.waiters.clearRetainingCapacity();
}

fn pasteBuffer(s: *Server, sess: *Session, buf: []const u8) void {
    if (s.activePane(sess)) |p| {
        if (p.dead or p.fd < 0) return;
        if (p.grid.bracketed_paste) {
            pty.writeAllRaw(p.fd, "\x1b[200~") catch {};
            _ = pty.writeAllWait(p.fd, buf, 100);
            pty.writeAllRaw(p.fd, "\x1b[201~") catch {};
        } else {
            _ = pty.writeAllWait(p.fd, buf, 100);
        }
    }
}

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
    events: bool = false,
    view_win: ?usize = null,
};

const IdleWaiter = struct { fd: i32, pane_id: u32, deadline_ms: i64, quiet_ms: i64 = 120 };
const SelRect = struct { x0: usize, x1: usize, y0: usize, y1: usize };
const VPos = struct { row: usize, col: usize };

fn absCell(g: *vt.Grid, abs_line: usize, col: usize) vt.Cell {
    const hlen: usize = if (g.history) |h| h.len else 0;
    if (abs_line < hlen) {
        const h = &g.history.?;
        if (col >= h.cols) return .{};
        return h.cellAt(abs_line, col);
    }
    return g.cellAt(col, abs_line - hlen);
}

fn lowerCp(cp: u21) u21 {
    return if (cp >= 'A' and cp <= 'Z') cp + 32 else cp;
}

/// Virtual line as a cell slice: history line (trimmed) or the live grid row.
fn absLine(g: *vt.Grid, abs_line: usize) []const vt.Cell {
    const hlen: usize = if (g.history) |h| h.len else 0;
    if (abs_line < hlen) return g.history.?.line(abs_line);
    return g.cells[(abs_line - hlen) * g.cols .. (abs_line - hlen + 1) * g.cols];
}

/// Match a decoded query at `col` inside one line slice; missing cells are
/// blank, like absCell pads them.
fn matchCells(cells: []const vt.Cell, col: usize, q: []const u21, case_sensitive: bool) bool {
    for (q, 0..) |qc, j| {
        const x = col + j;
        if (x < cells.len and cells[x].cp == 0 and x > 0 and vt.cpWidth(cells[x - 1].cp) == 2) return false;
        const raw: u21 = if (x < cells.len and cells[x].cp != 0) cells[x].cp else ' ';
        const cp = if (case_sensitive) raw else lowerCp(raw);
        if (cp != qc) return false;
    }
    return true;
}

fn matchAt(g: *vt.Grid, abs_line: usize, col: usize, q: []const u21, case_sensitive: bool) bool {
    if (q.len == 0 or col + q.len > g.cols) return false;
    return matchCells(absLine(g, abs_line), col, q, case_sensitive);
}

fn lineIsBlank(g: *vt.Grid, abs_line: usize) bool {
    const cells = absLine(g, abs_line);
    for (cells) |cell| {
        if (cell.cp != 0 and cell.cp != ' ') return false;
    }
    return true;
}

fn decodeQuery(query: []const u8, out: *[256]u21, case_sensitive: bool) usize {
    var qlen: usize = 0;
    var it: std.unicode.Utf8Iterator = .{ .bytes = query, .i = 0 };
    while (it.nextCodepoint()) |cp| {
        if (qlen >= out.len) break;
        out[qlen] = if (case_sensitive) cp else lowerCp(cp);
        qlen += 1;
    }
    return qlen;
}

fn countMatches(g: *vt.Grid, query: []const u8, case_sensitive: bool) u16 {
    var qbuf: [256]u21 = undefined;
    const qlen = decodeQuery(query, &qbuf, case_sensitive);
    if (qlen == 0) return 0;
    const q = qbuf[0..qlen];
    const total = totalLines(g);
    if (total == 0 or g.cols < qlen) return 0;
    var n: u16 = 0;
    var line: usize = 0;
    while (line < total) : (line += 1) {
        const cells = absLine(g, line);
        var col: usize = 0;
        while (col + qlen <= g.cols) : (col += 1) {
            if (matchCells(cells, col, q, case_sensitive)) {
                n +|= 1;
                if (n >= 999) return n;
                col += qlen; // skip past match (display count only)
                continue;
            }
        }
    }
    return n;
}

fn searchPane(g: *vt.Grid, query: []const u8, start: Pos, forward: bool, case_sensitive: bool) ?Pos {
    var qbuf: [256]u21 = undefined;
    const qlen = decodeQuery(query, &qbuf, case_sensitive);
    if (qlen == 0) return null;
    return searchPaneQ(g, qbuf[0..qlen], start, forward, case_sensitive);
}
/// Same as searchPane, with the query already decoded (one decode per scan).
fn searchPaneQ(g: *vt.Grid, q: []const u21, start: Pos, forward: bool, case_sensitive: bool) ?Pos {
    const total = totalLines(g);
    if (total == 0 or g.cols < q.len) return null;

    // Scan a full cycle of match positions from just after `start`, wrapping
    // at both ends so n/N keep finding matches in a ring (the start position
    // itself is visited last). Line-major so each line's cells are fetched once.
    const width = g.cols - q.len + 1;
    var line = @min(start.line, total - 1);
    var remaining = total * width;
    if (forward) {
        var col = @min(start.col, width - 1) + 1;
        while (remaining > 0) {
            if (col >= width) {
                line = (line + 1) % total;
                col = 0;
            }
            const span = @min(width - col, remaining);
            const cells = absLine(g, line);
            var k: usize = 0;
            while (k < span) : (k += 1) {
                if (matchCells(cells, col + k, q, case_sensitive)) return .{ .line = line, .col = col + k };
            }
            remaining -= span;
            col += span;
        }
    } else {
        var end = @min(start.col, width - 1); // exclusive: positions below `start`
        while (remaining > 0) {
            if (end == 0) {
                line = if (line == 0) total - 1 else line - 1;
                end = width;
            }
            const span = @min(end, remaining);
            const cells = absLine(g, line);
            var k: usize = 0;
            while (k < span) : (k += 1) {
                const col = end - 1 - k;
                if (matchCells(cells, col, q, case_sensitive)) return .{ .line = line, .col = col };
            }
            remaining -= span;
            end -= span;
        }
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
    const total = hlen + g.rows;
    if (total == 0 or g.cols == 0) return .{ .line = 0, .col = 0 };
    return .{
        .line = @min(hlen + g.cy, total - 1),
        .col = @min(g.cx, g.cols - 1),
    };
}

/// Move the copy cursor one line; the viewport scrolls only when the cursor
/// leaves it, so the cursor moves visibly and the view follows at the edges.
fn moveCopyCursor(cp: *Copy, g: *vt.Grid, up: bool) void {
    const hlen: usize = if (g.history) |h| h.len else 0;
    const total = hlen + g.rows;
    if (total == 0 or g.cols == 0 or g.rows == 0) {
        cp.cursor = .{ .line = 0, .col = 0 };
        cp.want_col = 0;
        cp.offset = 0;
        return;
    }
    if (up) {
        if (cp.cursor.line > 0) cp.cursor.line -= 1;
    } else {
        if (cp.cursor.line < total - 1) cp.cursor.line += 1;
    }
    cp.cursor.col = @min(cp.want_col, g.cols - 1);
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
    if (g.rows == 0 or g.cols == 0) return .{ .x0 = 0, .x1 = 0, .y0 = 0, .y1 = 0 };
    const hlen: usize = if (g.history) |h| h.len else 0;
    const top_id: usize = hlen - @min(off, hlen);
    var al = anchor.line;
    if (cursor.line < al) al = cursor.line;
    var bl = anchor.line;
    if (cursor.line > bl) bl = cursor.line;
    if (bl < top_id or al > top_id + g.rows - 1) return .{ .x0 = 0, .x1 = 0, .y0 = 0, .y1 = 0 };
    var ac = anchor.col;
    if (cursor.col < ac) ac = cursor.col;
    var bc = anchor.col;
    if (cursor.col > bc) bc = cursor.col;
    var y0 = al -| top_id;
    if (y0 >= g.rows) y0 = g.rows - 1;
    var y1 = bl -| top_id;
    if (y1 >= g.rows) y1 = g.rows - 1;
    var x0 = ac;
    if (x0 >= g.cols) x0 = g.cols - 1;
    var x1 = bc;
    if (x1 >= g.cols) x1 = g.cols - 1;
    if (x1 < x0) x1 = x0;
    if (linewise) {
        x0 = 0;
        x1 = g.cols - 1;
    }
    return .{ .x0 = x0, .x1 = x1, .y0 = y0, .y1 = y1 };
}

/// Map an absolute position to copy-viewport coords.
fn viewportPos(g: *vt.Grid, pos: Pos, off: usize) VPos {
    if (g.rows == 0 or g.cols == 0) return .{ .row = 0, .col = 0 };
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
    if (g.rows == 0 or g.cols == 0) {
        const hlen: usize = if (g.history) |h| h.len else 0;
        return .{ .line = hlen - @min(off, hlen), .col = 0 };
    }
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

/// Session names: 1-64 bytes, no spaces or control bytes.
fn validSessionName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |b| if (b < 0x21 or b == 0x7f or b == ':') return false; // ':' breaks name:value listings
    return true;
}

/// Window/pane labels may contain spaces but no control bytes.
fn validLabelName(name: []const u8) bool {
    for (name) |b| if (b < 0x20 or b == 0x7f) return false;
    return true;
}

fn isBigWordCell(cell: vt.Cell) bool {
    return cell.cp != 0 and cell.cp != ' ' and cell.cp != '\t';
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
/// Matching bracket for `%`: from the bracket at (or after) the cursor,
/// scanning forward for openers and backward for closers.
fn bracketMatch(g: *vt.Grid, start: Pos) ?Pos {
    const total = totalLines(g);
    if (total == 0 or g.cols == 0) return null;
    var col: usize = 0;
    var ch: u21 = 0;
    while (col + start.col < g.cols) : (col += 1) {
        const cp = absCell(g, start.line, start.col + col).cp;
        if (cp != 0) { ch = cp; break; }
    }
    var open: u21 = undefined;
    var close: u21 = undefined;
    var forward = true;
    switch (ch) {
        '(', '[', '{' => {
            open = ch;
            close = switch (ch) { '(' => ')', '[' => ']', else => '}' };
        },
        ')', ']', '}' => {
            close = ch;
            open = switch (ch) { ')' => '(', ']' => '[', else => '{' };
            forward = false;
        },
        else => return null,
    }
    if (!forward) {
        const t = open;
        open = close;
        close = t;
    }
    var depth: i32 = 1;
    var line = start.line;
    var c2 = start.col + col;
    while (true) {
        if (forward) {
            c2 += 1;
            if (c2 >= g.cols) {
                c2 = 0;
                line += 1;
                if (line >= total) return null;
            }
        } else {
            if (c2 == 0) {
                if (line == 0) return null;
                line -= 1;
                c2 = g.cols;
            }
            c2 -= 1;
        }
        const cp = absCell(g, line, c2).cp;
        if (cp == open) depth += 1;
        if (cp == close) {
            depth -= 1;
            if (depth == 0) return .{ .line = line, .col = c2 };
        }
    }
}

fn wordBounds(g: *vt.Grid, off: usize, pos: Pos) struct { start: Pos, end: Pos } {
    const hlen: usize = if (g.history) |h| h.len else 0;
    const top_id: usize = hlen - @min(off, hlen);
    const y = pos.line -| top_id;
    var p = pos;
    if (g.viewCell(p.col, y, off).cp == 0 and p.col > 0 and vt.cpWidth(g.viewCell(p.col - 1, y, off).cp) == 2) p.col -= 1;
    if (!isWordCell(g.viewCell(p.col, y, off))) return .{ .start = p, .end = p };
    var x0 = p.col;
    while (x0 > 0 and isWordCell(g.viewCell(x0 - 1, y, off))) x0 -= 1;
    var x1 = p.col;
    while (x1 + 1 < g.cols and isWordCell(g.viewCell(x1 + 1, y, off))) x1 += 1;
    return .{ .start = .{ .line = p.line, .col = x0 }, .end = .{ .line = p.line, .col = x1 } };
}

/// Word under the cursor as UTF-8 (owned by `alloc`), for copy-mode `*`/`#`.
fn wordQueryAt(g: *vt.Grid, off: usize, pos: Pos, alloc: std.mem.Allocator) ?[]u8 {
    const hlen: usize = if (g.history) |h| h.len else 0;
    const top_id: usize = hlen - @min(off, hlen);
    const y = pos.line -| top_id;
    var p = pos;
    if (g.viewCell(p.col, y, off).cp == 0 and p.col > 0 and vt.cpWidth(g.viewCell(p.col - 1, y, off).cp) == 2) p.col -= 1;
    if (!isWordCell(g.viewCell(p.col, y, off))) return null;
    const wb = wordBounds(g, off, p);
    var q = std.ArrayList(u8).empty;
    errdefer q.deinit(alloc);
    var x = wb.start.col;
    while (x <= wb.end.col) : (x += 1) {
        const cell = absCell(g, wb.start.line, x);
        if (cell.cp != 0) appendUtf8(&q, alloc, cell.cp) catch {};
    }
    return q.toOwnedSlice(alloc) catch null;
}

fn appendUtf8(out: *std.ArrayList(u8), alloc: std.mem.Allocator, cp: u21) !void {
    var enc: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &enc) catch return;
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
        protocol.MouseKind.wheel_left => b = 66,
        protocol.MouseKind.wheel_right => b = 67,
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
    } else if (g.mouse_mode & vt.mouse_urxvt != 0) {
        var bb = b;
        if (release) bb = 3 | (b & (4 | 8 | 16));
        var tmp: [40]u8 = undefined;
        const str = std.fmt.bufPrint(&tmp, "\x1b[{d};{d};{d}M", .{ bb + 32, x, y }) catch return;
        try out.appendSlice(alloc, str);
    } else if (g.mouse_mode & vt.mouse_utf8 != 0) {
        if (release) b = 3 | (b & (4 | 8 | 16));
        try out.appendSlice(alloc, "\x1b[M");
        try out.append(alloc, @intCast(b + 32));
        try appendUtf8(out, alloc, @intCast(@min(x + 32, 2047)));
        try appendUtf8(out, alloc, @intCast(@min(y + 32, 2047)));
    } else {
        if (release) b = 3 | (b & (4 | 8 | 16));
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
    history_limit: usize = vt.history_cap,
    version: []const u8 = "dev", // build version, shown by `server info`
    base_index: u16 = 1,
    extra_env: []const pty.EnvEntry = &.{},
    exit: bool = false,
    view_scratch: std.ArrayList(vt.Cell) = .empty, // reuse per snapshot viewport
    resp_scratch: std.ArrayList(u8) = .empty, // reuse per PTY read response
    snap_scratch: std.ArrayList(u8) = .empty, // reuse per snapshot payload
    state_path: []const u8 = "", // empty = disabled (tests/default)
    state_warned: bool = false, // one warning when the state file cannot be saved
    state_interval_s: u16 = 60, // 0 disables periodic save
    last_state_save: i64 = 0,
    resize_policy: u8 = 0, // 0 smallest, 1 largest, 2 latest
    follow_focus: bool = true, // when false, clients keep independent window viewports
    hook_pane_exit: []const u8 = "",
    hook_bell: []const u8 = "",
    sock_path: []const u8 = "",
    channels: std.ArrayList(Channel) = .empty, // wait-for
    idle_waiters: std.ArrayList(IdleWaiter) = .empty, // wait-idle
    io: std.Io = undefined,

    /// Write to a client; on failure (e.g. the send timeout of a stalled peer)
    /// half-close it so the poll loop drops it instead of leaving a desynced stream.
    fn sendAll(fd: i32, data: []const u8) void {
        pty.writeAll(fd, data) catch {
            _ = std.c.shutdown(fd, std.posix.SHUT.RDWR);
        };
    }
    fn sendFrame(_: *Server, fd: i32, tag: Tag, payload: []const u8) void {
        if (payload.len + 1 > protocol.max_frame) return;
        var hdr: [5]u8 = undefined;
        std.mem.writeInt(u32, hdr[0..4], @intCast(payload.len + 1), .little);
        hdr[4] = @intFromEnum(tag);
        if (payload.len <= 512) {
            var buf: [517]u8 = undefined;
            @memcpy(buf[0..5], &hdr);
            if (payload.len > 0) @memcpy(buf[5..][0..payload.len], payload);
            sendAll(fd, buf[0 .. 5 + payload.len]);
        } else {
            sendAll(fd, &hdr);
            sendAll(fd, payload);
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
        if (spec.len > 1 and spec[0] == '%') {
            const pid = std.fmt.parseInt(u32, spec[1..], 10) catch return null;
            const pane = s.findPane(pid) orelse return null;
            return .{ .sess = pane.session, .win = pane.window, .pane = pane };
        }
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
        if (s.resize_policy == 2) {
            var i: usize = s.clients.items.len;
            while (i > 0) { i -= 1; const cl = s.clients.items[i]; if (attachedTo(cl, sess)) { cols = cl.cols; rows = cl.rows; any = true; break; } }
        } else {
            for (s.clients.items) |cl| {
                if (!attachedTo(cl, sess)) continue;
                if (!any) { cols = cl.cols; rows = cl.rows; any = true; }
                else if (s.resize_policy == 1) { cols = @max(cols, cl.cols); rows = @max(rows, cl.rows); }
                else { cols = @min(cols, cl.cols); rows = @min(rows, cl.rows); }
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

    fn setClientEnv(s: *Server, sess: *Session, block: []const u8) !void {
        var list = std.ArrayList(pty.EnvEntry).empty;
        errdefer {
            for (list.items) |e| if (e.value.len > 0) s.alloc.free(e.value);
            list.deinit(s.alloc);
        }
        var start: usize = 0;
        while (start < block.len) {
            const rel = std.mem.indexOfScalar(u8, block[start..], 0) orelse return error.BadHello;
            const entry = block[start .. start + rel];
            if (entry.len == 0) return error.BadHello;
            const eq = std.mem.indexOfScalar(u8, entry, '=') orelse return error.BadHello;
            const canonical = protocol.clientEnvName(entry[0..eq]) orelse return error.BadHello;
            for (list.items) |prev| {
                if (std.mem.eql(u8, prev.name, canonical)) return error.BadHello;
            }
            const value = try s.alloc.dupe(u8, entry[eq + 1 ..]);
            list.append(s.alloc, .{ .name = canonical, .value = value }) catch |err| {
                if (value.len > 0) s.alloc.free(value);
                return err;
            };
            start += rel + 1;
        }
        for (sess.client_env.items) |e| if (e.value.len > 0) s.alloc.free(e.value);
        sess.client_env.deinit(s.alloc);
        sess.client_env = list;
        sess.has_client_env = true;
    }

    fn freeClientEnv(s: *Server, sess: *Session) void {
        for (sess.client_env.items) |e| if (e.value.len > 0) s.alloc.free(e.value);
        sess.client_env.deinit(s.alloc);
        sess.client_env = .empty;
        sess.has_client_env = false;
    }

    fn appendSessionEnv(s: *Server, sess: *Session, env: *std.ArrayList(pty.EnvEntry)) !void {
        if (sess.has_client_env) {
            for (protocol.client_env_names) |name| {
                var found: ?[]const u8 = null;
                for (sess.client_env.items) |e| {
                    if (std.mem.eql(u8, e.name, name)) {
                        found = e.value;
                        break;
                    }
                }
                if (found) |value| {
                    try env.append(s.alloc, .{ .name = name, .value = value });
                } else {
                    try env.append(s.alloc, .{ .name = name, .value = "", .unset = true });
                }
            }
        }
        try env.appendSlice(s.alloc, s.extra_env);
    }

    fn newPaneWithCwd(s: *Server, sess: *Session, win: *Window, cols: u16, rows: u16, cwd: ?[]const u8) !*Pane {
        var env = std.ArrayList(pty.EnvEntry).empty;
        defer env.deinit(s.alloc);
        try s.appendSessionEnv(sess, &env);
        var idbuf: [16]u8 = undefined;
        const idstr = std.fmt.bufPrint(&idbuf, "{d}", .{s.next_pane}) catch "0";
        try env.append(s.alloc, .{ .name = "CLIMUX_PANE", .value = idstr });
        try env.append(s.alloc, .{ .name = "CLIMUX_SESSION", .value = sess.name });
        const sp = try pty.spawnPane(s.alloc, s.shell, @max(cols, 1), @max(rows, 1), cwd, env.items);
        errdefer { pty.closeFd(sp.fd); pty.killPid(sp.pid, 9); }
        const id = s.next_pane;
        s.next_pane += 1;
        const grid = try vt.Grid.init(s.alloc, @max(cols, 1), @max(rows, 1));
        errdefer grid.deinit();
        grid.history_limit = s.history_limit;
        try grid.enableHistory(); // scrollback lives only in server-side grids
        const p = try s.alloc.create(Pane);
        errdefer s.alloc.destroy(p);
        p.* = .{ .id = id, .pid = sp.pid, .fd = sp.fd, .grid = grid, .session = sess, .window = win, .last_output_ms = nowMs() };
        try s.panes.append(s.alloc, p);
        return p;
    }

    fn discardPane(s: *Server, pane: *Pane) void {
        for (s.panes.items, 0..) |p, i| {
            if (p == pane) { _ = s.panes.swapRemove(i); break; }
        }
        if (pane.fd >= 0) pty.closeFd(pane.fd);
        if (pane.pipe_fd >= 0) pty.closeFd(pane.pipe_fd);
        if (pane.pid > 0) {
            pty.killPid(pane.pid, 9);
            pty.waitPid(pane.pid);
            pane.pid = -1;
        }
        if (pane.cwd_cache.len > 0) s.alloc.free(pane.cwd_cache);
        if (pane.comm_cache.len > 0) s.alloc.free(pane.comm_cache);
        pane.grid.deinit();
        s.alloc.destroy(pane);
    }

    fn respawnPane(s: *Server, pane: *Pane) !void {
        pane.cwd_cache_ts = 0; // respawn needs a fresh cwd, not a 2s cache
        const cwd = if (!pane.dead and pane.pid > 0) s.paneCwd(pane) else "";
        var env = std.ArrayList(pty.EnvEntry).empty;
        defer env.deinit(s.alloc);
        try s.appendSessionEnv(pane.session, &env);
        var idbuf: [16]u8 = undefined;
        const idstr = std.fmt.bufPrint(&idbuf, "{d}", .{pane.id}) catch "0";
        try env.append(s.alloc, .{ .name = "CLIMUX_PANE", .value = idstr });
        try env.append(s.alloc, .{ .name = "CLIMUX_SESSION", .value = pane.session.name });
        const sp = try pty.spawnPane(s.alloc, s.shell, @max(pane.rect.w, 1), @max(pane.rect.h, 1), if (cwd.len > 0) cwd else null, env.items);
        errdefer { pty.closeFd(sp.fd); pty.killPid(sp.pid, 9); }
        const new_grid = try vt.Grid.init(s.alloc, @max(pane.rect.w, 1), @max(pane.rect.h, 1));
        errdefer new_grid.deinit();
        new_grid.history_limit = s.history_limit;
        try new_grid.enableHistory();
        if (pane.fd >= 0) pty.closeFd(pane.fd);
        if (pane.pipe_fd >= 0) { pty.closeFd(pane.pipe_fd); pane.pipe_fd = -1; }
        if (pane.pid > 0) {
            pty.killPid(pane.pid, 9);
            pty.waitPid(pane.pid);
        }
        pane.pid = sp.pid;
        pane.fd = sp.fd;
        pane.dead = false;
        pane.state = .alive;
        pane.window.last_output = time(null);
        if (pane.cwd_cache.len > 0) s.alloc.free(pane.cwd_cache);
        if (pane.comm_cache.len > 0) s.alloc.free(pane.comm_cache);
        pane.cwd_cache = &.{};
        pane.comm_cache = &.{};
        pane.cwd_cache_ts = 0;
        pane.comm_cache_ts = 0;
        pane.grid.deinit();
        pane.grid = new_grid;
        if (pane.session.copy) |cp| { if (cp.pane == pane.id) pane.session.copy = null; }
    }

    fn newWindow(s: *Server, sess: *Session, cols: u16, rows: u16, cwd: ?[]const u8) !*Window {
        const w = try s.alloc.create(Window);
        errdefer s.alloc.destroy(w);
        const p = try s.newPaneWithCwd(sess, w, cols, rows, cwd);
        errdefer s.discardPane(p);
        const tree = try layout.Node.leaf(s.alloc, p.id);
        errdefer layout.freeTree(s.alloc, tree);
        w.* = .{ .tree = tree, .active_pane = p.id, .last_output = time(null) };
        if (cwd) |d| {
            const bn = baseName(d);
            if (bn.len > 0) w.name = s.alloc.dupe(u8, bn) catch &.{};
        }
        p.window = w;
        try sess.windows.append(s.alloc, w);
        return w;
    }
    fn newSession(s: *Server, name: []const u8, cols: u16, rows: u16, cwd: ?[]const u8, client_env: ?[]const u8) !*Session {
        if (s.findSession(name) != null) {
            std.log.warn("server: refusing duplicate session name: {s}", .{name});
            return error.DuplicateSession;
        }
        const sess = try s.alloc.create(Session);
        errdefer s.alloc.destroy(sess);
        sess.* = .{ .name = try s.alloc.dupe(u8, name), .cols = cols, .rows = rows };
        errdefer s.alloc.free(sess.name);
        if (cwd) |d| sess.root = try s.alloc.dupe(u8, d);
        errdefer if (sess.root.len > 0) s.alloc.free(sess.root);
        errdefer s.freeClientEnv(sess);
        if (client_env) |block| try s.setClientEnv(sess, block);
        try s.sessions.append(s.alloc, sess);
        errdefer { for (s.sessions.items, 0..) |ss, i| { if (ss == sess) { _ = s.sessions.swapRemove(i); break; } } }
        const w = try s.alloc.create(Window);
        errdefer s.alloc.destroy(w);
        const p = try s.newPaneWithCwd(sess, w, cols, rows, cwd);
        errdefer s.discardPane(p);
        const tree = try layout.Node.leaf(s.alloc, p.id);
        errdefer layout.freeTree(s.alloc, tree);
        w.* = .{ .tree = tree, .active_pane = p.id, .last_output = time(null) };
        if (cwd) |d| {
            const bn = baseName(d);
            if (bn.len > 0) w.name = s.alloc.dupe(u8, bn) catch &.{};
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
            const oldw = pane.grid.cols;
            const oldh = pane.grid.rows;
            pane.grid.resize(pl.rect.w, pl.rect.h) catch {};
            if (oldw != pane.grid.cols or oldh != pane.grid.rows) {
                if (sess.copy) |*cp| {
                    if (cp.pane == pane.id) {
                        // Reflow changes line ids/count; reset to safe live cursor (no wrong selection).
                        const c0 = initialCopyCursor(pane.grid);
                        cp.* = .{ .pane = pane.id, .offset = 0, .cursor = c0, .want_col = c0.col, .anchor = null, .drop_seen = histDrops(pane.grid) };
                    }
                }
            }
            pane.grid.cx = @min(pane.grid.cx, @as(usize, pl.rect.w) - 1);
            pane.grid.cy = @min(pane.grid.cy, @as(usize, pl.rect.h) - 1);
            pty.setWinsize(pane.fd, pl.rect.w, pl.rect.h);
        }
        try s.sendSnapshot(sess);
    }

    fn viewWinFor(_: *Server, cl: *const Client, sess: *const Session) usize {
        if (cl.view_win) |vw| if (vw < sess.windows.items.len) return vw;
        return if (sess.windows.items.len == 0) 0 else @min(sess.active_win, sess.windows.items.len - 1);
    }

    fn sendSnapshot(s: *Server, sess: *Session) !void {
        if (!s.anyAttached(sess)) return;
        if (!s.follow_focus) {
            for (s.clients.items) |cl| {
                if (!attachedTo(cl, sess)) continue;
                try s.sendSnapshotView(sess, s.viewWinFor(cl, sess), cl.fd);
            }
            return;
        }
        const vw = if (sess.windows.items.len == 0) 0 else @min(sess.active_win, sess.windows.items.len - 1);
        try s.sendSnapshotView(sess, vw, null);
    }

    fn sendSnapshotView(s: *Server, sess: *Session, view_win: usize, only_fd: ?i32) !void {
        if (!s.anyAttached(sess)) return;
        var placed = try s.placedFor(sess);
        defer placed.deinit(s.alloc);
        var snaps = std.ArrayList(protocol.PaneSnap).empty;
        defer snaps.deinit(s.alloc);
        // Visible image placements, rebased to grid rows. Store offsets during the
        // build; resolve slices only after the loop so appends can't invalidate them.
        var img_store = std.ArrayList(vt.ImagePlacement).empty;
        defer img_store.deinit(s.alloc);
        var img_ranges = std.ArrayList(struct { start: usize, len: usize }).empty;
        defer img_ranges.deinit(s.alloc);
        if (sess.windows.items.len > 0) {
            const win = sess.windows.items[@min(view_win, sess.windows.items.len - 1)];
            for (placed.items) |pl| {
                const pane = s.findPane(pl.id) orelse continue;
                const g = pane.grid;
                const hlen: usize = if (g.history) |h| h.len else 0;
                const off: usize = if (sess.copy) |cp| if (cp.pane == pl.id) @min(cp.offset, hlen) else 0 else 0;
                const img_start = img_store.items.len;
                const top: usize = (if (g.history) |h| @as(usize, @intCast(h.total)) else 0) - @min(off, hlen);
                for (g.images.items) |im| {
                    var v = im;
                    v.hidden = 0;
                    if (im.line < top) {
                        const hid = top - im.line; // rows scrolled off above: crop
                        if (hid > std.math.maxInt(u16)) continue;
                        v.hidden = @intCast(hid);
                        v.line = 0;
                    } else {
                        v.line = im.line - top;
                        if (v.line >= g.rows) continue;
                    }
                    try img_store.append(s.alloc, v);
                }
                try img_ranges.append(s.alloc, .{ .start = img_start, .len = img_store.items.len - img_start });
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
                            const a = cp.anchor orelse cp.cursor;
                            const bpos = cp.cursor;
                            const a_first = (a.line < bpos.line) or (a.line == bpos.line and a.col <= bpos.col);
                            const s0 = if (a_first) a else bpos;
                            const s1 = if (a_first) bpos else a;
                            const linear = !cp.linewise and !cp.rect;
                            const rect = selectionRect(g, s0, s1, off, cp.linewise);
                            const top_id: usize = hlen - @min(off, hlen);
                            const start_col = if (linear) (if (s0.line < top_id) 0 else @min(s0.col, g.cols - 1)) else rect.x0;
                            const end_col = if (linear) (if (s1.line > top_id + g.rows - 1) (if (g.cols > 0) g.cols - 1 else 0) else @min(s1.col, g.cols - 1)) else rect.x1;
                            copy_view = .{
                                .cursor_row = @intCast(vp.row),
                                .cursor_col = @intCast(vp.col),
                                .sel_row_start = @intCast(rect.y0),
                                .sel_row_end = @intCast(rect.y1),
                                .sel_col_start = @intCast(start_col),
                                .sel_col_end = @intCast(end_col),
                                .linear = linear and rect.y0 != rect.y1,
                                .at_top = off >= hlen,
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
                    .bracketed_paste = g.bracketed_paste,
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
                    .border_style = if (pane.border_style != 0) pane.border_style else sess.border_style,
                    .reverse_video = g.reverse_video,
                    .cursor_style = g.cursor_style,
                    .cursor_blink = g.cursor_blink,
                    .palette = g.palette,
                    .kitty_flags = g.kitty_kbd_flags,
                    .images = &.{},
                    .image_data = g.image_data.items,
                    .dead = pane.dead,
                });
            }
        }
        for (snaps.items, 0..) |*sn, i| {
            const r = img_ranges.items[i];
            sn.images = img_store.items[r.start..][0..r.len];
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
            if (w.zoomed) f |= protocol.WindowFlags.zoomed;
            if (w.sync) f |= protocol.WindowFlags.sync;
            if (w.remain_on_exit != 0) f |= protocol.WindowFlags.remain;
            if (w.remain_on_exit == 2) f |= protocol.WindowFlags.remain_failed;
            try wflags.append(s.alloc, f);
        }
        var search_active = false;
        var search_matches: u16 = 0;
        if (sess.last_search) |q| {
            if (sess.copy) |cp| {
                if (s.findPane(cp.pane)) |p| {
                    search_active = true;
                    search_matches = countMatches(p.grid, q, sess.last_search_case);
                }
            }
        }
        var nclients: u16 = 0;
        for (s.clients.items) |cl| {
            if (attachedTo(cl, sess)) nclients += 1;
        }
        try protocol.snapshotPayloadInto(s.alloc, &s.snap_scratch, .{
            .cols = sess.cols, .rows = sess.rows,
            .active_win = @intCast(if (sess.windows.items.len == 0) 0 else @min(view_win, sess.windows.items.len - 1)), .win_count = @intCast(sess.windows.items.len),
            .name = sess.name, .panes = snaps.items, .cwd = active_cwd,
            .window_names = wnames.items,
            .window_flags = wflags.items,
            .search_active = search_active,
            .search_matches = search_matches,
            .clients = nclients,
        });
        if (only_fd) |fd| {
            s.sendFrame(fd, .snapshot, s.snap_scratch.items);
        } else {
            const h = std.hash.Wyhash.hash(0, s.snap_scratch.items);
            if (h != sess.last_snap_hash) { // identical snapshot: nothing to send
                sess.last_snap_hash = h;
                for (s.clients.items) |cl| {
                    if (attachedTo(cl, sess)) s.sendFrame(cl.fd, .snapshot, s.snap_scratch.items);
                }
            }
        }
        if (s.snap_scratch.capacity > 4 * 1024 * 1024) s.snap_scratch.clearAndFree(s.alloc);
        if (s.view_scratch.capacity > 4 * 1024 * 1024) s.view_scratch.clearAndFree(s.alloc);
        if (s.resp_scratch.capacity > 1024 * 1024) s.resp_scratch.clearAndFree(s.alloc);
    }

    /// Destroy a pane (optionally killing child), cascade window/session close.
    fn destroyPane(s: *Server, pane: *Pane, kill_child: bool) void {
        const sess = pane.session;
        const win = pane.window;
        if (win.active_pane == pane.id) s.sendFocus(pane, false);
        if (sess.copy) |cp| {
            if (cp.pane == pane.id) sess.copy = null;
        }
        if (pane.fd >= 0) pty.closeFd(pane.fd);
        if (pane.pipe_fd >= 0) { pty.closeFd(pane.pipe_fd); pane.pipe_fd = -1; }
        if (kill_child and pane.pid > 0) {
            pty.killPid(pane.pid, 9);
            pty.waitPid(pane.pid);
            pane.pid = -1;
        }
        if (pane.cwd_cache.len > 0) s.alloc.free(pane.cwd_cache);
        if (pane.comm_cache.len > 0) s.alloc.free(pane.comm_cache);
        pane.grid.deinit();
        for (s.panes.items, 0..) |p, i| {
            if (p == pane) { _ = s.panes.swapRemove(i); break; }
        }
        const dead_id = pane.id;
        s.alloc.destroy(pane);
        win.zoomed = false;
        if (win.last_pane == dead_id) win.last_pane = 0;
        if (win.tree.kind == .leaf and win.tree.kind.leaf == dead_id) {
            removeWindowWithPanesGone(s, sess, win);
            return;
        }
        if (layout.removeLeaf(s.alloc, win.tree, dead_id)) |repl| {
            if (repl != win.tree) win.tree = repl;
        }
        var ids = std.ArrayList(u32).empty;
        defer ids.deinit(s.alloc);
        layout.collectIds(win.tree, &ids, s.alloc) catch {
            s.relayout(sess) catch {};
            return;
        };
        if (ids.items.len == 0) {
            removeWindowWithPanesGone(s, sess, win);
            return;
        }
        var still = false;
        for (ids.items) |id| if (id == win.active_pane) { still = true; };
        if (!still) {
            var next_id = ids.items[0];
            for (ids.items) |id| { if (id == win.last_pane) { next_id = id; break; } }
            win.active_pane = next_id;
            if (win.last_pane == win.active_pane) win.last_pane = 0;
            if (s.findPane(win.active_pane)) |p| s.sendFocus(p, true);
        }
        s.relayout(sess) catch {};
    }

    fn freeWindowState(s: *Server, win: *Window) void {
        for (&win.layout_saved) |*sl| { if (sl.*) |b| { s.alloc.free(b); sl.* = null; } }
        if (win.name.len > 0) s.alloc.free(win.name);
    }

    fn discardWindowPanes(s: *Server, win: *Window) void {
        var i = s.panes.items.len;
        while (i > 0) {
            i -= 1;
            if (s.panes.items[i].window == win) {
                const p = s.panes.items[i];
                s.discardPane(p);
            }
        }
    }

    fn discardUnregisteredWindow(s: *Server, win: *Window) void {
        s.discardWindowPanes(win);
        s.freeWindowState(win);
        layout.freeTree(s.alloc, win.tree);
        s.alloc.destroy(win);
    }

    fn removeWindowWithPanesGone(s: *Server, sess: *Session, win: *Window) void {
        for (sess.windows.items, 0..) |w, i| {
            if (w == win) {
                const last = sess.windows.items.len - 1;
                // swapRemove moves the last window into slot i: remap pointers to it
                if (sess.active_win == last and i != last) sess.active_win = i;
                if (sess.last_win == last and i != last) sess.last_win = i;
                if (sess.last_win == i) sess.last_win = if (sess.active_win != i) sess.active_win else 0;
                _ = sess.windows.swapRemove(i);
                break;
            }
        }
        s.freeWindowState(win);
        layout.freeTree(s.alloc, win.tree);
        s.alloc.destroy(win);
        if (sess.copy) |cp| {
            if (s.findPane(cp.pane) == null) sess.copy = null;
        }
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
            if (cl.session_name) |sn| { s.alloc.free(sn); cl.session_name = null; }
            cl.close_after = true;
        }
        for (sess.windows.items) |w| {
            s.freeWindowState(w);
            layout.freeTree(s.alloc, w.tree);
            s.alloc.destroy(w);
        }
        freeBuffers(sess, s.alloc);
        s.freeClientEnv(sess);
        if (sess.last_search) |b| s.alloc.free(b);
        if (sess.group.len > 0) s.alloc.free(sess.group);
        if (sess.root.len > 0) s.alloc.free(sess.root);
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
            if (p.fd >= 0) { pty.closeFd(p.fd); p.fd = -1; }
            if (p.pipe_fd >= 0) { pty.closeFd(p.pipe_fd); p.pipe_fd = -1; }
            if (p.pid > 0) pty.killPid(p.pid, 9);
        }
        for (doomed.items) |p| {
            if (p.pid > 0) { pty.waitPid(p.pid); p.pid = -1; }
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
            s.freeWindowState(w);
            layout.freeTree(s.alloc, w.tree);
            s.alloc.destroy(w);
        }
        for (s.sessions.items, 0..) |ss, idx| {
            if (ss == sess) { _ = s.sessions.swapRemove(idx); break; }
        }
        freeBuffers(sess, s.alloc);
        s.freeClientEnv(sess);
        if (sess.last_search) |b| s.alloc.free(b);
        if (sess.group.len > 0) s.alloc.free(sess.group);
        if (sess.root.len > 0) s.alloc.free(sess.root);
        for (s.clients.items) |cl| {
            if (!attachedTo(cl, sess)) continue;
            s.sendText(cl.fd, .exit, "session killed");
            cl.attached = false;
            if (cl.session_name) |sn| { s.alloc.free(sn); cl.session_name = null; }
            cl.close_after = true;
        }
        s.alloc.free(sess.name);
        s.alloc.destroy(sess);
    }

    fn applySearch(s: *Server, sess: *Session, query: []const u8, forward: bool, case_sensitive: bool) bool {
        const pane = if (sess.copy) |cp| s.findPane(cp.pane) else s.activePane(sess);
        const p = pane orelse return false;
        const g = p.grid;
        var qbuf: [256]u21 = undefined;
        const qlen = decodeQuery(query, &qbuf, case_sensitive);
        if (qlen == 0) return false;
        const q = qbuf[0..qlen];
        const hlen: usize = if (g.history) |h| h.len else 0;
        if (sess.copy == null or sess.copy.?.pane != p.id) {
            const c0 = initialCopyCursor(g);
            sess.copy = .{ .pane = p.id, .offset = 0, .cursor = c0, .want_col = c0.col, .anchor = null, .drop_seen = histDrops(g) };
        }
        if (sess.copy) |*cp| {
            const start = if (forward) cp.cursor else (cp.anchor orelse cp.cursor);
            if (searchPaneQ(g, q, start, forward, case_sensitive)) |found| {
                var qwidth: usize = 0;
                for (q) |ucp| qwidth += @as(usize, g.charWidth(ucp));
                cp.anchor = found;
                cp.cursor = .{ .line = found.line, .col = @min(found.col + qwidth -| 1, if (g.cols > 0) g.cols - 1 else 0) };
                cp.want_col = cp.cursor.col;
                cp.linewise = false;
                cp.rect = false;
                cp.wordwise = false;
                cp.origin_a = found;
                cp.origin_b = cp.cursor;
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
        // Minimal key lookup for built-in info commands (no general format engine).
        const key = if (msg.len >= 3 and msg[0] == '#' and msg[1] == '{' and msg[msg.len - 1] == '}') msg[2 .. msg.len - 1] else msg;
        const win = activeWindow(sess);
        const pane = s.activePane(sess);
        var b: [32]u8 = undefined;
        if (std.mem.eql(u8, key, "pane_id")) {
            const v = if (pane) |p| std.fmt.bufPrint(&b, "{d}", .{p.id}) catch "0" else "0";
            try out.appendSlice(s.alloc, v);
        } else if (std.mem.eql(u8, key, "pane_title")) {
            if (pane) |p| {
                if (p.grid.title.len > 0) try out.appendSlice(s.alloc, p.grid.title)
                else try out.appendSlice(s.alloc, s.paneComm(p));
            }
        } else if (std.mem.eql(u8, key, "pane_current_path") or std.mem.eql(u8, key, "pane_path") or std.mem.eql(u8, key, "cwd")) {
            if (pane) |p| try out.appendSlice(s.alloc, s.paneCwd(p));
        } else if (std.mem.eql(u8, key, "pane_pid")) {
            const v = if (pane) |p| std.fmt.bufPrint(&b, "{d}", .{p.pid}) catch "0" else "0";
            try out.appendSlice(s.alloc, v);
        } else if (std.mem.eql(u8, key, "session_name") or std.mem.eql(u8, key, "client_session")) {
            try out.appendSlice(s.alloc, sess.name);
        } else if (std.mem.eql(u8, key, "window_index") or std.mem.eql(u8, key, "window_id")) {
            const idx: u64 = @as(u64, sess.active_win) + @as(u64, s.base_index);
            try out.appendSlice(s.alloc, std.fmt.bufPrint(&b, "{d}", .{idx}) catch "0");
        } else if (std.mem.eql(u8, key, "window_name")) {
            try out.appendSlice(s.alloc, if (win) |w| w.name else "");
        } else {
            try out.appendSlice(s.alloc, msg);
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
        // only if active pane has room (checked coarsely via current grid)
        const cur = s.activePane(sess) orelse return;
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
            const new_leaf = layout.Node.leaf(s.alloc, np.id) catch { s.discardPane(np); return; };
            const l = if (before) new_leaf else win.tree;
            const r = if (before) win.tree else new_leaf;
            const root = s.alloc.create(layout.Node) catch { layout.freeTree(s.alloc, new_leaf); s.discardPane(np); return; };
            root.* = .{ .kind = .{ .split = .{ .vertical = vertical, .ratio = ratio, .left = l, .right = r } } };
            win.tree = root;
        } else {
            const inserted = layout.splitLeafRatio(win.tree, cur.id, vertical, np.id, before, ratio, s.alloc) catch { s.discardPane(np); return; };
            if (!inserted) { s.discardPane(np); return; }
        }
        win.zoomed = false;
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
                    sess.copy = .{ .pane = p.id, .offset = 0, .cursor = c0, .want_col = c0.col, .anchor = null, .drop_seen = histDrops(p.grid) };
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
                const pane = s.findPane(cp.pane) orelse { sess.copy = null; return; };
                const g = pane.grid;
                if (g.cols == 0) return;
                if (act == .copy_left) {
                    if (cp.cursor.col > 0) cp.cursor.col -= 1;
                } else {
                    cp.cursor.col = @min(g.cols - 1, cp.cursor.col + 1);
                }
                const cell = absCell(g, cp.cursor.line, cp.cursor.col);
                if (cell.cp == 0 and cp.cursor.col > 0 and vt.cpWidth(absCell(g, cp.cursor.line, cp.cursor.col - 1).cp) == 2) {
                    if (act == .copy_left) cp.cursor.col -= 1 else cp.cursor.col = @min(g.cols - 1, cp.cursor.col + 1);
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
                cp.cursor.col = if (g.cols > 0) g.cols - 1 else 0;
                cp.linewise = false;
                cp.rect = false;
                cp.wordwise = false;
                s.yankCopy(sess);
            },
            .copy_search_word, .copy_search_word_back => {
                const cp = if (sess.copy) |*cp| cp else return;
                const pane = s.findPane(cp.pane) orelse { sess.copy = null; return; };
                const q = wordQueryAt(pane.grid, cp.offset, cp.cursor, s.alloc) orelse return;
                defer s.alloc.free(q);
                if (sess.last_search) |b| s.alloc.free(b);
                sess.last_search = s.alloc.dupe(u8, q) catch null;
                const back = act == .copy_search_word_back;
                sess.last_search_dir = if (back) 1 else 0;
                sess.last_search_case = true; // * / # are case-sensitive
                _ = s.applySearch(sess, q, !back, true);
            },
            .copy_search_case_toggle => {}, // client-local toggle; never sent
            .copy_match_bracket => {
                const cp = if (sess.copy) |*cp| cp else return;
                const pane = s.findPane(cp.pane) orelse { sess.copy = null; return; };
                if (bracketMatch(pane.grid, cp.cursor)) |p| {
                    cp.cursor = p;
                    cp.want_col = p.col;
                    s.sendSnapshot(sess) catch {};
                }
            },
            .copy_line_start, .copy_line_first_nonblank, .copy_line_end, .copy_word_next, .copy_word_prev, .copy_word_end, .copy_big_word_next, .copy_big_word_prev, .copy_big_word_end, .copy_top, .copy_middle, .copy_bottom, .copy_paragraph_prev, .copy_paragraph_next, .copy_word_end_prev, .copy_big_word_end_prev => {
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
                    .copy_word_next, .copy_word_prev, .copy_word_end, .copy_big_word_next, .copy_big_word_prev, .copy_big_word_end => {
                        const total = totalLines(g);
                        const big = act == .copy_big_word_next or act == .copy_big_word_prev or act == .copy_big_word_end;
                        const isW = if (big) &isBigWordCell else &isWordCell;
                        if (act == .copy_word_prev or act == .copy_big_word_prev) {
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
                                const prev_space = col == 0 or !isW(absCell(g, line, col - 1));
                                if (isW(cell) and prev_space) { cp.cursor.line = line; cp.cursor.col = col; break; }
                                if (line == 0 and col == 0) { cp.cursor.line = 0; cp.cursor.col = 0; break; }
                            }
                        } else {
                            // next/end: scan forward
                            var line = cp.cursor.line;
                            var col = cp.cursor.col;
                            const want_end = act == .copy_word_end or act == .copy_big_word_end;
                            var seen_space = false;
                            var steps: usize = 0;
                            while (steps < 100000) : (steps += 1) {
                                col += 1;
                                if (col >= g.cols) { col = 0; if (line + 1 < total) line += 1 else break; }
                                const cell = absCell(g, line, col);
                                const word = isW(cell);
                                if (!word) { seen_space = true; continue; }
                                if (want_end) {
                                    const next_is_word = (col + 1 < g.cols) and isW(absCell(g, line, col + 1));
                                    if (!next_is_word) { cp.cursor.line = line; cp.cursor.col = col; break; }
                                } else if (seen_space or !isW(absCell(g, cp.cursor.line, cp.cursor.col))) {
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
                    .copy_paragraph_prev, .copy_paragraph_next => {
                        const total = totalLines(g);
                        var line = cp.cursor.line;
                        if (act == .copy_paragraph_prev) {
                            if (line > 0) line -= 1;
                            while (line > 0) : (line -= 1) { if (lineIsBlank(g, line)) break; }
                        } else {
                            if (line + 1 < total) line += 1;
                            while (line + 1 < total) : (line += 1) { if (lineIsBlank(g, line)) break; }
                        }
                        cp.cursor.line = line;
                        cp.cursor.col = 0;
                        if (cp.cursor.line < top_id) cp.offset = @min(cp.offset + (top_id - cp.cursor.line), hlen)
                        else if (cp.cursor.line > top_id + g.rows - 1) cp.offset -|= cp.cursor.line - (top_id + g.rows - 1);
                    },
                    .copy_word_end_prev, .copy_big_word_end_prev => {
                        const big = act == .copy_big_word_end_prev;
                        const isW = if (big) &isBigWordCell else &isWordCell;
                        var line = cp.cursor.line;
                        var col = cp.cursor.col;
                        var steps: usize = 0;
                        var saw_word = false;
                        while (steps < 100000) : (steps += 1) {
                            if (col == 0) { if (line == 0) break; line -= 1; col = if (g.cols > 0) g.cols - 1 else 0; } else col -= 1;
                            const cell = absCell(g, line, col);
                            if (isW(cell)) { saw_word = true; cp.cursor.line = line; cp.cursor.col = col; }
                            else if (saw_word) break;
                            if (line == 0 and col == 0) break;
                        }
                        if (cp.cursor.line < top_id) cp.offset = @min(cp.offset + (top_id - cp.cursor.line), hlen)
                        else if (cp.cursor.line > top_id + g.rows - 1) cp.offset -|= cp.cursor.line - (top_id + g.rows - 1);
                    },
                    else => {},
                }
                if (act != .copy_top and act != .copy_middle and act != .copy_bottom) cp.want_col = cp.cursor.col;
                s.sendSnapshot(sess) catch {};
            },
            .jump_prev_prompt, .jump_next_prompt => {
                if (sess.copy == null) {
                    if (s.activePane(sess)) |p| {
                        const c0 = initialCopyCursor(p.grid);
                        sess.copy = .{ .pane = p.id, .offset = 0, .cursor = c0, .want_col = c0.col, .anchor = null, .drop_seen = histDrops(p.grid) };
                    }
                }
                const cp = if (sess.copy) |*cp| cp else return;
                const pane = s.findPane(cp.pane) orelse { sess.copy = null; return; };
                const g = pane.grid;
                const hlen: usize = if (g.history) |h| h.len else 0;
                const cur: u64 = @intCast(cp.cursor.line);
                var best: ?u64 = null;
                for (g.prompt_marks[0..g.prompt_mark_len]) |m| {
                    if (m.kind != 1 and m.kind != 2) continue;
                    if (act == .jump_prev_prompt) {
                        if (m.line < cur) { if (best == null or m.line > best.?) best = m.line; }
                    } else {
                        if (m.line > cur) { if (best == null or m.line < best.?) best = m.line; }
                    }
                }
                if (best) |line| {
                    cp.cursor.line = @intCast(@min(line, @as(u64, @intCast(totalLines(g) -| 1))));
                    cp.cursor.col = 0;
                    cp.want_col = 0;
                    cp.anchor = null;
                    const top_id = hlen - @min(cp.offset, hlen);
                    if (cp.cursor.line < top_id) cp.offset = @min(cp.offset + (top_id - cp.cursor.line), hlen)
                    else if (cp.cursor.line > top_id + g.rows - 1) cp.offset -|= cp.cursor.line - (top_id + g.rows - 1);
                    s.sendSnapshot(sess) catch {};
                }
            },
            .copy_last_output => {
                const pane = s.activePane(sess) orelse return;
                const g = pane.grid;
                var d_line: ?u64 = null;
                var c_line: ?u64 = null;
                var i: usize = g.prompt_mark_len;
                while (i > 0) { i -= 1; const m = g.prompt_marks[i]; if (d_line == null and m.kind == 4) { d_line = m.line; continue; } if (d_line != null and m.kind == 3) { c_line = m.line; break; } }
                if (d_line != null and c_line != null) {
                    const start: usize = @intCast(@min(c_line.? + 1, @as(u64, @intCast(totalLines(g)))));
                    const end: usize = @intCast(@min(d_line.?, @as(u64, @intCast(totalLines(g)))));
                    if (start < end) {
                        var out = std.ArrayList(u8).empty;
                        defer out.deinit(s.alloc);
                        var li: usize = start;
                        while (li < end) : (li += 1) {
                            var x: usize = 0;
                            while (x < g.cols) : (x += 1) {
                                const cell = absCell(g, li, x);
                                if (cell.cp == 0) { out.append(s.alloc, ' ') catch {}; } else appendUtf8(&out, s.alloc, cell.cp) catch {};
                            }
                            while (out.items.len > 0 and out.items[out.items.len - 1] == ' ') _ = out.pop();
                            out.append(s.alloc, '\n') catch {};
                        }
                        pushBuffer(sess, s.alloc, out.items);
                        for (s.clients.items) |cl| if (attachedTo(cl, sess)) s.sendFrame(cl.fd, .clipboard, out.items);
                    }
                }
            },
            .copy_search_next, .copy_search_prev => {
                const q = sess.last_search orelse return;
                const forward = (act == .copy_search_next) == (sess.last_search_dir == 0);
                _ = s.applySearch(sess, q, forward, sess.last_search_case);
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
                defer ids.deinit(s.alloc);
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
                        if (sess.copy) |cp| { if (cp.pane == p.id) sess.copy = null; }
                        s.discardPane(p);
                    }
                }
                s.freeWindowState(win);
                layout.freeTree(s.alloc, win.tree);
                s.alloc.destroy(win);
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
                    const aw = sess.windows.items[sess.active_win]; aw.activity = false; aw.bell = false;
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
                    const aw = sess.windows.items[sess.active_win]; aw.activity = false; aw.bell = false;
                    if (old_pane) |p| s.sendFocus(p, false);
                    if (s.activePane(sess)) |p| s.sendFocus(p, true);
                }
                s.relayout(sess) catch {};
            },
            .next_attention => {
                if (sess.windows.items.len > 0) {
                    var i: usize = 1;
                    while (i <= sess.windows.items.len) : (i += 1) {
                        const idx = (sess.active_win + i) % sess.windows.items.len;
                        const w = sess.windows.items[idx];
                        if (w.bell or w.activity) {
                            const old_pane = s.activePane(sess);
                            sess.last_win = sess.active_win;
                            sess.active_win = idx;
                            w.activity = false; w.bell = false;
                            if (old_pane) |p| s.sendFocus(p, false);
                            if (s.activePane(sess)) |p| s.sendFocus(p, true);
                            break;
                        }
                    }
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
            .respawn_pane => {
                if (s.activePane(sess)) |p| {
                    s.respawnPane(p) catch return;
                    if (win.remain_on_exit == 2) win.remain_on_exit = 1;
                    s.relayout(sess) catch {};
                }
            },
            .respawn_window => {
                var ids = std.ArrayList(u32).empty;
                defer ids.deinit(s.alloc);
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
                if (bufferAt(sess, 0)) |buf| pasteBuffer(s, sess, buf);
            },
            .paste_buffer_n => {}, // needs index payload; handled in handleFrame
            .join_pane => {}, // needs dest payload; handled in do_action/.action paths
            .pipe_pane => {}, // needs path payload
            .break_pane => {
                const active = s.activePane(sess) orelse return;
                var ids = std.ArrayList(u32).empty;
                defer ids.deinit(s.alloc);
                layout.collectIds(win.tree, &ids, s.alloc) catch return;
                if (ids.items.len <= 1) return;
                var remaining_first: u32 = 0;
                for (ids.items) |id| { if (id != active.id) { remaining_first = id; break; } }
                if (remaining_first == 0) return;
                const wt = layout.Node.leaf(s.alloc, active.id) catch return;
                const w = s.alloc.create(Window) catch { layout.freeTree(s.alloc, wt); return; };
                w.* = .{ .tree = wt, .active_pane = active.id, .last_output = time(null) };
                sess.windows.append(s.alloc, w) catch { s.alloc.destroy(w); layout.freeTree(s.alloc, wt); return; };
                const replacement = layout.removeLeaf(s.alloc, win.tree, active.id) orelse {
                    _ = sess.windows.pop();
                    s.alloc.destroy(w);
                    layout.freeTree(s.alloc, wt);
                    return;
                };
                win.tree = replacement;
                win.zoomed = false;
                if (win.active_pane == active.id) win.active_pane = remaining_first;
                if (win.last_pane == active.id) win.last_pane = 0;
                active.window = w;
                sess.last_win = sess.active_win;
                sess.active_win = sess.windows.items.len - 1;
                s.sendFocus(active, true);
                s.relayout(sess) catch {};
            },
            .layout_tiled => {
                var ids = std.ArrayList(u32).empty;
                defer ids.deinit(s.alloc);
                layout.collectIds(win.tree, &ids, s.alloc) catch return;
                if (ids.items.len <= 1) return;
                win.zoomed = false;
                const nt = layout.buildTiled(s.alloc, ids.items) catch return;
                layout.freeTree(s.alloc, win.tree);
                win.tree = nt;
                win.layout_preset = 0;
                s.relayout(sess) catch {};
            },
            .layout_even_h, .layout_even_v, .layout_main_h, .layout_main_v => {
                var ids = std.ArrayList(u32).empty;
                defer ids.deinit(s.alloc);
                layout.collectIds(win.tree, &ids, s.alloc) catch return;
                if (ids.items.len <= 1) return;
                const preset: layout.Preset = switch (act) {
                    .layout_even_h => .even_h,
                    .layout_even_v => .even_v,
                    .layout_main_h => .main_h,
                    else => .main_v,
                };
                win.zoomed = false;
                if (win.layout_preset < win.layout_saved.len) {
                    var buf = std.ArrayList(u8).empty;
                    defer buf.deinit(s.alloc);
                    layout.formatLayout(win.tree, &buf, s.alloc) catch {};
                    if (buf.items.len > 0) {
                        if (win.layout_saved[win.layout_preset]) |old| s.alloc.free(old);
                        win.layout_saved[win.layout_preset] = s.alloc.dupe(u8, buf.items) catch null;
                    }
                }
                const next_idx: usize = @intFromEnum(preset);
                var nt: ?*layout.Node = null;
                if (next_idx < win.layout_saved.len) {
                    if (win.layout_saved[next_idx]) |saved| {
                        if (layout.decode(saved, s.alloc)) |t| {
                            var ids2 = std.ArrayList(u32).empty;
                            defer ids2.deinit(s.alloc);
                            layout.collectIds(t, &ids2, s.alloc) catch {};
                            var same = ids2.items.len == ids.items.len;
                            if (same) for (ids.items) |id| { var found = false; for (ids2.items) |j| { if (id == j) { found = true; break; } } if (!found) { same = false; break; } };
                            if (same) nt = t else layout.freeTree(s.alloc, t);
                        } else |_| {}
                    }
                }
                if (nt == null) nt = layout.buildPreset(s.alloc, preset, ids.items) catch return;
                layout.freeTree(s.alloc, win.tree);
                win.tree = nt.?;
                win.layout_preset = @intFromEnum(preset);
                s.relayout(sess) catch {};
            },
            .mirror_h, .mirror_v => {
                win.zoomed = false;
                layout.mirror(win.tree, act == .mirror_h);
                s.relayout(sess) catch {};
            },
            .layout_prev, .layout_next => {
                var ids = std.ArrayList(u32).empty;
                defer ids.deinit(s.alloc);
                layout.collectIds(win.tree, &ids, s.alloc) catch return;
                if (ids.items.len <= 1) return;
                win.zoomed = false;
                const presets = [_]layout.Preset{ .tiled, .even_h, .even_v, .main_h, .main_v };
                if (win.layout_preset < win.layout_saved.len) {
                    var buf = std.ArrayList(u8).empty;
                    defer buf.deinit(s.alloc);
                    layout.formatLayout(win.tree, &buf, s.alloc) catch {};
                    if (buf.items.len > 0) {
                        if (win.layout_saved[win.layout_preset]) |old| s.alloc.free(old);
                        win.layout_saved[win.layout_preset] = s.alloc.dupe(u8, buf.items) catch null;
                    }
                }
                const cur = @as(usize, win.layout_preset);
                const next_idx = if (act == .layout_next) (cur + 1) % presets.len else (cur + presets.len - 1) % presets.len;
                var nt: ?*layout.Node = null;
                if (win.layout_saved[next_idx]) |saved| {
                    if (layout.decode(saved, s.alloc)) |t| {
                        var ids2 = std.ArrayList(u32).empty;
                        defer ids2.deinit(s.alloc);
                        layout.collectIds(t, &ids2, s.alloc) catch {};
                        var same = ids2.items.len == ids.items.len;
                        if (same) for (ids.items) |id| {
                            var found = false;
                            for (ids2.items) |j| { if (id == j) { found = true; break; } }
                            if (!found) { same = false; break; }
                        };
                        if (same) nt = t else layout.freeTree(s.alloc, t);
                    } else |_| {}
                }
                if (nt == null) nt = layout.buildPreset(s.alloc, presets[next_idx], ids.items) catch return;
                layout.freeTree(s.alloc, win.tree);
                win.tree = nt.?;
                win.layout_preset = @intCast(next_idx);
                s.relayout(sess) catch {};
            },
            .swap_pane_up, .swap_pane_down => {
                var ids = std.ArrayList(u32).empty;
                defer ids.deinit(s.alloc);
                layout.collectIds(win.tree, &ids, s.alloc) catch return;
                if (ids.items.len <= 1) return;
                win.zoomed = false;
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
                defer ids.deinit(s.alloc);
                layout.collectIds(win.tree, &ids, s.alloc) catch return;
                if (ids.items.len <= 1) return;
                win.zoomed = false;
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
                const aw = sess.windows.items[sess.active_win]; aw.activity = false; aw.bell = false;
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
            .select_layout => {}, // handled in handleFrame (payload)
            .resize_pane => {}, // handled in handleFrame (needs payload)
            .select_window => {}, // handled in handleFrame (needs payload)
            .rename_window => {}, // handled in handleFrame (needs payload)
            .rename_session => {}, // handled in handleFrame (needs payload)
            .move_window => {}, // handled in handleFrame (needs payload)
            .swap_window => {}, // handled in handleFrame (needs payload)
            .select_pane => {}, // handled in handleFrame (needs payload)
            .set_border_style => {}, // handled in handleFrame (payload)
        }
    }

    fn hitPane(s: *Server, sess: *Session, x: u16, y: u16) ?*Pane {
        const win = activeWindow(sess) orelse return null;
        if (win.zoomed) return s.findPane(win.active_pane); // hidden panes keep stale rects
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
        if (s1.line < top_id) { // selection entirely scrolled off the top
            cp.anchor = null;
            sess.copy = null;
            s.sendSnapshot(sess) catch {};
            return;
        }
        const y0 = s0.line -| top_id;
        var y1 = s1.line -| top_id;
        if (y1 >= g.rows) y1 = g.rows - 1;
        const x0 = @min(if (cp.linewise or s0.line < top_id) 0 else s0.col, if (g.cols > 0) g.cols - 1 else 0);
        const x1 = @min(if (cp.linewise) (if (g.cols > 0) g.cols - 1 else 0) else s1.col, if (g.cols > 0) g.cols - 1 else 0);
        const linear = !cp.linewise and !cp.rect;
        const text = vt.selectionText(g, x0, x1, y0, y1, off, linear) catch return;
        if (text.len == 0) {
            s.alloc.free(text);
            cp.anchor = null;
            sess.copy = null;
            s.sendSnapshot(sess) catch {};
            return;
        }
        defer s.alloc.free(text);
        pushBuffer(sess, s.alloc, text);
        for (s.clients.items) |cl| {
            if (!attachedTo(cl, sess)) continue;
            s.sendFrame(cl.fd, .clipboard, text);
        }
        cp.anchor = null;
        sess.copy = null;
        s.sendSnapshot(sess) catch {};
    }

    // Dragging a copy selection above or below its pane scrolls one line per
    // event and pins the selection cursor to the edge line under the pointer.
    // Returns true when the event was consumed (pointer vertically outside the
    // copy pane); false lets the normal in-pane drag path run.
    fn copyDragAutoscroll(s: *Server, sess: *Session, ev: protocol.MouseEvent) !bool {
        const cp = if (sess.copy) |*cp| cp else return false;
        const pane = s.findPane(cp.pane) orelse return false;
        const g = pane.grid;
        const rect = pane.rect;
        if (ev.y >= rect.y and ev.y < rect.y + rect.h) return false;
        const up = ev.y < rect.y;
        const hlen: usize = if (g.history) |h| h.len else 0;
        if (up) cp.offset = @min(cp.offset + 1, hlen) else cp.offset -|= 1;
        const top_id: usize = hlen - @min(cp.offset, hlen);
        const bot_id: usize = top_id + (if (g.rows > 0) g.rows - 1 else 0);
        const col: usize = if (ev.x >= rect.x) @min(ev.x - rect.x, if (g.cols > 0) g.cols - 1 else 0) else 0;
        cp.cursor = .{ .line = if (up) top_id else bot_id, .col = col };
        cp.want_col = col;
        try s.sendSnapshot(sess);
        return true;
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
        // A selection drag past the pane edge scrolls the viewport and extends
        // the selection to the edge line.
        if (ev.kind == protocol.MouseKind.drag and sess.copy != null) {
            if (try s.copyDragAutoscroll(sess, ev)) return;
        }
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
            // Releasing outside the pane still finishes the selection.
            if (ev.kind == protocol.MouseKind.release) {
                if (sess.copy) |cp| {
                    if (cp.anchor) |anch| {
                        if (copy_on_select and !posEq(anch, cp.cursor)) s.yankCopy(sess);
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
        if (!shift and g.mouse_mode != 0 and !pane.dead and pane.fd >= 0) {
            if (ev.kind == protocol.MouseKind.press and win.active_pane != pane.id) {
                const old = win.active_pane;
                win.last_pane = old;
                win.active_pane = pane.id;
                if (s.findPane(old)) |p| s.sendFocus(p, false);
                s.sendFocus(pane, true);
                s.sendSnapshot(sess) catch {};
            }
            var out = std.ArrayList(u8).empty;
            defer out.deinit(s.alloc);
            try encodeMouse(&out, s.alloc, g, .{ .kind = ev.kind, .button = ev.button, .mods = ev.mods, .x = @intCast(vp.col), .y = @intCast(vp.row) });
            if (out.items.len > 0) pty.writeAllRaw(pane.fd, out.items) catch {};
            return;
        }
        // Alternate scroll: the app asked for wheel-as-arrows on the alt screen.
        if (!shift and g.alt and g.alt_scroll and !pane.dead and pane.fd >= 0 and
            (ev.kind == protocol.MouseKind.wheel_up or ev.kind == protocol.MouseKind.wheel_down))
        {
            const seq: []const u8 = if (ev.kind == protocol.MouseKind.wheel_up) "\x1b[A" else "\x1b[B";
            pty.writeAllRaw(pane.fd, seq) catch {};
            return;
        }
        if (ev.kind == protocol.MouseKind.release) {
            if (sess.copy) |cp| {
                if (cp.pane == pane.id) {
                    if (cp.anchor) |anch| {
                        if (copy_on_select and !posEq(anch, cp.cursor)) {
                            s.yankCopy(sess);
                            return;
                        }
                        // plain click: don't leave transient copy state behind
                        if (cp.offset == 0 and posEq(anch, cp.cursor)) {
                            sess.copy = null;
                            try s.sendSnapshot(sess);
                            return;
                        }
                    }
                }
            }
        }

        if (win.active_pane != pane.id) {
            if (ev.kind != protocol.MouseKind.press) return; // focus only on click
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
                    sess.copy = .{ .pane = pane.id, .offset = 0, .cursor = pos, .want_col = pos.col, .anchor = pos, .drop_seen = histDrops(g) };
                } else if (sess.copy) |*cp| {
                    cp.cursor = pos;
                    cp.anchor = pos;
                    cp.linewise = false;
                    cp.rect = false;
                    cp.wordwise = false;
                    cp.want_col = pos.col;
                }
                if (dbl) {
                    if (sess.copy) |*cp| {
                        const wb = wordBounds(g, cp.offset, pos);
                        cp.anchor = wb.start;
                        cp.cursor = wb.end;
                        cp.want_col = wb.end.col;
                        cp.linewise = false;
                        cp.rect = false;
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
                        cp.rect = false;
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
                    sess.copy = .{ .pane = pane.id, .offset = 0, .cursor = p0, .want_col = p0.col, .drop_seen = histDrops(g) };
                }
                if (sess.copy) |*cp| {
                    const hlen: usize = if (g.history) |h| h.len else 0;
                    if (up) {
                        cp.offset = @min(cp.offset + 3, hlen);
                    } else {
                        if (cp.offset == 0) { sess.copy = null; try s.sendSnapshot(sess); return; }
                        cp.offset -|= 3;
                    }
                    const top_id: usize = hlen - @min(cp.offset, hlen);
                    const bot_id: usize = top_id + (if (g.rows > 0) g.rows - 1 else 0);
                    if (cp.cursor.line < top_id) cp.cursor.line = top_id;
                    if (cp.cursor.line > bot_id) cp.cursor.line = bot_id;
                    cp.cursor.col = @min(cp.want_col, if (g.cols > 0) g.cols - 1 else 0);
                }
                try s.sendSnapshot(sess);
            },
            else => {},
        }
    }

    fn handleHello(s: *Server, cl: *Client, payload: []const u8) !void {
        const h = protocol.parseHello(payload) catch {
            s.sendText(cl.fd, .err, "bad hello");
            cl.close_after = true;
            return;
        };
        if (cl.attached and h.mode == .attach) { // one-shot commands are still allowed
            s.sendText(cl.fd, .err, "already attached");
            cl.close_after = true;
            return;
        }
        cl.greeted = true;
        if (h.name.len > 64) { s.sendText(cl.fd, .err, "name too long"); cl.close_after = true; return; }
        if (h.mode == .attach and !validSessionName(h.name)) { s.sendText(cl.fd, .err, "bad name"); cl.close_after = true; return; }
        s.served = true; // only a hello that made it this far counts
        const cols = clampSize(h.cols, 80);
        const rows = clampSize(h.rows, 24);
        switch (h.mode) {
            .attach => {
                const existing = s.findSession(h.name);
                const sess = existing orelse try s.newSession(h.name, cols, rows, if (h.dir.len > 0) h.dir else null, h.env);
                if (existing != null) {
                    if (h.env) |block| try s.setClientEnv(sess, block);
                }
                if (h.detach_others) {
                    for (s.clients.items) |c2| {
                        if (c2 == cl or !c2.attached) continue;
                        if (c2.session_name) |sn| {
                            if (std.mem.eql(u8, sn, sess.name)) {
                                s.sendText(c2.fd, .exit, "detached");
                                c2.close_after = true; // dropClient handles detach cleanup
                            }
                        }
                    }
                }
                if (cl.session_name) |old| s.alloc.free(old);
                cl.session_name = try s.alloc.dupe(u8, sess.name);
                cl.attached = true;
                cl.readonly = h.readonly;
                cl.copy_on_select = h.copy_on_select;
                cl.view_win = sess.active_win;
                cl.cols = cols;
                cl.rows = rows;
                if (h.border_style <= 4) sess.border_style = h.border_style; // same range as set_border_style
                sess.copy = null; // a new attachment always starts live
                sess.last_snap_hash = 0; // a new client needs the snapshot even if unchanged
                s.recomputeSize(sess);
                try s.relayout(sess);
                if (s.activePane(sess)) |p| s.sendFocus(p, true);
            },
            .command => {
                switch (h.cmd) {
                    .list_sessions => {
                        const meta = std.mem.eql(u8, h.name, "meta");
                        var out = std.ArrayList(u8).empty;
                        defer out.deinit(s.alloc);
                        for (s.sessions.items) |sess| {
                            var attached: usize = 0;
                            for (s.clients.items) |ccl| { if (attachedTo(ccl, sess)) attached += 1; }
                            const is_current = if (cl.session_name) |sn| std.mem.eql(u8, sn, sess.name) else false;
                            if (meta) {
                                var tmp: [96]u8 = undefined;
                                const line = std.fmt.bufPrint(&tmp, "{d}\t{d}\t{d}\t", .{ sess.windows.items.len, attached, @as(u8, if (is_current) 1 else 0) }) catch continue;
                                try out.appendSlice(s.alloc, sess.name);
                                try out.appendSlice(s.alloc, "\t");
                                try out.appendSlice(s.alloc, line);
                                try out.appendSlice(s.alloc, sess.root);
                                try out.appendSlice(s.alloc, "\n");
                                continue;
                            }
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
                            if (sess.group.len > 0 and out.items.len > 0) { // keep the "name:" prefix intact for the picker
                                _ = out.pop();
                                try out.appendSlice(s.alloc, " (group: ");
                                try out.appendSlice(s.alloc, sess.group);
                                try out.appendSlice(s.alloc, ")\n");
                            }
                        }
                        if (out.items.len == 0 and !meta) try out.appendSlice(s.alloc, "no sessions\n");
                        s.sendText(cl.fd, .result, out.items);
                        cl.close_after = true;
                    },
                    .list_json => {
                        var out = std.ArrayList(u8).empty;
                        defer out.deinit(s.alloc);
                        const J = struct {
                            fn esc(o: *std.ArrayList(u8), a: std.mem.Allocator, str: []const u8) void {
                                for (str) |ch| {
                                    if (ch == '"' or ch == '\\') { o.append(a, '\\') catch {}; o.append(a, ch) catch {}; }
                                    else if (ch == '\n') { o.appendSlice(a, "\\n") catch {}; }
                                    else if (ch == '\r') { o.appendSlice(a, "\\r") catch {}; }
                                    else if (ch == '\t') { o.appendSlice(a, "\\t") catch {}; }
                                    else if (ch >= 0x20) { o.append(a, ch) catch {}; }
                                }
                            }
                        };
                        try out.appendSlice(s.alloc, "{\"sessions\":[");
                        for (s.sessions.items, 0..) |sess, si| {
                            if (si > 0) try out.append(s.alloc, ',');
                            try out.appendSlice(s.alloc, "{\"name\":\""); J.esc(&out, s.alloc, sess.name); try out.appendSlice(s.alloc, "\",");
                            var tmp: [256]u8 = undefined;
                            var attached: usize = 0;
                            for (s.clients.items) |ccl| { if (attachedTo(ccl, sess)) attached += 1; }
                            const head = std.fmt.bufPrint(&tmp, "\"cols\":{d},\"rows\":{d},\"attached\":{d},\"windows\":[", .{ sess.cols, sess.rows, attached }) catch "";
                            try out.appendSlice(s.alloc, head);
                            for (sess.windows.items, 0..) |win, wi| {
                                if (wi > 0) try out.append(s.alloc, ',');
                                const wname = if (win.name.len > 0) win.name else "";
                                const wh = std.fmt.bufPrint(&tmp, "{{\"index\":{d},\"name\":\"", .{wi}) catch "{";
                                try out.appendSlice(s.alloc, wh); J.esc(&out, s.alloc, wname); try out.appendSlice(s.alloc, "\",");
                                const wf = std.fmt.bufPrint(&tmp, "\"active\":{s},\"zoomed\":{s},\"panes\":[", .{ if (sess.active_win == wi) "true" else "false", if (win.zoomed) "true" else "false" }) catch "";
                                try out.appendSlice(s.alloc, wf);
                                var ids = std.ArrayList(u32).empty;
                                defer ids.deinit(s.alloc);
                                layout.collectIds(win.tree, &ids, s.alloc) catch {};
                                var emitted: usize = 0;
                                for (ids.items) |pid| {
                                    const pane = s.findPane(pid) orelse continue;
                                    if (emitted > 0) try out.append(s.alloc, ',');
                                    emitted += 1;
                                    const cwd = s.paneCwd(pane);
                                    const cmd = s.paneComm(pane);
                                    const active = win.active_pane == pid;
                                    try out.appendSlice(s.alloc, "{\"id\":");
                                    const idb = std.fmt.bufPrint(&tmp, "{d}", .{pid}) catch "0";
                                    try out.appendSlice(s.alloc, idb);
                                    try out.appendSlice(s.alloc, ",\"pid\":");
                                    const pidb = std.fmt.bufPrint(&tmp, "{d}", .{pane.pid}) catch "0";
                                    try out.appendSlice(s.alloc, pidb);
                                    try out.appendSlice(s.alloc, ",\"cols\":");
                                    const cb = std.fmt.bufPrint(&tmp, "{d}", .{pane.grid.cols}) catch "0";
                                    try out.appendSlice(s.alloc, cb);
                                    try out.appendSlice(s.alloc, ",\"rows\":");
                                    const rb = std.fmt.bufPrint(&tmp, "{d}", .{pane.grid.rows}) catch "0";
                                    try out.appendSlice(s.alloc, rb);
                                    try out.appendSlice(s.alloc, ",\"active\":");
                                    try out.appendSlice(s.alloc, if (active) "true" else "false");
                                    try out.appendSlice(s.alloc, ",\"dead\":");
                                    try out.appendSlice(s.alloc, if (pane.dead) "true" else "false");
                                    try out.appendSlice(s.alloc, ",\"cwd\":\""); J.esc(&out, s.alloc, cwd); try out.appendSlice(s.alloc, "\",");
                                    try out.appendSlice(s.alloc, "\"command\":\""); J.esc(&out, s.alloc, cmd); try out.appendSlice(s.alloc, "\"}");
                                }
                                try out.appendSlice(s.alloc, "]}");
                            }
                            try out.appendSlice(s.alloc, "]}");
                        }
                        try out.appendSlice(s.alloc, "]}");
                        s.sendText(cl.fd, .result, out.items);
                        cl.close_after = true;
                    },
                    .list_clients => {
                        var out = std.ArrayList(u8).empty;
                        defer out.deinit(s.alloc);
                        for (s.clients.items) |ccl| {
                            if (!ccl.attached) continue;
                            const sname = ccl.session_name orelse "(none)";
                            var tmp: [128]u8 = undefined;
                            const line = std.fmt.bufPrint(&tmp, "{s}: {d}x{d}{s}{s}\n", .{ sname, ccl.cols, ccl.rows, if (ccl.readonly) " readonly" else "", if (cl == ccl) " (current)" else "" }) catch continue;
                            try out.appendSlice(s.alloc, line);
                        }
                        if (out.items.len == 0) try out.appendSlice(s.alloc, "no clients\n");
                        s.sendText(cl.fd, .result, out.items);
                        cl.close_after = true;
                    },
                    .list_buffers => {
                        const t = s.resolveTarget(if (h.name.len > 0) h.name else "default") orelse { s.sendText(cl.fd, .err, "no such session"); cl.close_after = true; return; };
                        const sess = t.sess;
                        var out = std.ArrayList(u8).empty;
                        defer out.deinit(s.alloc);
                        if (sess.buffers.items.len == 0) try out.appendSlice(s.alloc, "no buffers\n");
                        for (0..sess.buffers.items.len) |bi| {
                            const b = bufferAt(sess, bi) orelse continue;
                            var tmp: [64]u8 = undefined;
                            const line = std.fmt.bufPrint(&tmp, "{d}: {d} bytes\n", .{ bi, b.len }) catch continue;
                            try out.appendSlice(s.alloc, line);
                        }
                        s.sendText(cl.fd, .result, out.items);
                        cl.close_after = true;
                    },
                    .show_buffer => {
                        const t = s.resolveTarget(if (h.name.len > 0) h.name else "default") orelse { s.sendText(cl.fd, .err, "no such session"); cl.close_after = true; return; };
                        const sess = t.sess;
                        if (bufferAt(sess, 0)) |b| s.sendText(cl.fd, .result, b) else s.sendText(cl.fd, .err, "no buffer");
                        cl.close_after = true;
                    },
                    .detach_session => {
                        const t = s.resolveTarget(if (h.name.len > 0) h.name else "default") orelse { s.sendText(cl.fd, .err, "no such session"); cl.close_after = true; return; };
                        const sess = t.sess;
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
                            if (cwd) |d| {
                                std.Io.Dir.cwd().access(s.io, d, .{}) catch {
                                    s.sendText(cl.fd, .err, "bad cwd");
                                    cl.close_after = true;
                                    return;
                                };
                            }
                            _ = try s.newSession(h.name, cols, rows, cwd, null);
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
                        if (cwd) |d| {
                            std.Io.Dir.cwd().access(s.io, d, .{}) catch {
                                s.sendText(cl.fd, .err, "bad cwd");
                                cl.close_after = true;
                                return;
                            };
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
                            defer ids.deinit(s.alloc);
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
                                    if (t.sess.copy) |cp| { if (cp.pane == p.id) t.sess.copy = null; }
                                    s.discardPane(p);
                                }
                            }
                            s.freeWindowState(win);
                            layout.freeTree(s.alloc, win.tree);
                            s.alloc.destroy(win);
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
                        var target_idx: ?usize = null;
                        for (t.sess.windows.items, 0..) |w, i| if (w == win) { target_idx = i; break; };
                        if (target_idx) |i| {
                            if (!s.follow_focus) {
                                cl.view_win = i;
                            } else {
                                const old_pane = s.activePane(t.sess);
                                if (i != t.sess.active_win) t.sess.last_win = t.sess.active_win;
                                t.sess.active_win = i;
                                win.activity = false; win.bell = false;
                                if (old_pane) |p| s.sendFocus(p, false);
                                if (s.activePane(t.sess)) |p| s.sendFocus(p, true);
                                s.relayout(t.sess) catch {};
                            }
                        }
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
                            aw.activity = false; aw.bell = false;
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
                        if (!win.manual_name) {
                            if (s.findPane(win.active_pane)) |p| {
                                const cwd = s.paneCwd(p);
                                const bn = baseName(cwd);
                                if (bn.len > 0) {
                                    if (s.alloc.dupe(u8, bn)) |auto| {
                                        s.alloc.free(win.name);
                                        win.name = auto;
                                    } else |_| {}
                                }
                            }
                        }
                        s.sendSnapshot(t.sess) catch {};
                        s.sendText(cl.fd, .result, "ok");
                        cl.close_after = true;
                    },
                    .rename_pane => {
                        const t = s.resolveTarget(h.name) orelse { s.sendText(cl.fd, .err, "no such target"); cl.close_after = true; return; };
                        const p = t.pane orelse { s.sendText(cl.fd, .err, "no such pane"); cl.close_after = true; return; };
                        if (h.dir.len > 64 or !validLabelName(h.dir)) { s.sendText(cl.fd, .err, "bad name"); cl.close_after = true; return; }
                        const nn = s.alloc.dupe(u8, h.dir) catch { s.sendText(cl.fd, .err, "oom"); cl.close_after = true; return; };
                        if (p.grid.title.len > 0) p.grid.alloc.free(p.grid.title);
                        p.grid.title = nn;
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
                            var has_copy = false;
                            for (s.panes.items) |p| {
                                if (p.session == t.sess and p.window == w) {
                                    if (p.dead) dead_count += 1 else pane_count += 1;
                                    if (t.sess.copy) |cp| { if (cp.pane == p.id) has_copy = true; }
                                }
                            }
                            const is_last = i == t.sess.last_win and t.sess.windows.items.len > 1 and i != t.sess.active_win;
                            var tmp: [384]u8 = undefined;
                            const ps: []const u8 = if (pane_count == 1) "pane" else "panes";
                            const line = if (dead_count > 0)
                                (std.fmt.bufPrint(&tmp, "{d}: {s}{s}{s}{s}{s}{s}{s}{s}{s}{s} ({d} {s}, {d} dead) [{d}x{d}]\n", .{ i, if (w.name.len > 0) w.name else "(unnamed)", if (i == t.sess.active_win) " (active)" else "", if (is_last) " (last)" else "", if (w.zoomed) " (zoomed)" else "", if (w.sync) " (sync)" else "", if (w.activity) " (activity)" else "", if (w.bell) " (bell)" else "", if (has_copy) " (copy)" else "", if (w.manual_name) " (named)" else "", if (w.remain_on_exit != 0) " (remain)" else "", pane_count, ps, dead_count, t.sess.cols, t.sess.rows }) catch "")
                            else
                                (std.fmt.bufPrint(&tmp, "{d}: {s}{s}{s}{s}{s}{s}{s}{s}{s}{s} ({d} {s}) [{d}x{d}]\n", .{ i, if (w.name.len > 0) w.name else "(unnamed)", if (i == t.sess.active_win) " (active)" else "", if (is_last) " (last)" else "", if (w.zoomed) " (zoomed)" else "", if (w.sync) " (sync)" else "", if (w.activity) " (activity)" else "", if (w.bell) " (bell)" else "", if (has_copy) " (copy)" else "", if (w.manual_name) " (named)" else "", if (w.remain_on_exit != 0) " (remain)" else "", pane_count, ps, t.sess.cols, t.sess.rows }) catch "");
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
                            const zoomed = win.zoomed and p.id == win.active_pane;
                            const in_copy = if (t.sess.copy) |cp| cp.pane == p.id else false;
                            const is_last = win.last_pane != 0 and p.id == win.last_pane and p.id != win.active_pane;
                            const dead_s: []const u8 = if (p.dead and p.grid.title.len > 0) p.grid.title else "dead";
                            const show_title = title.len > 0 and !(p.dead and p.grid.title.len > 0);
                            const line = std.fmt.bufPrint(&tmp, "{d}.{d}: pid={d} id={d} [{d}x{d}]{s}{s}{s}{s}{s}{s}{s}{s}{s}{s}{s}{s}{s}\n", .{ win_idx, idx, p.pid, p.id, p.grid.cols, p.grid.rows, if (p.id == win.active_pane) " (active)" else "", if (is_last) " (last)" else "", if (p.dead) " (" else "", if (p.dead) dead_s else "", if (p.dead) ")" else "", if (zoomed) " (zoomed)" else "", if (in_copy) " (copy)" else "", if (win.sync) " (sync)" else "", if (p.pipe_fd >= 0) " (piped)" else "", if (show_title) " " else "", if (show_title) title else "", if (cwd.len > 0) " " else "", if (cwd.len > 0) cwd else "" }) catch
                                (std.fmt.bufPrint(&tmp, "{d}.{d}: pid={d} id={d} [{d}x{d}]{s}{s}{s}{s}{s}{s}{s}{s}{s}\n", .{ win_idx, idx, p.pid, p.id, p.grid.cols, p.grid.rows, if (p.id == win.active_pane) " (active)" else "", if (is_last) " (last)" else "", if (p.dead) " (" else "", if (p.dead) dead_s else "", if (p.dead) ")" else "", if (zoomed) " (zoomed)" else "", if (in_copy) " (copy)" else "", if (win.sync) " (sync)" else "", if (p.pipe_fd >= 0) " (piped)" else "" }) catch "");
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
                        if (!p.dead and h.dir.len > 0) { _ = pty.writeAllWait(p.fd, h.dir, 100); p.last_output_ms = nowMs(); }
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
                        const total: isize = @intCast(@min(hlen + g.rows, @as(usize, std.math.maxInt(i32))));
                        var start: isize = 0;
                        var end: isize = total - 1;
                        var save_path: []const u8 = "";
                        var esc = false;
                        if (h.dir.len >= 9) {
                            esc = (h.dir[0] & 1) != 0;
                            start = std.mem.readInt(i32, h.dir[1..5], .little);
                            end = std.mem.readInt(i32, h.dir[5..9], .little);
                            if (h.dir.len > 9) save_path = h.dir[9..];
                        }
                        if (start < 0) start = @max(0, total + start);
                        if (end < 0) end = @max(0, total + end);
                        if (start >= total) start = total - 1;
                        if (end >= total) end = total - 1;
                        if (start < 0) start = 0;
                        if (end < start) end = start;
                        var li: usize = @intCast(start);
                        const end_u: usize = @intCast(end);
                        while (li <= end_u and li < hlen + g.rows) : (li += 1) {
                            var line_end: usize = g.cols;
                            if (esc) {
                                while (line_end > 0) {
                                    const cc = absCell(g, li, line_end - 1);
                                    const blank = (cc.cp == ' ' or cc.cp == 0);
                                    const styled = cc.fg != vt.default_color or cc.bg != vt.default_color or cc.ul != vt.default_color or cc.attrs != 0 or cc.ul_style != 0 or cc.link != 0;
                                    if (blank and !styled) line_end -= 1 else break;
                                }
                            }
                            var last_sgr: ?vt.Cell = null;
                            var x: usize = 0;
                            while (x < line_end) : (x += 1) {
                                const cell = absCell(g, li, x);
                                if (esc) try vt.sgrFor(&out, s.alloc, cell, &last_sgr);
                                var ub: [4]u8 = undefined;
                                const cp: u21 = if (cell.cp == 0) ' ' else @intCast(cell.cp);
                                const n = std.unicode.utf8Encode(cp, &ub) catch 0;
                                if (n > 0) try out.appendSlice(s.alloc, ub[0..n]);
                            }
                            if (esc) {
                                if (last_sgr != null) try out.appendSlice(s.alloc, "\x1b[0m");
                            } else {
                                while (out.items.len > 0 and out.items[out.items.len - 1] == ' ') _ = out.pop();
                            }
                            try out.append(s.alloc, '\n');
                        }
                        while (out.items.len > 0 and out.items[out.items.len - 1] == '\n') _ = out.pop();
                        if (out.items.len > 0) try out.append(s.alloc, '\n');
                        if (save_path.len > 0) {
                            const cpath = s.alloc.dupeZ(u8, save_path) catch { s.sendText(cl.fd, .err, "capture: bad path"); cl.close_after = true; return; };
                            defer s.alloc.free(cpath);
                            const fd2 = std.c.open(cpath.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o644));
                            if (fd2 < 0) { s.sendText(cl.fd, .err, "capture: open failed"); cl.close_after = true; return; }
                            var off: usize = 0;
                            var ok_write = true;
                            while (off < out.items.len) {
                                const n = std.c.write(fd2, out.items.ptr + off, out.items.len - off);
                                if (n <= 0) { ok_write = false; break; }
                                off += @intCast(n);
                            }
                            _ = std.c.close(fd2);
                            if (!ok_write) { s.sendText(cl.fd, .err, "capture: write failed"); cl.close_after = true; return; }
                            s.sendText(cl.fd, .result, "ok");
                        } else {
                            s.sendText(cl.fd, .result, out.items);
                        }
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
                        const act: protocol.Action = std.enums.fromInt(protocol.Action, h.dir[0]) orelse { s.sendText(cl.fd, .err, "unknown action"); cl.close_after = true; return; };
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
                        } else if (act == .paste_buffer_n) {
                            if (adir.len >= 2) if (bufferAt(t.sess, adir[1])) |buf| pasteBuffer(s, t.sess, buf);
                        } else if (act == .select_layout) {
                            const layout_name = adir[1..];
                            const win2 = activeWindow(t.sess) orelse { s.sendText(cl.fd, .err, "no window"); cl.close_after = true; return; };
                            var ids = std.ArrayList(u32).empty;
                            defer ids.deinit(s.alloc);
                            layout.collectIds(win2.tree, &ids, s.alloc) catch {};
                            if (ids.items.len > 0) {
                                if (layout.presetFromName(layout_name)) |preset| {
                                    win2.zoomed = false;
                                    const nt = layout.buildPreset(s.alloc, preset, ids.items) catch { s.sendText(cl.fd, .err, "layout failed"); cl.close_after = true; return; };
                                    layout.freeTree(s.alloc, win2.tree);
                                    win2.tree = nt;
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
                                        layout.freeTree(s.alloc, win2.tree);
                                        win2.tree = tree;
                                        s.relayout(t.sess) catch {};
                                    } else { layout.freeTree(s.alloc, tree); s.sendText(cl.fd, .err, "bad layout"); cl.close_after = true; return; }
                                } else |_| { s.sendText(cl.fd, .err, "bad layout"); cl.close_after = true; return; }
                            }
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
                                        const old = win2.active_pane;
                                        if (old != pane_id) win2.last_pane = old;
                                        win2.active_pane = pane_id;
                                        if (old != pane_id) { if (s.findPane(old)) |op| s.sendFocus(op, false); s.sendFocus(p, true); }
                                        win2.zoomed = false;
                                        s.relayout(t.sess) catch {};
                                    };
                                }
                            }
                        } else if (act == .move_window) {
                            const target_name = adir[1..];
                            if (target_name.len == 0 or target_name.len > 64) { s.sendText(cl.fd, .err, "bad session name"); cl.close_after = true; return; }
                            {
                                const win2 = activeWindow(t.sess) orelse { s.sendText(cl.fd, .err, "no window"); cl.close_after = true; return; };
                                const target = s.findSession(target_name) orelse { s.sendText(cl.fd, .err, "no such session"); cl.close_after = true; return; };
                                if (target != t.sess) {
                                    var src_idx: ?usize = null;
                                    for (t.sess.windows.items, 0..) |w, i| { if (w == win2) { src_idx = i; break; } }
                                    const i = src_idx orelse { s.sendText(cl.fd, .err, "no window"); cl.close_after = true; return; };
                                    target.windows.append(s.alloc, win2) catch { s.sendText(cl.fd, .err, "failed"); cl.close_after = true; return; };
                                    target.active_win = target.windows.items.len - 1;
                                    _ = t.sess.windows.orderedRemove(i);
                                    if (t.sess.active_win > i) { t.sess.active_win -= 1; } else if (t.sess.active_win == i and t.sess.active_win >= t.sess.windows.items.len and t.sess.windows.items.len > 0) { t.sess.active_win = t.sess.windows.items.len - 1; }
                                    if (t.sess.last_win == i) t.sess.last_win = t.sess.active_win else if (t.sess.last_win > i) t.sess.last_win -= 1;
                                    for (s.panes.items) |pp| if (pp.window == win2) { pp.session = target; };
                                    if (t.sess.copy) |cp| { for (s.panes.items) |pp| { if (pp.id == cp.pane and pp.window == win2) { t.sess.copy = null; break; } } }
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
                        } else if (act == .pipe_pane) {
                            const path = adir[1..];
                            const p = if (t.pane) |pp| pp else s.activePane(t.sess) orelse { s.sendText(cl.fd, .err, "no pane"); cl.close_after = true; return; };
                            if (p.pipe_fd >= 0) { pty.closeFd(p.pipe_fd); p.pipe_fd = -1; }
                            if (path.len > 0) {
                                const cpath = s.alloc.dupeZ(u8, path) catch { s.sendText(cl.fd, .err, "pipe failed"); cl.close_after = true; return; };
                                defer s.alloc.free(cpath);
                                const fd2 = std.c.open(cpath.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true }, @as(std.c.mode_t, 0o644));
                                if (fd2 < 0) { s.sendText(cl.fd, .err, "pipe: open failed"); cl.close_after = true; return; }
                                p.pipe_fd = fd2;
                            }
                        } else if (act == .join_pane) {
                            const dst_spec = adir[1..];
                            if (dst_spec.len == 0) { s.sendText(cl.fd, .err, "usage: pane join -t DST [SRC]"); cl.close_after = true; return; }
                            const dst = s.resolveTarget(dst_spec) orelse { s.sendText(cl.fd, .err, "no such target"); cl.close_after = true; return; };
                            const src_pane = if (t.pane) |p| p else s.activePane(t.sess) orelse { s.sendText(cl.fd, .err, "no pane"); cl.close_after = true; return; };
                            const src_win = src_pane.window;
                            const dst_win = dst.win orelse activeWindow(dst.sess) orelse { s.sendText(cl.fd, .err, "no target window"); cl.close_after = true; return; };
                            if (src_win == dst_win) { s.sendText(cl.fd, .err, "pane already in window"); cl.close_after = true; return; }
                            var ids = std.ArrayList(u32).empty;
                            defer ids.deinit(s.alloc);
                            layout.collectIds(src_win.tree, &ids, s.alloc) catch { s.sendText(cl.fd, .err, "join failed"); cl.close_after = true; return; };
                            if (ids.items.len <= 1) { s.sendText(cl.fd, .err, "can't join only pane; use window move"); cl.close_after = true; return; }
                            var remaining_first: u32 = 0;
                            for (ids.items) |id| { if (id != src_pane.id) { remaining_first = id; break; } }
                            if (remaining_first == 0) { s.sendText(cl.fd, .err, "join failed"); cl.close_after = true; return; }
                            const dst_active = dst_win.active_pane;
                            var built_new: ?*layout.Node = null;
                            const inserted = layout.splitLeaf(dst_win.tree, dst_active, true, src_pane.id, false, s.alloc) catch {
                                s.sendText(cl.fd, .err, "join failed"); cl.close_after = true; return;
                            };
                            if (!inserted) {
                                var dids = std.ArrayList(u32).empty;
                                defer dids.deinit(s.alloc);
                                layout.collectIds(dst_win.tree, &dids, s.alloc) catch { s.sendText(cl.fd, .err, "join failed"); cl.close_after = true; return; };
                                dids.append(s.alloc, src_pane.id) catch { s.sendText(cl.fd, .err, "join failed"); cl.close_after = true; return; };
                                built_new = layout.buildEvenH(s.alloc, dids.items) catch { s.sendText(cl.fd, .err, "join failed"); cl.close_after = true; return; };
                            }
                            const replacement = layout.removeLeaf(s.alloc, src_win.tree, src_pane.id) orelse {
                                if (built_new) |nt| layout.freeTree(s.alloc, nt) else { if (layout.removeLeaf(s.alloc, dst_win.tree, src_pane.id)) |rt| { dst_win.tree = rt; } }
                                s.sendText(cl.fd, .err, "join failed"); cl.close_after = true; return;
                            };
                            if (built_new) |nt| {
                                layout.freeTree(s.alloc, dst_win.tree);
                                dst_win.tree = nt;
                            }
                            src_win.tree = replacement;
                            src_win.zoomed = false;
                            if (src_win.active_pane == src_pane.id) src_win.active_pane = remaining_first;
                            if (src_win.last_pane == src_pane.id) src_win.last_pane = 0;
                            dst_win.zoomed = false;
                            src_pane.window = dst_win;
                            src_pane.session = dst.sess;
                            dst_win.active_pane = src_pane.id;
                            dst_win.last_output = time(null);
                            s.sendFocus(src_pane, true);
                            s.relayout(t.sess) catch {};
                            if (dst.sess != t.sess) s.relayout(dst.sess) catch {};
                            s.sendSnapshot(t.sess) catch {};
                            if (dst.sess != t.sess) s.sendSnapshot(dst.sess) catch {};
                            s.saveState();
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
                                    // the active window moved to slot b; follow it so active/last stay distinct
                                    if (t.sess.active_win == a) t.sess.active_win = b else if (t.sess.active_win == b) t.sess.active_win = a;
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
                            if (cwd) |d| {
                                std.Io.Dir.cwd().access(s.io, d, .{}) catch {
                                    s.sendText(cl.fd, .err, "bad cwd");
                                    cl.close_after = true;
                                    return;
                                };
                            }
                            s.doSplit(t.sess, act == .split_vertical, before, full, pct, cwd);
                        } else {
                            s.doAction(t.sess, act);
                        }
                        s.sendText(cl.fd, .result, "ok");
                        cl.close_after = true;
                    },
                    .wait_idle => {
                        const t = s.resolveTarget(if (h.name.len > 0) h.name else "default") orelse { s.sendText(cl.fd, .err, "no such target"); cl.close_after = true; return; };
                        const p = t.pane orelse { s.sendText(cl.fd, .err, "no such pane"); cl.close_after = true; return; };
                        const timeout_ms = std.fmt.parseInt(i64, h.dir, 10) catch 5000;
                        if (p.dead or nowMs() - p.last_output_ms >= 120) {
                            s.sendText(cl.fd, .result, "idle");
                            cl.close_after = true;
                            return;
                        }
                        s.idle_waiters.append(s.alloc, .{ .fd = cl.fd, .pane_id = p.id, .deadline_ms = nowMs() + @max(@min(timeout_ms, 600000), 0) }) catch {
                            s.sendText(cl.fd, .err, "out of memory");
                            cl.close_after = true;
                            return;
                        };
                    },
                    .signal_pane => {
                        const t = s.resolveTarget(if (h.name.len > 0) h.name else "default") orelse { s.sendText(cl.fd, .err, "no such target"); cl.close_after = true; return; };
                        const p = t.pane orelse { s.sendText(cl.fd, .err, "no such pane"); cl.close_after = true; return; };
                        if (p.dead or p.pid <= 0) { s.sendText(cl.fd, .err, "pane not running"); cl.close_after = true; return; }
                        const sig: i32 = if (std.mem.eql(u8, h.dir, "sigterm")) @intCast(@intFromEnum(std.posix.SIG.TERM))
                            else if (std.mem.eql(u8, h.dir, "sigint")) @intCast(@intFromEnum(std.posix.SIG.INT))
                            else if (std.mem.eql(u8, h.dir, "sighup")) @intCast(@intFromEnum(std.posix.SIG.HUP))
                            else if (std.mem.eql(u8, h.dir, "sigkill")) @intCast(@intFromEnum(std.posix.SIG.KILL))
                            else { s.sendText(cl.fd, .err, "bad signal"); cl.close_after = true; return; };
                        pty.killPid(p.pid, sig);
                        s.sendText(cl.fd, .result, "ok");
                        cl.close_after = true;
                    },
                    .events => {
                        cl.events = true;
                        cl.close_after = false;
                    },
                    .server_info => {
                        var wins: usize = 0;
                        for (s.sessions.items) |sess| wins += sess.windows.items.len;
                        var tmp: [256]u8 = undefined;
                        const msg = std.fmt.bufPrint(&tmp, "climux {s}\npid: {d}\nsocket: {s}\nsessions: {d}\nwindows: {d}\npanes: {d}\n", .{ s.version, pty.myPid(), s.sock_path, s.sessions.items.len, wins, s.panes.items.len }) catch "";
                        s.sendText(cl.fd, .result, msg);
                        cl.close_after = true;
                    },
                    .group_session => {
                        const t = s.resolveTarget(if (h.name.len > 0) h.name else "default") orelse { s.sendText(cl.fd, .err, "no such session"); cl.close_after = true; return; };
                        if (h.dir.len > 0 and (!validSessionName(h.dir) or h.dir.len > 64)) { s.sendText(cl.fd, .err, "bad group name"); cl.close_after = true; return; }
                        const grp = s.alloc.dupe(u8, h.dir) catch { s.sendText(cl.fd, .err, "out of memory"); cl.close_after = true; return; };
                        if (t.sess.group.len > 0) s.alloc.free(t.sess.group);
                        t.sess.group = grp;
                        s.sendSnapshot(t.sess) catch {};
                        s.sendText(cl.fd, .result, "ok");
                        cl.close_after = true;
                    },
                    .restore_state => {
                        s.restoreState(); // skips names that already exist
                        s.sendText(cl.fd, .result, "ok");
                        cl.close_after = true;
                    },
                    .reload_config => {
                        for (s.clients.items) |c2| s.sendFrame(c2.fd, .reload_config, "");
                        s.sendText(cl.fd, .result, "ok");
                        cl.close_after = true;
                    },
                    .wait_for => {
                        var name = h.dir;
                        var op: enum { wait, lock, unlock } = .wait;
                        if (std.mem.indexOfScalar(u8, h.dir, ';')) |ix| {
                            name = h.dir[0..ix];
                            const rest = h.dir[ix + 1 ..];
                            if (std.mem.eql(u8, rest, "lock")) op = .lock else if (std.mem.eql(u8, rest, "unlock")) op = .unlock;
                        }
                        if (name.len == 0) { s.sendText(cl.fd, .err, "wait-for needs NAME"); cl.close_after = true; return; }
                        const ch = channelGet(s, name) catch { s.sendText(cl.fd, .err, "out of memory"); cl.close_after = true; return; };
                        switch (op) {
                            .lock => {
                                ch.locked = true;
                                s.sendText(cl.fd, .result, "ok");
                                cl.close_after = true;
                            },
                            .unlock => {
                                ch.locked = false;
                                wakeWaiters(s, ch);
                                s.sendText(cl.fd, .result, "ok");
                                cl.close_after = true;
                            },
                            .wait => {
                                if (!ch.locked) {
                                    s.sendText(cl.fd, .result, "ok");
                                    cl.close_after = true;
                                } else ch.waiters.append(s.alloc, cl.fd) catch {};
                            },
                        }
                    },
                    .save_buffer, .load_buffer => {
                        const t = s.resolveTarget(if (h.name.len > 0) h.name else "default") orelse { s.sendText(cl.fd, .err, "no such session"); cl.close_after = true; return; };
                        if (h.dir.len == 0) { s.sendText(cl.fd, .err, "need a path"); cl.close_after = true; return; }
                        const cpath = s.alloc.dupeZ(u8, h.dir) catch { s.sendText(cl.fd, .err, "out of memory"); cl.close_after = true; return; };
                        defer s.alloc.free(cpath);
                        const sess = t.sess;
                        if (h.cmd == .save_buffer) {
                            const buf = bufferAt(sess, 0) orelse { s.sendText(cl.fd, .err, "no buffer"); cl.close_after = true; return; };
                            const fd2 = std.c.open(cpath.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o600));
                            if (fd2 < 0) { s.sendText(cl.fd, .err, "open failed"); cl.close_after = true; return; }
                            var off: usize = 0;
                            var ok_write = true;
                            while (off < buf.len) {
                                const n = std.c.write(fd2, buf.ptr + off, buf.len - off);
                                if (n <= 0) { ok_write = false; break; }
                                off += @intCast(n);
                            }
                            _ = std.c.close(fd2);
                            if (!ok_write) {
                                s.sendText(cl.fd, .err, "write failed");
                                cl.close_after = true;
                                return;
                            }
                        } else {
                            const fd2 = std.c.open(cpath.ptr, .{ .ACCMODE = .RDONLY }, @as(std.c.mode_t, 0));
                            if (fd2 < 0) { s.sendText(cl.fd, .err, "open failed"); cl.close_after = true; return; }
                            defer _ = std.c.close(fd2);
                            var list = std.ArrayList(u8).empty;
                            defer list.deinit(s.alloc);
                            var rbuf: [8192]u8 = undefined;
                            var too_big = false;
                            while (list.items.len < protocol.max_frame) {
                                const got = pty.readFd(fd2, &rbuf) catch break;
                                if (got == 0) break;
                                const room = protocol.max_frame - list.items.len;
                                if (got > room) {
                                    list.appendSlice(s.alloc, rbuf[0..room]) catch {};
                                    too_big = true;
                                    break;
                                }
                                list.appendSlice(s.alloc, rbuf[0..got]) catch break;
                            }
                            if (!too_big and list.items.len >= protocol.max_frame) {
                                const extra = pty.readFd(fd2, &rbuf) catch 0;
                                if (extra > 0) too_big = true;
                            }
                            if (too_big) {
                                s.sendText(cl.fd, .err, "file too large");
                                cl.close_after = true;
                                return;
                            }
                            pushBuffer(sess, s.alloc, list.items);
                        }
                        s.sendText(cl.fd, .result, "ok");
                        cl.close_after = true;
                    },
                    .clear_buffer => {
                        const t = s.resolveTarget(if (h.name.len > 0) h.name else "default") orelse { s.sendText(cl.fd, .err, "no such session"); cl.close_after = true; return; };
                        for (t.sess.buffers.items) |b| s.alloc.free(b);
                        t.sess.buffers.clearRetainingCapacity();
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
            .action => { s.sendText(cl.fd, .err, "read-only"); return; },
            .input, .mouse, .search => return,
            else => {},
        };
        switch (tag) {
            .ping => {
                s.sendFrame(cl.fd, .pong, payload);
            },
            .input => {
                if (cl.session_name) |name| {
                    if (s.findSession(name)) |sess| {
                        if (activeWindow(sess)) |win| {
                            if (win.sync) {
                                for (s.panes.items) |p| {
                                    if (p.session == sess and p.window == win and !p.dead and p.fd >= 0) _ = pty.writeAllWait(p.fd, payload, 100);
                                }
                            } else if (s.activePane(sess)) |p| {
                                if (!p.dead and p.fd >= 0) _ = pty.writeAllWait(p.fd, payload, 100);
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
                                if (idx < sess.windows.items.len) {
                                    if (!s.follow_focus) {
                                        cl.view_win = idx;
                                    } else if (idx != sess.active_win) {
                                        const old_pane = s.activePane(sess);
                                        sess.last_win = sess.active_win;
                                        sess.active_win = idx;
                                        const aw = sess.windows.items[sess.active_win];
                                        aw.activity = false; aw.bell = false;
                                        if (old_pane) |p| s.sendFocus(p, false);
                                        if (s.activePane(sess)) |p| s.sendFocus(p, true);
                                        s.relayout(sess) catch {};
                                    }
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
                        } else if (act == .join_pane) {
                            const dst_spec = payload[1..];
                            if (dst_spec.len == 0) return;
                            const dst = s.resolveTarget(dst_spec) orelse return;
                            const src_win = activeWindow(sess) orelse return;
                            const src_pane = s.activePane(sess) orelse return;
                            const dst_win = dst.win orelse activeWindow(dst.sess) orelse return;
                            if (src_win == dst_win) return;
                            var ids = std.ArrayList(u32).empty;
                            defer ids.deinit(s.alloc);
                            layout.collectIds(src_win.tree, &ids, s.alloc) catch return;
                            if (ids.items.len <= 1) return;
                            var remaining_first: u32 = 0;
                            for (ids.items) |id| { if (id != src_pane.id) { remaining_first = id; break; } }
                            if (remaining_first == 0) return;
                            var built_new: ?*layout.Node = null;
                            const inserted = layout.splitLeaf(dst_win.tree, dst_win.active_pane, true, src_pane.id, false, s.alloc) catch return;
                            if (!inserted) {
                                var dids = std.ArrayList(u32).empty;
                                defer dids.deinit(s.alloc);
                                layout.collectIds(dst_win.tree, &dids, s.alloc) catch return;
                                dids.append(s.alloc, src_pane.id) catch return;
                                built_new = layout.buildEvenH(s.alloc, dids.items) catch return;
                            }
                            const replacement = layout.removeLeaf(s.alloc, src_win.tree, src_pane.id) orelse {
                                if (built_new) |nt| layout.freeTree(s.alloc, nt) else { if (layout.removeLeaf(s.alloc, dst_win.tree, src_pane.id)) |rt| { dst_win.tree = rt; } }
                                return;
                            };
                            if (built_new) |nt| {
                                layout.freeTree(s.alloc, dst_win.tree);
                                dst_win.tree = nt;
                            }
                            src_win.tree = replacement;
                            src_win.zoomed = false;
                            if (src_win.active_pane == src_pane.id) src_win.active_pane = remaining_first;
                            if (src_win.last_pane == src_pane.id) src_win.last_pane = 0;
                            dst_win.zoomed = false;
                            src_pane.window = dst_win;
                            src_pane.session = dst.sess;
                            dst_win.active_pane = src_pane.id;
                            dst_win.last_output = time(null);
                            s.sendFocus(src_pane, true);
                            s.relayout(sess) catch {};
                            if (dst.sess != sess) s.relayout(dst.sess) catch {};
                            s.sendSnapshot(sess) catch {};
                            if (dst.sess != sess) s.sendSnapshot(dst.sess) catch {};
                            s.saveState();
                        } else if (act == .rename_window) {
                            if (payload.len >= 3) {
                                const idx = std.mem.readInt(u16, payload[1..3], .little);
                                if (idx < sess.windows.items.len) {
                                    const new_name = payload[3..];
                                    if (new_name.len <= 64 and validLabelName(new_name)) {
                                        const copy = s.alloc.dupe(u8, new_name) catch return;
                                        const win = sess.windows.items[idx];
                                        if (win.name.len > 0) s.alloc.free(win.name);
                                        win.name = copy;
                                        win.manual_name = new_name.len > 0;
                                        if (!win.manual_name) {
                                            if (s.findPane(win.active_pane)) |p| {
                                                const cwd = s.paneCwd(p);
                                                const bn = baseName(cwd);
                                                if (bn.len > 0) {
                                                    if (s.alloc.dupe(u8, bn)) |auto| {
                                                        s.alloc.free(win.name);
                                                        win.name = auto;
                                                    } else |_| {}
                                                }
                                            }
                                        }
                                        s.sendSnapshot(sess) catch {};
                                    }
                                }
                            }
                        } else if (act == .rename_session) {
                            const new_name = payload[1..];
                            if (new_name.len > 0 and new_name.len <= 64) {
                                var ok = true;
                                for (new_name) |ch| {
                                    if (ch < 0x21 or ch == 0x7f or ch == ':') {
                                        ok = false;
                                        break;
                                    }
                                }
                                if (ok and s.findSession(new_name) == null) {
                                    const copy = s.alloc.dupe(u8, new_name) catch return;
                                    for (s.clients.items) |cc| {
                                        if (cc.session_name) |sn| {
                                            if (std.mem.eql(u8, sn, sess.name)) {
                                                const cn = s.alloc.dupe(u8, new_name) catch continue;
                                                s.alloc.free(sn);
                                                cc.session_name = cn;
                                            }
                                        }
                                    }
                                    s.alloc.free(sess.name);
                                    sess.name = copy;
                                    s.sendSnapshot(sess) catch {};
                                    s.saveState();
                                }
                            }
                        } else if (act == .move_window) {
                            const target_name = payload[1..];
                            if (target_name.len > 0 and target_name.len <= 64) {
                                const win2 = activeWindow(sess) orelse return;
                                const target = s.findSession(target_name) orelse return; // must exist
                                if (target != sess) {
                                    var src_idx: ?usize = null;
                                    for (sess.windows.items, 0..) |w, i| { if (w == win2) { src_idx = i; break; } }
                                    const i = src_idx orelse return;
                                    target.windows.append(s.alloc, win2) catch return;
                                    target.active_win = target.windows.items.len - 1;
                                    _ = sess.windows.orderedRemove(i);
                                    if (sess.active_win > i) { sess.active_win -= 1; } else if (sess.active_win == i and sess.active_win >= sess.windows.items.len and sess.windows.items.len > 0) { sess.active_win = sess.windows.items.len - 1; }
                                    if (sess.last_win == i) sess.last_win = sess.active_win else if (sess.last_win > i) sess.last_win -= 1;
                                    for (s.panes.items) |pp| if (pp.window == win2) { pp.session = target; };
                                    if (sess.copy) |cp| { for (s.panes.items) |pp| { if (pp.id == cp.pane and pp.window == win2) { sess.copy = null; break; } } }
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
                                    // the active window moved to slot b; follow it so active/last stay distinct
                                    if (sess.active_win == a) sess.active_win = b else if (sess.active_win == b) sess.active_win = a;
                                    if (sess.last_win == a) sess.last_win = b else if (sess.last_win == b) sess.last_win = a;
                                    s.relayout(sess) catch {};
                                    s.sendSnapshot(sess) catch {};
                                    s.saveState();
                                }
                            }
                        } else if (act == .paste_buffer_n) {
                            if (payload.len >= 2) if (bufferAt(sess, payload[1])) |buf| pasteBuffer(s, sess, buf);
                        } else if (act == .select_layout) {
                            const layout_name = payload[1..];
                            const win2 = activeWindow(sess) orelse return;
                            var ids = std.ArrayList(u32).empty;
                            defer ids.deinit(s.alloc);
                            layout.collectIds(win2.tree, &ids, s.alloc) catch return;
                            if (ids.items.len > 0) {
                                if (layout.presetFromName(layout_name)) |preset| {
                                    win2.zoomed = false;
                                    const nt = layout.buildPreset(s.alloc, preset, ids.items) catch return;
                                    layout.freeTree(s.alloc, win2.tree);
                                    win2.tree = nt;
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
                                        layout.freeTree(s.alloc, win2.tree);
                                        win2.tree = tree;
                                        s.relayout(sess) catch {};
                                    } else layout.freeTree(s.alloc, tree);
                                } else |_| {}
                            }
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
                            if (cwd) |d| {
                                std.Io.Dir.cwd().access(s.io, d, .{}) catch {
                                    s.sendText(cl.fd, .err, "bad cwd");
                                    return;
                                };
                            }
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
                        sess.last_search_case = dir & 2 != 0;
                        _ = s.applySearch(sess, query, forward, sess.last_search_case);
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
                    sess.copy = null;
                    s.recomputeSize(sess);
                    s.relayout(sess) catch {};
                    if (!s.anyAttached(sess)) {
                        if (s.activePane(sess)) |p| s.sendFocus(p, false);
                    }
                }
            }
        }
        for (s.channels.items) |*ch| {
            var i: usize = 0;
            while (i < ch.waiters.items.len) {
                if (ch.waiters.items[i] == cl.fd) _ = ch.waiters.swapRemove(i) else i += 1;
            }
        }
        {
            var i: usize = 0;
            while (i < s.idle_waiters.items.len) {
                if (s.idle_waiters.items[i].fd == cl.fd) _ = s.idle_waiters.swapRemove(i) else i += 1;
            }
        }
        s.saveState();
        pty.closeFd(cl.fd);
        if (cl.session_name) |name| s.alloc.free(name);
        cl.buf.deinit(s.alloc);
        for (s.clients.items, 0..) |c2, i| {
            if (c2 == cl) {
                _ = s.clients.swapRemove(i);
                break;
            }
        }
        s.alloc.destroy(cl);
    }

    fn paneCwd(s: *Server, pane: *Pane) []const u8 {
        if (pane.grid.cwd.len > 0) return pane.grid.cwd; // shell-reported, always fresh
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
            const fresh = s.alloc.dupe(u8, cmd) catch { pane.comm_cache_ts = now; return pane.comm_cache; };
            if (pane.comm_cache.len > 0) s.alloc.free(pane.comm_cache);
            pane.comm_cache = fresh;
            pane.comm_cache_ts = now;
            return pane.comm_cache;
        }
        pane.comm_cache_ts = now;
        return pane.comm_cache;
    }

    fn paneScrollbackText(alloc: std.mem.Allocator, pane: *Pane, max_bytes: usize) []const u8 {
        const hh = if (pane.grid.history) |*h| h else return &.{};
        var out = std.ArrayList(u8).empty;
        var li: usize = 0;
        while (li < hh.len) : (li += 1) {
            var line = std.ArrayList(u8).empty;
            defer line.deinit(alloc);
            var x: usize = 0;
            while (x < hh.cols) : (x += 1) {
                const cell = hh.cellAt(li, x);
                if (cell.cp == 0) { line.append(alloc, ' ') catch break; }
                else appendUtf8(&line, alloc, @intCast(cell.cp)) catch { line.append(alloc, '?') catch break; };
            }
            while (line.items.len > 0 and line.items[line.items.len - 1] == ' ') _ = line.pop();
            if (out.items.len + line.items.len + 1 > max_bytes) break;
            out.appendSlice(alloc, line.items) catch break;
            out.append(alloc, '\n') catch break;
        }
        return out.toOwnedSlice(alloc) catch &.{};
    }

    fn saveState(s: *Server) void {
        if (s.state_path.len == 0) return;
        if (s.sessions.items.len == 0) {
            state_mod.unlink(s.io, s.state_path);
            return;
        }
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        var arena_alive = true;
        defer if (arena_alive) arena.deinit();
        const a = arena.allocator();
        var sess_out = std.ArrayList(state_mod.Session).empty;
        for (s.sessions.items) |sess| {
            var win_out = std.ArrayList(state_mod.Window).empty;
            for (sess.windows.items) |win| {
                var pane_out = std.ArrayList(state_mod.Pane).empty;
                // collect panes in tree order for stable/complete save
                var ids = std.ArrayList(u32).empty;
                layout.collectIds(win.tree, &ids, a) catch return;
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
                            var x: usize = 0;
                            while (x < hh.cols) : (x += 1) {
                                const cell = hh.cellAt(li, x);
                                cells.append(a, .{ .cp = cell.cp, .fg = cell.fg, .bg = cell.bg, .ul = cell.ul, .attrs = cell.attrs, .ul_style = cell.ul_style }) catch {};
                            }
                        }
                    }
                    // if history exists but alloc failed mid-way, keep complete rows
                    if (hlen > 0 and cells.items.len != hlen * @as(usize, hist_cols)) {
                        const cols_usize: usize = @as(usize, hist_cols);
                        const keep_rows = if (cols_usize > 0) cells.items.len / cols_usize else 0;
                        cells.shrinkRetainingCapacity(keep_rows * cols_usize);
                    }
                    const cwd = s.paneCwd(pane);
                    const cmd = s.paneComm(pane);
                    var grid_cells = std.ArrayList(state_mod.Cell).empty;
                    const gc = pane.grid.cols * pane.grid.rows;
                    for (0..gc) |gi| {
                        const cell = pane.grid.cells[gi];
                        grid_cells.append(a, .{ .cp = cell.cp, .fg = cell.fg, .bg = cell.bg, .ul = cell.ul, .attrs = cell.attrs, .ul_style = cell.ul_style }) catch break;
                    }
                    const grid_cells_slice: []const state_mod.Cell = if (grid_cells.items.len == gc) grid_cells.items else &.{};
                    pane_out.append(a, .{
                        .id = pane.id,
                        .grid_cols = @intCast(pane.grid.cols),
                        .grid_rows = @intCast(pane.grid.rows),
                        .cwd = cwd,
                        .command = cmd,
                        .scrollback_text = paneScrollbackText(a, pane, 256 * 1024),
                        .hist_cols = if (cells.items.len == 0) 0 else hist_cols,
                        .hist_cells = if (cells.items.len == 0) &.{} else cells.items,
                        .grid_cells = grid_cells_slice,
                        .cursor_x = @intCast(@min(pane.grid.cx, std.math.maxInt(u16))),
                        .cursor_y = @intCast(@min(pane.grid.cy, std.math.maxInt(u16))),
                    }) catch {};
                }
                var tree_buf = std.ArrayList(u8).empty;
                layout.encode(win.tree, &tree_buf, a) catch return;
                win_out.append(a, .{
                    .zoomed = win.zoomed,
                    .active_pane = win.active_pane,
                    .tree = tree_buf.items,
                    .panes = pane_out.items,
                    .name = win.name,
                }) catch return;
            }
            if (win_out.items.len == 0) continue;
            sess_out.append(a, .{
                .name = sess.name,
                .group = sess.group,
                .cols = sess.cols,
                .rows = sess.rows,
                .active_win = std.math.cast(u16, sess.active_win) orelse 0,
                .windows = win_out.items,
            }) catch return;
        }
        if (sess_out.items.len == 0) {
            arena.deinit(); arena_alive = false;
            state_mod.unlink(s.io, s.state_path);
            return;
        }
        const bytes = state_mod.encode(std.heap.page_allocator, .{ .sessions = sess_out.items }) catch return;
        defer std.heap.page_allocator.free(bytes);
        arena.deinit(); arena_alive = false; // drop intermediate copies before save
        state_mod.save(s.io, s.state_path, bytes) catch {
            if (!s.state_warned) {
                s.state_warned = true;
                std.debug.print("climux: warning: cannot save state to {s}\n", .{s.state_path});
            }
        };
    }

    fn restoreState(s: *Server) void {
        if (s.state_path.len == 0) return;
        const snap = state_mod.load(s.alloc, s.io, s.state_path) orelse return;
        defer state_mod.freeSnapshot(s.alloc, snap);
        var max_id: u32 = 0;
        for (snap.sessions) |ss| {
            var exists = false;
            for (s.sessions.items) |ex| { if (std.mem.eql(u8, ex.name, ss.name)) { exists = true; break; } }
            if (exists) { std.debug.print("climux: restore: skip existing session '{s}'\n", .{ss.name}); continue; }
            const sess = s.alloc.create(Session) catch continue;
            const name = s.alloc.dupe(u8, ss.name) catch { s.alloc.destroy(sess); continue; };
            sess.* = .{
                .name = name,
                .group = if (ss.group.len > 0) (s.alloc.dupe(u8, ss.group) catch &.{}) else &.{},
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
                    // spawn under the saved id so CLIMUX_PANE matches the restored pane
                    if (sp.id >= s.next_pane) s.next_pane = sp.id;
                    const pane = s.newPaneWithCwd(sess, win, grid_cols, grid_rows, cwd) catch {
                        std.debug.print("climux: restore: could not respawn pane {d}\n", .{sp.id});
                        continue;
                    };
                    if (s.findPane(sp.id)) |existing| {
                        if (existing != pane) {
                            s.discardPane(pane); // corrupt state: duplicate pane id
                            continue;
                        }
                    }
                    pane.id = sp.id;
                    pane.window = win;
                    if (sp.id >= s.next_pane) s.next_pane = sp.id + 1;
                    if (sp.id > max_id) max_id = sp.id;
                    // refill history
                    var restored_hist = false;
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
                                    tmp[ci] = .{ .cp = @intCast(cell.cp), .fg = @intCast(cell.fg), .bg = @intCast(cell.bg), .ul = @intCast(cell.ul), .attrs = cell.attrs, .ul_style = cell.ul_style };
                                }
                                hh.push(tmp); // History.push copies the line
                                s.alloc.free(tmp);
                            }
                            restored_hist = hlen > 0;
                        }
                    }
                    var restored_grid = false;
                    if (sp.grid_cells.len == pane.grid.cols * pane.grid.rows and sp.grid_cells.len > 0) {
                        for (sp.grid_cells, 0..) |cell, i| {
                            pane.grid.cells[i] = .{ .cp = @intCast(cell.cp), .fg = @intCast(cell.fg), .bg = @intCast(cell.bg), .ul = @intCast(cell.ul), .attrs = cell.attrs, .ul_style = cell.ul_style };
                        }
                        pane.grid.cx = @min(@as(usize, sp.cursor_x), if (pane.grid.cols > 0) pane.grid.cols - 1 else 0);
                        pane.grid.cy = @min(@as(usize, sp.cursor_y), if (pane.grid.rows > 0) pane.grid.rows - 1 else 0);
                        restored_grid = true;
                    }
                    if (!restored_hist and !restored_grid and sp.scrollback_text.len > 0) {
                        var resp = std.ArrayList(u8).empty;
                        defer resp.deinit(s.alloc);
                        pane.grid.feed(sp.scrollback_text, &resp) catch {};
                    }
                    if (!any_pane) first_pane_id = pane.id;
                    any_pane = true;
                }
                if (!any_pane) {
                    s.freeWindowState(win);
                    s.alloc.destroy(win);
                    continue;
                }
                const tree = layout.decode(sw.tree, s.alloc) catch blk: {
                    std.debug.print("climux: restore: bad window tree, using first pane\n", .{});
                    break :blk layout.Node.leaf(s.alloc, first_pane_id) catch {
                        s.discardWindowPanes(win);
                        s.freeWindowState(win);
                        s.alloc.destroy(win);
                        continue;
                    };
                };
                win.tree = tree;
                // ensure all panes referenced by the tree exist (a respawn failure can leave holes)
                var ids = std.ArrayList(u32).empty;
                defer ids.deinit(s.alloc);
                layout.collectIds(win.tree, &ids, s.alloc) catch {};
                var all_ok = ids.items.len > 0;
                for (ids.items) |id| {
                    if (s.findPane(id) == null) { all_ok = false; break; }
                }
                if (!all_ok) {
                    layout.freeTree(s.alloc, win.tree);
                    win.tree = layout.Node.leaf(s.alloc, first_pane_id) catch {
                        s.discardWindowPanes(win);
                        s.freeWindowState(win);
                        s.alloc.destroy(win);
                        continue;
                    };
                    ids.clearRetainingCapacity();
                    layout.collectIds(win.tree, &ids, s.alloc) catch {};
                }
                var active_ok = false;
                for (ids.items) |id| {
                    if (id == win.active_pane) { active_ok = true; break; }
                }
                if (!active_ok) win.active_pane = first_pane_id;
                // drop zoomed if it makes no sense? keep as-is.
                sess.windows.append(s.alloc, win) catch {
                    s.discardUnregisteredWindow(win);
                    continue;
                };
                any_window = true;
            }
            if (!any_window) {
                if (sess.name.len > 0) s.alloc.free(sess.name);
                if (sess.group.len > 0) s.alloc.free(sess.group);
                s.alloc.destroy(sess);
                continue;
            }
            if (sess.active_win >= sess.windows.items.len) sess.active_win = 0;
            s.sessions.append(s.alloc, sess) catch {
                var wi = sess.windows.items.len;
                while (wi > 0) {
                    wi -= 1;
                    s.discardUnregisteredWindow(sess.windows.items[wi]);
                }
                if (sess.name.len > 0) s.alloc.free(sess.name);
                if (sess.group.len > 0) s.alloc.free(sess.group);
                s.alloc.destroy(sess);
                continue;
            };
        }
        if (max_id >= s.next_pane) s.next_pane = max_id + 1;
    }

    const HookCtx = struct {
        session: []const u8 = "",
        pane_id: u32 = 0,
        exit_code: ?i32 = null,
        kind: []const u8 = "",
    };

    fn runHook(s: *Server, cmd: []const u8, ctx: HookCtx) void {
        if (cmd.len == 0) return;
        const cmd_z = s.alloc.dupeZ(u8, cmd) catch return;

        var sess_buf: [320]u8 = undefined;
        var pane_buf: [64]u8 = undefined;
        var exit_buf: [64]u8 = undefined;
        var kind_buf: [64]u8 = undefined;
        const sess_env = std.fmt.bufPrintZ(&sess_buf, "CLIMUX_SESSION={s}", .{ctx.session}) catch null;
        const pane_env = std.fmt.bufPrintZ(&pane_buf, "CLIMUX_PANE_ID={d}", .{ctx.pane_id}) catch null;
        const exit_env = if (ctx.exit_code) |ec| (std.fmt.bufPrintZ(&exit_buf, "CLIMUX_EXIT_CODE={d}", .{ec}) catch null) else null;
        const kind_env = std.fmt.bufPrintZ(&kind_buf, "CLIMUX_HOOK={s}", .{ctx.kind}) catch null;

        // Build envp before fork: inherited env plus hook context vars.
        var env_list = std.ArrayList(?[*:0]const u8).empty;
        defer env_list.deinit(s.alloc);
        var it: usize = 0;
        while (environ[it]) |e| : (it += 1) {
            const es: [*:0]const u8 = @ptrCast(e);
            const estr = std.mem.span(es);
            if (std.mem.startsWith(u8, estr, "CLIMUX_SESSION=") or
                std.mem.startsWith(u8, estr, "CLIMUX_PANE_ID=") or
                std.mem.startsWith(u8, estr, "CLIMUX_EXIT_CODE=") or
                std.mem.startsWith(u8, estr, "CLIMUX_HOOK=")) continue;
            env_list.append(s.alloc, @ptrCast(e)) catch return;
        }
        if (sess_env) |v| env_list.append(s.alloc, @ptrCast(v.ptr)) catch return;
        if (pane_env) |v| env_list.append(s.alloc, @ptrCast(v.ptr)) catch return;
        if (exit_env) |v| env_list.append(s.alloc, @ptrCast(v.ptr)) catch return;
        if (kind_env) |v| env_list.append(s.alloc, @ptrCast(v.ptr)) catch return;
        env_list.append(s.alloc, null) catch return;

        const pid = c.fork();
        if (pid != 0) {
            s.alloc.free(cmd_z);
            return; // parent or error; SIGCHLD will reap
        }
        _ = std.c.alarm(30); // bounded hook runtime
        const argv = [_:null]?[*:0]const u8{ "/bin/sh", "-c", cmd_z.ptr, null };
        _ = std.c.execve("/bin/sh", @ptrCast(&argv), @ptrCast(env_list.items.ptr));
        std.c._exit(127);
    }

    fn reap(s: *Server) void {
        while (true) {
            var status: c_int = 0;
            const pid = c.waitpid(-1, &status, c.W.NOHANG);
            if (pid <= 0) break;
            if (s.findPaneByPid(@intCast(pid))) |p| {
                p.state = .zombie; // exited and reaped
                const should_remain = switch (p.window.remain_on_exit) {
                    0 => false,
                    1 => true,
                    2 => status != 0,
                    else => false,
                };
                if (should_remain and !p.dead) {
                    if (p.fd >= 0) pty.closeFd(p.fd);
                    p.fd = -1;
                    if (p.pipe_fd >= 0) { pty.closeFd(p.pipe_fd); p.pipe_fd = -1; }
                    p.dead = true;
                    p.state = .dead;
                    setDeadTitle(s.alloc, p.grid, status);
                    p.pid = -1;
                    if (p.session.copy) |cp| { if (cp.pane == p.id) p.session.copy = null; }
                    const ec = exitCodeOf(status);
                    s.emitEvent("pane-exit", p.session, p, ec);
                    s.runHook(s.hook_pane_exit, .{ .session = p.session.name, .pane_id = p.id, .exit_code = ec, .kind = "pane-exit" });
                    s.sendSnapshot(p.session) catch {};
                } else {
                    const ec = exitCodeOf(status);
                    s.emitEvent("pane-exit", p.session, p, ec);
                    s.runHook(s.hook_pane_exit, .{ .session = p.session.name, .pane_id = p.id, .exit_code = ec, .kind = "pane-exit" });
                    p.pid = -1; // already reaped; avoid PID-reuse kill
                    s.destroyPane(p, false);
                }
            }
        }
    }

    fn jsonSanitize(src: []const u8, dst: []u8) []const u8 {
        var n: usize = 0;
        for (src) |b| {
            if (b == '"' or b == '\\') {
                if (n + 2 > dst.len) break;
                dst[n] = '\\'; dst[n + 1] = b; n += 2;
            } else {
                if (n + 1 > dst.len) break;
                dst[n] = if (b < 0x20) ' ' else b; n += 1;
            }
        }
        return dst[0..n];
    }

    fn emitEvent(s: *Server, kind: []const u8, sess: *Session, pane: *Pane, exit_code: ?i32) void {
        var any = false;
        for (s.clients.items) |cl| if (cl.events) { any = true; break; };
        if (!any) return;
        var esc_buf: [280]u8 = undefined;
        const name = jsonSanitize(sess.name, &esc_buf);
        var w_idx: usize = 0;
        for (sess.windows.items, 0..) |w, i| if (w == pane.window) { w_idx = i; break; };
        var buf: [512]u8 = undefined;
        const line = if (exit_code) |ec|
            (std.fmt.bufPrint(&buf, "{{\"event\":\"{s}\",\"session\":\"{s}\",\"window\":{d},\"pane\":{d},\"exit_code\":{d}}}\n", .{ kind, name, w_idx, pane.id, ec }) catch return)
        else
            (std.fmt.bufPrint(&buf, "{{\"event\":\"{s}\",\"session\":\"{s}\",\"window\":{d},\"pane\":{d}}}\n", .{ kind, name, w_idx, pane.id }) catch return);
        for (s.clients.items) |cl| if (cl.events) s.sendFrame(cl.fd, .event, line);
    }

    fn checkIdleWaiters(s: *Server) void {
        if (s.idle_waiters.items.len == 0) return;
        const now = nowMs();
        var i: usize = 0;
        while (i < s.idle_waiters.items.len) {
            const w = s.idle_waiters.items[i];
            const p = s.findPane(w.pane_id);
            const done = if (p) |pp| (pp.dead or now - pp.last_output_ms >= w.quiet_ms) else true;
            if (done) {
                _ = s.idle_waiters.swapRemove(i);
                s.sendText(w.fd, .result, "idle");
                _ = std.c.shutdown(w.fd, std.posix.SHUT.WR);
                continue;
            }
            if (now >= w.deadline_ms) {
                _ = s.idle_waiters.swapRemove(i);
                s.sendText(w.fd, .err, "timeout");
                _ = std.c.shutdown(w.fd, std.posix.SHUT.WR);
                continue;
            }
            i += 1;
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
        std.posix.sigaction(std.posix.SIG.TERM, &sa, null);
        std.posix.sigaction(std.posix.SIG.INT, &sa, null);
        std.posix.sigaction(std.posix.SIG.HUP, &sa, null);
        std.posix.sigaction(std.posix.SIG.USR1, &sa, null);

        switch (pty.probeSocket(sock_path)) {
            .live => {
                std.log.err("server: socket already in use by a live server: {s}", .{sock_path});
                return error.ServerAlreadyRunning;
            },
            .stale => {
                std.log.warn("server: removing stale socket: {s}", .{sock_path});
                pty.unlinkPath(sock_path);
            },
            .missing => {},
            .denied => {
                std.log.err("server: socket path not accessible: {s}", .{sock_path});
                return error.SocketPermissionDenied;
            },
            .other => {
                // Not a stale listener socket; bind below will report the real error.
            },
        }
        const listener = pty.listenUnix(sock_path) catch |e| {
            std.log.err("server: listen failed on socket {s}: {s}", .{ sock_path, @errorName(e) });
            return e;
        };
        pty.chmodSocket(sock_path);
        s.restoreState();
        s.last_state_save = time(null);

        var pollfds = std.ArrayList(std.posix.pollfd).empty;
        defer pollfds.deinit(s.alloc);
        var kinds = std.ArrayList(u8).empty; // 0 signal pipe,1 listener,2 client,3 pane
        defer kinds.deinit(s.alloc);
        var refs = std.ArrayList(i32).empty; // fd or pane index encoded as fd
        defer refs.deinit(s.alloc);
        var pane_fds = std.ArrayList(i32).empty;
        defer pane_fds.deinit(s.alloc);
        var revs = std.ArrayList(i16).empty;
        defer revs.deinit(s.alloc);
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
            pane_fds.clearRetainingCapacity();
            for (s.panes.items) |p| if (p.fd >= 0) try pane_fds.append(s.alloc, p.fd);
            for (pane_fds.items) |fd| {
                try pollfds.append(s.alloc, .{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 });
                try kinds.append(s.alloc, 3); try refs.append(s.alloc, fd);
            }

            const poll_timeout: i32 = if (s.idle_waiters.items.len > 0) 20 else 1000;
            const nready = std.posix.poll(pollfds.items, poll_timeout) catch continue;
            _ = nready;
            // walk a copy of kinds/refs
            const ks = try s.alloc.dupe(u8, kinds.items);
            defer s.alloc.free(ks);
            const rs = try s.alloc.dupe(i32, refs.items);
            defer s.alloc.free(rs);
            revs.clearRetainingCapacity();
            try revs.ensureTotalCapacity(s.alloc, pollfds.items.len);
            for (pollfds.items) |pf| revs.appendAssumeCapacity(pf.revents);
            for (ks, 0..) |kind, i| {
                if (revs.items[i] == 0) continue;
                switch (kind) {
                    0 => {
                        // drain the self-pipe; reap() loops waitpid itself
                        var sb: [4096]u8 = undefined;
                        _ = pty.readFd(sig_pipe[0], &sb) catch {};
                        s.reap();
                        if (sig_reload.swap(false, .acq_rel)) {
                            for (s.clients.items) |cl| s.sendFrame(cl.fd, .reload_config, "");
                        }
                        if (sig_exit.load(.acquire)) {
                            s.saveState();
                            s.exit = true;
                        }
                    },
                    1 => {
                        if (pty.acceptUnix(listener)) |fd| {
                            if (!pty.peerUidAllowed(fd)) {
                                std.debug.print("[default] (warn): server: rejected peer with mismatched uid\n", .{});
                                pty.closeFd(fd);
                                continue;
                            }
                            pty.setSendTimeout(fd, 10); // a stalled client must not wedge the poll loop
                            const cl = s.alloc.create(Client) catch { pty.closeFd(fd); continue; };
                            cl.* = .{ .fd = fd };
                            s.clients.append(s.alloc, cl) catch { pty.closeFd(fd); s.alloc.destroy(cl); };
                        } else |_| {}
                    },
                    2 => {
                        const fd = rs[i];
                        const cl = s.findClientByFd(fd) orelse continue;
                        if (revs.items[i] & std.posix.POLL.ERR != 0 or revs.items[i] & std.posix.POLL.HUP != 0) {
                            // still try a read below if IN set; else drop
                            if (revs.items[i] & std.posix.POLL.IN == 0) { s.dropClient(cl); continue; }
                        }
                        const nr = pty.readFd(fd, &readbuf) catch |e| {
                            if (e == error.WouldBlock) continue;
                            s.dropClient(cl);
                            continue;
                        };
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
                            defer s.alloc.free(payload);
                            const consumed = f.consumed;
                            const tag = f.tag;
                            cl.buf.replaceRange(s.alloc, 0, consumed, &.{}) catch break;
                            if (cl.buf.items.len == 0 and cl.buf.capacity > 64 * 1024) cl.buf.clearAndFree(s.alloc);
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
                        const nr = pty.readFd(fd, &readbuf) catch |e| {
                            if (e == error.WouldBlock) continue;
                            std.log.warn("server: pane {d} (session {s}) pty read error: {s}; marking disconnected", .{ p.id, p.session.name, @errorName(e) });
                            if (p.fd >= 0) pty.closeFd(p.fd);
                            p.fd = -1;
                            p.state = .disconnected; // reap emits pane-exit and finalizes
                            continue;
                        };
                        if (nr == 0) {
                            std.log.info("server: pane {d} (session {s}) pty eof; marking disconnected", .{ p.id, p.session.name });
                            if (p.fd >= 0) pty.closeFd(p.fd);
                            p.fd = -1;
                            p.state = .disconnected; // reap emits pane-exit and finalizes
                            continue;
                        }
                        const data = readbuf[0..nr];
                        if (p.pipe_fd >= 0) pty.writeAllRaw(p.pipe_fd, data) catch { pty.closeFd(p.pipe_fd); p.pipe_fd = -1; };
                        const sess = p.session;
                        const win = p.window;
                        const is_active_win = (sess.windows.items.len > 0 and sess.windows.items[@min(sess.active_win, sess.windows.items.len - 1)] == win);
                        if (!is_active_win and win.monitor_activity) {
                            if (!win.activity) { win.activity = true; s.emitEvent("activity", sess, p, null); }
                        }
                        const had_bel = std.mem.indexOfScalar(u8, data, 0x07) != null;
                        if (had_bel) {
                            const active_pane = s.activePane(sess);
                            if (!is_active_win) {
                                if (win.monitor_bell) { win.bell = true; s.runHook(s.hook_bell, .{ .session = sess.name, .pane_id = p.id, .kind = "bell" }); }
                            } else if (active_pane == p) {
                                for (s.clients.items) |cl| if (attachedTo(cl, sess)) s.sendFrame(cl.fd, .bell, "");
                            }
                            s.emitEvent("bell", sess, p, null);
                        }
                        win.last_output = time(null);
                        p.last_output_ms = nowMs();
                        s.resp_scratch.clearRetainingCapacity();
                        const total_before: u64 = if (p.grid.history) |h| h.total else 0;
                        const sync_before = p.grid.sync_update;
                        p.grid.sync_seen = false;
                        p.grid.feed(data, &s.resp_scratch) catch {};
                        if (p.grid.notify) { // OSC 9: ring like a BEL (BEL-terminated already rang)
                            p.grid.notify = false;
                            if (!had_bel and is_active_win and s.activePane(sess) == p) {
                                for (s.clients.items) |cl| if (attachedTo(cl, sess)) s.sendFrame(cl.fd, .bell, "");
                            } else if (win.monitor_bell) { win.bell = true; s.runHook(s.hook_bell, .{ .session = sess.name, .pane_id = p.id, .kind = "bell" }); }
                            if (!had_bel) s.emitEvent("bell", sess, p, null);
                        }
                        if (p.grid.clipboard) |clip| {
                            p.grid.clipboard = null;
                            defer p.grid.alloc.free(clip);
                            for (s.clients.items) |cl| if (attachedTo(cl, sess)) s.sendFrame(cl.fd, .clipboard, clip);
                        }
                        // While scrolled back, keep the viewport anchored: new lines
                        // push the offset up with them. At offset 0 live following.
                        if (p.session.copy) |*cp| {
                            if (cp.pane == p.id) {
                                syncCopyHistory(cp, p.grid);
                                if (cp.offset > 0) {
                                    if (p.grid.history) |h| {
                                        cp.offset = @min(cp.offset + @as(usize, @intCast(h.total - total_before)), h.len);
                                    }
                                }
                            }
                        }
                        if (s.resp_scratch.items.len > 0) pty.writeAllRaw(fd, s.resp_scratch.items) catch {};
                        // Synchronized update (?2026): suppress incremental pane_output while
                        // active; send a snapshot when sync ends (or toggled within chunk) so clients catch up atomically.
                        if (p.grid.sync_update) {
                            if (!sync_before) p.sync_started_ms = nowMs();
                            if (nowMs() - p.sync_started_ms > 100) {
                                p.grid.sync_update = false;
                                p.sync_started_ms = 0;
                                s.sendSnapshot(sess) catch {};
                            }
                            // else buffered; timeout flush handled on poll tick too
                        } else if (sync_before or p.grid.sync_seen) {
                            p.sync_started_ms = 0;
                            p.grid.sync_seen = false;
                            s.sendSnapshot(sess) catch {};
                        } else {
                            var hdr: [9]u8 = undefined;
                            std.mem.writeInt(u32, hdr[0..4], @intCast(5 + data.len), .little);
                            hdr[4] = @intFromEnum(protocol.Tag.pane_output);
                            std.mem.writeInt(u32, hdr[5..9], p.id, .little);
                            for (s.clients.items) |cl| {
                                if (!attachedTo(cl, sess)) continue;
                                sendAll(cl.fd, &hdr);
                                sendAll(cl.fd, data);
                            }
                        }
                    },
                    else => {},
                }
                if (s.exit) break;
            }
            // Drop any clients marked close_after by another client's action
            // (detach-others, session kill, etc.). The read loop above only drops
            // the currently-handled client.
            var ci: usize = 0;
            while (ci < s.clients.items.len) {
                if (s.clients.items[ci].close_after) {
                    s.dropClient(s.clients.items[ci]);
                } else {
                    ci += 1;
                }
            }
            s.checkIdleWaiters();
            if (s.state_interval_s > 0) {
                const now = time(null);
                const elapsed = now - s.last_state_save;
                if (elapsed < 0 or elapsed >= @as(i64, s.state_interval_s)) {
                    s.saveState();
                    s.last_state_save = now;
                }
            }
            if (s.sessions.items.len == 0 and s.clients.items.len == 0 and s.served) break;
            if (s.exit) break;
        }
        // cleanup: close everything, unlink socket. No live orphan PTYs.
        s.saveState();
        for (s.channels.items) |*ch| {
            s.alloc.free(ch.name);
            ch.waiters.deinit(s.alloc);
        }
        s.channels.deinit(s.alloc);
        s.idle_waiters.deinit(s.alloc);
        var killed_pids = std.ArrayList(i32).empty;
        defer killed_pids.deinit(s.alloc);
        for (s.panes.items) |p| {
            if (p.fd >= 0) { pty.closeFd(p.fd); p.fd = -1; }
            if (p.pipe_fd >= 0) { pty.closeFd(p.pipe_fd); p.pipe_fd = -1; }
            if (p.pid > 0) {
                std.log.info("server: shutdown killing pane id={d} pid={d} session={s} state={s}", .{ p.id, p.pid, p.session.name, @tagName(p.state) });
                pty.killPid(p.pid, 9);
                killed_pids.append(s.alloc, p.pid) catch {};
                p.pid = -1;
                p.state = .disconnected;
            }
        }
        for (killed_pids.items) |pid| pty.waitPid(pid);
        // reap any remaining children (hooks etc).
        while (true) {
            var status: c_int = 0;
            const pid = c.waitpid(-1, &status, c.W.NOHANG);
            if (pid <= 0) break;
        }
        for (s.clients.items) |cl| pty.closeFd(cl.fd);
        pty.closeFd(listener);
        pty.unlinkPath(sock_path);
        std.log.info("server: shutdown complete socket={s}", .{sock_path});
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

fn freeSnapshotOwnedCommon(alloc: std.mem.Allocator, snap: protocol.Snapshot) void {
    for (snap.panes) |p| {
        alloc.free(p.cells);
        if (p.saved_main) |sm| alloc.free(sm);
        // p.links entries: owned by waitSnapshot result, borrowed in raw parse.
        if (p.links.len > 0) alloc.free(p.links);
        if (p.images.len > 0) alloc.free(p.images);
        for (p.image_data) |imd| alloc.free(imd.data);
        if (p.image_data.len > 0) alloc.free(p.image_data);
    }
    alloc.free(snap.panes);
    if (snap.window_flags.len > 0) alloc.free(snap.window_flags);
    // top-level links are duped by parseSnapshot (always owned).
    for (snap.links) |lnk| alloc.free(lnk);
    if (snap.links.len > 0) alloc.free(snap.links);
}

/// Frees a snapshot returned by waitSnapshot/waitSnapshotAcc (all strings duped/owned).
fn freeSnapshot(alloc: std.mem.Allocator, snap: protocol.Snapshot) void {
    if (snap.name.len > 0) alloc.free(snap.name);
    if (snap.cwd.len > 0) alloc.free(snap.cwd);
    for (snap.window_names) |wn| if (wn.len > 0) alloc.free(wn);
    if (snap.window_names.len > 0) alloc.free(snap.window_names);
    for (snap.panes) |p| {
        if (p.title.len > 0) alloc.free(p.title);
        for (p.links) |lnk| if (lnk.len > 0) alloc.free(lnk);
    }
    freeSnapshotOwnedCommon(alloc, snap);
}

/// Frees a snapshot returned directly by protocol.parseSnapshot where
/// name/cwd/title/window name entries and per-pane link strings point into the
/// payload buffer (caller still owns/frees the payload separately).
fn freeSnapshotRaw(alloc: std.mem.Allocator, snap: protocol.Snapshot) void {
    if (snap.window_names.len > 0) alloc.free(snap.window_names);
    freeSnapshotOwnedCommon(alloc, snap);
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

fn sendHelloEnv(alloc: std.mem.Allocator, fd: i32, name: []const u8, cols: u16, rows: u16, env: ?[]const u8) !void {
    const hp = try protocol.helloPayload(alloc, .{ .mode = .attach, .cmd = .none, .cols = cols, .rows = rows, .name = name, .env = env });
    defer alloc.free(hp);
    try sendTag(alloc, fd, .hello, hp);
}

fn spawnTestServer(path: []const u8) !i32 {
    const pid = pty.forkProcess();
    if (pid == 0) {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        const aa = arena.allocator();
        var srv = Server{ .alloc = aa, .shell = "/bin/sh", .io = std.testing.io };
        srv.runSocket(path) catch {};
        c._exit(0);
    }
    if (pid < 0) return error.ForkFailed;
    return pid;
}

fn spawnTestServerWithEnv(path: []const u8, extra_env: []const pty.EnvEntry) !i32 {
    const pid = pty.forkProcess();
    if (pid == 0) {
        _ = setenv("DISPLAY", "stale:99", 1);
        _ = setenv("WAYLAND_DISPLAY", "wayland-stale", 1);
        _ = setenv("XDG_SESSION_TYPE", "stale-type", 1);
        _ = setenv("CLIMUX_TEST_MARKER", "keep", 1);
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        const aa = arena.allocator();
        var srv = Server{ .alloc = aa, .shell = "/bin/sh", .extra_env = extra_env, .io = std.testing.io };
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
    switch (@import("builtin").os.tag) {
        .linux => {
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
        },
        else => return null,
    }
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

fn firstChildPid(pid: i32) ?i32 {
    var path_buf: [64]u8 = undefined;
    const p = std.fmt.bufPrint(&path_buf, "/proc/{d}/task/{d}/children", .{ pid, pid }) catch return null;
    const fd = std.posix.openat(std.posix.AT.FDCWD, p, .{}, 0) catch return null;
    defer _ = c.close(fd);
    var data: [4096]u8 = undefined;
    const n = std.posix.read(fd, &data) catch return null;
    var it = std.mem.tokenizeAny(u8, data[0..n], " \n");
    const tok = it.next() orelse return null;
    return std.fmt.parseInt(i32, tok, 10) catch null;
}

fn pidAlive(pid: i32) bool {
    return c.kill(pid, @enumFromInt(0)) == 0;
}

fn waitPidGone(pid: i32, tries: usize) bool {
    for (0..tries) |_| {
        if (!pidAlive(pid)) return true;
        pty.sleepMs(10);
    }
    return !pidAlive(pid);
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
        var snap = protocol.parseSnapshot(alloc, f.payload) catch {
            alloc.free(f.payload);
            continue;
        };
        if (panes == null or snap.panes.len == panes.?) {
            snap.name = if (snap.name.len > 0) try alloc.dupe(u8, snap.name) else &.{};
            snap.cwd = if (snap.cwd.len > 0) try alloc.dupe(u8, snap.cwd) else &.{};
            for (snap.panes) |*p| {
                p.title = if (p.title.len > 0) try alloc.dupe(u8, p.title) else &.{};
                if (p.links.len > 0) {
                    const mlinks: [][]u8 = @constCast(p.links);
                    for (mlinks) |*lnk| {
                        if (lnk.len > 0) lnk.* = try alloc.dupe(u8, lnk.*);
                    }
                }
            }
            if (snap.window_names.len > 0) {
                const owned = try alloc.alloc([]const u8, snap.window_names.len);
                for (snap.window_names, 0..) |wn, wi| owned[wi] = if (wn.len > 0) try alloc.dupe(u8, wn) else &.{};
                alloc.free(snap.window_names);
                snap.window_names = owned;
            }
            // window_flags/image_data.data already owned by parseSnapshot.
            alloc.free(f.payload);
            return snap;
        }
        // snap.* strings point into f.payload (not allocated); free owned arrays only.
        freeSnapshotRaw(alloc, snap);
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
        var snap = protocol.parseSnapshot(alloc, f.payload) catch {
            alloc.free(f.payload);
            continue;
        };
        if (panes == null or snap.panes.len == panes.?) {
            snap.name = if (snap.name.len > 0) try alloc.dupe(u8, snap.name) else &.{};
            snap.cwd = if (snap.cwd.len > 0) try alloc.dupe(u8, snap.cwd) else &.{};
            for (snap.panes) |*p| {
                p.title = if (p.title.len > 0) try alloc.dupe(u8, p.title) else &.{};
                if (p.links.len > 0) {
                    const mlinks: [][]u8 = @constCast(p.links);
                    for (mlinks) |*lnk| {
                        if (lnk.len > 0) lnk.* = try alloc.dupe(u8, lnk.*);
                    }
                }
            }
            if (snap.window_names.len > 0) {
                const owned = try alloc.alloc([]const u8, snap.window_names.len);
                for (snap.window_names, 0..) |wn, wi| owned[wi] = if (wn.len > 0) try alloc.dupe(u8, wn) else &.{};
                alloc.free(snap.window_names);
                snap.window_names = owned;
            }
            alloc.free(f.payload);
            return snap;
        }
        // snap.* strings point into f.payload (not allocated); free owned arrays only.
        freeSnapshotRaw(alloc, snap);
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

/// Drain a PTY master until `needle` appears in accumulated output or attempts run out.
fn ptyOutputUntil(alloc: std.mem.Allocator, master: i32, acc: *std.ArrayList(u8), needle: []const u8, tries: usize) !bool {
    for (0..tries) |_| {
        var pf = [_]std.posix.pollfd{.{ .fd = master, .events = std.posix.POLL.IN, .revents = 0 }};
        const ready = std.posix.poll(&pf, 50) catch 0;
        if (ready > 0 and pf[0].revents & std.posix.POLL.IN != 0) {
            var chunk: [4096]u8 = undefined;
            const n = pty.readFd(master, &chunk) catch 0;
            if (n > 0) try acc.appendSlice(alloc, chunk[0..n]);
        }
        if (std.mem.indexOf(u8, acc.items, needle) != null) return true;
        if (ready > 0 and pf[0].revents & (std.posix.POLL.HUP | std.posix.POLL.ERR) != 0) return false;
    }
    return false;
}

test "integration: attached client renders pane output and detaches under a PTY" {
    const client = @import("client.zig");
    const alloc = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/tmp/climux-pty-smoke-{d}.sock", .{pty.myPid()}) catch unreachable;
    pty.unlinkPath(path);
    const srv_pid = try spawnTestServer(path);
    defer killServerChild(srv_pid);
    defer pty.unlinkPath(path);

    const probe = try connectRetry(path);
    pty.closeFd(probe);

    const child = try pty.forkPty(80, 25);
    if (child.pid == 0) {
        pty.ignoreSigpipe();
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        const aa = arena.allocator();
        var env_map = std.process.Environ.Map.init(aa);
        var switch_to: ?[]u8 = null;
        const rc = client.runAttach(std.testing.io, aa, path, "default", .{}, &env_map, false, false, &switch_to) catch c._exit(1);
        c._exit(rc);
    }
    try std.testing.expect(child.pid > 0);
    const master = child.fd;
    defer pty.closeFd(master);
    var child_reaped = false;
    defer if (!child_reaped) {
        pty.killPid(child.pid, 9);
        var st: c_int = 0;
        _ = c.waitpid(child.pid, &st, 0);
    };

    var acc = std.ArrayList(u8).empty;
    defer acc.deinit(alloc);
    try std.testing.expect(try ptyOutputUntil(alloc, master, &acc, "default", 200));

    try pty.writeAllRaw(master, "echo CLIMUX_SMOKE_42\n");
    try std.testing.expect(try ptyOutputUntil(alloc, master, &acc, "CLIMUX_SMOKE_42", 400));

    // Prefix + d must detach cleanly and let runAttach return 0.
    try pty.writeAllRaw(master, "\x01d");
    var st: c_int = 0;
    for (0..300) |_| {
        if (c.waitpid(child.pid, &st, c.W.NOHANG) == child.pid) {
            child_reaped = true;
            break;
        }
        // Keep draining the master: the client blocks writing its redraws
        // when the PTY output buffer fills, and then never reads the detach keys.
        var pf = [_]std.posix.pollfd{.{ .fd = master, .events = std.posix.POLL.IN, .revents = 0 }};
        _ = std.posix.poll(&pf, 10) catch 0;
        if (pf[0].revents & std.posix.POLL.IN != 0) {
            var chunk: [4096]u8 = undefined;
            _ = pty.readFd(master, &chunk) catch 0;
        }
    }
    try std.testing.expect(child_reaped);
    const st_u: u32 = @bitCast(st);
    try std.testing.expect(c.W.IFEXITED(st_u));
    try std.testing.expectEqual(@as(u8, 0), c.W.EXITSTATUS(st_u));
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
        var srv = Server{ .alloc = aa, .shell = "/bin/sh", .io = std.testing.io };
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
    const snap3 = (try waitSnapshot(alloc, fd3, &buf3, null)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap3);
    // session alive and shell still responsive after reattach
    try send(alloc, fd3, .input, "echo $((40+5))\n");
    try expectPaneOutput(alloc, fd3, &buf3, "45");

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
    try std.testing.expectEqual(@as(u32, 0), live.panes[0].copy_offset);

    // copy_up moves the cursor inside the viewport; the view follows only once
    // the cursor reaches the top edge.
    try sendAction(alloc, fd, .copy_up);
    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    try std.testing.expectEqual(@as(u32, 0), snap.panes[0].copy_offset);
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
    try std.testing.expectEqual(@as(u32, 25), snap.panes[0].copy_offset);
    freeSnapshot(alloc, snap);
    try sendAction(alloc, fd, .copy_home);
    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    try std.testing.expect(snap.panes[0].copy_offset > 25);
    freeSnapshot(alloc, snap);
    try sendAction(alloc, fd, .copy_end);
    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    try std.testing.expectEqual(@as(u32, 0), snap.panes[0].copy_offset);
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
    try std.testing.expectEqual(@as(u32, 0), snap.panes[0].copy_offset);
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
    try std.testing.expectEqual(@as(u32, 0), snap.panes[0].copy_offset);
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

test "integration: copy_search_next repeats last search" {
    const alloc = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/tmp/climux-it-snext-{d}.sock", .{pty.myPid()}) catch unreachable;
    const pid = try spawnTestServer(path);
    defer killServerChild(pid);
    const fd = try connectRetry(path);
    defer pty.closeFd(fd);
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);
    try sendHello(alloc, fd, "snext", 80, 24);
    var snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);
    try sendTag(alloc, fd, .input, "printf 'one two one\\n'\n");
    try expectPaneOutput(alloc, fd, &buf, "one two one");
    drainFrames(alloc, fd, &buf);
    try sendAction(alloc, fd, .copy_mode);
    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);
    try sendAction(alloc, fd, .copy_up);
    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);
    try sendAction(alloc, fd, .copy_line_start);
    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);
    try sendTag(alloc, fd, .search, "\x00one");
    drainFrames(alloc, fd, &buf);
    try sendAction(alloc, fd, .copy_search_next);
    drainFrames(alloc, fd, &buf);
    try sendAction(alloc, fd, .copy_yank);
    const clip = (try waitFrameTag(alloc, fd, &buf, .clipboard, 40)) orelse return error.ClipboardTimeout;
    defer alloc.free(clip.payload);
    try std.testing.expectEqualStrings("one", clip.payload);
}

test "integration: big-word motions skip punctuation" {
    const alloc = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/tmp/climux-it-bigw-{d}.sock", .{pty.myPid()}) catch unreachable;
    const pid = try spawnTestServer(path);
    defer killServerChild(pid);
    const fd = try connectRetry(path);
    defer pty.closeFd(fd);
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);
    try sendHello(alloc, fd, "bigw", 80, 24);
    var snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);
    try sendTag(alloc, fd, .input, "printf 'foo.bar baz\\n'\n");
    try expectPaneOutput(alloc, fd, &buf, "foo.bar baz");
    drainFrames(alloc, fd, &buf);
    try sendAction(alloc, fd, .copy_mode);
    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);
    try sendAction(alloc, fd, .copy_up); // the output line above the prompt
    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);
    try sendAction(alloc, fd, .copy_line_start);
    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    try std.testing.expectEqual(@as(u16, 0), snap.panes[0].copy_view.?.cursor_col);
    freeSnapshot(alloc, snap);
    try sendAction(alloc, fd, .copy_word_next);
    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    try std.testing.expectEqual(@as(u16, 4), snap.panes[0].copy_view.?.cursor_col); // "bar" after the dot
    freeSnapshot(alloc, snap);
    try sendAction(alloc, fd, .copy_big_word_next);
    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    try std.testing.expectEqual(@as(u16, 8), snap.panes[0].copy_view.?.cursor_col); // "baz" past the punctuation
    freeSnapshot(alloc, snap);
}

test "integration: copy_search_next no-ops without prior search" {
    const alloc = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/tmp/climux-it-snone-{d}.sock", .{pty.myPid()}) catch unreachable;
    const pid = try spawnTestServer(path);
    defer killServerChild(pid);
    const fd = try connectRetry(path);
    defer pty.closeFd(fd);
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);
    try sendHello(alloc, fd, "snone", 80, 24);
    var snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);
    try sendAction(alloc, fd, .copy_mode);
    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);
    try sendAction(alloc, fd, .copy_search_next);
    try sendAction(alloc, fd, .copy_search_prev);
    try sendAction(alloc, fd, .copy_exit);
    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    try std.testing.expectEqual(@as(u32, 0), snap.panes[0].copy_offset);
    freeSnapshot(alloc, snap);
}

test "integration: search match yank preserves wide char" {
    const alloc = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/tmp/climux-it-swide-{d}.sock", .{pty.myPid()}) catch unreachable;
    const pid = try spawnTestServer(path);
    defer killServerChild(pid);
    const fd = try connectRetry(path);
    defer pty.closeFd(fd);
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);
    try sendHello(alloc, fd, "swide", 80, 24);
    var snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);
    try sendTag(alloc, fd, .input, "printf 'A\\xe7\\x95\\x8cB\\n'\n");
    try expectPaneOutput(alloc, fd, &buf, "A");
    drainFrames(alloc, fd, &buf);
    try sendAction(alloc, fd, .copy_mode);
    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);
    try sendAction(alloc, fd, .copy_up);
    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);
    try sendAction(alloc, fd, .copy_line_start);
    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);
    try sendTag(alloc, fd, .search, "\x00\xE7\x95\x8C");
    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    const sc = snap.panes[0].copy_view != null;
    freeSnapshot(alloc, snap);
    if (!sc) {
        drainFrames(alloc, fd, &buf);
        try sendTag(alloc, fd, .search, "\x00\xE7\x95\x8C");
        snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
        freeSnapshot(alloc, snap);
    }
    drainFrames(alloc, fd, &buf);
    try sendAction(alloc, fd, .copy_yank);
    const clip = (try waitFrameTag(alloc, fd, &buf, .clipboard, 80)) orelse return error.ClipboardTimeout;
    defer alloc.free(clip.payload);
    try std.testing.expectEqualStrings("界", clip.payload);
}

test "integration: linewise yank copies full row content" {
    const alloc = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/tmp/climux-it-liney-{d}.sock", .{pty.myPid()}) catch unreachable;
    const pid = try spawnTestServer(path);
    defer killServerChild(pid);
    const fd = try connectRetry(path);
    defer pty.closeFd(fd);
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);
    try sendHello(alloc, fd, "ly", 20, 6);
    var snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);
    try sendTag(alloc, fd, .input, "printf 'HELLO\\n'\n");
    try expectPaneOutput(alloc, fd, &buf, "HELLO");
    drainFrames(alloc, fd, &buf);
    try sendAction(alloc, fd, .copy_mode);
    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);
    try sendAction(alloc, fd, .copy_up);
    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);
    try sendAction(alloc, fd, .copy_yank_line);
    const clip = (try waitFrameTag(alloc, fd, &buf, .clipboard, 40)) orelse return error.ClipboardTimeout;
    defer alloc.free(clip.payload);
    try std.testing.expect(std.mem.indexOf(u8, clip.payload, "HELLO") != null);
}

test "integration: rectangular selection yank copies block" {
    const alloc = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/tmp/climux-it-rect-{d}.sock", .{pty.myPid()}) catch unreachable;
    const pid = try spawnTestServer(path);
    defer killServerChild(pid);
    const fd = try connectRetry(path);
    defer pty.closeFd(fd);
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);
    try sendHello(alloc, fd, "rect", 80, 24);
    var snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);
    try sendTag(alloc, fd, .input, "printf 'ABCD\\nEFGH\\n'\n");
    try expectPaneOutput(alloc, fd, &buf, "EFGH");
    drainFrames(alloc, fd, &buf);
    try sendAction(alloc, fd, .copy_mode);
    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);
    try sendAction(alloc, fd, .copy_up);
    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);
    try sendAction(alloc, fd, .copy_up);
    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);
    try sendAction(alloc, fd, .copy_line_start);
    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);
    try sendAction(alloc, fd, .copy_right);
    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);
    try sendAction(alloc, fd, .copy_toggle_rect);
    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);
    try sendAction(alloc, fd, .copy_down);
    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);
    try sendAction(alloc, fd, .copy_right);
    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);
    try sendAction(alloc, fd, .copy_yank);
    const clip = (try waitFrameTag(alloc, fd, &buf, .clipboard, 40)) orelse return error.ClipboardTimeout;
    defer alloc.free(clip.payload);
    try std.testing.expectEqualStrings("BC\nFG", clip.payload);
}

test "integration: search match yank is charwise after linewise toggle" {
    const alloc = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/tmp/climux-it-search-lw-{d}.sock", .{pty.myPid()}) catch unreachable;
    const pid = try spawnTestServer(path);
    defer killServerChild(pid);

    const fd = try connectRetry(path);
    defer pty.closeFd(fd);
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);

    try sendHello(alloc, fd, "srch", 80, 24);
    var snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);

    try sendTag(alloc, fd, .input, "printf 'hello world\\n'\n");
    try expectPaneOutput(alloc, fd, &buf, "hello world");
    drainFrames(alloc, fd, &buf);

    try sendAction(alloc, fd, .copy_mode);
    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);
    try sendAction(alloc, fd, .copy_up);
    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);
    try sendAction(alloc, fd, .copy_line_start);
    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);
    try sendAction(alloc, fd, .copy_toggle_line); // stale linewise mode
    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);

    try sendTag(alloc, fd, .search, "\x00world"); // forward search
    drainFrames(alloc, fd, &buf);
    try sendAction(alloc, fd, .copy_yank);
    const clip = (try waitFrameTag(alloc, fd, &buf, .clipboard, 40)) orelse return error.ClipboardTimeout;
    defer alloc.free(clip.payload);
    try std.testing.expectEqualStrings("world", clip.payload);
}

test "copy cursor follows history ring drops" {
    const a = std.testing.allocator;
    const g = try vt.Grid.init(a, 4, 2);
    defer g.deinit();
    try g.enableHistory();
    const line = [_]vt.Cell{ .{ .cp = 'x' }, .{ .cp = 'x' }, .{ .cp = 'x' }, .{ .cp = 'x' } };
    if (g.history) |*h| {
        var i: usize = 0;
        while (i < vt.history_cap) : (i += 1) h.push(&line);
    }
    try std.testing.expectEqual(@as(u64, 0), histDrops(g));
    var cp = Copy{
        .pane = 1, .offset = 0,
        .cursor = .{ .line = 100, .col = 2 },
        .anchor = .{ .line = 50, .col = 1 },
        .origin_a = .{ .line = 90, .col = 0 },
        .origin_b = .{ .line = 110, .col = 0 },
        .drop_seen = histDrops(g),
    };
    if (g.history) |*h| { h.push(&line); h.push(&line); h.push(&line); }
    syncCopyHistory(&cp, g);
    try std.testing.expectEqual(@as(usize, 97), cp.cursor.line);
    try std.testing.expectEqual(@as(usize, 47), cp.anchor.?.line);
    try std.testing.expectEqual(@as(usize, 87), cp.origin_a.line);
    try std.testing.expectEqual(@as(usize, 107), cp.origin_b.line);
    cp.cursor.line = 1;
    cp.anchor = .{ .line = 0, .col = 0 };
    if (g.history) |*h| { h.push(&line); h.push(&line); }
    syncCopyHistory(&cp, g);
    try std.testing.expectEqual(@as(usize, 0), cp.cursor.line);
    try std.testing.expectEqual(@as(usize, 0), cp.anchor.?.line);
}

test "sendSnapshot keeps image slices valid with >32 placements per pane" {
    const a = std.testing.allocator;
    var fds: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &fds));
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);

    const g = try vt.Grid.init(a, 10, 4);
    // add >32 image placements to force img_store growth beyond the old estimate
    var i: u32 = 0;
    while (i < 40) : (i += 1) {
        try g.images.append(a, .{ .id = i + 1, .placement = i + 1, .line = @intCast(i % 4), .hidden = 0, .col = 0, .cols = 1, .rows = 1 });
    }

    var sess = Session{ .name = try a.dupe(u8, "s") };
    defer {
        a.free(sess.name);
        sess.windows.deinit(a);
    }
    var win = Window{
        .tree = try layout.Node.leaf(a, 1),
        .active_pane = 1,
        .name = try a.dupe(u8, "w"),
    };
    defer {
        layout.freeTree(a, win.tree);
        a.free(win.name);
    }
    try sess.windows.append(a, &win);

    var pane = Pane{
        .id = 1,
        .pid = 0,
        .fd = -1,
        .grid = g,
        .session = &sess,
        .window = &win,
    };

    var s = Server{ .alloc = a, .shell = "/bin/sh", .io = std.testing.io };
    defer {
        s.sessions.deinit(a);
        s.panes.deinit(a);
        s.clients.deinit(a);
        s.view_scratch.deinit(a);
        s.resp_scratch.deinit(a);
        s.snap_scratch.deinit(a);
        s.channels.deinit(a);
        s.idle_waiters.deinit(a);
    }
    try s.panes.append(a, &pane);
    try s.sessions.append(a, &sess);

    var cl = Client{ .fd = fds[1], .attached = true, .session_name = try a.dupe(u8, sess.name) };
    defer a.free(cl.session_name.?);
    try s.clients.append(a, &cl);

    try s.sendSnapshot(&sess);

    // snapshot was written to the pipe; drain and verify frame header exists
    var hdr: [5]u8 = undefined;
    const n = std.c.read(fds[0], &hdr, hdr.len);
    try std.testing.expect(n == 5);
    const len = std.mem.readInt(u32, hdr[0..4], .little);
    try std.testing.expect(len > 1);
    try std.testing.expectEqual(@as(u8, @intFromEnum(protocol.Tag.snapshot)), hdr[4]);

    pane.grid.deinit();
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
    try std.testing.expectEqual(@as(u32, 0), snap.panes[0].copy_offset);
    try std.testing.expect(snap.panes[0].copy_view == null);
    freeSnapshot(alloc, snap);
}

test "integration: drag past the pane edge autoscrolls the copy viewport" {
    const alloc = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/tmp/climux-it-dragscroll-{d}.sock", .{pty.myPid()}) catch unreachable;
    const pid = try spawnTestServer(path);
    defer killServerChild(pid);

    const fd = try connectRetry(path);
    defer pty.closeFd(fd);
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);

    try sendHello(alloc, fd, "dragscroll", 80, 24);
    var snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);

    try sendTag(alloc, fd, .input, "seq 1 100\n");
    try expectPaneOutput(alloc, fd, &buf, "100");
    drainFrames(alloc, fd, &buf);

    // Wheel up enters copy mode scrolled into history.
    try sendMouse(alloc, fd, .{ .kind = protocol.MouseKind.wheel_up, .button = 3, .mods = 0, .x = 10, .y = 5 });
    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    const off0 = snap.panes[0].copy_offset;
    try std.testing.expect(off0 > 0);
    freeSnapshot(alloc, snap);

    // Press, then drag below the pane: viewport scrolls down one line and the
    // selection pins to the bottom row.
    try sendMouse(alloc, fd, .{ .kind = protocol.MouseKind.press, .button = 0, .mods = 0, .x = 0, .y = 5 });
    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);
    // The session is 24 rows here, so y=25 is past the bottom edge.
    try sendMouse(alloc, fd, .{ .kind = protocol.MouseKind.drag, .button = 0, .mods = 0, .x = 5, .y = 25 });
    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    const off1 = snap.panes[0].copy_offset;
    const cursor_row = if (snap.panes[0].copy_view) |cv| cv.cursor_row else return error.NoCopyView;
    const sel_row_end = snap.panes[0].copy_view.?.sel_row_end;
    freeSnapshot(alloc, snap);
    try std.testing.expectEqual(off0 - 1, off1);
    try std.testing.expectEqual(@as(u16, 23), cursor_row);
    try std.testing.expectEqual(@as(u16, 23), sel_row_end);
}

test "integration: clear_history resets copy mode" {
    const alloc = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/tmp/climux-it-clrhist-{d}.sock", .{pty.myPid()}) catch unreachable;
    const pid = try spawnTestServer(path);
    defer killServerChild(pid);
    const fd = try connectRetry(path);
    defer pty.closeFd(fd);
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);
    try sendHello(alloc, fd, "ch", 80, 24);
    var snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);
    try sendTag(alloc, fd, .input, "seq 1 50\n");
    try expectPaneOutput(alloc, fd, &buf, "50");
    drainFrames(alloc, fd, &buf);
    try sendAction(alloc, fd, .copy_mode);
    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);
    try sendAction(alloc, fd, .copy_page_up);
    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);
    try sendAction(alloc, fd, .clear_history);
    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    try std.testing.expectEqual(@as(u32, 0), snap.panes[0].copy_offset);
    try std.testing.expect(snap.panes[0].copy_view == null);
    freeSnapshot(alloc, snap);
}

test "integration: paste_buffer no-op without buffer" {
    const alloc = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/tmp/climux-it-paste-noop-{d}.sock", .{pty.myPid()}) catch unreachable;
    const pid = try spawnTestServer(path);
    defer killServerChild(pid);
    const fd = try connectRetry(path);
    defer pty.closeFd(fd);
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);
    try sendHello(alloc, fd, "pno", 80, 24);
    var snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);
    try sendAction(alloc, fd, .paste_buffer);
    try sendAction(alloc, fd, .copy_mode);
    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);
}

test "integration: invalid session name is rejected" {
    const alloc = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/tmp/climux-it-badname-{d}.sock", .{pty.myPid()}) catch unreachable;
    const pid = try spawnTestServer(path);
    defer killServerChild(pid);
    const fd = try connectRetry(path);
    defer pty.closeFd(fd);
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);
    const payload = try protocol.helloPayload(alloc, .{ .mode = .attach, .cmd = .none, .cols = 80, .rows = 24, .name = "bad\x1bname" });
    defer alloc.free(payload);
    try sendTag(alloc, fd, .hello, payload);
    const err = (try waitFrameTag(alloc, fd, &buf, .err, 40)) orelse return error.ErrTimeout;
    defer alloc.free(err.payload);
    try std.testing.expectError(error.Closed, readFrameTimeout(fd, &buf, alloc, 1000));
}

test "integration: bad hello is answered then closed" {
    const alloc = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/tmp/climux-it-badhello-{d}.sock", .{pty.myPid()}) catch unreachable;
    const pid = try spawnTestServer(path);
    defer killServerChild(pid);
    const fd = try connectRetry(path);
    defer pty.closeFd(fd);
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);
    const payload = try protocol.helloPayload(alloc, .{ .mode = .attach, .cmd = .none, .cols = 80, .rows = 24, .name = "x" });
    defer alloc.free(payload);
    @constCast(payload)[0] = protocol.version + 1; // wrong protocol version
    try sendTag(alloc, fd, .hello, payload);
    const err = (try waitFrameTag(alloc, fd, &buf, .err, 40)) orelse return error.ErrTimeout;
    defer alloc.free(err.payload);
    try std.testing.expectError(error.Closed, readFrameTimeout(fd, &buf, alloc, 1000)); // server must close
}

test "integration: unknown action byte is rejected, not a panic" {
    const alloc = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/tmp/climux-it-badaction-{d}.sock", .{pty.myPid()}) catch unreachable;
    const pid = try spawnTestServer(path);
    defer killServerChild(pid);
    const fd = try connectRetry(path);
    defer pty.closeFd(fd);
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);
    try sendHello(alloc, fd, "badact", 80, 24);
    const snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);
    const hello2 = try protocol.helloPayload(alloc, .{ .mode = .attach, .cmd = .none, .cols = 80, .rows = 24, .name = "badact" });
    defer alloc.free(hello2);
    try sendTag(alloc, fd, .hello, hello2); // second hello while attached
    const err2 = (try waitFrameTag(alloc, fd, &buf, .err, 40)) orelse return error.ErrTimeout;
    defer alloc.free(err2.payload);
    const bad = [_]u8{200};
    const payload = try protocol.helloPayload(alloc, .{ .mode = .command, .cmd = .do_action, .cols = 80, .rows = 24, .name = "badact", .dir = &bad });
    defer alloc.free(payload);
    const fd2 = try connectRetry(path); // a second hello on an attached client is rejected
    defer pty.closeFd(fd2);
    var buf2 = std.ArrayList(u8).empty;
    defer buf2.deinit(alloc);
    try sendTag(alloc, fd2, .hello, payload);
    const err = (try waitFrameTag(alloc, fd2, &buf2, .err, 40)) orelse return error.ErrTimeout;
    defer alloc.free(err.payload);
}

test "integration: invalid border style in hello is ignored" {
    const alloc = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/tmp/climux-it-bstyle-{d}.sock", .{pty.myPid()}) catch unreachable;
    const pid = try spawnTestServer(path);
    defer killServerChild(pid);
    const fd = try connectRetry(path);
    defer pty.closeFd(fd);
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);
    const payload = try protocol.helloPayload(alloc, .{ .mode = .attach, .cmd = .none, .cols = 80, .rows = 24, .name = "bstyle", .border_style = 200 });
    defer alloc.free(payload);
    try sendTag(alloc, fd, .hello, payload);
    const snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    defer freeSnapshot(alloc, snap);
    try std.testing.expectEqual(@as(u8, 1), snap.panes[0].border_style); // default kept
}

test "integration: active pane bell reaches the client" {
    const alloc = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/tmp/climux-it-bell-{d}.sock", .{pty.myPid()}) catch unreachable;
    const pid = try spawnTestServer(path);
    defer killServerChild(pid);
    const fd = try connectRetry(path);
    defer pty.closeFd(fd);
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);
    try sendHello(alloc, fd, "bell", 80, 24);
    const snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);
    try sendTag(alloc, fd, .input, "printf '\\a'\n");
    const bell = (try waitFrameTag(alloc, fd, &buf, .bell, 40)) orelse return error.BellTimeout;
    alloc.free(bell.payload);
    try sendTag(alloc, fd, .input, "printf '\\033]9;hi\\033\\\\'\n"); // OSC 9 with ST
    const nbell = (try waitFrameTag(alloc, fd, &buf, .bell, 40)) orelse return error.BellTimeout;
    alloc.free(nbell.payload);
}

test "integration: alternate scroll forwards wheel as arrows" {
    const alloc = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/tmp/climux-it-altscroll-{d}.sock", .{pty.myPid()}) catch unreachable;
    const pid = try spawnTestServer(path);
    defer killServerChild(pid);
    const fd = try connectRetry(path);
    defer pty.closeFd(fd);
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);
    try sendHello(alloc, fd, "altscroll", 80, 24);
    const snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);
    try sendTag(alloc, fd, .input, "printf '\\033[?1049h\\033[?1007h'; echo ALTREADY\n");
    try expectPaneOutput(alloc, fd, &buf, "ALTREADY");
    try sendTag(alloc, fd, .input, "cat -v\n");
    drainFrames(alloc, fd, &buf);
    try sendMouse(alloc, fd, .{ .kind = protocol.MouseKind.wheel_up, .button = 3, .mods = 0, .x = 1, .y = 1 });
    try expectPaneOutput(alloc, fd, &buf, "^[[A");
}

test "integration: buffer load and save round-trip a file" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var path_buf: [128]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/tmp/climux-it-bufio-{d}.sock", .{pty.myPid()}) catch unreachable;
    const pid = try spawnTestServer(path);
    defer killServerChild(pid);
    const fd = try connectRetry(path);
    defer pty.closeFd(fd);
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);
    try sendHello(alloc, fd, "bufio", 80, 24);
    const snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pbuf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const plen = try tmp.dir.realPath(io, &pbuf);
    try tmp.dir.writeFile(io, .{ .sub_path = "src.txt", .data = "hello buffer\n" });
    const src = try std.fmt.allocPrint(alloc, "{s}/src.txt", .{pbuf[0..plen]});
    defer alloc.free(src);
    const dst = try std.fmt.allocPrint(alloc, "{s}/dst.txt", .{pbuf[0..plen]});
    defer alloc.free(dst);

    // Each command closes its connection, so use one connection per call.
    for ([_]protocol.CmdKind{ .load_buffer, .save_buffer }) |cmd| {
        const cfd = try connectRetry(path);
        defer pty.closeFd(cfd);
        var cbuf = std.ArrayList(u8).empty;
        defer cbuf.deinit(alloc);
        const payload = try protocol.helloPayload(alloc, .{ .mode = .command, .cmd = cmd, .cols = 80, .rows = 24, .name = "bufio", .dir = if (cmd == .load_buffer) src else dst });
        defer alloc.free(payload);
        try sendTag(alloc, cfd, .hello, payload);
        const res = (try waitFrameTag(alloc, cfd, &cbuf, .result, 40)) orelse return error.ResultTimeout;
        defer alloc.free(res.payload);
        try std.testing.expectEqualStrings("ok", res.payload);
    }
    const back = try tmp.dir.readFileAlloc(io, "dst.txt", alloc, .limited(1 << 20));
    defer alloc.free(back);
    try std.testing.expectEqualStrings("hello buffer\n", back);

    // a second load pushes another buffer; the list shows both, newest first
    try tmp.dir.writeFile(io, .{ .sub_path = "src2.txt", .data = "second\n" });
    const src2 = try std.fmt.allocPrint(alloc, "{s}/src2.txt", .{pbuf[0..plen]});
    defer alloc.free(src2);
    for ([_]protocol.CmdKind{ .load_buffer, .list_buffers }) |cmd| {
        const cfd = try connectRetry(path);
        defer pty.closeFd(cfd);
        var cbuf = std.ArrayList(u8).empty;
        defer cbuf.deinit(alloc);
        const payload = try protocol.helloPayload(alloc, .{ .mode = .command, .cmd = cmd, .cols = 80, .rows = 24, .name = "bufio", .dir = if (cmd == .load_buffer) src2 else "" });
        defer alloc.free(payload);
        try sendTag(alloc, cfd, .hello, payload);
        const res = (try waitFrameTag(alloc, cfd, &cbuf, .result, 40)) orelse return error.ResultTimeout;
        defer alloc.free(res.payload);
        if (cmd == .list_buffers) {
            try std.testing.expect(std.mem.indexOf(u8, res.payload, "0: ") != null);
            try std.testing.expect(std.mem.indexOf(u8, res.payload, "1: ") != null);
        }
    }
    // a save that cannot open the path reports an error instead of "ok"
    {
        const cfd = try connectRetry(path);
        defer pty.closeFd(cfd);
        var cbuf = std.ArrayList(u8).empty;
        defer cbuf.deinit(alloc);
        const payload = try protocol.helloPayload(alloc, .{ .mode = .command, .cmd = .save_buffer, .cols = 80, .rows = 24, .name = "bufio", .dir = "/proc/definitely/not/writable" });
        defer alloc.free(payload);
        try sendTag(alloc, cfd, .hello, payload);
        const res = (try waitFrameTag(alloc, cfd, &cbuf, .err, 40)) orelse return error.ResultTimeout;
        defer alloc.free(res.payload);
    }
    // clear, then the buffer list is empty
    for ([_]protocol.CmdKind{ .clear_buffer, .list_buffers }) |cmd| {
        const cfd = try connectRetry(path);
        defer pty.closeFd(cfd);
        var cbuf = std.ArrayList(u8).empty;
        defer cbuf.deinit(alloc);
        const payload = try protocol.helloPayload(alloc, .{ .mode = .command, .cmd = cmd, .cols = 80, .rows = 24, .name = "bufio" });
        defer alloc.free(payload);
        try sendTag(alloc, cfd, .hello, payload);
        const res = (try waitFrameTag(alloc, cfd, &cbuf, .result, 40)) orelse return error.ResultTimeout;
        defer alloc.free(res.payload);
        if (cmd == .list_buffers) try std.testing.expectEqualStrings("no buffers\n", res.payload);
    }
}

test "integration: wait-for parks a client until unlocked" {
    const alloc = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/tmp/climux-it-wait-{d}.sock", .{pty.myPid()}) catch unreachable;
    const pid = try spawnTestServer(path);
    defer killServerChild(pid);
    // keep a session alive so the server does not auto-exit between commands
    const afd = try connectRetry(path);
    defer pty.closeFd(afd);
    var abuf = std.ArrayList(u8).empty;
    defer abuf.deinit(alloc);
    try sendHello(alloc, afd, "wait", 80, 24);
    const asnap = (try waitSnapshot(alloc, afd, &abuf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, asnap);

    // lock the channel
    {
        const fd = try connectRetry(path);
        defer pty.closeFd(fd);
        var buf = std.ArrayList(u8).empty;
        defer buf.deinit(alloc);
        const payload = try protocol.helloPayload(alloc, .{ .mode = .command, .cmd = .wait_for, .cols = 80, .rows = 24, .name = "", .dir = "chan;lock" });
        defer alloc.free(payload);
        try sendTag(alloc, fd, .hello, payload);
        const res = (try waitFrameTag(alloc, fd, &buf, .result, 40)) orelse return error.ResultTimeout;
        defer alloc.free(res.payload);
    }
    // a waiter parks with no result yet
    const wfd = try connectRetry(path);
    defer pty.closeFd(wfd);
    var wbuf = std.ArrayList(u8).empty;
    defer wbuf.deinit(alloc);
    {
        const payload = try protocol.helloPayload(alloc, .{ .mode = .command, .cmd = .wait_for, .cols = 80, .rows = 24, .name = "", .dir = "chan" });
        defer alloc.free(payload);
        try sendTag(alloc, wfd, .hello, payload);
    }
    try std.testing.expect((try readFrameTimeout(wfd, &wbuf, alloc, 200)) == null); // still parked
    // unlock wakes it
    {
        const fd = try connectRetry(path);
        defer pty.closeFd(fd);
        var buf = std.ArrayList(u8).empty;
        defer buf.deinit(alloc);
        const payload = try protocol.helloPayload(alloc, .{ .mode = .command, .cmd = .wait_for, .cols = 80, .rows = 24, .name = "", .dir = "chan;unlock" });
        defer alloc.free(payload);
        try sendTag(alloc, fd, .hello, payload);
        const res = (try waitFrameTag(alloc, fd, &buf, .result, 40)) orelse return error.ResultTimeout;
        defer alloc.free(res.payload);
    }
    const wres = (try waitFrameTag(alloc, wfd, &wbuf, .result, 40)) orelse return error.ResultTimeout;
    defer alloc.free(wres.payload);
    try std.testing.expectEqualStrings("ok", wres.payload);
}

test "integration: capture -e keeps SGR attributes" {
    const alloc = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/tmp/climux-it-cape-{d}.sock", .{pty.myPid()}) catch unreachable;
    const pid = try spawnTestServer(path);
    defer killServerChild(pid);
    const fd = try connectRetry(path);
    defer pty.closeFd(fd);
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);
    try sendHello(alloc, fd, "cape", 80, 24);
    const snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);
    try sendTag(alloc, fd, .input, "printf '\\033[31mRED\\033[0m\\n'\n");
    try expectPaneOutput(alloc, fd, &buf, "RED");
    drainFrames(alloc, fd, &buf);

    var dir: [9]u8 = undefined;
    dir[0] = 1; // -e
    std.mem.writeInt(i32, dir[1..5], 0, .little);
    std.mem.writeInt(i32, dir[5..9], std.math.maxInt(i32), .little);
    const cfd = try connectRetry(path);
    defer pty.closeFd(cfd);
    var cbuf = std.ArrayList(u8).empty;
    defer cbuf.deinit(alloc);
    const payload = try protocol.helloPayload(alloc, .{ .mode = .command, .cmd = .capture_pane, .cols = 80, .rows = 24, .name = "cape", .dir = &dir });
    defer alloc.free(payload);
    try sendTag(alloc, cfd, .hello, payload);
    const res = (try waitFrameTag(alloc, cfd, &cbuf, .result, 40)) orelse return error.ResultTimeout;
    defer alloc.free(res.payload);
    try std.testing.expect(std.mem.indexOf(u8, res.payload, "RED") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.payload, ";31m") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.payload, "\x1b[0m") != null);
}

test "integration: session group is listed and cleared" {
    const alloc = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/tmp/climux-it-group-{d}.sock", .{pty.myPid()}) catch unreachable;
    const pid = try spawnTestServer(path);
    defer killServerChild(pid);
    const fd = try connectRetry(path);
    defer pty.closeFd(fd);
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);
    try sendHello(alloc, fd, "grp", 80, 24);
    const snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);

    const run = struct {
        fn f(al: std.mem.Allocator, sock: []const u8, cmd: protocol.CmdKind, grp: []const u8) ![]const u8 {
            const cfd = try connectRetry(sock);
            defer pty.closeFd(cfd);
            var cbuf = std.ArrayList(u8).empty;
            defer cbuf.deinit(al);
            const payload = try protocol.helloPayload(al, .{ .mode = .command, .cmd = cmd, .cols = 80, .rows = 24, .name = "grp", .dir = grp });
            defer al.free(payload);
            try sendTag(al, cfd, .hello, payload);
            const res = (try waitFrameTag(al, cfd, &cbuf, .result, 40)) orelse return error.ResultTimeout;
            return res.payload; // caller frees
        }
    }.f;

    const r1 = try run(alloc, path, .group_session, "team");
    defer alloc.free(r1);
    const l1 = try run(alloc, path, .list_sessions, "");
    defer alloc.free(l1);
    try std.testing.expect(std.mem.indexOf(u8, l1, "(group: team)") != null);
    try std.testing.expect(std.mem.startsWith(u8, l1, "grp:")); // picker still sees the plain name
    const r2 = try run(alloc, path, .group_session, "");
    defer alloc.free(r2);
    const l2 = try run(alloc, path, .list_sessions, "");
    defer alloc.free(l2);
    try std.testing.expect(std.mem.indexOf(u8, l2, "(group:") == null);
}

test "integration: server info reports version and counts" {
    const alloc = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/tmp/climux-it-info-{d}.sock", .{pty.myPid()}) catch unreachable;
    const pid = try spawnTestServer(path);
    defer killServerChild(pid);
    const fd = try connectRetry(path);
    defer pty.closeFd(fd);
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);
    try sendHello(alloc, fd, "info", 80, 24);
    const snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);
    const payload = try protocol.helloPayload(alloc, .{ .mode = .command, .cmd = .server_info, .cols = 0, .rows = 0, .name = "" });
    defer alloc.free(payload);
    const fd2 = try connectRetry(path); // a hello is only accepted on a fresh connection
    defer pty.closeFd(fd2);
    var buf2 = std.ArrayList(u8).empty;
    defer buf2.deinit(alloc);
    try sendTag(alloc, fd2, .hello, payload);
    const res = (try waitFrameTag(alloc, fd2, &buf2, .result, 40)) orelse return error.ResultTimeout;
    defer alloc.free(res.payload);
    try std.testing.expect(std.mem.indexOf(u8, res.payload, "climux ") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.payload, path) != null); // socket path
    try std.testing.expect(std.mem.indexOf(u8, res.payload, "sessions: 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.payload, "panes: 1") != null);
}

test "integration: wheel does not enter copy mode on alt screen" {
    const alloc = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/tmp/climux-it-wheel-alt-{d}.sock", .{pty.myPid()}) catch unreachable;
    const pid = try spawnTestServer(path);
    defer killServerChild(pid);
    const fd = try connectRetry(path);
    defer pty.closeFd(fd);
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);
    try sendHello(alloc, fd, "walt", 80, 24);
    var snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);
    try sendTag(alloc, fd, .input, "printf '\\033[?1049h\\033[2J'\n");
    drainFrames(alloc, fd, &buf);
    try sendMouse(alloc, fd, .{ .kind = protocol.MouseKind.wheel_up, .button = 3, .mods = 0, .x = 1, .y = 1 });
    // alt screen has no history: wheel should no-op. Server should still answer next action.
    try sendAction(alloc, fd, .copy_exit);
    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    try std.testing.expectEqual(@as(u32, 0), snap.panes[0].copy_offset);
    freeSnapshot(alloc, snap);
}

test "integration: mouse press clears stale rect selection mode" {
    const alloc = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/tmp/climux-it-mrect-{d}.sock", .{pty.myPid()}) catch unreachable;
    const pid = try spawnTestServer(path);
    defer killServerChild(pid);
    const fd = try connectRetry(path);
    defer pty.closeFd(fd);
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);
    try sendHello(alloc, fd, "mr", 80, 24);
    var snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);
    try sendTag(alloc, fd, .input, "printf 'ABCDE\\nFGHIJ\\n'\n");
    try expectPaneOutput(alloc, fd, &buf, "FGHIJ");
    drainFrames(alloc, fd, &buf);
    try sendAction(alloc, fd, .copy_mode);
    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);
    try sendAction(alloc, fd, .copy_toggle_rect); // stale rect mode
    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);
    try sendMouse(alloc, fd, .{ .kind = protocol.MouseKind.press, .button = 0, .mods = 0, .x = 0, .y = 0 });
    drainFrames(alloc, fd, &buf); // a press that changes nothing may not produce a snapshot
    try sendMouse(alloc, fd, .{ .kind = protocol.MouseKind.drag, .button = 0, .mods = 0, .x = 2, .y = 0 });
    snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);
    try sendAction(alloc, fd, .copy_yank);
    const clip = (try waitFrameTag(alloc, fd, &buf, .clipboard, 40)) orelse return error.ClipboardTimeout;
    defer alloc.free(clip.payload);
    try std.testing.expect(clip.payload.len > 0);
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
        .linux => return error.NoCwd,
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



test "encodeMouse preserves modifiers on X10/UTF8 release" {
    const a = std.testing.allocator;
    const g = try vt.Grid.init(a, 80, 24);
    defer g.deinit();
    g.mouse_mode = vt.mouse_button;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    try encodeMouse(&out, a, g, .{ .kind = protocol.MouseKind.release, .button = 0, .x = 0, .y = 0, .mods = protocol.MouseMods.ctrl | protocol.MouseMods.shift });
    try std.testing.expectEqual(@as(u8, 3 + 4 + 16 + 32), out.items[3]);
    out.clearRetainingCapacity();
    g.mouse_mode = vt.mouse_button | vt.mouse_utf8;
    try encodeMouse(&out, a, g, .{ .kind = protocol.MouseKind.release, .button = 0, .x = 0, .y = 0, .mods = protocol.MouseMods.alt });
    try std.testing.expectEqual(@as(u8, 3 + 8 + 32), out.items[3]);
    out.clearRetainingCapacity();
    g.mouse_mode = vt.mouse_button | vt.mouse_urxvt;
    try encodeMouse(&out, a, g, .{ .kind = protocol.MouseKind.press, .button = 0, .x = 9, .y = 4, .mods = 0 });
    try std.testing.expectEqualStrings("\x1b[32;10;5M", out.items);
}

test "searchPane wraps forward and backward" {
    const a = std.testing.allocator;
    const g = try vt.Grid.init(a, 10, 3);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("first\r\nneedle\r\nlast", &resp);

    const fwd = searchPane(g, "needle", .{ .line = 2, .col = 0 }, true, false).?;
    try std.testing.expectEqual(@as(usize, 1), fwd.line);
    try std.testing.expectEqual(@as(usize, 0), fwd.col);

    const rev = searchPane(g, "needle", .{ .line = 0, .col = 0 }, false, false).?;
    try std.testing.expectEqual(@as(usize, 1), rev.line);
    try std.testing.expectEqual(@as(usize, 0), rev.col);
}

test "wordQueryAt extracts the word under the cursor" {
    const a = std.testing.allocator;
    const g = try vt.Grid.init(a, 20, 2);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("foo bar_baz", &resp);
    const q = wordQueryAt(g, 0, .{ .line = 0, .col = 5 }, a).?;
    defer a.free(q);
    try std.testing.expectEqualStrings("bar_baz", q);
    try std.testing.expect(wordQueryAt(g, 0, .{ .line = 0, .col = 3 }, a) == null); // space
}

test "bracketMatch finds the matching bracket" {
    const a = std.testing.allocator;
    const g = try vt.Grid.init(a, 20, 3);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("a (b [c] d) e\r\n{f\r\ng}", &resp);
    // "a (b [c] d) e"
    try std.testing.expectEqual(Pos{ .line = 0, .col = 10 }, bracketMatch(g, .{ .line = 0, .col = 2 }).?); // ( -> )
    try std.testing.expectEqual(Pos{ .line = 0, .col = 7 }, bracketMatch(g, .{ .line = 0, .col = 5 }).?); // [ -> ]
    try std.testing.expectEqual(Pos{ .line = 0, .col = 2 }, bracketMatch(g, .{ .line = 0, .col = 10 }).?); // ) -> (
    try std.testing.expectEqual(Pos{ .line = 2, .col = 1 }, bracketMatch(g, .{ .line = 1, .col = 0 }).?); // { -> } across lines
    try std.testing.expect(bracketMatch(g, .{ .line = 0, .col = 0 }) == null); // no bracket
}

test "searchPane honors case sensitivity" {
    const a = std.testing.allocator;
    const g = try vt.Grid.init(a, 10, 2);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("Abc", &resp);
    try std.testing.expect(searchPane(g, "abc", .{ .line = 0, .col = 0 }, true, false) != null);
    try std.testing.expect(searchPane(g, "abc", .{ .line = 0, .col = 0 }, true, true) == null);
    try std.testing.expect(searchPane(g, "Abc", .{ .line = 0, .col = 0 }, true, true) != null);
}

test "searchPane single match wraps to itself" {
    const a = std.testing.allocator;
    const g = try vt.Grid.init(a, 10, 2);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("abc\r\nzzz", &resp);

    const hit = searchPane(g, "abc", .{ .line = 0, .col = 0 }, true, false).?;
    try std.testing.expectEqual(@as(usize, 0), hit.line);
    try std.testing.expectEqual(@as(usize, 0), hit.col);
}

test "decodeQuery lowercases UTF-8 query" {
    var buf: [256]u21 = undefined;
    const n = decodeQuery("AbC", &buf, false);
    try std.testing.expectEqual(@as(usize, 3), n);
    try std.testing.expectEqual(@as(u21, 'a'), buf[0]);
    try std.testing.expectEqual(@as(u21, 'b'), buf[1]);
    try std.testing.expectEqual(@as(u21, 'c'), buf[2]);
}

test "matchAt aligns wide-char lead only" {
    const a = std.testing.allocator;
    const g = try vt.Grid.init(a, 6, 1);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("A\u{4E00}B", &resp);

    const q = [_]u21{0x4E00};
    try std.testing.expect(matchAt(g, 0, 1, &q, false));
    try std.testing.expect(!matchAt(g, 0, 2, &q, false)); // continuation half
    try std.testing.expect(!matchAt(g, 0, 0, &q, false));
}

test "selectionRect clamps and honors linewise" {
    const a = std.testing.allocator;
    const g = try vt.Grid.init(a, 4, 3);
    defer g.deinit();

    const r = selectionRect(g, .{ .line = 1, .col = 2 }, .{ .line = 0, .col = 1 }, 0, false);
    try std.testing.expectEqual(@as(usize, 1), r.x0);
    try std.testing.expectEqual(@as(usize, 2), r.x1);
    try std.testing.expectEqual(@as(usize, 0), r.y0);
    try std.testing.expectEqual(@as(usize, 1), r.y1);

    const l = selectionRect(g, .{ .line = 1, .col = 2 }, .{ .line = 0, .col = 1 }, 0, true);
    try std.testing.expectEqual(@as(usize, 0), l.x0);
    try std.testing.expectEqual(@as(usize, 3), l.x1);

    const clamped = selectionRect(g, .{ .line = 0, .col = 9 }, .{ .line = 9, .col = 9 }, 0, false);
    try std.testing.expectEqual(@as(usize, 3), clamped.x1);
    try std.testing.expectEqual(@as(usize, 2), clamped.y1);
}

test "viewportPos and initialCopyCursor clamp" {
    const a = std.testing.allocator;
    const g = try vt.Grid.init(a, 4, 3);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);

    const vp = viewportPos(g, .{ .line = 9, .col = 9 }, 0);
    try std.testing.expectEqual(@as(usize, 2), vp.row);
    try std.testing.expectEqual(@as(usize, 3), vp.col);

    try g.feed("\x1b[2;3H", &resp);
    const cur = initialCopyCursor(g);
    try std.testing.expectEqual(@as(usize, 1), cur.line);
    try std.testing.expectEqual(@as(usize, 2), cur.col);
}

test "countMatches counts across history and grid case-insensitively" {
    const a = std.testing.allocator;
    const g = try vt.Grid.init(a, 6, 2);
    defer g.deinit();
    try g.enableHistory();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("a\r\nA\r\na", &resp);
    try std.testing.expectEqual(@as(u16, 3), countMatches(g, "a", false));
    try std.testing.expectEqual(@as(u16, 0), countMatches(g, "zz", false));
}

test "restore skips duplicate pane ids from corrupt state" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pbuf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const plen = try tmp.dir.realPath(std.testing.io, &pbuf);
    const state_path = try std.fmt.allocPrint(aa, "{s}/state.bin", .{pbuf[0..plen]});

    var tree_buf = std.ArrayList(u8).empty;
    defer tree_buf.deinit(aa);
    const tree = try layout.Node.leaf(aa, 1);
    try layout.encode(tree, &tree_buf, aa);

    var panes = [_]state_mod.Pane{
        .{ .id = 1, .grid_cols = 20, .grid_rows = 5, .cwd = "", .hist_cols = 0, .hist_cells = &.{} },
        .{ .id = 1, .grid_cols = 20, .grid_rows = 5, .cwd = "", .hist_cols = 0, .hist_cells = &.{} },
    };
    const win = state_mod.Window{ .zoomed = false, .active_pane = 1, .tree = tree_buf.items, .panes = &panes, .name = "" };
    const wins = [_]state_mod.Window{win};
    const sess = state_mod.Session{ .name = "dup", .cols = 20, .rows = 5, .active_win = 0, .windows = &wins };
    const sessions = [_]state_mod.Session{sess};
    const bytes = try state_mod.encode(aa, .{ .sessions = &sessions });
    try state_mod.save(std.testing.io, state_path, bytes);

    var s = Server{ .alloc = aa, .shell = "/bin/sh", .state_path = state_path, .io = std.testing.io };
    s.restoreState();
    defer while (s.panes.items.len > 0) s.discardPane(s.panes.items[0]);
    try std.testing.expectEqual(@as(usize, 1), s.panes.items.len);
    try std.testing.expectEqual(@as(usize, 1), s.sessions.items.len);
}

test "restore clamps out-of-range active window and pane" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pbuf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const plen = try tmp.dir.realPath(std.testing.io, &pbuf);
    const state_path = try std.fmt.allocPrint(aa, "{s}/state.bin", .{pbuf[0..plen]});

    var tree_buf = std.ArrayList(u8).empty;
    defer tree_buf.deinit(aa);
    const tree = try layout.Node.leaf(aa, 5);
    try layout.encode(tree, &tree_buf, aa);

    var panes = [_]state_mod.Pane{
        .{ .id = 5, .grid_cols = 20, .grid_rows = 5, .cwd = "", .hist_cols = 0, .hist_cells = &.{} },
    };
    const win = state_mod.Window{ .zoomed = false, .active_pane = 999, .tree = tree_buf.items, .panes = &panes, .name = "" };
    const wins = [_]state_mod.Window{win};
    const sess = state_mod.Session{ .name = "clamp", .cols = 20, .rows = 5, .active_win = 9, .windows = &wins };
    const sessions = [_]state_mod.Session{sess};
    const bytes = try state_mod.encode(aa, .{ .sessions = &sessions });
    try state_mod.save(std.testing.io, state_path, bytes);

    var s = Server{ .alloc = aa, .shell = "/bin/sh", .state_path = state_path, .io = std.testing.io };
    s.restoreState();
    defer while (s.panes.items.len > 0) s.discardPane(s.panes.items[0]);
    try std.testing.expectEqual(@as(usize, 1), s.sessions.items.len);
    const restored = s.sessions.items[0];
    try std.testing.expectEqual(@as(usize, 0), restored.active_win);
    try std.testing.expectEqual(@as(u32, 5), restored.windows.items[0].active_pane);
}

test "restore restores visible grid cells and cursor" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pbuf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const plen = try tmp.dir.realPath(std.testing.io, &pbuf);
    const state_path = try std.fmt.allocPrint(aa, "{s}/state.bin", .{pbuf[0..plen]});

    var tree_buf = std.ArrayList(u8).empty;
    defer tree_buf.deinit(aa);
    const tree = try layout.Node.leaf(aa, 9);
    try layout.encode(tree, &tree_buf, aa);

    var grid_cells: [20 * 5]state_mod.Cell = [_]state_mod.Cell{.{ .cp = ' ', .fg = vt.default_color, .bg = vt.default_color, .ul = vt.default_color, .attrs = 0, .ul_style = 0 }} ** (20 * 5);
    grid_cells[0] = .{ .cp = 'H', .fg = vt.default_color, .bg = vt.default_color, .ul = vt.default_color, .attrs = 0, .ul_style = 0 };
    grid_cells[1] = .{ .cp = 'I', .fg = vt.default_color, .bg = vt.default_color, .ul = vt.default_color, .attrs = 0, .ul_style = 0 };
    var panes = [_]state_mod.Pane{
        .{ .id = 9, .grid_cols = 20, .grid_rows = 5, .cwd = "", .hist_cols = 0, .hist_cells = &.{}, .grid_cells = &grid_cells, .cursor_x = 2, .cursor_y = 0 },
    };
    const win = state_mod.Window{ .zoomed = false, .active_pane = 9, .tree = tree_buf.items, .panes = &panes, .name = "" };
    const wins = [_]state_mod.Window{win};
    const sess = state_mod.Session{ .name = "vis", .cols = 20, .rows = 5, .active_win = 0, .windows = &wins };
    const sessions = [_]state_mod.Session{sess};
    const bytes = try state_mod.encode(aa, .{ .sessions = &sessions });
    try state_mod.save(std.testing.io, state_path, bytes);

    var s = Server{ .alloc = aa, .shell = "/bin/sh", .state_path = state_path, .io = std.testing.io };
    s.restoreState();
    defer while (s.panes.items.len > 0) s.discardPane(s.panes.items[0]);
    try std.testing.expectEqual(@as(usize, 1), s.panes.items.len);
    const p = s.panes.items[0];
    try std.testing.expectEqual(@as(u21, 'H'), p.grid.cellAt(0, 0).cp);
    try std.testing.expectEqual(@as(u21, 'I'), p.grid.cellAt(1, 0).cp);
    try std.testing.expectEqual(@as(usize, 2), p.grid.cx);
    try std.testing.expectEqual(@as(usize, 0), p.grid.cy);
}

test "restore preserves zoomed window layout" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pbuf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const plen = try tmp.dir.realPath(std.testing.io, &pbuf);
    const state_path = try std.fmt.allocPrint(aa, "{s}/state.bin", .{pbuf[0..plen]});

    var tree_buf = std.ArrayList(u8).empty;
    defer tree_buf.deinit(aa);
    const t1 = try layout.Node.leaf(aa, 5);
    const t2 = try layout.Node.leaf(aa, 6);
    const tree = try aa.create(layout.Node);
    tree.* = .{ .kind = .{ .split = .{ .vertical = true, .left = t1, .right = t2 } } };
    try layout.encode(tree, &tree_buf, aa);

    var panes = [_]state_mod.Pane{
        .{ .id = 5, .grid_cols = 10, .grid_rows = 5, .cwd = "", .hist_cols = 0, .hist_cells = &.{} },
        .{ .id = 6, .grid_cols = 10, .grid_rows = 5, .cwd = "", .hist_cols = 0, .hist_cells = &.{} },
    };
    const win = state_mod.Window{ .zoomed = true, .active_pane = 5, .tree = tree_buf.items, .panes = &panes, .name = "" };
    const wins = [_]state_mod.Window{win};
    const sess = state_mod.Session{ .name = "zoomed", .cols = 20, .rows = 5, .active_win = 0, .windows = &wins };
    const sessions = [_]state_mod.Session{sess};
    const bytes = try state_mod.encode(aa, .{ .sessions = &sessions });
    try state_mod.save(std.testing.io, state_path, bytes);

    var s = Server{ .alloc = aa, .shell = "/bin/sh", .state_path = state_path, .io = std.testing.io };
    s.restoreState();
    defer while (s.panes.items.len > 0) s.discardPane(s.panes.items[0]);
    try std.testing.expectEqual(@as(usize, 1), s.sessions.items.len);
    const restored = s.sessions.items[0];
    const rw = restored.windows.items[0];
    try std.testing.expect(rw.zoomed);
    try std.testing.expectEqual(@as(u32, 5), rw.active_pane);
    var placed = try s.placedFor(restored);
    defer placed.deinit(aa);
    try std.testing.expectEqual(@as(usize, 1), placed.items.len);
    try std.testing.expectEqual(@as(u32, 5), placed.items[0].id);
    try std.testing.expectEqual(@as(u16, 20), placed.items[0].rect.w);
    try std.testing.expectEqual(@as(u16, 5), placed.items[0].rect.h);
}

test "runHook runs long command without truncation" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pbuf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const plen = try tmp.dir.realPath(std.testing.io, &pbuf);
    const out_path = try std.fmt.allocPrint(a, "{s}/out.txt", .{pbuf[0..plen]});
    defer a.free(out_path);

    var long_cmd = std.ArrayList(u8).empty;
    defer long_cmd.deinit(a);
    try long_cmd.appendSlice(a, "printf '%s' '");
    while (long_cmd.items.len < 320) try long_cmd.append(a, 'A');
    try long_cmd.appendSlice(a, "' > ");
    try long_cmd.appendSlice(a, out_path);

    var s = Server{ .alloc = a, .shell = "/bin/sh", .io = std.testing.io };
    s.runHook(long_cmd.items, .{ .kind = "test" });

    var i: usize = 0;
    while (i < 100) : (i += 1) {
        pty.sleepMs(20);
        const bytes = std.Io.Dir.cwd().readFileAlloc(std.testing.io, out_path, a, .limited(1024)) catch continue;
        defer a.free(bytes);
        if (bytes.len >= 300) {
            try std.testing.expect(bytes.len > 256);
            return;
        }
    }
    return error.TestUnexpectedResult;
}

test "restore handles pane id 0 and avoids collision" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pbuf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const plen = try tmp.dir.realPath(std.testing.io, &pbuf);
    const state_path = try std.fmt.allocPrint(aa, "{s}/state.bin", .{pbuf[0..plen]});

    var tree_buf = std.ArrayList(u8).empty;
    defer tree_buf.deinit(aa);
    const tree = try layout.Node.leaf(aa, 0);
    try layout.encode(tree, &tree_buf, aa);

    var panes = [_]state_mod.Pane{
        .{ .id = 0, .grid_cols = 20, .grid_rows = 5, .cwd = "", .hist_cols = 0, .hist_cells = &.{} },
    };
    const win = state_mod.Window{ .zoomed = false, .active_pane = 0, .tree = tree_buf.items, .panes = &panes, .name = "" };
    const wins = [_]state_mod.Window{win};
    const sess = state_mod.Session{ .name = "zero", .cols = 20, .rows = 5, .active_win = 0, .windows = &wins };
    const sessions = [_]state_mod.Session{sess};
    const bytes = try state_mod.encode(aa, .{ .sessions = &sessions });
    try state_mod.save(std.testing.io, state_path, bytes);

    var s = Server{ .alloc = aa, .shell = "/bin/sh", .state_path = state_path, .io = std.testing.io };
    s.restoreState();
    defer while (s.panes.items.len > 0) s.discardPane(s.panes.items[0]);
    try std.testing.expectEqual(@as(usize, 1), s.panes.items.len);
    try std.testing.expectEqual(@as(u32, 0), s.panes.items[0].id);
    try std.testing.expect(s.next_pane >= 1);
}

test "restore falls back when layout references missing panes" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pbuf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const plen = try tmp.dir.realPath(std.testing.io, &pbuf);
    const state_path = try std.fmt.allocPrint(aa, "{s}/state.bin", .{pbuf[0..plen]});

    var tree_buf = std.ArrayList(u8).empty;
    defer tree_buf.deinit(aa);
    const t1 = try layout.Node.leaf(aa, 1);
    const t2 = try layout.Node.leaf(aa, 99);
    const tree = try aa.create(layout.Node);
    tree.* = .{ .kind = .{ .split = .{ .vertical = true, .left = t1, .right = t2 } } };
    try layout.encode(tree, &tree_buf, aa);

    var panes = [_]state_mod.Pane{
        .{ .id = 1, .grid_cols = 20, .grid_rows = 5, .cwd = "", .hist_cols = 0, .hist_cells = &.{} },
    };
    const win = state_mod.Window{ .zoomed = false, .active_pane = 99, .tree = tree_buf.items, .panes = &panes, .name = "" };
    const wins = [_]state_mod.Window{win};
    const sess = state_mod.Session{ .name = "hole", .cols = 20, .rows = 5, .active_win = 0, .windows = &wins };
    const sessions = [_]state_mod.Session{sess};
    const bytes = try state_mod.encode(aa, .{ .sessions = &sessions });
    try state_mod.save(std.testing.io, state_path, bytes);

    var s = Server{ .alloc = aa, .shell = "/bin/sh", .state_path = state_path, .io = std.testing.io };
    s.restoreState();
    defer while (s.panes.items.len > 0) s.discardPane(s.panes.items[0]);
    try std.testing.expectEqual(@as(usize, 1), s.sessions.items.len);
    const rw = s.sessions.items[0].windows.items[0];
    var ids = std.ArrayList(u32).empty;
    defer ids.deinit(aa);
    try layout.collectIds(rw.tree, &ids, aa);
    try std.testing.expectEqual(@as(usize, 1), ids.items.len);
    try std.testing.expectEqual(@as(u32, 1), ids.items[0]);
    try std.testing.expectEqual(@as(u32, 1), rw.active_pane);
}

test "integration: server start and restart cycle works on custom socket path" {
    const alloc = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/tmp/climux-it-custom-{d}.sock", .{pty.myPid()}) catch unreachable;
    var pid = try spawnTestServer(path);
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);

    const fd = try connectRetry(path);
    defer pty.closeFd(fd);
    try sendHello(alloc, fd, "s", 80, 24);
    const snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);

    killServerChild(pid);
    pty.sleepMs(100);
    pid = try spawnTestServer(path);
    defer killServerChild(pid);

    const fd2 = try connectRetry(path);
    defer pty.closeFd(fd2);
    var buf2 = std.ArrayList(u8).empty;
    defer buf2.deinit(alloc);
    try sendHello(alloc, fd2, "s2", 80, 24);
    const snap2 = (try waitSnapshot(alloc, fd2, &buf2, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap2);
}

test "expandDisplay honors base_index for window_index" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();

    const tree = try layout.Node.leaf(aa, 1);
    const win = try aa.create(Window);
    win.* = .{ .tree = tree, .active_pane = 1 };
    const sess = try aa.create(Session);
    sess.* = .{ .name = try aa.dupe(u8, "x") };
    try sess.windows.append(aa, win);

    var s = Server{ .alloc = aa, .shell = "/bin/sh", .base_index = 1 };
    var out = std.ArrayList(u8).empty;
    defer out.deinit(aa);
    try s.expandDisplay(sess, "#{window_index}", &out);
    try std.testing.expectEqualStrings("1", out.items);

    out.clearRetainingCapacity();
    s.base_index = 0;
    try s.expandDisplay(sess, "#{window_index}", &out);
    try std.testing.expectEqualStrings("0", out.items);
}

test "recomputeSize is the smallest attached client and survives full detach" {
    const a = std.testing.allocator;
    var srv = Server{ .alloc = a, .shell = "/bin/sh" };
    defer srv.clients.deinit(a);
    var sess = Session{ .name = @constCast("s") };
    var c1 = Client{ .fd = -1, .session_name = @constCast("s"), .attached = true, .cols = 100, .rows = 40 };
    var c2 = Client{ .fd = -2, .session_name = @constCast("s"), .attached = true, .cols = 80, .rows = 50 };
    var other = Client{ .fd = -3, .session_name = @constCast("other"), .attached = true, .cols = 10, .rows = 5 };
    try srv.clients.append(a, &c1);
    try srv.clients.append(a, &c2);
    try srv.clients.append(a, &other);
    srv.recomputeSize(&sess);
    try std.testing.expectEqual(@as(u16, 80), sess.cols);
    try std.testing.expectEqual(@as(u16, 40), sess.rows);
    // the last detach keeps the size instead of shrinking to zero
    c1.attached = false;
    c2.attached = false;
    srv.recomputeSize(&sess);
    try std.testing.expectEqual(@as(u16, 80), sess.cols);
    try std.testing.expectEqual(@as(u16, 40), sess.rows);
    // a reattached client resizes again
    c1.attached = true;
    srv.recomputeSize(&sess);
    try std.testing.expectEqual(@as(u16, 100), sess.cols);
    try std.testing.expectEqual(@as(u16, 40), sess.rows);
}


test "integration: attach env overrides and unsets allowlisted vars in new pane" {
    const alloc = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/tmp/climux-it-env1-{d}.sock", .{pty.myPid()}) catch unreachable;
    const pid = try spawnTestServerWithEnv(path, &.{});
    defer killServerChild(pid);
    const fd = try connectRetry(path);
    defer pty.closeFd(fd);
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);
    try sendHelloEnv(alloc, fd, "env1", 80, 24, "DISPLAY=:0.0\x00XDG_SESSION_TYPE=x11\x00");
    const snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);
    try sendTag(alloc, fd, .input, "printf 'D=%s W=%s X=%s M=%s\\n' \"$DISPLAY\" \"${WAYLAND_DISPLAY-UNSET}\" \"$XDG_SESSION_TYPE\" \"$CLIMUX_TEST_MARKER\"\n");
    try expectPaneOutput(alloc, fd, &buf, "D=:0.0 W=UNSET X=x11 M=keep");
}

test "integration: env config override survives new window, old-style hello, and respawn" {
    const alloc = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/tmp/climux-it-env2-{d}.sock", .{pty.myPid()}) catch unreachable;
    const extra_env = [_]pty.EnvEntry{.{ .name = "XDG_SESSION_TYPE", .value = "from-config" }};
    const pid = try spawnTestServerWithEnv(path, &extra_env);
    defer killServerChild(pid);
    const fd = try connectRetry(path);
    defer pty.closeFd(fd);
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);
    const probe = "printf 'D=%s W=%s X=%s M=%s\\n' \"$DISPLAY\" \"${WAYLAND_DISPLAY-UNSET}\" \"$XDG_SESSION_TYPE\" \"$CLIMUX_TEST_MARKER\"\n";
    try sendHelloEnv(alloc, fd, "env2", 80, 24, "DISPLAY=:0.0\x00XDG_SESSION_TYPE=x11\x00");
    const snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);
    try sendTag(alloc, fd, .input, probe);
    try expectPaneOutput(alloc, fd, &buf, "D=:0.0 W=UNSET X=from-config M=keep");
    try sendAction(alloc, fd, .new_window);
    const snap_w = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap_w);
    try sendTag(alloc, fd, .input, probe);
    try expectPaneOutput(alloc, fd, &buf, "D=:0.0 W=UNSET X=from-config M=keep");
    const fd2 = try connectRetry(path);
    defer pty.closeFd(fd2);
    var buf2 = std.ArrayList(u8).empty;
    defer buf2.deinit(alloc);
    try sendHelloEnv(alloc, fd2, "env2", 80, 24, "DISPLAY=:2.2\x00");
    const snap2 = (try waitSnapshot(alloc, fd2, &buf2, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap2);
    const fd3 = try connectRetry(path);
    defer pty.closeFd(fd3);
    var buf3 = std.ArrayList(u8).empty;
    defer buf3.deinit(alloc);
    try sendHello(alloc, fd3, "env2", 80, 24);
    const snap3 = (try waitSnapshot(alloc, fd3, &buf3, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap3);
    drainFrames(alloc, fd, &buf);
    try sendAction(alloc, fd, .respawn_pane);
    const snap_r = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap_r);
    try sendTag(alloc, fd, .input, probe);
    try expectPaneOutput(alloc, fd, &buf, "D=:2.2 W=UNSET X=from-config M=keep");
}

test "integration: bad hello env is answered then closed" {
    const alloc = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/tmp/climux-it-badenv-{d}.sock", .{pty.myPid()}) catch unreachable;
    const pid = try spawnTestServer(path);
    defer killServerChild(pid);
    const fd = try connectRetry(path);
    defer pty.closeFd(fd);
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);
    const good = try protocol.helloPayload(alloc, .{ .mode = .attach, .cmd = .none, .cols = 80, .rows = 24, .name = "enx", .env = "DISPLAY=:0.0\x00" });
    defer alloc.free(good);
    const bad = try alloc.dupe(u8, good);
    defer alloc.free(bad);
    const start = std.mem.indexOf(u8, bad, "DISPLAY=") orelse unreachable;
    bad[start + 6] = 'X'; // DISPLAX=:0.0 is not allowlisted
    try sendTag(alloc, fd, .hello, bad);
    const err = (try waitFrameTag(alloc, fd, &buf, .err, 40)) orelse return error.ErrTimeout;
    defer alloc.free(err.payload);
    try std.testing.expectError(error.Closed, readFrameTimeout(fd, &buf, alloc, 1000));
}
fn sendHelloFlags(alloc: std.mem.Allocator, fd: i32, name: []const u8, cols: u16, rows: u16, detach_others: bool, readonly: bool) !void {
    const hp = try protocol.helloPayload(alloc, .{
        .mode = .attach,
        .cmd = .none,
        .cols = cols,
        .rows = rows,
        .name = name,
        .detach_others = detach_others,
        .readonly = readonly,
    });
    defer alloc.free(hp);
    try sendTag(alloc, fd, .hello, hp);
}

fn sendActionPayload(alloc: std.mem.Allocator, fd: i32, act: protocol.Action, payload: []const u8) !void {
    var b = std.ArrayList(u8).empty;
    defer b.deinit(alloc);
    try b.append(alloc, @intFromEnum(act));
    try b.appendSlice(alloc, payload);
    try sendTag(alloc, fd, .action, b.items);
}


test "pty probeSocket classifies missing stale and live" {
    var path_buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "/tmp/climux-probe-{d}.sock", .{pty.myPid()});
    pty.unlinkPath(path);
    defer pty.unlinkPath(path);

    try std.testing.expectEqual(pty.SocketState.missing, pty.probeSocket(path));

    const lfd = try pty.listenUnix(path);
    try std.testing.expectEqual(pty.SocketState.live, pty.probeSocket(path));
    pty.closeFd(lfd);
    // listener closed but socket file remains: stale.
    try std.testing.expectEqual(pty.SocketState.stale, pty.probeSocket(path));
}

test "server startup replaces stale socket and keeps live socket safe" {
    const alloc = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "/tmp/climux-stale-{d}.sock", .{pty.myPid()});
    pty.unlinkPath(path);
    defer pty.unlinkPath(path);

    // Create stale socket file.
    const stale_fd = try pty.listenUnix(path);
    pty.closeFd(stale_fd);
    try std.testing.expectEqual(pty.SocketState.stale, pty.probeSocket(path));

    const pid = try spawnTestServer(path);
    defer killServerChild(pid);
    const fd = try connectRetry(path);
    defer pty.closeFd(fd);
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);
    try sendHello(alloc, fd, "s1", 80, 24);
    const snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap);

    // Live socket must not be clobbered by a second server startup.
    try std.testing.expectEqual(pty.SocketState.live, pty.probeSocket(path));
    const pid2 = try spawnTestServer(path);
    // Second server should fail fast because socket is live.
    _ = waitChildExit(pid2, 80);
    const fd2 = try connectRetry(path);
    defer pty.closeFd(fd2);
    try sendHello(alloc, fd2, "s1", 80, 24);
    const snap2 = (try waitSnapshot(alloc, fd2, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, snap2);
}

test "duplicate session attach shares same session" {
    const alloc = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "/tmp/climux-dup-{d}.sock", .{pty.myPid()});
    const pid = try spawnTestServer(path);
    defer killServerChild(pid);

    const fd1 = try connectRetry(path);
    defer pty.closeFd(fd1);
    const fd2 = try connectRetry(path);
    defer pty.closeFd(fd2);
    var b1 = std.ArrayList(u8).empty;
    defer b1.deinit(alloc);
    var b2 = std.ArrayList(u8).empty;
    defer b2.deinit(alloc);
    try sendHello(alloc, fd1, "same", 100, 30);
    const s1 = (try waitSnapshot(alloc, fd1, &b1, 1)) orelse return error.SnapshotTimeout;
    defer freeSnapshot(alloc, s1);
    try sendHello(alloc, fd2, "same", 100, 30);
    const s2 = (try waitSnapshot(alloc, fd2, &b2, 1)) orelse return error.SnapshotTimeout;
    defer freeSnapshot(alloc, s2);
    try std.testing.expect(std.mem.eql(u8, s1.name, "same"));
    try std.testing.expect(std.mem.eql(u8, s2.name, "same"));
    // Same session: window/pane identity should match.
    try std.testing.expectEqual(s1.panes.len, s2.panes.len);
    try std.testing.expect(s1.panes.len > 0);
    try std.testing.expectEqual(s1.panes[0].id, s2.panes[0].id);

    // Rename session from fd2, fd1 should observe it.
    try sendActionPayload(alloc, fd2, .rename_session, "renamed");
    var saw: bool = false;
    var seen: usize = 0;
    while (seen < 80) : (seen += 1) {
        const fr = (try readFrameTimeout(fd1, &b1, alloc, 1000)) orelse break;
        defer if (fr.payload.len > 0) alloc.free(fr.payload);
        if (fr.tag != .snapshot) continue;
        const snap = try protocol.parseSnapshot(alloc, fr.payload);
        defer freeSnapshotRaw(alloc, snap);
        if (std.mem.eql(u8, snap.name, "renamed")) {
            saw = true;
            break;
        }
    }
    try std.testing.expect(saw);
}

test "dead pane gets dead state after shell exit with remain-on-exit" {
    const alloc = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "/tmp/climux-dead-{d}.sock", .{pty.myPid()});
    const pid = try spawnTestServer(path);
    defer killServerChild(pid);
    const fd = try connectRetry(path);
    defer pty.closeFd(fd);
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);
    try sendHello(alloc, fd, "dead1", 80, 24);
    const s0 = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, s0);

    // Enable remain-on-exit then exit the shell.
    try sendAction(alloc, fd, .toggle_remain_on_exit);
    const srem = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, srem);
    try sendTag(alloc, fd, .input, "exit\n");

    var saw_dead: bool = false;
    var seen: usize = 0;
    while (seen < 160) : (seen += 1) {
        const fr = (try readFrameTimeout(fd, &buf, alloc, 1000)) orelse break;
        defer if (fr.payload.len > 0) alloc.free(fr.payload);
        if (fr.tag != .snapshot) continue;
        const snap = try protocol.parseSnapshot(alloc, fr.payload);
        defer freeSnapshotRaw(alloc, snap);
        if (snap.panes.len > 0 and snap.panes[0].dead) {
            saw_dead = true;
            break;
        }
    }
    try std.testing.expect(saw_dead);
}

test "missing executable shell path does not hang server" {
    // spawnPane itself: missing executable should lead to child _exit(127), parent gets pid.
    // We validate by spawning /nope directly via pty.spawnPane and reaping it.
    const alloc = std.testing.allocator;
    const master = try pty.spawnPane(alloc, "/definitely-missing-climux-shell", 80, 24, null, &.{});
    pty.closeFd(master.fd);

    var status: c_int = 0;
    var ok = false;
    for (0..200) |_| {
        const r = c.waitpid(master.pid, &status, c.W.NOHANG);
        if (r == master.pid) {
            ok = true;
            break;
        }
        if (r < 0) return error.WaitpidFailed;
        pty.sleepMs(10);
    }
    try std.testing.expect(ok);
    const exited = ((status & 0x7f) == 0);
    try std.testing.expect(exited);
    const code: u8 = @intCast((status >> 8) & 0xff);
    try std.testing.expectEqual(@as(u8, 127), code);
}

test "server shutdown on SIGHUP cleans pane children" {
    if (@import("builtin").os.tag != .linux) return;
    const alloc = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "/tmp/climux-hup-{d}.sock", .{pty.myPid()});
    const pid = try spawnTestServer(path);
    defer killServerChild(pid);
    const fd = try connectRetry(path);
    defer pty.closeFd(fd);
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);
    try sendHello(alloc, fd, "hup1", 80, 24);
    const sh = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, sh);
    const child = firstChildPid(pid) orelse return error.NoChild;

    _ = c.kill(pid, std.posix.SIG.HUP);
    try std.testing.expect(waitChildExit(pid, 200));
    try std.testing.expect(waitPidGone(child, 200));
    try std.testing.expectEqual(pty.SocketState.missing, pty.probeSocket(path));
}

test "server shutdown on SIGTERM cleans pane children" {
    if (@import("builtin").os.tag != .linux) return;
    const alloc = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "/tmp/climux-term-{d}.sock", .{pty.myPid()});
    const pid = try spawnTestServer(path);
    defer killServerChild(pid);
    const fd = try connectRetry(path);
    defer pty.closeFd(fd);
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);
    try sendHello(alloc, fd, "term1", 80, 24);
    const st = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, st);
    const child = firstChildPid(pid) orelse return error.NoChild;

    _ = c.kill(pid, std.posix.SIG.TERM);
    try std.testing.expect(waitChildExit(pid, 200));
    try std.testing.expect(waitPidGone(child, 200));
    try std.testing.expectEqual(pty.SocketState.missing, pty.probeSocket(path));
}

test "server shutdown on SIGINT cleans pane children" {
    if (@import("builtin").os.tag != .linux) return;
    const alloc = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "/tmp/climux-int-{d}.sock", .{pty.myPid()});
    const pid = try spawnTestServer(path);
    defer killServerChild(pid);
    const fd = try connectRetry(path);
    defer pty.closeFd(fd);
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);
    try sendHello(alloc, fd, "int1", 80, 24);
    const si = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, si);
    const child = firstChildPid(pid) orelse return error.NoChild;

    _ = c.kill(pid, std.posix.SIG.INT);
    try std.testing.expect(waitChildExit(pid, 200));
    try std.testing.expect(waitPidGone(child, 200));
    try std.testing.expectEqual(pty.SocketState.missing, pty.probeSocket(path));
}

test "attach reattach with one and multiple clients" {
    const alloc = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "/tmp/climux-reattach-{d}.sock", .{pty.myPid()});
    const pid = try spawnTestServer(path);
    defer killServerChild(pid);

    // One client attach/detach/reattach.
    {
        const fd = try connectRetry(path);
        defer pty.closeFd(fd);
        var buf = std.ArrayList(u8).empty;
        defer buf.deinit(alloc);
        try sendHello(alloc, fd, "sess", 100, 30);
        const s = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
        freeSnapshot(alloc, s);
        try sendTag(alloc, fd, .detach, "");
        var closed = false;
        for (0..40) |_| {
            const fr = readFrameTimeout(fd, &buf, alloc, 500) catch |err| {
                if (err == error.Closed) { closed = true; break; } else return err;
            };
            if (fr) |f| {
                alloc.free(f.payload);
            } else break; // timeout
        }
        try std.testing.expect(closed);
    }
    {
        const fd = try connectRetry(path);
        defer pty.closeFd(fd);
        var buf = std.ArrayList(u8).empty;
        defer buf.deinit(alloc);
        try sendHello(alloc, fd, "sess", 100, 30);
        const s = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
        defer freeSnapshot(alloc, s);
        try std.testing.expect(std.mem.eql(u8, s.name, "sess"));
    }

    // Multiple simultaneous clients on same session.
    const a = try connectRetry(path);
    defer pty.closeFd(a);
    const b = try connectRetry(path);
    defer pty.closeFd(b);
    var ba = std.ArrayList(u8).empty;
    defer ba.deinit(alloc);
    var bb = std.ArrayList(u8).empty;
    defer bb.deinit(alloc);
    try sendHello(alloc, a, "sess", 100, 30);
    try sendHello(alloc, b, "sess", 100, 30);
    const sa = (try waitSnapshot(alloc, a, &ba, 1)) orelse return error.SnapshotTimeout;
    defer freeSnapshot(alloc, sa);
    const sb = (try waitSnapshot(alloc, b, &bb, 1)) orelse return error.SnapshotTimeout;
    defer freeSnapshot(alloc, sb);
    try std.testing.expectEqual(sa.panes[0].id, sb.panes[0].id);
}

test "stolen attach detaches other clients and read-only blocks input" {
    const alloc = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "/tmp/climux-stealro-{d}.sock", .{pty.myPid()});
    const pid = try spawnTestServer(path);
    defer killServerChild(pid);

    // Stolen attach (-d).
    const a = try connectRetry(path);
    defer pty.closeFd(a);
    var ba = std.ArrayList(u8).empty;
    defer ba.deinit(alloc);
    try sendHello(alloc, a, "s", 80, 24);
    const sa = (try waitSnapshot(alloc, a, &ba, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, sa);

    const b = try connectRetry(path);
    defer pty.closeFd(b);
    var bb = std.ArrayList(u8).empty;
    defer bb.deinit(alloc);
    try sendHelloFlags(alloc, b, "s", 80, 24, true, false);
    const sb = (try waitSnapshot(alloc, b, &bb, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, sb);
    // a should be closed by detach-others (may receive an exit frame first).
    var closed = false;
    for (0..40) |_| {
        const fr = readFrameTimeout(a, &ba, alloc, 200) catch |err| {
            if (err == error.Closed) { closed = true; break; } else return err;
        };
        if (fr) |f| {
            if (f.payload.len > 0) alloc.free(f.payload);
            continue;
        }
        break;
    }
    // If not observed as Closed yet, a blocking read should fail/EOF.
    if (!closed) {
        closed = if (readFrameTimeout(a, &ba, alloc, 1000)) |fr| blk: {
            if (fr) |f| { if (f.payload.len > 0) alloc.free(f.payload); }
            break :blk false;
        } else |err| err == error.Closed;
    }
    try std.testing.expect(closed);

    // Read-only attach (-r): should receive snapshot but input should not be accepted.
    const ro = try connectRetry(path);
    defer pty.closeFd(ro);
    var bro = std.ArrayList(u8).empty;
    defer bro.deinit(alloc);
    try sendHelloFlags(alloc, ro, "s", 80, 24, false, true);
    const sro = (try waitSnapshot(alloc, ro, &bro, 1)) orelse return error.SnapshotTimeout;
    defer freeSnapshot(alloc, sro);
    // Input from readonly client should be ignored; no crash/disconnect. Send input then an action that readonly cannot do.
    try sendTag(alloc, ro, .input, "echo NOPE\n");
    // readonly action should return err
    try sendAction(alloc, ro, .new_window);
    const errfr = (try waitFrameTag(alloc, ro, &bro, .err, 80)) orelse return error.ErrTimeout;
    alloc.free(errfr.payload);
}

test "concurrent renames do not corrupt session state" {
    const alloc = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "/tmp/climux-rename-{d}.sock", .{pty.myPid()});
    const pid = try spawnTestServer(path);
    defer killServerChild(pid);

    const a = try connectRetry(path);
    defer pty.closeFd(a);
    const b = try connectRetry(path);
    defer pty.closeFd(b);
    var ba = std.ArrayList(u8).empty;
    defer ba.deinit(alloc);
    var bb = std.ArrayList(u8).empty;
    defer bb.deinit(alloc);
    try sendHello(alloc, a, "r1", 100, 30);
    try sendHello(alloc, b, "r1", 100, 30);
    const sa = (try waitSnapshot(alloc, a, &ba, 1)) orelse return error.SnapshotTimeout;
    defer freeSnapshot(alloc, sa);
    const sb = (try waitSnapshot(alloc, b, &bb, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, sb);

    // Renames from attached clients (in-session actions) and command hello.
    var rw_payload = std.ArrayList(u8).empty;
    defer rw_payload.deinit(alloc);
    var widx: [2]u8 = undefined;
    std.mem.writeInt(u16, &widx, 0, .little);
    try rw_payload.appendSlice(alloc, &widx);
    try rw_payload.appendSlice(alloc, "win-a");
    try sendActionPayload(alloc, a, .rename_window, rw_payload.items);
    // rename_pane is a one-shot command hello (targets session name, title in dir).
    {
        const cfd = try connectRetry(path);
        defer pty.closeFd(cfd);
        var cbuf = std.ArrayList(u8).empty;
        defer cbuf.deinit(alloc);
        const hp = try protocol.helloPayload(alloc, .{ .mode = .command, .cmd = .rename_pane, .cols = 80, .rows = 24, .name = "r1", .dir = "pane-b" });
        defer alloc.free(hp);
        try sendTag(alloc, cfd, .hello, hp);
        const res = (try waitFrameTag(alloc, cfd, &cbuf, .result, 80)) orelse return error.ErrTimeout;
        alloc.free(res.payload);
    }
    try sendActionPayload(alloc, b, .rename_session, "sess-z");

    var saw_name = false;
    var saw_win = false;
    var saw_pane = false;
    var seen: usize = 0;
    while (seen < 240 and !(saw_name and saw_win and saw_pane)) : (seen += 1) {
        // Drain a (non-blocking) so server sendAll() to an unread client never blocks progress.
        while (true) {
            const fa = readFrameTimeout(a, &ba, alloc, 0) catch break;
            const f = fa orelse break;
            if (f.payload.len > 0) alloc.free(f.payload);
        }
        const fr = readFrameTimeout(b, &bb, alloc, 100) catch |err| switch (err) {
            error.Closed => break,
            else => return err,
        };
        const f = fr orelse continue;
        defer if (f.payload.len > 0) alloc.free(f.payload);
        if (f.tag != .snapshot) continue;
        const snap = try protocol.parseSnapshot(alloc, f.payload);
        defer freeSnapshotRaw(alloc, snap);
        if (std.mem.eql(u8, snap.name, "sess-z")) saw_name = true;
        if (snap.window_names.len > 0 and std.mem.eql(u8, snap.window_names[0], "win-a")) saw_win = true;
        if (snap.panes.len > 0 and std.mem.eql(u8, snap.panes[0].title, "pane-b")) saw_pane = true;
    }
    try std.testing.expect(saw_name);
    try std.testing.expect(saw_win);
    try std.testing.expect(saw_pane);
}

test "end-to-end smoke create attach detach reattach kill restart" {
    const alloc = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "/tmp/climux-smoke-{d}.sock", .{pty.myPid()});
    var pid = try spawnTestServer(path);
    defer killServerChild(pid);

    // create + attach
    var pane_id: u32 = 0;
    {
        const fd = try connectRetry(path);
        defer pty.closeFd(fd);
        var buf = std.ArrayList(u8).empty;
        defer buf.deinit(alloc);
        try sendHello(alloc, fd, "smoke", 80, 24);
        const s = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
        defer freeSnapshot(alloc, s);
        try std.testing.expect(s.panes.len > 0);
        pane_id = s.panes[0].id;
        // detach
        try sendTag(alloc, fd, .detach, "");
        var closed = false;
        for (0..40) |_| {
            const fr = readFrameTimeout(fd, &buf, alloc, 500) catch |err| {
                if (err == error.Closed) { closed = true; break; } else return err;
            };
            if (fr) |f| {
                alloc.free(f.payload);
            } else break;
        }
        try std.testing.expect(closed);
    }
    // reattach
    {
        const fd = try connectRetry(path);
        defer pty.closeFd(fd);
        var buf = std.ArrayList(u8).empty;
        defer buf.deinit(alloc);
        try sendHello(alloc, fd, "smoke", 80, 24);
        const s = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
        defer freeSnapshot(alloc, s);
        try std.testing.expectEqual(pane_id, s.panes[0].id);
        // kill session via one-shot command client
        const kfd = try connectRetry(path);
        defer pty.closeFd(kfd);
        var kbuf = std.ArrayList(u8).empty;
        defer kbuf.deinit(alloc);
        const kh = try protocol.helloPayload(alloc, .{ .mode = .command, .cmd = .kill_session, .cols = 80, .rows = 24, .name = "smoke" });
        defer alloc.free(kh);
        try sendTag(alloc, kfd, .hello, kh);
        const kres = (try waitFrameTag(alloc, kfd, &kbuf, .result, 80)) orelse return error.ErrTimeout;
        alloc.free(kres.payload);
        // original attached client should be closed when session dies
        var closed2 = false;
        for (0..40) |_| {
            const fr = readFrameTimeout(fd, &buf, alloc, 500) catch |err| {
                if (err == error.Closed) { closed2 = true; break; } else return err;
            };
            if (fr) |f| {
                if (f.payload.len > 0) alloc.free(f.payload);
            } else break;
        }
        try std.testing.expect(closed2);
    }

    // Last session killed: server auto-exits cleanly. Restart and create again.
    try std.testing.expect(waitChildExit(pid, 200));
    try std.testing.expectEqual(pty.SocketState.missing, pty.probeSocket(path));

    pid = try spawnTestServer(path);
    {
        const fd = try connectRetry(path);
        defer pty.closeFd(fd);
        var buf = std.ArrayList(u8).empty;
        defer buf.deinit(alloc);
        try sendHello(alloc, fd, "smoke2", 80, 24);
        const s = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
        defer freeSnapshot(alloc, s);
        try std.testing.expect(std.mem.eql(u8, s.name, "smoke2"));
    }
}

test "server restart smoke" {
    const alloc = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "/tmp/climux-restart-{d}.sock", .{pty.myPid()});
    var pid = try spawnTestServer(path);
    defer { killServerChild(pid); }

    {
        const fd = try connectRetry(path);
        defer pty.closeFd(fd);
        var buf = std.ArrayList(u8).empty;
        defer buf.deinit(alloc);
        try sendHello(alloc, fd, "rs", 80, 24);
        const s = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
        freeSnapshot(alloc, s);
    }

    // kill server
    {
        const fd = try connectRetry(path);
        defer pty.closeFd(fd);
        var buf = std.ArrayList(u8).empty;
        defer buf.deinit(alloc);
        const kh = try protocol.helloPayload(alloc, .{ .mode = .command, .cmd = .kill_server, .cols = 80, .rows = 24, .name = "rs" });
        defer alloc.free(kh);
        try sendTag(alloc, fd, .hello, kh);
        const kres = (try waitFrameTag(alloc, fd, &buf, .result, 80)) orelse return error.ErrTimeout;
        alloc.free(kres.payload);
    }
    try std.testing.expect(waitChildExit(pid, 200));
    try std.testing.expectEqual(pty.SocketState.missing, pty.probeSocket(path));

    // restart server on same path
    pid = try spawnTestServer(path);
    {
        const fd = try connectRetry(path);
        defer pty.closeFd(fd);
        var buf = std.ArrayList(u8).empty;
        defer buf.deinit(alloc);
        try sendHello(alloc, fd, "rs2", 80, 24);
        const s = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
        defer freeSnapshot(alloc, s);
        try std.testing.expect(std.mem.eql(u8, s.name, "rs2"));
    }
}


test "newSession rejects duplicate session names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s = Server{ .alloc = a, .shell = "/bin/sh", .io = std.testing.io };
    _ = try s.newSession("dup", 80, 24, null, null);
    try std.testing.expectError(error.DuplicateSession, s.newSession("dup", 80, 24, null, null));
}

test "newSession allocation failure leaves no leaked session" {
    // Force allocation failure after some allocations by using a failing allocator.
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var s = Server{ .alloc = failing.allocator(), .shell = "/bin/sh", .io = std.testing.io };
    // The first allocation should fail cleanly.
    try std.testing.expectError(error.OutOfMemory, s.newSession("oom", 80, 24, null, null));
    try std.testing.expectEqual(@as(usize, 0), s.sessions.items.len);
}

test "stale socket is detected and replaced on startup" {
    const alloc = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "/tmp/climux-stale-{d}.sock", .{pty.myPid()});

    // Create a stale socket file: listen then close listener without unlinking.
    const stale = try pty.listenUnix(path);
    pty.closeFd(stale);
    // path still exists but no listener => stale.
    try std.testing.expectEqual(pty.SocketState.stale, pty.probeSocket(path));

    const pid = try spawnTestServer(path);
    defer killServerChild(pid);
    const fd = try connectRetry(path);
    defer pty.closeFd(fd);
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);
    try sendHello(alloc, fd, "stale-ok", 80, 24);
    const snap = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    defer freeSnapshot(alloc, snap);
    try std.testing.expect(std.mem.eql(u8, snap.name, "stale-ok"));
}

test "live socket prevents second server startup" {
    var path_buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "/tmp/climux-live-{d}.sock", .{pty.myPid()});
    const pid = try spawnTestServer(path);
    defer killServerChild(pid);
    const fd = try connectRetry(path);
    pty.closeFd(fd);

    // Second server should detect live socket and exit.
    const pid2 = try spawnTestServer(path);
    try std.testing.expect(waitChildExit(pid2, 200));
}

test "normal attach, detach, reattach preserves session" {
    const alloc = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "/tmp/climux-reattach-{d}.sock", .{pty.myPid()});
    const pid = try spawnTestServer(path);
    defer killServerChild(pid);

    // attach + create session
    {
        const fd = try connectRetry(path);
        defer pty.closeFd(fd);
        var buf = std.ArrayList(u8).empty;
        defer buf.deinit(alloc);
        try sendHello(alloc, fd, "persist", 80, 24);
        const s = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
        freeSnapshot(alloc, s);
        // detach
        try sendTag(alloc, fd, .detach, "");
        waitPeerClose(fd, 2000);
    }

    // reattach
    {
        const fd = try connectRetry(path);
        defer pty.closeFd(fd);
        var buf = std.ArrayList(u8).empty;
        defer buf.deinit(alloc);
        try sendHello(alloc, fd, "persist", 80, 24);
        const s = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
        defer freeSnapshot(alloc, s);
        try std.testing.expect(std.mem.eql(u8, s.name, "persist"));
        try std.testing.expectEqual(@as(u16, 1), s.win_count);
    }
}

test "stolen attach (-d) detaches previous client" {
    const alloc = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "/tmp/climux-steal-{d}.sock", .{pty.myPid()});
    const pid = try spawnTestServer(path);
    defer killServerChild(pid);

    const fd1 = try connectRetry(path);
    defer pty.closeFd(fd1);
    var b1 = std.ArrayList(u8).empty;
    defer b1.deinit(alloc);
    try sendHello(alloc, fd1, "steal", 80, 24);
    const s1 = (try waitSnapshot(alloc, fd1, &b1, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, s1);

    // second client attaches with detach_others.
    const fd2 = try connectRetry(path);
    defer pty.closeFd(fd2);
    var b2 = std.ArrayList(u8).empty;
    defer b2.deinit(alloc);
    try sendHelloFlags(alloc, fd2, "steal", 80, 24, true, false);
    const s2 = (try waitSnapshot(alloc, fd2, &b2, 1)) orelse return error.SnapshotTimeout;
    defer freeSnapshot(alloc, s2);
    try std.testing.expect(std.mem.eql(u8, s2.name, "steal"));

    // fd1 should receive exit/detach.
    const ex = (try waitFrameTag(alloc, fd1, &b1, .exit, 80)) orelse return error.ErrTimeout;
    alloc.free(ex.payload);
}

test "read-only attach blocks input but receives snapshots" {
    const alloc = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "/tmp/climux-ro-{d}.sock", .{pty.myPid()});
    const pid = try spawnTestServer(path);
    defer killServerChild(pid);

    // owner
    const owner = try connectRetry(path);
    defer pty.closeFd(owner);
    var bo = std.ArrayList(u8).empty;
    defer bo.deinit(alloc);
    try sendHello(alloc, owner, "ro", 80, 24);
    const so = (try waitSnapshot(alloc, owner, &bo, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, so);

    // readonly client
    const ro = try connectRetry(path);
    defer pty.closeFd(ro);
    var br = std.ArrayList(u8).empty;
    defer br.deinit(alloc);
    try sendHelloFlags(alloc, ro, "ro", 80, 24, false, true);
    const sr = (try waitSnapshot(alloc, ro, &br, 1)) orelse return error.SnapshotTimeout;
    defer freeSnapshot(alloc, sr);

    // Readonly client tries to type; pane should not get it. We send a marker command
    // through owner after and confirm session still alive / snapshot still flows.
    try sendTag(alloc, ro, .input, "echo SHOULD_NOT_RUN_RO\n");
    // owner triggers a visible action to force snapshot flow
    try sendAction(alloc, owner, .toggle_sync);
    const s2 = (try waitSnapshot(alloc, owner, &bo, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, s2);
    // readonly client should still be attached and receive snapshots (sync toggle produced one)
    const sro = (try waitSnapshot(alloc, ro, &br, 1)) orelse return error.SnapshotTimeout;
    defer freeSnapshot(alloc, sro);
    try std.testing.expect(std.mem.eql(u8, sro.name, "ro"));
}

test "multiple clients attach same session and both receive snapshots" {
    const alloc = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "/tmp/climux-multi-{d}.sock", .{pty.myPid()});
    const pid = try spawnTestServer(path);
    defer killServerChild(pid);

    const a = try connectRetry(path);
    defer pty.closeFd(a);
    var ba = std.ArrayList(u8).empty;
    defer ba.deinit(alloc);
    try sendHello(alloc, a, "shared", 100, 30);
    const sa = (try waitSnapshot(alloc, a, &ba, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, sa);

    const b = try connectRetry(path);
    defer pty.closeFd(b);
    var bb = std.ArrayList(u8).empty;
    defer bb.deinit(alloc);
    try sendHello(alloc, b, "shared", 90, 25);
    const sb = (try waitSnapshot(alloc, b, &bb, 1)) orelse return error.SnapshotTimeout;
    defer freeSnapshot(alloc, sb);

    // Trigger a change from client a; both should observe it.
    try sendAction(alloc, a, .split_vertical);
    const sa2 = (try waitSnapshot(alloc, a, &ba, 2)) orelse return error.SnapshotTimeout;
    defer freeSnapshot(alloc, sa2);
    const sb2 = (try waitSnapshot(alloc, b, &bb, 2)) orelse return error.SnapshotTimeout;
    defer freeSnapshot(alloc, sb2);
    try std.testing.expectEqual(@as(usize, 2), sa2.panes.len);
    try std.testing.expectEqual(@as(usize, 2), sb2.panes.len);
}

test "one client cannot corrupt another session" {
    const alloc = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "/tmp/climux-isolate-{d}.sock", .{pty.myPid()});
    const pid = try spawnTestServer(path);
    defer killServerChild(pid);

    const a = try connectRetry(path);
    defer pty.closeFd(a);
    var ba = std.ArrayList(u8).empty;
    defer ba.deinit(alloc);
    try sendHello(alloc, a, "sess-a", 80, 24);
    const sa = (try waitSnapshot(alloc, a, &ba, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, sa);

    const b = try connectRetry(path);
    defer pty.closeFd(b);
    var bb = std.ArrayList(u8).empty;
    defer bb.deinit(alloc);
    try sendHello(alloc, b, "sess-b", 80, 24);
    const sb = (try waitSnapshot(alloc, b, &bb, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, sb);

    // Mutate sess-a heavily.
    try sendAction(alloc, a, .split_vertical);
    const sa2 = (try waitSnapshot(alloc, a, &ba, 2)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, sa2);
    try sendAction(alloc, a, .split_horizontal);
    const sa3 = (try waitSnapshot(alloc, a, &ba, 3)) orelse return error.SnapshotTimeout;
    defer freeSnapshot(alloc, sa3);

    // sess-b must remain intact.
    try sendActionPayload(alloc, b, .rename_session, "sess-b2");
    const sb2 = (try waitSnapshot(alloc, b, &bb, 1)) orelse return error.SnapshotTimeout;
    defer freeSnapshot(alloc, sb2);
    try std.testing.expect(std.mem.eql(u8, sb2.name, "sess-b2"));
    try std.testing.expectEqual(@as(usize, 1), sb2.panes.len);
}

test "server shutdown on SIGTERM kills pane children and removes socket" {
    const alloc = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "/tmp/climux-sigterm-{d}.sock", .{pty.myPid()});
    const pid = try spawnTestServer(path);

    // attach to create a session/pane
    const fd = try connectRetry(path);
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);
    try sendHello(alloc, fd, "term", 80, 24);
    const s = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, s);

    // find pane child pid (shell) before shutdown
    const child = firstChildPid(pid);
    pty.closeFd(fd);

    pty.killPid(pid, @intCast(@intFromEnum(std.posix.SIG.TERM)));
    try std.testing.expect(waitChildExit(pid, 400));
    try std.testing.expectEqual(pty.SocketState.missing, pty.probeSocket(path));
    if (child) |cp| {
        try std.testing.expect(waitPidGone(cp, 200));
    }
}

test "server shutdown on SIGHUP and SIGINT removes socket" {
    const alloc = std.testing.allocator;
    var path_buf: [128]u8 = undefined;

    // SIGHUP
    {
        const path = try std.fmt.bufPrint(&path_buf, "/tmp/climux-sighup-{d}.sock", .{pty.myPid()});
        const pid = try spawnTestServer(path);
        const fd = try connectRetry(path);
        var buf = std.ArrayList(u8).empty;
        defer buf.deinit(alloc);
        try sendHello(alloc, fd, "hup", 80, 24);
        const s = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
        freeSnapshot(alloc, s);
        pty.closeFd(fd);
        pty.killPid(pid, @intCast(@intFromEnum(std.posix.SIG.HUP)));
        try std.testing.expect(waitChildExit(pid, 400));
        try std.testing.expectEqual(pty.SocketState.missing, pty.probeSocket(path));
    }

    // SIGINT
    {
        const path = try std.fmt.bufPrint(&path_buf, "/tmp/climux-sigint-{d}.sock", .{pty.myPid()});
        const pid = try spawnTestServer(path);
        const fd = try connectRetry(path);
        var buf = std.ArrayList(u8).empty;
        defer buf.deinit(alloc);
        try sendHello(alloc, fd, "int", 80, 24);
        const s = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
        freeSnapshot(alloc, s);
        pty.closeFd(fd);
        pty.killPid(pid, @intCast(@intFromEnum(std.posix.SIG.INT)));
        try std.testing.expect(waitChildExit(pid, 400));
        try std.testing.expectEqual(pty.SocketState.missing, pty.probeSocket(path));
    }
}

test "shell failure exits cleanly without hanging server" {
    // /bin/false exits immediately; server must reap and clean up (no hang/leak).
    const alloc = std.testing.allocator;
    const path = try std.fmt.allocPrint(alloc, "/tmp/climux-shellfail-{d}.sock", .{pty.myPid()});
    defer alloc.free(path);

    const pid = pty.forkProcess();
    if (pid == 0) {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        const aa = arena.allocator();
        var srv = Server{ .alloc = aa, .shell = "/bin/false", .io = std.testing.io };
        srv.runSocket(path) catch {};
        c._exit(0);
    }
    if (pid < 0) return error.ForkFailed;

    const fd = try connectRetry(path);
    {
        var buf = std.ArrayList(u8).empty;
        defer buf.deinit(alloc);
        try sendHello(alloc, fd, "sfail", 80, 24);
        // The pane will die quickly; server may drop session and exit once empty.
        if (waitSnapshot(alloc, fd, &buf, 1) catch null) |snap| freeSnapshot(alloc, snap);
    }
    pty.closeFd(fd);
    // Give it time to reap and exit.
    const exited = waitChildExit(pid, 400);
    if (!exited) {
        killServerChild(pid);
        return error.ServerDidNotExit;
    }
    try std.testing.expectEqual(pty.SocketState.missing, pty.probeSocket(path));
}

test "pushBuffer dedupes consecutive identical yanks" {
    const a = std.testing.allocator;
    var sess = Session{ .name = try a.dupe(u8, "s") };
    defer {
        for (sess.buffers.items) |b| a.free(b);
        sess.buffers.deinit(a);
        a.free(sess.name);
    }
    pushBuffer(&sess, a, "hello");
    pushBuffer(&sess, a, "hello");
    pushBuffer(&sess, a, "world");
    pushBuffer(&sess, a, "world");
    try std.testing.expectEqual(@as(usize, 2), sess.buffers.items.len);
    try std.testing.expectEqualStrings("hello", bufferAt(&sess, 1).?);
    try std.testing.expectEqualStrings("world", bufferAt(&sess, 0).?);
}

test "disconnected pane transitions to dead when remain-on-exit is on" {
    const alloc = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "/tmp/climux-disc-{d}.sock", .{pty.myPid()});
    const pid = try spawnTestServer(path);
    defer killServerChild(pid);

    const fd = try connectRetry(path);
    defer pty.closeFd(fd);
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);
    try sendHello(alloc, fd, "disc", 80, 24);
    const s0 = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, s0);

    try sendAction(alloc, fd, .toggle_remain_on_exit);
    const srem = (try waitSnapshot(alloc, fd, &buf, 1)) orelse return error.SnapshotTimeout;
    freeSnapshot(alloc, srem);

    // Kill the shell by sending exit; server should mark pane dead (remain-on-exit).
    try sendTag(alloc, fd, .input, "exit\n");
    var saw_dead = false;
    for (0..160) |_| {
        const fr = (try readFrameTimeout(fd, &buf, alloc, 1000)) orelse break;
        defer if (fr.payload.len > 0) alloc.free(fr.payload);
        if (fr.tag != .snapshot) continue;
        const snap = try protocol.parseSnapshot(alloc, fr.payload);
        defer freeSnapshotRaw(alloc, snap);
        if (snap.panes.len > 0 and snap.panes[0].dead) { saw_dead = true; break; }
    }
    try std.testing.expect(saw_dead);
}
