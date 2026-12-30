//! Minimal VT grid emulator (MVP subset per plan). Pure: bytes in, cells out.
//! Device-status replies are appended to a caller-provided buffer.
const std = @import("std");

pub const default_color: u32 = 0xFFFF_FFFF;
pub const rgb_flag: u32 = 0x8000_0000;
pub const Cell = struct {
    cp: u21 = ' ',
    fg: u32 = default_color, // default, palette 0..255, or rgb_flag|RGB
    bg: u32 = default_color,
    ul: u32 = default_color,
    attrs: u8 = 0, // bit0 bold bit1 reverse bit2 underline bit3 italic bit4 dim bit5 strike
    ul_style: u8 = 0, // SGR 4:x: 0/1 single, 2 double, 3 curly, 4 dotted, 5 dashed
    link: u16 = 0, // index into Grid.links (0 = none)
};
pub const attr_bold: u8 = 1;
pub const attr_reverse: u8 = 2;
pub const attr_underline: u8 = 4;
pub const attr_italic: u8 = 8;
pub const attr_dim: u8 = 16;
pub const attr_strike: u8 = 32;
pub const attr_overline: u8 = 64;
pub const attr_protected: u8 = 128;

/// Display width of a codepoint (0 combining/control, 2 wide, else 1).
pub fn cpWidth(cp: u21) u2 {
        if (cp < 0x20 or (cp >= 0x7f and cp < 0xa0)) return 0;
        if (cp < 0x300) return 1; // fast path ASCII/Latin/common
        // Combining marks (rough, small): zero width
        if ((cp >= 0x0300 and cp <= 0x036F) or (cp >= 0x1AB0 and cp <= 0x1AFF) or (cp >= 0x1DC0 and cp <= 0x1DFF) or (cp >= 0x20D0 and cp <= 0x20FF) or (cp >= 0xFE20 and cp <= 0xFE2F)) return 0;
        // CJK / wide ranges (common cases)
        if ((cp >= 0x1100 and cp <= 0x115F) or (cp >= 0x2E80 and cp <= 0xA4CF) or (cp >= 0xAC00 and cp <= 0xD7A3) or (cp >= 0xF900 and cp <= 0xFAFF) or (cp >= 0xFE10 and cp <= 0xFE6F) or (cp >= 0xFF00 and cp <= 0xFF60) or (cp >= 0xFFE0 and cp <= 0xFFE6) or (cp >= 0x1F300 and cp <= 0x1FAFF) or (cp >= 0x20000 and cp <= 0x2FFFD)) return 2;
        return 1;
}

/// One graphics/image command, protocol-agnostic (kitty today, sixel and
/// others later). `ESC _ G key=value,... ; payload ESC \` is the kitty form.
pub const GraphicsCmd = struct {
    action: u8 = 0, // a
    delete: u8 = 0, // d: what a delete removes (A = placements, i = image, ...)
    id: u32 = 0, // i
    placement: u32 = 0, // p
    cols: u16 = 0, // c
    rows: u16 = 0, // r
    src_w: u16 = 0, // s
    src_h: u16 = 0, // v
    x_off: u16 = 0, // x
    y_off: u16 = 0, // y
    z: i32 = 0, // z
    format: u8 = 0, // f
    quiet: u8 = 0, // q
    more: bool = false, // m
    no_cursor: bool = false, // C
};

/// Parse a `key=value,...` graphics header (kitty syntax); null when malformed.
pub fn parseGraphicsHeader(header: []const u8) ?GraphicsCmd {
    var cmd = GraphicsCmd{};
    var it = std.mem.splitScalar(u8, header, ',');
    while (it.next()) |kv| {
        if (kv.len == 0) continue;
        if (kv.len < 3 or kv[1] != '=') return null;
        if (kv[0] == 'a' or kv[0] == 'd') { // action/delete are letters (T, q, d, A, ...)
            if (kv[0] == 'a') cmd.action = kv[2] else cmd.delete = kv[2];
            continue;
        }
        if (kv[0] == 'z') { // z-index may be negative
            cmd.z = std.fmt.parseInt(i32, kv[2..], 10) catch return null;
            continue;
        }
        switch (kv[0]) {
            'i', 'p', 'c', 'r', 's', 'v', 'x', 'y', 'f', 'q', 'm', 'C' => {},
            else => continue, // t (medium) and future keys: ignore
        }
        const v = std.fmt.parseInt(u32, kv[2..], 10) catch return null;
        switch (kv[0]) {
            'i' => cmd.id = v,
            'p' => cmd.placement = v,
            'c' => cmd.cols = std.math.cast(u16, v) orelse return null,
            'r' => cmd.rows = std.math.cast(u16, v) orelse return null,
            's' => cmd.src_w = std.math.cast(u16, v) orelse return null,
            'v' => cmd.src_h = std.math.cast(u16, v) orelse return null,
            'x' => cmd.x_off = std.math.cast(u16, v) orelse return null,
            'y' => cmd.y_off = std.math.cast(u16, v) orelse return null,
            'f' => cmd.format = std.math.cast(u8, v) orelse return null,
            'q' => cmd.quiet = std.math.cast(u8, v) orelse return null,
            'm' => cmd.more = v == 1,
            'C' => cmd.no_cursor = v == 1,
            else => {}, // t (medium), and future keys
        }
    }
    return cmd;
}

/// An image placed in the grid by a graphics command. The placement is
/// anchored to an absolute line id; the pixels live in `ImageData` by id.
pub const ImagePlacement = struct {
    id: u32 = 0,
    placement: u32 = 0, // p: a placement of the same image can be shown more than once
    line: usize = 0, // absolute line id (history + grid); snapshot: visible row
    hidden: u16 = 0, // rows scrolled off above the viewport (snapshot only)
    col: u16 = 0,
    cols: u16 = 0,
    rows: u16 = 0,
};

/// One image's payload, kept verbatim (base64, as the app sent it) so the
/// client can re-emit it to the outer terminal without decoding.
pub const ImageData = struct {
    id: u32 = 0,
    format: u8 = 0, // f: 24 RGB, 32 RGBA, 100 PNG
    src_w: u16 = 0, // s
    src_h: u16 = 0, // v
    partial: bool = false, // last chunk had m=1: the next one appends
    data: []u8 = &.{},
};

pub const image_cap: usize = 256 * 1024; // per image
pub const image_total_cap: usize = 1024 * 1024; // per grid
pub const sixel_format: u8 = 255; // ImageData.format marker for sixel payloads

/// Repair wide-char halves left without their partner in one line.
fn repairLine(cells: []Cell) void {
    var x: usize = 0;
    while (x < cells.len) : (x += 1) {
        if (cpWidth(cells[x].cp) == 2) {
            if (x + 1 < cells.len and cells[x + 1].cp == 0) {
                x += 1; // valid pair
                continue;
            }
            cells[x] = .{}; // lead without continuation
        } else if (cells[x].cp == 0 and (x == 0 or cpWidth(cells[x - 1].cp) != 2)) {
            cells[x] = .{}; // orphan continuation (column 0 has no lead in this row)
        }
    }
} // DECSCA-protected cell (selective erase skips it)

pub fn rgbColor(r: u8, g: u8, b: u8) u32 {
    return rgb_flag | (@as(u32, r) << 16) | (@as(u32, g) << 8) | @as(u32, b);
}
pub fn isRgb(c: u32) bool { return c & rgb_flag != 0 and c != default_color; }

/// One X11 color component (1-4 hex digits), scaled to 8 bits.
fn hexComponent(t: []const u8) ?u8 {
    if (t.len == 0 or t.len > 4) return null;
    var v: u32 = 0;
    for (t) |ch| {
        const d = std.fmt.charToDigit(ch, 16) catch return null;
        v = v * 16 + d;
    }
    const maxv: u32 = (@as(u32, 1) << @intCast(4 * t.len)) - 1;
    return @intCast((v * 255 + maxv / 2) / maxv);
}

/// `rgb:r/g/b`, `#RGB` or `#RRGGBB`.
fn parseColorSpec(spec: []const u8) ?u32 {
    if (std.mem.startsWith(u8, spec, "rgb:")) {
        const rest = spec["rgb:".len..];
        var it = std.mem.splitScalar(u8, rest, '/');
        const r = hexComponent(it.next() orelse return null) orelse return null;
        const gr = hexComponent(it.next() orelse return null) orelse return null;
        const b = hexComponent(it.next() orelse return null) orelse return null;
        if (it.next() != null) return null;
        return rgbColor(r, gr, b);
    }
    if (spec.len == 7 and spec[0] == '#') {
        const r = hexComponent(spec[1..3]) orelse return null;
        const gr = hexComponent(spec[3..5]) orelse return null;
        const b = hexComponent(spec[5..7]) orelse return null;
        return rgbColor(r, gr, b);
    }
    if (spec.len == 4 and spec[0] == '#') {
        const r = hexComponent(spec[1..2]) orelse return null;
        const gr = hexComponent(spec[2..3]) orelse return null;
        const b = hexComponent(spec[3..4]) orelse return null;
        return rgbColor(r, gr, b);
    }
    return null;
}
pub fn rgbR(c: u32) u8 { return @intCast((c >> 16) & 0xff); }
pub fn rgbG(c: u32) u8 { return @intCast((c >> 8) & 0xff); }
pub fn rgbB(c: u32) u8 { return @intCast(c & 0xff); }

/// Scrollback lines retained per server pane. Constant by decision (no config key).
pub const history_cap: usize = 2000; // default scrollback lines
pub const history_max: usize = 100000; // upper bound for the configurable limit

pub const PromptMark = struct { line: u64 = 0, kind: u8 = 0, exit_code: i16 = 0 }; // kind: 1=A 2=B 3=C 4=D

/// Mouse tracking bits (`Grid.mouse_mode`): what the pane app enabled via
/// DECSET/DECRST private modes.
pub const mouse_x10: u8 = 1 << 0; // 9: press only, X10 encoding
pub const mouse_button: u8 = 1 << 1; // 1000
pub const mouse_drag: u8 = 1 << 2; // 1002
pub const mouse_motion: u8 = 1 << 3; // 1003
pub const mouse_utf8: u8 = 1 << 4; // 1005
pub const mouse_sgr: u8 = 1 << 5; // 1006
pub const mouse_urxvt: u8 = 1 << 6; // 1015

/// Bounded ring of scrolled-off lines, embedded in Grid only for server panes.
/// Stores variable-width rows (trimmed trailing default cells) to keep memory low.
const HLine = struct {
    cells: []Cell = &[_]Cell{},
    len: u16 = 0, // logical width (<= cols)
    wrapped: bool = false,
};

fn isDefaultCell(cell: Cell) bool {
    return cell.cp == ' ' and cell.fg == default_color and cell.bg == default_color and cell.ul == default_color and cell.attrs == 0 and cell.link == 0;
}

fn trimLineEnd(src: []const Cell) usize {
    var end: usize = 0;
    for (src, 0..) |cell, i| {
        if (!isDefaultCell(cell)) end = i + 1;
    }
    // Never end on a wide-char lead whose continuation was trimmed off:
    // the renderer would see half a character.
    if (end > 0 and cpWidth(src[end - 1].cp) == 2) end -= 1;
    return end;
}

pub const History = struct {
    alloc: std.mem.Allocator,
    slots: []HLine,
    cols: usize, // logical line width
    cap: usize,
    max_cap: usize,
    head: usize = 0, // slot of the oldest retained line
    len: usize = 0, // retained lines, 0..cap
    total: u64 = 0, // lines ever pushed; monotonic, used for growth detection

    pub fn init(alloc: std.mem.Allocator, cap: usize, cols: usize) !History {
        const maxc = @max(cap, 1);
        const c = @min(maxc, @as(usize, 64)); // grow lazily to maxc
        const w = @max(cols, 1);
        const slots = try alloc.alloc(HLine, c);
        @memset(slots, .{});
        return .{ .alloc = alloc, .slots = slots, .cols = w, .cap = c, .max_cap = maxc };
    }
    pub fn deinit(h: *History) void {
        for (h.slots) |sl| if (sl.cells.len > 0) h.alloc.free(sl.cells);
        h.alloc.free(h.slots);
    }
    fn slotIdx(h: *History, i: usize) usize {
        return (h.head + i) % h.cap;
    }
    /// Line i in 0..len, 0 = oldest retained. Returns stored trimmed slice.
    pub fn line(h: *History, i: usize) []const Cell {
        return h.slots[h.slotIdx(i)].cells;
    }
    pub fn lineLen(h: *History, i: usize) usize {
        return h.slots[h.slotIdx(i)].len;
    }
    pub fn cellAt(h: *History, i: usize, x: usize) Cell {
        const sl = h.slots[h.slotIdx(i)];
        if (x < sl.cells.len) return sl.cells[x];
        return .{}; // padding past the stored (trimmed) line is blank, not a continuation
    }
    pub fn lineWrapped(h: *History, i: usize) bool { return h.slots[h.slotIdx(i)].wrapped; }
    fn grow(h: *History) void {
        if (h.cap >= h.max_cap) return;
        const new_cap = @min(h.cap * 2, h.max_cap);
        const slots = h.alloc.alloc(HLine, new_cap) catch return;
        @memset(slots, .{});
        for (0..h.len) |i| slots[i] = h.slots[h.slotIdx(i)];
        h.alloc.free(h.slots);
        h.slots = slots;
        h.cap = new_cap;
        h.head = 0;
    }
    fn freeSlot(h: *History, idx: usize) void {
        if (h.slots[idx].cells.len > 0) h.alloc.free(h.slots[idx].cells);
        h.slots[idx] = .{};
    }
    pub fn push(h: *History, src: []const Cell) void { h.pushWrapped(src, false); }
    pub fn pushWrapped(h: *History, src: []const Cell, wrapped: bool) void {
        if (h.len == h.cap and h.cap < h.max_cap) h.grow();
        const idx = h.slotIdx(h.len); // when full, this is head
        if (h.len == h.cap) {
            h.freeSlot(idx);
            h.head = (h.head + 1) % h.cap;
        } else {
            h.len += 1;
        }
        const n = @min(h.cols, src.len);
        const tlen = if (wrapped) n else trimLineEnd(src[0..n]);
        if (tlen == 0) {
            h.slots[idx] = .{ .cells = &[_]Cell{}, .len = @intCast(n), .wrapped = wrapped };
        } else {
            const copy = h.alloc.alloc(Cell, tlen) catch {
                h.slots[idx] = .{ .cells = &[_]Cell{}, .len = @intCast(n), .wrapped = wrapped };
                h.total += 1;
                return;
            };
            @memcpy(copy, src[0..tlen]);
            h.slots[idx] = .{ .cells = copy, .len = @intCast(n), .wrapped = wrapped };
        }
        h.total += 1;
    }
    pub fn clear(h: *History) void {
        for (0..h.len) |i| h.freeSlot(h.slotIdx(i));
        h.len = 0;
        h.head = 0;
    }

    /// Width change without reflow (truncate/pad logically). Used for alt-screen stability.
    pub fn resizeNoReflow(h: *History, new_cols: usize) !void {
        const nc = @max(new_cols, 1);
        if (nc == h.cols) return;
        if (h.len == 0) {
            h.cols = nc;
            return;
        }
        var any = false;
        for (0..h.len) |i| {
            if (h.slots[h.slotIdx(i)].cells.len > nc) {
                any = true;
                break;
            }
        }
        if (!any) {
            h.cols = nc;
            return;
        }
        // Allocate every truncated line before replacing any retained line so
        // an allocation failure leaves the history width and contents intact.
        const repl = try h.alloc.alloc(?[]Cell, h.len);
        defer h.alloc.free(repl);
        @memset(repl, null);
        errdefer for (repl) |opt| if (opt) |cells| if (cells.len > 0) h.alloc.free(cells);
        for (0..h.len) |i| {
            const idx = h.slotIdx(i);
            const sl = h.slots[idx];
            if (sl.cells.len <= nc) continue;
            const tlen = trimLineEnd(sl.cells[0..nc]);
            if (tlen == 0) {
                repl[i] = &[_]Cell{};
            } else {
                const copy = try h.alloc.alloc(Cell, tlen);
                @memcpy(copy, sl.cells[0..tlen]);
                repairLine(copy);
                repl[i] = copy;
            }
        }
        for (0..h.len) |i| {
            if (repl[i]) |cells| {
                const idx = h.slotIdx(i);
                if (h.slots[idx].cells.len > 0) h.alloc.free(h.slots[idx].cells);
                h.slots[idx].cells = cells;
            }
        }
        h.cols = nc;
    }

    /// Width change with basic soft-wrap reflow (keeps hard newlines).
    pub fn resize(h: *History, new_cols: usize) !void {
        const nc = @max(new_cols, 1);
        if (nc == h.cols) return;
        if (h.len == 0) { h.cols = nc; return; }
        var out = try History.init(h.alloc, h.max_cap, nc);
        errdefer out.deinit();
        var i: usize = 0;
        var logical = std.ArrayList(Cell).empty;
        defer logical.deinit(h.alloc);
        while (i < h.len) {
            logical.clearRetainingCapacity();
            while (true) {
                const wrapped = h.lineWrapped(i);
                const lcols: usize = @min(h.lineLen(i), h.cols);
                const end: usize = if (wrapped) lcols else blk: {
                    var e: usize = 0;
                    const src = h.line(i);
                    for (src, 0..) |c, x| { if (!isDefaultCell(c)) e = x + 1; }
                    break :blk e;
                };
                var x: usize = 0;
                while (x < end) : (x += 1) try logical.append(h.alloc, h.cellAt(i, x));
                i += 1;
                if (!wrapped or i >= h.len) break;
            }
            if (logical.items.len == 0) try logical.append(h.alloc, .{});
            var pos: usize = 0;
            var emitted = false;
            while (pos < logical.items.len or !emitted) {
                emitted = true;
                const remaining = logical.items.len - @min(pos, logical.items.len);
                var take = @min(nc, remaining);
                // Don't split a wide char across the wrap boundary.
                if (take > 1 and take < remaining) {
                    const last = logical.items[pos + take - 1];
                    const nextc = logical.items[pos + take];
                    if (nextc.cp == 0 and cpWidth(last.cp) == 2) take -= 1;
                }
                if (take == 0 and remaining > 0) take = 1;
                const continues = (pos + take) < logical.items.len;
                const chunk = logical.items[pos..][0..take];
                if (chunk.len > 0 and chunk[0].cp == 0) {
                    // Never start a line with a continuation: blank it and the
                    // lead it belonged to (the last cell of the previous line).
                    chunk[0] = .{};
                    if (out.len > 0) {
                        const prev = out.slots[out.slotIdx(out.len - 1)].cells;
                        if (prev.len > 0 and cpWidth(prev[prev.len - 1].cp) == 2) prev[prev.len - 1] = .{};
                    }
                }
                out.pushWrapped(chunk, continues);
                pos += take;
                if (take == 0) break;
                if (pos >= logical.items.len) break;
            }
        }
        const prev_total = h.total;
        for (h.slots) |sl| if (sl.cells.len > 0) h.alloc.free(sl.cells);
        h.alloc.free(h.slots);
        h.* = out;
        // `total` is monotonic (absolute line ids): reflow re-emits lines, so
        // keep the old count and add the new one instead of restarting at 0.
        h.total += prev_total;
        // A wide char never straddles a line boundary (the grid holds the same
        // invariant): with a 1-wide target a pair cannot fit, so drop both
        // halves (putCp renders it blank in a one-column grid too).
        for (0..h.len) |hi| {
            const cells = h.slots[h.slotIdx(hi)].cells;
            if (cells.len > 0 and cells[0].cp == 0) {
                cells[0] = .{};
                if (hi > 0) {
                    const prev = h.slots[h.slotIdx(hi - 1)].cells;
                    if (prev.len > 0 and cpWidth(prev[prev.len - 1].cp) == 2) prev[prev.len - 1] = .{};
                }
            }
        }
        for (0..h.len) |hi| repairLine(h.slots[h.slotIdx(hi)].cells);
    }

    fn histW16(b: *std.ArrayList(u8), a: std.mem.Allocator, v: u16) !void {
        var t: [2]u8 = undefined;
        std.mem.writeInt(u16, &t, v, .little);
        try b.appendSlice(a, &t);
    }

    fn histW32(b: *std.ArrayList(u8), a: std.mem.Allocator, v: u32) !void {
        var t: [4]u8 = undefined;
        std.mem.writeInt(u32, &t, v, .little);
        try b.appendSlice(a, &t);
    }

    /// Encode retained history lines for persistence:
    /// `[u32 len][u16 cols][len*cols cells][len wrap bytes]`; each cell is
    /// `[u32 cp][u32 fg][u32 bg][u32 ul][u8 attrs][u16 link]`.
    pub fn encode(h: *History) ![]u8 {
        var b = std.ArrayList(u8).empty;
        defer b.deinit(h.alloc);
        try histW32(&b, h.alloc, @intCast(h.len));
        try histW16(&b, h.alloc, @intCast(h.cols));
        for (0..h.len) |i| {
            for (0..h.cols) |x| {
                const cell = h.cellAt(i, x);
                try histW32(&b, h.alloc, @intCast(cell.cp));
                try histW32(&b, h.alloc, cell.fg);
                try histW32(&b, h.alloc, cell.bg);
                try histW32(&b, h.alloc, cell.ul);
                try b.appendSlice(h.alloc, &[_]u8{ cell.attrs, cell.ul_style });
                try histW16(&b, h.alloc, cell.link);
            }
        }
        for (0..h.len) |i| try b.append(h.alloc, @intFromBool(h.lineWrapped(i)));
        return b.toOwnedSlice(h.alloc);
    }

    /// Decode bytes produced by `History.encode`.
    pub fn decode(alloc: std.mem.Allocator, bytes: []const u8) !History {
        if (bytes.len < 6) return error.BadHistory;
        const len = std.mem.readInt(u32, bytes[0..4], .little);
        const cols = std.mem.readInt(u16, bytes[4..6], .little);
        if (cols == 0) return error.BadHistory;
        if (len > history_cap) return error.BadHistory;
        const cell_sz: usize = 20; // u32 cp + u32 fg + u32 bg + u32 ul + u8 attrs + u8 ul_style + u16 link
        const need = 6 + len * cols * cell_sz;
        if (bytes.len < need) return error.BadHistory;
        const has_wrap = bytes.len == need + len;
        if (bytes.len != need and !has_wrap) return error.BadHistory;
        var h = try History.init(alloc, history_cap, cols);
        errdefer h.deinit();
        var pos: usize = 6;
        for (0..len) |_| {
            const ln = try alloc.alloc(Cell, cols);
            defer alloc.free(ln);
            for (0..cols) |x| {
                if (pos + cell_sz > need) return error.BadHistory;
                const cp = std.mem.readInt(u32, bytes[pos..][0..4], .little);
                pos += 4;
                const fg = std.mem.readInt(u32, bytes[pos..][0..4], .little);
                pos += 4;
                const bg = std.mem.readInt(u32, bytes[pos..][0..4], .little);
                pos += 4;
                const ul = std.mem.readInt(u32, bytes[pos..][0..4], .little);
                pos += 4;
                const attrs = bytes[pos];
                pos += 1;
                const ul_style = bytes[pos];
                pos += 1;
                const link = std.mem.readInt(u16, bytes[pos..][0..2], .little);
                pos += 2;
                ln[x] = .{ .cp = @intCast(cp), .fg = fg, .bg = bg, .ul = ul, .attrs = attrs, .ul_style = ul_style, .link = link };
            }
            h.push(ln);
        }
        if (pos != need) return error.BadHistory;
        if (has_wrap) {
            for (0..len) |i| h.slots[h.slotIdx(i)].wrapped = bytes[need + i] != 0;
        }
        return h;
    }
};

fn rgbTo256(r: u8, g: u8, b: u8) u16 {
    if (r == g and g == b) {
        if (r < 8) return 16;
        if (r > 248) return 231;
        return @intCast(232 + (@as(u16, r) - 8) * 24 / 247);
    }
    const ri: u16 = @as(u16, r) * 5 / 255;
    const gi: u16 = @as(u16, g) * 5 / 255;
    const bi: u16 = @as(u16, b) * 5 / 255;
    return 16 + 36 * ri + 6 * gi + bi;
}

const State = enum { ground, esc, csi, osc, osc_esc, dcs, dcs_esc, esc_skip, hash_skip, esc_charset };
const SgrState = struct { fg: u32, bg: u32, ul: u32, ul_style: u8 = 0, attrs: u8 };

pub const Grid = struct {
    alloc: std.mem.Allocator,
    cols: usize,
    rows: usize,
    cells: []Cell,
    saved_main: ?[]Cell = null,
    saved_row_wrap: ?[]bool = null,
    saved_cx: usize = 0, // DECSC / CSI s (serialized in PaneSnap)
    saved_cy: usize = 0,
    saved_fg: u32 = default_color,
    saved_bg: u32 = default_color,
    saved_ul: u32 = default_color,
    saved_attrs: u8 = 0,
    saved_ul_style: u8 = 0,
    saved_autowrap: bool = true,
    saved_origin: bool = false,
    saved_g0_line_drawing: bool = false,
    saved_g1_line_drawing: bool = false,
    saved_g1_active: bool = false,
    saved_cursor_style: u8 = 0,
    saved_cursor_blink: bool = true,
    alt_cx: usize = 0, // alt-screen enter slot, independent of DECSC and CSI s
    alt_cy: usize = 0,
    alt_fg: u32 = default_color,
    alt_bg: u32 = default_color,
    alt_ul: u32 = default_color,
    alt_attrs: u8 = 0,
    alt_ul_style: u8 = 0,
    alt_autowrap: bool = true,
    alt_origin: bool = false,
    alt_g0_line_drawing: bool = false,
    alt_g1_line_drawing: bool = false,
    alt_g1_active: bool = false,
    cx: usize = 0,
    cy: usize = 0,
    cur_fg: u32 = default_color,
    cur_bg: u32 = default_color,
    cur_ul: u32 = default_color,
    cur_ul_style: u8 = 0, // SGR 4:x
    cur_attrs: u8 = 0,
    scroll_top: usize = 0,
    scroll_bottom: usize,
    alt: bool = false,
    mouse_mode: u8 = 0, // app-requested mouse tracking bits (mouse_* constants)
    pending_wrap: bool = false,
    autowrap: bool = true, // DECAWM ?7
    origin_mode: bool = false, // DECOM ?6
    cursor_visible: bool = true, // DECTCEM ?25
    bracketed_paste: bool = false, // ?2004
    focus_events: bool = false, // ?1004
    sync_update: bool = false, // ?2026 (buffered by caller; we track for DECRQM)
    sync_seen: bool = false, // set when 2026 turned on; caller clears after snapshot
    alt_scroll: bool = false, // ?1007 alternate scroll (wheel -> arrows on the alt screen)
    reverse_video: bool = false, // ?5 DECSCNM: invert the screen at draw
    mouse_pixels: bool = false, // ?1016 SGR-pixels mouse requested
    deccolm: bool = false, // ?3 132-column mode (tracked, not applied)
    palette: [256]u32 = [_]u32{0} ** 256, // OSC 4 overrides (0 = terminal default)
    images: std.ArrayList(ImagePlacement) = .empty, // kitty graphics placements
    saved_images: ?[]ImagePlacement = null, // main-screen placements while in alt screen
    image_data: std.ArrayList(ImageData) = .empty, // payloads by id
    gfx_payload: std.ArrayList(u8) = .empty, // payload of the APC/DCS in flight
    gfx_in_payload: bool = false,
    gfx_last_id: u32 = 0, // id of the last transmission, for header-less chunks
    sixel: bool = false, // the DCS in flight is a sixel image
    gfx_next_id: u32 = 1, // synthetic ids for sixel images (they carry none)
    reverse_wrap: bool = false, // ?45 BS at column 0 wraps to the previous line
    protected_mode: bool = false, // DECSCA state for newly written cells
    dec_lrmm: bool = false, // ?69 left/right margin mode (tracked, margins not applied)
    meta_sends_esc: bool = false, // ?1034 meta key sends escape (input is client-side)
    bell_control: bool = false, // ?1042 bell control (tracked)
    color_scheme_notify: bool = false, // ?2031 report color-scheme changes
    irm: bool = false, // IRM mode 4
    lnm: bool = false, // LNM mode 20
    last_cp: u21 = ' ', // for REP (CSI b)
    sgr_stack: [16]SgrState = [_]SgrState{.{ .fg = default_color, .bg = default_color, .ul = default_color, .attrs = 0 }} ** 16,
    sgr_stack_len: u8 = 0,
    clipboard: ?[]u8 = null, // OSC 52 set (decoded), drained by server
    clipboard_read: bool = false, // allow OSC 52 read queries (?); default write-only
    prompt_marks: [64]PromptMark = [_]PromptMark{.{}} ** 64,
    prompt_mark_len: u8 = 0,
    history: ?History = null, // enabled only for server-side panes
    history_limit: usize = history_cap, // scrollback lines, from the history-limit config key
    links: std.ArrayList([]u8) = .empty, // 1-based ids stored in Cell.link (0 = none)
    cur_link: u16 = 0,
    title: []u8 = &.{}, // OSC 0/2
    notify: bool = false, // OSC 9 desktop notification pending (server forwards a bell)
    cwd: []u8 = &.{}, // OSC 7 file URI path (shell integration), preferred over /proc
    title_stack: std.ArrayList([]u8) = .empty, // CSI 22;0t push / 23;0t pop
    modify_other_keys: u8 = 0, // CSI > 4;Ps m
    kitty_kbd_flags: u16 = 0,
    kitty_kbd_stack: [16]u16 = [_]u16{0} ** 16,
    kitty_kbd_stack_len: u8 = 0,
    state: State = .ground,
    csi_buf: [64]u8 = undefined,
    csi_len: usize = 0,
    csi_private: bool = false, // CSI body began with '?'
    csi_special: bool = false, // CSI body holds a private/intermediate byte: < = > or 0x20-0x2F
    csi_dollar: bool = false, // '$' intermediate seen (DECRQM)
    csi_space: bool = false, // ' ' intermediate seen (DECSCUSR)
    csi_sub: [32]bool = [_]bool{false} ** 32, // param i was joined with ':'
    esc_intermediate: bool = false,
    utf8_buf: [4]u8 = undefined,
    utf8_len: usize = 0,
    utf8_need: usize = 0,
    cursor_style: u8 = 0, // DECSCUSR Ps
    cursor_blink: bool = true, // ?12
    osc_buf: [1024]u8 = undefined,
    osc_len: usize = 0,
    apc_state: u8 = 0, // 0 none, 1 APC started, 2 graphics header (kitty `ESC _ G`)
    dcs_buf: [128]u8 = undefined,
    dcs_len: usize = 0,
    tab_stops: []bool = &.{},
    row_wrap: []bool = &.{}, // per-row: soft-wrapped into next row
    g0_line_drawing: bool = false,
    g1_line_drawing: bool = false,
    g1_active: bool = false, // SO/SI
    charset_target: u8 = 0, // 0=G0 1=G1

    pub fn init(alloc: std.mem.Allocator, cols: usize, rows: usize) !*Grid {
        const c = max(cols, 1);
        const r = max(rows, 1);
        const g = try alloc.create(Grid);
        errdefer alloc.destroy(g);
        g.* = .{ .alloc = alloc, .cols = c, .rows = r, .cells = try alloc.alloc(Cell, c * r), .scroll_bottom = r - 1 };
        errdefer alloc.free(g.cells);
        @memset(g.cells, .{});
        g.tab_stops = try alloc.alloc(bool, c);
        errdefer alloc.free(g.tab_stops);
        g.resetTabStops();
        g.row_wrap = try alloc.alloc(bool, r);
        @memset(g.row_wrap, false);
        return g;
    }
    pub fn deinit(g: *Grid) void {
        g.alloc.free(g.cells);
        if (g.saved_main) |s| g.alloc.free(s);
        if (g.saved_row_wrap) |rw| g.alloc.free(rw);
        if (g.clipboard) |c| g.alloc.free(c);
        for (g.links.items) |s| g.alloc.free(s);
        g.links.deinit(g.alloc);
        g.images.deinit(g.alloc);
        if (g.saved_images) |im| g.alloc.free(im);
        for (g.image_data.items) |imd| g.alloc.free(imd.data);
        g.image_data.deinit(g.alloc);
        g.gfx_payload.deinit(g.alloc);
        if (g.title.len > 0) g.alloc.free(g.title);
        if (g.cwd.len > 0) g.alloc.free(g.cwd);
        for (g.title_stack.items) |t| g.alloc.free(t);
        g.title_stack.deinit(g.alloc);
        if (g.history) |*h| h.deinit();
        if (g.tab_stops.len > 0) g.alloc.free(g.tab_stops);
        if (g.row_wrap.len > 0) g.alloc.free(g.row_wrap);
        g.alloc.destroy(g);
    }

    fn resetTabStops(g: *Grid) void {
        for (g.tab_stops, 0..) |*t, i| t.* = (i % 8 == 0);
    }
    fn nextTab(g: *Grid) void {
        var x = g.cx + 1;
        while (x < g.cols) : (x += 1) {
            if (g.tab_stops[x]) { g.cx = x; g.pending_wrap = false; return; }
        }
        g.cx = g.cols - 1; g.pending_wrap = false;
    }
    fn prevTab(g: *Grid) void {
        if (g.cx == 0) return;
        var x = g.cx - 1;
        while (true) {
            if (g.tab_stops[x]) { g.cx = x; g.pending_wrap = false; return; }
            if (x == 0) break;
            x -= 1;
        }
        g.cx = 0; g.pending_wrap = false;
    }
    fn mapCharset(g: *Grid, cp: u21) u21 {
        const ld = if (g.g1_active) g.g1_line_drawing else g.g0_line_drawing;
        if (!ld) return cp;
        return switch (cp) {
            '`' => 0x2666,
            'a' => 0x2592,
            'f' => 0x00B0,
            'g' => 0x00B1,
            'j' => 0x2518,
            'k' => 0x2510,
            'l' => 0x250C,
            'm' => 0x2514,
            'n' => 0x253C,
            'q' => 0x2500,
            't' => 0x251C,
            'u' => 0x2524,
            'v' => 0x2534,
            'w' => 0x252C,
            'x' => 0x2502,
            'y' => 0x2264,
            'z' => 0x2265,
            '{' => 0x03C0,
            '|' => 0x2260,
            '}' => 0x00A3,
            '~' => 0x00B7,
            else => cp,
        };
    }

    fn max(a: usize, b: usize) usize { return if (a > b) a else b; }

    /// Allocate the scrollback ring. Idempotent; client grids never call it.
    pub fn enableHistory(g: *Grid) !void {
        if (g.history != null) return;
        g.history = try History.init(g.alloc, std.math.clamp(g.history_limit, 1, history_max), g.cols);
    }

    /// Free the scrollback ring (history is persisted separately when the
    /// pane goes inactive; see server freeze/thaw).
    pub fn releaseHistory(g: *Grid) void {
        if (g.history) |*h| h.deinit();
        g.history = null;
    }

    pub fn cellAt(g: *Grid, x: usize, y: usize) Cell {
        if (x >= g.cols or y >= g.rows) return .{};
        return g.cells[y * g.cols + x];
    }
    /// Cell of the copy-mode viewport: history lines above the live grid,
    /// `offset` lines back from the bottom (0 = live). Alt screen shows live.
    pub fn viewCell(g: *Grid, x: usize, y: usize, offset: usize) Cell {
        if (g.alt) return g.cellAt(x, y);
        const h = if (g.history) |*hh| hh else return g.cellAt(x, y);
        const off = @min(offset, h.len);
        const idx = h.len - off + y;
        if (idx < h.len) return h.cellAt(idx, x);
        return g.cellAt(x, idx - h.len);
    }
    fn blank(g: *Grid) Cell { return .{ .fg = g.cur_fg, .bg = g.cur_bg, .attrs = g.cur_attrs & attr_reverse }; }

    fn resizeCopy(alloc: std.mem.Allocator, old: []const Cell, oc: usize, c: usize, r: usize, orows: usize, drop: usize) ![]Cell {
        const cells = try alloc.alloc(Cell, c * r);
        @memset(cells, .{});
        const cc = @min(oc, c);
        const src0 = @min(drop, orows);
        const rr = @min(if (orows > src0) orows - src0 else 0, r);
        for (0..rr) |y| @memcpy(cells[y * c .. y * c + cc], old[(src0 + y) * oc .. (src0 + y) * oc + cc]);
        return cells;
    }

    fn rowEnd(g: *Grid, y: usize) usize {
        if (y >= g.rows) return 0;
        if (y < g.row_wrap.len and g.row_wrap[y]) return g.cols;
        var end: usize = 0;
        for (0..g.cols) |x| {
            const c = g.cells[y * g.cols + x];
            if (c.cp != ' ' or c.fg != default_color or c.bg != default_color or c.ul != default_color or c.attrs != 0 or c.link != 0) end = x + 1;
        }
        return end;
    }
    fn reflowResize(g: *Grid, new_cols: usize, new_rows: usize) !void {
        const old_cols = g.cols;
        const old_rows = g.rows;
        var out_cells = std.ArrayList(Cell).empty;
        defer out_cells.deinit(g.alloc);
        var out_wrap = std.ArrayList(bool).empty;
        defer out_wrap.deinit(g.alloc);

        var new_cy: usize = 0;
        var new_cx: usize = @min(g.cx, new_cols - 1);
        var y: usize = 0;
        var out_row_count: usize = 0;
        while (y < old_rows) {
            var line = std.ArrayList(Cell).empty;
            defer line.deinit(g.alloc);
            var cursor_in_line: ?usize = null;
            while (true) {
                const wrapped = y < g.row_wrap.len and g.row_wrap[y];
                var end = if (wrapped) old_cols else g.rowEnd(y);
                if (y == g.cy) end = @max(end, @min(g.cx + 1, old_cols));
                const start_len = line.items.len;
                const src = g.cells[y * old_cols .. (y + 1) * old_cols];
                const take = @min(end, old_cols);
                if (take > 0) try line.appendSlice(g.alloc, src[0..take]);
                if (y == g.cy) {
                    const cx = @min(g.cx, old_cols - 1);
                    cursor_in_line = start_len + cx;
                }
                y += 1;
                if (!wrapped or y >= old_rows) break;
            }
            if (line.items.len == 0) try line.append(g.alloc, .{});

            const line_len = line.items.len;
            var pos: usize = 0;
            var emitted_any = false;
            var clear_first = false; // previous row was cut before a continuation
            const logical_first_row = out_row_count;
            while (pos < line_len or !emitted_any) {
                emitted_any = true;
                const remaining = line_len - @min(pos, line_len);
                var take = @min(new_cols, remaining);
                // Don't split a wide char across the wrap boundary.
                if (take > 1 and take < remaining) {
                    const last = line.items[pos + take - 1];
                    const nextc = line.items[pos + take];
                    if (nextc.cp == 0 and cpWidth(last.cp) == 2) take -= 1;
                }
                if (take == 0 and remaining > 0) take = 1;
                try out_cells.ensureTotalCapacity(g.alloc, (out_row_count + 1) * new_cols);
                try out_cells.appendNTimes(g.alloc, .{}, new_cols);
                const row_base = out_row_count * new_cols;
                if (take > 0) @memcpy(out_cells.items[row_base..][0..take], line.items[pos..][0..take]);
                // A wide pair never straddles rows: if the previous row was cut
                // before a continuation, blank this row's leading continuation.
                if (clear_first) out_cells.items[row_base] = .{};
                clear_first = false;
                // If we cut before a continuation cell (a 1-wide target cannot
                // keep the pair), clear the lead too.
                if (take > 0 and take < remaining) {
                    const nextc = line.items[pos + take];
                    if (nextc.cp == 0) {
                        out_cells.items[row_base + take - 1] = .{};
                        clear_first = true;
                    }
                }
                const continues = (pos + take) < line_len;
                try out_wrap.append(g.alloc, continues);

                if (cursor_in_line) |ci| {
                    if (ci >= pos and ci < pos + take) {
                        new_cy = out_row_count;
                        new_cx = ci - pos;
                        if (new_cx > 0 and row_base + new_cx < out_cells.items.len and out_cells.items[row_base + new_cx].cp == 0) new_cx -= 1;
                        cursor_in_line = null;
                    } else if (!continues and ci >= pos + take) {
                        // cursor was past trimmed end; clamp to row end
                        new_cy = out_row_count;
                        new_cx = @min(ci - pos, new_cols - 1);
                        cursor_in_line = null;
                    }
                }

                out_row_count += 1;
                pos += take;
                if (take == 0) break;
                if (pos >= line_len) break;
            }
            _ = logical_first_row;
        }

        // Fit to new_rows. Keep cursor visible; on shrink push overflow top into history.
        var drop_rows: usize = 0;
        if (out_row_count > new_rows) {
            // Prefer keeping cursor on screen.
            if (new_cy + 1 > new_rows) drop_rows = new_cy + 1 - new_rows;
            // If still too many rows below, keep tail (bottom) by dropping more from top.
            const max_drop = out_row_count - new_rows;
            if (drop_rows > max_drop) drop_rows = max_drop;
            // If cursor is near top but content overflows bottom, drop from top only as needed.
            if (drop_rows < max_drop and new_cy < drop_rows) drop_rows = @min(max_drop, new_cy);
        }
        const kept = if (out_row_count > drop_rows) out_row_count - drop_rows else 0;
        const copy_rows = @min(kept, new_rows);
        const dst_start: usize = if (copy_rows < new_rows) new_rows - copy_rows else 0;

        // Allocate every new piece first so an OOM leaves grid and history
        // untouched. History is resized only after all fallible grid copies.
        const new_cells = try g.alloc.alloc(Cell, new_cols * new_rows);
        errdefer g.alloc.free(new_cells);
        @memset(new_cells, .{});
        const new_wrap = try g.alloc.alloc(bool, new_rows);
        errdefer g.alloc.free(new_wrap);
        @memset(new_wrap, false);
        for (0..copy_rows) |i| {
            const src_i = drop_rows + i;
            if ((src_i + 1) * new_cols <= out_cells.items.len) {
                @memcpy(new_cells[(dst_start + i) * new_cols .. (dst_start + i + 1) * new_cols], out_cells.items[src_i * new_cols .. (src_i + 1) * new_cols]);
            }
            if (src_i < out_wrap.items.len) new_wrap[dst_start + i] = out_wrap.items[src_i];
        }
        var new_saved: ?[]Cell = null;
        errdefer if (new_saved) |ns| g.alloc.free(ns);
        if (g.saved_main) |s| {
            new_saved = try resizeCopy(g.alloc, s, old_cols, new_cols, new_rows, old_rows, 0);
        }
        var new_saved_wrap: ?[]bool = null;
        errdefer if (new_saved_wrap) |nrw| g.alloc.free(nrw);
        if (g.saved_row_wrap) |rw| {
            const nrw = try g.alloc.alloc(bool, new_rows);
            @memset(nrw, false);
            const copy_n = @min(rw.len, new_rows);
            @memcpy(nrw[0..copy_n], rw[0..copy_n]);
            new_saved_wrap = nrw;
        }
        var new_tabs: ?[]bool = null;
        errdefer if (new_tabs) |nt| g.alloc.free(nt);
        if (new_cols != old_cols) {
            const nt = try g.alloc.alloc(bool, new_cols);
            for (nt, 0..) |*t, i| t.* = if (i < g.tab_stops.len) g.tab_stops[i] else (i % 8 == 0);
            new_tabs = nt;
        }

        // History only mutates after every fallible grid allocation succeeds.
        if (g.history) |*h| {
            try h.resize(new_cols);
            var i: usize = 0;
            while (i < drop_rows and (i + 1) * new_cols <= out_cells.items.len) : (i += 1) {
                h.pushWrapped(out_cells.items[i * new_cols .. (i + 1) * new_cols], if (i < out_wrap.items.len) out_wrap.items[i] else false);
            }
        }

        new_cy = if (new_cy >= drop_rows) new_cy - drop_rows + dst_start else dst_start;
        new_cy = @min(new_cy, new_rows - 1);
        new_cx = @min(new_cx, new_cols - 1);

        g.alloc.free(g.cells);
        g.alloc.free(g.row_wrap);
        g.cells = new_cells;
        g.row_wrap = new_wrap;
        if (new_saved) |ns| {
            if (g.saved_main) |s| g.alloc.free(s);
            g.saved_main = ns;
        }
        if (new_saved_wrap) |nrw| {
            if (g.saved_row_wrap) |rw| g.alloc.free(rw);
            g.saved_row_wrap = nrw;
        }
        if (new_tabs) |nt| {
            if (g.tab_stops.len > 0) g.alloc.free(g.tab_stops);
            g.tab_stops = nt;
        }
        g.cols = new_cols;
        g.rows = new_rows;
        g.cx = new_cx;
        g.cy = new_cy;
        g.scroll_top = @min(g.scroll_top, new_rows - 1);
        g.scroll_bottom = @min(g.scroll_bottom, new_rows - 1);
        if (g.scroll_top >= g.scroll_bottom) {
            g.scroll_top = 0;
            g.scroll_bottom = new_rows - 1;
        }
        if (g.origin_mode) g.cy = @min(@max(g.cy, g.scroll_top), g.scroll_bottom);
        g.pending_wrap = false;
    }

    /// Drop wide-char halves that a resize left without their partner.
    fn repairWide(g: *Grid) void {
        for (0..g.rows) |y| repairLine(g.cells[y * g.cols .. (y + 1) * g.cols]);
    }

    pub fn resize(g: *Grid, cols: usize, rows: usize) !void {
        const c = max(cols, 1);
        const r = max(rows, 1);
        if (c == g.cols and r == g.rows) return;
        if (!g.alt and c != g.cols) {
            try g.reflowResize(c, r);
            g.clearImages(); // images do not survive a reflow
            g.repairWide();
            return;
        }
        // Normal-screen height shrink keeps the cursor visible; dropped top
        // lines are pushed to history only after every allocation succeeded.
        var drop: usize = 0;
        if (!g.alt and g.rows > r) drop = @min(g.rows - r, g.cy);

        // Preallocate every new grid allocation first so OOM leaves the grid,
        // history and images untouched.
        const nc = try resizeCopy(g.alloc, g.cells, g.cols, c, r, g.rows, drop);
        errdefer g.alloc.free(nc);
        const nw = try g.alloc.alloc(bool, r);
        errdefer g.alloc.free(nw);
        @memset(nw, false);
        const src0 = @min(drop, g.rows);
        const rrw = @min(if (g.rows > src0) g.rows - src0 else 0, r);
        if (rrw > 0) @memcpy(nw[0..rrw], g.row_wrap[src0 .. src0 + rrw]);
        var new_saved: ?[]Cell = null;
        errdefer if (new_saved) |ns| g.alloc.free(ns);
        if (g.saved_main) |s| new_saved = try resizeCopy(g.alloc, s, g.cols, c, r, g.rows, 0);
        var new_saved_wrap: ?[]bool = null;
        errdefer if (new_saved_wrap) |nrw| g.alloc.free(nrw);
        if (g.saved_row_wrap) |rw| {
            const nrw = try g.alloc.alloc(bool, r);
            @memset(nrw, false);
            const copy_n = @min(rw.len, r);
            @memcpy(nrw[0..copy_n], rw[0..copy_n]);
            new_saved_wrap = nrw;
        }
        var new_tabs: ?[]bool = null;
        errdefer if (new_tabs) |nt| g.alloc.free(nt);
        if (c != g.cols) {
            const nt = try g.alloc.alloc(bool, c);
            for (nt, 0..) |*t, i| t.* = if (i < g.tab_stops.len) g.tab_stops[i] else (i % 8 == 0);
            new_tabs = nt;
        }

        // History only mutates after every fallible grid allocation succeeded.
        if (g.history) |*h| {
            if (g.alt) { // alt stays stable; keep history shape but width must match
                if (c != h.cols) try h.resizeNoReflow(c);
            } else {
                try h.resize(c);
                if (drop > 0) {
                    for (0..drop) |y| h.pushWrapped(g.cells[y * g.cols .. (y + 1) * g.cols], y < g.row_wrap.len and g.row_wrap[y]);
                }
            }
        }
        g.clearImages(); // images do not survive a resize

        g.alloc.free(g.cells);
        g.cells = nc;
        g.alloc.free(g.row_wrap);
        g.row_wrap = nw;
        if (new_saved) |ns| {
            if (g.saved_main) |s| g.alloc.free(s);
            g.saved_main = ns;
        }
        if (new_saved_wrap) |nrw| {
            if (g.saved_row_wrap) |rw| g.alloc.free(rw);
            g.saved_row_wrap = nrw;
        }
        if (new_tabs) |nt| {
            if (g.tab_stops.len > 0) g.alloc.free(g.tab_stops);
            g.tab_stops = nt;
        }
        g.cols = c; g.rows = r;
        g.cx = @min(g.cx, c - 1);
        g.cy = if (g.cy >= drop) g.cy - drop else 0;
        g.cy = @min(g.cy, r - 1);
        g.scroll_top = @min(g.scroll_top, r - 1);
        g.scroll_bottom = @min(g.scroll_bottom, r - 1);
        if (g.scroll_top >= g.scroll_bottom) { g.scroll_top = 0; g.scroll_bottom = r - 1; }
        if (g.alt) { g.scroll_top = 0; g.scroll_bottom = r - 1; g.origin_mode = false; }
        if (g.origin_mode) g.cy = @min(@max(g.cy, g.scroll_top), g.scroll_bottom);
        g.pending_wrap = false;
        g.repairWide();
    }

    fn scrollUp(g: *Grid, top: usize, bottom: usize, n: usize) void {
        if (bottom >= g.rows or top > bottom) return;
        const k = @min(n, bottom - top + 1);
        const w = g.cols;
        for (top..bottom + 1 - k) |y| {
            @memcpy(g.cells[y * w .. (y + 1) * w], g.cells[(y + k) * w .. (y + k + 1) * w]);
            g.row_wrap[y] = g.row_wrap[y + k];
        }
        for (bottom + 1 - k..bottom + 1) |y| { @memset(g.cells[y * w .. (y + 1) * w], .{}); g.row_wrap[y] = false; }
    }
    fn scrollDown(g: *Grid, top: usize, bottom: usize, n: usize) void {
        if (bottom >= g.rows or top > bottom) return;
        const k = @min(n, bottom - top + 1);
        if (k == 0) return;
        const w = g.cols;
        var y = bottom;
        while (y >= top + k) : (y -= 1) { // top + k >= 1, so the decrement cannot underflow
            @memcpy(g.cells[y * w .. (y + 1) * w], g.cells[(y - k) * w .. (y - k + 1) * w]);
            g.row_wrap[y] = g.row_wrap[y - k];
        }
        for (top..top + k) |yy| { @memset(g.cells[yy * w .. (yy + 1) * w], .{}); g.row_wrap[yy] = false; }
    }
    fn linefeed(g: *Grid) void {
        if (g.cy == g.scroll_bottom) {
            // Only a full-screen, normal-screen scroll becomes scrollback.
            if (!g.alt and g.scroll_top == 0 and g.scroll_bottom == g.rows - 1) {
                if (g.history) |*h| h.pushWrapped(g.cells[0..g.cols], g.row_wrap.len > 0 and g.row_wrap[0]);
            }
            g.scrollUp(g.scroll_top, g.scroll_bottom, 1);
        } else if (g.cy + 1 < g.rows) g.cy += 1;
    }
    fn reverseIndex(g: *Grid) void {
        if (g.cy == g.scroll_top) g.scrollDown(g.scroll_top, g.scroll_bottom, 1)
        else if (g.cy > 0) g.cy -= 1;
    }
    pub fn charWidth(_: *Grid, cp: u21) u2 {
        return cpWidth(cp);
    }

    fn putCp(g: *Grid, cp: u21) void {
        const w = g.charWidth(cp);
        if (w == 0) return; // shortcut: drop combining/control-width chars, no combining support
        const attrs = g.cur_attrs | (if (g.protected_mode) attr_protected else 0);
        if (g.pending_wrap) {
            if (!g.autowrap) {
                g.pending_wrap = false;
            } else {
                g.pending_wrap = false;
                g.row_wrap[g.cy] = true;
                g.cx = 0;
                g.linefeed();
            }
        }
        if (g.cy >= g.rows) return;
        // A wide char cannot fit in a one-column grid: render it as a blank
        // instead of leaving a lead with no room for its continuation.
        if (w == 2 and g.cols < 2) {
            g.cells[g.cy * g.cols + g.cx] = .{ .cp = ' ', .fg = g.cur_fg, .bg = g.cur_bg, .ul = g.cur_ul, .attrs = attrs, .ul_style = g.cur_ul_style, .link = g.cur_link };
            g.last_cp = ' ';
            g.cx = 0;
            g.pending_wrap = g.autowrap;
            return;
        }
        // Wide char at last column: wrap/clear last col then place.
        if (w == 2 and g.cx + 1 >= g.cols) {
            if (g.autowrap) {
                // the cell we are about to overwrite may be a continuation: drop its lead
                if (g.cx > 0 and g.cells[g.cy * g.cols + g.cx].cp == 0) g.cells[g.cy * g.cols + g.cx - 1] = g.blank();
                g.cells[g.cy * g.cols + g.cx] = .{ .cp = ' ', .fg = g.cur_fg, .bg = g.cur_bg, .ul = g.cur_ul, .attrs = attrs, .ul_style = g.cur_ul_style, .link = g.cur_link };
                g.row_wrap[g.cy] = true;
                g.cx = 0;
                g.linefeed();
                if (g.cy >= g.rows) return;
            } else {
                // no room for wide char in last col with autowrap off: don't clobber cell
                return;
            }
        }
        // Overwriting a cross-line continuation (start of a wrapped row)
        // clears the orphaned lead at the end of the previous row.
        if (g.cx == 0 and g.cy > 0 and g.row_wrap[g.cy - 1] and g.cells[g.cy * g.cols].cp == 0) g.cells[(g.cy - 1) * g.cols + g.cols - 1] = g.blank();
        if (g.irm and w <= 2) {
            const base = g.cy * g.cols;
            if (g.cx + w < g.cols) std.mem.copyBackwards(Cell, g.cells[base + g.cx + w .. base + g.cols], g.cells[base + g.cx .. base + g.cols - w]);
            for (0..w) |k| g.cells[base + g.cx + k] = g.blank();
        }
        // Overwriting a wide-char continuation clears the orphaned lead.
        if (g.cx > 0 and g.cells[g.cy * g.cols + g.cx].cp == 0) g.cells[g.cy * g.cols + g.cx - 1] = g.blank();
        // Overwriting a wide-char lead with a narrow char clears stale continuation.
        if (w != 2 and g.cx + 1 < g.cols and g.cells[g.cy * g.cols + g.cx + 1].cp == 0 and g.cells[g.cy * g.cols + g.cx].cp != 0) g.cells[g.cy * g.cols + g.cx + 1] = g.blank();
        g.cells[g.cy * g.cols + g.cx] = .{ .cp = cp, .fg = g.cur_fg, .bg = g.cur_bg, .ul = g.cur_ul, .attrs = attrs, .ul_style = g.cur_ul_style, .link = g.cur_link };
        g.last_cp = cp;
        if (w == 2) {
            if (g.cx + 1 < g.cols) {
                // the old lead at cx+1 (if any) is overwritten here: drop its continuation too
                if (g.cx + 2 < g.cols and g.cells[g.cy * g.cols + g.cx + 2].cp == 0) g.cells[g.cy * g.cols + g.cx + 2] = g.blank();
                g.cells[g.cy * g.cols + g.cx + 1] = .{ .cp = 0, .fg = g.cur_fg, .bg = g.cur_bg, .ul = g.cur_ul, .attrs = attrs, .ul_style = g.cur_ul_style, .link = g.cur_link };
            }
            if (g.cx + 2 >= g.cols) {
                g.cx = g.cols - 1;
                g.pending_wrap = g.autowrap;
            } else {
                g.cx += 2;
            }
            return;
        }
        if (g.cx + 1 >= g.cols) {
            g.cx = g.cols - 1;
            g.pending_wrap = g.autowrap;
        } else {
            g.cx += 1;
        }
    }
    /// Selective erase (DECSED/DECSEL): protected cells survive.
    fn eraseRangeSelective(g: *Grid, from: usize, to_excl: usize, selective: bool) void {
        if (!selective) return g.eraseRange(from, to_excl);
        const to = @min(to_excl, g.cells.len);
        const start = @min(from, to);
        // keep wide pairs whole at the boundaries unless the surviving half is protected
        if (start > 0 and start < g.cells.len and g.cells[start].cp == 0 and g.cells[start - 1].cp != 0 and (g.cells[start - 1].attrs & attr_protected) == 0) g.cells[start - 1] = g.blank();
        if (to > 0 and to < g.cells.len and g.cells[to - 1].cp != 0 and g.cells[to].cp == 0 and (g.cells[to - 1].attrs & attr_protected) == 0) g.cells[to] = g.blank();
        for (start..to) |i| {
            if (g.cells[i].attrs & attr_protected == 0) g.cells[i] = g.blank();
        }
    }
    fn eraseRange(g: *Grid, from: usize, to_excl: usize) void {
        const to = @min(to_excl, g.cells.len);
        const start = @min(from, to);
        if (start > 0 and start < g.cells.len and g.cells[start].cp == 0 and g.cells[start - 1].cp != 0) g.cells[start - 1] = g.blank();
        if (to > 0 and to < g.cells.len and g.cells[to - 1].cp != 0 and g.cells[to].cp == 0) g.cells[to] = g.blank();
        for (start..to) |i| g.cells[i] = g.blank();
    }

    fn insertColumns(g: *Grid, n: usize) void {
        if (g.cy < g.scroll_top or g.cy > g.scroll_bottom) return; // DECIC: no effect outside margins
        const cnt = @min(n, g.cols - g.cx);
        if (cnt == 0) return;
        for (g.scroll_top..g.scroll_bottom + 1) |y| {
            const base = y * g.cols;
            // Insertion can split a wide pair at the cursor: the continuation
            // shifts right while the lead stays, so blank both halves.
            const split = g.cx > 0 and g.cells[base + g.cx].cp == 0 and g.cells[base + g.cx - 1].cp != 0;
            std.mem.copyBackwards(Cell, g.cells[base + g.cx + cnt .. base + g.cols], g.cells[base + g.cx .. base + g.cols - cnt]);
            for (g.cx..g.cx + cnt) |x| g.cells[base + x] = g.blank();
            if (split) {
                g.cells[base + g.cx - 1] = g.blank();
                if (g.cx + cnt < g.cols) g.cells[base + g.cx + cnt] = g.blank();
            }
            repairLine(g.cells[base .. base + g.cols]); // a lead whose continuation fell off the right edge
        }
        g.pending_wrap = false;
    }
    fn deleteColumns(g: *Grid, n: usize) void {
        if (g.cy < g.scroll_top or g.cy > g.scroll_bottom) return; // DECDC: no effect outside margins
        const cnt = @min(n, g.cols - g.cx);
        if (cnt == 0) return;
        for (g.scroll_top..g.scroll_bottom + 1) |y| {
            const base = y * g.cols;
            if (g.cx > 0 and g.cells[base + g.cx].cp == 0) g.cells[base + g.cx - 1] = g.blank();
            std.mem.copyForwards(Cell, g.cells[base + g.cx .. base + g.cols - cnt], g.cells[base + g.cx + cnt .. base + g.cols]);
            for (g.cols - cnt..g.cols) |x| g.cells[base + x] = g.blank();
            if (g.cx < g.cols - 1 and g.cells[base + g.cx].cp == 0) g.cells[base + g.cx] = g.blank();
        }
        g.pending_wrap = false;
    }

    fn enterAlt(g: *Grid, save_cursor: bool) !void {
        if (g.alt) return;
        const s = try g.alloc.alloc(Cell, g.cells.len);
        errdefer g.alloc.free(s);
        @memcpy(s, g.cells);
        const rw = try g.alloc.alloc(bool, g.row_wrap.len);
        errdefer g.alloc.free(rw);
        @memcpy(rw, g.row_wrap);
        const imgs = try g.alloc.dupe(ImagePlacement, g.images.items);
        errdefer g.alloc.free(imgs);
        // all allocations succeeded: only now publish them, so an OOM above
        // cannot leave saved_main/saved_row_wrap pointing at freed memory
        if (g.saved_main) |old| g.alloc.free(old);
        g.saved_main = s;
        if (g.saved_row_wrap) |oldrw| g.alloc.free(oldrw);
        g.saved_row_wrap = rw;
        if (save_cursor) { // ?1049 saves cursor + rendition + charsets in its own slot
            g.alt_cx = g.cx; g.alt_cy = g.cy;
            g.alt_fg = g.cur_fg; g.alt_bg = g.cur_bg; g.alt_ul = g.cur_ul;
            g.alt_attrs = g.cur_attrs; g.alt_ul_style = g.cur_ul_style;
            g.alt_autowrap = g.autowrap; g.alt_origin = g.origin_mode;
            g.alt_g0_line_drawing = g.g0_line_drawing; g.alt_g1_line_drawing = g.g1_line_drawing; g.alt_g1_active = g.g1_active;
        }
        @memset(g.cells, .{});
        @memset(g.row_wrap, false);
        if (g.saved_images) |old| g.alloc.free(old);
        g.saved_images = imgs;
        g.images.clearRetainingCapacity();
        g.alt = true;
        g.cx = 0; g.cy = 0; g.pending_wrap = false;
        g.scroll_top = 0; g.scroll_bottom = g.rows - 1;
        g.origin_mode = false;
    }
    fn exitAlt(g: *Grid, restore_cursor: bool) void {
        if (!g.alt) return;
        if (g.saved_main) |s| {
            @memcpy(g.cells, s);
            g.alloc.free(s);
            g.saved_main = null;
        } else @memset(g.cells, .{});
        if (g.saved_row_wrap) |rw| {
            if (rw.len == g.row_wrap.len) @memcpy(g.row_wrap, rw) else @memset(g.row_wrap, false);
            g.alloc.free(rw);
            g.saved_row_wrap = null;
        } else @memset(g.row_wrap, false);
        g.images.clearRetainingCapacity();
        if (g.saved_images) |s| {
            g.images.appendSlice(g.alloc, s) catch {};
            g.alloc.free(s);
            g.saved_images = null;
        }
        g.alt = false;
        g.pending_wrap = false;
        g.scroll_top = 0; g.scroll_bottom = g.rows - 1;
        g.kitty_kbd_flags = 0; g.kitty_kbd_stack_len = 0; // alt-screen app owns its keyboard mode
        g.repairWide(); // saved_main may have been truncated by a resize while on the alt screen
        if (restore_cursor) { // ?1049 restores cursor + rendition + charsets
            g.cx = @min(g.cols - 1, g.alt_cx); g.cy = @min(g.rows - 1, g.alt_cy);
            g.cur_fg = g.alt_fg; g.cur_bg = g.alt_bg; g.cur_ul = g.alt_ul;
            g.cur_attrs = g.alt_attrs; g.cur_ul_style = g.alt_ul_style;
            g.autowrap = g.alt_autowrap; g.origin_mode = g.alt_origin;
            g.g0_line_drawing = g.alt_g0_line_drawing; g.g1_line_drawing = g.alt_g1_line_drawing; g.g1_active = g.alt_g1_active;
            if (g.origin_mode) g.cy = @min(@max(g.cy, g.scroll_top), g.scroll_bottom);
        } else g.origin_mode = false;
    }
    fn saveCursor(g: *Grid) void {
        g.saved_cx = g.cx; g.saved_cy = g.cy;
        g.saved_fg = g.cur_fg; g.saved_bg = g.cur_bg; g.saved_ul = g.cur_ul; g.saved_ul_style = g.cur_ul_style; g.saved_attrs = g.cur_attrs;
        g.saved_autowrap = g.autowrap; g.saved_origin = g.origin_mode;
        g.saved_g0_line_drawing = g.g0_line_drawing; g.saved_g1_line_drawing = g.g1_line_drawing; g.saved_g1_active = g.g1_active;
        g.saved_cursor_style = g.cursor_style; g.saved_cursor_blink = g.cursor_blink;
    }
    fn restoreCursor(g: *Grid) void {
        g.cx = @min(g.cols - 1, g.saved_cx); g.cy = @min(g.rows - 1, g.saved_cy);
        g.cur_fg = g.saved_fg; g.cur_bg = g.saved_bg; g.cur_ul = g.saved_ul; g.cur_ul_style = g.saved_ul_style; g.cur_attrs = g.saved_attrs;
        g.autowrap = g.saved_autowrap; g.origin_mode = g.saved_origin;
        g.g0_line_drawing = g.saved_g0_line_drawing; g.g1_line_drawing = g.saved_g1_line_drawing; g.g1_active = g.saved_g1_active;
        g.cursor_style = g.saved_cursor_style; g.cursor_blink = g.saved_cursor_blink;
        if (g.origin_mode) g.cy = @min(@max(g.cy, g.scroll_top), g.scroll_bottom);
        g.pending_wrap = false;
    }

    fn softReset(g: *Grid) void {
        // DECSTR: reset modes/attrs/scroll; keep screen content + cursor.
        g.cur_fg = default_color; g.cur_bg = default_color; g.cur_ul = default_color; g.cur_attrs = 0; g.cur_ul_style = 0;
        g.scroll_top = 0; g.scroll_bottom = g.rows - 1;
        g.pending_wrap = false;
        g.autowrap = true; g.origin_mode = false; g.cursor_visible = true;
        g.bracketed_paste = false; g.focus_events = false; g.sync_update = false;
        g.irm = false; g.lnm = false;
        g.mouse_mode = 0;
        g.kitty_kbd_flags = 0; g.kitty_kbd_stack_len = 0;
        g.cursor_style = 0; g.cursor_blink = true;
        g.saved_cx = 0; g.saved_cy = 0;
        g.saved_fg = default_color; g.saved_bg = default_color; g.saved_ul = default_color; g.saved_ul_style = 0; g.saved_attrs = 0;
        g.saved_autowrap = true; g.saved_origin = false;
        g.saved_g0_line_drawing = false; g.saved_g1_line_drawing = false; g.saved_g1_active = false;
        g.sgr_stack_len = 0;
        g.cur_link = 0;
        g.modify_other_keys = 0;
        g.kitty_kbd_flags = 0; g.kitty_kbd_stack_len = 0;
        g.osc_len = 0; g.dcs_len = 0; g.csi_len = 0;
        g.utf8_len = 0; g.utf8_need = 0;
        g.last_cp = ' ';
    }

    fn resetAll(g: *Grid) void {
        @memset(g.cells, .{});
        @memset(g.row_wrap, false);
        if (g.saved_main) |s| { g.alloc.free(s); g.saved_main = null; }
        if (g.saved_row_wrap) |rw| { g.alloc.free(rw); g.saved_row_wrap = null; }
        if (g.history) |*h| h.clear();
        for (g.links.items) |s| g.alloc.free(s);
        g.links.clearRetainingCapacity();
        g.clearImages();
        if (g.saved_images) |im| { g.alloc.free(im); g.saved_images = null; }
        for (g.title_stack.items) |t| g.alloc.free(t);
        g.title_stack.clearRetainingCapacity();
        g.cur_link = 0;
        g.alt = false; g.cx = 0; g.cy = 0;
        g.cur_fg = default_color; g.cur_bg = default_color; g.cur_ul = default_color; g.cur_attrs = 0; g.cur_ul_style = 0;
        g.scroll_top = 0; g.scroll_bottom = g.rows - 1;
        g.pending_wrap = false;
        g.autowrap = true; g.origin_mode = false; g.cursor_visible = true;
        g.bracketed_paste = false; g.focus_events = false; g.sync_update = false; g.alt_scroll = false; g.reverse_video = false; g.mouse_pixels = false; g.deccolm = false; g.reverse_wrap = false; g.protected_mode = false; g.dec_lrmm = false; g.meta_sends_esc = false; g.bell_control = false; g.color_scheme_notify = false; g.irm = false; g.lnm = false; g.last_cp = ' ';
        g.mouse_mode = 0;
        g.cursor_style = 0; g.cursor_blink = true;
        g.saved_cx = 0; g.saved_cy = 0;
        g.saved_fg = default_color; g.saved_bg = default_color; g.saved_ul = default_color; g.saved_ul_style = 0; g.saved_attrs = 0;
        g.saved_autowrap = true; g.saved_origin = false;
        g.saved_g0_line_drawing = false; g.saved_g1_line_drawing = false; g.saved_g1_active = false;
        g.sgr_stack_len = 0;
        g.modify_other_keys = 0;
        g.kitty_kbd_flags = 0; g.kitty_kbd_stack_len = 0;
        g.gfx_last_id = 0;
        g.sixel = false; g.gfx_next_id = 1;
        if (g.clipboard) |c| { g.alloc.free(c); g.clipboard = null; }
        g.osc_len = 0; g.dcs_len = 0;
        g.g0_line_drawing = false; g.g1_line_drawing = false; g.g1_active = false;
        if (g.tab_stops.len > 0) g.resetTabStops();
    }

    fn sgr(g: *Grid, params: []const i32) void {
        const ul_line_mask: u8 = 0x07;
        const ul_blink: u8 = 0x40;
        const ul_conceal: u8 = 0x80;
        var ps: [32]i32 = [_]i32{0} ** 32;
        const n = @min(params.len, ps.len);
        @memcpy(ps[0..n], params[0..n]);
        if (n == 0) { g.applySgr(&.{0}); return; }
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const v = ps[i];
            switch (v) {
                0 => { g.cur_fg = default_color; g.cur_bg = default_color; g.cur_ul = default_color; g.cur_ul_style = 0; g.cur_attrs = 0; },
                1 => g.cur_attrs |= attr_bold,
                2 => g.cur_attrs |= attr_dim,
                3 => g.cur_attrs |= attr_italic,
                4 => {
                    if (i + 1 < n and g.csi_sub[i + 1]) { // 4:x underline style
                        const st = ps[i + 1];
                        i += 1;
                        if (st == 0) {
                            g.cur_attrs &= ~attr_underline;
                            g.cur_ul_style &= ~ul_line_mask;
                        } else {
                            g.cur_attrs |= attr_underline;
                            g.cur_ul_style = (g.cur_ul_style & ~ul_line_mask) | @as(u8, @intCast(@max(1, @min(5, st))));
                        }
                    } else g.cur_attrs |= attr_underline;
                },
                5, 6 => g.cur_ul_style |= ul_blink,
                7 => g.cur_attrs |= attr_reverse,
                8 => g.cur_ul_style |= ul_conceal,
                9 => g.cur_attrs |= attr_strike,
                21 => { g.cur_attrs |= attr_underline; g.cur_ul_style = (g.cur_ul_style & ~ul_line_mask) | 2; }, // double-underline compat
                53 => g.cur_attrs |= attr_overline,
                22 => g.cur_attrs &= ~(attr_bold | attr_dim),
                23 => g.cur_attrs &= ~attr_italic,
                24 => { g.cur_attrs &= ~attr_underline; g.cur_ul_style &= ~ul_line_mask; },
                25 => g.cur_ul_style &= ~ul_blink,
                27 => g.cur_attrs &= ~attr_reverse,
                28 => g.cur_ul_style &= ~ul_conceal,
                29 => g.cur_attrs &= ~attr_strike,
                55 => g.cur_attrs &= ~attr_overline,
                30...37 => g.cur_fg = @intCast(v - 30),
                38, 48, 58 => {
                    const target: u8 = if (v == 38) 0 else if (v == 48) 1 else 2;
                    if (i + 2 < n and ps[i + 1] == 5) {
                        const idx: u32 = @intCast(@as(u16, @intCast(@max(0, @min(255, ps[i + 2])))));
                        g.setColor(target, idx);
                        i += 2;
                    } else if (i + 4 < n and ps[i + 1] == 2) {
                        const rv: u8 = @intCast(@max(0, @min(255, ps[i + 2])));
                        const gv: u8 = @intCast(@max(0, @min(255, ps[i + 3])));
                        const bv: u8 = @intCast(@max(0, @min(255, ps[i + 4])));
                        g.setColor(target, rgbColor(rv, gv, bv));
                        i += 4;
                    } else if (i + 1 < n) i += 1;
                },
                39 => g.cur_fg = default_color,
                40...47 => g.cur_bg = @intCast(v - 40),
                49 => g.cur_bg = default_color,
                59 => g.cur_ul = default_color,
                90...97 => g.cur_fg = @intCast(v - 90 + 8),
                100...107 => g.cur_bg = @intCast(v - 100 + 8),
                else => {},
            }
        }
    }
    fn setColor(g: *Grid, target: u8, color: u32) void {
        switch (target) {
            0 => g.cur_fg = color,
            1 => g.cur_bg = color,
            else => g.cur_ul = color,
        }
    }
    fn applySgr(g: *Grid, params: []const i32) void { g.sgr(params); }

    fn csiParams(g: *Grid, buf: []i32) usize {
        // parse g.csi_buf[0..csi_len] split on ';' or ':'; empty fields = 0
        var count: usize = 0;
        var cur: i32 = 0;
        var has: bool = false;
        var next_sub = false; // the pending separator was ':'
        var i: usize = 0;
        while (i <= g.csi_len) : (i += 1) {
            const ch: u8 = if (i < g.csi_len) g.csi_buf[i] else ';';
            if (ch == ';' or ch == ':') {
                if (count < buf.len) {
                    buf[count] = if (has) cur else 0;
                    g.csi_sub[count] = next_sub;
                }
                count += 1; cur = 0; has = false;
                next_sub = ch == ':';
            } else if (ch >= '0' and ch <= '9') {
                has = true;
                const digit: i32 = @as(i32, ch - '0');
                cur = if (cur > @divTrunc(std.math.maxInt(i32) - digit, 10)) std.math.maxInt(i32) else cur * 10 + digit;
            }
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
            'A' => {
                const top = if (g.origin_mode) g.scroll_top else 0;
                const bot = if (g.origin_mode) g.scroll_bottom else g.rows - 1;
                const cy = @min(g.cy, bot);
                g.cy = if (cy >= top + @as(usize, @intCast(@max(0, p0)))) cy - @as(usize, @intCast(@max(0, p0))) else top;
                g.pending_wrap = false;
            },
            'B' => {
                const top = if (g.origin_mode) g.scroll_top else 0;
                const bot = if (g.origin_mode) g.scroll_bottom else g.rows - 1;
                const cy = @max(g.cy, top);
                g.cy = @min(bot, cy + @as(usize, @intCast(@max(0, p0))));
                g.pending_wrap = false;
            },
            'C' => { g.cx = @min(g.cols - 1, g.cx + @as(usize, @intCast(@max(0, p0)))); g.pending_wrap = false; },
            'D' => { g.cx = g.cx -| @as(usize, @intCast(@max(0, p0))); g.pending_wrap = false; },
            'E' => {
                const top = if (g.origin_mode) g.scroll_top else 0;
                const bot = if (g.origin_mode) g.scroll_bottom else g.rows - 1;
                const cy = @max(g.cy, top);
                g.cy = @min(bot, cy + @as(usize, @intCast(@max(0, p0))));
                g.cx = 0;
                g.pending_wrap = false;
            },
            'F' => {
                const top = if (g.origin_mode) g.scroll_top else 0;
                const bot = if (g.origin_mode) g.scroll_bottom else g.rows - 1;
                const cy = @min(g.cy, bot);
                const nup: usize = @intCast(@max(0, p0));
                g.cy = if (cy >= top + nup) cy - nup else top;
                g.cx = 0;
                g.pending_wrap = false;
            },
            'G', '`' => { g.cx = @min(g.cols - 1, @as(usize, @intCast(@max(0, p0))) -| 1); g.pending_wrap = false; },
            'a' => { g.cx = @min(g.cols - 1, g.cx + @as(usize, @intCast(@max(0, p0)))); g.pending_wrap = false; },
            'e' => {
                const top = if (g.origin_mode) g.scroll_top else 0;
                const bot = if (g.origin_mode) g.scroll_bottom else g.rows - 1;
                const cy = @max(g.cy, top);
                g.cy = @min(bot, cy + @as(usize, @intCast(@max(0, p0))));
                g.pending_wrap = false;
            },
            'I' => {
                const count = @min(@as(usize, @intCast(@max(0, p0))), @as(usize, g.cols)); // each tab move stops at the last column
                var i: usize = 0;
                while (i < count) : (i += 1) g.nextTab();
            },
            'Z' => {
                const count = @min(@as(usize, @intCast(@max(0, p0))), @as(usize, g.cols));
                var i: usize = 0;
                while (i < count) : (i += 1) g.prevTab();
            },
            'g' => {
                const m = paramOr(params, 0, 0);
                if (m == 0) { if (g.cx < g.tab_stops.len) g.tab_stops[g.cx] = false; }
                else if (m == 3) { @memset(g.tab_stops, false); }
            },
            'd' => {
                const rr: usize = @as(usize, @intCast(@max(0, p0))) -| 1;
                g.cy = if (g.origin_mode) @min(g.scroll_bottom, g.scroll_top + rr) else @min(g.rows - 1, rr);
                g.pending_wrap = false;
            },
            'H', 'f' => {
                const row = paramOr(params, 0, 1);
                const col = if (params.len > 1) paramOr(params, 1, 1) else 1;
                const rr: usize = @as(usize, @intCast(@max(0, row))) -| 1;
                g.cy = if (g.origin_mode) @min(g.scroll_bottom, g.scroll_top + rr) else @min(g.rows - 1, rr);
                g.cx = @min(g.cols - 1, @as(usize, @intCast(@max(0, col))) -| 1);
                g.pending_wrap = false;
            },
            'J' => {
                const mode = if (params.len > 0 and n > 0) params[0] else 0;
                const sel = g.csi_private; // DECSED skips protected cells
                switch (mode) {
                    0 => g.eraseRangeSelective(g.cy * g.cols + g.cx, g.cells.len, sel),
                    1 => g.eraseRangeSelective(0, g.cy * g.cols + g.cx + 1, sel),
                    3 => {
                        // CSI 3J also drops the scrollback (terminal convention).
                        g.eraseRangeSelective(0, g.cells.len, sel);
                        if (g.history) |*h| h.clear();
                    },
                    else => g.eraseRangeSelective(0, g.cells.len, sel),
                }
            },
            'K' => {
                const mode = if (n > 0) params[0] else 0;
                const sel = g.csi_private; // DECSEL skips protected cells
                switch (mode) {
                    0 => g.eraseRangeSelective(g.cy * g.cols + g.cx, (g.cy + 1) * g.cols, sel),
                    1 => g.eraseRangeSelective(g.cy * g.cols, g.cy * g.cols + g.cx + 1, sel),
                    else => g.eraseRangeSelective(g.cy * g.cols, (g.cy + 1) * g.cols, sel),
                }
            },
            'L' => if (g.cy >= g.scroll_top and g.cy <= g.scroll_bottom) {
                const cnt: usize = @intCast(@max(0, p0));
                g.scrollDown(g.cy, g.scroll_bottom, cnt);
                g.pending_wrap = false;
            },
            'M' => if (g.cy >= g.scroll_top and g.cy <= g.scroll_bottom) {
                const cnt: usize = @intCast(@max(0, p0));
                g.scrollUp(g.cy, g.scroll_bottom, cnt);
                g.pending_wrap = false;
            },
            'P' => {
                const cnt: usize = @min(g.cols - g.cx, @as(usize, @intCast(@max(0, p0))));
                const base = g.cy * g.cols;
                if (cnt > 0) {
                    // clear orphan wide pair at deletion boundaries
                    if (g.cx > 0 and g.cells[base + g.cx].cp == 0) g.cells[base + g.cx - 1] = g.blank();
                    const src = g.cx + cnt;
                    if (src < g.cols and g.cells[base + src].cp == 0 and src > 0) g.cells[base + src - 1] = g.blank();
                    const end = base + g.cols - cnt;
                    if (end > base and end < base + g.cols and g.cells[end - 1].cp != 0 and g.cells[end].cp == 0) g.cells[end - 1] = g.blank();
                    std.mem.copyForwards(Cell, g.cells[base + g.cx .. base + g.cols - cnt], g.cells[base + g.cx + cnt .. base + g.cols]);
                    // if copy left a continuation at cx, clear orphan pair
                    if (g.cx > 0 and g.cells[base + g.cx].cp == 0) { g.cells[base + g.cx - 1] = g.blank(); g.cells[base + g.cx] = g.blank(); }
                    for (g.cols - cnt..g.cols) |x| g.cells[base + x] = g.blank();
                }
                g.pending_wrap = false;
            },
            '@' => {
                const cnt: usize = @min(g.cols - g.cx, @as(usize, @intCast(@max(0, p0))));
                const base = g.cy * g.cols;
                if (cnt > 0) {
                    if (g.cx > 0 and g.cells[base + g.cx].cp == 0) g.cells[base + g.cx - 1] = g.blank();
                    const last = g.cols - 1;
                    if (g.cells[base + last].cp == 0 and last > 0) g.cells[base + last - 1] = g.blank();
                    std.mem.copyBackwards(Cell, g.cells[base + g.cx + cnt .. base + g.cols], g.cells[base + g.cx .. base + g.cols - cnt]);
                    for (g.cx..g.cx + cnt) |x| g.cells[base + x] = g.blank();
                    const edge = g.cx + cnt;
                    if (edge < g.cols and g.cells[base + edge].cp == 0) {
                        g.cells[base + edge] = g.blank();
                        if (edge > 0) g.cells[base + edge - 1] = g.blank();
                    }
                    if (g.cells[base + last].cp == 0 and last > 0 and cpWidth(g.cells[base + last - 1].cp) != 2) { g.cells[base + last - 1] = g.blank(); g.cells[base + last] = g.blank(); }
                }
                g.pending_wrap = false;
            },
            'S' => { g.scrollUp(g.scroll_top, g.scroll_bottom, @intCast(@max(0, p0))); g.pending_wrap = false; },
            'T' => { g.scrollDown(g.scroll_top, g.scroll_bottom, @intCast(@max(0, p0))); g.pending_wrap = false; },
            'X' => {
                const cnt: usize = @min(g.cols - g.cx, @as(usize, @intCast(@max(0, p0))));
                const base = g.cy * g.cols;
                g.eraseRange(base + g.cx, base + g.cx + cnt);
                g.pending_wrap = false;
            },
            'b' => if (!g.csi_special) {
                const cnt: usize = @min(@as(usize, @intCast(@max(0, p0))), @as(usize, g.rows) * g.cols);
                var i: usize = 0;
                while (i < cnt) : (i += 1) g.putCp(g.last_cp);
            },
            'm' => {
                if (g.csi_private and !g.csi_dollar and n == 1 and params[0] == 4) {
                    // XTQMODKEYS: CSI ?4m asks for modifyOtherKeys; answer with
                    // the level we actually track so probing apps don't hang.
                    var tmp: [32]u8 = undefined;
                    const s = std.fmt.bufPrint(&tmp, "\x1b[>4;{d}m", .{g.modify_other_keys}) catch "";
                    try resp.appendSlice(alloc, s);
                } else if (!g.csi_special) {
                    g.sgr(params);
                } else if (g.csi_len > 0 and g.csi_buf[0] == '>' and paramOr(params, 0, 0) == 4) {
                    // modifyOtherKeys: CSI > 4 ; level m
                    g.modify_other_keys = @intCast(@min(2, @max(0, paramOr(params, 1, 0))));
                }
            },
            'r' => {
                if (!g.csi_special) {
                    var top: usize = 0;
                    var bot: usize = g.rows - 1;
                    if (n > 0 and params[0] > 0) top = @min(g.rows - 1, @as(usize, @intCast(params[0])) - 1);
                    if (n > 1 and params[1] > 0) bot = @min(g.rows - 1, @as(usize, @intCast(params[1])) - 1);
                    // Invalid region (top >= bottom) resets to full screen (xterm).
                    if (top < bot) { g.scroll_top = top; g.scroll_bottom = bot; }
                    else { g.scroll_top = 0; g.scroll_bottom = g.rows - 1; }
                    g.cx = 0; g.cy = if (g.origin_mode) g.scroll_top else 0; g.pending_wrap = false;
                }
            },
            's' => if (!g.csi_special) { g.saveCursor(); },
            'u' => {
                if (g.csi_private and !g.csi_dollar) {
                    // Kitty keyboard query: CSI ? u -> report flags.
                    var tmp: [24]u8 = undefined;
                    const s = std.fmt.bufPrint(&tmp, "\x1b[?{d}u", .{g.kitty_kbd_flags}) catch "\x1b[?0u";
                    try resp.appendSlice(alloc, s);
                } else if (g.csi_len > 0 and g.csi_buf[0] == '=') {
                    // Kitty keyboard set: CSI = flags u
                    g.kitty_kbd_flags = @intCast(@min(@max(0, paramOr(params, 0, 0)), std.math.maxInt(u16)));
                } else if (g.csi_len > 0 and g.csi_buf[0] == '>') {
                    // Kitty keyboard push: CSI > flags u
                    if (g.kitty_kbd_stack_len < g.kitty_kbd_stack.len) {
                        g.kitty_kbd_stack[g.kitty_kbd_stack_len] = g.kitty_kbd_flags;
                        g.kitty_kbd_stack_len += 1;
                    }
                    g.kitty_kbd_flags = @intCast(@min(@max(0, paramOr(params, 0, 0)), std.math.maxInt(u16)));
                } else if (g.csi_len > 0 and g.csi_buf[0] == '<') {
                    // Kitty keyboard pop: CSI < n u
                    const n_pop: usize = @intCast(@max(1, paramOr(params, 0, 1)));
                    var i: usize = 0;
                    while (i < n_pop and g.kitty_kbd_stack_len > 0) : (i += 1) {
                        g.kitty_kbd_stack_len -= 1;
                        g.kitty_kbd_flags = g.kitty_kbd_stack[g.kitty_kbd_stack_len];
                    }
                } else if (!g.csi_special) {
                    g.restoreCursor();
                }
            },
            'h', 'l' => {
                if (g.csi_private) {
                    const on = final == 'h';
                    for (params) |mode| {
                        switch (mode) {
                            1048 => if (on) { g.saveCursor(); } else { g.restoreCursor(); },
                            47, 1047 => if (on) try g.enterAlt(false) else g.exitAlt(false),
                            1049 => if (on) try g.enterAlt(true) else g.exitAlt(true),
                            6 => { g.origin_mode = on; g.cx = 0; g.cy = if (on) g.scroll_top else 0; g.pending_wrap = false; },
                            7 => g.autowrap = on,
                            25 => g.cursor_visible = on,
                            2004 => g.bracketed_paste = on,
                            1004 => g.focus_events = on,
                            1 => {}, // DECCKM - cursor key mode; client forwards raw keys, no-op
                            2026 => {
                                g.sync_update = on; // tracked for DECRQM; rendering is snapshot-atomic
                                if (on) g.sync_seen = true;
                            },
                            12 => g.cursor_blink = on,
                            5 => g.reverse_video = on,
                            3 => g.deccolm = on,
                            45 => g.reverse_wrap = on,
                            69 => g.dec_lrmm = on,
                            1034 => g.meta_sends_esc = on,
                            1042 => g.bell_control = on,
                            2031 => g.color_scheme_notify = on,
                            1007 => g.alt_scroll = on,
                            1016 => g.mouse_pixels = on,
                            4, 40, 80, 2006, 2027 => {}, // recognized (DEC parity), no-op behavior
                            // Mouse tracking: button/drag/motion and the
                            // encodings are each mutually exclusive.
                            9, 1000, 1002, 1003, 1005, 1006, 1015 => {
                                const bit: u8 = switch (mode) {
                                    9 => mouse_x10,
                                    1000 => mouse_button,
                                    1002 => mouse_drag,
                                    1003 => mouse_motion,
                                    1005 => mouse_utf8,
                                    1006 => mouse_sgr,
                                    else => mouse_urxvt, // 1015
                                };
                                if (on) {
                                    const group: u8 = switch (mode) {
                                        9, 1000, 1002, 1003 => mouse_x10 | mouse_button | mouse_drag | mouse_motion,
                                        1005, 1006, 1015 => mouse_utf8 | mouse_sgr | mouse_urxvt,
                                        else => 0,
                                    };
                                    g.mouse_mode = (g.mouse_mode & ~group) | bit;
                                } else {
                                    g.mouse_mode &= ~bit;
                                }
                            },
                            else => {},
                        }
                    }
                } else if (!g.csi_special) {
                    const on = final == 'h';
                    for (params) |mode| {
                        switch (mode) {
                            4 => g.irm = on,
                            20 => g.lnm = on,
                            else => {},
                        }
                    }
                }
            },
            'n' => {
                if (g.csi_private) {
                    if (n > 0 and params[0] == 6) {
                        var tmp: [32]u8 = undefined;
                        const row = if (g.origin_mode) g.cy -| g.scroll_top else g.cy;
                        const s = std.fmt.bufPrint(&tmp, "\x1b[?{d};{d}R", .{ row + 1, g.cx + 1 }) catch "";
                        try resp.appendSlice(alloc, s);
                    } else if (n > 0 and params[0] == 5) {
                        try resp.appendSlice(alloc, "\x1b[?0n");
                    } else if (n > 0 and params[0] == 15) {
                        try resp.appendSlice(alloc, "\x1b[?13n");
                    }
                } else if (n > 0 and params[0] == 6) {
                    var tmp: [32]u8 = undefined;
                    const row = if (g.origin_mode) g.cy -| g.scroll_top else g.cy;
                    const s = std.fmt.bufPrint(&tmp, "\x1b[{d};{d}R", .{ row + 1, g.cx + 1 }) catch "";
                    try resp.appendSlice(alloc, s);
                } else if (n > 0 and params[0] == 5) {
                    try resp.appendSlice(alloc, "\x1b[0n");
                }
            },
            't' => if (!g.csi_private and !g.csi_dollar) {
                // XTWINOPS: answer text-area size/state/title; ignore others.
                const op = paramOr(params, 0, 0);
                if (op == 18) {
                    var tmp: [32]u8 = undefined;
                    const s = std.fmt.bufPrint(&tmp, "\x1b[8;{d};{d}t", .{ g.rows, g.cols }) catch "";
                    try resp.appendSlice(alloc, s);
                } else if (op == 5) {
                    try resp.appendSlice(alloc, "\x1b[3t");
                } else if (op == 14) {
                    try resp.appendSlice(alloc, "\x1b[4;0;0t");
                } else if (op == 15) {
                    try resp.appendSlice(alloc, "\x1b[5;0;0t");
                } else if (op == 16) {
                    try resp.appendSlice(alloc, "\x1b[6;0;0t");
                } else if (op == 19) {
                    var tmp: [32]u8 = undefined;
                    const s = std.fmt.bufPrint(&tmp, "\x1b[9;{d};{d}t", .{ g.rows, g.cols }) catch "";
                    try resp.appendSlice(alloc, s);
                } else if (op == 20) {
                    // report window title: OSC l <title> ST
                    try resp.appendSlice(alloc, "\x1b]l");
                    try resp.appendSlice(alloc, g.title);
                    try resp.appendSlice(alloc, "\x1b\\");
                } else if (op == 21) {
                    try resp.appendSlice(alloc, "\x1b]l");
                    try resp.appendSlice(alloc, g.title);
                    try resp.appendSlice(alloc, "\x1b\\");
                } else if (op == 22 and paramOr(params, 1, 0) == 0) {
                    // push title (CSI 22;0t), bounded so a pane cannot grow it forever
                    if (g.title_stack.items.len < 8) {
                        const copy = g.alloc.dupe(u8, g.title) catch return;
                        g.title_stack.append(g.alloc, copy) catch g.alloc.free(copy);
                    }
                } else if (op == 23 and paramOr(params, 1, 0) == 0) {
                    if (g.title_stack.pop()) |prev| {
                        if (g.title.len > 0) g.alloc.free(g.title);
                        g.title = prev;
                    }
                }
            },
            // DA1/DA2: answer both so probes don't hang (fish). DA2 reports a
            // minimal non-xterm identity to avoid steering apps into xterm-only modes.
            'c' => if ((!g.csi_special or g.csi_private) and !g.csi_dollar and (n == 0 or params[0] == 0 or params[0] == 6)) {
                try resp.appendSlice(alloc, "\x1b[?1;2c");
            } else if (!g.csi_private and !g.csi_dollar and g.csi_len > 0 and g.csi_buf[0] == '>') {
                try resp.appendSlice(alloc, "\x1b[>0;10;0c");
            } else if (!g.csi_private and !g.csi_dollar and g.csi_len > 0 and g.csi_buf[0] == '=') {
                // DA3: report a zero unit id (DECRPTUI).
                try resp.appendSlice(alloc, "\x1bP!|00000000\x1b\\");
            },
            // DECRQM: report actual state for modes we track. DECSTR: soft reset.
            'p' => if (g.csi_private and g.csi_dollar) {
                var tmp: [32]u8 = undefined;
                const mode: i32 = if (n > 0) params[0] else 0;
                const set: bool = switch (mode) {
                    1 => false, // DECCKM
                    3 => g.deccolm, // DECCOLM (80/132 columns; tracked only)
                    4 => g.irm,
                    5 => g.reverse_video, // DECSCNM
                    40 => false, // allow 80/132 mode (not implemented)
                    6 => g.origin_mode,
                    7 => g.autowrap,
                    12 => g.cursor_blink,
                    25 => g.cursor_visible,
                    45 => g.reverse_wrap, // reverse-wraparound mode
                    69 => g.dec_lrmm,
                    1034 => g.meta_sends_esc,
                    1042 => g.bell_control,
                    80 => false, // SIXEL scrolling (not implemented)
                    47, 1047, 1049 => g.alt,
                    1048 => false, // save/restore cursor action (not a latched mode)
                    1004 => g.focus_events,
                    1007 => g.alt_scroll,
                    2004 => g.bracketed_paste,
                    2006 => false, // synchronized output not parsed
                    2026 => g.sync_update,
                    2027 => false, // grapheme cluster mode (not implemented)
                    2031 => g.color_scheme_notify,
                    9 => (g.mouse_mode & mouse_x10) != 0,
                    1000 => (g.mouse_mode & mouse_button) != 0,
                    1002 => (g.mouse_mode & mouse_drag) != 0,
                    1003 => (g.mouse_mode & mouse_motion) != 0,
                    1005 => (g.mouse_mode & mouse_utf8) != 0,
                    1006 => (g.mouse_mode & mouse_sgr) != 0,
                    1015 => (g.mouse_mode & mouse_urxvt) != 0,
                    1016 => g.mouse_pixels,
                    else => {
                        const s = std.fmt.bufPrint(&tmp, "\x1b[?{d};0$y", .{mode}) catch "";
                        try resp.appendSlice(alloc, s);
                        return;
                    },
                };
                const s = std.fmt.bufPrint(&tmp, "\x1b[?{d};{d}$y", .{ mode, @as(u8, if (set) 1 else 2) }) catch "";
                try resp.appendSlice(alloc, s);
            } else if (!g.csi_private and g.csi_dollar) {
                var tmp: [32]u8 = undefined;
                const mode: i32 = if (n > 0) params[0] else 0;
                const set: bool = switch (mode) {
                    4 => g.irm,
                    else => {
                        const s = std.fmt.bufPrint(&tmp, "\x1b[{d};0$y", .{mode}) catch "";
                        try resp.appendSlice(alloc, s);
                        return;
                    },
                };
                const s = std.fmt.bufPrint(&tmp, "\x1b[{d};{d}$y", .{ mode, @as(u8, if (set) 1 else 2) }) catch "";
                try resp.appendSlice(alloc, s);
            } else if (!g.csi_private and !g.csi_dollar and g.csi_len > 0 and g.csi_buf[g.csi_len - 1] == '!') {
                // DECSTR (CSI ! p) only; other intermediates (e.g. DECSCL "p) are not resets
                g.softReset();
            },
            '{' => if (!g.csi_private and !g.csi_dollar and g.csi_len > 0 and g.csi_buf[0] == '#') {
                if (g.sgr_stack_len < g.sgr_stack.len) {
                    g.sgr_stack[g.sgr_stack_len] = .{ .fg = g.cur_fg, .bg = g.cur_bg, .ul = g.cur_ul, .ul_style = g.cur_ul_style, .attrs = g.cur_attrs };
                    g.sgr_stack_len += 1;
                }
            },
            '}' => if (!g.csi_private and !g.csi_dollar and g.csi_len > 0 and g.csi_buf[0] == '#') {
                if (g.sgr_stack_len > 0) {
                    g.sgr_stack_len -= 1;
                    const s = g.sgr_stack[g.sgr_stack_len];
                    g.cur_fg = s.fg; g.cur_bg = s.bg; g.cur_ul = s.ul; g.cur_ul_style = s.ul_style; g.cur_attrs = s.attrs;
                }
            } else if (!g.csi_private and !g.csi_dollar and g.csi_len > 0 and g.csi_buf[g.csi_len - 1] == '\'') {
                g.insertColumns(@intCast(@max(0, p0)));
            },
            '~' => if (!g.csi_private and !g.csi_dollar and g.csi_len > 0 and g.csi_buf[g.csi_len - 1] == '\'') {
                g.deleteColumns(@intCast(@max(0, p0)));
            },
            'q' => if (!g.csi_private and g.csi_len > 0 and g.csi_buf[g.csi_len - 1] == '"') {
                g.protected_mode = paramOr(params, 0, 0) == 1; // DECSCA
            } else if (!g.csi_private and g.csi_space and !g.csi_dollar) {
                g.cursor_style = @intCast(@max(0, @min(6, paramOr(params, 0, 0))));
            } else if (!g.csi_private and !g.csi_dollar and g.csi_len > 0 and g.csi_buf[0] == '>') {
                // XTVERSION: CSI > Ps q
                try resp.appendSlice(alloc, "\x1bP>|climux\x1b\\");
            },
            else => {},
        }
        g.pending_wrap = false;
    }

    fn oscReply(g: *Grid, resp: *std.ArrayList(u8), alloc: std.mem.Allocator) !void {
        const p = g.osc_buf[0..g.osc_len];
        if (std.mem.eql(u8, p, "10;?")) return resp.appendSlice(alloc, "\x1b]10;rgb:eeee/eeee/eeee\x07");
        if (std.mem.eql(u8, p, "11;?")) return resp.appendSlice(alloc, "\x1b]11;rgb:0000/0000/0000\x07");
        if (std.mem.eql(u8, p, "12;?")) return resp.appendSlice(alloc, "\x1b]12;rgb:eeee/eeee/eeee\x07");
        // Reset dynamic colors: nothing is overridden, so a query returns the defaults.
        if (std.mem.eql(u8, p, "110;?")) return resp.appendSlice(alloc, "\x1b]110;rgb:eeee/eeee/eeee\x07");
        if (std.mem.eql(u8, p, "111;?")) return resp.appendSlice(alloc, "\x1b]111;rgb:0000/0000/0000\x07");
        if (std.mem.eql(u8, p, "112;?")) return resp.appendSlice(alloc, "\x1b]112;rgb:eeee/eeee/eeee\x07");
        // OSC 4: set or query a palette entry; OSC 104 resets them.
        if (std.mem.eql(u8, p, "104")) {
            @memset(&g.palette, 0);
            return;
        }
        if (p.len > 4 and std.mem.startsWith(u8, p, "104;")) {
            const idx = std.fmt.parseInt(u16, p[4..], 10) catch return;
            if (idx < g.palette.len) g.palette[idx] = 0;
            return;
        }
        if (p.len > 4 and std.mem.startsWith(u8, p, "4;")) {
            const rest = p[2..];
            const sep = std.mem.indexOfScalar(u8, rest, ';') orelse return;
            const idx = std.fmt.parseInt(u16, rest[0..sep], 10) catch return;
            if (idx >= g.palette.len) return;
            const spec = rest[sep + 1 ..];
            if (std.mem.eql(u8, spec, "?")) {
                var tmp: [48]u8 = undefined;
                const over = g.palette[idx];
                const s = if (over != 0)
                    (std.fmt.bufPrint(&tmp, "\x1b]4;{d};rgb:{x:0>4}/{x:0>4}/{x:0>4}\x07", .{ idx, @as(u32, rgbR(over)) * 257, @as(u32, rgbG(over)) * 257, @as(u32, rgbB(over)) * 257 }) catch return)
                else
                    (std.fmt.bufPrint(&tmp, "\x1b]4;{d};rgb:8080/8080/8080\x07", .{idx}) catch return);
                try resp.appendSlice(alloc, s);
                return;
            }
            if (parseColorSpec(spec)) |rgb| g.palette[idx] = rgb;
        }
        // OSC 9: desktop notification (iTerm2/Growl style); we just ring the bell.
        if (p.len > 2 and std.mem.startsWith(u8, p, "9;")) {
            g.notify = true;
            return;
        }
        // OSC 777 (rxvt/urxvt notify) / OSC 99 (kitty notifications)
        if ((p.len > 4 and std.mem.startsWith(u8, p, "777;")) or (p.len > 3 and std.mem.startsWith(u8, p, "99;"))) {
            g.notify = true;
            return;
        }
        // OSC 7: report cwd as file://host/path (shell integration).
        if (p.len > 2 and std.mem.startsWith(u8, p, "7;")) {
            const uri = p[2..];
            if (std.mem.startsWith(u8, uri, "file://")) {
                const rest = uri["file://".len..];
                const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return;
                const raw = rest[slash..];
                var buf: [1024]u8 = undefined;
                var n: usize = 0;
                var i: usize = 0;
                while (i < raw.len and n < buf.len) {
                    if (raw[i] == '%' and i + 2 < raw.len) {
                        const hi = std.fmt.charToDigit(raw[i + 1], 16) catch null;
                        const lo = std.fmt.charToDigit(raw[i + 2], 16) catch null;
                        if (hi != null and lo != null) {
                            buf[n] = hi.? * 16 + lo.?;
                            n += 1;
                            i += 3;
                            continue;
                        }
                    }
                    buf[n] = raw[i];
                    n += 1;
                    i += 1;
                }
                if (n == 0 or buf[0] != '/') return;
                const copy = g.alloc.dupe(u8, buf[0..n]) catch return;
                if (g.cwd.len > 0) g.alloc.free(g.cwd);
                g.cwd = copy;
            }
            return;
        }
        // OSC 0/2: query or set window/pane title
        if (p.len > 2 and (std.mem.startsWith(u8, p, "0;") or std.mem.startsWith(u8, p, "2;"))) {
            const t = p[2..];
            if (std.mem.eql(u8, t, "?")) {
                const qcode: u8 = if (std.mem.startsWith(u8, p, "2;")) '2' else '0';
                try resp.append(alloc, 0x1b);
                try resp.append(alloc, ']');
                try resp.append(alloc, qcode);
                try resp.append(alloc, ';');
                try resp.appendSlice(alloc, g.title);
                try resp.append(alloc, 0x07);
                return;
            }
            if (g.title.len > 0) g.alloc.free(g.title);
            g.title = g.alloc.dupe(u8, t) catch &.{};
            return;
        }
        // OSC 8 hyperlinks: 8;params;uri
        if (p.len >= 2 and std.mem.startsWith(u8, p, "8;")) {
            // format: 8;params;URI (URI empty => end link)
            const rest = p[2..];
            const sep = std.mem.indexOfScalar(u8, rest, ';') orelse return;
            const params = rest[0..sep];
            const uri = rest[sep + 1 ..];
            if (uri.len == 0) { g.cur_link = 0; return; }
            // Identity includes params (id=...): the same URI with another id is a new link.
            // Stored form is "params;uri" so the renderer can emit `OSC 8 ; <stored> ST`.
            const key = std.fmt.allocPrint(g.alloc, "{s};{s}", .{ params, uri }) catch return;
            for (g.links.items, 0..) |s, i| {
                if (std.mem.eql(u8, s, key)) {
                    g.alloc.free(key);
                    g.cur_link = @intCast(i + 1);
                    return;
                }
            }
            if (g.links.items.len >= 65535) { // link ids are u16 (0 = none)
                g.alloc.free(key);
                return;
            }
            g.links.append(g.alloc, key) catch {
                g.alloc.free(key);
                return;
            };
            g.cur_link = @intCast(g.links.items.len);
            return;
        }
        // OSC 52 clipboard set/query.
        if (p.len > 3 and std.mem.startsWith(u8, p, "52;")) {
            const rest = p[3..];
            const sep = std.mem.indexOfScalar(u8, rest, ';') orelse return;
            const payload = rest[sep + 1 ..];
            if (payload.len == 0) return;
            if (std.mem.eql(u8, payload, "?")) {
                // clipboard query: gated by policy (default write-only denies reads)
                if (g.clipboard_read) {
                    if (g.clipboard) |clip| {
                        const enc = std.base64.standard.Encoder;
                        var out = std.ArrayList(u8).empty;
                        defer out.deinit(alloc);
                        out.appendSlice(alloc, "\x1b]52;c;") catch return;
                        const b64 = out.addManyAsSlice(alloc, enc.calcSize(clip.len)) catch return;
                        _ = enc.encode(b64, clip);
                        out.append(alloc, 0x07) catch return;
                        resp.appendSlice(alloc, out.items) catch {};
                    }
                }
                return;
            }
            const dec_len = std.base64.standard.Decoder.calcSizeForSlice(payload) catch return;
            const buf = g.alloc.alloc(u8, dec_len) catch return;
            std.base64.standard.Decoder.decode(buf, payload) catch { g.alloc.free(buf); return; };
            if (g.clipboard) |old| g.alloc.free(old);
            g.clipboard = buf;
            return;
        }
        // OSC 133 semantic prompt markers: A/B/C/D[;exit_code]
        if (p.len >= 5 and std.mem.startsWith(u8, p, "133;")) {
            const m = p[4..];
            if (m.len >= 1) {
                const kind: u8 = switch (m[0]) { 'A' => 1, 'B' => 2, 'C' => 3, 'D' => 4, else => 0 };
                if (kind != 0) {
                    var ec: i16 = 0;
                    if (kind == 4) {
                        if (std.mem.indexOfScalar(u8, m, ';')) |ix| ec = std.fmt.parseInt(i16, m[ix + 1 ..], 10) catch 0;
                    }
                    const line: u64 = (if (g.history) |h| h.total else 0) + g.cy;
                    if (g.prompt_mark_len < g.prompt_marks.len) {
                        g.prompt_marks[g.prompt_mark_len] = .{ .line = line, .kind = kind, .exit_code = ec };
                        g.prompt_mark_len += 1;
                    } else {
                        std.mem.copyForwards(PromptMark, g.prompt_marks[0 .. g.prompt_marks.len - 1], g.prompt_marks[1..]);
                        g.prompt_marks[g.prompt_marks.len - 1] = .{ .line = line, .kind = kind, .exit_code = ec };
                    }
                }
            }
            return;
        }
    }

    fn hexNib(c: u8) ?u8 {
        return if (c >= '0' and c <= '9') c - '0' else if (c >= 'a' and c <= 'f') c - 'a' + 10 else if (c >= 'A' and c <= 'F') c - 'A' + 10 else null;
    }
    fn hexDecode(in: []const u8, out: []u8) ?[]const u8 {
        if (in.len % 2 != 0 or out.len < in.len / 2) return null;
        var i: usize = 0;
        while (i < in.len) : (i += 2) {
            const hi = hexNib(in[i]) orelse return null;
            const lo = hexNib(in[i + 1]) orelse return null;
            out[i / 2] = (hi << 4) | lo;
        }
        return out[0 .. in.len / 2];
    }
    fn hexEncode(in: []const u8, out: []u8) ?[]const u8 {
        const hex = "0123456789abcdef";
        if (out.len < in.len * 2) return null;
        for (in, 0..) |b, i| { out[i * 2] = hex[b >> 4]; out[i * 2 + 1] = hex[b & 0x0f]; }
        return out[0 .. in.len * 2];
    }
    fn xtgettcapValue(name: []const u8) ?[]const u8 {
        if (std.mem.eql(u8, name, "TN") or std.mem.eql(u8, name, "name")) return "xterm-256color";
        if (std.mem.eql(u8, name, "RGB")) return "";
        if (std.mem.eql(u8, name, "Tc")) return "";
        if (std.mem.eql(u8, name, "Co") or std.mem.eql(u8, name, "colors")) return "256";
        if (std.mem.eql(u8, name, "setrgbf")) return "";
        if (std.mem.eql(u8, name, "setrgbb")) return "";
        if (std.mem.eql(u8, name, "Ms")) return "\x1b]52;%p1%s;%p2%s\x07";
        if (std.mem.eql(u8, name, "Sync")) return "\x1b[?2026%?%p1%{1}%-%tl%eh%;";
        if (std.mem.eql(u8, name, "Ss")) return "\x1b[%p1%d q";
        if (std.mem.eql(u8, name, "Se")) return "\x1b[2 q";
        if (std.mem.eql(u8, name, "kbs")) return "\x7f";
        return null;
    }

    /// Kitty graphics: answer capability queries, store payloads, record
    /// display placements, honor deletes.
    fn graphicsReply(g: *Grid, resp: *std.ArrayList(u8), alloc: std.mem.Allocator) !void {
        const semi = std.mem.indexOfScalar(u8, g.dcs_buf[0..g.dcs_len], ';') orelse g.dcs_len;
        const cmd = parseGraphicsHeader(g.dcs_buf[0..semi]) orelse return;
        const payload = g.gfx_payload.items;
        switch (cmd.action) {
            'q' => {
                // The grid can hold and replay images; whether the outer
                // terminal draws them is a client concern (placeholder if not).
                var tmp: [64]u8 = undefined;
                const s = if (cmd.id != 0)
                    (std.fmt.bufPrint(&tmp, "\x1b_Gi={d};OK\x1b\\", .{cmd.id}) catch return)
                else
                    (std.fmt.bufPrint(&tmp, "\x1b_G;OK\x1b\\", .{}) catch return);
                try resp.appendSlice(alloc, s);
            },
            't', 'T' => {
                var c2 = cmd;
                if (c2.id == 0) {
                    // id-less images: mint one, but keep appending to a partial transmission
                    var continuing = false;
                    for (g.image_data.items) |imd| {
                        if (imd.id == g.gfx_last_id and imd.partial) continuing = true;
                    }
                    c2.id = if (continuing) g.gfx_last_id else g.nextGfxId();
                    g.gfx_last_id = c2.id;
                } else g.gfx_last_id = c2.id;
                g.storeImage(c2, payload);
                if (c2.action == 'T' and !c2.more) g.placeImage(c2);
            },
            'p' => g.placeImage(cmd),
            0 => if (payload.len > 0) g.storeImage(cmd, payload), // continuation chunk (m=1/m=0 only)
            'd' => switch (cmd.delete) {
                'A' => g.images.clearRetainingCapacity(), // placements only, keep payloads
                'i', 'I' => {
                    g.dropPlacements(cmd.id);
                    if (cmd.delete == 'i') g.dropData(cmd.id);
                },
                'p', 'P' => g.dropPlacementId(cmd.id, cmd.placement),
                'c' => g.dropAtCursor(),
                else => {
                    if (cmd.id == 0) {
                        g.clearImages();
                    } else {
                        g.dropPlacements(cmd.id);
                        g.dropData(cmd.id);
                    }
                },
            },
            else => {},
        }
    }
    /// `ESC P <digits/;> q` is sixel; DECRQSS (`$q`) and XTGETTCAP (`+q`) are not.
    fn sixelParams(h: []const u8) bool {
        for (h) |ch| if (!(ch >= '0' and ch <= '9') and ch != ';') return false;
        return true;
    }
    /// Raster attributes `"Pan;Pad;Ph;Pv` carry the pixel size; default 1 cell.
    fn sixelSize(p: []const u8) struct { w: u32, h: u32 } {
        const q = std.mem.indexOfScalar(u8, p, '"') orelse return .{ .w = 8, .h = 16 };
        var it = std.mem.splitScalar(u8, p[q + 1 ..], ';');
        var vals: [4]u32 = .{ 0, 0, 0, 0 };
        for (&vals) |*v| {
            const tok = it.next() orelse break;
            var end: usize = 0;
            while (end < tok.len and tok[end] >= '0' and tok[end] <= '9') end += 1;
            v.* = std.fmt.parseInt(u32, tok[0..end], 10) catch 0;
        }
        return .{ .w = if (vals[2] > 0) vals[2] else 8, .h = if (vals[3] > 0) vals[3] else 16 };
    }
    fn nextGfxId(g: *Grid) u32 {
        const id = g.gfx_next_id;
        g.gfx_next_id +%= 1;
        if (g.gfx_next_id == 0) g.gfx_next_id = 1;
        return id;
    }
    /// Keep the sixel payload under a synthetic id and place it at the cursor.
    fn sixelReply(g: *Grid) void {
        const payload = g.gfx_payload.items;
        if (payload.len == 0) return;
        const dims = sixelSize(payload);
        const id = g.nextGfxId();
        const cmd = GraphicsCmd{
            .action = 't',
            .id = id,
            .format = sixel_format,
            .src_w = @intCast(@min(dims.w, std.math.maxInt(u16))),
            .src_h = @intCast(@min(dims.h, std.math.maxInt(u16))),
            .cols = @intCast(@max(@min(dims.w / 8, g.cols), 1)),
            .rows = @intCast(@max(@min(dims.h / 16, g.rows), 1)),
        };
        g.gfx_last_id = id;
        g.storeImage(cmd, payload);
        g.placeImage(cmd);
    }
    fn clearImages(g: *Grid) void {        for (g.image_data.items) |imd| g.alloc.free(imd.data);
        g.image_data.clearRetainingCapacity();
        g.images.clearRetainingCapacity();
    }
    fn dropPlacements(g: *Grid, id: u32) void {
        var i: usize = 0;
        while (i < g.images.items.len) {
            if (g.images.items[i].id == id) _ = g.images.swapRemove(i) else i += 1;
        }
    }
    fn dropData(g: *Grid, id: u32) void {
        var i: usize = 0;
        while (i < g.image_data.items.len) {
            if (g.image_data.items[i].id == id) {
                g.alloc.free(g.image_data.items[i].data);
                _ = g.image_data.swapRemove(i);
            } else i += 1;
        }
    }
    fn dropPlacementId(g: *Grid, id: u32, placement: u32) void {
        var i: usize = 0;
        while (i < g.images.items.len) {
            const im = g.images.items[i];
            if (im.placement == placement and (id == 0 or im.id == id)) _ = g.images.swapRemove(i) else i += 1;
        }
    }
    fn dropAtCursor(g: *Grid) void {
        const base: usize = if (g.history) |h| @intCast(h.total) else 0;
        const col: u16 = @intCast(@min(g.cx, g.cols - 1));
        var i: usize = 0;
        while (i < g.images.items.len) {
            const im = g.images.items[i];
            if (im.line == base + g.cy and im.col == col) _ = g.images.swapRemove(i) else i += 1;
        }
    }
    /// Keep an image payload (chunked transmissions append, others replace).
    /// Continuation chunks carry no action/id: they belong to `gfx_last_id`.
    fn storeImage(g: *Grid, cmd: GraphicsCmd, payload: []const u8) void {
        if (payload.len == 0) return;
        const id: u32 = if (cmd.id != 0) cmd.id else if (cmd.action == 0) g.gfx_last_id else 0;
        var total: usize = payload.len;
        for (g.image_data.items, 0..) |imd, i| {
            total += imd.data.len;
            if (imd.id != id) continue;
            if ((imd.partial or cmd.more) and imd.data.len + payload.len <= image_cap) {
                const bigger = g.alloc.realloc(imd.data, imd.data.len + payload.len) catch return;
                @memcpy(bigger[imd.data.len..], payload);
                g.image_data.items[i] = .{ .id = imd.id, .format = imd.format, .src_w = imd.src_w, .src_h = imd.src_h, .partial = cmd.more, .data = bigger };
                return;
            }
            if (payload.len > image_cap) return;
            const dup = g.alloc.dupe(u8, payload) catch return;
            g.alloc.free(imd.data);
            g.image_data.items[i] = .{ .id = id, .format = cmd.format, .src_w = cmd.src_w, .src_h = cmd.src_h, .partial = cmd.more, .data = dup };
            return;
        }
        if (payload.len > image_cap or total > image_total_cap) return;
        if (g.image_data.items.len >= 32) {
            g.alloc.free(g.image_data.items[0].data);
            _ = g.image_data.orderedRemove(0);
        }
        const dup = g.alloc.dupe(u8, payload) catch return;
        g.image_data.append(g.alloc, .{ .id = id, .format = cmd.format, .src_w = cmd.src_w, .src_h = cmd.src_h, .partial = cmd.more, .data = dup }) catch g.alloc.free(dup);
    }
    fn placeImage(g: *Grid, cmd: GraphicsCmd) void {
        // Anchor to the monotonic line number (total pushed), not the retained
        // history length: ids then survive history drops and scroll with content.
        const base: usize = if (g.history) |h| @intCast(h.total) else 0;
        // No cell size here: guess a 8x16 cell from the source pixels when the
        // app omitted c/r (kitty would use the real font metrics).
        const cols: u16 = if (cmd.cols != 0) cmd.cols else @max(cmd.src_w / 8, 1);
        const rows: u16 = if (cmd.rows != 0) cmd.rows else @max(cmd.src_h / 16, 1);
        // Same image + placement id replaces its earlier placement.
        for (g.images.items) |*old| {
            if (old.id == cmd.id and old.placement == cmd.placement) {
                old.* = .{ .id = cmd.id, .placement = cmd.placement, .line = base + g.cy, .col = @intCast(@min(g.cx, g.cols - 1)), .cols = @min(cols, g.cols), .rows = @min(rows, g.rows) };
                return;
            }
        }
        if (g.images.items.len >= 32) _ = g.images.orderedRemove(0); // bound memory
        g.images.append(g.alloc, .{
            .id = cmd.id,
            .placement = cmd.placement,
            .line = base + g.cy,
            .col = @intCast(@min(g.cx, g.cols - 1)),
            .cols = @min(cols, g.cols),
            .rows = @min(rows, g.rows),
        }) catch {};
    }
    fn dcsReply(g: *Grid, resp: *std.ArrayList(u8), alloc: std.mem.Allocator) !void {
        const p = g.dcs_buf[0..g.dcs_len];
        // DECRQSS cursor style (DECSCUSR): payload "$q q"
        if (std.mem.eql(u8, p, "$q q")) {
            var tmp: [24]u8 = undefined;
            const s = std.fmt.bufPrint(&tmp, "\x1bP1$r{d} q\x1b\\", .{g.cursor_style}) catch return;
            try resp.appendSlice(alloc, s);
            return;
        }
        // DECRQSS scroll region (DECSTBM)
        if (std.mem.eql(u8, p, "$q r")) {
            var tmp: [32]u8 = undefined;
            const s = std.fmt.bufPrint(&tmp, "\x1bP1$r{d};{d}r\x1b\\", .{ g.scroll_top + 1, g.scroll_bottom + 1 }) catch return;
            try resp.appendSlice(alloc, s);
            return;
        }
        // DECRQSS SGR (minimal): report reset when default attrs/colors, else current basic attrs.
        if (std.mem.eql(u8, p, "$qm") or std.mem.eql(u8, p, "$q m")) {
            var tmp: [64]u8 = undefined;
            const s = if (g.cur_attrs == 0 and g.cur_fg == default_color and g.cur_bg == default_color and g.cur_ul == default_color)
                "\x1bP1$r0m\x1b\\"
            else blk: {
                // shortcut: report only a few common attrs; full SGR reconstruction not worth it
                break :blk std.fmt.bufPrint(&tmp, "\x1bP1$r0m\x1b\\", .{}) catch "\x1bP1$r0m\x1b\\";
            };
            try resp.appendSlice(alloc, s);
            return;
        }
        // XTGETTCAP: +q <hex-name>[;<hex-name>...]
        if (p.len > 2 and std.mem.startsWith(u8, p, "+q")) {
            var it = std.mem.splitScalar(u8, p[2..], ';');
            while (it.next()) |hexname| {
                if (hexname.len == 0) continue;
                var name_buf: [64]u8 = undefined;
                const name = hexDecode(hexname, &name_buf) orelse continue;
                var out = std.ArrayList(u8).empty;
                defer out.deinit(alloc);
                if (xtgettcapValue(name)) |val| {
                    var vhex: [128]u8 = undefined;
                    const vh = hexEncode(val, &vhex) orelse "";
                    try out.appendSlice(alloc, "\x1bP1+r");
                    try out.appendSlice(alloc, hexname);
                    try out.append(alloc, '=');
                    try out.appendSlice(alloc, vh);
                    try out.appendSlice(alloc, "\x1b\\");
                } else {
                    try out.appendSlice(alloc, "\x1bP0+r");
                    try out.appendSlice(alloc, hexname);
                    try out.appendSlice(alloc, "\x1b\\");
                }
                try resp.appendSlice(alloc, out.items);
            }
        }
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
                        '\n', 0x0B, 0x0C => { g.row_wrap[g.cy] = false; if (g.lnm) g.cx = 0; g.linefeed(); g.pending_wrap = false; },
                        0x08 => {
                            if (g.cx > 0) g.cx -= 1 else if (g.reverse_wrap and g.cy > 0) {
                                g.cy -= 1;
                                g.cx = g.cols - 1;
                            }
                            g.pending_wrap = false;
                        },
                        '\t' => g.nextTab(),
                        0x0E => g.g1_active = true,
                        0x0F => g.g1_active = false,
                        0...0x07, 0x10...0x1A, 0x1C...0x1F, 0x7F => {},
                        else => {
                            const need: usize = if (b < 0x80) 1 else if (b & 0xE0 == 0xC0) 2 else if (b & 0xF0 == 0xE0) 3 else if (b & 0xF8 == 0xF0) 4 else 0;
                            if (need == 1) g.putCp(g.mapCharset(b)) else if (need == 0) {
                                g.putCp(0xFFFD); // invalid UTF-8 lead/continuation byte
                            } else {
                                g.utf8_buf[0] = b;
                                g.utf8_len = 1;
                                g.utf8_need = need;
                            }
                        },
                    }
                },
                .esc => {
                    switch (b) {
                        '[' => { g.state = .csi; g.csi_len = 0; g.csi_private = false; g.csi_special = false; g.csi_dollar = false; g.csi_space = false; },
                        ']' => { g.state = .osc; g.osc_len = 0; },
                        'P', 'X', '^', '_' => { g.state = .dcs; g.dcs_len = 0; g.gfx_payload.clearRetainingCapacity(); g.gfx_in_payload = false; g.sixel = false; g.apc_state = if (b == '_') 1 else 0; },
                        '(', ')' => { g.charset_target = if (b == '(') 0 else 1; g.state = .esc_charset; },
                        '*', '+', '-', '.', '/' => g.state = .esc_skip,
                        '#' => g.state = .hash_skip,
                        '=', '>' => g.state = .ground, // DECKPAM / DECKPNM (no-op)
                        'c' => { g.resetAll(); g.state = .ground; },
                        'D' => { g.row_wrap[g.cy] = false; g.pending_wrap = false; g.linefeed(); g.state = .ground; },
                        'E' => { g.row_wrap[g.cy] = false; g.pending_wrap = false; g.cx = 0; g.linefeed(); g.state = .ground; },
                        'H' => { if (g.cx < g.tab_stops.len) g.tab_stops[g.cx] = true; g.state = .ground; },
                        'M' => { g.pending_wrap = false; g.reverseIndex(); g.state = .ground; },
                        '7' => { g.saveCursor(); g.state = .ground; },
                        '8' => { g.restoreCursor(); g.state = .ground; },
                        0x20...0x22, 0x24...0x27, 0x2C => { g.esc_intermediate = true; }, // stay in esc until final
                        else => g.state = .ground,
                    }
                },
                .esc_charset => {
                    const on = b == '0';
                    if (g.charset_target == 0) g.g0_line_drawing = on else g.g1_line_drawing = on;
                    g.state = .ground;
                },
                .esc_skip => g.state = .ground,
                .hash_skip => {
                    if (b == '8') { // DECALN
                        for (g.cells) |*cell| cell.* = .{ .cp = 'E', .fg = g.cur_fg, .bg = g.cur_bg, .ul = g.cur_ul, .attrs = g.cur_attrs };
                        @memset(g.row_wrap, false);
                        g.scroll_top = 0; g.scroll_bottom = g.rows - 1;
                        g.cx = 0; g.cy = 0; g.pending_wrap = false;
                    }
                    g.state = .ground;
                },
                .osc => {
                    if (b == 0x07) {
                        g.oscReply(resp, alloc) catch {};
                        g.state = .ground;
                    } else if (b == 0x1B) {
                        g.state = .osc_esc;
                    } else if (g.osc_len < g.osc_buf.len) {
                        g.osc_buf[g.osc_len] = b;
                        g.osc_len += 1;
                    }
                },
                .osc_esc => {
                    if (b == '\\') g.oscReply(resp, alloc) catch {};
                    g.state = .ground;
                },
                .dcs => {
                    if (b == 0x1B) {
                        g.state = .dcs_esc;
                    } else if (g.sixel) {
                        if (g.gfx_payload.items.len < image_cap) g.gfx_payload.append(g.alloc, b) catch {};
                    } else if (g.apc_state == 1) {
                        if (b == 'G') {
                            g.apc_state = 2; // kitty graphics command
                        } else {
                            g.apc_state = 0;
                            if (g.dcs_len < g.dcs_buf.len) { g.dcs_buf[g.dcs_len] = b; g.dcs_len += 1; }
                        }
                    } else if (g.apc_state == 2) {
                        // kitty graphics: header up to ';', then the payload
                        if (g.gfx_in_payload) {
                            if (g.gfx_payload.items.len < image_cap) g.gfx_payload.append(g.alloc, b) catch {};
                        } else if (b == ';') {
                            g.gfx_in_payload = true;
                        } else if (g.dcs_len < g.dcs_buf.len) {
                            g.dcs_buf[g.dcs_len] = b;
                            g.dcs_len += 1;
                        }
                    } else if (b == 'q' and sixelParams(g.dcs_buf[0..g.dcs_len])) {
                        g.sixel = true; // ESC P <params> q: sixel image follows
                        g.gfx_payload.clearRetainingCapacity();
                    } else if (g.dcs_len < g.dcs_buf.len) {
                        g.dcs_buf[g.dcs_len] = b;
                        g.dcs_len += 1;
                    }
                },
                .dcs_esc => {
                    if (b == '\\') {
                        if (g.apc_state == 2) {
                            g.graphicsReply(resp, alloc) catch {};
                        } else if (g.sixel) {
                            g.sixelReply();
                        } else g.dcsReply(resp, alloc) catch {};
                    }
                    g.sixel = false;
                    g.gfx_payload.clearRetainingCapacity();
                    g.gfx_in_payload = false;
                    g.apc_state = 0;
                    g.state = .ground;
                },
                .csi => {
                    if (b >= 0x40 and b <= 0x7E) {
                        try g.csiFinal(b, resp, alloc);
                        g.state = .ground;
                    } else if (b == '?') {
                        g.csi_private = true;
                        g.csi_special = true;
                        if (g.csi_len < g.csi_buf.len) { g.csi_buf[g.csi_len] = b; g.csi_len += 1; }
                    } else if (g.csi_len < g.csi_buf.len) {
                        // private (< = >) and intermediate (0x20-0x2F, incl. '$') bytes
                        if (b == '$') g.csi_dollar = true;
                        if (b == ' ') g.csi_space = true;
                        if (b < 0x30 or b >= 0x3C) g.csi_special = true;
                        g.csi_buf[g.csi_len] = b; g.csi_len += 1;
                    }
                },
            }
        }
    }
};

/// Extract selected text as seen through the copy-mode viewport (`offset` lines
/// back from live). When `linear` is true, selection flows line-to-line
/// (ax,ay -> bx,by); otherwise it is a rectangular block (x0..x1 per row).
/// cp==0 cells are skipped; rows are joined with `\n`.
pub fn selectionText(g: *Grid, x0: usize, x1: usize, y0: usize, y1: usize, offset: usize, linear: bool) ![]u8 {
    var list = std.ArrayList(u8).empty;
    if (y1 < y0) return list.toOwnedSlice(g.alloc);
    for (y0..y1 + 1) |y| {
        if (y > y0) try list.append(g.alloc, '\n');
        var sx: usize = if (linear and y == y0) x0 else if (linear) 0 else x0;
        var ex: usize = if (linear and y == y1) x1 else if (linear) (if (g.cols > 0) g.cols - 1 else 0) else x1;
        // Wide-char boundaries: snap a start on a continuation cell back to its
        // leading cell, and extend an end on a leading cell over the trailing
        // continuation cell. The continuation itself is skipped below (cp == 0)
        // so the glyph is emitted exactly once.
        if (sx > 0 and sx < g.cols and g.viewCell(sx, y, offset).cp == 0 and cpWidth(g.viewCell(sx - 1, y, offset).cp) == 2) sx -= 1;
        if (ex + 1 < g.cols and cpWidth(g.viewCell(ex, y, offset).cp) == 2 and g.viewCell(ex + 1, y, offset).cp == 0) ex += 1;
        for (sx..ex + 1) |x| {
            const cp = g.viewCell(x, y, offset).cp;
            if (cp == 0) continue;
            var buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(cp, buf[0..]) catch continue;
            try list.appendSlice(g.alloc, buf[0..n]);
        }
    }
    return list.toOwnedSlice(g.alloc);
}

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
    try std.testing.expectEqual(@as(u32, 200), g.cellAt(4, 1).fg);
    try std.testing.expectEqual(default_color, g.cellAt(2, 1).fg);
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

test "scroll region origin mode combos" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 6, 6);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    // DECSTBM homes; origin mode homes to scroll_top; CUP is region-relative
    try g.feed("\x1b[2;5r", &resp);
    try std.testing.expectEqual(@as(usize, 0), g.cy);
    try g.feed("\x1b[?6h", &resp);
    try std.testing.expectEqual(@as(usize, 1), g.cy);
    try g.feed("\x1b[1;2H", &resp); // row 1,col 2 in region => abs row 1, col 1
    try std.testing.expectEqual(@as(usize, 1), g.cy);
    try std.testing.expectEqual(@as(usize, 1), g.cx);
    try g.feed("\x1b[99A", &resp);
    try std.testing.expectEqual(@as(usize, 1), g.cy);
    try g.feed("\x1b[99B", &resp);
    try std.testing.expectEqual(@as(usize, 4), g.cy);
    // IL/DL act only inside region and keep outside lines
    try g.feed("\x1b[?6l\x1b[1;1HT\x1b[6;1HZ\x1b[?6h", &resp);
    try g.feed("\x1b[2;1HA\r\nB\r\nC", &resp);
    try g.feed("\x1b[2;1H\x1b[L", &resp);
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("T", trimmed(g, 0, &buf));
    try std.testing.expectEqualStrings("", trimmed(g, 1, &buf));
    try std.testing.expectEqualStrings("", trimmed(g, 2, &buf));
    try std.testing.expectEqualStrings("A", trimmed(g, 3, &buf));
    try std.testing.expectEqualStrings("B", trimmed(g, 4, &buf));
    try std.testing.expectEqualStrings("Z", trimmed(g, 5, &buf));
    try g.feed("\x1b[2;1H\x1b[M", &resp);
    try std.testing.expectEqualStrings("A", trimmed(g, 2, &buf));
    try std.testing.expectEqualStrings("B", trimmed(g, 3, &buf));
    try std.testing.expectEqualStrings("", trimmed(g, 4, &buf));
    // LF below region moves down without scrolling region; RI above moves up
    try g.feed("\x1b[?6l\x1b[2;4r", &resp); // region rows 2..4
    try g.feed("\x1b[1;1HT\x1b[2;1HA\x1b[3;1HB\x1b[4;1HC\x1b[5;1HZ\x1b[6;1HQ", &resp);
    try g.feed("\x1b[5;1H\n", &resp); // below region -> moves to row 6, no scroll
    try std.testing.expectEqual(@as(usize, 5), g.cy);
    try std.testing.expectEqualStrings("T", trimmed(g, 0, &buf));
    try std.testing.expectEqualStrings("A", trimmed(g, 1, &buf));
    try std.testing.expectEqualStrings("Z", trimmed(g, 4, &buf));
    try g.feed("\x1b[1;1H\x1bM", &resp); // above region RI -> moves up to row 0
    try std.testing.expectEqual(@as(usize, 0), g.cy);
    try std.testing.expectEqualStrings("T", trimmed(g, 0, &buf));
    try std.testing.expectEqualStrings("A", trimmed(g, 1, &buf));
}

test "restoreCursor clamps to scroll region in origin mode" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 6, 6);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("\x1b[2;5r\x1b[?6h\x1b[1;1H\x1b7", &resp); // save at region top
    try g.feed("\x1b[?6l\x1b[4;6r\x1b[?6h", &resp); // new lower region
    try g.feed("\x1b8", &resp);
    try std.testing.expect(g.origin_mode);
    try std.testing.expectEqual(@as(usize, 3), g.cy);
}

test "alt-screen resize resets region/origin and keeps history" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 4, 3);
    defer g.deinit();
    try g.enableHistory();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("AAAA\r\nBBBB\r\nCCCC", &resp);
    const hlen = g.history.?.len;
    try g.feed("\x1b[?1049h\x1b[2;3r\x1b[?6h", &resp);
    try g.resize(3, 2);
    try std.testing.expect(g.alt);
    try std.testing.expectEqual(@as(usize, 0), g.scroll_top);
    try std.testing.expectEqual(@as(usize, 1), g.scroll_bottom);
    try std.testing.expect(!g.origin_mode);
    try std.testing.expectEqual(hlen, g.history.?.len);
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

test "scrollDown clamps count and handles zero" {
    const g = try Grid.init(std.testing.allocator, 3, 4);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(std.testing.allocator);
    try g.feed("111\r\n222\r\n333\r\n444", &resp);
    try g.feed("\x1b[3T", &resp); // count 3 on 4 rows used to underflow y - k
    try std.testing.expectEqual(@as(u21, ' '), g.cells[0].cp);
    try std.testing.expectEqual(@as(u21, '1'), g.cells[3 * 3].cp);
    try g.feed("\x1b[99T", &resp); // more than the screen: blanks, no underflow
    try std.testing.expectEqual(@as(u21, ' '), g.cells[3 * 3].cp);
    try g.feed("\x1b[3;1H\x1b[99L", &resp); // IL more than the region below the cursor
    try std.testing.expectEqual(@as(u21, ' '), g.cells[2 * 3].cp);
}

test "CHT/CBT huge repeat count is clamped" {
    const g = try Grid.init(std.testing.allocator, 80, 4);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(std.testing.allocator);
    try g.feed("\x1b[999999999I", &resp); // used to loop a billion times
    try std.testing.expectEqual(@as(usize, 79), g.cx);
    try g.feed("\x1b[999999999Z", &resp);
    try std.testing.expectEqual(@as(usize, 0), g.cx);
}

test "selectionText extracts inclusive rect, rows joined by newline" {
    const a = std.testing.allocator;
    var g = try Grid.init(a, 4, 3);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("ab\r\ncd\r\nef", &resp);
    const text = try selectionText(g, 0, 1, 0, 1, 0, false);
    defer a.free(text);
    try std.testing.expectEqualStrings("ab\ncd", text);
    const t2 = try selectionText(g, 0, 0, 2, 2, 0, false);
    defer a.free(t2);
    try std.testing.expectEqualStrings("e", t2);
}

test "selectionText skips cp 0 cells" {
    const a = std.testing.allocator;
    var g = try Grid.init(a, 2, 1);
    defer g.deinit();
    g.cells[0] = .{ .cp = 0 };
    g.cells[1] = .{ .cp = 'x' };
    const text = try selectionText(g, 0, 1, 0, 0, 0, false);
    defer a.free(text);
    try std.testing.expectEqualStrings("x", text);
}

test "selectionText snaps wide-char boundaries" {
    const a = std.testing.allocator;
    var g = try Grid.init(a, 4, 1);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("A\xe7\x95\x8cB", &resp);
    // Leading cell at col 1, continuation at col 2, 'B' at col 3.
    const from_cont = try selectionText(g, 2, 2, 0, 0, 0, false);
    defer a.free(from_cont);
    try std.testing.expectEqualStrings("\xe7\x95\x8c", from_cont);
    const to_lead = try selectionText(g, 1, 1, 0, 0, 0, false);
    defer a.free(to_lead);
    try std.testing.expectEqualStrings("\xe7\x95\x8c", to_lead);
    const through = try selectionText(g, 2, 3, 0, 0, 0, false);
    defer a.free(through);
    try std.testing.expectEqualStrings("\xe7\x95\x8cB", through);
}

test "selectionText linear flows across lines" {
    const a = std.testing.allocator;
    var g = try Grid.init(a, 4, 2);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("abcd\r\nefgh", &resp);
    const text = try selectionText(g, 2, 1, 0, 1, 0, true); // from (2,0) to (1,1)
    defer a.free(text);
    try std.testing.expectEqualStrings("cd\nef", text);
}

fn histLine(cp: u21) [2]Cell {
    return .{ .{ .cp = cp }, .{ .cp = cp } };
}

test "history ring push/wrap/clear" {
    const a = std.testing.allocator;
    var h = try History.init(a, 3, 2);
    defer h.deinit();
    h.push(&histLine('a'));
    h.push(&histLine('b'));
    try std.testing.expectEqual(@as(usize, 2), h.len);
    try std.testing.expectEqual(@as(u21, 'a'), h.line(0)[0].cp);
    h.push(&histLine('c'));
    h.push(&histLine('d'));
    try std.testing.expectEqual(@as(usize, 3), h.len); // capped
    try std.testing.expectEqual(@as(u21, 'b'), h.line(0)[0].cp); // oldest retained
    try std.testing.expectEqual(@as(u21, 'd'), h.line(2)[0].cp);
    try std.testing.expectEqual(@as(u64, 4), h.total);
    h.clear();
    try std.testing.expectEqual(@as(usize, 0), h.len);
    try std.testing.expectEqual(@as(u64, 4), h.total); // total stays monotonic
}

test "sgrFor emits underline styles" {
    const a = std.testing.allocator;
    var out = std.ArrayList(u8).empty;
    defer out.deinit(a);
    var last: ?Cell = null;
    try sgrFor(&out, a, .{ .attrs = attr_underline, .ul_style = 3 }, &last);
    try std.testing.expect(std.mem.indexOf(u8, out.items, ";4:3") != null);
    out.clearRetainingCapacity();
    last = null;
    try sgrFor(&out, a, .{ .attrs = attr_underline, .ul_style = 1 }, &last);
    try std.testing.expect(std.mem.indexOf(u8, out.items, ";4:1") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, ";4") != null);
}

test "history encode/decode round trip" {
    const a = std.testing.allocator;
    var h = try History.init(a, 4, 2);
    defer h.deinit();
    h.push(&.{ .{ .cp = 'x', .fg = 3 }, .{ .cp = 'y', .fg = 4 } });
    h.push(&.{ .{ .cp = 'z', .fg = 5 }, .{ .cp = 'w', .fg = 6 } });
    const bytes = try h.encode();
    defer a.free(bytes);
    var h2 = try History.decode(a, bytes);
    defer h2.deinit();
    try std.testing.expectEqual(@as(usize, 2), h2.len);
    for (0..2) |i| {
        for (0..2) |j| {
            try std.testing.expectEqual(h.line(i)[j], h2.line(i)[j]);
        }
    }
}

test "history resize truncates/pads without reflow" {
    const a = std.testing.allocator;
    var h = try History.init(a, 4, 3);
    defer h.deinit();
    h.push(&.{ .{ .cp = 'a' }, .{ .cp = 'b' }, .{ .cp = 'c' } });
    h.push(&.{ .{ .cp = 'd' }, .{ .cp = 'e' }, .{ .cp = 'f' } });
    try h.resizeNoReflow(5); // grow: logical pad
    try std.testing.expectEqual(@as(usize, 5), h.cols);
    try std.testing.expectEqual(@as(u21, 'c'), h.cellAt(0, 2).cp);
    try std.testing.expectEqual(@as(u21, ' '), h.cellAt(0, 3).cp);
    try h.resizeNoReflow(2); // shrink: truncate
    try std.testing.expectEqual(@as(usize, 2), h.cols);
    try std.testing.expectEqual(@as(u21, 'b'), h.cellAt(0, 1).cp);
    try std.testing.expectEqual(@as(u21, 'e'), h.cellAt(1, 1).cp);
    try h.resizeNoReflow(6); // grow again: order preserved
    try std.testing.expectEqual(@as(usize, 6), h.cols);
    try std.testing.expectEqual(@as(u21, 'd'), h.cellAt(1, 0).cp);
    try std.testing.expectEqual(@as(u21, 'e'), h.cellAt(1, 1).cp);
    try std.testing.expectEqual(@as(u21, ' '), h.cellAt(1, 2).cp);
}

test "history resize reflows wrapped lines" {
    const a = std.testing.allocator;
    var h = try History.init(a, 8, 5);
    defer h.deinit();
    h.pushWrapped(&.{ .{ .cp = 'a' }, .{ .cp = 'b' }, .{ .cp = 'c' }, .{ .cp = 'd' }, .{ .cp = ' ' } }, true);
    h.pushWrapped(&.{ .{ .cp = 'e' }, .{ .cp = 'f' }, .{ .cp = 'g' }, .{ .cp = 'h' }, .{ .cp = ' ' } }, false);
    try h.resize(10);
    try std.testing.expectEqual(@as(usize, 1), h.len);
    try std.testing.expectEqual(@as(u21, 'a'), h.line(0)[0].cp);
    try std.testing.expectEqual(@as(u21, 'h'), h.line(0)[8].cp);
    try std.testing.expect(!h.lineWrapped(0));
}

const TestHistSnap = struct {
    cols: usize,
    cap: usize,
    head: usize,
    len: usize,
    total: u64,
    cells: [][]Cell,
    lens: []usize,
    wraps: []bool,

    fn capture(a: std.mem.Allocator, h: *History) !TestHistSnap {
        const cells = try a.alloc([]Cell, h.len);
        errdefer a.free(cells);
        const lens = try a.alloc(usize, h.len);
        errdefer a.free(lens);
        const wraps = try a.alloc(bool, h.len);
        errdefer a.free(wraps);
        var filled: usize = 0;
        errdefer for (cells[0..filled]) |cs| a.free(cs);
        for (0..h.len) |i| {
            cells[i] = try a.dupe(Cell, h.line(i));
            filled += 1;
            lens[i] = h.lineLen(i);
            wraps[i] = h.lineWrapped(i);
        }
        return .{ .cols = h.cols, .cap = h.cap, .head = h.head, .len = h.len, .total = h.total, .cells = cells, .lens = lens, .wraps = wraps };
    }

    fn deinit(s: *TestHistSnap, a: std.mem.Allocator) void {
        for (s.cells) |cs| a.free(cs);
        a.free(s.cells);
        a.free(s.lens);
        a.free(s.wraps);
    }

    fn expectSame(s: *const TestHistSnap, h: *History) !void {
        try std.testing.expectEqual(s.cols, h.cols);
        try std.testing.expectEqual(s.cap, h.cap);
        try std.testing.expectEqual(s.head, h.head);
        try std.testing.expectEqual(s.len, h.len);
        try std.testing.expectEqual(s.total, h.total);
        for (0..s.len) |i| {
            try std.testing.expectEqualSlices(Cell, s.cells[i], h.line(i));
            try std.testing.expectEqual(s.lens[i], h.lineLen(i));
            try std.testing.expectEqual(s.wraps[i], h.lineWrapped(i));
        }
    }
};

const TestGridSnap = struct {
    cols: usize,
    rows: usize,
    cx: usize,
    cy: usize,
    scroll_top: usize,
    scroll_bottom: usize,
    origin_mode: bool,
    pending_wrap: bool,
    alt: bool,
    cells: []Cell,
    row_wrap: []bool,
    tab_stops: []bool,
    saved_main: ?[]Cell,
    saved_row_wrap: ?[]bool,
    images: []ImagePlacement,
    saved_images: ?[]ImagePlacement,
    hist: ?TestHistSnap,

    fn capture(a: std.mem.Allocator, g: *Grid) !TestGridSnap {
        const cells = try a.dupe(Cell, g.cells);
        errdefer a.free(cells);
        const row_wrap = try a.dupe(bool, g.row_wrap);
        errdefer a.free(row_wrap);
        const tab_stops = try a.dupe(bool, g.tab_stops);
        errdefer a.free(tab_stops);
        const saved_main: ?[]Cell = if (g.saved_main) |s| try a.dupe(Cell, s) else null;
        errdefer if (saved_main) |s| a.free(s);
        const saved_row_wrap: ?[]bool = if (g.saved_row_wrap) |rw| try a.dupe(bool, rw) else null;
        errdefer if (saved_row_wrap) |rw| a.free(rw);
        const images = try a.dupe(ImagePlacement, g.images.items);
        errdefer a.free(images);
        const saved_images: ?[]ImagePlacement = if (g.saved_images) |im| try a.dupe(ImagePlacement, im) else null;
        errdefer if (saved_images) |im| a.free(im);
        var hist: ?TestHistSnap = null;
        errdefer if (hist) |*hs| hs.deinit(a);
        if (g.history) |*h| hist = try TestHistSnap.capture(a, h);
        return .{
            .cols = g.cols,
            .rows = g.rows,
            .cx = g.cx,
            .cy = g.cy,
            .scroll_top = g.scroll_top,
            .scroll_bottom = g.scroll_bottom,
            .origin_mode = g.origin_mode,
            .pending_wrap = g.pending_wrap,
            .alt = g.alt,
            .cells = cells,
            .row_wrap = row_wrap,
            .tab_stops = tab_stops,
            .saved_main = saved_main,
            .saved_row_wrap = saved_row_wrap,
            .images = images,
            .saved_images = saved_images,
            .hist = hist,
        };
    }

    fn deinit(s: *TestGridSnap, a: std.mem.Allocator) void {
        a.free(s.cells);
        a.free(s.row_wrap);
        a.free(s.tab_stops);
        if (s.saved_main) |v| a.free(v);
        if (s.saved_row_wrap) |v| a.free(v);
        a.free(s.images);
        if (s.saved_images) |v| a.free(v);
        if (s.hist) |*hs| hs.deinit(a);
    }

    fn expectSame(s: *const TestGridSnap, g: *const Grid) !void {
        try std.testing.expectEqual(s.cols, g.cols);
        try std.testing.expectEqual(s.rows, g.rows);
        try std.testing.expectEqual(s.cx, g.cx);
        try std.testing.expectEqual(s.cy, g.cy);
        try std.testing.expectEqual(s.scroll_top, g.scroll_top);
        try std.testing.expectEqual(s.scroll_bottom, g.scroll_bottom);
        try std.testing.expectEqual(s.origin_mode, g.origin_mode);
        try std.testing.expectEqual(s.pending_wrap, g.pending_wrap);
        try std.testing.expectEqual(s.alt, g.alt);
        try std.testing.expectEqualSlices(Cell, s.cells, g.cells);
        try std.testing.expectEqualSlices(bool, s.row_wrap, g.row_wrap);
        try std.testing.expectEqualSlices(bool, s.tab_stops, g.tab_stops);
        try std.testing.expectEqual(s.saved_main != null, g.saved_main != null);
        if (s.saved_main) |v| try std.testing.expectEqualSlices(Cell, v, g.saved_main.?);
        try std.testing.expectEqual(s.saved_row_wrap != null, g.saved_row_wrap != null);
        if (s.saved_row_wrap) |v| try std.testing.expectEqualSlices(bool, v, g.saved_row_wrap.?);
        try std.testing.expectEqualSlices(ImagePlacement, s.images, g.images.items);
        try std.testing.expectEqual(s.saved_images != null, g.saved_images != null);
        if (s.saved_images) |v| try std.testing.expectEqualSlices(ImagePlacement, v, g.saved_images.?);
        try std.testing.expectEqual(s.hist != null, g.history != null);
        if (s.hist) |*hs| {
            var hh = g.history.?;
            try hs.expectSame(&hh);
        }
    }
};

fn expectGridShape(g: *const Grid, want_cols: usize, want_rows: usize) !void {
    try std.testing.expectEqual(want_cols, g.cols);
    try std.testing.expectEqual(want_rows, g.rows);
    try std.testing.expectEqual(want_cols * want_rows, g.cells.len);
    try std.testing.expectEqual(want_rows, g.row_wrap.len);
    try std.testing.expectEqual(want_cols, g.tab_stops.len);
    if (g.saved_main) |s| try std.testing.expectEqual(want_cols * want_rows, s.len);
    if (g.saved_row_wrap) |rw| try std.testing.expectEqual(want_rows, rw.len);
    if (g.history) |h0| {
        var hh = h0;
        try std.testing.expectEqual(want_cols, hh.cols);
        for (0..hh.len) |i| try std.testing.expect(hh.line(i).len <= want_cols);
    }
    try std.testing.expect(g.cx < want_cols);
    try std.testing.expect(g.cy < want_rows);
    try std.testing.expect(g.scroll_bottom < want_rows);
}

test "History.resizeNoReflow leaves history intact when any allocation fails" {
    const a = std.testing.allocator;
    var fail: usize = 0;
    while (true) : (fail += 1) {
        var fa = std.testing.FailingAllocator.init(a, .{});
        const al = fa.allocator();
        {
            var h = try History.init(al, 4, 8);
            defer h.deinit();
            const line0 = [_]Cell{ .{ .cp = 'a' }, .{ .cp = 'b' }, .{ .cp = 'c' }, .{ .cp = 'd' }, .{ .cp = 'e' }, .{ .cp = 'f' }, .{ .cp = 'g' }, .{ .cp = 'h' } };
            const line1 = [_]Cell{.{}} ** 8;
            const line2 = [_]Cell{ .{ .cp = 0x754C }, .{ .cp = 0 }, .{ .cp = 'x' }, .{ .cp = 'y' }, .{ .cp = 'z' }, .{ .cp = '1' }, .{ .cp = '2' }, .{ .cp = '3' } };
            const line3 = [_]Cell{ .{ .cp = 'A' }, .{ .cp = 0x754C }, .{ .cp = 0 }, .{ .cp = 'B' }, .{ .cp = 'C' }, .{ .cp = 'D' }, .{ .cp = 'E' }, .{ .cp = 'F' } };
            h.push(&line0);
            h.pushWrapped(&line1, true);
            h.push(&line2);
            h.push(&line3);
            var snap = try TestHistSnap.capture(a, &h);
            defer snap.deinit(a);
            fa.fail_index = fa.alloc_index + fail;
            fa.has_induced_failure = false;
            var failed = false;
            h.resizeNoReflow(2) catch {
                failed = true;
            };
            if (failed) {
                try snap.expectSame(&h);
                try std.testing.expectEqual(@as(usize, 8), h.cols);
            } else {
                try std.testing.expectEqual(@as(usize, 2), h.cols);
                try std.testing.expectEqual(@as(usize, 4), h.len);
                const l0 = h.line(0);
                try std.testing.expectEqual(@as(usize, 2), l0.len);
                try std.testing.expectEqual(@as(u21, 'a'), l0[0].cp);
                try std.testing.expectEqual(@as(u21, 'b'), l0[1].cp);
                try std.testing.expectEqual(@as(usize, 0), h.line(1).len);
                const l2 = h.line(2);
                try std.testing.expectEqual(@as(usize, 2), l2.len);
                try std.testing.expectEqual(@as(u21, 0x754C), l2[0].cp);
                try std.testing.expectEqual(@as(u21, 0), l2[1].cp);
                const l3 = h.line(3);
                try std.testing.expectEqual(@as(usize, 1), l3.len);
                try std.testing.expectEqual(@as(u21, 'A'), l3[0].cp);
            }
        }
        try std.testing.expectEqual(fa.allocated_bytes, fa.freed_bytes);
        if (!fa.has_induced_failure) break;
    }
}

test "Grid.resize leaves grid, history and images intact when any allocation fails" {
    const a = std.testing.allocator;
    for (0..3) |scenario| {
        var fail: usize = 0;
        while (true) : (fail += 1) {
            var fa = std.testing.FailingAllocator.init(a, .{});
            const al = fa.allocator();
            {
                const g = try Grid.init(al, 8, 4);
                defer g.deinit();
                var resp = std.ArrayList(u8).empty;
                defer resp.deinit(al);
                try g.enableHistory();
                if (scenario == 0) {
                    try g.feed("abcdefghijklmnopqrstuvwxyz0123456789ABCDEFG\r\nsecond line wraps here for width eight\r\nthird line\r\nfourth line", &resp);
                    try g.images.append(al, .{ .id = 1, .cols = 1, .rows = 1 });
                } else if (scenario == 1) {
                    try g.feed("l1\r\nl2\r\nl3\r\nl4\r\nl5\r\nl6\r\nl7", &resp);
                    try g.images.append(al, .{ .id = 2, .cols = 2, .rows = 1 });
                } else {
                    try g.feed("abcdefghijklmnopqrstuvwxyz0123456789\r\nmain two\r\nmain three\r\nmain four", &resp);
                    try g.images.append(al, .{ .id = 3, .cols = 1, .rows = 1 });
                    try g.feed("\x1b[?1049h", &resp);
                    try g.feed("alt line one\r\nalt line two\r\nalt line three", &resp);
                    try g.images.append(al, .{ .id = 4, .cols = 2, .rows = 1 });
                }
                try std.testing.expect(g.history.?.len > 0);
                if (scenario == 2) {
                    var wider = false;
                    for (0..g.history.?.len) |i| {
                        if (g.history.?.line(i).len > 5) {
                            wider = true;
                            break;
                        }
                    }
                    try std.testing.expect(wider);
                }
                var snap = try TestGridSnap.capture(a, g);
                defer snap.deinit(a);
                fa.fail_index = fa.alloc_index + fail;
                fa.has_induced_failure = false;
                var failed = false;
                if (scenario == 0) {
                    g.resize(5, 3) catch {
                        failed = true;
                    };
                } else if (scenario == 1) {
                    g.resize(8, 2) catch {
                        failed = true;
                    };
                } else {
                    g.resize(5, 2) catch {
                        failed = true;
                    };
                }
                if (failed) {
                    try snap.expectSame(g);
                } else if (scenario == 0) {
                    try expectGridShape(g, 5, 3);
                    try std.testing.expectEqual(@as(usize, 0), g.images.items.len);
                } else if (scenario == 1) {
                    try expectGridShape(g, 8, 2);
                    try std.testing.expectEqual(@as(usize, 0), g.images.items.len);
                } else {
                    try expectGridShape(g, 5, 2);
                    try std.testing.expect(g.alt);
                    try std.testing.expectEqual(@as(usize, 0), g.images.items.len);
                    try std.testing.expect(g.saved_images != null and g.saved_images.?.len == 1);
                }
            }
            try std.testing.expectEqual(fa.allocated_bytes, fa.freed_bytes);
            if (!fa.has_induced_failure) break;
        }
    }
}

test "history captures full-screen linefeed only" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 4, 3);
    defer g.deinit();
    try g.enableHistory();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("a\r\nb\r\nc\r\nd", &resp); // one full-screen scroll pushed "a"
    try std.testing.expectEqual(@as(usize, 1), g.history.?.len);
    try std.testing.expectEqual(@as(u21, 'a'), g.history.?.line(0)[0].cp);
    // non-full-screen region scroll does not capture
    try g.feed("\x1b[1;2r\x1b[2;1H\r\n", &resp);
    try std.testing.expectEqual(@as(usize, 1), g.history.?.len);
    // CSI L / CSI M do not capture
    try g.feed("\x1b[1;1H\x1b[L\x1b[M", &resp);
    try std.testing.expectEqual(@as(usize, 1), g.history.?.len);
    // rows-only resize leaves history untouched
    try g.resize(4, 5);
    try std.testing.expectEqual(@as(usize, 1), g.history.?.len);
}

test "history is not captured on the alt screen" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 4, 2);
    defer g.deinit();
    try g.enableHistory();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("a\r\nb\r\nc", &resp);
    try std.testing.expectEqual(@as(usize, 1), g.history.?.len);
    try g.feed("\x1b[?1049h", &resp);
    try g.feed("x\r\nx\r\nx\r\nx", &resp); // scrolling inside the alt app
    try std.testing.expectEqual(@as(usize, 1), g.history.?.len);
    try g.feed("\x1b[?1049l", &resp);
    try g.feed("\r\n\r\n", &resp); // normal screen scrolls append again
    try std.testing.expect(g.history.?.len > 1);
}

test "RIS and CSI 3J clear history, CSI 2J keeps it" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 4, 2);
    defer g.deinit();
    try g.enableHistory();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("a\r\nb\r\nc", &resp);
    try std.testing.expectEqual(@as(usize, 1), g.history.?.len);
    try g.feed("\x1b[2J", &resp);
    try std.testing.expectEqual(@as(usize, 1), g.history.?.len);
    try g.feed("\x1b[3J", &resp);
    try std.testing.expectEqual(@as(usize, 0), g.history.?.len);
    try g.feed("d\r\ne\r\nf", &resp);
    try std.testing.expectEqual(@as(usize, 2), g.history.?.len);
    try g.feed("\x1bc", &resp); // RIS
    try std.testing.expectEqual(@as(usize, 0), g.history.?.len);
}

test "viewCell composes history then grid" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 3, 2);
    defer g.deinit();
    try g.enableHistory();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("a\r\nb\r\nc\r\nd", &resp); // captures "a" then "b"; grid rows = c, d
    try std.testing.expectEqual(@as(usize, 2), g.history.?.len);
    for (0..g.rows) |y| {
        for (0..g.cols) |x| try std.testing.expectEqual(g.cellAt(x, y), g.viewCell(x, y, 0));
    }
    try std.testing.expectEqual(@as(u21, 'b'), g.viewCell(0, 0, 1).cp); // history line len-1
    try std.testing.expectEqual(@as(u21, 'c'), g.viewCell(0, 1, 1).cp); // then live grid row 0
    try std.testing.expectEqual(@as(u21, 'a'), g.viewCell(0, 0, 99).cp); // clamped to len
    try g.feed("\x1b[?1049h", &resp);
    try std.testing.expectEqual(g.cellAt(0, 0), g.viewCell(0, 0, 5)); // alt shows live
}

test "private/intermediate CSI takes no plain-CSI semantics" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 10, 5);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    // kitty-keyboard query and pop forms must not restore the cursor
    try g.feed("\x1b[5;5H\x1b[?u\x1b[>3u\x1b[<u", &resp);
    try std.testing.expectEqual(@as(usize, 4), g.cy);
    try std.testing.expectEqual(@as(usize, 4), g.cx);
    try std.testing.expectEqualStrings("\x1b[?0u", resp.items); // query answered, no cursor restore
    resp.clearRetainingCapacity();
    // DECXCPR (?6n) replies in DEC private form
    try g.feed("\x1b[?6n", &resp);
    try std.testing.expectEqualStrings("\x1b[?5;5R", resp.items);
    resp.clearRetainingCapacity();
    // modifyOtherKeys set/reset forms must not touch SGR
    try g.feed("\x1b[1;31;42m\x1b[>4;2m\x1b[>m", &resp);
    try std.testing.expectEqual(attr_bold, g.cur_attrs);
    try std.testing.expectEqual(@as(u16, 1), g.cur_fg);
    try std.testing.expectEqual(@as(u16, 2), g.cur_bg);
}

test "XTPUSHSGR/XTPOPSGR restores attrs" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 10, 3);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("\x1b[1;38;5;42m\x1b[#{\x1b[0m\x1b[3m\x1b[#}", &resp);
    try std.testing.expectEqual(attr_bold, g.cur_attrs);
    try std.testing.expectEqual(@as(u32, 42), g.cur_fg);
}

test "XTVERSION reports climux" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 10, 3);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("\x1b[>q", &resp);
    try std.testing.expectEqualStrings("\x1bP>|climux\x1b\\", resp.items);
}

test "1048 saves/restores cursor without alt screen" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 10, 3);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("\x1b[2;5H\x1b[?1048h\x1b[1;1H\x1b[?1048l", &resp);
    try std.testing.expectEqual(@as(usize, 1), g.cy);
    try std.testing.expectEqual(@as(usize, 4), g.cx);
    try std.testing.expect(!g.alt);
}

test "sync_update mode tracked and DECSTR soft resets" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 10, 3);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("\x1b[?2026h", &resp);
    try std.testing.expect(g.sync_update);
    try g.feed("\x1b[?2026$p", &resp);
    try std.testing.expectEqualStrings("\x1b[?2026;1$y", resp.items);
    resp.clearRetainingCapacity();
    try g.feed("\x1b[?2026l", &resp);
    try std.testing.expect(!g.sync_update);
    // DECSTR keeps screen, resets modes/attrs
    try g.feed("\x1b[1;31mX\x1b[?2004h\x1b[!p", &resp);
    try std.testing.expectEqual(@as(u21, 'X'), g.cellAt(0, 0).cp);
    try std.testing.expectEqual(default_color, g.cur_fg);
    try std.testing.expectEqual(@as(u8, 0), g.cur_attrs);
    try std.testing.expect(!g.bracketed_paste);
}

test "tracks mouse private modes" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 10, 5);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("\x1b[?1000h\x1b[?1006h", &resp);
    try std.testing.expect(g.mouse_mode & mouse_button != 0);
    try std.testing.expect(g.mouse_mode & mouse_sgr != 0);
    // button/drag/motion are exclusive
    try g.feed("\x1b[?1002h", &resp);
    try std.testing.expect(g.mouse_mode & mouse_drag != 0);
    try std.testing.expect(g.mouse_mode & mouse_button == 0);
    // encodings are exclusive
    try g.feed("\x1b[?1005h", &resp);
    try std.testing.expect(g.mouse_mode & mouse_utf8 != 0);
    try std.testing.expect(g.mouse_mode & mouse_sgr == 0);
    try g.feed("\x1b[?1002l\x1b[?1005l", &resp);
    try std.testing.expect(g.mouse_mode == 0);
}

test "XTGETTCAP replies for known caps and kitty keyboard state machine" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 10, 3);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    // XTGETTCAP TN (544e) -> xterm-256color
    try g.feed("\x1bP+q544e\x1b\\", &resp);
    try std.testing.expect(std.mem.indexOf(u8, resp.items, "\x1bP1+r544e=") != null);
    resp.clearRetainingCapacity();
    // multi-cap query (>16 bytes total) must not truncate
    try g.feed("\x1bP+q73657472676266;73657472676262\x1b\\", &resp); // setrgbf;setrgbb
    try std.testing.expect(std.mem.indexOf(u8, resp.items, "\x1bP1+r73657472676266=") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp.items, "\x1bP1+r73657472676262=") != null);
    resp.clearRetainingCapacity();
    // kitty keyboard: set flags=5, query, push 7, pop
    try g.feed("\x1b[=5u", &resp);
    try std.testing.expectEqual(@as(u16, 5), g.kitty_kbd_flags);
    try g.feed("\x1b[?u", &resp);
    try std.testing.expectEqualStrings("\x1b[?5u", resp.items);
    resp.clearRetainingCapacity();
    try g.feed("\x1b[>7u", &resp);
    try std.testing.expectEqual(@as(u16, 7), g.kitty_kbd_flags);
    try g.feed("\x1b[<u", &resp);
    try std.testing.expectEqual(@as(u16, 5), g.kitty_kbd_flags);
    // modifyOtherKeys set
    try g.feed("\x1b[>4;2m", &resp);
    try std.testing.expectEqual(@as(u8, 2), g.modify_other_keys);
}

test "DA1/DA2 and DECRQM reply truthfully" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 10, 5);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("\x1b[c", &resp);
    try std.testing.expectEqualStrings("\x1b[?1;2c", resp.items);
    resp.clearRetainingCapacity();
    try g.feed("\x1b[0c", &resp);
    try std.testing.expectEqualStrings("\x1b[?1;2c", resp.items);
    resp.clearRetainingCapacity();
    // ?25 cursor visible defaults on -> set (1)
    try g.feed("\x1b[?25$p", &resp);
    try std.testing.expectEqualStrings("\x1b[?25;1$y", resp.items);
    resp.clearRetainingCapacity();
    // alt screen off -> reset (2)
    try g.feed("\x1b[?1049$p", &resp);
    try std.testing.expectEqualStrings("\x1b[?1049;2$y", resp.items);
    resp.clearRetainingCapacity();
    // unknown mode -> not recognized (0)
    try g.feed("\x1b[?999$p", &resp);
    try std.testing.expectEqualStrings("\x1b[?999;0$y", resp.items);
    resp.clearRetainingCapacity();
    // recognized but unimplemented modes -> reset (2)
    try g.feed("\x1b[?2027$p", &resp);
    try std.testing.expectEqualStrings("\x1b[?2027;2$y", resp.items);
    resp.clearRetainingCapacity();
    try g.feed("\x1b[?2031$p", &resp);
    try std.testing.expectEqualStrings("\x1b[?2031;2$y", resp.items);
    resp.clearRetainingCapacity();
    try g.feed("\x1b[>c", &resp); // DA2: minimal non-xterm identity (unblocks fish probes)
    try std.testing.expectEqualStrings("\x1b[>0;10;0c", resp.items);
    resp.clearRetainingCapacity();
    try g.feed("\x1b[>0c", &resp);
    try std.testing.expectEqualStrings("\x1b[>0;10;0c", resp.items);
    resp.clearRetainingCapacity();
    // kitty keyboard query: report flags=0 (unsupported) so query-waiting apps don't block.
    try g.feed("\x1b[?u", &resp);
    try std.testing.expectEqualStrings("\x1b[?0u", resp.items);
}

test "DSR CPR reports current cursor after moves" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 10, 5);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("\x1b[2;3H\x1b[6n", &resp);
    try std.testing.expectEqualStrings("\x1b[2;3R", resp.items);
}

test "DSR DECXCPR ?6n reports cursor position" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 10, 5);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("\x1b[2;4H\x1b[?6n", &resp);
    try std.testing.expectEqualStrings("\x1b[?2;4R", resp.items);
}

test "CPR is margin-relative in origin mode" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 10, 6);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("\x1b[3;5r\x1b[?6h\x1b[1;1H\x1b[6n\x1b[?6n", &resp);
    try std.testing.expectEqualStrings("\x1b[1;1R\x1b[?1;1R", resp.items);
}

test "DSR 5n and ?5n report device ok" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 10, 5);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("\x1b[5n\x1b[?5n", &resp);
    try std.testing.expectEqualStrings("\x1b[0n\x1b[?0n", resp.items);
}

test "selectionText returns empty for invalid range" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 4, 2);
    defer g.deinit();
    const t = try selectionText(g, 0, 1, 2, 1, 0, false);
    defer a.free(t);
    try std.testing.expectEqualStrings("", t);
}

test "DECSTR resets mouse/focus/paste flags" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 10, 3);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("\x1b[?1000h\x1b[?1006h\x1b[?1004h\x1b[?2004h", &resp);
    try g.feed("\x1b[!p", &resp);
    resp.clearRetainingCapacity();
    try g.feed("\x1b[?1000$p\x1b[?1006$p\x1b[?1004$p\x1b[?2004$p", &resp);
    try std.testing.expectEqualStrings("\x1b[?1000;2$y\x1b[?1006;2$y\x1b[?1004;2$y\x1b[?2004;2$y", resp.items);
}

test "DECRQM reports bracketed paste toggle" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 10, 3);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("\x1b[?2004h\x1b[?2004$p", &resp);
    try std.testing.expectEqualStrings("\x1b[?2004;1$y", resp.items);
    resp.clearRetainingCapacity();
    try g.feed("\x1b[?2004l\x1b[?2004$p", &resp);
    try std.testing.expectEqualStrings("\x1b[?2004;2$y", resp.items);
}

test "DECRQM reports focus/paste/mouse modes" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 10, 3);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("\x1b[?1004$p\x1b[?2004$p\x1b[?1000$p\x1b[?1006$p", &resp);
    try std.testing.expectEqualStrings("\x1b[?1004;2$y\x1b[?2004;2$y\x1b[?1000;2$y\x1b[?1006;2$y", resp.items);
    resp.clearRetainingCapacity();
    try g.feed("\x1b[?1004h\x1b[?2004h\x1b[?1000h\x1b[?1006h", &resp);
    resp.clearRetainingCapacity();
    try g.feed("\x1b[?1004$p\x1b[?2004$p\x1b[?1000$p\x1b[?1006$p", &resp);
    try std.testing.expectEqualStrings("\x1b[?1004;1$y\x1b[?2004;1$y\x1b[?1000;1$y\x1b[?1006;1$y", resp.items);
}

test "SGR 4:x underline styles" {
    const g = try Grid.init(std.testing.allocator, 4, 1);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(std.testing.allocator);
    try g.feed("\x1b[4:3mA", &resp);
    try std.testing.expectEqual(@as(u8, 3), g.cells[0].ul_style);
    try std.testing.expect(g.cells[0].attrs & attr_underline != 0);
    try g.feed("\x1b[4:0mB", &resp); // 4:0 clears
    try std.testing.expectEqual(@as(u8, 0), g.cells[1].ul_style);
    try std.testing.expect(g.cells[1].attrs & attr_underline == 0);
    try g.feed("\x1b[4;3mC", &resp); // plain params: underline then italic
    try std.testing.expectEqual(@as(u8, 0), g.cells[2].ul_style);
    try std.testing.expect(g.cells[2].attrs & attr_italic != 0);
}

test "truecolor SGR and extra attrs" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 10, 2);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("\x1b[38;2;1;2;3;48;2;4;5;6;58;2;7;8;9;2;3;4;9mX", &resp);
    const c0 = g.cellAt(0, 0);
    try std.testing.expectEqual(rgbColor(1, 2, 3), c0.fg);
    try std.testing.expectEqual(rgbColor(4, 5, 6), c0.bg);
    try std.testing.expectEqual(rgbColor(7, 8, 9), c0.ul);
    try std.testing.expect(c0.attrs & attr_dim != 0);
    try std.testing.expect(c0.attrs & attr_italic != 0);
    try std.testing.expect(c0.attrs & attr_underline != 0);
    try std.testing.expect(c0.attrs & attr_strike != 0);
    // 22 clears bold+dim only
    try g.feed("\x1b[22mY", &resp);
    const c1 = g.cellAt(1, 0);
    try std.testing.expect(c1.attrs & attr_dim == 0);
    try std.testing.expect(c1.attrs & attr_italic != 0);
}

test "OSC color queries and DECRQSS cursor style reply" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 10, 5);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("\x1b]10;?\x07", &resp);
    try std.testing.expectEqualStrings("\x1b]10;rgb:eeee/eeee/eeee\x07", resp.items);
    resp.clearRetainingCapacity();
    try g.feed("\x1b]11;?\x1b\\", &resp); // ST terminator
    try std.testing.expectEqualStrings("\x1b]11;rgb:0000/0000/0000\x07", resp.items);
    resp.clearRetainingCapacity();
    try g.feed("\x1b]4;1;?\x07", &resp);
    try std.testing.expectEqualStrings("\x1b]4;1;rgb:8080/8080/8080\x07", resp.items);
    resp.clearRetainingCapacity();
    // DECRQSS cursor style (default 0)
    try g.feed("\x1bP$q q\x1b\\", &resp);
    try std.testing.expectEqualStrings("\x1bP1$r0 q\x1b\\", resp.items);
    resp.clearRetainingCapacity();
    // set cursor style then query
    try g.feed("\x1b[2 q", &resp);
    try std.testing.expectEqualStrings("", resp.items);
    try g.feed("\x1bP$q q\x1b\\", &resp);
    try std.testing.expectEqualStrings("\x1bP1$r2 q\x1b\\", resp.items);
    resp.clearRetainingCapacity();
    // DECRQM ?12 tracked
    try g.feed("\x1b[?12$p", &resp);
    try std.testing.expectEqualStrings("\x1b[?12;1$y", resp.items);
    resp.clearRetainingCapacity();
    // DECRQSS scroll region (default full screen)
    try g.feed("\x1bP$q r\x1b\\", &resp);
    try std.testing.expectEqualStrings("\x1bP1$r1;5r\x1b\\", resp.items);
}

test "alt-screen cursor slot is independent of DECSC and CSI s/u" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 10, 5);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("\x1b[3;3H\x1b7", &resp); // DECSC at row 2, col 2
    try g.feed("\x1b[2;2H\x1b[?1049h", &resp); // alt enter saves row 1, col 1
    try g.feed("\x1b[5;5H\x1b[?1049l", &resp); // alt exit restores row 1, col 1
    try std.testing.expectEqual(@as(usize, 1), g.cy);
    try std.testing.expectEqual(@as(usize, 1), g.cx);
    try g.feed("\x1b8", &resp); // DECRC still holds row 2, col 2
    try std.testing.expectEqual(@as(usize, 2), g.cy);
    try std.testing.expectEqual(@as(usize, 2), g.cx);
    try g.feed("\x1b[s\x1b[1;1H\x1b[u", &resp); // CSI s/u pair unaffected
    try std.testing.expectEqual(@as(usize, 2), g.cy);
    try std.testing.expectEqual(@as(usize, 2), g.cx);
}

test "IL/DL respect the scroll region and no-op outside it" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 4, 5);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("a\r\nb\r\nc\r\nd\r\ne", &resp);
    try g.feed("\x1b[2;4r", &resp); // region = rows 2..4 (1-based)
    var buf: [128]u8 = undefined;
    // cursor above the region: both are no-ops
    try g.feed("\x1b[1;1H\x1b[L\x1b[M", &resp);
    try std.testing.expectEqualStrings("a", trimmed(g, 0, &buf));
    try std.testing.expectEqualStrings("b", trimmed(g, 1, &buf));
    try std.testing.expectEqualStrings("c", trimmed(g, 2, &buf));
    try std.testing.expectEqualStrings("d", trimmed(g, 3, &buf));
    try std.testing.expectEqualStrings("e", trimmed(g, 4, &buf));
    // inside the region: IL pushes b,c down and drops d out of the region bottom
    try g.feed("\x1b[2;1H\x1b[L", &resp);
    try std.testing.expectEqualStrings("a", trimmed(g, 0, &buf));
    try std.testing.expectEqualStrings("", trimmed(g, 1, &buf));
    try std.testing.expectEqualStrings("b", trimmed(g, 2, &buf));
    try std.testing.expectEqualStrings("c", trimmed(g, 3, &buf));
    try std.testing.expectEqualStrings("e", trimmed(g, 4, &buf));
    // DL pulls b,c back up and blanks the region bottom
    try g.feed("\x1b[2;1H\x1b[M", &resp);
    try std.testing.expectEqualStrings("a", trimmed(g, 0, &buf));
    try std.testing.expectEqualStrings("b", trimmed(g, 1, &buf));
    try std.testing.expectEqualStrings("c", trimmed(g, 2, &buf));
    try std.testing.expectEqualStrings("", trimmed(g, 3, &buf));
    try std.testing.expectEqualStrings("e", trimmed(g, 4, &buf));
}

test "DECOM clamps CUP/CUU/CUD to scroll region" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 10, 6);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("\x1b[2;4r\x1b[?6h", &resp); // region rows 2-4 (1-based), origin mode on
    try g.feed("\x1b[1;1H", &resp);
    try std.testing.expectEqual(@as(usize, 1), g.cy); // top of region
    try std.testing.expectEqual(@as(usize, 0), g.cx);
    try g.feed("\x1b[99;1H", &resp);
    try std.testing.expectEqual(@as(usize, 3), g.cy); // bottom of region
    try g.feed("\x1b[99A", &resp);
    try std.testing.expectEqual(@as(usize, 1), g.cy); // CUU clamps at top
    try g.feed("\x1b[99B", &resp);
    try std.testing.expectEqual(@as(usize, 3), g.cy); // CUD clamps at bottom
}

test "DECOM clamps CNL/CPL to scroll region" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 10, 6);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("\x1b[2;4r\x1b[?6h", &resp);
    try g.feed("\x1b[1;5H", &resp);
    try std.testing.expectEqual(@as(usize, 1), g.cy);
    try g.feed("\x1b[99E", &resp);
    try std.testing.expectEqual(@as(usize, 3), g.cy);
    try std.testing.expectEqual(@as(usize, 0), g.cx);
    try g.feed("\x1b[99F", &resp);
    try std.testing.expectEqual(@as(usize, 1), g.cy);
    try std.testing.expectEqual(@as(usize, 0), g.cx);
}

test "DECOM clamps VPR to scroll region" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 10, 6);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("\x1b[2;4r\x1b[?6h", &resp);
    try g.feed("\x1b[1;1H", &resp);
    try g.feed("\x1b[99e", &resp); // VPR clamps bottom
    try std.testing.expectEqual(@as(usize, 3), g.cy);
    try g.feed("\x1b[99A", &resp);
    try std.testing.expectEqual(@as(usize, 1), g.cy); // back to top
}

test "DECOM clamps VPA to scroll region" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 10, 6);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("\x1b[2;4r\x1b[?6h", &resp);
    try g.feed("\x1b[1d", &resp);
    try std.testing.expectEqual(@as(usize, 1), g.cy);
    try g.feed("\x1b[99d", &resp);
    try std.testing.expectEqual(@as(usize, 3), g.cy);
}

test "DECOM clamps CUP/HVP to scroll region" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 10, 6);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("\x1b[2;4r\x1b[?6h", &resp);
    try g.feed("\x1b[1;3H", &resp); // CUP relative to region
    try std.testing.expectEqual(@as(usize, 1), g.cy);
    try std.testing.expectEqual(@as(usize, 2), g.cx);
    try g.feed("\x1b[99;99H", &resp);
    try std.testing.expectEqual(@as(usize, 3), g.cy);
    try std.testing.expectEqual(@as(usize, 9), g.cx);
}

test "DECOM keeps CHA horizontal-only within scroll region" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 10, 6);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("\x1b[2;4r\x1b[?6h", &resp);
    try g.feed("\x1b[2;2H", &resp); // inside region
    try g.feed("\x1b[9G", &resp); // CHA
    try std.testing.expectEqual(@as(usize, 2), g.cy);
    try std.testing.expectEqual(@as(usize, 8), g.cx);
}

test "DECOM keeps CUF/CUB horizontal-only within scroll region" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 10, 6);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("\x1b[2;4r\x1b[?6h", &resp);
    try g.feed("\x1b[2;3H", &resp);
    try g.feed("\x1b[2C", &resp); // CUF
    try std.testing.expectEqual(@as(usize, 2), g.cy);
    try std.testing.expectEqual(@as(usize, 4), g.cx);
    try g.feed("\x1b[3D", &resp); // CUB
    try std.testing.expectEqual(@as(usize, 2), g.cy);
    try std.testing.expectEqual(@as(usize, 1), g.cx);
}

test "DECOM keeps HPR horizontal-only within scroll region" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 10, 6);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("\x1b[2;4r\x1b[?6h", &resp);
    try g.feed("\x1b[2;3H", &resp);
    try g.feed("\x1b[2a", &resp); // HPR
    try std.testing.expectEqual(@as(usize, 2), g.cy);
    try std.testing.expectEqual(@as(usize, 4), g.cx);
}

test "DECOM keeps HPA backtick horizontal-only within scroll region" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 10, 6);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("\x1b[2;4r\x1b[?6h", &resp);
    try g.feed("\x1b[2;2H", &resp);
    try g.feed("\x1b[7`", &resp); // HPA (`)
    try std.testing.expectEqual(@as(usize, 2), g.cy);
    try std.testing.expectEqual(@as(usize, 6), g.cx);
}

test "DECOM keeps ICH/DCH horizontal and in-place" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 10, 6);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("\x1b[2;4r\x1b[?6h", &resp);
    try g.feed("\x1b[2;1H", &resp); // row 2 of region (abs 2)
    try g.feed("ABCDE", &resp);
    try g.feed("\x1b[2;2H", &resp); // col 2
    try std.testing.expectEqual(@as(usize, 2), g.cy);
    try std.testing.expectEqual(@as(usize, 1), g.cx);
    try g.feed("\x1b[2@", &resp); // ICH 2
    try std.testing.expectEqual(@as(usize, 2), g.cy);
    try std.testing.expectEqual(@as(usize, 1), g.cx);
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("A  BCDE", trimmed(g, 2, &buf));
    try g.feed("\x1b[2P", &resp); // DCH 2
    try std.testing.expectEqual(@as(usize, 2), g.cy);
    try std.testing.expectEqual(@as(usize, 1), g.cx);
    try std.testing.expectEqualStrings("ABCDE", trimmed(g, 2, &buf));
}

test "DECOM ED/EL use absolute screen coords" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 6, 5);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    var r: usize = 0;
    while (r < 5) : (r += 1) {
        var cmd: [16]u8 = undefined;
        const s = try std.fmt.bufPrint(&cmd, "\x1b[{d};1HROW{d}", .{ r + 1, r + 1 });
        try g.feed(s, &resp);
    }
    try g.feed("\x1b[2;4r\x1b[?6h", &resp); // origin mode, region rows 2-4
    try g.feed("\x1b[2;3H\x1b[0K", &resp); // abs row 3 (region row 2), erase to EOL
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("ROW1", trimmed(g, 0, &buf));
    try std.testing.expectEqualStrings("ROW2", trimmed(g, 1, &buf));
    try std.testing.expectEqualStrings("RO", trimmed(g, 2, &buf));
    try std.testing.expectEqualStrings("ROW4", trimmed(g, 3, &buf));
    try g.feed("\x1b[1;1H\x1b[2J", &resp); // ED 2 clears whole screen (absolute)
    r = 0;
    while (r < 5) : (r += 1) try std.testing.expectEqualStrings("", trimmed(g, r, &buf));
}

test "scroll region without DECOM keeps absolute moves" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 10, 6);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("\x1b[2;4r", &resp); // region set, origin mode OFF
    try g.feed("\x1b[1;1H", &resp); // CUP absolute
    try std.testing.expectEqual(@as(usize, 0), g.cy);
    try g.feed("\x1b[6;1H", &resp);
    try std.testing.expectEqual(@as(usize, 5), g.cy);
    try g.feed("\x1b[1;1H\x1b[1A", &resp); // CUU at top clamps to screen top
    try std.testing.expectEqual(@as(usize, 0), g.cy);
    try g.feed("\x1b[6;1H\x1b[1B", &resp); // CUD at bottom clamps to screen bottom
    try std.testing.expectEqual(@as(usize, 5), g.cy);
    try g.feed("\x1b[3;1H\x1b[99A", &resp); // crosses region upward to screen top
    try std.testing.expectEqual(@as(usize, 0), g.cy);
    try g.feed("\x1b[3;1H\x1b[99B", &resp); // crosses region downward to screen bottom
    try std.testing.expectEqual(@as(usize, 5), g.cy);
    try g.feed("\x1b[1;1f", &resp); // HVP absolute
    try std.testing.expectEqual(@as(usize, 0), g.cy);
}

test "wide char wraps at last column when DECAWM on" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 5, 3);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("\x1b[1;5H", &resp); // last column of row 1
    try g.feed("界", &resp); // wide char
    try std.testing.expectEqual(@as(u21, ' '), g.cellAt(4, 0).cp);
    try std.testing.expectEqual(@as(u21, 0x754C), g.cellAt(0, 1).cp);
    try std.testing.expectEqual(@as(u21, 0), g.cellAt(1, 1).cp);
    try std.testing.expectEqual(@as(usize, 1), g.cy);
    try std.testing.expectEqual(@as(usize, 2), g.cx);
}

test "wide char at last column does not clobber when DECAWM off" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 5, 2);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("\x1b[?7l", &resp); // autowrap off
    try g.feed("\x1b[1;5H", &resp); // last column
    try g.feed("A", &resp);
    try g.feed("界", &resp); // wide char can't fit
    try std.testing.expectEqual(@as(u21, 'A'), g.cellAt(4, 0).cp);
    try std.testing.expectEqual(@as(usize, 0), g.cy);
    try std.testing.expectEqual(@as(usize, 4), g.cx);
}

test "CUP clears pending wrap" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 3, 2);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("ABC", &resp); // fills row, sets pending_wrap
    try std.testing.expect(g.pending_wrap);
    try g.feed("\x1b[1;1H", &resp); // CUP
    try std.testing.expect(!g.pending_wrap);
    try g.feed("Z", &resp);
    try std.testing.expectEqual(@as(u21, 'Z'), g.cellAt(0, 0).cp);
    try std.testing.expectEqual(@as(u21, 'B'), g.cellAt(1, 0).cp);
    try std.testing.expectEqual(@as(usize, 0), g.cy);
}

test "CHA clears pending wrap" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 3, 2);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("ABC", &resp);
    try std.testing.expect(g.pending_wrap);
    try g.feed("\x1b[1G", &resp); // CHA col 1
    try std.testing.expect(!g.pending_wrap);
    try g.feed("Z", &resp);
    try std.testing.expectEqual(@as(u21, 'Z'), g.cellAt(0, 0).cp);
    try std.testing.expectEqual(@as(usize, 0), g.cy);
}

test "CUF/CUB clear pending wrap" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 3, 2);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("ABC", &resp);
    try std.testing.expect(g.pending_wrap);
    try g.feed("\x1b[2D", &resp); // CUB
    try std.testing.expect(!g.pending_wrap);
    try g.feed("Z", &resp);
    try std.testing.expectEqual(@as(u21, 'Z'), g.cellAt(0, 0).cp);
    try std.testing.expectEqual(@as(usize, 0), g.cy);
}

test "HPR clears pending wrap" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 3, 2);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("ABC", &resp);
    try std.testing.expect(g.pending_wrap);
    try g.feed("\x1b[1a", &resp); // HPR
    try std.testing.expect(!g.pending_wrap);
    try g.feed("Z", &resp);
    try std.testing.expectEqual(@as(u21, 'Z'), g.cellAt(2, 0).cp);
}

test "VPA clears pending wrap" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 3, 2);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("ABC", &resp);
    try std.testing.expect(g.pending_wrap);
    try g.feed("\x1b[1d", &resp); // VPA row 1
    try std.testing.expect(!g.pending_wrap);
    try g.feed("Z", &resp);
    try std.testing.expectEqual(@as(u21, 'Z'), g.cellAt(2, 0).cp);
}

test "CUU/CUD clear pending wrap" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 3, 3);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("\x1b[2;1H", &resp); // row 2
    try g.feed("ABC", &resp);
    try std.testing.expect(g.pending_wrap);
    try g.feed("\x1b[1A", &resp); // CUU
    try std.testing.expect(!g.pending_wrap);
    try g.feed("\x1b[3;1H", &resp);
    try g.feed("ABC", &resp);
    try std.testing.expect(g.pending_wrap);
    try g.feed("\x1b[1B", &resp); // CUD (clamped)
    try std.testing.expect(!g.pending_wrap);
}

test "CNL/CPL clear pending wrap" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 3, 3);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("\x1b[2;1H", &resp);
    try g.feed("ABC", &resp);
    try std.testing.expect(g.pending_wrap);
    try g.feed("\x1b[1E", &resp); // CNL
    try std.testing.expect(!g.pending_wrap);
    try g.feed("\x1b[2;1H", &resp);
    try g.feed("ABC", &resp);
    try std.testing.expect(g.pending_wrap);
    try g.feed("\x1b[1F", &resp); // CPL
    try std.testing.expect(!g.pending_wrap);
}

test "VPR clears pending wrap" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 3, 3);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("\x1b[2;1H", &resp);
    try g.feed("ABC", &resp);
    try std.testing.expect(g.pending_wrap);
    try g.feed("\x1b[1e", &resp); // VPR
    try std.testing.expect(!g.pending_wrap);
}

test "CSI s/u restore clears pending wrap" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 3, 2);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("\x1b[1;1H\x1b[s", &resp); // save at 1,1
    try g.feed("ABC", &resp); // pending wrap
    try std.testing.expect(g.pending_wrap);
    try g.feed("\x1b[u", &resp); // restore
    try std.testing.expect(!g.pending_wrap);
    try std.testing.expectEqual(@as(usize, 0), g.cx);
    try std.testing.expectEqual(@as(usize, 0), g.cy);
}

test "DECRC clears pending wrap" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 3, 2);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("\x1b[1;1H\x1b7", &resp); // save
    try g.feed("ABC", &resp);
    try std.testing.expect(g.pending_wrap);
    try g.feed("\x1b8", &resp); // DECRC
    try std.testing.expect(!g.pending_wrap);
    try std.testing.expectEqual(@as(usize, 0), g.cx);
    try std.testing.expectEqual(@as(usize, 0), g.cy);
}

test "wide char in 1-col grid does not write past row" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 1, 2);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("界", &resp);
    // No room for a lead+continuation pair: the char degrades to a blank
    // instead of leaving an orphan lead on the next row.
    try std.testing.expectEqual(@as(u21, ' '), g.cellAt(0, 0).cp);
    try std.testing.expectEqual(@as(u21, ' '), g.cellAt(0, 1).cp); // untouched, no orphan continuation
    for (g.cells) |cell| try std.testing.expectEqual(@as(u21, ' '), cell.cp);
    try std.testing.expectEqual(@as(usize, 0), g.cx);
    try std.testing.expect(g.pending_wrap);
}

test "overwriting wide-char continuation clears lead" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 5, 2);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("界", &resp); // wide at 0,0-0,1
    try g.feed("\x1b[1;2H", &resp); // move to continuation cell
    try g.feed("A", &resp);
    try std.testing.expectEqual(@as(u21, ' '), g.cellAt(0, 0).cp);
    try std.testing.expectEqual(@as(u21, 'A'), g.cellAt(1, 0).cp);
}

test "overwriting wide-char lead clears stale continuation" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 5, 2);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("界", &resp); // wide at 0,0-0,1
    try g.feed("\x1b[1;1H", &resp); // move to lead
    try g.feed("A", &resp);
    try std.testing.expectEqual(@as(u21, 'A'), g.cellAt(0, 0).cp);
    try std.testing.expectEqual(@as(u21, ' '), g.cellAt(1, 0).cp);
}

test "ECH erase continuation clears orphan lead" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 5, 2);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("界B", &resp); // wide + B
    try g.feed("\x1b[1;2H", &resp); // on continuation
    try g.feed("\x1b[1X", &resp); // ECH 1
    try std.testing.expectEqual(@as(u21, ' '), g.cellAt(0, 0).cp);
    try std.testing.expectEqual(@as(u21, ' '), g.cellAt(1, 0).cp);
    try std.testing.expectEqual(@as(u21, 'B'), g.cellAt(2, 0).cp);
}

test "IRM inserts characters and DECRQM reports mode 4" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 5, 2);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("AC", &resp);
    try g.feed("\x1b[1;2H", &resp);
    try g.feed("\x1b[4h", &resp); // IRM on
    try g.feed("B", &resp);
    try std.testing.expectEqual(@as(u21, 'A'), g.cellAt(0, 0).cp);
    try std.testing.expectEqual(@as(u21, 'B'), g.cellAt(1, 0).cp);
    try std.testing.expectEqual(@as(u21, 'C'), g.cellAt(2, 0).cp);
    resp.clearRetainingCapacity();
    try g.feed("\x1b[4$p", &resp); // DECRQM
    try std.testing.expectEqualStrings("\x1b[4;1$y", resp.items);
    resp.clearRetainingCapacity();
    try g.feed("\x1b[4l", &resp); // IRM off
    try g.feed("\x1b[4$p", &resp);
    try std.testing.expectEqualStrings("\x1b[4;2$y", resp.items);
}

test "HTS/TBC custom tab stops used by tab CHT CBT" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 20, 1);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("\x1b[3g", &resp); // clear all tab stops
    try g.feed("\x1b[1;1H", &resp);
    try g.feed("\x1b[1;5H\x1bH", &resp); // set stop at col 4
    try g.feed("\x1b[1;11H\x1bH", &resp); // set stop at col 10
    try g.feed("\x1b[1;1H\t", &resp);
    try std.testing.expectEqual(@as(usize, 4), g.cx);
    try g.feed("\t", &resp);
    try std.testing.expectEqual(@as(usize, 10), g.cx);
    try g.feed("\x1b[Z", &resp); // CBT
    try std.testing.expectEqual(@as(usize, 4), g.cx);
    try g.feed("\x1b[2I", &resp); // CHT x2 from col 4 -> 10 -> end
    try std.testing.expectEqual(@as(usize, 19), g.cx);
    try g.feed("\x1b[1;5H\x1b[0g", &resp); // clear stop at col 4
    try g.feed("\x1b[1;1H\t", &resp);
    try std.testing.expectEqual(@as(usize, 10), g.cx);
}


test "alt-screen exit restores row_wrap" {
    const a = std.testing.allocator;
    var g = try Grid.init(a, 4, 2);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    g.row_wrap[0] = true;
    try g.feed("\x1b[?1049h", &resp);
    try std.testing.expect(!g.row_wrap[0]);
    try g.feed("\x1b[?1049l", &resp);
    try std.testing.expect(g.row_wrap[0]);
}
test "alt-screen resize resets origin/scroll region" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 10, 6);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("\x1b[?1049h", &resp);
    try g.feed("\x1b[2;4r\x1b[?6h", &resp);
    try std.testing.expect(g.origin_mode);
    try g.resize(10, 8);
    try std.testing.expect(!g.origin_mode);
    try std.testing.expectEqual(@as(usize, 0), g.scroll_top);
    try std.testing.expectEqual(@as(usize, 7), g.scroll_bottom);
}

test "DEC line drawing charset maps box chars" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 10, 2);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("\x1b(0lqk\x1b(B", &resp);
    try std.testing.expectEqual(@as(u21, 0x250C), g.cellAt(0, 0).cp);
    try std.testing.expectEqual(@as(u21, 0x2500), g.cellAt(1, 0).cp);
    try std.testing.expectEqual(@as(u21, 0x2510), g.cellAt(2, 0).cp);
}

test "1049 saves/restores cursor but 1047 does not" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 10, 4);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("\x1b[2;3H", &resp); // move cursor
    try std.testing.expectEqual(@as(usize, 2), g.cx);
    try std.testing.expectEqual(@as(usize, 1), g.cy);
    try g.feed("\x1b[?1047h", &resp); // alt screen (no cursor save)
    try g.feed("\x1b[1;1H", &resp);
    try g.feed("\x1b[?1047l", &resp); // leave
    try std.testing.expectEqual(@as(usize, 0), g.cx); // not restored
    try std.testing.expectEqual(@as(usize, 0), g.cy);

    try g.feed("\x1b[3;4H", &resp);
    try g.feed("\x1b[?1049h", &resp); // save+alt
    try g.feed("\x1b[1;1H", &resp);
    try g.feed("\x1b[?1049l", &resp); // leave+restore
    try std.testing.expectEqual(@as(usize, 3), g.cx);
    try std.testing.expectEqual(@as(usize, 2), g.cy);
}

test "DECSTBM keeps region across resize and works with origin+save restore" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 10, 6);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("\x1b[2;5r", &resp); // scroll region rows 2-5
    try g.feed("\x1b[?6h", &resp);  // origin mode
    try g.feed("\x1b[1;1H", &resp); // top of region
    try std.testing.expectEqual(@as(usize, 1), g.cy);
    try g.feed("\x1b7", &resp);     // save
    try g.feed("\x1b[3;1H", &resp); // move within region
    try std.testing.expectEqual(@as(usize, 3), g.cy);
    try g.feed("\x1b8", &resp);     // restore
    try std.testing.expectEqual(@as(usize, 1), g.cy);
    try g.resize(10, 8);
    try std.testing.expectEqual(@as(usize, 1), g.scroll_top);
    try std.testing.expectEqual(@as(usize, 4), g.scroll_bottom);
    try g.resize(10, 4); // shrink clamps bottom; region still valid
    try std.testing.expectEqual(@as(usize, 1), g.scroll_top);
    try std.testing.expectEqual(@as(usize, 3), g.scroll_bottom);
    try g.resize(10, 2); // too small for region -> reset
    try std.testing.expectEqual(@as(usize, 0), g.scroll_top);
    try std.testing.expectEqual(@as(usize, 1), g.scroll_bottom);
}

test "normal resize shrink pushes top lines to history and keeps cursor" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 4, 4);
    defer g.deinit();
    try g.enableHistory();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("a\r\nb\r\nc\r\nd", &resp);
    try std.testing.expectEqual(@as(usize, 3), g.cy); // on 'd' row
    try g.resize(4, 2);
    try std.testing.expectEqual(@as(usize, 1), g.cy);
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("c", trimmed(g, 0, &buf));
    try std.testing.expectEqualStrings("d", trimmed(g, 1, &buf));
    try std.testing.expect(g.history.?.len == 2);
}

test "alt resize shrink keeps screen stable (no history push)" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 4, 4);
    defer g.deinit();
    try g.enableHistory();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("a\r\nb\r\nc\r\nd", &resp);
    try g.feed("\x1b[?1049h", &resp);
    try g.feed("1\r\n2\r\n3\r\n4", &resp);
    try g.resize(4, 2);
    try std.testing.expectEqual(@as(usize, 0), g.history.?.len);
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("1", trimmed(g, 0, &buf));
    try std.testing.expectEqualStrings("2", trimmed(g, 1, &buf));
}

test "normal resize keeps origin-mode cursor inside scroll region" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 10, 6);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("\x1b[2;5r\x1b[?6h", &resp); // region rows 2-5, origin on
    try g.feed("\x1b[4;1H", &resp); // row 4 inside region
    try std.testing.expectEqual(@as(usize, 4), g.cy);
    try g.resize(10, 4); // shrinks; region clamps to 2-3
    try std.testing.expect(g.origin_mode);
    try std.testing.expectEqual(@as(usize, 1), g.scroll_top);
    try std.testing.expectEqual(@as(usize, 3), g.scroll_bottom);
    try std.testing.expect(g.cy >= g.scroll_top and g.cy <= g.scroll_bottom);
}



test "normal width resize reflows wrapped lines and keeps cursor" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 5, 3);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("abcd efgh", &resp); // wraps: "abcd " / "efgh"
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("abcd ", lineStr(g, 0, &buf));
    try std.testing.expect(g.row_wrap[0]);
    try g.resize(10, 3);
    try std.testing.expectEqualStrings("abcd efgh", trimmed(g, 1, &buf));
    try std.testing.expect(!g.row_wrap[1]);
    try std.testing.expectEqual(@as(usize, 1), g.cy);
    try std.testing.expectEqual(@as(usize, 9), g.cx);
}

test "DECSC/DECRC restore attrs wrap origin subset and LNM" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 10, 4);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("\x1b[1;31m\x1b[?7h\x1b[?6h", &resp); // bold+red, autowrap, origin
    try g.feed("\x1b7", &resp); // save
    try g.feed("\x1b[0m\x1b[?7l\x1b[?6l", &resp);
    try g.feed("\x1b8", &resp); // restore
    try std.testing.expect(g.autowrap);
    try std.testing.expect(g.origin_mode);
    try std.testing.expect(g.cur_attrs & attr_bold != 0);
    try std.testing.expectEqual(@as(u32, 1), g.cur_fg);
    // LNM: LF acts as CR+LF
    g.resetAll();
    try g.feed("AB\x1b[20h\n", &resp);
    try std.testing.expectEqual(@as(usize, 0), g.cx);
    try std.testing.expectEqual(@as(usize, 1), g.cy);
}

test "IL/DL respect scroll region and origin mode" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 4, 5);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("1\r\n2\r\n3\r\n4\r\n5", &resp);
    try g.feed("\x1b[2;4r\x1b[?6h\x1b[2;1H\x1b[1L", &resp); // region 2-4, origin mode, cursor at region row 2 => screen row 2
    var b: [8]u8 = undefined;
    try std.testing.expectEqualStrings("1", trimmed(g, 0, &b));
    try std.testing.expectEqualStrings("2", trimmed(g, 1, &b));
    try std.testing.expectEqualStrings("", trimmed(g, 2, &b));
    try std.testing.expectEqualStrings("3", trimmed(g, 3, &b));
    try std.testing.expectEqualStrings("5", trimmed(g, 4, &b)); // outside region
    try g.feed("\x1b[1M", &resp); // delete line at cursor in region
    try std.testing.expectEqualStrings("2", trimmed(g, 1, &b));
    try std.testing.expectEqualStrings("3", trimmed(g, 2, &b));
    try std.testing.expectEqualStrings("", trimmed(g, 3, &b));
}

test "DECIC/DECDC insert and delete columns" {
    const g = try Grid.init(std.testing.allocator, 5, 2);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(std.testing.allocator);
    try g.feed("abcde\r\nfghij", &resp);
    try g.feed("\x1b[2G", &resp); // cursor to column 1 (0-based)
    try g.feed("\x1b[2'}", &resp); // DECIC 2
    try std.testing.expectEqual(@as(u21, 'a'), g.cells[0].cp);
    try std.testing.expectEqual(@as(u21, ' '), g.cells[1].cp);
    try std.testing.expectEqual(@as(u21, ' '), g.cells[2].cp);
    try std.testing.expectEqual(@as(u21, 'b'), g.cells[3].cp);
    try std.testing.expectEqual(@as(u21, 'c'), g.cells[4].cp);
    try g.feed("\x1b[1'~", &resp); // DECDC 1
    try std.testing.expectEqual(@as(u21, 'a'), g.cells[0].cp);
    try std.testing.expectEqual(@as(u21, ' '), g.cells[1].cp);
    try std.testing.expectEqual(@as(u21, 'b'), g.cells[2].cp);
    try std.testing.expectEqual(@as(u21, 'c'), g.cells[3].cp);
    try std.testing.expectEqual(@as(u21, ' '), g.cells[4].cp);
}

test "DECIC splitting a wide pair leaves no orphan half" {
    const g = try Grid.init(std.testing.allocator, 6, 1);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(std.testing.allocator);
    try g.feed("\u{4E00}", &resp); // wide lead at 0, continuation at 1
    try g.feed("\x1b[1;2H", &resp); // cursor onto the continuation
    try g.feed("\x1b[1'}", &resp); // DECIC 1
    for (0..g.cols) |x| {
        const cell = g.cells[x];
        try std.testing.expect(!(cell.cp == 0 and (x == 0 or g.cells[x - 1].cp == 0)));
        try std.testing.expect(!(cpWidth(cell.cp) == 2 and x + 1 < g.cols and g.cells[x + 1].cp != 0));
    }
}

test "ICH/DCH/ECH clear wide-char orphans" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 6, 1);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    // U+4E00 '一' is wide
    try g.feed("A\u{4E00}B", &resp); // A, wide(2 cols), B => "A一B"
    try g.feed("\x1b[1;2H\x1b[1P", &resp); // cursor on wide lead, DCH 1
    try std.testing.expect(g.cells[1].cp != 0); // no orphan continuation left behind
    g.resetAll();
    try g.feed("A\u{4E00}B", &resp);
    try g.feed("\x1b[1;2H\x1b[1@", &resp); // ICH at wide lead
    try std.testing.expect(g.cells[1].cp == ' ' or g.cells[1].cp == 0);
    try std.testing.expect(g.cells[2].cp != 0);
    g.resetAll();
    try g.feed("A\u{4E00}B", &resp);
    try g.feed("\x1b[1;2H\x1b[1X", &resp); // ECH at wide lead
    try std.testing.expect(g.cells[1].cp == ' ');
    try std.testing.expect(g.cells[2].cp == ' ');
}

test "DECSTR soft reset keeps screen and resets modes" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 6, 3);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("hello\r\nworld", &resp);
    try g.feed("\x1b[4h\x1b[?6h\x1b[2;3r\x1b[1;31m", &resp); // IRM, origin, scroll, SGR
    try g.feed("\x1b[!p", &resp); // DECSTR
    var b: [8]u8 = undefined;
    try std.testing.expectEqualStrings("hello", trimmed(g, 0, &b));
    try std.testing.expectEqualStrings("world", trimmed(g, 1, &b));
    try std.testing.expect(!g.irm);
    try std.testing.expect(!g.origin_mode);
    try std.testing.expectEqual(@as(usize, 0), g.scroll_top);
    try std.testing.expectEqual(@as(usize, 2), g.scroll_bottom);
    try std.testing.expectEqual(default_color, g.cur_fg);
    try std.testing.expectEqual(@as(u8, 0), g.cur_attrs);
    try std.testing.expect(g.autowrap);
    try std.testing.expect(g.cursor_visible);
}

test "RIS ESC c clears screen history and modes" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 5, 2);
    defer g.deinit();
    try g.enableHistory();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("a\r\nb\r\nc", &resp); // push history
    try g.feed("\x1b[4h\x1b[?6h", &resp);
    try std.testing.expect(g.history.?.len > 0);
    try g.feed("\x1bc", &resp);
    var b: [8]u8 = undefined;
    try std.testing.expectEqualStrings("", trimmed(g, 0, &b));
    try std.testing.expectEqual(@as(usize, 0), g.history.?.len);
    try std.testing.expect(!g.irm);
    try std.testing.expect(!g.origin_mode);
    try std.testing.expectEqual(@as(usize, 0), g.cx);
    try std.testing.expectEqual(@as(usize, 0), g.cy);
}

test "SU/SD scroll region edges and keep cursor" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 4, 5);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("1\r\n2\r\n3\r\n4\r\n5", &resp);
    try g.feed("\x1b[2;4r\x1b[1;1H", &resp); // region 2-4, cursor outside
    try g.feed("\x1b[1S", &resp); // SU
    var b: [8]u8 = undefined;
    try std.testing.expectEqualStrings("1", trimmed(g, 0, &b));
    try std.testing.expectEqualStrings("3", trimmed(g, 1, &b));
    try std.testing.expectEqualStrings("4", trimmed(g, 2, &b));
    try std.testing.expectEqualStrings("", trimmed(g, 3, &b));
    try std.testing.expectEqualStrings("5", trimmed(g, 4, &b));
    try std.testing.expectEqual(@as(usize, 0), g.cx);
    try std.testing.expectEqual(@as(usize, 0), g.cy); // cursor untouched
    try g.feed("\x1b[1T", &resp); // SD
    try std.testing.expectEqualStrings("1", trimmed(g, 0, &b));
    try std.testing.expectEqualStrings("", trimmed(g, 1, &b));
    try std.testing.expectEqualStrings("3", trimmed(g, 2, &b));
    try std.testing.expectEqualStrings("4", trimmed(g, 3, &b));
}

test "IL/DL no-op outside scroll region" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 4, 5);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("1\r\n2\r\n3\r\n4\r\n5", &resp);
    try g.feed("\x1b[2;4r\x1b[1;1H\x1b[1L", &resp); // cursor outside region
    var b: [8]u8 = undefined;
    try std.testing.expectEqualStrings("1", trimmed(g, 0, &b));
    try std.testing.expectEqualStrings("2", trimmed(g, 1, &b));
    try std.testing.expectEqualStrings("3", trimmed(g, 2, &b));
    try std.testing.expectEqualStrings("4", trimmed(g, 3, &b));
    try std.testing.expectEqualStrings("5", trimmed(g, 4, &b));
    try g.feed("\x1b[5;1H\x1b[1M", &resp); // outside below
    try std.testing.expectEqualStrings("5", trimmed(g, 4, &b));
}

test "normal width reflow widen then narrow preserves text" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 5, 2);
    defer g.deinit();
    try g.enableHistory();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("ABCDE", &resp); // wraps at 5
    try g.resize(10, 2);
    var b: [16]u8 = undefined;
    try std.testing.expectEqualStrings("ABCDE", trimmed(g, 0, &b));
    try g.resize(3, 2);
    try std.testing.expectEqualStrings("ABC", trimmed(g, 0, &b));
    try std.testing.expectEqualStrings("DE", trimmed(g, 1, &b));
}

test "alt resize keeps history unchanged" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 5, 2);
    defer g.deinit();
    try g.enableHistory();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("1\r\n2\r\n3", &resp); // push history
    const before = g.history.?.len;
    try g.feed("\x1b[?1049h", &resp);
    try g.resize(3, 1);
    try g.feed("\x1b[?1049l", &resp);
    try std.testing.expectEqual(before, g.history.?.len);
}

test "DECALN fills screen with E and resets margins" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 4, 2);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("hi", &resp);
    try g.feed("\x1b[2;2r", &resp);
    try g.feed("\x1b#8", &resp);
    var b: [8]u8 = undefined;
    try std.testing.expectEqualStrings("EEEE", trimmed(g, 0, &b));
    try std.testing.expectEqualStrings("EEEE", trimmed(g, 1, &b));
    try std.testing.expectEqual(@as(usize, 0), g.scroll_top);
    try std.testing.expectEqual(@as(usize, 1), g.scroll_bottom);
    try std.testing.expectEqual(@as(usize, 0), g.cx);
    try std.testing.expectEqual(@as(usize, 0), g.cy);
}


test "DECSCUSR set and DECRQSS query" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 4, 2);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("\x1b[2 q", &resp);
    try std.testing.expectEqual(@as(u8, 2), g.cursor_style);
    resp.clearRetainingCapacity();
    try g.feed("\x1bP$q q\x1b\\", &resp);
    try std.testing.expect(std.mem.indexOf(u8, resp.items, "2 q") != null);
}


test "REP repeats last graphic char" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 6, 1);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("A\x1b[3b", &resp); // A + REP 3 => AAAA
    var b: [8]u8 = undefined;
    try std.testing.expectEqualStrings("AAAA", trimmed(g, 0, &b));
}


test "EL uses current SGR bg (BCE)" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 4, 1);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("ABCD", &resp);
    try g.feed("\x1b[1;3H\x1b[41m\x1b[K", &resp); // erase from col 3 with red bg
    try std.testing.expectEqual(@as(u21, 'A'), g.cells[0].cp);
    try std.testing.expectEqual(@as(u32, 1), g.cells[2].bg);
    try std.testing.expectEqual(@as(u32, 1), g.cells[3].bg);
}


test "DECRQSS DECSTBM and SGR replies" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 10, 6);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("\x1b[2;5r", &resp);
    resp.clearRetainingCapacity();
    try g.feed("\x1bP$q r\x1b\\", &resp);
    try std.testing.expect(std.mem.indexOf(u8, resp.items, "\x1bP1$r2;5r\x1b\\") != null);
    resp.clearRetainingCapacity();
    try g.feed("\x1bP$qm\x1b\\", &resp);
    try std.testing.expect(std.mem.indexOf(u8, resp.items, "$r0m") != null);
}


test "DECKPAM/DECKPNM ignored" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 4, 2);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("A\x1b=B\x1b>C", &resp);
    var b: [8]u8 = undefined;
    try std.testing.expectEqualStrings("ABC", trimmed(g, 0, &b));
}


test "1049 restore after DECSTBM and alt resize" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 6, 4);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("\x1b[2;4r\x1b[2;2H\x1b[?1049h", &resp);
    try g.resize(5, 3);
    try g.feed("\x1b[?1049l", &resp);
    try std.testing.expectEqual(@as(usize, 1), g.cx); // saved cursor col (0-based)
    try std.testing.expectEqual(@as(usize, 1), g.cy);
    try std.testing.expectEqual(@as(usize, 0), g.scroll_top);
    try std.testing.expectEqual(@as(usize, 2), g.scroll_bottom);
}

test "alt-screen enter/exit leaks nothing when any allocation fails" {
    const a = std.testing.allocator;
    // Walk every allocation point: an OOM mid-enterAlt must neither leak nor
    // leave saved_main/saved_row_wrap/saved_images dangling (double free).
    var fail: usize = 0;
    while (true) : (fail += 1) {
        var fa = std.testing.FailingAllocator.init(a, .{ .fail_index = fail });
        const al = fa.allocator();
        const g = Grid.init(al, 6, 2) catch {
            try std.testing.expectEqual(fa.allocated_bytes, fa.freed_bytes);
            if (!fa.has_induced_failure) break;
            continue;
        };
        {
            defer g.deinit();
            var resp = std.ArrayList(u8).empty;
            defer resp.deinit(al);
            g.images.append(al, .{ .id = 1, .cols = 2, .rows = 1 }) catch {};
            g.feed("\x1b[?1049h", &resp) catch {};
            g.feed("\x1b[?1049l", &resp) catch {};
            g.feed("\x1b[?47h", &resp) catch {};
            g.feed("\x1b[?47l", &resp) catch {};
        }
        try std.testing.expectEqual(fa.allocated_bytes, fa.freed_bytes);
        if (!fa.has_induced_failure) break;
    }
}

test "OSC 8 hyperlink set and end" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 10, 1);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("\x1b]8;;https://x\x07link\x1b]8;;\x07", &resp);
    try std.testing.expectEqual(@as(usize, 1), g.links.items.len);
    try std.testing.expectEqual(@as(u16, 1), g.cells[0].link);
    try std.testing.expectEqual(@as(u16, 0), g.cur_link);
}

test "DECSCA protects cells from selective erase" {
    const g = try Grid.init(std.testing.allocator, 8, 2);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(std.testing.allocator);
    try g.feed("\x1b[1\"qAB\x1b[0\"qCD", &resp); // AB protected, CD not
    try g.feed("\x1b[1G\x1b[?K", &resp); // DECSEL: erase unprotected to end of line
    try std.testing.expectEqual(@as(u21, 'A'), g.cells[0].cp);
    try std.testing.expectEqual(@as(u21, 'B'), g.cells[1].cp);
    try std.testing.expectEqual(@as(u21, ' '), g.cells[2].cp);
    try std.testing.expectEqual(@as(u21, ' '), g.cells[3].cp);
    try g.feed("\x1b[K", &resp); // plain erase clears everything
    try std.testing.expectEqual(@as(u21, ' '), g.cells[0].cp);
}

test "OSC 8 id= separates links with the same URI" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 10, 1);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("\x1b]8;id=a;https://x\x07A\x1b]8;id=b;https://x\x07B\x1b]8;;\x07", &resp);
    try std.testing.expectEqual(@as(usize, 2), g.links.items.len);
    try std.testing.expectEqualStrings("id=a;https://x", g.links.items[0]);
    try std.testing.expectEqualStrings("id=b;https://x", g.links.items[1]);
    try std.testing.expect(g.cells[0].link != g.cells[1].link);
}

test "OSC 52 clipboard query returns stored base64" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 4, 1);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("\x1b]52;c;aGk=\x07", &resp);
    // default write-only: query denied
    resp.clearRetainingCapacity();
    try g.feed("\x1b]52;c;?\x07", &resp);
    try std.testing.expect(std.mem.indexOf(u8, resp.items, "\x1b]52;c;") == null);
    // allow reads
    g.clipboard_read = true;
    resp.clearRetainingCapacity();
    try g.feed("\x1b]52;c;?\x07", &resp);
    try std.testing.expect(std.mem.indexOf(u8, resp.items, "\x1b]52;c;aGk=\x07") != null);
}

test "tab stops survive grow and drop on shrink" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 10, 2);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("\x1b[1;4H\x1bH", &resp); // tab stop at col 3
    try g.resize(6, 2);
    try std.testing.expect(g.tab_stops[3]);
    try g.resize(2, 2);
    try std.testing.expect(g.tab_stops[0]);
}

test "DECSTBM invalid region resets to full screen" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 10, 5);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("\x1b[2;4r\x1b[4;2r", &resp);
    try std.testing.expectEqual(@as(usize, 0), g.scroll_top);
    try std.testing.expectEqual(@as(usize, 4), g.scroll_bottom);
}

test "CSI 3J clears history and screen" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 5, 2);
    defer g.deinit();
    try g.enableHistory();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("a\r\nb\r\nc", &resp);
    try std.testing.expect(g.history.?.len > 0);
    try g.feed("\x1b[3J", &resp);
    try std.testing.expectEqual(@as(usize, 0), g.history.?.len);
    var b: [8]u8 = undefined;
    try std.testing.expectEqualStrings("", trimmed(g, 0, &b));
}

test "REP at last column wraps and repeats on next row" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 4, 2);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("ABCD\x1b[2b", &resp);
    var b: [8]u8 = undefined;
    try std.testing.expectEqualStrings("ABCD", trimmed(g, 0, &b));
    try std.testing.expectEqualStrings("DD", trimmed(g, 1, &b));
}

test "DECSTR clears saved cursor and SGR stack" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 6, 2);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("\x1b[1;31m\x1b[#{\x1b7\x1b[3;4H", &resp);
    try std.testing.expectEqual(@as(u8, 1), g.sgr_stack_len);
    try g.feed("\x1b[!p", &resp);
    try std.testing.expectEqual(@as(u8, 0), g.sgr_stack_len);
    try std.testing.expectEqual(@as(usize, 0), g.saved_cx);
    try std.testing.expectEqual(@as(usize, 0), g.saved_cy);
    try std.testing.expectEqual(@as(u8, 0), g.saved_attrs);
    try std.testing.expectEqual(default_color, g.saved_fg);
}

test "DECTCEM toggles cursor visibility and DECRQM reports it" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 4, 2);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("\x1b[?25l", &resp);
    try std.testing.expect(!g.cursor_visible);
    resp.clearRetainingCapacity();
    try g.feed("\x1b[?25$p", &resp);
    try std.testing.expect(std.mem.indexOf(u8, resp.items, ";2$y") != null);
    try g.feed("\x1b[?25h", &resp);
    try std.testing.expect(g.cursor_visible);
    resp.clearRetainingCapacity();
    try g.feed("\x1b[?25$p", &resp);
    try std.testing.expect(std.mem.indexOf(u8, resp.items, ";1$y") != null);
}

test "erase clears hyperlink id" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 8, 1);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("\x1b]8;;https://x\x07link\x1b[2K", &resp);
    try std.testing.expectEqual(@as(u16, 0), g.cells[0].link);
    try std.testing.expectEqual(@as(u21, ' '), g.cells[0].cp);
}

test "origin-mode CUP VPA and HVP clamp to scroll region" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 6, 5);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);
    try g.feed("\x1b[2;4r\x1b[?6h", &resp);

    try g.feed("\x1b[7;1H", &resp); // CUP beyond bottom -> clamped to row 3
    try std.testing.expectEqual(@as(usize, 3), g.cy);
    try std.testing.expectEqual(@as(usize, 0), g.cx);

    try g.feed("\x1b[1;9H", &resp); // CUP into scroll top, col past edge
    try std.testing.expectEqual(@as(usize, 1), g.cy);
    try std.testing.expectEqual(@as(usize, 5), g.cx);

    try g.feed("\x1b[9d", &resp); // VPA beyond bottom
    try std.testing.expectEqual(@as(usize, 3), g.cy);

    try g.feed("\x1b[9;9f", &resp); // HVP beyond both
    try std.testing.expectEqual(@as(usize, 3), g.cy);
    try std.testing.expectEqual(@as(usize, 5), g.cx);
}

test "XTQMODKEYS query reports current modifyOtherKeys level" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 4, 1);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);

    try g.feed("\x1b[?4m", &resp);
    try std.testing.expectEqualStrings("\x1b[>4;0m", resp.items);
    resp.clearRetainingCapacity();

    try g.feed("\x1b[>4;2m", &resp);
    try std.testing.expectEqual(@as(u8, 2), g.modify_other_keys);
    resp.clearRetainingCapacity();
    try g.feed("\x1b[?4m", &resp);
    try std.testing.expectEqualStrings("\x1b[>4;2m", resp.items);
}

test "DA3 tertiary device attributes reply" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 4, 1);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);

    try g.feed("\x1b[=c", &resp);
    try std.testing.expectEqualStrings("\x1bP!|00000000\x1b\\", resp.items);
    resp.clearRetainingCapacity();
    try g.feed("\x1b[=0c", &resp);
    try std.testing.expectEqualStrings("\x1bP!|00000000\x1b\\", resp.items);
}

test "OSC 9 notification is flagged" {
    const g = try Grid.init(std.testing.allocator, 10, 4);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(std.testing.allocator);
    try g.feed("\x1b]9;build done\x07", &resp);
    try std.testing.expect(g.notify);
    g.notify = false;
    try g.feed("\x1b]9;\x07", &resp); // empty message: no notification
    try std.testing.expect(!g.notify);
}

test "OSC 7 tracks the pane cwd with percent decoding" {
    const g = try Grid.init(std.testing.allocator, 10, 4);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(std.testing.allocator);
    try g.feed("\x1b]7;file://host/tmp/a%20b\x07", &resp);
    try std.testing.expectEqualStrings("/tmp/a b", g.cwd);
    try g.feed("\x1b]7;file:///x\x07", &resp);
    try std.testing.expectEqualStrings("/x", g.cwd);
    try g.feed("\x1b]7;not-a-uri\x07", &resp); // ignored
    try std.testing.expectEqualStrings("/x", g.cwd);
}





test "reverse-wraparound moves BS to the previous line" {
    const g = try Grid.init(std.testing.allocator, 3, 3);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(std.testing.allocator);
    try g.feed("ab\r\n", &resp); // row 1, col 0
    try g.feed("\x08", &resp);
    try std.testing.expectEqual(@as(usize, 1), g.cy);
    try std.testing.expectEqual(@as(usize, 0), g.cx);
    try g.feed("\x1b[?45h", &resp);
    try g.feed("\x08", &resp);
    try std.testing.expectEqual(@as(usize, 0), g.cy);
    try std.testing.expectEqual(@as(usize, 2), g.cx);
    resp.clearRetainingCapacity();
    try g.feed("\x1b[?45$p", &resp);
    try std.testing.expect(std.mem.indexOf(u8, resp.items, "\x1b[?45;1$y") != null);
}





test "OSC 4 palette set, query and reset" {
    const g = try Grid.init(std.testing.allocator, 10, 4);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(std.testing.allocator);
    try g.feed("\x1b]4;1;#ff0000\x07", &resp);
    try std.testing.expectEqual(rgbColor(255, 0, 0), g.palette[1]);
    resp.clearRetainingCapacity();
    try g.feed("\x1b]4;1;?\x07", &resp);
    try std.testing.expect(std.mem.indexOf(u8, resp.items, "rgb:ffff/0000/0000") != null);
    resp.clearRetainingCapacity();
    try g.feed("\x1b]4;1;?\x07\x1b]104;1\x07", &resp);
    try std.testing.expectEqual(@as(u32, 0), g.palette[1]);
    try g.feed("\x1b]4;1;#00ff00\x07", &resp);
    try std.testing.expectEqual(rgbColor(0, 255, 0), g.palette[1]);
    try g.feed("\x1b]104\x07", &resp);
    try std.testing.expectEqual(@as(u32, 0), g.palette[1]);
    try g.feed("\x1b]4;2;rgb:f/8/0\x07", &resp);
    try std.testing.expectEqual(rgbColor(255, 136, 0), g.palette[2]);
    resp.clearRetainingCapacity();
    try g.feed("\x1b]4;2;?\x07", &resp);
    try std.testing.expect(std.mem.indexOf(u8, resp.items, "rgb:ffff/8888/0000") != null);
}

test "CSI 20 t reports the window title" {
    const g = try Grid.init(std.testing.allocator, 10, 4);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(std.testing.allocator);
    try g.feed("\x1b]2;hello\x07", &resp);
    resp.clearRetainingCapacity();
    try g.feed("\x1b[20t", &resp);
    try std.testing.expectEqualStrings("\x1b]lhello\x1b\\", resp.items);
}

test "OSC 110/111/112 reset queries reply with defaults" {
    const g = try Grid.init(std.testing.allocator, 10, 4);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(std.testing.allocator);
    try g.feed("\x1b]110;?\x07", &resp);
    try std.testing.expect(std.mem.indexOf(u8, resp.items, "\x1b]110;rgb:") != null);
    resp.clearRetainingCapacity();
    try g.feed("\x1b]111;?\x07", &resp);
    try std.testing.expect(std.mem.indexOf(u8, resp.items, "\x1b]111;rgb:") != null);
    resp.clearRetainingCapacity();
    try g.feed("\x1b]112;?\x07", &resp);
    try std.testing.expect(std.mem.indexOf(u8, resp.items, "\x1b]112;rgb:") != null);
    resp.clearRetainingCapacity();
    try g.feed("\x1b]110\x07", &resp); // plain reset: no reply
    try std.testing.expectEqual(@as(usize, 0), resp.items.len);
}

test "CSI 22;0t / 23;0t push and pop the title" {
    const g = try Grid.init(std.testing.allocator, 10, 4);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(std.testing.allocator);
    try g.feed("\x1b]2;first\x07", &resp);
    try g.feed("\x1b[22;0t", &resp);
    try g.feed("\x1b]2;second\x07", &resp);
    try std.testing.expectEqualStrings("second", g.title);
    try g.feed("\x1b[23;0t", &resp);
    try std.testing.expectEqualStrings("first", g.title);
    try g.feed("\x1b[23;0t", &resp); // empty stack: no-op
    try std.testing.expectEqualStrings("first", g.title);
}

test "OSC 0/2 title query replies with current title" {
    const a = std.testing.allocator;
    const g = try Grid.init(a, 4, 1);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(a);

    try g.feed("\x1b]0;my title\x07", &resp);
    resp.clearRetainingCapacity();
    try g.feed("\x1b]0;?\x07", &resp);
    try std.testing.expectEqualStrings("\x1b]0;my title\x07", resp.items);
    resp.clearRetainingCapacity();
    try g.feed("\x1b]2;?\x1b\\", &resp);
    try std.testing.expectEqualStrings("\x1b]2;my title\x07", resp.items);
}

test "History total grows monotonically while len is capped" {
    const a = std.testing.allocator;
    var h = try History.init(a, 2, 4);
    defer h.deinit();
    const line = [_]Cell{ .{ .cp = 'x' }, .{}, .{}, .{} };
    h.push(&line);
    h.push(&line);
    h.push(&line);
    try std.testing.expectEqual(@as(usize, 2), h.len);
    try std.testing.expectEqual(@as(u64, 3), h.total);
}

test "History resize keeps total monotonic" {
    const a = std.testing.allocator;
    var h = try History.init(a, history_cap, 8);
    defer h.deinit();
    const line = [_]Cell{ .{ .cp = 'x' }, .{}, .{}, .{}, .{}, .{}, .{}, .{} };
    h.push(&line);
    h.push(&line);
    const before = h.total;
    try h.resize(2);
    try std.testing.expect(h.total >= before);
    try std.testing.expect(h.total >= h.len);
}

test "fuzz: resize between every feed keeps history ids coherent" {
    var prng = std.Random.DefaultPrng.init(0xbeef);
    const rnd = prng.random();
    const alphabet = "\x1b[]();?0123456789;:<>=$'\"mHJKhlABCDEFGSTLMPX@`bcdefgnqrstu\\\x07\x9b\x90\x98\x9d\x80\xffxyz ~\u{4E00}";
    var it: usize = 0;
    while (it < 150) : (it += 1) {
        const g = try Grid.init(std.testing.allocator, rnd.intRangeAtMost(u16, 1, 12), rnd.intRangeAtMost(u16, 1, 6));
        defer g.deinit();
        g.history_limit = rnd.intRangeAtMost(u32, 1, 40);
        try g.enableHistory();
        var prev_total: u64 = 0;
        var k: usize = 0;
        while (k < 25) : (k += 1) {
            var buf: [48]u8 = undefined;
            const n = rnd.intRangeAtMost(usize, 1, buf.len);
            for (buf[0..n]) |*b| b.* = alphabet[rnd.intRangeLessThan(usize, 0, alphabet.len)];
            var resp = std.ArrayList(u8).empty;
            defer resp.deinit(std.testing.allocator);
            g.feed(buf[0..n], &resp) catch {};
            // resize on every iteration, alternating shrink/grow
            _ = g.resize(rnd.intRangeAtMost(u16, 1, 12), rnd.intRangeAtMost(u16, 1, 6)) catch {
                try std.testing.expect(g.rows >= 1 and g.cols >= 1);
                continue;
            };
            const h = &g.history.?;
            // absolute line ids never go backwards, and the retained window
            // stays inside [total-len, total)
            try std.testing.expect(h.total >= prev_total);
            try std.testing.expect(h.total >= h.len);
            prev_total = h.total;
            for (0..h.len) |hy| {
                _ = h.cellAt(hy, 0);
                _ = h.lineWrapped(hy);
            }
            // no orphan wide halves: every continuation follows a lead of
            // width 2, and every lead is followed by a continuation (a line's
            // trailing cells may be trimmed, so a final lead is fine)
            for (0..h.len) |hy| {
                var pending_lead = false;
                for (0..h.cols) |x| {
                    const c = h.cellAt(hy, x);
                    if (pending_lead) {
                        try std.testing.expectEqual(@as(u21, 0), c.cp);
                        pending_lead = false;
                        continue;
                    }
                    if (c.cp == 0 and x > 0) try std.testing.expect(cpWidth(h.cellAt(hy, x - 1).cp) == 2);
                    if (cpWidth(c.cp) == 2) pending_lead = true;
                }
            }
        }
    }
}

test "fuzz: random bytes and resizes do not panic" {
    var prng = std.Random.DefaultPrng.init(0x12345678);
    const rnd = prng.random();
    const alphabet = "\x1b[]();?0123456789;:<>=$'\"mHJKhlABCDEFGSTLMPX@`bcdefgnqrstu\\\x07\x9b\x90\x98\x9d\x80\xffxyz ~}#{!";
    var it: usize = 0;
    while (it < 400) : (it += 1) {
        const g = try Grid.init(std.testing.allocator, rnd.intRangeAtMost(u16, 1, 20), rnd.intRangeAtMost(u16, 1, 10));
        defer g.deinit();
        var k: usize = 0;
        while (k < 40) : (k += 1) {
            var buf: [64]u8 = undefined;
            const n = rnd.intRangeAtMost(usize, 1, buf.len);
            for (buf[0..n]) |*b| b.* = alphabet[rnd.intRangeLessThan(usize, 0, alphabet.len)];
            var resp = std.ArrayList(u8).empty;
            defer resp.deinit(std.testing.allocator);
            g.feed(buf[0..n], &resp) catch {};
            if (rnd.boolean()) _ = g.resize(rnd.intRangeAtMost(u16, 1, 20), rnd.intRangeAtMost(u16, 1, 10)) catch {};
        }
    }
}

test "CR LF NEL and LNM behavior" {
    const g = try Grid.init(std.testing.allocator, 5, 3);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(std.testing.allocator);
    try g.feed("ABCDE\rZ", &resp);
    try std.testing.expectEqual(@as(u21, 'Z'), g.cellAt(0, 0).cp);
    try std.testing.expectEqual(@as(u21, 'B'), g.cellAt(1, 0).cp);
    try g.feed("\n", &resp);
    try std.testing.expectEqual(@as(usize, 1), g.cy);
    try std.testing.expectEqual(@as(usize, 1), g.cx); // LF only: column preserved
    try g.feed("\x1b[20h", &resp); // LNM on
    try g.feed("X\n", &resp);
    try std.testing.expectEqual(@as(usize, 2), g.cy);
    try std.testing.expectEqual(@as(usize, 0), g.cx); // LF acts as CRLF
    try g.feed("\x1b[20l", &resp); // LNM off
    try g.feed("\x1bE", &resp); // NEL
    try std.testing.expectEqual(@as(usize, 0), g.cx);
}

test "scroll region top/bottom combos and in/out region scrolling" {
    const g = try Grid.init(std.testing.allocator, 4, 5);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(std.testing.allocator);
    try g.feed("1\r\n2\r\n3\r\n4\r\n5", &resp);
    try g.feed("\x1b[2;4r", &resp); // region rows 2-4
    try g.feed("\x1b[4;1H", &resp); // bottom of region
    try g.feed("\n", &resp); // scroll inside region
    try std.testing.expectEqual(@as(u21, '1'), g.cellAt(0, 0).cp);
    try std.testing.expectEqual(@as(u21, '3'), g.cellAt(0, 1).cp);
    try std.testing.expectEqual(@as(u21, '4'), g.cellAt(0, 2).cp);
    try std.testing.expectEqual(@as(u21, '5'), g.cellAt(0, 4).cp);
    try g.feed("\x1b[2;1H\x1bM", &resp); // reverse index at top of region
    try std.testing.expectEqual(@as(u21, ' '), g.cellAt(0, 1).cp);
    try std.testing.expectEqual(@as(u21, '3'), g.cellAt(0, 2).cp);
}

test "insert/delete chars lines erase chars and erase display" {
    const g = try Grid.init(std.testing.allocator, 5, 3);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(std.testing.allocator);
    try g.feed("ABCDE\r\nFGHIJ\r\nKLMNO", &resp);
    try g.feed("\x1b[2;2H\x1b[2@", &resp); // ICH
    try std.testing.expectEqual(@as(u21, 'F'), g.cellAt(0, 1).cp);
    try std.testing.expectEqual(@as(u21, 'G'), g.cellAt(3, 1).cp);
    try g.feed("\x1b[2;2H\x1b[2P", &resp); // DCH
    try std.testing.expectEqual(@as(u21, 'G'), g.cellAt(1, 1).cp);
    try g.feed("\x1b[2;1H\x1b[1L", &resp); // IL
    try std.testing.expectEqual(@as(u21, 'A'), g.cellAt(0, 0).cp);
    try std.testing.expectEqual(@as(u21, ' '), g.cellAt(0, 1).cp);
    try g.feed("\x1b[2;1H\x1b[1M", &resp); // DL
    try std.testing.expectEqual(@as(u21, 'F'), g.cellAt(0, 1).cp);
    try g.feed("\x1b[1;2H\x1b[2X", &resp); // ECH
    try std.testing.expectEqual(@as(u21, 'A'), g.cellAt(0, 0).cp);
    try std.testing.expectEqual(@as(u21, ' '), g.cellAt(1, 0).cp);
    try std.testing.expectEqual(@as(u21, 'D'), g.cellAt(3, 0).cp);
    try g.feed("\x1b[2J", &resp); // ED 2
    try std.testing.expectEqual(@as(u21, ' '), g.cellAt(0, 0).cp);
}

test "DECSC DECRC save restore cursor SGR origin charset wrap" {
    const g = try Grid.init(std.testing.allocator, 8, 5);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(std.testing.allocator);
    try g.feed("\x1b[2;4r\x1b[?6h", &resp); // origin mode in region
    try g.feed("\x1b(0", &resp); // G0 line drawing
    try g.feed("\x1b[1;4;33m", &resp);
    try g.feed("\x1b[2;3H", &resp); // row 2 of region
    try g.feed("\x1b7", &resp); // DECSC
    try g.feed("\x1b[?6l\x1b(B\x1b[0m\x1b[1;1H", &resp);
    try g.feed("\x1b8", &resp); // DECRC
    try std.testing.expect(g.origin_mode);
    try std.testing.expect(g.g0_line_drawing);
    try std.testing.expect((g.cur_attrs & attr_bold) != 0);
    try std.testing.expectEqual(@as(u32, 3), g.cur_fg);
    try std.testing.expectEqual(@as(usize, 2), g.cy); // scroll_top(1) + (2-1)
    try std.testing.expectEqual(@as(usize, 2), g.cx);
}

test "resize preserves cursor attrs wrap origin charset and reflows visible/history" {
    const g = try Grid.init(std.testing.allocator, 4, 3);
    defer g.deinit();
    try g.enableHistory();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(std.testing.allocator);
    try g.feed("\x1b(0", &resp);
    try g.feed("\x1b[1;31m", &resp);
    try g.feed("ABCD", &resp); // soft wrap
    try g.feed("EF", &resp);
    try std.testing.expect(g.row_wrap[0]);
    try g.resize(6, 3);
    try std.testing.expect(g.g0_line_drawing);
    try std.testing.expect((g.cur_attrs & attr_bold) != 0);
    try std.testing.expectEqual(@as(u32, 1), g.cur_fg);
    // after reflow "ABCDEF" fits on one row
    try std.testing.expectEqual(@as(u21, 'A'), g.cellAt(0, 0).cp);
    try std.testing.expectEqual(@as(u21, 'F'), g.cellAt(5, 0).cp);
}

test "normal screen height shrink preserves top rows into scrollback" {
    const g = try Grid.init(std.testing.allocator, 4, 4);
    defer g.deinit();
    try g.enableHistory();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(std.testing.allocator);
    try g.feed("1\r\n2\r\n3\r\n4", &resp); // cursor on row 4 (index 3)
    try g.resize(4, 2);
    try std.testing.expect(g.history != null);
    try std.testing.expect(g.history.?.len >= 2);
    try std.testing.expectEqual(@as(u21, '1'), g.history.?.line(0)[0].cp);
    try std.testing.expectEqual(@as(u21, '2'), g.history.?.line(1)[0].cp);
    try std.testing.expectEqual(@as(u21, '3'), g.cellAt(0, 0).cp);
    try std.testing.expectEqual(@as(u21, '4'), g.cellAt(0, 1).cp);
}

test "width reflow keeps soft wraps as wrapped rows not hard breaks" {
    const g = try Grid.init(std.testing.allocator, 5, 3);
    defer g.deinit();
    try g.enableHistory();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(std.testing.allocator);
    try g.feed("HELLO", &resp); // fills and wraps softly
    try g.feed("WORLD", &resp);
    try std.testing.expect(g.row_wrap[0]);
    try g.resize(10, 3);
    // wrapped HELLO+WORLD should reflow back into one merged line
    try std.testing.expectEqual(@as(u21, 'H'), g.cellAt(0, 1).cp);
    try std.testing.expectEqual(@as(u21, 'D'), g.cellAt(9, 1).cp);
    try std.testing.expect(!g.row_wrap[1]);
}

test "alt screen resize is stable and independent from scrollback" {
    const g = try Grid.init(std.testing.allocator, 4, 2);
    defer g.deinit();
    try g.enableHistory();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(std.testing.allocator);
    try g.feed("A\r\nB", &resp);
    try g.feed("\x1b[?1049h", &resp);
    try g.feed("XY", &resp);
    try g.resize(6, 3);
    try std.testing.expect(g.alt);
    try std.testing.expectEqual(@as(u21, 'X'), g.cellAt(0, 0).cp);
    try std.testing.expectEqual(@as(u21, 'Y'), g.cellAt(1, 0).cp);
    try g.feed("\x1b[?1049l", &resp);
    try std.testing.expect(!g.alt);
    try std.testing.expectEqual(@as(u21, 'A'), g.cellAt(0, 0).cp);
}

test "wide chars combining emoji null bytes and invalid utf8" {
    const g = try Grid.init(std.testing.allocator, 6, 2);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(std.testing.allocator);
    try g.feed("\x00A", &resp); // NUL ignored
    try std.testing.expectEqual(@as(u21, 'A'), g.cellAt(0, 0).cp);
    try g.feed("界", &resp); // CJK wide
    try std.testing.expectEqual(@as(u21, 0x754C), g.cellAt(1, 0).cp);
    try std.testing.expectEqual(@as(u21, 0), g.cellAt(2, 0).cp);
    try g.feed("e\u{0301}", &resp); // combining accent dropped (no combining support)
    try std.testing.expectEqual(@as(u21, 'e'), g.cellAt(3, 0).cp);
    try g.feed("😀", &resp); // emoji wide
    try std.testing.expectEqual(@as(u21, 0x1F600), g.cellAt(4, 0).cp);
    // invalid UTF-8 bytes become replacement behavior without hang/crash
    try g.feed("\xFFZ", &resp);
    try std.testing.expectEqual(@as(u21, 0xFFFD), g.cellAt(0, 1).cp);
    try std.testing.expectEqual(@as(u21, 'Z'), g.cellAt(1, 1).cp);
}

test "SGR 8/256/truecolor inverse bold italic underline blink conceal" {
    const g = try Grid.init(std.testing.allocator, 10, 1);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(std.testing.allocator);
    try g.feed("\x1b[1;3;4;5;7;8;31;42mA", &resp);
    const c = g.cellAt(0, 0);
    try std.testing.expect((c.attrs & attr_bold) != 0);
    try std.testing.expect((c.attrs & attr_italic) != 0);
    try std.testing.expect((c.attrs & attr_underline) != 0);
    try std.testing.expect((c.attrs & attr_reverse) != 0);
    try std.testing.expect((c.ul_style & 0x40) != 0); // blink
    try std.testing.expect((c.ul_style & 0x80) != 0); // conceal
    try std.testing.expectEqual(@as(u32, 1), c.fg);
    try std.testing.expectEqual(@as(u32, 2), c.bg);
    try g.feed("\x1b[0m\x1b[38;5;196;48;5;21mB", &resp);
    const c2 = g.cellAt(1, 0);
    try std.testing.expectEqual(@as(u32, 196), c2.fg);
    try std.testing.expectEqual(@as(u32, 21), c2.bg);
    try g.feed("\x1b[0m\x1b[38;2;1;2;3;48;2;4;5;6mC", &resp);
    const c3 = g.cellAt(2, 0);
    try std.testing.expect(isRgb(c3.fg));
    try std.testing.expect(isRgb(c3.bg));
    try std.testing.expectEqual(@as(u8, 1), rgbR(c3.fg));
    try std.testing.expectEqual(@as(u8, 2), rgbG(c3.fg));
    try std.testing.expectEqual(@as(u8, 3), rgbB(c3.fg));
    try g.feed("\x1b[25;28mD", &resp);
    const c4 = g.cellAt(3, 0);
    try std.testing.expect((c4.ul_style & 0x40) == 0);
    try std.testing.expect((c4.ul_style & 0x80) == 0);
}

test "DEC special graphics and charset switching" {
    const g = try Grid.init(std.testing.allocator, 4, 1);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(std.testing.allocator);
    try g.feed("\x1b(0lqk\x1b(Bx", &resp);
    try std.testing.expectEqual(@as(u21, 0x250C), g.cellAt(0, 0).cp);
    try std.testing.expectEqual(@as(u21, 0x2500), g.cellAt(1, 0).cp);
    try std.testing.expectEqual(@as(u21, 0x2510), g.cellAt(2, 0).cp);
    try std.testing.expectEqual(@as(u21, 'x'), g.cellAt(3, 0).cp);
}

test "OSC 52 clipboard OSC 8 hyperlinks and title reporting" {
    const g = try Grid.init(std.testing.allocator, 10, 2);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(std.testing.allocator);
    try g.feed("\x1b]0;hello\x07", &resp);
    try std.testing.expectEqualStrings("hello", g.title);
    try g.feed("\x1b]52;c;YWJj\x07", &resp); // base64 abc
    try std.testing.expect(g.clipboard != null);
    try std.testing.expectEqualStrings("abc", g.clipboard.?);
    // OSC 8 hyperlink
    try g.feed("\x1b]8;;https://example.com\x07L\x1b]8;;\x07", &resp);
    try std.testing.expect(g.cellAt(0, 0).link != 0);
    const link = g.links.items[g.cellAt(0, 0).link - 1];
    try std.testing.expect(std.mem.endsWith(u8, link, "https://example.com"));
    // title report XTWINOPS 21
    resp.clearRetainingCapacity();
    try g.feed("\x1b[21t", &resp);
    try std.testing.expect(std.mem.indexOf(u8, resp.items, "hello") != null);
}

test "DSR CPR DA and XTWINOPS responses" {
    const g = try Grid.init(std.testing.allocator, 10, 5);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(std.testing.allocator);
    try g.feed("\x1b[2;3H", &resp);
    resp.clearRetainingCapacity();
    try g.feed("\x1b[6n", &resp);
    try std.testing.expectEqualStrings("\x1b[2;3R", resp.items);
    resp.clearRetainingCapacity();
    try g.feed("\x1b[5n", &resp);
    try std.testing.expectEqualStrings("\x1b[0n", resp.items);
    resp.clearRetainingCapacity();
    try g.feed("\x1b[?6n", &resp);
    try std.testing.expectEqualStrings("\x1b[?2;3R", resp.items);
    resp.clearRetainingCapacity();
    try g.feed("\x1b[c", &resp);
    try std.testing.expect(std.mem.indexOf(u8, resp.items, "\x1b[?1;2c") != null);
    resp.clearRetainingCapacity();
    try g.feed("\x1b[>c", &resp);
    try std.testing.expect(std.mem.indexOf(u8, resp.items, "\x1b[>0;10;0c") != null);
    resp.clearRetainingCapacity();
    try g.feed("\x1b[18t", &resp);
    try std.testing.expect(std.mem.indexOf(u8, resp.items, "\x1b[8;5;10t") != null);
}

test "partial escape sequences and bursts preserve bytes" {
    const g = try Grid.init(std.testing.allocator, 5, 2);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(std.testing.allocator);
    // split CSI SGR across feeds
    try g.feed("\x1b", &resp);
    try g.feed("[", &resp);
    try g.feed("1", &resp);
    try g.feed(";", &resp);
    try g.feed("3", &resp);
    try g.feed("1", &resp);
    try g.feed("m", &resp);
    try g.feed("X", &resp);
    const c = g.cellAt(0, 0);
    try std.testing.expectEqual(@as(u21, 'X'), c.cp);
    try std.testing.expect((c.attrs & attr_bold) != 0);
    try std.testing.expectEqual(@as(u32, 1), c.fg);
    // split UTF-8
    try g.feed("\xE7", &resp);
    try g.feed("\x95", &resp);
    try g.feed("\x8C", &resp); // 界
    try std.testing.expectEqual(@as(u21, 0x754C), g.cellAt(1, 0).cp);
}

test "large scrollback survives repeated resize/reflow" {
    const g = try Grid.init(std.testing.allocator, 8, 3);
    defer g.deinit();
    try g.enableHistory();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(std.testing.allocator);
    var i: usize = 0;
    while (i < 400) : (i += 1) {
        var buf: [16]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, "L{d:0>3}", .{i}) catch unreachable;
        try g.feed(line, &resp);
        try g.feed("\r\n", &resp);
    }
    try std.testing.expect(g.history.?.len > 0);
    try g.resize(6, 4);
    try g.resize(12, 2);
    try g.resize(5, 5);
    try g.resize(8, 3);
    try std.testing.expect(g.cx < g.cols);
    try std.testing.expect(g.cy < g.rows);
    // history still contains early content
    var saw = false;
    if (g.history) |*h| {
        var idx: usize = 0;
        while (idx < h.len) : (idx += 1) {
            const line = h.line(idx);
            if (line.len > 0 and line[0].cp == 'L') { saw = true; break; }
        }
    }
    try std.testing.expect(saw);
}

test "normal alt scrollback copy-mode interaction" {
    const g = try Grid.init(std.testing.allocator, 3, 2);
    defer g.deinit();
    try g.enableHistory();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(std.testing.allocator);
    try g.feed("1\r\n2\r\n3\r\n4", &resp); // pushes into scrollback
    try std.testing.expect(g.history.?.len > 0);
    const last = g.history.?.len - 1;
    try std.testing.expectEqual(@as(u21, '1'), g.history.?.cellAt(last - 1, 0).cp);
    try std.testing.expectEqual(@as(u21, '2'), g.history.?.cellAt(last, 0).cp);
    // viewCell sees history when offset > 0
    try std.testing.expectEqual(@as(u21, '2'), g.viewCell(0, 0, 1).cp);
    // enter alt screen: no history capture, view stays live
    try g.feed("\x1b[?1049h", &resp);
    try g.feed("A\r\nB\r\nC", &resp);
    try std.testing.expect(g.alt);
    try std.testing.expectEqual(@as(u21, 'B'), g.viewCell(0, 0, 1).cp); // alt ignores offset (live grid top)
    try g.feed("\x1b[?1049l", &resp);
    try std.testing.expect(!g.alt);
    // main screen restored, history preserved
    try std.testing.expectEqual(@as(u21, '2'), g.viewCell(0, 0, 1).cp);
}


pub fn sgrFor(out: *std.ArrayList(u8), alloc: std.mem.Allocator, cell: Cell, last: *?Cell) !void {
    if (last.*) |l| {
        if (l.fg == cell.fg and l.bg == cell.bg and l.ul == cell.ul and l.attrs == cell.attrs and l.ul_style == cell.ul_style) return;
    }
    last.* = cell;
    var codes: [160]u8 = undefined;
    var cl: usize = 0;
    const add = struct { fn f(buf: *[160]u8, n: *usize, s: []const u8) void { if (n.* + s.len <= buf.len) { @memcpy(buf[n.*..][0..s.len], s); n.* += s.len; } } }.f;
    const addColor = struct {
        fn f(buf: *[160]u8, n: *usize, base: u8, color: u32) void {
            if (color == default_color) return;
            if (isRgb(color)) {
                if (std.fmt.bufPrint(buf[n.*..], ";{d};2;{d};{d};{d}", .{ base, rgbR(color), rgbG(color), rgbB(color) })) |s| { n.* += s.len; } else |_| {}
                return;
            }
            const pal: u32 = @intCast(color & 0xff);
            if (base != 58 and pal < 8) {
                if (std.fmt.bufPrint(buf[n.*..], ";{d}", .{@as(u32, base - 8) + pal})) |s| { n.* += s.len; } else |_| {}
            } else if (base != 58 and pal < 16) {
                if (std.fmt.bufPrint(buf[n.*..], ";{d}", .{@as(u32, base - 8 + 60) + (pal - 8)})) |s| { n.* += s.len; } else |_| {}
            } else {
                if (std.fmt.bufPrint(buf[n.*..], ";{d};5;{d}", .{ base, pal })) |s| { n.* += s.len; } else |_| {}
            }
        }
    }.f;
    add(&codes, &cl, "\x1b[0");
    if (cell.attrs & attr_bold != 0) add(&codes, &cl, ";1");
    if (cell.attrs & attr_dim != 0) add(&codes, &cl, ";2");
    if (cell.attrs & attr_italic != 0) add(&codes, &cl, ";3");
    if (cell.attrs & attr_underline != 0) {
        const ul_style_line = cell.ul_style & 0x07;
        if (ul_style_line > 1) {
            var ub: [8]u8 = undefined;
            add(&codes, &cl, std.fmt.bufPrint(&ub, ";4:{d}", .{ul_style_line}) catch ";4");
        } else add(&codes, &cl, ";4");
    }
    if (cell.ul_style & 0x40 != 0) add(&codes, &cl, ";5");
    if (cell.attrs & attr_reverse != 0) add(&codes, &cl, ";7");
    if (cell.ul_style & 0x80 != 0) add(&codes, &cl, ";8");
    if (cell.attrs & attr_strike != 0) add(&codes, &cl, ";9");
    if (cell.attrs & attr_overline != 0) add(&codes, &cl, ";53");
    addColor(&codes, &cl, 38, cell.fg);
    addColor(&codes, &cl, 48, cell.bg);
    addColor(&codes, &cl, 58, cell.ul);
    add(&codes, &cl, "m");
    try out.appendSlice(alloc, codes[0..cl]);
}

test "fuzz: wide-char invariants hold across feeds and resizes" {
    var prng = std.Random.DefaultPrng.init(555); // found a reflow bug that left a wide lead without its continuation
    const rnd = prng.random();
    const alphabet = "\x1b[]();?0123456789;:<>=$'\"mHJKhlABCDEFGSTLMPX@`bcdefgnqrstu\\\x07\x9b\x90\x98\x9d\x80\xffxyz ~}#{!\u{4E00}\u{1F600}";
    var it: usize = 0;
    while (it < 600) : (it += 1) {
        const g = try Grid.init(std.testing.allocator, rnd.intRangeAtMost(u16, 1, 16), rnd.intRangeAtMost(u16, 1, 8));
        defer g.deinit();
        var k: usize = 0;
        while (k < 30) : (k += 1) {
            var buf: [64]u8 = undefined;
            const n = rnd.intRangeAtMost(usize, 1, buf.len);
            for (buf[0..n]) |*b| b.* = alphabet[rnd.intRangeLessThan(usize, 0, alphabet.len)];
            var resp = std.ArrayList(u8).empty;
            defer resp.deinit(std.testing.allocator);
            g.feed(buf[0..n], &resp) catch {};
            if (rnd.boolean()) _ = g.resize(rnd.intRangeAtMost(u16, 1, 16), rnd.intRangeAtMost(u16, 1, 8)) catch {};
            for (0..g.rows) |y| {
                for (0..g.cols) |x| {
                    const cell = g.cellAt(x, y);
                    try std.testing.expect(!(cell.cp == 0 and x == 0)); // continuation at column 0
                    try std.testing.expect(!(cell.cp == 0 and x > 0 and g.cellAt(x - 1, y).cp == 0)); // two continuations
                    try std.testing.expect(!(g.charWidth(cell.cp) == 2 and x + 1 < g.cols and g.cellAt(x + 1, y).cp != 0)); // lead without continuation
                }
            }
            try std.testing.expect(g.cx < g.cols and g.cy < g.rows);
        }
    }
}

test "fuzz: history lines keep wide-char pairs across resizes" {
    var prng = std.Random.DefaultPrng.init(1);
    const rnd = prng.random();
    const alphabet = "\x1b[]();?0123456789;:<>=$'\"mHJKhlABCDEFGSTLMPX@`bcdefgnqrstu\\\x07\x9b\x90\x98\x9d\x80\xffxyz ~}#{!\u{4E00}\u{1F600}";
    var it: usize = 0;
    while (it < 160) : (it += 1) {
        const g = try Grid.init(std.testing.allocator, rnd.intRangeAtMost(u16, 1, 12), rnd.intRangeAtMost(u16, 1, 6));
        defer g.deinit();
        try g.enableHistory();
        var k: usize = 0;
        while (k < 20) : (k += 1) {
            var buf: [64]u8 = undefined;
            const n = rnd.intRangeAtMost(usize, 1, buf.len);
            for (buf[0..n]) |*b| b.* = alphabet[rnd.intRangeLessThan(usize, 0, alphabet.len)];
            var resp = std.ArrayList(u8).empty;
            defer resp.deinit(std.testing.allocator);
            g.feed(buf[0..n], &resp) catch {};
            if (rnd.boolean()) _ = g.resize(rnd.intRangeAtMost(u16, 1, 12), rnd.intRangeAtMost(u16, 1, 6)) catch {};
            const h = &g.history.?;
            for (0..h.len) |hy| {
                for (0..h.cols) |x| {
                    const cell = h.cellAt(hy, x);
                    try std.testing.expect(!(cell.cp == 0 and x == 0));
                    try std.testing.expect(!(cell.cp == 0 and x > 0 and h.cellAt(hy, x - 1).cp == 0));
                    try std.testing.expect(!(cpWidth(cell.cp) == 2 and x + 1 < h.cols and h.cellAt(hy, x + 1).cp != 0));
                }
            }
        }
    }
}

test "fuzz: alt-screen keeps the main screen intact across edits" {
    var prng = std.Random.DefaultPrng.init(0xa17);
    const rnd = prng.random();
    const tokens = [_][]const u8{
        "\x1b[?1049h", "\x1b[?1049l", "\x1b[?47h",  "\x1b[?47l",  "\x1b[?1047h", "\x1b[?1047l",
        "\x1b[?69h",   "\x1b[?69l",  "\x1b[?6h",   "\x1b[?6l",   "\x1b[?7h",    "\x1b[?7l",
        "\x1b[2;4r",   "\x1b[1;3r",  "\x1b[r",     "\x1bM",      "\x1bD",       "\n",
        "\r\n",        "\x1b[2L",    "\x1b[2M",    "\x1b[3@",    "\x1b[3P",     "\x1b[2X",
        "\x1b[K",      "\x1b[2J",    "\x1b[J",     "\x1b[5G",    "\x1b[3d",     "\x1b[2A",
        "\x1b[2B",     "\x1b[9;9H",  "\u{4E00}",   "\u{1F600}",  "\u{20000}",   "ab",
    };
    var it: usize = 0;
    while (it < 150) : (it += 1) {
        const g = try Grid.init(std.testing.allocator, rnd.intRangeAtMost(u16, 1, 14), rnd.intRangeAtMost(u16, 1, 6));
        defer g.deinit();
        g.history_limit = rnd.intRangeAtMost(u32, 1, 40);
        try g.enableHistory();
        var prev_total = g.history.?.total;
        // main-screen snapshot taken on alt enter, compared on alt leave
        var snap: [14 * 6]Cell = undefined;
        var snap_valid = false;
        var snap_c: usize = 0;
        var snap_r: usize = 0;
        var main_copy: [14 * 6]Cell = undefined;
        var main_c: usize = 0;
        var main_r: usize = 0;
        var was_alt = false;
        var trail = [_]usize{0} ** 40;
        var rtrail = [_]usize{0} ** 40;
        var k: usize = 0;
        while (k < 40) : (k += 1) {
            var resp = std.ArrayList(u8).empty;
            defer resp.deinit(std.testing.allocator);
            const tok = rnd.intRangeLessThan(usize, 0, tokens.len);
            trail[k] = tok;
            if (!g.alt) { // last known main-screen content, before any switch
                main_c = g.cols;
                main_r = g.rows;
                for (0..g.rows) |y| for (0..g.cols) |x| {
                    main_copy[y * g.cols + x] = g.cellAt(x, y);
                };
            }
            try g.feed(tokens[tok], &resp);
            if (rnd.boolean() and rnd.boolean()) {
                const oc = g.cols;
                const orw = g.rows;
                var row_wrap_before: [6]bool = undefined;
                @memcpy(row_wrap_before[0..@min(orw, 6)], g.row_wrap[0..@min(orw, 6)]);
                var before: [14 * 6]Cell = undefined;
                for (0..g.rows) |y| for (0..g.cols) |x| {
                    before[y * 14 + x] = g.cellAt(x, y);
                };
                _ = g.resize(rnd.intRangeAtMost(u16, 1, 14), rnd.intRangeAtMost(u16, 1, 6)) catch {};
                rtrail[k] = 100 + g.cols * 10 + g.rows;
                for (0..g.rows) |y| for (0..g.cols) |x| {
                    const cell = g.cellAt(x, y);
                    if (cell.cp == 0 and (x == 0 or g.cellAt(x - 1, y).cp == 0)) {
                        std.debug.print("RESIZE BAD it={d} k={d} {d}x{d}->{d}x{d} at {d},{d} bwrap={any} awrap={any}\n", .{ it, k, oc, orw, g.cols, g.rows, x, y, row_wrap_before, g.row_wrap });
                        for (0..orw) |by| std.debug.print("  before[{d}]={any}\n", .{ by, before[by * 14 .. by * 14 + oc] });
                        for (0..g.rows) |ay| std.debug.print("  after[{d}]={any}\n", .{ ay, g.cells[ay * g.cols .. (ay + 1) * g.cols] });
                    }
                };
                snap_valid = false; // reflow is lossy: only compare across pure edits
            }
            if (g.alt and !was_alt) {
                snap_c = main_c;
                snap_r = main_r;
                @memcpy(snap[0 .. snap_c * snap_r], main_copy[0 .. snap_c * snap_r]);
                snap_valid = true;
            } else if (!g.alt and was_alt and snap_valid and g.cols == snap_c and g.rows == snap_r) {
                for (0..g.rows) |y| for (0..g.cols) |x| {
                    try std.testing.expect(std.meta.eql(snap[y * g.cols + x], g.cellAt(x, y)));
                };
            }
            was_alt = g.alt;
            // visible grid: no orphan wide halves, cursor in bounds
            for (0..g.rows) |y| for (0..g.cols) |x| {
                const cell = g.cellAt(x, y);
                if ((cell.cp == 0 and x == 0) or (cell.cp == 0 and x > 0 and g.cellAt(x - 1, y).cp == 0) or (g.charWidth(cell.cp) == 2 and x + 1 < g.cols and g.cellAt(x + 1, y).cp != 0)) std.debug.print("GRID BAD it={d} k={d} dims={d}x{d} at {d},{d} cp={d} prev={d} next={d} alt={} trail={any} resizes={any}\n", .{ it, k, g.cols, g.rows, x, y, cell.cp, if (x > 0) g.cellAt(x - 1, y).cp else 0, if (x + 1 < g.cols) g.cellAt(x + 1, y).cp else 0, g.alt, trail[0 .. k + 1], rtrail[0 .. k + 1] });
                try std.testing.expect(!(cell.cp == 0 and x == 0));
                try std.testing.expect(!(cell.cp == 0 and x > 0 and g.cellAt(x - 1, y).cp == 0));
                try std.testing.expect(!(g.charWidth(cell.cp) == 2 and x + 1 < g.cols and g.cellAt(x + 1, y).cp != 0));
            };
            try std.testing.expect(g.cx < g.cols and g.cy < g.rows);
            // history ids stay monotonic and its lines keep wide pairs
            const h = &g.history.?;
            try std.testing.expect(h.total >= prev_total);
            try std.testing.expect(h.total >= h.len);
            prev_total = h.total;
            for (0..h.len) |hy| for (0..h.cols) |x| {
                const cell = h.cellAt(hy, x);
                if (cell.cp == 0 and x == 0) std.debug.print("HIST BAD it={d} k={d} hy={d} len={d} cols={d} hcols={d} wrapped={} prevWrapped={} prevLast={d} lineLen={d}\n", .{ it, k, hy, h.len, h.cols, h.cols, h.lineWrapped(hy), if (hy > 0) h.lineWrapped(hy - 1) else false, if (hy > 0) h.slots[h.slotIdx(hy - 1)].cells[h.slots[h.slotIdx(hy - 1)].cells.len - 1].cp else 0, h.lineLen(hy) });
                try std.testing.expect(!(cell.cp == 0 and x == 0));
                try std.testing.expect(!(cell.cp == 0 and x > 0 and h.cellAt(hy, x - 1).cp == 0));
                try std.testing.expect(!(cpWidth(cell.cp) == 2 and x + 1 < h.cols and h.cellAt(hy, x + 1).cp != 0));
            };
        }
    }
}

test "DEC private modes are tracked and reported" {
    const g = try Grid.init(std.testing.allocator, 4, 2);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(std.testing.allocator);
    const cases = [_]struct { mode: u16, get: *const fn (*Grid) bool }{
        .{ .mode = 3, .get = struct { fn f(gr: *Grid) bool { return gr.deccolm; } }.f },
        .{ .mode = 5, .get = struct { fn f(gr: *Grid) bool { return gr.reverse_video; } }.f },
        .{ .mode = 69, .get = struct { fn f(gr: *Grid) bool { return gr.dec_lrmm; } }.f },
        .{ .mode = 1007, .get = struct { fn f(gr: *Grid) bool { return gr.alt_scroll; } }.f },
        .{ .mode = 1016, .get = struct { fn f(gr: *Grid) bool { return gr.mouse_pixels; } }.f },
        .{ .mode = 1034, .get = struct { fn f(gr: *Grid) bool { return gr.meta_sends_esc; } }.f },
        .{ .mode = 1042, .get = struct { fn f(gr: *Grid) bool { return gr.bell_control; } }.f },
        .{ .mode = 2031, .get = struct { fn f(gr: *Grid) bool { return gr.color_scheme_notify; } }.f },
    };
    for (cases) |cs| {
        var buf: [16]u8 = undefined;
        var want: [32]u8 = undefined;
        try g.feed(std.fmt.bufPrint(&buf, "\x1b[?{d}h", .{cs.mode}) catch unreachable, &resp);
        try std.testing.expect(cs.get(g));
        resp.clearRetainingCapacity();
        try g.feed(std.fmt.bufPrint(&buf, "\x1b[?{d}$p", .{cs.mode}) catch unreachable, &resp);
        try std.testing.expect(std.mem.indexOf(u8, resp.items, std.fmt.bufPrint(&want, "\x1b[?{d};1$y", .{cs.mode}) catch unreachable) != null);
        try g.feed(std.fmt.bufPrint(&buf, "\x1b[?{d}l", .{cs.mode}) catch unreachable, &resp);
        try std.testing.expect(!cs.get(g));
    }
}

test "parseGraphicsHeader reads the common keys" {
    const cmd = parseGraphicsHeader("a=T,f=24,s=2,v=2,c=2,r=1,i=7,m=1").?;
    try std.testing.expectEqual(@as(u8, 'T'), cmd.action);
    try std.testing.expectEqual(@as(u32, 7), cmd.id);
    try std.testing.expectEqual(@as(u16, 2), cmd.cols);
    try std.testing.expectEqual(@as(u16, 1), cmd.rows);
    try std.testing.expectEqual(@as(u8, 24), cmd.format);
    try std.testing.expect(cmd.more);
    const pos = parseGraphicsHeader("a=p,i=3,p=4,x=5,y=6,z=-2,s=10,v=20,q=1,C=1").?;
    try std.testing.expectEqual(@as(u32, 3), pos.id);
    try std.testing.expectEqual(@as(u32, 4), pos.placement);
    try std.testing.expectEqual(@as(u16, 5), pos.x_off);
    try std.testing.expectEqual(@as(u16, 6), pos.y_off);
    try std.testing.expectEqual(@as(i32, -2), pos.z);
    try std.testing.expectEqual(@as(u16, 10), pos.src_w);
    try std.testing.expectEqual(@as(u16, 20), pos.src_h);
    try std.testing.expectEqual(@as(u8, 1), pos.quiet);
    try std.testing.expect(pos.no_cursor);
    try std.testing.expectEqual(@as(u8, 0), parseGraphicsHeader("").?.action); // empty = defaults
    try std.testing.expectEqual(@as(u8, 'A'), parseGraphicsHeader("a=d,d=A").?.delete); // delete is a letter
    try std.testing.expect(parseGraphicsHeader("mystery") == null);
    try std.testing.expect(parseGraphicsHeader("a=") == null); // action needs a value
    try std.testing.expect(parseGraphicsHeader("i=x") == null); // non-numeric
    try std.testing.expect(parseGraphicsHeader("c=70000") == null); // out of u16
}

test "image placements anchor to the monotonic line counter" {
    const g = try Grid.init(std.testing.allocator, 4, 2);
    defer g.deinit();
    g.history_limit = 2;
    try g.enableHistory();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(std.testing.allocator);
    try g.feed("a\r\nb\r\nc\r\nd\r\ne", &resp); // scroll past the 2-line ring
    const h = &g.history.?;
    try std.testing.expect(h.total > h.len); // oldest lines were dropped
    try g.feed("\x1b_Ga=T,i=3,c=1,r=1;AAAA\x1b\\", &resp);
    try std.testing.expectEqual(@as(usize, @intCast(h.total)) + g.cy, g.images.items[0].line);
    try g.feed("\r\nf\r\ng\r\nh", &resp); // the anchored line scrolls off
    try std.testing.expect(g.images.items[0].line < g.history.?.total);
}

test "parser survives arbitrary escape-heavy byte streams" {
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const rnd = prng.random();
    const g = try Grid.init(std.testing.allocator, 20, 5);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(std.testing.allocator);
    const alphabet = "\x1b[]P_^XGq;#\"\\0123456789mascdrTt=?$+ABC abc~:";
    var buf: [128]u8 = undefined;
    for (0..3000) |_| {
        for (&buf) |*b| b.* = alphabet[rnd.uintLessThan(usize, alphabet.len)];
        g.feed(&buf, &resp) catch {};
        resp.clearRetainingCapacity();
        _ = try g.resize(rnd.intRangeAtMost(usize, 1, 40), rnd.intRangeAtMost(usize, 1, 10));
    }
}

test "alt screen keeps image placements separate" {
    const g = try Grid.init(std.testing.allocator, 8, 2);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(std.testing.allocator);
    try g.feed("\x1b_Ga=T,i=1,c=1,r=1;AAAA\x1b\\", &resp);
    try std.testing.expectEqual(@as(usize, 1), g.images.items.len);
    try g.feed("\x1b[?1049h", &resp); // alt screen starts with no placements
    try std.testing.expectEqual(@as(usize, 0), g.images.items.len);
    try g.feed("\x1b_Ga=T,i=2,c=1,r=1;BBBB\x1b\\", &resp);
    try std.testing.expectEqual(@as(usize, 1), g.images.items.len);
    try g.feed("\x1b[?1049l", &resp); // main-screen placements come back
    try std.testing.expectEqual(@as(usize, 1), g.images.items.len);
    try std.testing.expectEqual(@as(u32, 1), g.images.items[0].id);
}

test "id-less images get distinct synthetic ids" {
    const g = try Grid.init(std.testing.allocator, 4, 2);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(std.testing.allocator);
    try g.feed("\x1b_Ga=T,c=1,r=1;AAAA\x1b\\", &resp);
    try g.feed("\x1b_Ga=T,c=1,r=1;BBBB\x1b\\", &resp);
    try std.testing.expectEqual(@as(usize, 2), g.image_data.items.len);
    try std.testing.expect(g.image_data.items[0].id != g.image_data.items[1].id);
    try std.testing.expectEqual(@as(usize, 2), g.images.items.len);
    try std.testing.expect(g.images.items[0].id != g.images.items[1].id);
}

test "APC graphics query is answered and payloads stored" {
    const g = try Grid.init(std.testing.allocator, 4, 2);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(std.testing.allocator);
    try g.feed("\x1b_Ga=q,i=7;\x1b\\", &resp);
    try std.testing.expectEqualStrings("\x1b_Gi=7;OK\x1b\\", resp.items);
    resp.clearRetainingCapacity();
    try g.feed("\x1b_Ga=t,i=7,f=100,s=8,v=16;AAAA\x1b\\", &resp); // transmit only, no reply
    try std.testing.expectEqual(@as(usize, 0), resp.items.len);
    try std.testing.expectEqual(@as(usize, 1), g.image_data.items.len);
    try std.testing.expectEqualStrings("AAAA", g.image_data.items[0].data);
    try std.testing.expectEqual(@as(u8, 100), g.image_data.items[0].format);
    try std.testing.expectEqual(@as(usize, 0), g.images.items.len);
    try g.feed("\x1b_Ga=t,i=7,m=1;BBBB\x1b\\", &resp); // chunk 1 appends
    try g.feed("\x1b_Ga=t,i=7,m=0;CC\x1b\\", &resp); // chunk 2 finishes
    try std.testing.expectEqualStrings("AAAABBBBCC", g.image_data.items[0].data);
    try g.feed("\x1b_Ga=t,i=9,m=1;DD\x1b\\", &resp);
    try g.feed("\x1b_Gm=1;EE\x1b\\", &resp); // continuation chunks carry no action/id
    try std.testing.expectEqual(@as(u32, 9), g.gfx_last_id);
    try std.testing.expectEqual(@as(usize, 2), g.image_data.items.len);
    try std.testing.expectEqualSlices(u8, "DDEE", g.image_data.items[1].data);
    try g.feed("\x1b_Gm=0;FF\x1b\\", &resp);
    try std.testing.expectEqualSlices(u8, "DDEEFF", g.image_data.items[1].data);
    try g.feed("\x1b_Ga=q;\x1b\\", &resp); // no id
    try std.testing.expectEqualStrings("\x1b_G;OK\x1b\\", resp.items);
    try g.feed("\x1b_Ga=T,i=1,c=4,r=2;DDDD\x1b\\", &resp); // display: placed
    try std.testing.expectEqual(@as(usize, 1), g.images.items.len);
    try std.testing.expectEqual(@as(u32, 1), g.images.items[0].id);
    try std.testing.expectEqual(@as(u16, 4), g.images.items[0].cols);
    try g.feed("\x1b_Ga=d,i=1;\x1b\\", &resp); // delete by id: placement + payload
    try std.testing.expectEqual(@as(usize, 0), g.images.items.len);
    try std.testing.expectEqual(@as(usize, 2), g.image_data.items.len); // i=7 and i=9 stay
    try g.feed("\x1b_Ga=T,i=2,c=300,r=9;\x1b\\", &resp); // clamped to the grid
    try std.testing.expectEqual(@as(u16, 4), g.images.items[0].cols);
    try std.testing.expectEqual(@as(u16, 2), g.images.items[0].rows);
    try g.feed("\x1b_Ga=p,i=5,p=1,c=1,r=1;\x1b\\", &resp); // place without payload
    try g.feed("\x1b_Ga=p,i=5,p=2,c=1,r=1;\x1b\\", &resp);
    try std.testing.expectEqual(@as(usize, 3), g.images.items.len); // i=2 + two placements of i=5
    try g.feed("\x1b_Ga=p,i=5,p=1,c=1,r=1;\x1b\\", &resp); // same id+placement replaces
    try std.testing.expectEqual(@as(usize, 3), g.images.items.len);
    try g.feed("\x1b_Ga=d,d=p,p=1;\x1b\\", &resp); // placement-level delete
    try std.testing.expectEqual(@as(usize, 2), g.images.items.len);
    try g.feed("\x1b_Ga=d,d=c;\x1b\\", &resp); // delete at cursor: all were placed there
    try std.testing.expectEqual(@as(usize, 0), g.images.items.len);
    try g.feed("\x1b_Ga=d,d=A;\x1b\\", &resp); // placements only
    try std.testing.expectEqual(@as(usize, 0), g.images.items.len);
    try std.testing.expectEqual(@as(usize, 2), g.image_data.items.len); // i=7 and i=9 payloads stay
    try g.feed("\x1b_Ga=d,d=i,i=7;\x1b\\", &resp); // by id, including the payload
    try std.testing.expectEqual(@as(usize, 1), g.image_data.items.len);
    try g.feed("\x1b_Ga=t,i=8;ZZZZ\x1b\\", &resp);
    try g.feed("\x1b_Ga=d;\x1b\\", &resp); // bare delete: everything
    try std.testing.expectEqual(@as(usize, 0), g.image_data.items.len);
    _ = try g.resize(2, 1); // reflow drops placements and payloads
    try std.testing.expectEqual(@as(usize, 0), g.images.items.len);
    try std.testing.expectEqual(@as(usize, 0), g.image_data.items.len);
}

test "sixel DCS stores an image sized from its raster attributes" {
    const g = try Grid.init(std.testing.allocator, 8, 2);
    defer g.deinit();
    var resp = std.ArrayList(u8).empty;
    defer resp.deinit(std.testing.allocator);
    try g.feed("\x1bPq\"1;1;16;32#0;2;0;0;0#0~~\x1b\\", &resp);
    try std.testing.expectEqual(@as(usize, 1), g.image_data.items.len);
    try std.testing.expectEqual(sixel_format, g.image_data.items[0].format);
    try std.testing.expectEqual(@as(u16, 16), g.image_data.items[0].src_w);
    try std.testing.expectEqual(@as(u16, 32), g.image_data.items[0].src_h);
    try std.testing.expectEqual(@as(usize, 1), g.images.items.len);
    try std.testing.expectEqual(@as(u16, 2), g.images.items[0].cols); // 16/8
    try std.testing.expectEqual(@as(u16, 2), g.images.items[0].rows); // 32/16
    try g.feed("\x1bP0;0;0q#0~\x1b\\", &resp); // params form, no raster attrs: one cell
    try std.testing.expectEqual(@as(usize, 2), g.image_data.items.len);
    try std.testing.expectEqual(@as(u16, 1), g.images.items[1].cols);
    try g.feed("\x1bP$q q\x1b\\", &resp); // DECRQSS is not sixel
    try std.testing.expectEqual(@as(usize, 2), g.image_data.items.len);
}
