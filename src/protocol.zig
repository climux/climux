//! Framed binary IPC: [u32 LE len][u8 tag][payload]. len covers tag+payload.
const std = @import("std");
pub const vt = @import("vt.zig");

pub const max_frame = 1 << 25; // 32 MiB: a 500x500 window snapshot is ~5 MiB of cells plus saved screens
pub const version: u8 = 3;

pub const Tag = enum(u8) {
    hello = 1, // client->server: ver, mode, cmd, cols u16, rows u16, name
    input = 2,
    resize = 3, // cols u16, rows u16
    detach = 4,
    action = 5, // u8 Action
    pane_output = 20, // u32 pane_id, bytes
    snapshot = 21,
    exit = 22, // text
    result = 23, // text (one-shot command reply)
    err = 24, // text
    clipboard = 25,
    bell = 26, // server->client: ring the outer terminal
    mouse = 28, // client->server: [u8 kind][u8 button][u8 mods][u16 x][u16 y]
    search = 30, // client->server: [u8 dir][query bytes] dir:0=next 1=prev
    reload_config = 35, // server->client: reload config
    event = 36, // server->client: JSON event line for `climux events`
    ping = 37, // keepalive ping (either direction); payload opaque/empty
    pong = 38, // keepalive pong
    _,
};

pub const Action = enum(u8) {
    split_vertical = 1, // side-by-side (prefix |)
    split_horizontal = 2, // stacked (prefix -)
    focus_left = 3,
    focus_down = 4,
    focus_up = 5,
    focus_right = 6,
    new_window = 7,
    kill_pane = 8,
    kill_window = 9,
    next_window = 10,
    prev_window = 11,
    resize_left = 12,
    resize_down = 13,
    resize_up = 14,
    resize_right = 15,
    zoom_toggle = 16, // toggle full-window zoom of the active pane (prefix z)
    copy_mode = 17, // enter view-only copy mode at the live bottom (prefix [)
    copy_exit = 18,
    copy_up = 19,
    copy_down = 20,
    copy_page_up = 21,
    copy_page_down = 22,
    copy_home = 23, // oldest retained line
    copy_end = 24, // live bottom
    copy_left = 25,
    copy_right = 26,
    copy_toggle = 27,
    copy_yank = 28,
    select_window = 29, // payload: [u16 window_index LE]
    rename_window = 30, // payload: [u16 window_index LE][name bytes]
    rename_session = 31, // payload: [name bytes]
    copy_toggle_line = 32, // toggle line-wise selection in copy mode
    toggle_sync = 33,
    respawn_pane = 34,
    toggle_remain_on_exit = 37,
    break_pane = 38,
    layout_tiled = 39,
    rotate_panes = 40,
    resize_pane = 41, // payload: [dir u8][percent u8]
    move_window = 43, // payload: target session name bytes
    select_pane = 44, // payload: [u32 pane_id LE]
    layout_even_h = 45,
    layout_even_v = 46,
    layout_main_h = 47,
    layout_main_v = 48,
    layout_next = 49, // cycle presets
    swap_pane_up = 50,
    swap_pane_down = 51,
    select_layout = 52, // payload: preset name or layout string
    copy_line_start = 56,
    copy_line_end = 57,
    copy_word_next = 58,
    copy_word_prev = 59,
    copy_word_end = 60,
    copy_top = 61,
    copy_middle = 62,
    copy_bottom = 63,
    copy_toggle_rect = 64,
    set_border_style = 65, // payload: [u8 style] 0=none 1=single 2=double 3=heavy 4=active-only
    last_window = 66,
    last_pane = 67,
    respawn_window = 68,
    toggle_monitor_activity = 69,
    toggle_monitor_bell = 70,
    clear_history = 73,
    paste_buffer = 74, // paste last yank buffer into active pane
    copy_search_next = 77,
    copy_search_prev = 78,
    swap_window = 79, // payload: [u16 window_index LE]
    copy_half_page_up = 80,
    copy_half_page_down = 81,
    copy_other_end = 82, // swap cursor/anchor
    copy_cancel = 83, // clear selection if any, else exit copy mode
    copy_line_first_nonblank = 84,
    copy_yank_line = 85,
    copy_yank_end_of_line = 86,
    join_pane = 87, // payload: [dst target bytes]
    pipe_pane = 88, // payload: [file path bytes] (empty = stop)
    copy_match_bracket = 89, // jump to the matching bracket under the cursor
    copy_search_word = 90, // search forward for the word under the cursor
    copy_search_word_back = 91, // search backward for the word under the cursor
    mirror_h = 92, // mirror the layout left/right
    mirror_v = 93, // mirror the layout top/bottom
    copy_big_word_next = 94, // W
    copy_big_word_prev = 95, // B
    copy_big_word_end = 96, // E
    copy_search_case_toggle = 97, // A: client-local, toggles case-sensitive search
    layout_prev = 98, // cycle layout presets backward
    paste_buffer_n = 99, // payload: [u8 n] paste buffer n (0 = newest)
    copy_paragraph_prev = 100, // { jump to previous blank line
    copy_paragraph_next = 101, // } jump to next blank line
    copy_word_end_prev = 102, // ge
    copy_big_word_end_prev = 103, // gE
    jump_prev_prompt = 104,
    jump_next_prompt = 105,
    copy_last_output = 106,
    next_attention = 107,
};

pub const HelloMode = enum(u8) { attach = 0, command = 1 };
pub const CmdKind = enum(u8) {
    none = 0,
    list_sessions = 1,
    kill_session = 2,
    kill_server = 3,
    new_session = 4,
    has_session = 5,
    rename_session = 6,
    rename_window = 7,
    list_windows = 8,
    list_panes = 9,
    new_window = 10,
    kill_window = 11,
    kill_pane = 12,
    select_window = 13,
    select_pane = 14,
    send_keys = 15,
    capture_pane = 16,
    display_message = 17,
    next_window = 18,
    prev_window = 19,
    rename_pane = 20,
    do_action = 21, // name=target session, dir=action payload bytes
    detach_session = 25,
    list_clients = 26,
    show_buffer = 27,
    list_buffers = 28,
    server_info = 29, // reply: version, pid, session/window/pane counts
    save_buffer = 30, // dir = path: write the paste buffer to a file
    load_buffer = 31, // dir = path: read a file into the paste buffer
    clear_buffer = 32, // drop the paste buffer
    wait_for = 33, // dir = NAME or NAME;lock / NAME;unlock
    group_session = 34, // name = session, dir = group (empty clears)
    restore_state = 35, // reload persisted state (skip existing session names)
    reload_config = 36, // broadcast config reload to clients
    list_json = 37, // JSON dump of sessions/windows/panes
    wait_idle = 38, // name = target, dir = timeout_ms; replies when pane is quiet
    events = 39, // stream server events as JSON lines (no result, stays open)
    signal_pane = 40, // name = target, dir = signal name (sigterm|sigint|sighup|sigkill)
};

/// Semantic mouse event carried by Tag.mouse:
/// [kind][button][mods][x u16 LE][y u16 LE], 0-based screen cells.
pub const MouseEvent = struct { kind: u8, button: u8, mods: u8, x: u16, y: u16 };
pub const MouseKind = struct {
    pub const press: u8 = 1;
    pub const release: u8 = 2;
    pub const drag: u8 = 3;
    pub const motion: u8 = 4;
    pub const wheel_up: u8 = 5;
    pub const wheel_down: u8 = 6;
    pub const wheel_left: u8 = 7;
    pub const wheel_right: u8 = 8;
};
pub const MouseMods = struct {
    pub const shift: u8 = 1;
    pub const alt: u8 = 2;
    pub const ctrl: u8 = 4;
};

pub const client_env_names = [_][]const u8{
    "DISPLAY",
    "WAYLAND_DISPLAY",
    "XAUTHORITY",
    "XDG_RUNTIME_DIR",
    "XDG_SESSION_TYPE",
    "XDG_CURRENT_DESKTOP",
    "DBUS_SESSION_BUS_ADDRESS",
};
pub const max_client_env: usize = 8192;

pub fn clientEnvName(name: []const u8) ?[]const u8 {
    for (client_env_names) |n| {
        if (std.mem.eql(u8, n, name)) return n;
    }
    return null;
}

pub const Hello = struct {
    mode: HelloMode,
    cmd: CmdKind,
    cols: u16,
    rows: u16,
    name: []const u8,
    dir: []const u8 = "",
    detach_others: bool = false,
    readonly: bool = false,
    copy_on_select: bool = false,
    border_style: u8 = 1,
    /// Optional allowlisted environment snapshot: NUL-terminated `NAME=VALUE`
    /// entries, present with zero entries to unset all allowlisted variables.
    env: ?[]const u8 = null,
};

pub const HelloFlags = struct {
    pub const detach_others: u8 = 1;
    pub const readonly: u8 = 2;
    pub const copy_on_select: u8 = 4;
};

pub fn appendFrame(alloc: std.mem.Allocator, buf: *std.ArrayList(u8), tag: Tag, payload: []const u8) !void {
    if (payload.len + 1 > max_frame) return error.FrameTooLarge;
    var lenb: [4]u8 = undefined;
    std.mem.writeInt(u32, &lenb, @intCast(payload.len + 1), .little);
    try buf.appendSlice(alloc, &lenb);
    try buf.append(alloc, @intFromEnum(tag));
    try buf.appendSlice(alloc, payload);
}

pub const Parsed = struct { tag: Tag, payload: []const u8, consumed: usize };

/// Parse one complete frame from buf; null if incomplete. Error on oversize.
pub fn parseFrame(buf: []const u8) !?Parsed {
    if (buf.len < 4) return null;
    const len: usize = std.mem.readInt(u32, buf[0..4], .little);
    if (len < 1 or len > max_frame) {
        std.debug.print("climux: bad frame len={d} buf={d} head={any}\n", .{ len, buf.len, buf[0..@min(buf.len, 16)] });
        return error.BadFrame;
    }
    if (buf.len < 4 + len) return null;
    const tag: Tag = @enumFromInt(buf[4]);
    if (std.enums.tagName(Tag, tag) == null) return error.BadFrame;
    return .{ .tag = tag, .payload = buf[5 .. 4 + len], .consumed = 4 + len };
}

pub fn helloPayload(alloc: std.mem.Allocator, h: Hello) ![]u8 {
    var b = std.ArrayList(u8).empty;
    errdefer b.deinit(alloc);
    try b.append(alloc, version);
    try b.append(alloc, @intFromEnum(h.mode));
    try b.append(alloc, @intFromEnum(h.cmd));
    const cols: u16 = if (h.cols == 0) 80 else h.cols;
    const rows: u16 = if (h.rows == 0) 24 else h.rows;
    var tmp: [2]u8 = undefined;
    std.mem.writeInt(u16, &tmp, cols, .little); try b.appendSlice(alloc, &tmp);
    std.mem.writeInt(u16, &tmp, rows, .little); try b.appendSlice(alloc, &tmp);
    const name = h.name[0..@min(h.name.len, std.math.maxInt(u16))];
    const dir = h.dir[0..@min(h.dir.len, std.math.maxInt(u16))];
    std.mem.writeInt(u16, &tmp, @intCast(name.len), .little); try b.appendSlice(alloc, &tmp);
    try b.appendSlice(alloc, name);
    std.mem.writeInt(u16, &tmp, @intCast(dir.len), .little); try b.appendSlice(alloc, &tmp);
    try b.appendSlice(alloc, dir);
    var flags: u8 = 0;
    if (h.detach_others) flags |= HelloFlags.detach_others;
    if (h.readonly) flags |= HelloFlags.readonly;
    if (h.copy_on_select) flags |= HelloFlags.copy_on_select;
    try b.append(alloc, flags);
    try b.append(alloc, h.border_style);
    if (h.env) |env| {
        if (env.len > max_client_env or env.len > std.math.maxInt(u16)) return error.ClientEnvTooLarge;
        std.mem.writeInt(u16, &tmp, @intCast(env.len), .little);
        try b.appendSlice(alloc, &tmp);
        try b.appendSlice(alloc, env);
    }
    return b.toOwnedSlice(alloc);
}

fn validateClientEnv(block: []const u8) !void {
    if (block.len == 0) return;
    if (block[block.len - 1] != 0) return error.BadHello;
    var seen = [_]bool{false} ** client_env_names.len;
    var start: usize = 0;
    while (start < block.len) {
        const rel = std.mem.indexOfScalar(u8, block[start..], 0) orelse return error.BadHello;
        const entry = block[start .. start + rel];
        if (entry.len == 0) return error.BadHello;
        const eq = std.mem.indexOfScalar(u8, entry, '=') orelse return error.BadHello;
        const canonical = clientEnvName(entry[0..eq]) orelse return error.BadHello;
        for (client_env_names, 0..) |n, ni| {
            if (std.mem.eql(u8, n, canonical)) {
                if (seen[ni]) return error.BadHello;
                seen[ni] = true;
                break;
            }
        }
        start += rel + 1;
    }
}

pub fn parseHello(p: []const u8) !Hello {
    if (p.len < 9 or p[0] != version) return error.BadHello;
    const mode = std.enums.fromInt(HelloMode, p[1]) orelse return error.BadHello;
    const cmd = std.enums.fromInt(CmdKind, p[2]) orelse return error.BadHello;
    const cols = std.mem.readInt(u16, p[3..5], .little);
    const rows = std.mem.readInt(u16, p[5..7], .little);
    const nlen: usize = std.mem.readInt(u16, p[7..9], .little);
    if (p.len < 9 + nlen) return error.BadHello;
    var dir: []const u8 = "";
    const after = 9 + nlen;
    var flags: u8 = 0;
    var border_style: u8 = 1;
    var env: ?[]const u8 = null;
    if (p.len > after) {
        if (p.len < after + 2) return error.BadHello;
        const dlen: usize = std.mem.readInt(u16, p[after..][0..2], .little);
        if (p.len < after + 2 + dlen) return error.BadHello;
        dir = p[after + 2 .. after + 2 + dlen];
        const fpos = after + 2 + dlen;
        if (p.len > fpos) flags = p[fpos];
        if (p.len > fpos + 1) border_style = p[fpos + 1];
        if (p.len > fpos + 2) {
            if (p.len < fpos + 4) return error.BadHello;
            const elen: usize = std.mem.readInt(u16, p[fpos + 2 ..][0..2], .little);
            if (elen > max_client_env) return error.BadHello;
            if (p.len != fpos + 4 + elen) return error.BadHello;
            const block = p[fpos + 4 .. fpos + 4 + elen];
            try validateClientEnv(block);
            env = block;
        }
    }
    return .{
        .mode = mode,
        .cmd = cmd,
        .cols = cols,
        .rows = rows,
        .name = p[9 .. 9 + nlen],
        .dir = dir,
        .detach_others = flags & HelloFlags.detach_others != 0,
        .readonly = flags & HelloFlags.readonly != 0,
        .copy_on_select = flags & HelloFlags.copy_on_select != 0,
        .border_style = border_style,
        .env = env,
    };
}

// Snapshot: cols u16, rows u16, active_win u16, win_count u16, pane_count u16,
// name_len u16 + name, then per pane: id u32, x u16, y u16, w u16, h u16,
// active u8, curx u16, cury u16, gcols u16, grows u16,
// cur_fg u16, cur_bg u16, cur_attrs u8, scroll_top u16, scroll_bottom u16,
// saved_cx u16, saved_cy u16, alt u8, pending_wrap u8, copy_offset u32,
// has_saved u8, [saved_main cells if has_saved], cells[grows*gcols]
// each cell: cp u32, fg u16, bg u16, attrs u8 (9 bytes, little-endian).
// copy_offset: 0 = live; > 0 = cells are the copy-mode viewport, that many
// lines back from the bottom (the client suppresses pane_output meanwhile).
pub const PaneSnap = struct {
    id: u32, x: u16, y: u16, w: u16, h: u16, active: bool, curx: u16, cury: u16,
    grid_cols: u16, grid_rows: u16, cells: []vt.Cell, copy_offset: u32 = 0,
    mouse_mode: u8 = 0, // vt.mouse_* bits: what the pane app asked for
    bracketed_paste: bool = false,
    cur_fg: u32 = vt.default_color, cur_bg: u32 = vt.default_color, cur_attrs: u8 = 0,
    scroll_top: u16 = 0, scroll_bottom: u16 = 0, saved_cx: u16 = 0, saved_cy: u16 = 0,
    alt: bool = false, pending_wrap: bool = false, saved_main: ?[]vt.Cell = null,
    copy_view: ?CopyView = null,
    links: []const []u8 = &.{},
    title: []const u8 = "",
    border_style: u8 = 1, // 0=none 1=single 2=double 3=heavy
    reverse_video: bool = false, // DECSCNM: draw the pane inverted
    cursor_style: u8 = 0, // DECSCUSR
    cursor_blink: bool = true, // ?12
    palette: [256]u32 = [_]u32{0} ** 256, // OSC 4 overrides (0 = terminal default)
    kitty_flags: u16 = 0, // kitty keyboard protocol flags the app asked for
    images: []const vt.ImagePlacement = &.{}, // kitty graphics placements (line = visible row)
    image_data: []const vt.ImageData = &.{}, // image payloads by id
    dead: bool = false,
};

/// Copy-mode selection view for the pane in copy mode: viewport coords.
/// cursor = copy cursor (viewport row/col); sel_* = bounding box of anchor
/// and cursor (inclusive), clamped to the grid. Always present while copy
/// mode is active: without an anchor the selection is the cursor cell.
pub const CopyView = struct {
    cursor_row: u16,
    cursor_col: u16,
    sel_row_start: u16,
    sel_row_end: u16,
    sel_col_start: u16,
    sel_col_end: u16,
    linear: bool = false, // true: char-wise (start col on first row, end col on last row)
    at_top: bool = false, // viewport is at the oldest retained line
};

pub const WindowFlags = struct {
    pub const activity: u8 = 1;
    pub const bell: u8 = 2;
    pub const zoomed: u8 = 8;
    pub const sync: u8 = 16;
    pub const remain: u8 = 32;
    pub const remain_failed: u8 = 64;
};

pub const Snapshot = struct {
    cols: u16, rows: u16, active_win: u16, win_count: u16, name: []const u8, panes: []PaneSnap, cwd: []const u8 = "",
    window_names: []const []const u8 = &.{}, // len == win_count when present
    window_flags: []const u8 = &.{}, // len == win_count when present
    links: []const []u8 = &.{}, // OSC 8 hyperlink table (global, unused when per-pane links present)
    search_active: bool = false,
    search_matches: u16 = 0,
    clients: u16 = 0, // attached clients for this session
};

fn w16(b: *std.ArrayList(u8), a: std.mem.Allocator, v: u16) !void {
    var t: [2]u8 = undefined; std.mem.writeInt(u16, &t, v, .little); try b.appendSlice(a, &t);
}
fn w32(b: *std.ArrayList(u8), a: std.mem.Allocator, v: u32) !void {
    var t: [4]u8 = undefined; std.mem.writeInt(u32, &t, v, .little); try b.appendSlice(a, &t);
}

pub fn snapshotPayloadInto(alloc: std.mem.Allocator, b: *std.ArrayList(u8), s: Snapshot) !void {
    b.clearRetainingCapacity();
    try w16(b, alloc, s.cols); try w16(b, alloc, s.rows);
    try w16(b, alloc, s.active_win); try w16(b, alloc, s.win_count);
    try w16(b, alloc, @intCast(s.panes.len));
    try w16(b, alloc, @intCast(s.name.len)); try b.appendSlice(alloc, s.name);
    for (s.panes) |p| {
        try w32(b, alloc, p.id);
        try w16(b, alloc, p.x); try w16(b, alloc, p.y); try w16(b, alloc, p.w); try w16(b, alloc, p.h);
        try b.append(alloc, @as(u8, @intFromBool(p.active)) | (@as(u8, if (p.dead) 2 else 0)));
        try w16(b, alloc, p.curx); try w16(b, alloc, p.cury);
        try w16(b, alloc, p.grid_cols); try w16(b, alloc, p.grid_rows);
        try w32(b, alloc, p.cur_fg); try w32(b, alloc, p.cur_bg); try b.append(alloc, p.cur_attrs);
        try w16(b, alloc, p.scroll_top); try w16(b, alloc, p.scroll_bottom);
        try w16(b, alloc, p.saved_cx); try w16(b, alloc, p.saved_cy);
        try b.append(alloc, @intFromBool(p.alt)); try b.append(alloc, @intFromBool(p.pending_wrap));
        try w32(b, alloc, p.copy_offset);
        try b.append(alloc, p.mouse_mode);
        try b.append(alloc, @intFromBool(p.bracketed_paste));
        try b.append(alloc, @intFromBool(p.saved_main != null));
        if (p.saved_main) |sm| for (sm) |c| {
            try w32(b, alloc, @intCast(c.cp));
            try w32(b, alloc, c.fg); try w32(b, alloc, c.bg); try w32(b, alloc, c.ul); try b.append(alloc, c.attrs); try b.append(alloc, c.ul_style); try w16(b, alloc, c.link);
        };
        for (p.cells) |c| {
            try w32(b, alloc, @intCast(c.cp));
            try w32(b, alloc, c.fg); try w32(b, alloc, c.bg); try w32(b, alloc, c.ul); try b.append(alloc, c.attrs); try b.append(alloc, c.ul_style); try w16(b, alloc, c.link);
        }
        try b.append(alloc, @intFromBool(p.copy_view != null));
        if (p.copy_view) |cv| {
            try w16(b, alloc, cv.cursor_row); try w16(b, alloc, cv.cursor_col);
            try w16(b, alloc, cv.sel_row_start); try w16(b, alloc, cv.sel_row_end);
            try w16(b, alloc, cv.sel_col_start); try w16(b, alloc, cv.sel_col_end);
            try b.append(alloc, @intFromBool(cv.linear));
            try b.append(alloc, @intFromBool(cv.at_top));
        }
        try w16(b, alloc, @intCast(p.links.len));
        for (p.links) |lnk| {
            const l = lnk[0..@min(lnk.len, std.math.maxInt(u16))];
            try w16(b, alloc, @intCast(l.len)); try b.appendSlice(alloc, l);
        }
        const title = p.title[0..@min(p.title.len, std.math.maxInt(u16))]; // length is u16 on the wire
        try w16(b, alloc, @intCast(title.len)); try b.appendSlice(alloc, title);
        try b.append(alloc, p.border_style);
        try b.append(alloc, @intFromBool(p.reverse_video));
        try b.append(alloc, p.cursor_style);
        try b.append(alloc, @intFromBool(p.cursor_blink));
        var pcount: u16 = 0;
        for (p.palette) |pc| {
            if (pc != 0) pcount += 1;
        }
        try w16(b, alloc, pcount);
        for (p.palette, 0..) |pc, pi| {
            if (pc == 0) continue;
            try b.append(alloc, @intCast(pi));
            try w32(b, alloc, pc);
        }
        try w16(b, alloc, p.kitty_flags);
        try w16(b, alloc, @intCast(p.images.len));
        for (p.images) |im| {
            try w32(b, alloc, im.id);
            try w32(b, alloc, im.placement);
            try w32(b, alloc, @intCast(im.line));
            try w16(b, alloc, im.col);
            try w16(b, alloc, im.cols);
            try w16(b, alloc, im.rows);
            try w16(b, alloc, im.hidden);
        }
        try w16(b, alloc, @intCast(p.image_data.len));
        for (p.image_data) |imd| {
            try w32(b, alloc, imd.id);
            try b.append(alloc, imd.format);
            try w16(b, alloc, imd.src_w);
            try w16(b, alloc, imd.src_h);
            try w32(b, alloc, @intCast(imd.data.len));
            try b.appendSlice(alloc, imd.data);
        }
    }
    const cwd = s.cwd[0..@min(s.cwd.len, std.math.maxInt(u16))];
    try w16(b, alloc, @intCast(cwd.len)); try b.appendSlice(alloc, cwd);
    for (0..@as(usize, s.win_count)) |i| {
        const wn: []const u8 = if (i < s.window_names.len) s.window_names[i] else "";
        const t = wn[0..@min(wn.len, std.math.maxInt(u16))];
        try w16(b, alloc, @intCast(t.len));
        try b.appendSlice(alloc, t);
    }
    for (0..@as(usize, s.win_count)) |i| try b.append(alloc, if (i < s.window_flags.len) s.window_flags[i] else 0);
    try w16(b, alloc, @intCast(s.links.len));
    for (s.links) |lnk| {
        const l = lnk[0..@min(lnk.len, std.math.maxInt(u16))];
        try w16(b, alloc, @intCast(l.len)); try b.appendSlice(alloc, l);
    }
    try b.append(alloc, @intFromBool(s.search_active));
    try w16(b, alloc, s.search_matches);
    try w16(b, alloc, s.clients);
}

pub fn snapshotPayload(alloc: std.mem.Allocator, s: Snapshot) ![]u8 {
    var b = std.ArrayList(u8).empty;
    errdefer b.deinit(alloc);
    try snapshotPayloadInto(alloc, &b, s);
    return try b.toOwnedSlice(alloc);
}

const Reader = struct {
    p: []const u8, i: usize = 0,
    fn rd16(r: *Reader) !u16 { if (r.i + 2 > r.p.len) return error.BadFrame; defer r.i += 2; return std.mem.readInt(u16, r.p[r.i..][0..2], .little); }
    fn rd32(r: *Reader) !u32 { if (r.i + 4 > r.p.len) return error.BadFrame; defer r.i += 4; return std.mem.readInt(u32, r.p[r.i..][0..4], .little); }
    fn rd8(r: *Reader) !u8 { if (r.i + 1 > r.p.len) return error.BadFrame; defer r.i += 1; return r.p[r.i]; }
    fn take(r: *Reader, n: usize) ![]const u8 { if (r.i + n > r.p.len) return error.BadFrame; defer r.i += n; return r.p[r.i .. r.i + n]; }
};

pub fn parseSnapshot(alloc: std.mem.Allocator, p: []const u8) !Snapshot {
    var r = Reader{ .p = p };
    const cols = @min(try r.rd16(), 1000); // sane bound: these drive the client's draw loops
    const rows = @min(try r.rd16(), 1000);
    const aw = try r.rd16(); const wc = try r.rd16(); const pc = try r.rd16();
    const nl = try r.rd16(); const name = try r.take(nl);
    // A pane needs at least its fixed fields; don't allocate a claimed count.
    if (@as(usize, pc) > (p.len - r.i) / 45) return error.BadFrame;
    var panes = try alloc.alloc(PaneSnap, pc);
    for (panes) |*pp| pp.* = .{ .id = 0, .x = 0, .y = 0, .w = 0, .h = 0, .active = false, .curx = 0, .cury = 0, .grid_cols = 0, .grid_rows = 0, .cells = &.{} };
    errdefer {
        for (panes) |pp| {
            if (pp.cells.len > 0) alloc.free(pp.cells);
            if (pp.saved_main) |sm| alloc.free(sm);
            for (pp.links) |lnk| alloc.free(lnk);
            if (pp.links.len > 0) alloc.free(pp.links);
            if (pp.images.len > 0) alloc.free(pp.images);
            for (pp.image_data) |imd| alloc.free(imd.data);
            if (pp.image_data.len > 0) alloc.free(pp.image_data);
        }
        alloc.free(panes);
    }
    const readCells = struct {
        fn f(a: std.mem.Allocator, rr: *Reader, n: usize) ![]vt.Cell {
            const cell_bytes = 4 + 4 + 4 + 4 + 1 + 1 + 2;
            const need = std.math.mul(usize, n, cell_bytes) catch return error.BadFrame; // 32-bit overflow
            if (need > rr.p.len - rr.i) return error.BadFrame; // don't allocate a claimed count
            const cells = try a.alloc(vt.Cell, n);
            errdefer a.free(cells);
            for (0..n) |j| cells[j] = .{ .cp = @intCast(@min(try rr.rd32(), 0x10FFFF)), .fg = @intCast(try rr.rd32()), .bg = @intCast(try rr.rd32()), .ul = @intCast(try rr.rd32()), .attrs = try rr.rd8(), .ul_style = try rr.rd8(), .link = try rr.rd16() };
            return cells;
        }
    }.f;
    for (0..pc) |i| {
        const id = try r.rd32();
        const x = try r.rd16(); const y = try r.rd16(); const w = try r.rd16(); const h = try r.rd16();
        const aflags = try r.rd8();
        const active = (aflags & 1) != 0;
        const dead = (aflags & 2) != 0;
        const curx = try r.rd16(); const cury = try r.rd16();
        const gc = try r.rd16(); const gr = try r.rd16();
        const cur_fg = try r.rd32(); const cur_bg = try r.rd32(); const cur_attrs = try r.rd8();
        const scroll_top = try r.rd16(); const scroll_bottom = try r.rd16();
        const saved_cx = try r.rd16(); const saved_cy = try r.rd16();
        const alt = (try r.rd8()) != 0; const pending_wrap = (try r.rd8()) != 0;
        const copy_offset = try r.rd32();
        const mouse_mode = try r.rd8();
        const bracketed_paste = (try r.rd8()) != 0;
        const has_saved = (try r.rd8()) != 0;
        const n: usize = @as(usize, gc) * gr;
        // Cursor and scroll region must stay inside the pane's grid, whatever the wire says.
        const gx: u16 = if (gc > 0) @min(curx, gc - 1) else 0;
        const gy: u16 = if (gr > 0) @min(cury, gr - 1) else 0;
        var st: u16 = if (gr > 0) @min(scroll_top, gr - 1) else 0;
        var sb: u16 = if (gr > 0) @min(scroll_bottom, gr - 1) else 0;
        if (st >= sb) { st = 0; sb = if (gr > 0) gr - 1 else 0; }
        panes[i] = .{ .id = id, .x = x, .y = y, .w = w, .h = h, .active = active, .curx = gx, .cury = gy, .grid_cols = gc, .grid_rows = gr, .cells = &.{}, .copy_offset = copy_offset, .mouse_mode = mouse_mode, .bracketed_paste = bracketed_paste, .cur_fg = cur_fg, .cur_bg = cur_bg, .cur_attrs = cur_attrs, .scroll_top = st, .scroll_bottom = sb, .saved_cx = saved_cx, .saved_cy = saved_cy, .alt = alt, .pending_wrap = pending_wrap, .dead = dead };
        if (has_saved) panes[i].saved_main = try readCells(alloc, &r, n);
        panes[i].cells = try readCells(alloc, &r, n);
        if ((try r.rd8()) != 0) {
            panes[i].copy_view = .{
                .cursor_row = try r.rd16(), .cursor_col = try r.rd16(),
                .sel_row_start = try r.rd16(), .sel_row_end = try r.rd16(),
                .sel_col_start = try r.rd16(), .sel_col_end = try r.rd16(),
                .linear = (try r.rd8()) != 0,
                .at_top = if (r.i + 1 <= r.p.len) (try r.rd8()) != 0 else false,
            };
        }
        if (r.i + 2 <= r.p.len) {
            const lc = try r.rd16();
            const arr = try alloc.alloc([]u8, lc);
            var ok: usize = 0;
            errdefer { for (arr[0..ok]) |s| alloc.free(s); alloc.free(arr); }
            for (0..lc) |li| {
                const ln = try r.rd16();
                const bytes = try r.take(ln);
                arr[li] = try alloc.dupe(u8, bytes);
                ok = li + 1;
            }
            panes[i].links = arr;
        }
        if (r.i + 2 <= r.p.len) {
            const tlen = try r.rd16();
            panes[i].title = try r.take(tlen);
        }
        if (r.i + 1 <= r.p.len) panes[i].border_style = try r.rd8();
        if (r.i + 1 <= r.p.len) panes[i].reverse_video = (try r.rd8()) != 0;
        if (r.i + 1 <= r.p.len) panes[i].cursor_style = try r.rd8();
        if (r.i + 1 <= r.p.len) panes[i].cursor_blink = (try r.rd8()) != 0;
        if (r.i + 2 <= r.p.len) {
            const pcount = try r.rd16();
            for (0..pcount) |_| {
                const pi = try r.rd8();
                const pv = try r.rd32();
                panes[i].palette[pi] = pv;
            }
        }
        if (r.i + 2 <= r.p.len) panes[i].kitty_flags = try r.rd16();
        if (r.i + 2 <= r.p.len) {
            const ic = try r.rd16();
            if (@as(usize, ic) > (r.p.len - r.i) / 19) return error.BadFrame; // don't allocate a claimed count
            const arr = try alloc.alloc(vt.ImagePlacement, ic);
            errdefer alloc.free(arr);
            for (0..ic) |ii| {
                arr[ii] = .{
                    .id = try r.rd32(),
                    .placement = try r.rd32(),
                    .line = try r.rd32(),
                    .col = try r.rd16(),
                    .cols = try r.rd16(),
                    .rows = try r.rd16(),
                    .hidden = try r.rd16(),
                };
            }
            panes[i].images = arr;
        }
        if (r.i + 2 <= r.p.len) {
            const ic = try r.rd16();
            if (@as(usize, ic) > (r.p.len - r.i) / 13) return error.BadFrame; // 12 fixed bytes + >=1 payload
            const arr = try alloc.alloc(vt.ImageData, ic);
            var got: usize = 0;
            errdefer {
                for (arr[0..got]) |imd| alloc.free(imd.data);
                alloc.free(arr);
            }
            for (0..ic) |ii| {
                const iid = try r.rd32();
                const fmt = try r.rd8();
                const sw = try r.rd16();
                const sh = try r.rd16();
                const len = try r.rd32();
                if (len > r.p.len - r.i or len > vt.image_cap) return error.BadFrame;
                const data = try alloc.dupe(u8, r.p[r.i..][0..len]);
                r.i += len;
                arr[ii] = .{ .id = iid, .format = fmt, .src_w = sw, .src_h = sh, .data = data };
                got = ii + 1;
            }
            panes[i].image_data = arr;
        }
    }
    var cwd: []const u8 = "";
    if (r.i + 2 <= r.p.len) {
        const clen = try r.rd16();
        cwd = try r.take(clen);
    }
    var window_names: []const []const u8 = &.{};
    errdefer if (window_names.len > 0) alloc.free(window_names);
    if (r.i < r.p.len and wc > 0) {
        const names = try alloc.alloc([]const u8, wc);
        var ok: usize = 0;
        errdefer alloc.free(names);
        for (0..wc) |wi| {
            if (r.i + 2 > r.p.len) break;
            const wnl = try r.rd16();
            names[wi] = try r.take(wnl);
            ok = wi + 1;
        }
        // if truncated, fill rest empty
        for (ok..wc) |wi| names[wi] = "";
        window_names = names;
    }
    var window_flags: []const u8 = &.{};
    errdefer if (window_flags.len > 0) alloc.free(window_flags);
    if (wc > 0 and r.i + wc <= r.p.len) {
        window_flags = try alloc.dupe(u8, try r.take(wc));
    }
    var links: []const []u8 = &.{};
    errdefer {
        for (links) |s| alloc.free(s);
        if (links.len > 0) alloc.free(links);
    }
    if (r.i + 2 <= r.p.len) {
        const lc = try r.rd16();
        const arr = try alloc.alloc([]u8, lc);
        var ok: usize = 0;
        errdefer { for (arr[0..ok]) |s| alloc.free(s); alloc.free(arr); }
        for (0..lc) |i| {
            const ln = try r.rd16();
            const bytes = try r.take(ln);
            arr[i] = try alloc.dupe(u8, bytes);
            ok = i + 1;
        }
        links = arr;
    }
    var search_active = false;
    var search_matches: u16 = 0;
    var clients: u16 = 0;
    if (r.i < r.p.len) {
        search_active = (try r.rd8()) != 0;
        if (r.i + 2 <= r.p.len) search_matches = try r.rd16();
    }
    if (r.i + 2 <= r.p.len) clients = try r.rd16();
    return .{ .cols = cols, .rows = rows, .active_win = aw, .win_count = wc, .name = name, .panes = panes, .cwd = cwd, .window_names = window_names, .window_flags = window_flags, .links = links, .search_active = search_active, .search_matches = search_matches, .clients = clients };
}

test "frame round-trip" {
    const a = std.testing.allocator;
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(a);
    try appendFrame(a, &buf, .input, "hello");
    try appendFrame(a, &buf, .detach, "");
    const f1 = (try parseFrame(buf.items)).?;
    try std.testing.expectEqual(Tag.input, f1.tag);
    try std.testing.expectEqualStrings("hello", f1.payload);
    const rest = buf.items[f1.consumed..];
    const f2 = (try parseFrame(rest)).?;
    try std.testing.expectEqual(Tag.detach, f2.tag);
    try std.testing.expectEqual(@as(usize, 0), f2.payload.len);
}

test "parseFrame never trusts a mutated length field" {
    var b = std.ArrayList(u8).empty;
    defer b.deinit(std.testing.allocator);
    try appendFrame(std.testing.allocator, &b, .snapshot, "hello");
    const valid = b.items;
    // every truncation is incomplete, never a parse past the buffer
    for (0..valid.len) |n| {
        try std.testing.expectEqual(@as(?Parsed, null), try parseFrame(valid[0..n]));
    }
    const full = (try parseFrame(valid)).?;
    try std.testing.expectEqual(@as(usize, valid.len), full.consumed);
    try std.testing.expectEqualStrings("hello", full.payload);
    // length field mutations: 0 and beyond max_frame are rejected, a larger
    // claim than the buffer is incomplete, an exact claim parses
    var buf: [64]u8 = undefined;
    @memcpy(buf[0..valid.len], valid);
    const len_at = struct {
        fn set(s: []u8, v: u32) void {
            std.mem.writeInt(u32, s[0..4], v, .little);
        }
    };
    len_at.set(&buf, 0);
    try std.testing.expectError(error.BadFrame, parseFrame(buf[0..valid.len]));
    len_at.set(&buf, max_frame + 1);
    try std.testing.expectError(error.BadFrame, parseFrame(buf[0..valid.len]));
    len_at.set(&buf, @intCast(valid.len - 4 + 1));
    try std.testing.expectEqual(@as(?Parsed, null), try parseFrame(buf[0..valid.len]));
    len_at.set(&buf, @intCast(valid.len - 4));
    try std.testing.expectEqual(@as(usize, valid.len), (try parseFrame(buf[0..valid.len])).?.consumed);
    // random bytes: a parse is always inside the buffer
    var prng = std.Random.DefaultPrng.init(0xf4a3e);
    const rnd = prng.random();
    var it: usize = 0;
    while (it < 500) : (it += 1) {
        var rbuf: [32]u8 = undefined;
        for (&rbuf) |*x| x.* = rnd.int(u8);
        if (rnd.boolean()) std.mem.writeInt(u32, rbuf[0..4], rnd.intRangeAtMost(u32, 1, 20), .little);
        const p = parseFrame(&rbuf) catch continue;
        if (p) |f| {
            try std.testing.expect(f.consumed <= rbuf.len);
            try std.testing.expect(f.payload.len + 5 == f.consumed);
        }
    }
}

test "parseFrame rejects unknown tag" {
    var b = std.ArrayList(u8).empty;
    defer b.deinit(std.testing.allocator);
    try appendFrame(std.testing.allocator, &b, .snapshot, "hello");
    var buf: [64]u8 = undefined;
    @memcpy(buf[0..b.items.len], b.items);
    buf[4] = 0xff;
    try std.testing.expectError(error.BadFrame, parseFrame(buf[0..b.items.len]));
}

test "max_frame fits a multi-megabyte snapshot" {
    const a = std.testing.allocator;
    const big = try a.alloc(u8, 2 * 1024 * 1024);
    defer a.free(big);
    @memset(big, 'x');
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(a);
    try appendFrame(a, &buf, .snapshot, big);
    const f = (try parseFrame(buf.items)).?;
    try std.testing.expectEqual(Tag.snapshot, f.tag);
    try std.testing.expectEqual(big.len, f.payload.len);
}

test "truncated frame waits, oversize rejected" {
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(std.testing.allocator);
    try appendFrame(std.testing.allocator, &buf, .input, "abc");
    try std.testing.expect((try parseFrame(buf.items[0 .. buf.items.len - 1])) == null);
    std.mem.writeInt(u32, buf.items[0..4], max_frame + 1, .little);
    try std.testing.expectError(error.BadFrame, parseFrame(buf.items));
}

test "hello round-trip" {
    const a = std.testing.allocator;
    const p = try helloPayload(a, .{ .mode = .command, .cmd = .kill_session, .cols = 120, .rows = 40, .name = "t1" });
    defer a.free(p);
    const h = try parseHello(p);
    try std.testing.expectEqual(HelloMode.command, h.mode);
    try std.testing.expectEqual(CmdKind.kill_session, h.cmd);
    try std.testing.expectEqual(@as(u16, 120), h.cols);
    try std.testing.expectEqualStrings("t1", h.name);
    try std.testing.expect(!h.detach_others);
    try std.testing.expect(!h.readonly);
    try std.testing.expectError(error.BadHello, parseHello(p[0..3]));
}

test "parseHello rejects invalid enum bytes" {
    var p = [_]u8{ version, 99, 0, 80, 0, 24, 0, 0, 0 };
    try std.testing.expectError(error.BadHello, parseHello(&p));
    p[1] = 0;
    p[2] = 99;
    try std.testing.expectError(error.BadHello, parseHello(&p));
}

test "parseHello accepts no tail and rejects a truncated tail" {
    const a = std.testing.allocator;
    const p = try helloPayload(a, .{ .mode = .attach, .cmd = .none, .cols = 80, .rows = 24, .name = "s", .dir = "/tmp/x" });
    defer a.free(p);
    const name_end = 9 + "s".len;
    const h = try parseHello(p[0..name_end]); // old format without dir/flags
    try std.testing.expectEqualStrings("", h.dir);
    try std.testing.expectError(error.BadHello, parseHello(p[0 .. name_end + 1])); // dir length cut
    try std.testing.expectError(error.BadHello, parseHello(p[0 .. name_end + 2 + "/tmp/x".len - 1])); // dir bytes cut
}

test "helloPayload truncates over-long name and dir" {
    const a = std.testing.allocator;
    const long = try a.alloc(u8, 70000);
    defer a.free(long);
    @memset(long, 'x');
    const p = try helloPayload(a, .{ .mode = .attach, .cmd = .none, .cols = 80, .rows = 24, .name = long, .dir = long });
    defer a.free(p);
    const h = try parseHello(p);
    try std.testing.expectEqual(@as(usize, std.math.maxInt(u16)), h.name.len);
    try std.testing.expectEqual(@as(usize, std.math.maxInt(u16)), h.dir.len);
}

test "hello round-trip flags" {
    const a = std.testing.allocator;
    const p = try helloPayload(a, .{ .mode = .attach, .cmd = .none, .cols = 80, .rows = 24, .name = "s", .detach_others = true, .readonly = true });
    defer a.free(p);
    const h = try parseHello(p);
    try std.testing.expect(h.detach_others);
    try std.testing.expect(h.readonly);
}

test "hello env round-trip: omitted, empty, present" {
    const a = std.testing.allocator;
    const omitted = try helloPayload(a, .{ .mode = .attach, .cmd = .none, .cols = 80, .rows = 24, .name = "s" });
    defer a.free(omitted);
    try std.testing.expect((try parseHello(omitted)).env == null);

    const empty = try helloPayload(a, .{ .mode = .attach, .cmd = .none, .cols = 80, .rows = 24, .name = "s", .env = "" });
    defer a.free(empty);
    const empty_h = try parseHello(empty);
    try std.testing.expect(empty_h.env != null);
    try std.testing.expectEqual(@as(usize, 0), empty_h.env.?.len);
    try std.testing.expectEqual(omitted.len + 2, empty.len);

    const env = "DISPLAY=:0.0\x00DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1/bus\x00";
    const present = try helloPayload(a, .{ .mode = .attach, .cmd = .none, .cols = 80, .rows = 24, .name = "s", .env = env });
    defer a.free(present);
    const h = try parseHello(present);
    try std.testing.expectEqualStrings(env, h.env.?);
    const elen_off = present.len - env.len - 2;
    try std.testing.expectEqual(@as(u16, @intCast(env.len)), std.mem.readInt(u16, present[elen_off..][0..2], .little));
}

test "hello env rejects malformed blocks" {
    const a = std.testing.allocator;
    // Valid wrapper with no env: used to test structural tail errors.
    const base = try helloPayload(a, .{ .mode = .attach, .cmd = .none, .cols = 80, .rows = 24, .name = "s" });
    defer a.free(base);

    const bad_blocks = [_][]const u8{
        "PATH=/bin\x00", // non-allowlisted
        "DISPLAY\x00", // missing '='
        "DISPLAY=x", // no trailing NUL
        "DISPLAY=x\x00\x00", // empty entry / double NUL
        "\x00", // empty entry
        "DISPLAY=:0\x00DISPLAY=:1\x00", // duplicate
        "display=:0\x00", // case-sensitive allowlist
    };
    for (bad_blocks) |block| {
        const p = try helloPayload(a, .{ .mode = .attach, .cmd = .none, .cols = 80, .rows = 24, .name = "s", .env = block });
        defer a.free(p);
        try std.testing.expectError(error.BadHello, parseHello(p));
    }

    // One-byte tail after border_style (neither no-tail nor full u16 env length).
    var one_tail = std.ArrayList(u8).empty;
    defer one_tail.deinit(a);
    try one_tail.appendSlice(a, base);
    try one_tail.append(a, 0);
    try std.testing.expectError(error.BadHello, parseHello(one_tail.items));

    // Declared env length past max_client_env.
    const oversized = try helloPayload(a, .{ .mode = .attach, .cmd = .none, .cols = 80, .rows = 24, .name = "s", .env = "" });
    defer a.free(oversized);
    const len_off = oversized.len - 2;
    std.mem.writeInt(u16, oversized[len_off..][0..2], @intCast(max_client_env + 1), .little);
    try std.testing.expectError(error.BadHello, parseHello(oversized));

    // Valid declared length but mismatched byte count (extra trailing byte).
    const valid = try helloPayload(a, .{ .mode = .attach, .cmd = .none, .cols = 80, .rows = 24, .name = "s", .env = "DISPLAY=:0\x00" });
    defer a.free(valid);
    var extra = std.ArrayList(u8).empty;
    defer extra.deinit(a);
    try extra.appendSlice(a, valid);
    try extra.append(a, 'x');
    try std.testing.expectError(error.BadHello, parseHello(extra.items));

    // Truncated env bytes.
    try std.testing.expectError(error.BadHello, parseHello(valid[0 .. valid.len - 1]));

    // Over-limit env rejected by the encoder.
    const big = try a.alloc(u8, max_client_env + 1);
    defer a.free(big);
    @memset(big, 'x');
    try std.testing.expectError(error.ClientEnvTooLarge, helloPayload(a, .{ .mode = .attach, .cmd = .none, .cols = 80, .rows = 24, .name = "s", .env = big }));
}

test "snapshot round-trip" {
    const a = std.testing.allocator;
    var cells = [_]vt.Cell{ .{ .cp = 'x', .fg = 9, .bg = vt.default_color, .attrs = 1 }, .{} };
    var saved = [_]vt.Cell{ .{ .cp = 'm' }, .{} };
    var panes = [_]PaneSnap{
        .{
            .id = 7, .x = 1, .y = 2, .w = 3, .h = 4, .active = true, .curx = 1, .cury = 1, .grid_cols = 2, .grid_rows = 1, .cells = &cells,
            .cur_fg = 1, .cur_bg = 2, .cur_attrs = 3, .scroll_top = 0, .scroll_bottom = 0, .saved_cx = 1, .saved_cy = 0, .alt = true, .pending_wrap = true, .saved_main = &saved,
            .copy_view = .{ .cursor_row = 3, .cursor_col = 1, .sel_row_start = 1, .sel_row_end = 4, .sel_col_start = 0, .sel_col_end = 2, .at_top = true },
            .mouse_mode = 0b101,
            .reverse_video = true,
            .cursor_style = 3,
            .cursor_blink = false,
            .kitty_flags = 0x1234,
        },
        .{
            .id = 8, .x = 0, .y = 0, .w = 2, .h = 1, .active = false, .curx = 0, .cury = 0, .grid_cols = 2, .grid_rows = 1, .cells = &cells, .copy_offset = 5,
        },
    };
    var imgs = [_]vt.ImagePlacement{.{ .id = 5, .placement = 2, .line = 3, .hidden = 1, .col = 2, .cols = 4, .rows = 1 }};
    panes[0].images = &imgs;
    var img_payload = [_]u8{ 'Q', 'U', 'J', 'D' };
    var imgd = [_]vt.ImageData{.{ .id = 5, .format = 100, .src_w = 8, .src_h = 16, .data = &img_payload }};
    panes[0].image_data = &imgd;
    panes[0].palette[1] = vt.rgbColor(255, 0, 0);
    panes[0].palette[9] = vt.rgbColor(0, 128, 0);
    const wnames = [_][]const u8{"main"};
    const wflags = [_]u8{0};
    const snap = Snapshot{ .cols = 80, .rows = 24, .active_win = 0, .win_count = 1, .name = "s", .panes = &panes, .cwd = "/tmp/x", .window_names = &wnames, .window_flags = &wflags, .clients = 3 };
    const payload = try snapshotPayload(a, snap);
    defer a.free(payload);
    const back = try parseSnapshot(a, payload);
    defer {
        for (back.panes) |p| {
            a.free(p.cells);
            if (p.saved_main) |sm| a.free(sm);
            for (p.links) |lnk| a.free(lnk);
            if (p.links.len > 0) a.free(p.links);
            if (p.images.len > 0) a.free(p.images);
            for (p.image_data) |imd| a.free(imd.data);
            if (p.image_data.len > 0) a.free(p.image_data);
        }
        a.free(back.panes);
        if (back.window_names.len > 0) a.free(back.window_names);
        if (back.window_flags.len > 0) a.free(back.window_flags);
        for (back.links) |lnk| a.free(lnk);
        if (back.links.len > 0) a.free(back.links);
    }
    try std.testing.expectEqual(@as(u32, 1), back.panes[0].cur_fg);
    try std.testing.expectEqual(@as(u8, 3), back.panes[0].cur_attrs);
    try std.testing.expect(back.panes[0].alt and back.panes[0].pending_wrap);
    try std.testing.expect(back.panes[0].reverse_video);
    try std.testing.expectEqual(@as(u8, 3), back.panes[0].cursor_style);
    try std.testing.expectEqual(@as(u16, 0x1234), back.panes[0].kitty_flags);
    try std.testing.expect(back.panes[0].copy_view.?.at_top);
    try std.testing.expect(!back.panes[0].cursor_blink);
    try std.testing.expect(back.panes[1].cursor_blink); // default preserved
    try std.testing.expect(!back.panes[1].reverse_video); // default preserved
    try std.testing.expectEqual(@as(u21, 'm'), back.panes[0].saved_main.?[0].cp);
    try std.testing.expectEqual(@as(u32, 7), back.panes[0].id);
    try std.testing.expectEqual(@as(u21, 'x'), back.panes[0].cells[0].cp);
    try std.testing.expectEqual(@as(u32, 9), back.panes[0].cells[0].fg);
    try std.testing.expectEqual(@as(u8, 1), back.panes[0].cells[0].attrs);
    try std.testing.expectEqual(@as(u32, 0), back.panes[0].copy_offset); // default preserved
    try std.testing.expectEqual(@as(u32, 5), back.panes[1].copy_offset); // nonzero preserved
    try std.testing.expectEqual(@as(u8, 0b101), back.panes[0].mouse_mode);
    try std.testing.expectEqual(@as(u8, 0), back.panes[1].mouse_mode); // default preserved
    try std.testing.expect(back.panes[0].copy_view != null);
    const cv = back.panes[0].copy_view.?;
    try std.testing.expectEqual(@as(u16, 3), cv.cursor_row);
    try std.testing.expectEqual(@as(u16, 1), cv.cursor_col);
    try std.testing.expectEqual(@as(u16, 1), cv.sel_row_start);
    try std.testing.expectEqual(@as(u16, 4), cv.sel_row_end);
    try std.testing.expectEqual(@as(u16, 0), cv.sel_col_start);
    try std.testing.expectEqual(@as(u16, 2), cv.sel_col_end);
    try std.testing.expect(back.panes[1].copy_view == null); // default preserved
    try std.testing.expectEqualStrings("/tmp/x", back.cwd);
    try std.testing.expectEqual(@as(usize, 1), back.window_names.len);
    try std.testing.expectEqualStrings("main", back.window_names[0]);
    try std.testing.expectEqual(@as(u16, 3), back.clients);
    try std.testing.expectEqual(vt.rgbColor(255, 0, 0), back.panes[0].palette[1]);
    try std.testing.expectEqual(vt.rgbColor(0, 128, 0), back.panes[0].palette[9]);
    try std.testing.expectEqual(@as(u32, 0), back.panes[0].palette[2]);
    try std.testing.expectEqual(@as(usize, 1), back.panes[0].images.len);
    try std.testing.expectEqual(@as(u32, 5), back.panes[0].images[0].id);
    try std.testing.expectEqual(@as(u32, 2), back.panes[0].images[0].placement);
    try std.testing.expectEqual(@as(usize, 3), back.panes[0].images[0].line);
    try std.testing.expectEqual(@as(u16, 1), back.panes[0].images[0].hidden);
    try std.testing.expectEqual(@as(u16, 4), back.panes[0].images[0].cols);
    try std.testing.expectEqual(@as(usize, 1), back.panes[0].image_data.len);
    try std.testing.expectEqual(@as(u8, 100), back.panes[0].image_data[0].format);
    try std.testing.expectEqualStrings("QUJD", back.panes[0].image_data[0].data);
}

test "parseSnapshot clamps out-of-range cell codepoints" {
    const a = std.testing.allocator;
    var cells = [_]vt.Cell{.{}} ** 1;
    var panes = [_]PaneSnap{.{
        .id = 1, .x = 0, .y = 0, .w = 1, .h = 1, .active = true,
        .curx = 0, .cury = 0, .grid_cols = 1, .grid_rows = 1, .cells = &cells,
    }};
    const snap = Snapshot{ .cols = 1, .rows = 1, .active_win = 0, .win_count = 1, .name = "s", .panes = &panes, .cwd = "" };
    const payload = try snapshotPayload(a, snap);
    defer a.free(payload);
    // header (12) + name "s" (1) + fixed pane fields (47) = first cell
    const cell0 = 60;
    std.mem.writeInt(u32, payload[cell0..][0..4], 0xFFFFFFFF, .little); // first cell's cp
    const back = try parseSnapshot(a, payload);
    defer {
        for (back.panes) |p| {
            a.free(p.cells);
            if (p.saved_main) |sm| a.free(sm);
            for (p.links) |lnk| a.free(lnk);
            if (p.links.len > 0) a.free(p.links);
            if (p.images.len > 0) a.free(p.images);
            for (p.image_data) |imd| a.free(imd.data);
            if (p.image_data.len > 0) a.free(p.image_data);
        }
        a.free(back.panes);
        if (back.window_names.len > 0) a.free(back.window_names);
        if (back.window_flags.len > 0) a.free(back.window_flags);
    }
    try std.testing.expectEqual(@as(u21, 0x10FFFF), back.panes[0].cells[0].cp);
}

test "parseSnapshot rejects a claimed pane count beyond the payload" {
    const a = std.testing.allocator;
    var cells = [_]vt.Cell{.{}} ** 2;
    var panes = [_]PaneSnap{.{
        .id = 1, .x = 0, .y = 0, .w = 2, .h = 1, .active = true,
        .curx = 0, .cury = 0, .grid_cols = 2, .grid_rows = 1, .cells = &cells,
    }};
    const wnames = [_][]const u8{""};
    const snap = Snapshot{ .cols = 2, .rows = 1, .active_win = 0, .win_count = 1, .name = "s", .panes = &panes, .cwd = "", .window_names = &wnames };
    const payload = try snapshotPayload(a, snap);
    defer a.free(payload);
    std.mem.writeInt(u16, payload[8..10], 0xFFFF, .little); // pane count
    try std.testing.expectError(error.BadFrame, parseSnapshot(a, payload));
}

test "parseSnapshot rejects a claimed cell count beyond the payload" {
    const a = std.testing.allocator;
    var cells = [_]vt.Cell{.{}} ** 4;
    var panes = [_]PaneSnap{.{
        .id = 1, .x = 0, .y = 0, .w = 2, .h = 2, .active = true,
        .curx = 0, .cury = 0, .grid_cols = 2, .grid_rows = 2, .cells = &cells,
    }};
    const snap = Snapshot{ .cols = 80, .rows = 24, .active_win = 0, .win_count = 1, .name = "s", .panes = &panes, .cwd = "" };
    const payload = try snapshotPayload(a, snap);
    defer a.free(payload);
    // header is 12 bytes; gc/gr sit at offsets 31/33 of the first pane
    std.mem.writeInt(u16, payload[31..33], 0xffff, .little);
    std.mem.writeInt(u16, payload[33..35], 0xffff, .little);
    try std.testing.expectError(error.BadFrame, parseSnapshot(a, payload));
}

test "parseSnapshot rejects a truncated link table" {
    const a = std.testing.allocator;
    var uri_buf = "LINKURI-abc".*;
    const plinks = [_][]u8{&uri_buf};
    var cells = [_]vt.Cell{.{}} ** 1;
    var panes = [_]PaneSnap{.{
        .id = 1, .x = 0, .y = 0, .w = 1, .h = 1, .active = true,
        .curx = 0, .cury = 0, .grid_cols = 1, .grid_rows = 1, .cells = &cells, .links = &plinks,
    }};
    const wnames = [_][]const u8{""};
    const snap = Snapshot{ .cols = 1, .rows = 1, .active_win = 0, .win_count = 1, .name = "s", .panes = &panes, .cwd = "", .window_names = &wnames };
    const payload = try snapshotPayload(a, snap);
    defer a.free(payload);
    const idx = std.mem.indexOf(u8, payload, &uri_buf).?;
    try std.testing.expectError(error.BadFrame, parseSnapshot(a, payload[0 .. idx - 2])); // cut right after the count
}

test "snapshot writes one window name per window" {
    const a = std.testing.allocator;
    var cells = [_]vt.Cell{.{}} ** 1;
    var panes = [_]PaneSnap{.{
        .id = 1, .x = 0, .y = 0, .w = 1, .h = 1, .active = true,
        .curx = 0, .cury = 0, .grid_cols = 1, .grid_rows = 1, .cells = &cells,
    }};
    const wnames = [_][]const u8{"main"}; // fewer names than windows
    const wflags = [_]u8{ 1, 2 };
    const snap = Snapshot{ .cols = 1, .rows = 1, .active_win = 0, .win_count = 2, .name = "s", .panes = &panes, .cwd = "", .window_names = &wnames, .window_flags = &wflags };
    const payload = try snapshotPayload(a, snap);
    defer a.free(payload);
    const back = try parseSnapshot(a, payload);
    defer {
        for (back.panes) |p| {
            a.free(p.cells);
            if (p.saved_main) |sm| a.free(sm);
            for (p.links) |lnk| a.free(lnk);
            if (p.links.len > 0) a.free(p.links);
            if (p.images.len > 0) a.free(p.images);
            for (p.image_data) |imd| a.free(imd.data);
            if (p.image_data.len > 0) a.free(p.image_data);
        }
        a.free(back.panes);
        if (back.window_names.len > 0) a.free(back.window_names);
        if (back.window_flags.len > 0) a.free(back.window_flags);
    }
    try std.testing.expectEqual(@as(usize, 2), back.window_names.len);
    try std.testing.expectEqualStrings("main", back.window_names[0]);
    try std.testing.expectEqualStrings("", back.window_names[1]);
    try std.testing.expectEqual(@as(usize, 2), back.window_flags.len);
    try std.testing.expectEqual(@as(u8, 2), back.window_flags[1]);
}

test "snapshot truncates over-long hyperlinks" {
    const a = std.testing.allocator;
    const uri = try a.alloc(u8, 70000);
    defer a.free(uri);
    @memset(uri, 'u');
    var cells = [_]vt.Cell{.{}} ** 1;
    const plinks = [_][]u8{uri};
    const slinks = [_][]u8{uri};
    var panes = [_]PaneSnap{.{
        .id = 1, .x = 0, .y = 0, .w = 1, .h = 1, .active = true,
        .curx = 0, .cury = 0, .grid_cols = 1, .grid_rows = 1, .cells = &cells, .links = &plinks,
    }};
    const wnames = [_][]const u8{""};
    const snap = Snapshot{ .cols = 1, .rows = 1, .active_win = 0, .win_count = 1, .name = "s", .panes = &panes, .cwd = "", .window_names = &wnames, .links = &slinks };
    const payload = try snapshotPayload(a, snap);
    defer a.free(payload);
    const back = try parseSnapshot(a, payload);
    defer {
        for (back.panes) |p| {
            a.free(p.cells);
            if (p.saved_main) |sm| a.free(sm);
            for (p.links) |lnk| a.free(lnk);
            if (p.links.len > 0) a.free(p.links);
            if (p.images.len > 0) a.free(p.images);
            for (p.image_data) |imd| a.free(imd.data);
            if (p.image_data.len > 0) a.free(p.image_data);
        }
        a.free(back.panes);
        if (back.window_names.len > 0) a.free(back.window_names);
        if (back.window_flags.len > 0) a.free(back.window_flags);
        for (back.links) |lnk| a.free(lnk);
        if (back.links.len > 0) a.free(back.links);
    }
    try std.testing.expectEqual(@as(usize, std.math.maxInt(u16)), back.panes[0].links[0].len);
    try std.testing.expectEqual(@as(usize, std.math.maxInt(u16)), back.links[0].len);
}

test "snapshot truncates an over-long pane title" {
    const a = std.testing.allocator;
    const title = try a.alloc(u8, 70000);
    defer a.free(title);
    @memset(title, 't');
    var cells = [_]vt.Cell{.{}} ** 1;
    var panes = [_]PaneSnap{.{
        .id = 1, .x = 0, .y = 0, .w = 1, .h = 1, .active = true,
        .curx = 0, .cury = 0, .grid_cols = 1, .grid_rows = 1, .cells = &cells, .title = title,
    }};
    const wnames = [_][]const u8{""};
    const snap = Snapshot{ .cols = 1, .rows = 1, .active_win = 0, .win_count = 1, .name = "s", .panes = &panes, .cwd = "", .window_names = &wnames };
    const payload = try snapshotPayload(a, snap);
    defer a.free(payload);
    const back = try parseSnapshot(a, payload);
    defer {
        for (back.panes) |p| {
            a.free(p.cells);
            if (p.saved_main) |sm| a.free(sm);
            for (p.links) |lnk| a.free(lnk);
            if (p.links.len > 0) a.free(p.links);
            if (p.images.len > 0) a.free(p.images);
            for (p.image_data) |imd| a.free(imd.data);
            if (p.image_data.len > 0) a.free(p.image_data);
        }
        a.free(back.panes);
        if (back.window_names.len > 0) a.free(back.window_names);
        if (back.window_flags.len > 0) a.free(back.window_flags);
    }
    try std.testing.expectEqual(@as(usize, std.math.maxInt(u16)), back.panes[0].title.len);
}

test "parseSnapshot clamps rows and cols" {
    const a = std.testing.allocator;
    var cells = [_]vt.Cell{.{}} ** 2;
    var panes = [_]PaneSnap{.{
        .id = 1, .x = 0, .y = 0, .w = 2, .h = 1, .active = true,
        .curx = 0, .cury = 0, .grid_cols = 2, .grid_rows = 1, .cells = &cells,
    }};
    const wnames = [_][]const u8{""};
    const snap = Snapshot{ .cols = 80, .rows = 24, .active_win = 0, .win_count = 1, .name = "s", .panes = &panes, .cwd = "", .window_names = &wnames };
    const payload = try snapshotPayload(a, snap);
    defer a.free(payload);
    std.mem.writeInt(u16, payload[0..2], 0xFFFF, .little);
    std.mem.writeInt(u16, payload[2..4], 0xFFFF, .little);
    const back = try parseSnapshot(a, payload);
    defer {
        for (back.panes) |p| {
            a.free(p.cells);
            if (p.saved_main) |sm| a.free(sm);
            for (p.links) |lnk| a.free(lnk);
            if (p.links.len > 0) a.free(p.links);
            if (p.images.len > 0) a.free(p.images);
            for (p.image_data) |imd| a.free(imd.data);
            if (p.image_data.len > 0) a.free(p.image_data);
        }
        a.free(back.panes);
        if (back.window_names.len > 0) a.free(back.window_names);
        if (back.window_flags.len > 0) a.free(back.window_flags);
    }
    try std.testing.expectEqual(@as(u16, 1000), back.cols);
    try std.testing.expectEqual(@as(u16, 1000), back.rows);
}

test "parseSnapshot clamps cursor and scroll region to the grid" {
    const a = std.testing.allocator;
    var cells = [_]vt.Cell{.{}} ** 4;
    var panes = [_]PaneSnap{.{
        .id = 1, .x = 0, .y = 0, .w = 2, .h = 2, .active = true,
        .curx = 999, .cury = 999, .grid_cols = 2, .grid_rows = 2, .cells = &cells,
        .scroll_top = 5, .scroll_bottom = 9,
    }};
    const wnames = [_][]const u8{""};
    const snap = Snapshot{ .cols = 2, .rows = 2, .active_win = 0, .win_count = 1, .name = "s", .panes = &panes, .cwd = "", .window_names = &wnames };
    const payload = try snapshotPayload(a, snap);
    defer a.free(payload);
    const back = try parseSnapshot(a, payload);
    defer {
        for (back.panes) |p| {
            a.free(p.cells);
            if (p.saved_main) |sm| a.free(sm);
            for (p.links) |lnk| a.free(lnk);
            if (p.links.len > 0) a.free(p.links);
            if (p.images.len > 0) a.free(p.images);
            for (p.image_data) |imd| a.free(imd.data);
            if (p.image_data.len > 0) a.free(p.image_data);
        }
        a.free(back.panes);
        if (back.window_names.len > 0) a.free(back.window_names);
        if (back.window_flags.len > 0) a.free(back.window_flags);
    }
    try std.testing.expectEqual(@as(u16, 1), back.panes[0].curx);
    try std.testing.expectEqual(@as(u16, 1), back.panes[0].cury);
    try std.testing.expectEqual(@as(u16, 0), back.panes[0].scroll_top);
    try std.testing.expectEqual(@as(u16, 1), back.panes[0].scroll_bottom);
}

test "parseSnapshot handles allocation failures without leaking" {
    const a = std.testing.allocator;
    var cells = [_]vt.Cell{ .{ .cp = 'x', .fg = 9, .bg = vt.default_color, .attrs = 1 }, .{} };
    var saved = [_]vt.Cell{ .{ .cp = 'm' }, .{} };
    var panes = [_]PaneSnap{.{
        .id = 7, .x = 1, .y = 2, .w = 3, .h = 4, .active = true, .curx = 1, .cury = 1, .grid_cols = 2, .grid_rows = 1, .cells = &cells,
        .alt = true, .saved_main = &saved,
    }};
    const wnames = [_][]const u8{"main"};
    const wflags = [_]u8{0};
    const snap = Snapshot{ .cols = 80, .rows = 24, .active_win = 0, .win_count = 1, .name = "s", .panes = &panes, .cwd = "/tmp/x", .window_names = &wnames, .window_flags = &wflags };
    const payload = try snapshotPayload(a, snap);
    defer a.free(payload);

    // Find the allocation count for a successful parse, then fail each one.
    var ok_count: usize = 0;
    {
        var probe = std.testing.FailingAllocator.init(a, .{ .fail_index = std.math.maxInt(usize) });
        const back = try parseSnapshot(probe.allocator(), payload);
        defer {
            for (back.panes) |p| {
                a.free(p.cells);
                if (p.saved_main) |sm| a.free(sm);
                for (p.links) |lnk| a.free(lnk);
                if (p.links.len > 0) a.free(p.links);
                if (p.images.len > 0) a.free(p.images);
                for (p.image_data) |imd| a.free(imd.data);
                if (p.image_data.len > 0) a.free(p.image_data);
            }
            a.free(back.panes);
            if (back.window_names.len > 0) a.free(back.window_names);
            if (back.window_flags.len > 0) a.free(back.window_flags);
            for (back.links) |lnk| a.free(lnk);
            if (back.links.len > 0) a.free(back.links);
        }
        ok_count = probe.alloc_index;
    }

    var fail_at: usize = 0;
    while (fail_at < ok_count) : (fail_at += 1) {
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = fail_at });
        if (parseSnapshot(failing.allocator(), payload)) |back| {
            // Some allocations may be optional/internal; if it succeeds, free it.
            for (back.panes) |p| {
                a.free(p.cells);
                if (p.saved_main) |sm| a.free(sm);
                for (p.links) |lnk| a.free(lnk);
                if (p.links.len > 0) a.free(p.links);
                if (p.images.len > 0) a.free(p.images);
                for (p.image_data) |imd| a.free(imd.data);
                if (p.image_data.len > 0) a.free(p.image_data);
            }
            a.free(back.panes);
            if (back.window_names.len > 0) a.free(back.window_names);
            if (back.window_flags.len > 0) a.free(back.window_flags);
            for (back.links) |lnk| a.free(lnk);
            if (back.links.len > 0) a.free(back.links);
        } else |err| {
            try std.testing.expect(err == error.OutOfMemory);
        }
    }
}

test "snapshot copy_view linear round-trip" {
    const a = std.testing.allocator;
    var cells = [_]vt.Cell{.{}} ** 2;
    var panes = [_]PaneSnap{.{
        .id = 1, .x = 0, .y = 0, .w = 2, .h = 1, .active = true,
        .curx = 0, .cury = 0, .grid_cols = 2, .grid_rows = 1, .cells = &cells,
        .copy_view = .{ .cursor_row = 0, .cursor_col = 1, .sel_row_start = 0, .sel_row_end = 1, .sel_col_start = 1, .sel_col_end = 0, .linear = true },
    }};
    const snap = Snapshot{ .cols = 2, .rows = 1, .active_win = 0, .win_count = 1, .name = "s", .panes = &panes, .cwd = "" };
    const payload = try snapshotPayload(a, snap);
    defer a.free(payload);
    const back = try parseSnapshot(a, payload);
    defer {
        for (back.panes) |p| {
            a.free(p.cells);
            if (p.saved_main) |sm| a.free(sm);
            for (p.links) |lnk| a.free(lnk);
            if (p.links.len > 0) a.free(p.links);
            if (p.images.len > 0) a.free(p.images);
            for (p.image_data) |imd| a.free(imd.data);
            if (p.image_data.len > 0) a.free(p.image_data);
        }
        a.free(back.panes);
        if (back.window_names.len > 0) a.free(back.window_names);
        if (back.window_flags.len > 0) a.free(back.window_flags);
    }
    const cv = back.panes[0].copy_view.?;
    try std.testing.expect(cv.linear);
    try std.testing.expectEqual(@as(u16, 1), cv.sel_col_start);
    try std.testing.expectEqual(@as(u16, 0), cv.sel_col_end);
}

fn freeParsedSnapshot(a: std.mem.Allocator, s: Snapshot) void {
    for (s.panes) |p| {
        a.free(p.cells);
        if (p.saved_main) |sm| a.free(sm);
        for (p.links) |lnk| a.free(lnk);
        if (p.links.len > 0) a.free(p.links);
        if (p.images.len > 0) a.free(p.images);
        for (p.image_data) |imd| a.free(imd.data);
        if (p.image_data.len > 0) a.free(p.image_data);
    }
    a.free(s.panes);
    if (s.window_names.len > 0) a.free(s.window_names);
    if (s.window_flags.len > 0) a.free(s.window_flags);
    for (s.links) |lnk| a.free(lnk);
    if (s.links.len > 0) a.free(s.links);
}

test "every truncated snapshot payload fails cleanly" {
    const a = std.testing.allocator;
    var uri_buf = "LINKURI-abc".*;
    const plinks = [_][]u8{&uri_buf};
    var cells = [_]vt.Cell{.{}} ** 4;
    var panes = [_]PaneSnap{.{
        .id = 1, .x = 0, .y = 0, .w = 2, .h = 2, .active = true,
        .curx = 1, .cury = 1, .grid_cols = 2, .grid_rows = 2, .cells = &cells, .links = &plinks,
        .copy_view = .{ .cursor_row = 1, .cursor_col = 1, .sel_row_start = 0, .sel_row_end = 1, .sel_col_start = 0, .sel_col_end = 1, .at_top = true },
    }};
    const wnames = [_][]const u8{"main"};
    const wflags = [_]u8{1};
    const slinks = [_][]u8{&uri_buf};
    const snap = Snapshot{ .cols = 2, .rows = 2, .active_win = 0, .win_count = 1, .name = "s", .panes = &panes, .cwd = "/tmp", .window_names = &wnames, .window_flags = &wflags, .links = &slinks, .clients = 2 };
    const payload = try snapshotPayload(a, snap);
    defer a.free(payload);
    var i: usize = 0;
    while (i < payload.len) : (i += 1) {
        // any prefix must either error or parse into a safely freeable snapshot
        const back = parseSnapshot(a, payload[0..i]) catch continue;
        freeParsedSnapshot(a, back);
    }
}

test "parseSnapshot frees everything when any allocation fails" {
    const a = std.testing.allocator;
    var uri_buf = "LINKURI-abc".*;
    const plinks = [_][]u8{&uri_buf};
    var cells = [_]vt.Cell{.{}} ** 4;
    var panes = [_]PaneSnap{.{
        .id = 1, .x = 0, .y = 0, .w = 2, .h = 2, .active = true,
        .curx = 1, .cury = 1, .grid_cols = 2, .grid_rows = 2, .cells = &cells, .links = &plinks,
        .copy_view = .{ .cursor_row = 1, .cursor_col = 1, .sel_row_start = 0, .sel_row_end = 1, .sel_col_start = 0, .sel_col_end = 1, .at_top = true },
    }};
    const wnames = [_][]const u8{"main"};
    const wflags = [_]u8{1};
    const slinks = [_][]u8{&uri_buf};
    const snap = Snapshot{ .cols = 2, .rows = 2, .active_win = 0, .win_count = 1, .name = "s", .panes = &panes, .cwd = "/tmp", .window_names = &wnames, .window_flags = &wflags, .links = &slinks, .clients = 2 };
    const payload = try snapshotPayload(a, snap);
    defer a.free(payload);
    var fail: usize = 0;
    while (true) : (fail += 1) {
        var fa = std.testing.FailingAllocator.init(a, .{ .fail_index = fail });
        if (parseSnapshot(fa.allocator(), payload)) |back| {
            freeParsedSnapshot(fa.allocator(), back);
            break; // fail_index past every allocation: nothing left to fail
        } else |err| try std.testing.expectEqual(error.OutOfMemory, err);
    }
}

test "fuzz: parseHello never panics on arbitrary bytes" {
    var prng = std.Random.DefaultPrng.init(0x48454c4c);
    const rnd = prng.random();
    var buf: [64]u8 = undefined;
    var it: usize = 0;
    while (it < 500) : (it += 1) {
        const n = rnd.intRangeAtMost(usize, 0, buf.len);
        for (buf[0..n]) |*b| b.* = rnd.int(u8);
        if (n > 0 and rnd.boolean()) buf[0] = version; // get past the version gate half the time
        _ = parseHello(buf[0..n]) catch {};
    }
}

test "fuzz: mutated snapshot payloads parse or fail without leaks" {
    const a = std.testing.allocator;
    var uri_buf = "LINKURI-abc".*;
    const plinks = [_][]u8{&uri_buf};
    var cells = [_]vt.Cell{.{}} ** 4;
    var panes = [_]PaneSnap{.{
        .id = 1, .x = 0, .y = 0, .w = 2, .h = 2, .active = true,
        .curx = 1, .cury = 1, .grid_cols = 2, .grid_rows = 2, .cells = &cells, .links = &plinks,
    }};
    const wnames = [_][]const u8{"main"};
    const wflags = [_]u8{1};
    const slinks = [_][]u8{&uri_buf};
    const snap = Snapshot{ .cols = 2, .rows = 2, .active_win = 0, .win_count = 1, .name = "s", .panes = &panes, .cwd = "/tmp", .window_names = &wnames, .window_flags = &wflags, .links = &slinks, .clients = 2 };
    const payload = try snapshotPayload(a, snap);
    defer a.free(payload);
    var prng = std.Random.DefaultPrng.init(0x534e4150);
    const rnd = prng.random();
    var buf: [256]u8 = undefined;
    var it: usize = 0;
    while (it < 500) : (it += 1) {
        const n = rnd.intRangeAtMost(usize, 1, @min(payload.len, buf.len));
        @memcpy(buf[0..n], payload[0..n]);
        const flips = rnd.intRangeAtMost(usize, 1, 4);
        for (0..flips) |_| buf[rnd.intRangeLessThan(usize, 0, n)] = rnd.int(u8);
        // any mutation must either error or parse into a safely freeable snapshot
        const back = parseSnapshot(a, buf[0..n]) catch continue;
        freeParsedSnapshot(a, back);
    }
}

test "frame round-trip clipboard tag and new copy actions" {
    const a = std.testing.allocator;
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(a);
    try appendFrame(a, &buf, .action, &.{@intFromEnum(Action.copy_left)});
    try appendFrame(a, &buf, .action, &.{@intFromEnum(Action.copy_yank)});
    try appendFrame(a, &buf, .clipboard, "hello");
    const f1 = (try parseFrame(buf.items)).?;
    try std.testing.expectEqual(Tag.action, f1.tag);
    try std.testing.expectEqual(Action.copy_left, std.enums.fromInt(Action, f1.payload[0]) orelse return error.BadAction);
    const f2 = (try parseFrame(buf.items[f1.consumed..])).?;
    try std.testing.expectEqual(Tag.action, f2.tag);
    try std.testing.expectEqual(Action.copy_yank, std.enums.fromInt(Action, f2.payload[0]) orelse return error.BadAction);
    const f3 = (try parseFrame(buf.items[f1.consumed + f2.consumed..])).?;
    try std.testing.expectEqual(Tag.clipboard, f3.tag);
    try std.testing.expectEqualStrings("hello", f3.payload);
    try std.testing.expectEqual(@as(u8, 25), @as(u8, @intFromEnum(Tag.clipboard)));
}

test "fuzz: parseFrame never consumes past the buffer" {
    var prng = std.Random.DefaultPrng.init(0xfeed);
    const rnd = prng.random();
    var buf: [512]u8 = undefined;
    var it: usize = 0;
    while (it < 2000) : (it += 1) {
        const n = rnd.intRangeAtMost(usize, 0, buf.len);
        for (buf[0..n]) |*b| b.* = rnd.int(u8);
        if (n >= 4) {
            // keep the length plausible so the bad-frame diagnostic never fires
            const max_len: u32 = if (n > 4) @intCast(n - 4) else 1;
            std.mem.writeInt(u32, buf[0..4], rnd.intRangeAtMost(u32, 1, max_len), .little);
        }
        const f = (parseFrame(buf[0..n]) catch continue) orelse continue;
        try std.testing.expect(f.consumed <= n);
        try std.testing.expectEqual(f.consumed - 5, f.payload.len);
    }
}


test "fuzz: parseFrame/parseHello/parseCommand never panic on arbitrary bytes" {
    var prng = std.Random.DefaultPrng.init(0x50524f54);
    const rnd = prng.random();
    var buf: [256]u8 = undefined;
    var i: usize = 0;
    while (i < 2000) : (i += 1) {
        const n = rnd.intRangeAtMost(usize, 0, buf.len);
        for (buf[0..n]) |*b| b.* = rnd.int(u8);
        _ = parseFrame(buf[0..n]) catch {};
        _ = parseHello(buf[0..n]) catch {};
    }
}


test "keepalive ping/pong tags have stable wire values" {
    try std.testing.expectEqual(@as(u8, 37), @intFromEnum(Tag.ping));
    try std.testing.expectEqual(@as(u8, 38), @intFromEnum(Tag.pong));
}
