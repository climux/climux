//! Minimal VT grid emulator (MVP subset per plan). Pure: bytes in, cells out.
//! Device-status replies are appended to a caller-provided buffer.
const std = @import("std");

pub const Cell = struct {
    cp: u21 = ' ',
    fg: u16 = 0xFFFF, // 0xFFFF = default, else palette index 0..255
    bg: u16 = 0xFFFF,
    attrs: u8 = 0, // bit0 bold, bit1 reverse, bit2 underline
};
pub const attr_bold: u8 = 1;
pub const attr_reverse: u8 = 2;
pub const attr_underline: u8 = 4;

const State = enum { ground, esc, csi, osc, osc_esc, dcs, esc_skip, hash_skip };

pub const Grid = struct {
    alloc: std.mem.Allocator,
    cols: usize,
    rows: usize,
    cells: []Cell,
    saved_main: ?[]Cell = null,
    saved_cx: usize = 0,
    saved_cy: usize = 0,
    cx: usize = 0,
    cy: usize = 0,
    cur_fg: u16 = 0xFFFF,
    cur_bg: u16 = 0xFFFF,
    cur_attrs: u8 = 0,
    scroll_top: usize = 0,
    scroll_bottom: usize,
    alt: bool = false,
    pending_wrap: bool = false,
    state: State = .ground,
    csi_buf: [64]u8 = undefined,
    csi_len: usize = 0,
    csi_private: bool = false,
    esc_intermediate: bool = false,
    utf8_buf: [4]u8 = undefined,
    utf8_len: usize = 0,
    utf8_need: usize = 0,

    pub fn init(alloc: std.mem.Allocator, cols: usize, rows: usize) !*Grid {
        const c = max(cols, 1);
        const r = max(rows, 1);
        const g = try alloc.create(Grid);
        g.* = .{ .alloc = alloc, .cols = c, .rows = r, .cells = try alloc.alloc(Cell, c * r), .scroll_bottom = r - 1 };
        @memset(g.cells, .{});
        return g;
    }
    pub fn deinit(g: *Grid) void {
        g.alloc.free(g.cells);
        if (g.saved_main) |s| g.alloc.free(s);
        g.alloc.destroy(g);
    }
    fn max(a: usize, b: usize) usize { return if (a > b) a else b; }

    pub fn cellAt(g: *Grid, x: usize, y: usize) Cell {
        if (x >= g.cols or y >= g.rows) return .{};
        return g.cells[y * g.cols + x];
    }
    fn blank(g: *Grid) Cell { return .{ .fg = g.cur_fg, .bg = g.cur_bg, .attrs = g.cur_attrs & attr_reverse }; }

    fn resizeCopy(alloc: std.mem.Allocator, old: []const Cell, oc: usize, c: usize, r: usize, orows: usize) ![]Cell {
        const cells = try alloc.alloc(Cell, c * r);
        @memset(cells, .{});
        const cc = @min(oc, c);
        const rr = @min(orows, r);
        for (0..rr) |y| @memcpy(cells[y * c .. y * c + cc], old[y * oc .. y * oc + cc]);
        return cells;
    }
    pub fn resize(g: *Grid, cols: usize, rows: usize) !void {
        const c = max(cols, 1);
        const r = max(rows, 1);
        if (c == g.cols and r == g.rows) return;
        const nc = try resizeCopy(g.alloc, g.cells, g.cols, c, r, g.rows);
        g.alloc.free(g.cells);
        g.cells = nc;
        if (g.saved_main) |s| {
            const ns = try resizeCopy(g.alloc, s, g.cols, c, r, g.rows);
            g.alloc.free(s);
            g.saved_main = ns;
        }
        g.cols = c; g.rows = r;
        g.cx = @min(g.cx, c - 1); g.cy = @min(g.cy, r - 1);
        g.scroll_top = 0; g.scroll_bottom = r - 1;
        g.pending_wrap = false;
    }

    fn scrollUp(g: *Grid, top: usize, bottom: usize, n: usize) void {
        if (bottom >= g.rows or top > bottom) return;
        const k = @min(n, bottom - top + 1);
        const w = g.cols;
        for (top..bottom + 1 - k) |y| {
            @memcpy(g.cells[y * w .. (y + 1) * w], g.cells[(y + k) * w .. (y + k + 1) * w]);
        }
        for (bottom + 1 - k..bottom + 1) |y| @memset(g.cells[y * w .. (y + 1) * w], .{});
    }
    fn scrollDown(g: *Grid, top: usize, bottom: usize, n: usize) void {
        if (bottom >= g.rows or top > bottom) return;
        const k = @min(n, bottom - top + 1);
        const w = g.cols;
        var y = bottom + 1 - k;
        while (y > top) : (y -= 1) {
            @memcpy(g.cells[y * w .. (y + 1) * w], g.cells[(y - k) * w .. (y - k + 1) * w]);
        }
        for (top..top + k) |yy| @memset(g.cells[yy * w .. (yy + 1) * w], .{});
    }
    fn linefeed(g: *Grid) void {
        if (g.cy == g.scroll_bottom) g.scrollUp(g.scroll_top, g.scroll_bottom, 1)
        else if (g.cy + 1 < g.rows) g.cy += 1;
    }
    fn reverseIndex(g: *Grid) void {
        if (g.cy == g.scroll_top) g.scrollDown(g.scroll_top, g.scroll_bottom, 1)
        else if (g.cy > 0) g.cy -= 1;
    }
    fn putCp(g: *Grid, cp: u21) void {
        if (g.pending_wrap) {
            g.pending_wrap = false;
            g.cx = 0;
            g.linefeed();
        }
        if (g.cx >= g.cols) { g.pending_wrap = true; return; }
        if (g.cy >= g.rows) return;
        g.cells[g.cy * g.cols + g.cx] = .{ .cp = cp, .fg = g.cur_fg, .bg = g.cur_bg, .attrs = g.cur_attrs };
        g.cx += 1;
        if (g.cx >= g.cols) { g.cx = g.cols - 1; g.pending_wrap = true; }
    }
    fn eraseRange(g: *Grid, from: usize, to_excl: usize) void {
        for (from..@min(to_excl, g.cells.len)) |i| g.cells[i] = g.blank();
    }

    fn enterAlt(g: *Grid) !void {
        if (g.alt) return;
        const s = try g.alloc.alloc(Cell, g.cells.len);
        @memcpy(s, g.cells);
        if (g.saved_main) |old| g.alloc.free(old);
        g.saved_main = s;
        g.saved_cx = g.cx; g.saved_cy = g.cy;
        @memset(g.cells, .{});
        g.alt = true;
        g.cx = 0; g.cy = 0; g.pending_wrap = false;
        g.scroll_top = 0; g.scroll_bottom = g.rows - 1;
    }
    fn exitAlt(g: *Grid) void {
        if (!g.alt) return;
        if (g.saved_main) |s| {
            @memcpy(g.cells, s);
            g.alloc.free(s);
            g.saved_main = null;
        } else @memset(g.cells, .{});
        g.alt = false;
        g.cx = @min(g.cols - 1, g.saved_cx); g.cy = @min(g.rows - 1, g.saved_cy); g.pending_wrap = false;
        g.scroll_top = 0; g.scroll_bottom = g.rows - 1;
    }
    fn resetAll(g: *Grid) void {
        @memset(g.cells, .{});
        if (g.saved_main) |s| { g.alloc.free(s); g.saved_main = null; }
        g.alt = false; g.cx = 0; g.cy = 0;
        g.cur_fg = 0xFFFF; g.cur_bg = 0xFFFF; g.cur_attrs = 0;
        g.scroll_top = 0; g.scroll_bottom = g.rows - 1;
        g.pending_wrap = false;
    }

    fn sgr(g: *Grid, params: []const i32) void {
        var ps: [32]i32 = [_]i32{0} ** 32;
        const n = @min(params.len, ps.len);
        @memcpy(ps[0..n], params[0..n]);
        if (n == 0) { g.applySgr(&.{0}); return; }
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const v = ps[i];
            switch (v) {
                0 => { g.cur_fg = 0xFFFF; g.cur_bg = 0xFFFF; g.cur_attrs = 0; },
                1 => g.cur_attrs |= attr_bold,
                4 => g.cur_attrs |= attr_underline,
                7 => g.cur_attrs |= attr_reverse,
                22 => g.cur_attrs &= ~(attr_bold),
                24 => g.cur_attrs &= ~(attr_underline),
                27 => g.cur_attrs &= ~(attr_reverse),
                30...37 => g.cur_fg = @intCast(v - 30),
                38, 48 => {
                    const is_fg = v == 38;
                    if (i + 2 < n and ps[i + 1] == 5) {
                        const idx: u16 = @intCast(@max(0, @min(255, ps[i + 2])));
                        if (is_fg) g.cur_fg = idx else g.cur_bg = idx;
                        i += 2;
                    } else if (i + 4 < n and ps[i + 1] == 2) {
                        i += 4; // truecolor: stored as default (deferred per plan)
                    } else if (i + 1 < n) i += 1;
                },
                39 => g.cur_fg = 0xFFFF,
                40...47 => g.cur_bg = @intCast(v - 40),
                49 => g.cur_bg = 0xFFFF,
                90...97 => g.cur_fg = @intCast(v - 90 + 8),
                100...107 => g.cur_bg = @intCast(v - 100 + 8),
                else => {},
            }
        }
    }
    fn applySgr(g: *Grid, params: []const i32) void { g.sgr(params); }

    fn csiParams(g: *Grid, buf: []i32) usize {
        // parse g.csi_buf[0..csi_len] split on ';' or ':'; empty fields = 0
        var count: usize = 0;
        var cur: i32 = 0;
        var has: bool = false;
        var i: usize = 0;
        while (i <= g.csi_len) : (i += 1) {
            const ch: u8 = if (i < g.csi_len) g.csi_buf[i] else ';';
            if (ch == ';' or ch == ':') {
                if (count < buf.len) buf[count] = if (has) cur else 0;
                count += 1; cur = 0; has = false;
            } else if (ch >= '0' and ch <= '9') { has = true; cur = cur * 10 + @as(i32, ch - '0'); }
            // '?' handled via csi_private; other bytes ignored
        }
        return @min(count, buf.len);
    }
    fn paramOr(params: []const i32, idx: usize, dflt: i32) i32 {
        if (idx >= params.len) return dflt;
        return if (params[idx] == 0) dflt else params[idx];
    }

    fn csiFinal(g: *Grid, final: u8, resp: *std.ArrayList(u8), alloc: std.mem.Allocator) !void {
        var pbuf: [32]i32 = undefined;
        const n = g.csiParams(&pbuf);
        const params = pbuf[0..n];
        const p0 = paramOr(params, 0, 1);
        switch (final) {
            'A' => g.cy = g.cy -| @as(usize, @intCast(@max(0, p0))),
            'B' => g.cy = @min(g.rows - 1, g.cy + @as(usize, @intCast(@max(0, p0)))),
            'C' => g.cx = @min(g.cols - 1, g.cx + @as(usize, @intCast(@max(0, p0)))),
            'D' => g.cx = g.cx -| @as(usize, @intCast(@max(0, p0))),
            'E' => { g.cy = @min(g.rows - 1, g.cy + @as(usize, @intCast(@max(0, p0)))); g.cx = 0; },
            'F' => { g.cy = g.cy -| @as(usize, @intCast(@max(0, p0))); g.cx = 0; },
            'G' => g.cx = @min(g.cols - 1, @as(usize, @intCast(@max(0, p0))) -| 1),
            'd' => g.cy = @min(g.rows - 1, @as(usize, @intCast(@max(0, p0))) -| 1),
            'H', 'f' => {
                const row = paramOr(params, 0, 1);
                const col = if (params.len > 1) paramOr(params, 1, 1) else 1;
                g.cy = @min(g.rows - 1, @as(usize, @intCast(@max(0, row))) -| 1);
                g.cx = @min(g.cols - 1, @as(usize, @intCast(@max(0, col))) -| 1);
            },
            'J' => {
                const mode = if (params.len > 0 and n > 0) params[0] else 0;
                switch (mode) {
                    0 => g.eraseRange(g.cy * g.cols + g.cx, g.cells.len),
                    1 => g.eraseRange(0, g.cy * g.cols + g.cx + 1),
                    else => g.eraseRange(0, g.cells.len),
                }
            },
            'K' => {
                const mode = if (n > 0) params[0] else 0;
                switch (mode) {
                    0 => g.eraseRange(g.cy * g.cols + g.cx, (g.cy + 1) * g.cols),
                    1 => g.eraseRange(g.cy * g.cols, g.cy * g.cols + g.cx + 1),
                    else => g.eraseRange(g.cy * g.cols, (g.cy + 1) * g.cols),
                }
            },
            'L' => { const cnt: usize = @intCast(@max(0, p0)); g.scrollDown(g.cy, g.scroll_bottom, cnt); },
            'M' => { const cnt: usize = @intCast(@max(0, p0)); g.scrollUp(g.cy, g.scroll_bottom, cnt); },
            'P' => {
                const cnt: usize = @min(g.cols - g.cx, @as(usize, @intCast(@max(0, p0))));
                const base = g.cy * g.cols;
                if (cnt > 0) {
                    std.mem.copyForwards(Cell, g.cells[base + g.cx .. base + g.cols - cnt], g.cells[base + g.cx + cnt .. base + g.cols]);
                    for (g.cols - cnt..g.cols) |x| g.cells[base + x] = g.blank();
                }
            },
            '@' => {
                const cnt: usize = @min(g.cols - g.cx, @as(usize, @intCast(@max(0, p0))));
                const base = g.cy * g.cols;
                if (cnt > 0) {
                    std.mem.copyBackwards(Cell, g.cells[base + g.cx + cnt .. base + g.cols], g.cells[base + g.cx .. base + g.cols - cnt]);
                    for (g.cx..g.cx + cnt) |x| g.cells[base + x] = g.blank();
                }
            },
            'S' => g.scrollUp(g.scroll_top, g.scroll_bottom, @intCast(@max(0, p0))),
            'T' => g.scrollDown(g.scroll_top, g.scroll_bottom, @intCast(@max(0, p0))),
            'X' => {
                const cnt: usize = @min(g.cols - g.cx, @as(usize, @intCast(@max(0, p0))));
                for (g.cx..g.cx + cnt) |x| g.cells[g.cy * g.cols + x] = g.blank();
            },
            'm' => if (!g.csi_private) g.sgr(params),
            'r' => {
                if (!g.csi_private) {
                    var top: usize = 0;
                    var bot: usize = g.rows - 1;
                    if (n > 0 and params[0] > 0) top = @min(g.rows - 1, @as(usize, @intCast(params[0])) - 1);
                    if (n > 1 and params[1] > 0) bot = @min(g.rows - 1, @as(usize, @intCast(params[1])) - 1);
                    if (top < bot) { g.scroll_top = top; g.scroll_bottom = bot; }
                    g.cx = 0; g.cy = 0; g.pending_wrap = false;
                }
            },
            's' => { g.saved_cx = g.cx; g.saved_cy = g.cy; },
            'u' => { g.cx = @min(g.cols - 1, g.saved_cx); g.cy = @min(g.rows - 1, g.saved_cy); },
            'h', 'l' => {
                if (g.csi_private) {
                    const on = final == 'h';
                    for (params) |mode| {
                        switch (mode) {
                            47, 1047, 1049 => if (on) try g.enterAlt() else g.exitAlt(),
                            else => {},
                        }
                    }
                }
            },
            'n' => {
                if (n > 0 and params[0] == 6) {
                    var tmp: [32]u8 = undefined;
                    const s = std.fmt.bufPrint(&tmp, "\x1b[{d};{d}R", .{ g.cy + 1, g.cx + 1 }) catch "";
                    try resp.appendSlice(alloc, s);
                } else if (n > 0 and params[0] == 5) {
                    try resp.appendSlice(alloc, "\x1b[0n");
                }
            },
            else => {},
        }
        g.pending_wrap = false;
    }

    pub fn feed(g: *Grid, data: []const u8, resp: *std.ArrayList(u8)) !void {
        const alloc = g.alloc;
        for (data) |b| {
            switch (g.state) {
                .ground => {
                    if (g.utf8_need > 0) {
                        if (b & 0xC0 == 0x80) {
                            g.utf8_buf[g.utf8_len] = b; g.utf8_len += 1;
                            if (g.utf8_len == g.utf8_need) {
                                const cp = std.unicode.utf8Decode(g.utf8_buf[0..g.utf8_len]) catch '?';
                                g.utf8_need = 0; g.utf8_len = 0;
                                g.putCp(cp);
                            }
                            continue;
                        }
                        g.utf8_need = 0; g.utf8_len = 0;
                        // fall through to handle b fresh
                    }
                    switch (b) {
                        0x1B => g.state = .esc,
                        '\r' => { g.cx = 0; g.pending_wrap = false; },
                        '\n', 0x0B, 0x0C => { g.linefeed(); g.pending_wrap = false; },
                        0x08 => { if (g.cx > 0) g.cx -= 1; g.pending_wrap = false; },
                        '\t' => { g.cx = @min(g.cols - 1, (g.cx / 8 + 1) * 8); g.pending_wrap = false; },
                        0...0x07, 0x0E...0x1A, 0x1C...0x1F, 0x7F => {},
                        else => {
                            const need: usize = if (b < 0x80) 1 else if (b & 0xE0 == 0xC0) 2 else if (b & 0xF0 == 0xE0) 3 else if (b & 0xF8 == 0xF0) 4 else 1;
                            if (need == 1) g.putCp(b) else { g.utf8_buf[0] = b; g.utf8_len = 1; g.utf8_need = need; }
                        },
                    }
                },
                .esc => {
                    switch (b) {
                        '[' => { g.state = .csi; g.csi_len = 0; g.csi_private = false; },
                        ']' => g.state = .osc,
                        'P', 'X', '^', '_' => g.state = .dcs,
                        '(', ')', '*', '+', '-', '.', '/', '#' => g.state = .esc_skip,
                        'c' => { g.resetAll(); g.state = .ground; },
                        'D' => { g.linefeed(); g.state = .ground; },
                        'E' => { g.cx = 0; g.linefeed(); g.state = .ground; },
                        'M' => { g.reverseIndex(); g.state = .ground; },
                        '7' => { g.saved_cx = g.cx; g.saved_cy = g.cy; g.state = .ground; },
                        '8' => { g.cx = @min(g.cols - 1, g.saved_cx); g.cy = @min(g.rows - 1, g.saved_cy); g.state = .ground; },
                        0x20...0x22, 0x24...0x27, 0x2C => { g.esc_intermediate = true; }, // stay in esc until final
                        else => g.state = .ground,
                    }
                },
                .esc_skip => g.state = .ground,
                .hash_skip => g.state = .ground,
                .osc => {
                    if (b == 0x07) g.state = .ground
                    else if (b == 0x1B) g.state = .osc_esc;
                },
                .osc_esc => g.state = .ground,
                .dcs => {
                    if (b == 0x1B) g.state = .osc_esc;
                }, // ST approx: ESC \ consumed as ground next byte ignored-ish
                .csi => {
                    if (b >= 0x40 and b <= 0x7E) {
                        try g.csiFinal(b, resp, alloc);
                        g.state = .ground;
                    } else if (b == '?') {
                        g.csi_private = true;
                        if (g.csi_len < g.csi_buf.len) { g.csi_buf[g.csi_len] = b; g.csi_len += 1; }
                    } else if (g.csi_len < g.csi_buf.len) {
                        g.csi_buf[g.csi_len] = b; g.csi_len += 1;
                    }
                },
            }
        }
    }
};

fn lineStr(g: *Grid, y: usize, buf: []u8) []const u8 {
    var n: usize = 0;
    for (0..g.cols) |x| {
        const cp = g.cellAt(x, y).cp;
        if (cp == 0) continue;
        const enc = std.unicode.utf8Encode(cp, buf[n..]) catch continue;
        n += enc;
    }
    return buf[0..n];
}

fn trimmed(g: *Grid, y: usize, buf: []u8) []const u8 {
    const s = lineStr(g, y, buf);
    return std.mem.trimEnd(u8, s, " ");
}

test "print, CR, LF, BS, TAB" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 10, 3);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("ab\tc\rX\x08Y\nz", &resp);
    var buf: [128]u8 = undefined;
    // ab, tab->col8 c, CR, X overwrites a, BS, Y overwrites X.
    try std.testing.expectEqualStrings("Yb      c", trimmed(g, 0, &buf));
    try std.testing.expectEqualStrings(" z", trimmed(g, 1, &buf));
}

test "CUP, SGR 256, erase line/display" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 8, 3);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("\x1b[2;3Hhi\x1b[38;5;200mZ", &resp);
    try std.testing.expectEqual(@as(u21, 'h'), g.cellAt(2, 1).cp);
    try std.testing.expectEqual(@as(u21, 'Z'), g.cellAt(4, 1).cp);
    try std.testing.expectEqual(@as(u16, 200), g.cellAt(4, 1).fg);
    try std.testing.expectEqual(@as(u16, 0xFFFF), g.cellAt(2, 1).fg);
    try g.feed("\x1b[2K", &resp); // erase whole line 2
    try std.testing.expectEqual(@as(u21, ' '), g.cellAt(2, 1).cp);
    try g.feed("Q\x1b[3J\x1b[2J!", &resp); // J clears all, then ! at cursor
    for (0..g.rows) |y| {
        for (0..g.cols) |x| {
            if (y == 1 and x == 6) continue;
            try std.testing.expectEqual(@as(u21, ' '), g.cellAt(x, y).cp);
        }
    }
    try std.testing.expectEqual(@as(u21, '!'), g.cellAt(6, 1).cp);
}

test "scroll region + CPR + alt screen" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 6, 4);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    // region rows 2..3 (1-based), fill, LF at bottom scrolls within region only
    try g.feed("top\r\n\x1b[2;4r\x1b[2;1Haa\r\nbb\r\ncc", &resp);
    // cursor now bottom of region; one more LF scrolls region up
    try g.feed("\r\ndd", &resp);
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("top", trimmed(g, 0, &buf));
    try std.testing.expectEqualStrings("bb", trimmed(g, 1, &buf));
    try std.testing.expectEqualStrings("cc", trimmed(g, 2, &buf));
    try std.testing.expectEqualStrings("dd", trimmed(g, 3, &buf));
    try g.feed("\x1b[6n", &resp);
    try std.testing.expectEqualStrings("\x1b[4;3R", resp.items);
    resp.clearRetainingCapacity();
    try g.feed("\x1b[?1049halt\x1b[?1049l!", &resp);
    try std.testing.expectEqual(@as(u21, '!'), g.cellAt(2, 3).cp); // cursor saved on alt-enter, restored on exit
    try std.testing.expectEqualStrings("top", trimmed(g, 0, &buf));
    try std.testing.expectEqualStrings("bb", trimmed(g, 1, &buf));
}

test "wrap and scroll at bottom, utf8" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 3, 2);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("abcd\xc3\xa9f", &resp); // abc / d(é)f with wrap
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("abc", trimmed(g, 0, &buf));
    try std.testing.expectEqualStrings("d\xc3\xa9f", trimmed(g, 1, &buf));
    try g.feed("g", &resp); // wraps, scrolls
    try std.testing.expectEqualStrings("d\xc3\xa9f", trimmed(g, 0, &buf));
    try std.testing.expectEqualStrings("g", trimmed(g, 1, &buf));
}
