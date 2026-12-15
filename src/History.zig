const History = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Buffer = @import("Buffer.zig");

pub const Kind = enum { typing, delete_back, delete_forward, other };

pub const Edit = struct {
    pos: usize,
    removed: []u8,
    inserted: []u8,

    fn deinit(e: Edit, gpa: Allocator) void {
        gpa.free(e.removed);
        gpa.free(e.inserted);
    }
};

pub const Group = struct {
    id: u64,
    edits: std.ArrayList(Edit) = .empty,
    cursor_before: usize,
    cursor_after: usize,
    kind: Kind,
    sealed: bool = false,
    last_ms: i64,

    fn deinit(g: *Group, gpa: Allocator) void {
        for (g.edits.items) |e| e.deinit(gpa);
        g.edits.deinit(gpa);
    }
};

undo_stack: std.ArrayList(Group) = .empty,
redo_stack: std.ArrayList(Group) = .empty,
next_id: u64 = 1,
saved_id: u64 = 0,

const merge_window_ms: i64 = 1000;

pub fn deinit(h: *History, gpa: Allocator) void {
    for (h.undo_stack.items) |*g| g.deinit(gpa);
    for (h.redo_stack.items) |*g| g.deinit(gpa);
    h.undo_stack.deinit(gpa);
    h.redo_stack.deinit(gpa);
    h.* = undefined;
}

pub fn currentId(h: *const History) u64 {
    return if (h.undo_stack.items.len == 0) 0 else h.undo_stack.items[h.undo_stack.items.len - 1].id;
}

pub fn markSaved(h: *History) void {
    h.saved_id = h.currentId();
    h.seal();
}

pub fn isModified(h: *const History) bool {
    return h.currentId() != h.saved_id;
}

pub fn seal(h: *History) void {
    if (h.undo_stack.items.len > 0) h.undo_stack.items[h.undo_stack.items.len - 1].sealed = true;
}

pub fn canUndo(h: *const History) bool {
    return h.undo_stack.items.len > 0;
}

pub fn canRedo(h: *const History) bool {
    return h.redo_stack.items.len > 0;
}

pub fn replace(
    h: *History,
    gpa: Allocator,
    buf: *Buffer,
    pos: usize,
    remove_len: usize,
    text: []const u8,
    kind: Kind,
    cursor_before: usize,
    cursor_after: usize,
    now_ms: i64,
) Allocator.Error!void {
    if (remove_len == 0 and text.len == 0) return;

    const removed = try gpa.alloc(u8, remove_len);
    errdefer gpa.free(removed);
    buf.copyRange(pos, pos + remove_len, removed);
    const inserted = try gpa.dupe(u8, text);
    errdefer gpa.free(inserted);

    try h.undo_stack.ensureUnusedCapacity(gpa, 1);
    var edits: std.ArrayList(Edit) = .empty;
    try edits.ensureTotalCapacity(gpa, 1);
    errdefer edits.deinit(gpa);
    try buf.insert(gpa, pos + remove_len, text);
    buf.delete(pos, remove_len);

    if (h.tryMerge(gpa, pos, removed, inserted, kind, cursor_after, now_ms)) {
        gpa.free(removed);
        gpa.free(inserted);
        edits.deinit(gpa);
    } else {
        edits.appendAssumeCapacity(.{ .pos = pos, .removed = removed, .inserted = inserted });
        h.undo_stack.appendAssumeCapacity(.{
            .id = h.next_id,
            .edits = edits,
            .cursor_before = cursor_before,
            .cursor_after = cursor_after,
            .kind = kind,
            .last_ms = now_ms,
            .sealed = kind == .other,
        });
        h.next_id += 1;
    }
    h.clearRedo(gpa);
}

fn tryMerge(
    h: *History,
    gpa: Allocator,
    pos: usize,
    removed: []const u8,
    inserted: []const u8,
    kind: Kind,
    cursor_after: usize,
    now_ms: i64,
) bool {
    if (kind == .other or h.undo_stack.items.len == 0) return false;
    const top = &h.undo_stack.items[h.undo_stack.items.len - 1];
    if (top.sealed or top.kind != kind or now_ms - top.last_ms > merge_window_ms) return false;
    if (top.edits.items.len != 1) return false;
    const last = &top.edits.items[0];

    switch (kind) {
        .typing => {
            if (removed.len != 0 or last.removed.len != 0) return false;
            if (pos != last.pos + last.inserted.len) return false;
            if (std.mem.indexOfScalar(u8, inserted, '\n') != null) return false;
            const prev_space = last.inserted.len > 0 and isSpace(last.inserted[last.inserted.len - 1]);
            if (inserted.len > 0 and isSpace(inserted[0]) and !prev_space) return false;
            const grown = gpa.realloc(last.inserted, last.inserted.len + inserted.len) catch return false;
            @memcpy(grown[last.inserted.len..], inserted);
            last.inserted = grown;
        },
        .delete_back => {
            if (inserted.len != 0 or last.inserted.len != 0) return false;
            if (pos + removed.len != last.pos) return false;
            const grown = gpa.alloc(u8, removed.len + last.removed.len) catch return false;
            @memcpy(grown[0..removed.len], removed);
            @memcpy(grown[removed.len..], last.removed);
            gpa.free(last.removed);
            last.removed = grown;
            last.pos = pos;
        },
        .delete_forward => {
            if (inserted.len != 0 or last.inserted.len != 0) return false;
            if (pos != last.pos) return false;
            const grown = gpa.realloc(last.removed, last.removed.len + removed.len) catch return false;
            @memcpy(grown[last.removed.len..], removed);
            last.removed = grown;
        },
        .other => unreachable,
    }
    top.cursor_after = cursor_after;
    top.last_ms = now_ms;
    return true;
}

fn isSpace(ch: u8) bool {
    return ch == ' ' or ch == '\t';
}

fn clearRedo(h: *History, gpa: Allocator) void {
    for (h.redo_stack.items) |*g| g.deinit(gpa);
    h.redo_stack.clearRetainingCapacity();
}

fn reserveFor(gpa: Allocator, buf: *Buffer, edits: []const Edit, dir: enum { undo, redo }) Allocator.Error!void {
    var bytes: usize = 0;
    var newlines: usize = 0;
    for (edits) |e| {
        const text = if (dir == .undo) e.removed else e.inserted;
        bytes += text.len;
        newlines += Buffer.countNewlines(text);
    }
    try buf.reserve(gpa, bytes, newlines);
}

pub fn undo(h: *History, gpa: Allocator, buf: *Buffer) Allocator.Error!?usize {
    if (h.undo_stack.items.len == 0) return null;
    try h.redo_stack.ensureUnusedCapacity(gpa, 1);
    const g = &h.undo_stack.items[h.undo_stack.items.len - 1];
    try reserveFor(gpa, buf, g.edits.items, .undo);
    var i = g.edits.items.len;
    while (i > 0) {
        i -= 1;
        const e = g.edits.items[i];
        buf.insertAssumeCapacity(e.pos + e.inserted.len, e.removed);
        buf.delete(e.pos, e.inserted.len);
    }
    var popped = h.undo_stack.pop().?;
    popped.sealed = true;
    h.redo_stack.appendAssumeCapacity(popped);
    return popped.cursor_before;
}

pub fn redo(h: *History, gpa: Allocator, buf: *Buffer) Allocator.Error!?usize {
    if (h.redo_stack.items.len == 0) return null;
    try h.undo_stack.ensureUnusedCapacity(gpa, 1);
    const g = &h.redo_stack.items[h.redo_stack.items.len - 1];
    try reserveFor(gpa, buf, g.edits.items, .redo);
    for (g.edits.items) |e| {
        buf.insertAssumeCapacity(e.pos + e.removed.len, e.inserted);
        buf.delete(e.pos, e.removed.len);
    }
    const popped = h.redo_stack.pop().?;
    h.undo_stack.appendAssumeCapacity(popped);
    return popped.cursor_after;
}

test "typing merges into one undo step and breaks on a word" {
    const gpa = std.testing.allocator;
    var b = try Buffer.init(gpa, "");
    defer b.deinit(gpa);
    var h: History = .{};
    defer h.deinit(gpa);

    var t: i64 = 0;
    for ("hello world") |ch| {
        const pos = b.len();
        try h.replace(gpa, &b, pos, 0, &.{ch}, .typing, pos, pos + 1, t);
        t += 50;
    }
    try std.testing.expectEqualStrings("hello world", b.contiguous());
    try std.testing.expectEqual(@as(usize, 2), h.undo_stack.items.len);
    _ = try h.undo(gpa, &b);
    try std.testing.expectEqualStrings("hello", b.contiguous());
    _ = try h.undo(gpa, &b);
    try std.testing.expectEqualStrings("", b.contiguous());
    _ = try h.redo(gpa, &b);
    _ = try h.redo(gpa, &b);
    try std.testing.expectEqualStrings("hello world", b.contiguous());
}

test "pause longer than the merge window starts a new step" {
    const gpa = std.testing.allocator;
    var b = try Buffer.init(gpa, "");
    defer b.deinit(gpa);
    var h: History = .{};
    defer h.deinit(gpa);
    try h.replace(gpa, &b, 0, 0, "a", .typing, 0, 1, 0);
    try h.replace(gpa, &b, 1, 0, "b", .typing, 1, 2, 5000);
    try std.testing.expectEqual(@as(usize, 2), h.undo_stack.items.len);
}

test "backspace run merges and restores in one undo" {
    const gpa = std.testing.allocator;
    var b = try Buffer.init(gpa, "abcdef");
    defer b.deinit(gpa);
    var h: History = .{};
    defer h.deinit(gpa);
    var pos: usize = 6;
    while (pos > 2) : (pos -= 1) try h.replace(gpa, &b, pos - 1, 1, "", .delete_back, pos, pos - 1, 0);
    try std.testing.expectEqualStrings("ab", b.contiguous());
    try std.testing.expectEqual(@as(usize, 1), h.undo_stack.items.len);
    try std.testing.expectEqual(@as(?usize, 6), try h.undo(gpa, &b));
    try std.testing.expectEqualStrings("abcdef", b.contiguous());
}

test "modified flag follows save point through undo and redo" {
    const gpa = std.testing.allocator;
    var b = try Buffer.init(gpa, "x");
    defer b.deinit(gpa);
    var h: History = .{};
    defer h.deinit(gpa);
    try std.testing.expect(!h.isModified());
    try h.replace(gpa, &b, 1, 0, "y", .other, 1, 2, 0);
    try std.testing.expect(h.isModified());
    h.markSaved();
    try std.testing.expect(!h.isModified());
    _ = try h.undo(gpa, &b);
    try std.testing.expect(h.isModified());
    _ = try h.redo(gpa, &b);
    try std.testing.expect(!h.isModified());
    _ = try h.undo(gpa, &b);
    try h.replace(gpa, &b, 0, 0, "z", .other, 0, 1, 0);
    try std.testing.expect(h.isModified());
}

test "random edits: undo all restores the original, redo all restores the result" {
    const gpa = std.testing.allocator;
    var prng: std.Random.DefaultPrng = .init(0x7E57);
    const r = prng.random();
    const original = "fn main() {\n\tconst x = 1;\n}\n";
    var round: usize = 0;
    while (round < 60) : (round += 1) {
        var b = try Buffer.init(gpa, original);
        defer b.deinit(gpa);
        var h: History = .{};
        defer h.deinit(gpa);
        var t: i64 = 0;
        var step: usize = 0;
        while (step < 120) : (step += 1) {
            t += r.intRangeAtMost(i64, 0, 1500);
            const total = b.len();
            const choice = r.uintLessThan(u8, 4);
            const kind: Kind = @fromBackingInt(@intCast(choice));
            const pos = r.uintAtMost(usize, total);
            const max_remove = total - pos;
            const remove_len: usize = switch (kind) {
                .typing => 0,
                else => @min(max_remove, r.uintAtMost(usize, 3)),
            };
            var text_buf: [4]u8 = undefined;
            const text_len: usize = switch (kind) {
                .delete_back, .delete_forward => 0,
                else => r.intRangeAtMost(usize, 1, 4),
            };
            for (text_buf[0..text_len]) |*ch| ch.* = "ab \n{}"[r.uintLessThan(usize, 6)];
            try h.replace(gpa, &b, pos, remove_len, text_buf[0..text_len], kind, pos, pos + text_len, t);
            if (r.uintLessThan(u8, 10) == 0) _ = try h.undo(gpa, &b);
            if (r.uintLessThan(u8, 20) == 0) _ = try h.redo(gpa, &b);
        }
        while (try h.redo(gpa, &b)) |_| {}
        const final = try gpa.dupe(u8, b.contiguous());
        defer gpa.free(final);
        while (try h.undo(gpa, &b)) |_| {}
        try std.testing.expectEqualStrings(original, b.contiguous());
        while (try h.redo(gpa, &b)) |_| {}
        try std.testing.expectEqualStrings(final, b.contiguous());
    }
}
