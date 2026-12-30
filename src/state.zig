//! Persisted server state: path resolver + versioned save/load codec.
//! Pure codec/path; no server types. Corrupt/truncated input => null/error, never OOB.
const std = @import("std");
const vt = @import("vt.zig");

pub const magic = "CLS1";
pub const version: u8 = 7;
pub const min_version: u8 = 5;

const max_name: usize = 64;
const max_dim: usize = 1000;
const max_count: usize = 64;
const max_file: usize = 32 * 1024 * 1024;

pub const Cell = struct {
    cp: u32,
    fg: u32,
    bg: u32,
    ul: u32 = vt.default_color,
    attrs: u8,
    ul_style: u8 = 0,
};

pub const Pane = struct {
    id: u32,
    grid_cols: u16,
    grid_rows: u16,
    cwd: []const u8,
    command: []const u8 = "",
    scrollback_text: []const u8 = "",
    hist_cols: u16,
    hist_cells: []const Cell, // hist_len * hist_cols
    grid_cells: []const Cell = &.{}, // grid_rows * grid_cols visible screen
    cursor_x: u16 = 0,
    cursor_y: u16 = 0,
};

pub const Window = struct {
    zoomed: bool,
    active_pane: u32,
    tree: []const u8,
    panes: []const Pane,
    name: []const u8 = "",
};

pub const Session = struct {
    name: []const u8,
    group: []const u8 = "",
    cols: u16,
    rows: u16,
    active_win: u16,
    windows: []const Window,
};

pub const Snapshot = struct {
    sessions: []const Session,
};

/// Path precedence (pure, mirrors config.path): CLIMUX_STATE ->
/// $XDG_STATE_HOME/climux/state.bin -> $HOME/.local/state/climux/state.bin.
/// Empty values count as unset; no path => persistence disabled.
pub fn path(alloc: std.mem.Allocator, env: *const std.process.Environ.Map) !?[]u8 {
    if (env.get("CLIMUX_STATE")) |p| {
        if (p.len > 0) return try alloc.dupe(u8, p);
    }
    if (env.get("XDG_STATE_HOME")) |d| {
        if (d.len > 0) return try std.fmt.allocPrint(alloc, "{s}/climux/state.bin", .{d});
    }
    if (env.get("HOME")) |h| {
        if (h.len > 0) return try std.fmt.allocPrint(alloc, "{s}/.local/state/climux/state.bin", .{h});
    }
    return null;
}

/// Scope a state path to one socket: `<dir>/state-<sanitized socket stem>.bin`.
/// Servers on different sockets must not restore each other's sessions.
pub fn scopedPath(alloc: std.mem.Allocator, base: []const u8, sock_path: []const u8) ![]u8 {
    const name = std.fs.path.basename(sock_path);
    const stem = if (std.mem.endsWith(u8, name, ".sock")) name[0 .. name.len - ".sock".len] else name;
    var buf: [128]u8 = undefined;
    var n: usize = 0;
    for (stem) |ch| {
        if (n >= buf.len) break;
        buf[n] = if (std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '-') ch else '_';
        n += 1;
    }
    const dir = std.fs.path.dirname(base) orelse ".";
    // Hash the full socket path: two sockets with the same basename must not share state.
    var hsh: u64 = 0xcbf29ce484222325;
    for (sock_path) |ch| {
        hsh ^= ch;
        hsh *%= 0x100000001b3;
    }
    const fname = try std.fmt.allocPrint(alloc, "state-{s}-{x:0>8}.bin", .{ buf[0..n], @as(u32, @truncate(hsh)) });
    defer alloc.free(fname);
    return std.fs.path.join(alloc, &.{ dir, fname });
}

fn putU8(out: *std.ArrayList(u8), alloc: std.mem.Allocator, v: u8) !void {
    try out.append(alloc, v);
}
fn putU16(out: *std.ArrayList(u8), alloc: std.mem.Allocator, v: u16) !void {
    var b: [2]u8 = undefined;
    std.mem.writeInt(u16, &b, v, .little);
    try out.appendSlice(alloc, &b);
}
fn putU32(out: *std.ArrayList(u8), alloc: std.mem.Allocator, v: u32) !void {
    var b: [4]u8 = undefined;
    std.mem.writeInt(u32, &b, v, .little);
    try out.appendSlice(alloc, &b);
}
fn putBytes(out: *std.ArrayList(u8), alloc: std.mem.Allocator, bytes: []const u8) !void {
    try out.appendSlice(alloc, bytes);
}

pub fn encode(alloc: std.mem.Allocator, snap: Snapshot) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    try putBytes(&out, alloc, magic);
    try putU8(&out, alloc, version);
    const session_count = std.math.cast(u16, snap.sessions.len) orelse return error.TooMany;
    if (session_count > max_count) return error.TooMany;
    try putU16(&out, alloc, session_count);
    for (snap.sessions) |sess| {
        if (sess.name.len > max_name) return error.NameTooLong;
        try putU16(&out, alloc, @intCast(sess.name.len));
        try putBytes(&out, alloc, sess.name);
        if (sess.group.len > max_name) return error.NameTooLong;
        try putU16(&out, alloc, @intCast(sess.group.len));
        try putBytes(&out, alloc, sess.group);
        try putU16(&out, alloc, sess.cols);
        try putU16(&out, alloc, sess.rows);
        try putU16(&out, alloc, sess.active_win);
        const window_count = std.math.cast(u16, sess.windows.len) orelse return error.TooMany;
        if (window_count > max_count) return error.TooMany;
        try putU16(&out, alloc, window_count);
        for (sess.windows) |win| {
            try putU8(&out, alloc, if (win.zoomed) 1 else 0);
            try putU32(&out, alloc, win.active_pane);
            try putU16(&out, alloc, std.math.cast(u16, win.tree.len) orelse return error.TooMany);
            try putBytes(&out, alloc, win.tree);
            if (win.name.len > max_name) return error.NameTooLong;
            try putU16(&out, alloc, @intCast(win.name.len));
            try putBytes(&out, alloc, win.name);
            const pane_count = std.math.cast(u16, win.panes.len) orelse return error.TooMany;
            if (pane_count > max_count) return error.TooMany;
            try putU16(&out, alloc, pane_count);
            for (win.panes) |p| {
                if (p.cwd.len > 4096) return error.NameTooLong;
                if (p.command.len > 256) return error.NameTooLong;
                if (p.scrollback_text.len > max_file) return error.TooLarge;
                if (p.hist_cols > max_dim) return error.TooLarge;
                if (p.hist_cols == 0 and p.hist_cells.len != 0) return error.BadLayout;
                if (p.hist_cells.len % @max(@as(usize, p.hist_cols), 1) != 0) return error.BadLayout;
                const hist_len = if (p.hist_cols == 0) 0 else p.hist_cells.len / p.hist_cols;
                if (hist_len > vt.history_max) return error.TooLarge;
                if (hist_len > std.math.maxInt(u16)) return error.TooLarge;
                const grid_count = @as(usize, p.grid_cols) * @as(usize, p.grid_rows);
                if (p.grid_cells.len != 0 and p.grid_cells.len != grid_count) return error.BadLayout;
                try putU32(&out, alloc, p.id);
                try putU16(&out, alloc, p.grid_cols);
                try putU16(&out, alloc, p.grid_rows);
                try putU16(&out, alloc, @intCast(p.cwd.len));
                try putBytes(&out, alloc, p.cwd);
                try putU16(&out, alloc, @intCast(p.command.len));
                try putBytes(&out, alloc, p.command);
                try putU32(&out, alloc, std.math.cast(u32, p.scrollback_text.len) orelse return error.TooLarge);
                try putBytes(&out, alloc, p.scrollback_text);
                try putU16(&out, alloc, p.hist_cols);
                try putU16(&out, alloc, @intCast(hist_len));
                for (p.hist_cells) |cell| {
                    try putU32(&out, alloc, cell.cp);
                    try putU32(&out, alloc, cell.fg);
                    try putU32(&out, alloc, cell.bg);
                    try putU32(&out, alloc, cell.ul);
                    try putU8(&out, alloc, cell.attrs);
                    try putU8(&out, alloc, cell.ul_style);
                }
                try putU16(&out, alloc, p.cursor_x);
                try putU16(&out, alloc, p.cursor_y);
                const has_grid: u8 = if (p.grid_cells.len == grid_count) 1 else 0;
                try putU8(&out, alloc, has_grid);
                if (has_grid == 1) {
                    for (p.grid_cells) |cell| {
                        try putU32(&out, alloc, cell.cp);
                        try putU32(&out, alloc, cell.fg);
                        try putU32(&out, alloc, cell.bg);
                        try putU32(&out, alloc, cell.ul);
                        try putU8(&out, alloc, cell.attrs);
                        try putU8(&out, alloc, cell.ul_style);
                    }
                }
            }
        }
    }
    return out.toOwnedSlice(alloc);
}

const Reader = struct {
    buf: []const u8,
    pos: usize = 0,

    fn take(r: *Reader, n: usize) ?[]const u8 {
        if (r.pos + n > r.buf.len) return null;
        const s = r.buf[r.pos .. r.pos + n];
        r.pos += n;
        return s;
    }
    fn u8v(r: *Reader) ?u8 {
        const s = r.take(1) orelse return null;
        return s[0];
    }
    fn u16v(r: *Reader) ?u16 {
        const s = r.take(2) orelse return null;
        return std.mem.readInt(u16, s[0..2], .little);
    }
    fn u32v(r: *Reader) ?u32 {
        const s = r.take(4) orelse return null;
        return std.mem.readInt(u32, s[0..4], .little);
    }
};

/// Decodes a snapshot. Returns null on any format/bounds error (never OOB).
/// The returned slices are owned by `alloc`.
pub fn decode(alloc: std.mem.Allocator, bytes: []const u8) ?Snapshot {
    if (bytes.len > max_file) return null;
    var r = Reader{ .buf = bytes };
    const m = r.take(magic.len) orelse return null;
    if (!std.mem.eql(u8, m, magic)) return null;
    const ver = r.u8v() orelse return null;
    if (ver < min_version or ver > version) return null;
    const session_count = r.u16v() orelse return null;
    if (session_count > max_count) return null;

    if (session_count == 0) {
        if (r.pos != r.buf.len) return null;
        return .{ .sessions = &.{} };
    }
    const sessions = alloc.alloc(Session, session_count) catch return null;
    var sessions_len: usize = 0;
    var ok_done = false;
    defer if (!ok_done) {
        for (sessions[0..sessions_len]) |sess| freeSession(alloc, sess);
        alloc.free(sessions);
    };

    for (0..session_count) |_| {
        const name_len = r.u16v() orelse return null;
        if (name_len == 0 or name_len > max_name) return null;
        const name_bytes = r.take(name_len) orelse return null;
        const group_len = r.u16v() orelse return null;
        if (group_len > max_name) return null;
        const group_bytes = r.take(group_len) orelse return null;
        const cols = r.u16v() orelse return null;
        const rows = r.u16v() orelse return null;
        const active_win = r.u16v() orelse return null;
        const window_count = r.u16v() orelse return null;
        if (cols == 0 or cols > max_dim or rows == 0 or rows > max_dim) return null;
        if (window_count == 0 or window_count > max_count) return null;

        const name = alloc.dupe(u8, name_bytes) catch return null;
        const group = alloc.dupe(u8, group_bytes) catch {
            alloc.free(name);
            return null;
        };
        const windows = alloc.alloc(Window, window_count) catch {
            alloc.free(group);
            alloc.free(name);
            return null;
        };
        for (windows) |*w| w.* = .{ .zoomed = false, .active_pane = 0, .tree = &.{}, .panes = &.{} };
        // store early so the sessions defer owns it
        sessions[sessions_len] = .{ .name = name, .group = group, .cols = cols, .rows = rows, .active_win = active_win, .windows = windows };
        sessions_len += 1;

        for (windows, 0..) |*win_slot, wi| {
            _ = wi;
            const zoomed_b = r.u8v() orelse return null;
            if (zoomed_b > 1) return null;
            const active_pane = r.u32v() orelse return null;
            const tree_len = r.u16v() orelse return null;
            if (tree_len == 0) return null;
            const tree_bytes = r.take(tree_len) orelse return null;
            const wname_len = r.u16v() orelse return null;
            if (wname_len > max_name) return null;
            const wname_bytes = r.take(wname_len) orelse return null;
            const pane_count = r.u16v() orelse return null;
            if (pane_count == 0 or pane_count > max_count) return null;

            const tree = alloc.dupe(u8, tree_bytes) catch return null;
            const wname = alloc.dupe(u8, wname_bytes) catch { alloc.free(tree); return null; };
            const panes = alloc.alloc(Pane, pane_count) catch { alloc.free(wname); alloc.free(tree); return null; };
            for (panes) |*p| p.* = .{ .id = 0, .grid_cols = 0, .grid_rows = 0, .cwd = &.{}, .hist_cols = 0, .hist_cells = &.{} };
            win_slot.* = .{ .zoomed = zoomed_b == 1, .active_pane = active_pane, .tree = tree, .panes = panes, .name = wname };

            for (panes) |*pane_slot| {
                const id = r.u32v() orelse return null;
                const grid_cols = r.u16v() orelse return null;
                const grid_rows = r.u16v() orelse return null;
                const cwd_len = r.u16v() orelse return null;
                if (grid_cols == 0 or grid_cols > max_dim or grid_rows == 0 or grid_rows > max_dim) return null;
                if (cwd_len > 4096) return null;
                const cwd_bytes = r.take(cwd_len) orelse return null;
                var command: []u8 = &.{};
                var scrollback_text: []u8 = &.{};
                if (ver >= 6) {
                    const cmd_len = r.u16v() orelse return null;
                    if (cmd_len > 256) return null;
                    const cmd_bytes = r.take(cmd_len) orelse return null;
                    const sb_len = r.u32v() orelse return null;
                    if (sb_len > max_file) return null;
                    const sb_bytes = r.take(sb_len) orelse return null;
                    command = alloc.dupe(u8, cmd_bytes) catch return null;
                    scrollback_text = alloc.dupe(u8, sb_bytes) catch {
                        alloc.free(command);
                        return null;
                    };
                }
                const hist_cols = r.u16v() orelse {
                    if (command.len > 0) alloc.free(command);
                    if (scrollback_text.len > 0) alloc.free(scrollback_text);
                    return null;
                };
                const hist_len = r.u16v() orelse {
                    if (command.len > 0) alloc.free(command);
                    if (scrollback_text.len > 0) alloc.free(scrollback_text);
                    return null;
                };
                if (hist_cols > max_dim) {
                    if (command.len > 0) alloc.free(command);
                    if (scrollback_text.len > 0) alloc.free(scrollback_text);
                    return null;
                }
                if (hist_len > vt.history_max) {
                    if (command.len > 0) alloc.free(command);
                    if (scrollback_text.len > 0) alloc.free(scrollback_text);
                    return null;
                }
                const cell_count = @as(usize, hist_cols) * @as(usize, hist_len);
                if (cell_count > max_file / @sizeOf(Cell)) {
                    if (command.len > 0) alloc.free(command);
                    if (scrollback_text.len > 0) alloc.free(scrollback_text);
                    return null;
                }

                const cwd = alloc.dupe(u8, cwd_bytes) catch {
                    if (command.len > 0) alloc.free(command);
                    if (scrollback_text.len > 0) alloc.free(scrollback_text);
                    return null;
                };
                const cells: []Cell = if (cell_count == 0)
                    &[_]Cell{}
                else
                    (alloc.alloc(Cell, cell_count) catch {
                        alloc.free(cwd);
                        if (command.len > 0) alloc.free(command);
                        if (scrollback_text.len > 0) alloc.free(scrollback_text);
                        return null;
                    });
                var ok = true;
                for (0..cell_count) |ci| {
                    const cp = r.u32v() orelse { ok = false; break; };
                    if (cp > 0x10FFFF) { ok = false; break; } // restore narrows cp to u21
                    const fg = r.u32v() orelse { ok = false; break; };
                    const bg = r.u32v() orelse { ok = false; break; };
                    const ul = r.u32v() orelse { ok = false; break; };
                    const attrs = r.u8v() orelse { ok = false; break; };
                    const ul_style = r.u8v() orelse { ok = false; break; };
                    cells[ci] = .{ .cp = cp, .fg = fg, .bg = bg, .ul = ul, .attrs = attrs, .ul_style = ul_style };
                }
                if (!ok) {
                    if (cells.len > 0) alloc.free(cells);
                    alloc.free(cwd);
                    if (command.len > 0) alloc.free(command);
                    if (scrollback_text.len > 0) alloc.free(scrollback_text);
                    return null;
                }

                var grid_cells: []Cell = &[_]Cell{};
                var cursor_x: u16 = 0;
                var cursor_y: u16 = 0;
                if (ver >= 7) {
                    cursor_x = r.u16v() orelse {
                        if (cells.len > 0) alloc.free(cells);
                        alloc.free(cwd);
                        if (command.len > 0) alloc.free(command);
                        if (scrollback_text.len > 0) alloc.free(scrollback_text);
                        return null;
                    };
                    cursor_y = r.u16v() orelse {
                        if (cells.len > 0) alloc.free(cells);
                        alloc.free(cwd);
                        if (command.len > 0) alloc.free(command);
                        if (scrollback_text.len > 0) alloc.free(scrollback_text);
                        return null;
                    };
                    const has_grid = r.u8v() orelse {
                        if (cells.len > 0) alloc.free(cells);
                        alloc.free(cwd);
                        if (command.len > 0) alloc.free(command);
                        if (scrollback_text.len > 0) alloc.free(scrollback_text);
                        return null;
                    };
                    if (has_grid > 1) {
                        if (cells.len > 0) alloc.free(cells);
                        alloc.free(cwd);
                        if (command.len > 0) alloc.free(command);
                        if (scrollback_text.len > 0) alloc.free(scrollback_text);
                        return null;
                    }
                    if (has_grid == 1) {
                        const gc = @as(usize, grid_cols) * @as(usize, grid_rows);
                        grid_cells = alloc.alloc(Cell, gc) catch {
                            if (cells.len > 0) alloc.free(cells);
                            alloc.free(cwd);
                            if (command.len > 0) alloc.free(command);
                            if (scrollback_text.len > 0) alloc.free(scrollback_text);
                            return null;
                        };
                        var ok2 = true;
                        for (0..gc) |ci| {
                            const cp = r.u32v() orelse { ok2 = false; break; };
                            if (cp > 0x10FFFF) { ok2 = false; break; }
                            const fg = r.u32v() orelse { ok2 = false; break; };
                            const bg = r.u32v() orelse { ok2 = false; break; };
                            const ul = r.u32v() orelse { ok2 = false; break; };
                            const attrs = r.u8v() orelse { ok2 = false; break; };
                            const ul_style = r.u8v() orelse { ok2 = false; break; };
                            grid_cells[ci] = .{ .cp = cp, .fg = fg, .bg = bg, .ul = ul, .attrs = attrs, .ul_style = ul_style };
                        }
                        if (!ok2) {
                            if (grid_cells.len > 0) alloc.free(grid_cells);
                            if (cells.len > 0) alloc.free(cells);
                            alloc.free(cwd);
                            if (command.len > 0) alloc.free(command);
                            if (scrollback_text.len > 0) alloc.free(scrollback_text);
                            return null;
                        }
                    }
                    if (cursor_x >= grid_cols) cursor_x = grid_cols - 1;
                    if (cursor_y >= grid_rows) cursor_y = grid_rows - 1;
                }

                pane_slot.* = .{ .id = id, .grid_cols = grid_cols, .grid_rows = grid_rows, .cwd = cwd, .command = command, .scrollback_text = scrollback_text, .hist_cols = hist_cols, .hist_cells = cells, .grid_cells = grid_cells, .cursor_x = cursor_x, .cursor_y = cursor_y };
            }
        }
    }
    if (r.pos != r.buf.len) return null; // trailing junk = corrupt
    ok_done = true;
    return .{ .sessions = sessions };
}

fn freePane(alloc: std.mem.Allocator, p: Pane) void {
    if (p.cwd.len > 0) alloc.free(p.cwd);
    if (p.command.len > 0) alloc.free(p.command);
    if (p.scrollback_text.len > 0) alloc.free(p.scrollback_text);
    if (p.hist_cells.len > 0) alloc.free(p.hist_cells);
    if (p.grid_cells.len > 0) alloc.free(p.grid_cells);
}
fn freeWindow(alloc: std.mem.Allocator, win: Window) void {
    for (win.panes) |p| freePane(alloc, p);
    if (win.panes.len > 0) alloc.free(win.panes);
    if (win.tree.len > 0) alloc.free(win.tree);
    if (win.name.len > 0) alloc.free(win.name);
}
fn freeSession(alloc: std.mem.Allocator, sess: Session) void {
    for (sess.windows) |win| freeWindow(alloc, win);
    if (sess.windows.len > 0) alloc.free(sess.windows);
    if (sess.name.len > 0) alloc.free(sess.name);
    if (sess.group.len > 0) alloc.free(sess.group);
}

pub fn freeSnapshot(alloc: std.mem.Allocator, snap: Snapshot) void {
    for (snap.sessions) |sess| freeSession(alloc, sess);
    if (snap.sessions.len > 0) alloc.free(snap.sessions);
}

pub fn save(io: std.Io, state_path: []const u8, bytes: []const u8) !void {
    // Atomic replace via createFileAtomic (temp+rename in same dir). Mode 0600.
    var atomic = try std.Io.Dir.cwd().createFileAtomic(io, state_path, .{
        .make_path = true,
        .replace = true,
        .permissions = .fromMode(0o600),
    });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, bytes);
    try atomic.replace(io);
}

pub fn load(alloc: std.mem.Allocator, io: std.Io, state_path: []const u8) ?Snapshot {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, state_path, alloc, .limited(max_file)) catch return null;
    defer alloc.free(bytes);
    return decode(alloc, bytes);
}

pub fn unlink(io: std.Io, state_path: []const u8) void {
    std.Io.Dir.cwd().deleteFile(io, state_path) catch {};
}

fn testEnv(alloc: std.mem.Allocator, entries: anytype) !std.process.Environ.Map {
    var env = std.process.Environ.Map.init(alloc);
    errdefer env.deinit();
    inline for (entries) |e| try env.put(e[0], e[1]);
    return env;
}

test "state path precedence: CLIMUX_STATE > XDG_STATE_HOME > HOME" {
    const a = std.testing.allocator;

    var env0 = std.process.Environ.Map.init(a);
    defer env0.deinit();
    try std.testing.expectEqual(@as(?[]u8, null), try path(a, &env0));

    var env1 = try testEnv(a, .{.{ "HOME", "/home/u" }});
    defer env1.deinit();
    const p1 = (try path(a, &env1)).?;
    defer a.free(p1);
    try std.testing.expectEqualStrings("/home/u/.local/state/climux/state.bin", p1);

    var env2 = try testEnv(a, .{ .{ "HOME", "/home/u" }, .{ "XDG_STATE_HOME", "/xdg" } });
    defer env2.deinit();
    const p2 = (try path(a, &env2)).?;
    defer a.free(p2);
    try std.testing.expectEqualStrings("/xdg/climux/state.bin", p2);

    var env3 = try testEnv(a, .{ .{ "HOME", "/home/u" }, .{ "XDG_STATE_HOME", "/xdg" }, .{ "CLIMUX_STATE", "/custom/state.bin" } });
    defer env3.deinit();
    const p3 = (try path(a, &env3)).?;
    defer a.free(p3);
    try std.testing.expectEqualStrings("/custom/state.bin", p3);

    var env4 = try testEnv(a, .{ .{ "XDG_STATE_HOME", "/xdg" }, .{ "CLIMUX_STATE", "" } });
    defer env4.deinit();
    const p4 = (try path(a, &env4)).?;
    defer a.free(p4);
    try std.testing.expectEqualStrings("/xdg/climux/state.bin", p4);

    var env5 = try testEnv(a, .{ .{ "HOME", "" }, .{ "XDG_STATE_HOME", "" } });
    defer env5.deinit();
    try std.testing.expectEqual(@as(?[]u8, null), try path(a, &env5));
}

test "state round-trip preserves sessions/windows/panes/history" {
    const a = std.testing.allocator;
    const cells = [_]Cell{
        .{ .cp = 'A', .fg = 1, .bg = 2, .ul = 9, .attrs = 3 },
        .{ .cp = 0x1F600, .fg = vt.default_color, .bg = 0, .attrs = 0 },
    };
    const panes = [_]Pane{.{
        .id = 7,
        .grid_cols = 80,
        .grid_rows = 24,
        .cwd = "/tmp/work",
        .hist_cols = 2,
        .hist_cells = &cells,
    }};
    const tree = [_]u8{ 0x00, 7, 0, 0, 0 }; // leaf id=7 (little endian)
    const windows = [_]Window{.{
        .zoomed = true,
        .active_pane = 7,
        .tree = &tree,
        .panes = &panes,
    }};
    const sessions = [_]Session{.{
        .name = "main",
        .group = "team",
        .cols = 120,
        .rows = 40,
        .active_win = 0,
        .windows = &windows,
    }};
    const snap = Snapshot{ .sessions = &sessions };

    const bytes = try encode(a, snap);
    defer a.free(bytes);
    const got = decode(a, bytes) orelse return error.TestUnexpectedResult;
    defer freeSnapshot(a, got);

    try std.testing.expectEqual(@as(usize, 1), got.sessions.len);
    const s = got.sessions[0];
    try std.testing.expectEqualStrings("main", s.name);
    try std.testing.expectEqualStrings("team", s.group);
    try std.testing.expectEqual(@as(u16, 120), s.cols);
    try std.testing.expectEqual(@as(u16, 40), s.rows);
    try std.testing.expectEqual(@as(u16, 0), s.active_win);
    try std.testing.expectEqual(@as(usize, 1), s.windows.len);
    const w = s.windows[0];
    try std.testing.expect(w.zoomed);
    try std.testing.expectEqual(@as(u32, 7), w.active_pane);
    try std.testing.expectEqualSlices(u8, &tree, w.tree);
    try std.testing.expectEqual(@as(usize, 1), w.panes.len);
    const p = w.panes[0];
    try std.testing.expectEqual(@as(u32, 7), p.id);
    try std.testing.expectEqual(@as(u16, 80), p.grid_cols);
    try std.testing.expectEqual(@as(u16, 24), p.grid_rows);
    try std.testing.expectEqualStrings("/tmp/work", p.cwd);
    try std.testing.expectEqual(@as(u16, 2), p.hist_cols);
    try std.testing.expectEqual(@as(usize, 2), p.hist_cells.len);
    try std.testing.expectEqual(@as(u32, 'A'), p.hist_cells[0].cp);
    try std.testing.expectEqual(@as(u16, 1), p.hist_cells[0].fg);
    try std.testing.expectEqual(@as(u16, 2), p.hist_cells[0].bg);
    try std.testing.expectEqual(@as(u32, 9), p.hist_cells[0].ul);
    try std.testing.expectEqual(@as(u8, 3), p.hist_cells[0].attrs);
    try std.testing.expectEqual(@as(u32, 0x1F600), p.hist_cells[1].cp);
}

test "scopedPath derives a per-socket state file" {
    const a = std.testing.allocator;
    const p = try scopedPath(a, "/home/u/.local/state/climux/state.bin", "/run/user/1000/climux-work-1000.sock");
    defer a.free(p);
    try std.testing.expect(std.mem.startsWith(u8, p, "/home/u/.local/state/climux/state-climux-work-1000-"));
    try std.testing.expect(std.mem.endsWith(u8, p, ".bin"));
    const q = try scopedPath(a, "/s.bin", "/tmp/a b.sock"); // no dir and a sanitized name
    defer a.free(q);
    try std.testing.expect(std.mem.startsWith(u8, q, "/state-a_b-"));
    // same basename, different directory: must not collide
    const r = try scopedPath(a, "/s.bin", "/var/a b.sock");
    defer a.free(r);
    try std.testing.expect(!std.mem.eql(u8, q, r));
}

test "state decode rejects missing/truncated/wrong-magic/wrong-version" {
    const a = std.testing.allocator;
    // missing/empty
    try std.testing.expect(decode(a, "") == null);
    // wrong magic
    try std.testing.expect(decode(a, "NOPE\x01\x00\x00") == null);
    // wrong version
    try std.testing.expect(decode(a, "CLS1\x01\x00\x00") == null);
    // truncated header
    try std.testing.expect(decode(a, "CLS") == null);

    // build a valid snapshot then truncate it
    const panes = [_]Pane{.{ .id = 1, .grid_cols = 80, .grid_rows = 24, .cwd = "/x", .hist_cols = 0, .hist_cells = &.{} }};
    const tree = [_]u8{ 0x00, 1, 0, 0, 0 };
    const windows = [_]Window{.{ .zoomed = false, .active_pane = 1, .tree = &tree, .panes = &panes }};
    const sessions = [_]Session{.{ .name = "s", .cols = 80, .rows = 24, .active_win = 0, .windows = &windows }};
    const bytes = try encode(a, .{ .sessions = &sessions });
    defer a.free(bytes);
    // every truncation point must fail cleanly
    var i: usize = 0;
    while (i < bytes.len) : (i += 7) {
        try std.testing.expect(decode(a, bytes[0..i]) == null);
    }
    // one byte short at the end
    try std.testing.expect(decode(a, bytes[0 .. bytes.len - 1]) == null);
    // a cell codepoint outside unicode must be rejected, not narrowed later
    const bad_cells = [_]Cell{.{ .cp = 0x110000, .fg = 0, .bg = 0, .attrs = 0 }};
    const bad_panes = [_]Pane{.{ .id = 1, .grid_cols = 80, .grid_rows = 24, .cwd = "/x", .hist_cols = 1, .hist_cells = &bad_cells }};
    const bad_windows = [_]Window{.{ .zoomed = false, .active_pane = 1, .tree = &tree, .panes = &bad_panes }};
    const bad_sessions = [_]Session{.{ .name = "s", .cols = 80, .rows = 24, .active_win = 0, .windows = &bad_windows }};
    const bad_bytes = try encode(a, .{ .sessions = &bad_sessions });
    defer a.free(bad_bytes);
    try std.testing.expect(decode(a, bad_bytes) == null);
    // trailing junk
    const junk = try a.alloc(u8, bytes.len + 1);
    defer a.free(junk);
    @memcpy(junk[0..bytes.len], bytes);
    junk[bytes.len] = 0;
    try std.testing.expect(decode(a, junk) == null);
}

test "state encode rejects hist_cols=0 with non-empty hist_cells" {
    const a = std.testing.allocator;
    const cells = [_]Cell{.{ .cp = 'A', .fg = 0, .bg = 0, .attrs = 0 }};
    const panes = [_]Pane{.{ .id = 1, .grid_cols = 80, .grid_rows = 24, .cwd = "/x", .hist_cols = 0, .hist_cells = &cells }};
    const tree = [_]u8{ 0x00, 1, 0, 0, 0 };
    const windows = [_]Window{.{ .zoomed = false, .active_pane = 1, .tree = &tree, .panes = &panes }};
    const sessions = [_]Session{.{ .name = "s", .cols = 80, .rows = 24, .active_win = 0, .windows = &windows }};
    try std.testing.expectError(error.BadLayout, encode(a, .{ .sessions = &sessions }));
}

test "state decode frees strings on truncated stream" {
    const a = std.testing.allocator;
    const cells = [_]Cell{
        .{ .cp = 'a', .fg = 1, .bg = 2, .attrs = 0 },
        .{ .cp = 'b', .fg = 1, .bg = 2, .attrs = 0 },
    };
    const panes = [_]Pane{.{
        .id = 7,
        .grid_cols = 80,
        .grid_rows = 24,
        .cwd = "/tmp/work",
        .command = "echo hello",
        .scrollback_text = "line one\nline two\n",
        .hist_cols = 2,
        .hist_cells = &cells,
    }};
    const tree = [_]u8{ 0x00, 7, 0, 0, 0 };
    const windows = [_]Window{.{ .zoomed = false, .active_pane = 7, .tree = &tree, .panes = &panes, .name = "w" }};
    const sessions = [_]Session{.{ .name = "s", .group = "grp", .cols = 80, .rows = 24, .active_win = 0, .windows = &windows }};
    const bytes = try encode(a, .{ .sessions = &sessions });
    defer a.free(bytes);
    var i: usize = 0;
    while (i < bytes.len) : (i += 1) {
        try std.testing.expect(decode(a, bytes[0..i]) == null);
    }
    const got = decode(a, bytes) orelse return error.TestUnexpectedResult;
    defer freeSnapshot(a, got);
    try std.testing.expectEqualStrings("echo hello", got.sessions[0].windows[0].panes[0].command);
    try std.testing.expectEqualStrings("line one\nline two\n", got.sessions[0].windows[0].panes[0].scrollback_text);
}

test "state save writes mode 0600 atomically and load missing returns null" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pbuf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const plen = try tmp.dir.realPath(io, &pbuf);
    const state_path = try std.fmt.allocPrint(a, "{s}/climux/state.bin", .{pbuf[0..plen]});
    defer a.free(state_path);

    // missing => null
    try std.testing.expect(load(a, io, state_path) == null);

    const panes = [_]Pane{.{ .id = 1, .grid_cols = 80, .grid_rows = 24, .cwd = "/x", .hist_cols = 0, .hist_cells = &.{} }};
    const tree = [_]u8{ 0x00, 1, 0, 0, 0 };
    const windows = [_]Window{.{ .zoomed = false, .active_pane = 1, .tree = &tree, .panes = &panes }};
    const sessions = [_]Session{.{ .name = "s", .cols = 80, .rows = 24, .active_win = 0, .windows = &windows }};
    const bytes = try encode(a, .{ .sessions = &sessions });
    defer a.free(bytes);
    try save(io, state_path, bytes);

    const st = try std.Io.Dir.cwd().statFile(io, state_path, .{});
    // mode 0600 (owner rw only)
    try std.testing.expectEqual(@as(u32, 0o600), st.permissions.toMode() & 0o777);

    const got = load(a, io, state_path) orelse return error.TestUnexpectedResult;
    defer freeSnapshot(a, got);
    try std.testing.expectEqualStrings("s", got.sessions[0].name);

    // overwrite keeps content (atomic replace) and still readable
    const sessions2 = [_]Session{.{ .name = "s2", .cols = 80, .rows = 24, .active_win = 0, .windows = &windows }};
    const bytes2 = try encode(a, .{ .sessions = &sessions2 });
    defer a.free(bytes2);
    try save(io, state_path, bytes2);
    const got2 = load(a, io, state_path) orelse return error.TestUnexpectedResult;
    defer freeSnapshot(a, got2);
    try std.testing.expectEqualStrings("s2", got2.sessions[0].name);
}

test "state decode leaks nothing when any allocation fails" {
    const a = std.testing.allocator;
    const cells = [_]Cell{
        .{ .cp = 'a', .fg = 1, .bg = 2, .attrs = 0 },
        .{ .cp = 'b', .fg = 1, .bg = 2, .attrs = 0 },
    };
    const panes = [_]Pane{.{ .id = 7, .grid_cols = 80, .grid_rows = 24, .cwd = "/tmp", .hist_cols = 2, .hist_cells = &cells }};
    const windows = [_]Window{.{ .zoomed = false, .active_pane = 7, .tree = "L", .panes = &panes, .name = "w" }};
    const sessions = [_]Session{.{ .name = "s", .group = "grp", .cols = 80, .rows = 24, .active_win = 0, .windows = &windows }};
    const bytes = try encode(a, .{ .sessions = &sessions });
    defer a.free(bytes);
    // Walk every allocation point: decode must free everything it allocated,
    // even when it fails midway (returns null).
    var fail: usize = 0;
    while (true) : (fail += 1) {
        var fa = std.testing.FailingAllocator.init(a, .{ .fail_index = fail });
        const al = fa.allocator();
        if (decode(al, bytes)) |snap| freeSnapshot(al, snap);
        try std.testing.expectEqual(fa.allocated_bytes, fa.freed_bytes);
        if (!fa.has_induced_failure) break;
    }
}

test "fuzz: decode survives mutated and random bytes without leaks" {
    const a = std.testing.allocator;
    const cells = [_]Cell{ .{ .cp = 'A', .fg = 1, .bg = 0, .attrs = 0 }, .{ .cp = 0x1F600, .fg = 0, .bg = 2, .attrs = 0 } };
    const panes = [_]Pane{.{ .id = 7, .grid_cols = 4, .grid_rows = 2, .cwd = "/tmp", .hist_cols = 2, .hist_cells = &cells }};
    const tree = [_]u8{ 0x00, 7, 0, 0, 0 };
    const windows = [_]Window{.{ .zoomed = false, .active_pane = 7, .tree = &tree, .panes = &panes }};
    const sessions = [_]Session{.{ .name = "main", .group = "team", .cols = 80, .rows = 24, .active_win = 0, .windows = &windows }};
    const payload = try encode(a, Snapshot{ .sessions = &sessions });
    defer a.free(payload);
    var prng = std.Random.DefaultPrng.init(0x5a7e);
    const rnd = prng.random();
    var buf: [256]u8 = undefined;
    var it: usize = 0;
    while (it < 500) : (it += 1) {
        const n = rnd.intRangeAtMost(usize, 0, @min(payload.len, buf.len));
        @memcpy(buf[0..n], payload[0..n]);
        if (rnd.boolean()) {
            const flips = rnd.intRangeAtMost(usize, 1, 5);
            if (n > 0) {
                for (0..flips) |_| buf[rnd.intRangeLessThan(usize, 0, n)] = rnd.int(u8);
            }
        } else {
            for (buf[0..n]) |*b| b.* = rnd.int(u8);
        }
        if (decode(a, buf[0..n])) |snap| freeSnapshot(a, snap);
    }
}
