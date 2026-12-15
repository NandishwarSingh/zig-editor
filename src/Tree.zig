const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const Tree = @This();

pub const max_entries_per_dir: usize = 5000;

pub const Node = struct {
    name: []const u8,
    parent: ?u32,
    depth: u16,
    is_dir: bool,
    expanded: bool = false,
    loaded: bool = false,
    mtime: i96 = 0,
    children: std.ArrayList(u32) = .empty,
};

gpa: Allocator,
root: []const u8,
nodes: std.ArrayList(Node) = .empty,
rows: std.ArrayList(u32) = .empty,
sel: usize = 0,
top: usize = 0,

const hidden = [_][]const u8{ ".git", ".DS_Store", ".zig-cache" };

pub fn init(gpa: Allocator, io: Io, root: []const u8) !Tree {
    const owned = try gpa.dupe(u8, root);
    var t: Tree = .{ .gpa = gpa, .root = owned };
    errdefer t.deinit();
    try t.nodes.append(gpa, .{ .name = "", .parent = null, .depth = 0, .is_dir = true, .expanded = true });
    try t.load(io, 0);
    try t.rebuild();
    return t;
}

pub fn deinit(t: *Tree) void {
    t.freeNodes();
    t.nodes.deinit(t.gpa);
    t.rows.deinit(t.gpa);
    t.gpa.free(t.root);
}

fn freeNodes(t: *Tree) void {
    for (t.nodes.items) |*n| {
        if (n.name.len > 0) t.gpa.free(n.name);
        n.children.deinit(t.gpa);
    }
    t.nodes.clearRetainingCapacity();
}

pub fn rootName(t: *const Tree) []const u8 {
    return std.fs.path.basename(t.root);
}

pub fn relPath(t: *const Tree, idx: u32, out: *std.ArrayList(u8)) Allocator.Error!void {
    out.clearRetainingCapacity();
    var chain: [256]u32 = undefined;
    var n: usize = 0;
    var cur: ?u32 = idx;
    while (cur) |i| : (cur = t.nodes.items[i].parent) {
        if (i == 0 or n == chain.len) break;
        chain[n] = i;
        n += 1;
    }
    while (n > 0) {
        n -= 1;
        if (out.items.len > 0) try out.append(t.gpa, '/');
        try out.appendSlice(t.gpa, t.nodes.items[chain[n]].name);
    }
}

pub fn absPath(t: *const Tree, idx: u32, out: *std.ArrayList(u8)) Allocator.Error!void {
    try t.relPath(idx, out);
    try out.insertSlice(t.gpa, 0, t.root);
    if (out.items.len > t.root.len) try out.insert(t.gpa, t.root.len, '/');
}

const Entry = struct { name: []const u8, is_dir: bool };

fn lessThan(_: void, a: Entry, b: Entry) bool {
    if (a.is_dir != b.is_dir) return a.is_dir;
    return std.ascii.lessThanIgnoreCase(a.name, b.name);
}

fn isHidden(name: []const u8) bool {
    for (hidden) |h| {
        if (std.mem.eql(u8, name, h)) return true;
    }
    return false;
}

fn load(t: *Tree, io: Io, idx: u32) !void {
    var path: std.ArrayList(u8) = .empty;
    defer path.deinit(t.gpa);
    try t.absPath(idx, &path);

    var entries: std.ArrayList(Entry) = .empty;
    defer {
        for (entries.items) |e| t.gpa.free(e.name);
        entries.deinit(t.gpa);
    }

    const cwd = Io.Dir.cwd();
    if (cwd.statFile(io, path.items, .{})) |st| {
        t.nodes.items[idx].mtime = st.mtime.nanoseconds;
    } else |_| {}

    var dir = cwd.openDir(io, path.items, .{ .iterate = true }) catch |err| {
        std.log.warn("tree: {s}: {t}", .{ path.items, err });
        t.nodes.items[idx].loaded = true;
        return;
    };
    defer dir.close(io);
    var it = dir.iterate();
    while (true) {
        const e = (it.next(io) catch |err| {
            std.log.warn("tree: listing {s} stopped: {t}", .{ path.items, err });
            break;
        }) orelse break;
        if (entries.items.len >= max_entries_per_dir) break;
        if (isHidden(e.name)) continue;
        const is_dir = switch (e.kind) {
            .directory => true,
            .sym_link => blk: {
                const st = dir.statFile(io, e.name, .{}) catch break :blk false;
                break :blk st.kind == .directory;
            },
            else => false,
        };
        const name = try t.gpa.dupe(u8, e.name);
        entries.append(t.gpa, .{ .name = name, .is_dir = is_dir }) catch |err| {
            t.gpa.free(name);
            return err;
        };
    }
    std.mem.sort(Entry, entries.items, {}, lessThan);

    try t.nodes.ensureUnusedCapacity(t.gpa, entries.items.len);
    try t.nodes.items[idx].children.ensureTotalCapacity(t.gpa, entries.items.len);
    const depth = t.nodes.items[idx].depth + 1;
    for (entries.items) |*e| {
        const child: u32 = @intCast(t.nodes.items.len);
        t.nodes.appendAssumeCapacity(.{ .name = e.name, .parent = idx, .depth = depth, .is_dir = e.is_dir });
        t.nodes.items[idx].children.appendAssumeCapacity(child);
        e.name = "";
    }
    t.nodes.items[idx].loaded = true;
}

pub fn rebuild(t: *Tree) Allocator.Error!void {
    t.rows.clearRetainingCapacity();
    try t.addRows(0);
    if (t.sel >= t.rows.items.len) t.sel = t.rows.items.len -| 1;
}

fn addRows(t: *Tree, idx: u32) Allocator.Error!void {
    for (t.nodes.items[idx].children.items) |child| {
        try t.rows.append(t.gpa, child);
        const n = t.nodes.items[child];
        if (n.is_dir and n.expanded) try t.addRows(child);
    }
}

pub fn selected(t: *const Tree) ?u32 {
    if (t.rows.items.len == 0) return null;
    return t.rows.items[t.sel];
}

pub fn moveSel(t: *Tree, delta: isize) void {
    if (t.rows.items.len == 0) return;
    const last: isize = @intCast(t.rows.items.len - 1);
    const cur: isize = @intCast(t.sel);
    t.sel = @intCast(std.math.clamp(cur + delta, 0, last));
}

pub fn setExpanded(t: *Tree, io: Io, idx: u32, on: bool) !void {
    if (!t.nodes.items[idx].is_dir) return;
    if (on and !t.nodes.items[idx].loaded) try t.load(io, idx);
    t.nodes.items[idx].expanded = on;
    try t.rebuild();
}

pub fn toggle(t: *Tree, io: Io, idx: u32) !void {
    try t.setExpanded(io, idx, !t.nodes.items[idx].expanded);
}

pub fn collapseOrParent(t: *Tree, io: Io) !void {
    const idx = t.selected() orelse return;
    const n = t.nodes.items[idx];
    if (n.is_dir and n.expanded) return t.setExpanded(io, idx, false);
    const parent = n.parent orelse return;
    if (parent == 0) return;
    t.selectNode(parent);
}

pub fn selectNode(t: *Tree, idx: u32) void {
    for (t.rows.items, 0..) |r, i| {
        if (r == idx) {
            t.sel = i;
            return;
        }
    }
}

fn findChild(t: *const Tree, parent: u32, name: []const u8) ?u32 {
    for (t.nodes.items[parent].children.items) |c| {
        if (std.mem.eql(u8, t.nodes.items[c].name, name)) return c;
    }
    return null;
}

pub fn reveal(t: *Tree, io: Io, rel: []const u8, expand_last: bool) !?u32 {
    var cur: u32 = 0;
    var parts = std.mem.tokenizeScalar(u8, rel, '/');
    while (parts.next()) |part| {
        if (!t.nodes.items[cur].loaded) try t.load(io, cur);
        const child = t.findChild(cur, part) orelse return null;
        const last = parts.peek() == null;
        if (t.nodes.items[child].is_dir and (!last or expand_last)) {
            if (!t.nodes.items[child].loaded) try t.load(io, child);
            t.nodes.items[child].expanded = true;
        }
        cur = child;
    }
    try t.rebuild();
    if (cur != 0) t.selectNode(cur);
    return cur;
}

pub fn relOfAbs(t: *const Tree, abs: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, abs, t.root)) return null;
    if (abs.len == t.root.len) return "";
    if (abs[t.root.len] != '/') return null;
    return abs[t.root.len + 1 ..];
}

pub fn expandedPaths(t: *const Tree, gpa: Allocator) ![][]u8 {
    var list: std.ArrayList([]u8) = .empty;
    errdefer {
        for (list.items) |p| gpa.free(p);
        list.deinit(gpa);
    }
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(t.gpa);
    for (t.nodes.items, 0..) |n, i| {
        if (i == 0 or !n.is_dir or !n.expanded) continue;
        if (!t.isVisibleDir(@intCast(i))) continue;
        try t.relPath(@intCast(i), &buf);
        const copy = try gpa.dupe(u8, buf.items);
        list.append(gpa, copy) catch |err| {
            gpa.free(copy);
            return err;
        };
    }
    return list.toOwnedSlice(gpa);
}

fn isVisibleDir(t: *const Tree, idx: u32) bool {
    var cur = t.nodes.items[idx].parent;
    while (cur) |p| : (cur = t.nodes.items[p].parent) {
        if (!t.nodes.items[p].expanded) return false;
    }
    return true;
}

pub fn changedOnDisk(t: *const Tree, io: Io) bool {
    var path: std.ArrayList(u8) = .empty;
    defer path.deinit(t.gpa);
    for (t.nodes.items, 0..) |n, i| {
        if (!n.is_dir or !n.loaded) continue;
        if (i != 0 and !(n.expanded and t.isVisibleDir(@intCast(i)))) continue;
        t.absPath(@intCast(i), &path) catch return false;
        const st = Io.Dir.cwd().statFile(io, path.items, .{}) catch return true;
        if (st.mtime.nanoseconds != n.mtime) return true;
    }
    return false;
}

pub fn reload(t: *Tree, io: Io) !void {
    const open = try t.expandedPaths(t.gpa);
    defer {
        for (open) |p| t.gpa.free(p);
        t.gpa.free(open);
    }
    var sel_path: std.ArrayList(u8) = .empty;
    defer sel_path.deinit(t.gpa);
    if (t.selected()) |s| try t.relPath(s, &sel_path);
    const old_sel = t.sel;
    const old_top = t.top;

    t.freeNodes();
    t.rows.clearRetainingCapacity();
    t.nodes.appendAssumeCapacity(.{ .name = "", .parent = null, .depth = 0, .is_dir = true, .expanded = true });
    try t.load(io, 0);
    for (open) |p| _ = try t.reveal(io, p, true);
    try t.rebuild();
    t.sel = @min(old_sel, t.rows.items.len -| 1);
    t.top = old_top;
    if (sel_path.items.len > 0) {
        if (try t.findRel(sel_path.items)) |idx| t.selectNode(idx);
    }
}

fn findRel(t: *const Tree, rel: []const u8) !?u32 {
    var cur: u32 = 0;
    var parts = std.mem.tokenizeScalar(u8, rel, '/');
    while (parts.next()) |part| {
        cur = t.findChild(cur, part) orelse return null;
    }
    return cur;
}

const testing = std.testing;

test "tree lists dirs first, hides .git, expands and reveals" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src/ui");
    try tmp.dir.createDirPath(io, ".git");
    try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "A.md", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/ui/view.zig", .data = "" });

    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);

    var t = try Tree.init(gpa, io, buf[0..n]);
    defer t.deinit();
    try testing.expectEqual(@as(usize, 3), t.rows.items.len);
    try testing.expectEqualStrings("src", t.nodes.items[t.rows.items[0]].name);
    try testing.expectEqualStrings("A.md", t.nodes.items[t.rows.items[1]].name);
    try testing.expectEqualStrings("b.txt", t.nodes.items[t.rows.items[2]].name);

    const idx = (try t.reveal(io, "src/ui/view.zig", false)).?;
    try testing.expectEqual(@as(usize, 5), t.rows.items.len);
    try testing.expectEqual(idx, t.selected().?);
    var p: std.ArrayList(u8) = .empty;
    defer p.deinit(gpa);
    try t.relPath(idx, &p);
    try testing.expectEqualStrings("src/ui/view.zig", p.items);

    try t.collapseOrParent(io);
    try testing.expectEqualStrings("ui", t.nodes.items[t.selected().?].name);
    try t.collapseOrParent(io);
    try testing.expectEqual(@as(usize, 4), t.rows.items.len);

    try testing.expect(!t.changedOnDisk(io));
    try tmp.dir.writeFile(io, .{ .sub_path = "src/new.zig", .data = "" });
    try testing.expect(t.changedOnDisk(io));
    try t.reload(io);
    try testing.expectEqual(@as(usize, 5), t.rows.items.len);
    try testing.expectEqualStrings("ui", t.nodes.items[t.selected().?].name);
}
