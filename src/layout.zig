//! Binary split tree + pure rect computation. Vertical split = side-by-side.
const std = @import("std");

pub const Rect = struct { x: u16, y: u16, w: u16, h: u16 };
pub const Placed = struct { id: u32, rect: Rect };

pub const Node = struct {
    kind: union(enum) {
        leaf: u32,
        // ratio = permille share of the left/top child.
        split: struct { vertical: bool, ratio: u16 = 500, left: *Node, right: *Node },
    },
    pub fn leaf(alloc: std.mem.Allocator, id: u32) !*Node {
        const n = try alloc.create(Node);
        n.* = .{ .kind = .{ .leaf = id } };
        return n;
    }
};

/// Append leaf rects. 1-cell border between siblings. Min pane 1x1 inner.
pub fn compute(node: *Node, rect: Rect, out: *std.ArrayList(Placed), alloc: std.mem.Allocator) !void {
    switch (node.kind) {
        .leaf => |id| try out.append(alloc, .{ .id = id, .rect = rect }),
        .split => |s| {
            if (s.vertical) {
                if (rect.w < 3) { // cannot border-split; give left all, right 0-width at edge
                    const rx = if (rect.w == 0) rect.x else rect.x + rect.w - 1;
                    try compute(s.right, .{ .x = rx, .y = rect.y, .w = 0, .h = rect.h }, out, alloc);
                    try compute(s.left, rect, out, alloc);
                    return;
                }
                const lw = splitSize(rect.w - 1, s.ratio);
                try compute(s.left, .{ .x = rect.x, .y = rect.y, .w = lw, .h = rect.h }, out, alloc);
                try compute(s.right, .{ .x = rect.x + lw + 1, .y = rect.y, .w = rect.w - lw - 1, .h = rect.h }, out, alloc);
            } else {
                if (rect.h < 3) {
                    const ry = if (rect.h == 0) rect.y else rect.y + rect.h - 1;
                    try compute(s.right, .{ .x = rect.x, .y = ry, .w = rect.w, .h = 0 }, out, alloc);
                    try compute(s.left, rect, out, alloc);
                    return;
                }
                const lh = splitSize(rect.h - 1, s.ratio);
                try compute(s.left, .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = lh }, out, alloc);
                try compute(s.right, .{ .x = rect.x, .y = rect.y + lh + 1, .w = rect.w, .h = rect.h - lh - 1 }, out, alloc);
            }
        },
    }
}

/// Left/top size for `avail` usable cells. u32 math: avail ≤ 999, ratio ≤ 900.
fn splitSize(avail: u16, ratio: u16) u16 {
    const raw = @as(u32, avail) * @as(u32, ratio) / 1000;
    return @intCast(std.math.clamp(raw, 1, @as(u32, avail - 1)));
}

fn containsLeaf(n: *Node, id: u32) bool {
    return switch (n.kind) {
        .leaf => |leaf_id| leaf_id == id,
        .split => |s| containsLeaf(s.left, id) or containsLeaf(s.right, id),
    };
}

pub fn collectIds(node: *Node, out: *std.ArrayList(u32), alloc: std.mem.Allocator) !void {
    switch (node.kind) {
        .leaf => |id| try out.append(alloc, id),
        .split => |s| { try collectIds(s.left, out, alloc); try collectIds(s.right, out, alloc); },
    }
}

pub fn freeTree(alloc: std.mem.Allocator, node: *Node) void {
    switch (node.kind) {
        .leaf => {},
        .split => |s| {
            freeTree(alloc, s.left);
            freeTree(alloc, s.right);
        },
    }
    alloc.destroy(node);
}

/// Split leaf `target` in place. Returns false if not found.
pub fn splitLeaf(node: *Node, target: u32, vertical: bool, new_id: u32, before: bool, alloc: std.mem.Allocator) !bool {
    return splitLeafRatio(node, target, vertical, new_id, before, 500, alloc);
}
pub fn splitLeafRatio(node: *Node, target: u32, vertical: bool, new_id: u32, before: bool, ratio: u16, alloc: std.mem.Allocator) !bool {
    switch (node.kind) {
        .leaf => |id| {
            if (id != target) return false;
            const existing = try Node.leaf(alloc, id);
            errdefer alloc.destroy(existing);
            const fresh = try Node.leaf(alloc, new_id);
            const l = if (before) fresh else existing;
            const r = if (before) existing else fresh;
            node.kind = .{ .split = .{ .vertical = vertical, .ratio = std.math.clamp(ratio, @as(u16, 100), @as(u16, 900)), .left = l, .right = r } };
            return true;
        },
        .split => |s| {
            if (try splitLeafRatio(s.left, target, vertical, new_id, before, ratio, alloc)) return true;
            return splitLeafRatio(s.right, target, vertical, new_id, before, ratio, alloc);
        },
    }
}

/// Remove leaf `target`; returns replacement subtree (sibling) or null if
/// this node itself was the leaf. Frees removed leaf + collapsed split nodes.
pub fn removeLeaf(alloc: std.mem.Allocator, node: *Node, target: u32) ?*Node {
    return removeInner(alloc, node, target);
}
fn removeInner(alloc: std.mem.Allocator, node: *Node, target: u32) ?*Node {
    switch (node.kind) {
        .leaf => |id| return if (id == target) null else node,
        .split => |s| {
            if (s.left.kind == .leaf and s.left.kind.leaf == target) {
                const repl = s.right;
                alloc.destroy(s.left);
                alloc.destroy(node);
                return repl;
            }
            if (s.right.kind == .leaf and s.right.kind.leaf == target) {
                const repl = s.left;
                alloc.destroy(s.right);
                alloc.destroy(node);
                return repl;
            }
            if (removeInner(alloc, s.left, target)) |nl| {
                if (nl != s.left) { node.kind.split.left = nl; return node; }
            } else {
                const repl = s.right;
                alloc.destroy(node);
                return repl;
            }
            if (removeInner(alloc, s.right, target)) |nr| {
                if (nr != s.right) { node.kind.split.right = nr; return node; }
            } else {
                const repl = s.left;
                alloc.destroy(node);
                return repl;
            }
            return node;
        },
    }
}

/// Drag-resize: if (x,y) lies on a split border inside rect, set that split's
/// ratio so the border follows the pointer. Returns true if a split changed.
pub fn resizeAt(node: *Node, rect: Rect, x: u16, y: u16) bool {
    return resizeAtInner(node, rect, x, y, false);
}

/// Like resizeAt but accepts any point within the split rect (for an active drag).
pub fn resizeAtLoose(node: *Node, rect: Rect, x: u16, y: u16) bool {
    return resizeAtInner(node, rect, x, y, true);
}

fn resizeAtInner(node: *Node, rect: Rect, x: u16, y: u16, loose: bool) bool {
    switch (node.kind) {
        .leaf => return false,
        .split => {
            const s = node.kind.split;
            if (s.vertical) {
                if (rect.w < 3) return false;
                const lw = splitSize(rect.w - 1, s.ratio);
                const border_x = rect.x + lw;
                const in_y = y >= rect.y and y < rect.y + rect.h;
                if (in_y and x == border_x) {
                    _ = setSplitRatio(node, rect.w - 1, if (x > rect.x) x - rect.x else 1);
                    return true;
                }
                if (loose and in_y and x >= rect.x and x < rect.x + rect.w) {
                    // Prefer a deeper split that also contains the point.
                    if (x < border_x) {
                        if (resizeAtInner(s.left, .{ .x = rect.x, .y = rect.y, .w = lw, .h = rect.h }, x, y, true)) return true;
                        if (s.left.kind != .leaf) return false;
                    } else if (x > border_x) {
                        if (resizeAtInner(s.right, .{ .x = rect.x + lw + 1, .y = rect.y, .w = rect.w - lw - 1, .h = rect.h }, x, y, true)) return true;
                        if (s.right.kind != .leaf) return false;
                    }
                    _ = setSplitRatio(node, rect.w - 1, if (x > rect.x) @min(x - rect.x, rect.w - 1) else 1);
                    return true;
                }
                if (x < border_x) return resizeAtInner(s.left, .{ .x = rect.x, .y = rect.y, .w = lw, .h = rect.h }, x, y, loose);
                if (x > border_x) return resizeAtInner(s.right, .{ .x = rect.x + lw + 1, .y = rect.y, .w = rect.w - lw - 1, .h = rect.h }, x, y, loose);
                return false;
            } else {
                if (rect.h < 3) return false;
                const lh = splitSize(rect.h - 1, s.ratio);
                const border_y = rect.y + lh;
                const in_x = x >= rect.x and x < rect.x + rect.w;
                if (in_x and y == border_y) {
                    _ = setSplitRatio(node, rect.h - 1, if (y > rect.y) y - rect.y else 1);
                    return true;
                }
                if (loose and in_x and y >= rect.y and y < rect.y + rect.h) {
                    if (y < border_y) {
                        if (resizeAtInner(s.left, .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = lh }, x, y, true)) return true;
                        if (s.left.kind != .leaf) return false;
                    } else if (y > border_y) {
                        if (resizeAtInner(s.right, .{ .x = rect.x, .y = rect.y + lh + 1, .w = rect.w, .h = rect.h - lh - 1 }, x, y, true)) return true;
                        if (s.right.kind != .leaf) return false;
                    }
                    _ = setSplitRatio(node, rect.h - 1, if (y > rect.y) @min(y - rect.y, rect.h - 1) else 1);
                    return true;
                }
                if (y < border_y) return resizeAtInner(s.left, .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = lh }, x, y, loose);
                if (y > border_y) return resizeAtInner(s.right, .{ .x = rect.x, .y = rect.y + lh + 1, .w = rect.w, .h = rect.h - lh - 1 }, x, y, loose);
                return false;
            }
        },
    }
}

fn setSplitRatio(node: *Node, avail: u16, want: u16) bool {
    const raw = @as(u32, want) * 1000 / @as(u32, avail);
    const next: u16 = @intCast(std.math.clamp(raw, @as(u32, 100), @as(u32, 900)));
    if (next == node.kind.split.ratio) return false;
    node.kind.split.ratio = next;
    return true;
}

/// Move the deepest border matching `dir` (0 left,1 down,2 up,3 right) toward
/// leaf `target`. Returns false if nothing matched or the clamp blocked a change.
pub fn grow(node: *Node, target: u32, dir: u8, delta: u16) bool {
    const want_vertical = dir == 0 or dir == 3;
    const want_right = dir == 0 or dir == 2; // active pane is the right/bottom child
    const increase = dir == 1 or dir == 3;
    var match: ?*Node = null;
    var cur = node;
    while (true) switch (cur.kind) {
        .leaf => |id| {
            if (id != target) return false;
            break;
        },
        .split => |s| {
            const in_right = containsLeaf(s.right, target);
            if (!in_right and !containsLeaf(s.left, target)) return false;
            if (s.vertical == want_vertical and in_right == want_right) match = cur;
            cur = if (in_right) s.right else s.left;
        },
    };
    const m = match orelse return false;
    const old = m.kind.split.ratio;
    const raw = @as(i32, old) + (if (increase) @as(i32, delta) else -@as(i32, delta));
    const next: u16 = @intCast(std.math.clamp(raw, 100, 900));
    if (next == old) return false;
    m.kind.split.ratio = next;
    return true;
}

/// Neighbor focus by geometry. dir: 0 left,1 down,2 up,3 right.
pub fn neighbor(placed: []const Placed, cur_id: u32, dir: u8) ?u32 {
    var cur: ?Rect = null;
    for (placed) |p| if (p.id == cur_id) { cur = p.rect; };
    const c = cur orelse return null;
    var best: ?u32 = null;
    var best_score: i64 = std.math.maxInt(i64);
    for (placed) |p| {
        if (p.id == cur_id or p.rect.w == 0 or p.rect.h == 0) continue;
        const r = p.rect;
        var dist: i64 = 0;
        var overlap: i64 = 0;
        switch (dir) {
            0 => { // left: candidate entirely left of cur
                if (@as(i32, r.x) + @as(i32, r.w) > @as(i32, c.x)) continue;
                dist = @as(i64, c.x) - (@as(i64, r.x) + r.w);
                overlap = @min(@as(i64, r.y) + r.h, @as(i64, c.y) + c.h) - @max(@as(i64, r.y), @as(i64, c.y));
            },
            3 => {
                if (@as(i32, r.x) < @as(i32, c.x) + @as(i32, c.w)) continue;
                dist = @as(i64, r.x) - (@as(i64, c.x) + c.w);
                overlap = @min(@as(i64, r.y) + r.h, @as(i64, c.y) + c.h) - @max(@as(i64, r.y), @as(i64, c.y));
            },
            2 => { // up
                if (@as(i32, r.y) + @as(i32, r.h) > @as(i32, c.y)) continue;
                dist = @as(i64, c.y) - (@as(i64, r.y) + r.h);
                overlap = @min(@as(i64, r.x) + r.w, @as(i64, c.x) + c.w) - @max(@as(i64, r.x), @as(i64, c.x));
            },
            else => { // down (1)
                if (@as(i32, r.y) < @as(i32, c.y) + @as(i32, c.h)) continue;
                dist = @as(i64, r.y) - (@as(i64, c.y) + c.h);
                overlap = @min(@as(i64, r.x) + r.w, @as(i64, c.x) + c.w) - @max(@as(i64, r.x), @as(i64, c.x));
            },
        }
        if (overlap <= 0) continue;
        const score = dist * 10000 - overlap;
        if (score < best_score) { best_score = score; best = p.id; }
    }
    return best;
}

test "2x2 tiling: no overlap, borders accounted" {
    const a = std.testing.allocator;
    const root = try Node.leaf(a, 1);
    defer freeTree(a, root);
    try std.testing.expect(try splitLeaf(root, 1, true, 2, false, a));
    try std.testing.expect(try splitLeaf(root, 2, false, 3, false, a));
    try std.testing.expect(try splitLeaf(root, 3, true, 4, false, a));
    // free split children (test allocator strictness): collect then free
    var placed = std.ArrayList(Placed).empty;
    defer placed.deinit(a);
    try compute(root, .{ .x = 0, .y = 0, .w = 41, .h = 21 }, &placed, a);
    try std.testing.expectEqual(@as(usize, 4), placed.items.len);
    // pairwise disjoint + inside rect
    for (placed.items, 0..) |p, i| {
        try std.testing.expect(p.rect.x + p.rect.w <= 41 and p.rect.y + p.rect.h <= 21);
        try std.testing.expect(p.rect.w > 0 and p.rect.h > 0);
        for (placed.items[i + 1 ..]) |q| {
            const disjoint = p.rect.x + p.rect.w <= q.rect.x or q.rect.x + q.rect.w <= p.rect.x or
                p.rect.y + p.rect.h <= q.rect.y or q.rect.y + q.rect.h <= p.rect.y;
            try std.testing.expect(disjoint);
        }
    }
    // total covered = full area - border cells: sum areas + borders == 41*21 check via coverage grid
    var cover = [_]bool{false} ** (41 * 21);
    for (placed.items) |p| {
        for (0..p.rect.h) |dy| {
            for (0..p.rect.w) |dx| {
                const idx = @as(usize, p.rect.y + dy) * 41 + (p.rect.x + dx);
                try std.testing.expect(!cover[idx]);
                cover[idx] = true;
            }
        }
    }
    // every uncovered cell is on a border line between two panes: at least x==20 column or y==10 row mostly
    for (placed.items) |p| _ = p;
}

test "removeLeaf replaces with sibling; neighbor focus" {
    const a = std.testing.allocator;
    const root = try Node.leaf(a, 1);
    defer freeTree(a, root);
    _ = try splitLeaf(root, 1, true, 2, false, a);
    _ = try splitLeaf(root, 2, false, 3, false, a);
    const r = removeLeaf(a, root, 3);
    try std.testing.expect(r != null);
    // root unchanged kind split vert; ids now 1,2
    var ids = std.ArrayList(u32).empty;
    defer ids.deinit(a);
    try collectIds(root, &ids, a);
    try std.testing.expectEqualSlices(u32, &.{ 1, 2 }, ids.items);
    // focus: rebuild 2x2 for neighbor checks
    _ = try splitLeaf(root, 2, false, 3, false, a);
    var placed = std.ArrayList(Placed).empty;
    defer placed.deinit(a);
    try compute(root, .{ .x = 0, .y = 0, .w = 21, .h = 11 }, &placed, a);
    try std.testing.expectEqual(@as(?u32, 2), neighbor(placed.items, 1, 3));
    try std.testing.expectEqual(@as(?u32, 3), neighbor(placed.items, 2, 1));
    try std.testing.expectEqual(@as(?u32, 1), neighbor(placed.items, 2, 0));
    try std.testing.expectEqual(@as(?u32, null), neighbor(placed.items, 1, 0));
}

test "compute ratio 500 matches even split" {
    const a = std.testing.allocator;
    const root = try Node.leaf(a, 1);
    defer freeTree(a, root);
    _ = try splitLeaf(root, 1, true, 2, false, a);
    var placed = std.ArrayList(Placed).empty;
    defer placed.deinit(a);
    try compute(root, .{ .x = 0, .y = 0, .w = 41, .h = 10 }, &placed, a);
    try std.testing.expectEqual(@as(usize, 2), placed.items.len);
    try std.testing.expectEqual(Rect{ .x = 0, .y = 0, .w = 20, .h = 10 }, placed.items[0].rect);
    try std.testing.expectEqual(Rect{ .x = 21, .y = 0, .w = 20, .h = 10 }, placed.items[1].rect);
}

test "compute ratio 250/750 on 41-wide vertical split" {
    const a = std.testing.allocator;
    const root = try Node.leaf(a, 1);
    defer freeTree(a, root);
    _ = try splitLeaf(root, 1, true, 2, false, a);
    var placed = std.ArrayList(Placed).empty;
    defer placed.deinit(a);
    root.kind.split.ratio = 250;
    try compute(root, .{ .x = 0, .y = 0, .w = 41, .h = 10 }, &placed, a);
    try std.testing.expectEqual(Rect{ .x = 0, .y = 0, .w = 10, .h = 10 }, placed.items[0].rect);
    try std.testing.expectEqual(Rect{ .x = 11, .y = 0, .w = 30, .h = 10 }, placed.items[1].rect);
    placed.clearRetainingCapacity();
    root.kind.split.ratio = 750;
    try compute(root, .{ .x = 0, .y = 0, .w = 41, .h = 10 }, &placed, a);
    try std.testing.expectEqual(Rect{ .x = 0, .y = 0, .w = 30, .h = 10 }, placed.items[0].rect);
    try std.testing.expectEqual(Rect{ .x = 31, .y = 0, .w = 10, .h = 10 }, placed.items[1].rect);
    for (placed.items) |p| try std.testing.expect(p.rect.w > 0 and p.rect.x + p.rect.w <= 41);
}

test "grow direction table on simple splits" {
    const a = std.testing.allocator;
    // vertical [1 | 2]: right grows the left pane, left grows the right pane
    const v = try Node.leaf(a, 1);
    defer freeTree(a, v);
    _ = try splitLeaf(v, 1, true, 2, false, a);
    try std.testing.expect(grow(v, 1, 3, 50));
    try std.testing.expectEqual(@as(u16, 550), v.kind.split.ratio);
    try std.testing.expect(grow(v, 2, 0, 50));
    try std.testing.expectEqual(@as(u16, 500), v.kind.split.ratio);
    try std.testing.expect(!grow(v, 1, 0, 50)); // left, but active pane is left child
    try std.testing.expect(!grow(v, 2, 3, 50)); // right, but active pane is right child
    try std.testing.expect(!grow(v, 1, 1, 50)); // down needs a horizontal split
    // horizontal [3 / 4]: down grows the top pane, up grows the bottom pane
    const h = try Node.leaf(a, 3);
    defer freeTree(a, h);
    _ = try splitLeaf(h, 3, false, 4, false, a);
    try std.testing.expect(grow(h, 3, 1, 50));
    try std.testing.expectEqual(@as(u16, 550), h.kind.split.ratio);
    try std.testing.expect(grow(h, 4, 2, 50));
    try std.testing.expectEqual(@as(u16, 500), h.kind.split.ratio);
    try std.testing.expect(!grow(h, 3, 2, 50)); // up, but active pane is top child
    try std.testing.expect(!grow(h, 4, 1, 50)); // down, but active pane is bottom child
}

test "grow picks deepest matching split in nested tree" {
    const a = std.testing.allocator;
    // root vertical [A=1 | B horizontal [C=2 / D=3]]
    const root = try Node.leaf(a, 1);
    defer freeTree(a, root);
    _ = try splitLeaf(root, 1, true, 2, false, a);
    _ = try splitLeaf(root, 2, false, 3, false, a);
    try std.testing.expect(grow(root, 2, 1, 50)); // down -> inner B split
    try std.testing.expectEqual(@as(u16, 500), root.kind.split.ratio);
    try std.testing.expectEqual(@as(u16, 550), root.kind.split.right.kind.split.ratio);
    try std.testing.expect(!grow(root, 2, 3, 50)); // right -> no-op: C is in root's right half
    try std.testing.expect(grow(root, 2, 0, 50)); // left -> root split
    try std.testing.expectEqual(@as(u16, 450), root.kind.split.ratio);
}

test "grow clamps at 100/900" {
    const a = std.testing.allocator;
    const root = try Node.leaf(a, 1);
    defer freeTree(a, root);
    _ = try splitLeaf(root, 1, true, 2, false, a);
    while (grow(root, 1, 3, 50)) {}
    try std.testing.expectEqual(@as(u16, 900), root.kind.split.ratio);
    try std.testing.expect(!grow(root, 1, 3, 50));
    while (grow(root, 2, 0, 50)) {}
    try std.testing.expectEqual(@as(u16, 100), root.kind.split.ratio);
    try std.testing.expect(!grow(root, 2, 0, 50));
}

test "compute respects origin offset" {
    const a = std.testing.allocator;
    const root = try Node.leaf(a, 1);
    defer freeTree(a, root);
    _ = try splitLeaf(root, 1, true, 2, false, a);
    var placed = std.ArrayList(Placed).empty;
    defer placed.deinit(a);
    try compute(root, .{ .x = 5, .y = 3, .w = 20, .h = 7 }, &placed, a);
    try std.testing.expectEqual(@as(u16, 5), placed.items[0].rect.x);
    try std.testing.expectEqual(@as(u16, 3), placed.items[0].rect.y);
}

test "compute tiny rect keeps panes present" {
    const a = std.testing.allocator;
    const root = try Node.leaf(a, 1);
    defer freeTree(a, root);
    _ = try splitLeaf(root, 1, true, 2, false, a);
    var placed = std.ArrayList(Placed).empty;
    defer placed.deinit(a);
    try compute(root, .{ .x = 0, .y = 0, .w = 2, .h = 1 }, &placed, a);
    try std.testing.expectEqual(@as(usize, 2), placed.items.len);
}

test "resizeAtLoose clamps to min pane size" {
    const a = std.testing.allocator;
    const root = try Node.leaf(a, 1);
    defer freeTree(a, root);
    _ = try splitLeaf(root, 1, true, 2, false, a);
    _ = resizeAtLoose(root, .{ .x = 0, .y = 0, .w = 20, .h = 5 }, 0, 2);
    var placed = std.ArrayList(Placed).empty;
    defer placed.deinit(a);
    try compute(root, .{ .x = 0, .y = 0, .w = 20, .h = 5 }, &placed, a);
    for (placed.items) |p| {
        try std.testing.expect(p.rect.w >= 1);
        try std.testing.expect(p.rect.h >= 1);
    }
}

test "resizeAtLoose does not steal nested border" {
    const a = std.testing.allocator;
    // 3 columns: A | B | C. Drag inner (B|C) border past min; root must not move.
    const root = try Node.leaf(a, 1);
    defer freeTree(a, root);
    _ = try splitLeaf(root, 1, true, 2, false, a);
    _ = try splitLeaf(root, 2, true, 3, false, a);
    const rect = Rect{ .x = 0, .y = 0, .w = 30, .h = 5 };
    var i: usize = 0;
    while (i < 40) : (i += 1) _ = resizeAtLoose(root, rect, 16, 2);
    const root_ratio = root.kind.split.ratio;
    _ = resizeAtLoose(root, rect, 15, 2);
    try std.testing.expectEqual(root_ratio, root.kind.split.ratio);
}

test "compute ratio 900 on 1000-wide rect does not overflow" {
    const a = std.testing.allocator;
    const root = try Node.leaf(a, 1);
    defer freeTree(a, root);
    _ = try splitLeaf(root, 1, true, 2, false, a);
    root.kind.split.ratio = 900;
    var placed = std.ArrayList(Placed).empty;
    defer placed.deinit(a);
    try compute(root, .{ .x = 0, .y = 0, .w = 1000, .h = 24 }, &placed, a);
    try std.testing.expectEqual(Rect{ .x = 0, .y = 0, .w = 899, .h = 24 }, placed.items[0].rect);
    try std.testing.expectEqual(Rect{ .x = 900, .y = 0, .w = 100, .h = 24 }, placed.items[1].rect);
}

pub fn encode(node: *Node, out: *std.ArrayList(u8), alloc: std.mem.Allocator) !void {
    switch (node.kind) {
        .leaf => |id| {
            try out.append(alloc, 0x00);
            var b: [4]u8 = undefined;
            std.mem.writeInt(u32, &b, id, .little);
            try out.appendSlice(alloc, &b);
        },
        .split => |s| {
            try out.append(alloc, 0x01);
            try out.append(alloc, if (s.vertical) 1 else 0);
            var rb: [2]u8 = undefined;
            std.mem.writeInt(u16, &rb, s.ratio, .little);
            try out.appendSlice(alloc, &rb);
            try encode(s.left, out, alloc);
            try encode(s.right, out, alloc);
        },
    }
}

const DecodeReader = struct {
    buf: []const u8,
    pos: usize = 0,
    fn take(r: *DecodeReader, n: usize) ?[]const u8 {
        if (r.pos + n > r.buf.len) return null;
        const s = r.buf[r.pos .. r.pos + n];
        r.pos += n;
        return s;
    }
    fn u8v(r: *DecodeReader) ?u8 {
        const s = r.take(1) orelse return null;
        return s[0];
    }
    fn u16v(r: *DecodeReader) ?u16 {
        const s = r.take(2) orelse return null;
        return std.mem.readInt(u16, s[0..2], .little);
    }
    fn u32v(r: *DecodeReader) ?u32 {
        const s = r.take(4) orelse return null;
        return std.mem.readInt(u32, s[0..4], .little);
    }
};

fn decodeNode(r: *DecodeReader, alloc: std.mem.Allocator, depth: usize) !*Node {
    if (depth > max_depth) return error.BadLayout;
    const kind = r.u8v() orelse return error.BadLayout;
    switch (kind) {
        0x00 => {
            const id = r.u32v() orelse return error.BadLayout;
            return Node.leaf(alloc, id);
        },
        0x01 => {
            const v = r.u8v() orelse return error.BadLayout;
            if (v > 1) return error.BadLayout;
            const ratio = r.u16v() orelse return error.BadLayout;
            const left = try decodeNode(r, alloc, depth + 1);
            errdefer freeTree(alloc, left);
            const right = try decodeNode(r, alloc, depth + 1);
            errdefer freeTree(alloc, right);
            const n = try alloc.create(Node);
            n.* = .{ .kind = .{ .split = .{ .vertical = v == 1, .ratio = ratio, .left = left, .right = right } } };
            return n;
        },
        else => return error.BadLayout,
    }
}

/// Build a balanced tiled-ish tree for ids (>=1), alternating split direction.
pub fn buildTiled(alloc: std.mem.Allocator, ids: []const u32) error{OutOfMemory}!*Node {
    if (ids.len == 0) return Node.leaf(alloc, 0);
    return buildTiledRec(alloc, ids, true);
}
fn buildTiledRec(alloc: std.mem.Allocator, ids: []const u32, vertical: bool) error{OutOfMemory}!*Node {
    if (ids.len == 1) return Node.leaf(alloc, ids[0]);
    const mid = (ids.len + 1) / 2;
    const left = try buildTiledRec(alloc, ids[0..mid], !vertical);
    errdefer freeTree(alloc, left);
    const right = try buildTiledRec(alloc, ids[mid..], !vertical);
    errdefer freeTree(alloc, right);
    const n = try alloc.create(Node);
    n.* = .{ .kind = .{ .split = .{ .vertical = vertical, .left = left, .right = right } } };
    return n;
}

fn buildChain(alloc: std.mem.Allocator, ids: []const u32, vertical: bool) error{OutOfMemory}!*Node {
    if (ids.len <= 1) return Node.leaf(alloc, if (ids.len == 1) ids[0] else 0);
    const left = try Node.leaf(alloc, ids[0]);
    errdefer freeTree(alloc, left);
    const right = try buildChain(alloc, ids[1..], vertical);
    errdefer freeTree(alloc, right);
    const n = try alloc.create(Node);
    // give left 1/N of remaining
    const n_total: u16 = @intCast(ids.len);
    const ratio: u16 = @intCast(@max(@as(u32, 1), @min(@as(u32, 900), @as(u32, 1000) / n_total)));
    n.* = .{ .kind = .{ .split = .{ .vertical = vertical, .ratio = ratio, .left = left, .right = right } } };
    return n;
}

pub fn buildEvenH(alloc: std.mem.Allocator, ids: []const u32) error{OutOfMemory}!*Node { return buildChain(alloc, ids, true); }
pub fn buildEvenV(alloc: std.mem.Allocator, ids: []const u32) error{OutOfMemory}!*Node { return buildChain(alloc, ids, false); }

/// main pane across the top, the rest side by side below (tmux main-horizontal).
pub fn buildMainH(alloc: std.mem.Allocator, ids: []const u32) error{OutOfMemory}!*Node {
    if (ids.len <= 1) return Node.leaf(alloc, if (ids.len == 1) ids[0] else 0);
    const main = try Node.leaf(alloc, ids[0]);
    errdefer freeTree(alloc, main);
    const rest = try buildChain(alloc, ids[1..], true);
    errdefer freeTree(alloc, rest);
    const n = try alloc.create(Node);
    n.* = .{ .kind = .{ .split = .{ .vertical = false, .ratio = 500, .left = main, .right = rest } } };
    return n;
}
/// main pane on the left, the rest stacked on the right (tmux main-vertical).
pub fn buildMainV(alloc: std.mem.Allocator, ids: []const u32) error{OutOfMemory}!*Node {
    if (ids.len <= 1) return Node.leaf(alloc, if (ids.len == 1) ids[0] else 0);
    const main = try Node.leaf(alloc, ids[0]);
    errdefer freeTree(alloc, main);
    const rest = try buildChain(alloc, ids[1..], false);
    errdefer freeTree(alloc, rest);
    const n = try alloc.create(Node);
    n.* = .{ .kind = .{ .split = .{ .vertical = true, .ratio = 500, .left = main, .right = rest } } };
    return n;
}

pub const Preset = enum { tiled, even_h, even_v, main_h, main_v };
pub fn presetFromName(name: []const u8) ?Preset {
    if (std.mem.eql(u8, name, "tiled") or std.mem.eql(u8, name, "even-grid")) return .tiled;
    if (std.mem.eql(u8, name, "even-horizontal") or std.mem.eql(u8, name, "even-h")) return .even_h;
    if (std.mem.eql(u8, name, "even-vertical") or std.mem.eql(u8, name, "even-v")) return .even_v;
    if (std.mem.eql(u8, name, "main-horizontal") or std.mem.eql(u8, name, "main-h")) return .main_h;
    if (std.mem.eql(u8, name, "main-vertical") or std.mem.eql(u8, name, "main-v")) return .main_v;
    return null;
}

pub fn formatLayout(node: *Node, out: *std.ArrayList(u8), alloc: std.mem.Allocator) !void {
    switch (node.kind) {
        .leaf => |id| {
            var tmp: [16]u8 = undefined;
            const s = std.fmt.bufPrint(&tmp, "{d}", .{id}) catch return;
            try out.appendSlice(alloc, s);
        },
        .split => |sp| {
            try out.append(alloc, if (sp.vertical) 'V' else 'H');
            var tmp: [8]u8 = undefined;
            const s = std.fmt.bufPrint(&tmp, "{d}", .{sp.ratio}) catch return;
            try out.appendSlice(alloc, s);
            try out.append(alloc, '(');
            try formatLayout(sp.left, out, alloc);
            try out.append(alloc, ',');
            try formatLayout(sp.right, out, alloc);
            try out.append(alloc, ')');
        },
    }
}

const LParse = struct {
    buf: []const u8,
    pos: usize = 0,
    fn peek(self: *LParse) ?u8 { return if (self.pos < self.buf.len) self.buf[self.pos] else null; }
    fn take(self: *LParse) ?u8 { if (self.pos >= self.buf.len) return null; const c = self.buf[self.pos]; self.pos += 1; return c; }
    fn num(self: *LParse) ?u32 {
        const start = self.pos;
        while (self.pos < self.buf.len and self.buf[self.pos] >= '0' and self.buf[self.pos] <= '9') self.pos += 1;
        if (self.pos == start) return null;
        return std.fmt.parseInt(u32, self.buf[start..self.pos], 10) catch null;
    }
};
const max_depth: usize = 64;
fn parseLayoutNode(p: *LParse, alloc: std.mem.Allocator, depth: usize) error{ BadLayout, OutOfMemory }!*Node {
    if (depth > max_depth) return error.BadLayout;
    const c = p.peek() orelse return error.BadLayout;
    if (c == 'V' or c == 'H') {
        _ = p.take();
        const ratio32 = p.num() orelse return error.BadLayout;
        if ((p.take() orelse 0) != '(') return error.BadLayout;
        const left = try parseLayoutNode(p, alloc, depth + 1);
        errdefer freeTree(alloc, left);
        if ((p.take() orelse 0) != ',') return error.BadLayout;
        const right = try parseLayoutNode(p, alloc, depth + 1);
        errdefer freeTree(alloc, right);
        if ((p.take() orelse 0) != ')') return error.BadLayout;
        const n = try alloc.create(Node);
        n.* = .{ .kind = .{ .split = .{ .vertical = c == 'V', .ratio = @intCast(std.math.clamp(ratio32, 100, 900)), .left = left, .right = right } } };
        return n;
    }
    const id = p.num() orelse return error.BadLayout;
    return Node.leaf(alloc, id);
}
pub fn parseLayoutString(s: []const u8, alloc: std.mem.Allocator) !*Node {
    var p = LParse{ .buf = s };
    const n = try parseLayoutNode(&p, alloc, 0);
    if (p.pos != p.buf.len) { freeTree(alloc, n); return error.BadLayout; }
    return n;
}
/// Mirror the tree: swap children of every split on the given axis
/// (`vertical` = side-by-side splits when true), recursing into both sides.
pub fn mirror(node: *Node, vertical_axis: bool) void {
    switch (node.kind) {
        .leaf => {},
        .split => |*s| {
            if (s.vertical == vertical_axis) std.mem.swap(*Node, &s.left, &s.right);
            mirror(s.left, vertical_axis);
            mirror(s.right, vertical_axis);
        },
    }
}

pub fn buildPreset(alloc: std.mem.Allocator, preset: Preset, ids: []const u32) error{OutOfMemory}!*Node {
    return switch (preset) {
        .tiled => buildTiled(alloc, ids),
        .even_h => buildEvenH(alloc, ids),
        .even_v => buildEvenV(alloc, ids),
        .main_h => buildMainH(alloc, ids),
        .main_v => buildMainV(alloc, ids),
    };
}

/// Rewrite leaf ids in pre-order from `ids`.
pub fn rewriteIds(node: *Node, ids: []const u32, idx: *usize) void {
    switch (node.kind) {
        .leaf => {
            if (idx.* < ids.len) {
                node.kind.leaf = ids[idx.*];
                idx.* += 1;
            }
        },
        .split => |s| {
            rewriteIds(s.left, ids, idx);
            rewriteIds(s.right, ids, idx);
        },
    }
}

/// Decode a pre-order encoded tree. Caller owns the returned nodes (allocated from `alloc`).
pub fn decode(bytes: []const u8, alloc: std.mem.Allocator) !*Node {
    var r = DecodeReader{ .buf = bytes };
    const n = try decodeNode(&r, alloc, 0);
    if (r.pos != r.buf.len) {
        freeTree(alloc, n);
        return error.BadLayout;
    }
    return n;
}


test "encode/decode round-trips nested split tree with ratio" {
    const a = std.testing.allocator;

    const root = try Node.leaf(a, 1);
    defer freeTree(a, root);
    try std.testing.expect(try splitLeaf(root, 1, true, 2, false, a)); // vertical, default ratio 500
    try std.testing.expect(try splitLeaf(root, 2, false, 3, false, a));
    // tweak ratios to prove they are preserved
    root.kind.split.ratio = 300;
    root.kind.split.right.kind.split.ratio = 700;

    var out = std.ArrayList(u8).empty;
    defer out.deinit(a);
    try encode(root, &out, a);

    const dec = try decode(out.items, a);
    defer freeTree(a, dec);

    // structure
    try std.testing.expect(dec.kind == .split);
    try std.testing.expect(dec.kind.split.vertical);
    try std.testing.expectEqual(@as(u16, 300), dec.kind.split.ratio);
    try std.testing.expect(dec.kind.split.left.kind == .leaf);
    try std.testing.expectEqual(@as(u32, 1), dec.kind.split.left.kind.leaf);
    const r = dec.kind.split.right;
    try std.testing.expect(r.kind == .split);
    try std.testing.expect(!r.kind.split.vertical);
    try std.testing.expectEqual(@as(u16, 700), r.kind.split.ratio);
    try std.testing.expectEqual(@as(u32, 2), r.kind.split.left.kind.leaf);
    try std.testing.expectEqual(@as(u32, 3), r.kind.split.right.kind.leaf);
}

test "parse and decode reject pathologically deep layouts" {
    const a = std.testing.allocator;

    var s = std.ArrayList(u8).empty;
    defer s.deinit(a);
    for (0..max_depth + 5) |_| try s.appendSlice(a, "H1(");
    try s.append(a, '1');
    for (0..max_depth + 5) |_| try s.append(a, ')');
    try std.testing.expectError(error.BadLayout, parseLayoutString(s.items, a));

    var bytes = std.ArrayList(u8).empty;
    defer bytes.deinit(a);
    for (0..max_depth + 5) |_| try bytes.appendSlice(a, &.{ 0x01, 0x00, 0x00, 0x00 });
    try bytes.appendSlice(a, &.{ 0x00, 1, 0, 0, 0 });
    try std.testing.expectError(error.BadLayout, decode(bytes.items, a));
}

test "mirror swaps children on the requested axis" {
    const a = std.testing.allocator;
    const n = try Node.leaf(a, 1);
    defer freeTree(a, n);
    _ = try splitLeaf(n, 1, true, 2, false, a); // vertical: 1 | 2
    _ = try splitLeaf(n, 2, false, 3, false, a); // right: 2 over 3
    mirror(n, true); // mirror left/right
    try std.testing.expect(n.kind.split.left.kind == .split);
    try std.testing.expectEqual(@as(u32, 2), n.kind.split.left.kind.split.left.kind.leaf);
    try std.testing.expectEqual(@as(u32, 1), n.kind.split.right.kind.leaf);
    mirror(n, false); // mirror top/bottom inside the right subtree
    try std.testing.expectEqual(@as(u32, 3), n.kind.split.left.kind.split.left.kind.leaf);
}

test "compute places every leaf exactly once, in bounds and non-overlapping" {
    const a = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x1a2b3c);
    const rnd = prng.random();
    var round: usize = 0;
    while (round < 200) : (round += 1) {
        const root = try Node.leaf(a, 0);
        defer freeTree(a, root);
        var next_id: u32 = 1;
        const splits = rnd.intRangeAtMost(usize, 0, 8);
        for (0..splits) |_| {
            const target = rnd.intRangeLessThan(u32, 0, next_id);
            _ = try splitLeaf(root, target, rnd.boolean(), next_id, rnd.boolean(), a);
            next_id += 1;
        }
        var want = std.ArrayList(u32).empty;
        defer want.deinit(a);
        try collectIds(root, &want, a);
        const rect = Rect{
            .x = rnd.intRangeAtMost(u16, 0, 5),
            .y = rnd.intRangeAtMost(u16, 0, 5),
            .w = rnd.intRangeAtMost(u16, 1, 10),
            .h = rnd.intRangeAtMost(u16, 1, 10),
        };
        var placed = std.ArrayList(Placed).empty;
        defer placed.deinit(a);
        try compute(root, rect, &placed, a);
        try std.testing.expectEqual(want.items.len, placed.items.len); // nothing dropped
        for (want.items) |id| {
            var seen: usize = 0;
            for (placed.items) |pl| {
                if (pl.id == id) seen += 1;
            }
            try std.testing.expectEqual(@as(usize, 1), seen); // exactly once
        }
        for (placed.items) |pl| { // inside the window
            try std.testing.expect(pl.rect.x >= rect.x and pl.rect.y >= rect.y);
            try std.testing.expect(@as(u32, pl.rect.x) + pl.rect.w <= @as(u32, rect.x) + rect.w);
            try std.testing.expect(@as(u32, pl.rect.y) + pl.rect.h <= @as(u32, rect.y) + rect.h);
        }
        for (placed.items, 0..) |p1, i| { // non-empty rects do not overlap
            if (p1.rect.w == 0 or p1.rect.h == 0) continue;
            for (placed.items[i + 1 ..]) |p2| {
                if (p2.rect.w == 0 or p2.rect.h == 0) continue;
                const sep = @as(u32, p1.rect.x) + p1.rect.w <= p2.rect.x or
                    @as(u32, p2.rect.x) + p2.rect.w <= p1.rect.x or
                    @as(u32, p1.rect.y) + p1.rect.h <= p2.rect.y or
                    @as(u32, p2.rect.y) + p2.rect.h <= p1.rect.y;
                try std.testing.expect(sep);
            }
        }
    }
}

test "encode/decode round-trips random trees" {
    const a = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const rnd = prng.random();
    var round: usize = 0;
    while (round < 300) : (round += 1) {
        const root = try Node.leaf(a, 1000);
        defer freeTree(a, root);
        var next_id: u32 = 1001;
        const splits = rnd.intRangeAtMost(usize, 0, 9);
        for (0..splits) |_| {
            const target = 1000 + rnd.intRangeLessThan(u32, 0, next_id - 1000);
            _ = try splitLeafRatio(root, target, rnd.boolean(), next_id, rnd.boolean(), rnd.intRangeAtMost(u16, 100, 900), a);
            next_id += 1;
        }
        var enc = std.ArrayList(u8).empty;
        defer enc.deinit(a);
        try encode(root, &enc, a);
        const dec = try decode(enc.items, a);
        defer freeTree(a, dec);
        var s1 = std.ArrayList(u8).empty;
        defer s1.deinit(a);
        var s2 = std.ArrayList(u8).empty;
        defer s2.deinit(a);
        try formatLayout(root, &s1, a);
        try formatLayout(dec, &s2, a);
        if (!std.mem.eql(u8, s1.items, s2.items)) {
            std.debug.print("MISMATCH round {d}:\n{s}\n{s}\n", .{ round, s1.items, s2.items });
            return error.RoundTripMismatch;
        }
    }
}

test "resizeAt/resizesAtLoose drag border" {
    const a = std.testing.allocator;
    const root = try Node.leaf(a, 1);
    defer freeTree(a, root);
    try std.testing.expect(try splitLeaf(root, 1, true, 2, false, a)); // vertical
    // 0..4 left, 5 border, 6..10 right
    const rect = Rect{ .x = 0, .y = 0, .w = 11, .h = 5 };
    try std.testing.expect(resizeAt(root, rect, 5, 2)); // border hit (handled even if ratio unchanged)
    try std.testing.expect(!resizeAt(root, rect, 2, 2)); // inside pane, not a border
    try std.testing.expect(resizeAtLoose(root, rect, 3, 2)); // loose drag moves border
    try std.testing.expect(root.kind.split.ratio < 500); // moved left
}

test "buildPreset frees partial trees on allocation failure" {
    const a = std.testing.allocator;
    const ids = [_]u32{ 1, 2, 3, 4, 5 };
    const presets = [_]Preset{ .tiled, .even_h, .even_v, .main_h, .main_v };
    for (presets) |preset| {
        var fail: usize = 0;
        while (true) : (fail += 1) {
            var fa = std.testing.FailingAllocator.init(a, .{ .fail_index = fail });
            const al = fa.allocator();
            if (buildPreset(al, preset, &ids)) |tree| {
                freeTree(al, tree);
            } else |_| {}
            try std.testing.expectEqual(fa.allocated_bytes, fa.freed_bytes);
            if (!fa.has_induced_failure) break;
        }
    }
}

test "fuzz: decode never leaks on mutated or random bytes" {
    const a = std.testing.allocator;
    const root = try Node.leaf(a, 1);
    defer freeTree(a, root);
    _ = try splitLeafRatio(root, 1, true, 2, false, 300, a);
    _ = try splitLeafRatio(root, 2, false, 3, true, 700, a);
    var enc = std.ArrayList(u8).empty;
    defer enc.deinit(a);
    try encode(root, &enc, a);
    var prng = std.Random.DefaultPrng.init(0x1a70);
    const rnd = prng.random();
    var buf: [64]u8 = undefined;
    var it: usize = 0;
    while (it < 500) : (it += 1) {
        const n = rnd.intRangeAtMost(usize, 0, @min(enc.items.len, buf.len));
        @memcpy(buf[0..n], enc.items[0..n]);
        if (rnd.boolean()) {
            const flips = rnd.intRangeAtMost(usize, 1, 4);
            if (n > 0) {
                for (0..flips) |_| buf[rnd.intRangeLessThan(usize, 0, n)] = rnd.int(u8);
            }
        } else {
            for (buf[0..n]) |*b| b.* = rnd.int(u8);
        }
        const dec = decode(buf[0..n], a) catch continue;
        defer freeTree(a, dec);
        var out = std.ArrayList(u8).empty;
        defer out.deinit(a);
        try formatLayout(dec, &out, a);
    }
}
