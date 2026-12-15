const Buffer = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;

data: []u8 = &.{},
gap_start: usize = 0,
gap_end: usize = 0,
line_starts: std.ArrayList(usize) = .empty,

const min_gap: usize = 4096;

pub fn init(gpa: Allocator, text: []const u8) Allocator.Error!Buffer {
    var b: Buffer = .{};
    errdefer b.deinit(gpa);
    try b.line_starts.append(gpa, 0);
    try b.insert(gpa, 0, text);
    return b;
}

pub fn deinit(b: *Buffer, gpa: Allocator) void {
    gpa.free(b.data);
    b.line_starts.deinit(gpa);
    b.* = undefined;
}

pub fn len(b: *const Buffer) usize {
    return b.data.len - (b.gap_end - b.gap_start);
}

pub fn lineCount(b: *const Buffer) usize {
    return b.line_starts.items.len;
}

pub fn lineStart(b: *const Buffer, line: usize) usize {
    return b.line_starts.items[line];
}

pub fn lineEnd(b: *const Buffer, line: usize) usize {
    const starts = b.line_starts.items;
    return if (line + 1 < starts.len) starts[line + 1] - 1 else b.len();
}

pub fn lineOf(b: *const Buffer, pos: usize) usize {
    const starts = b.line_starts.items;
    var lo: usize = 0;
    var hi: usize = starts.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (starts[mid] <= pos) lo = mid + 1 else hi = mid;
    }
    return lo - 1;
}

pub fn byteAt(b: *const Buffer, pos: usize) u8 {
    return if (pos < b.gap_start) b.data[pos] else b.data[pos + (b.gap_end - b.gap_start)];
}

pub fn copyRange(b: *const Buffer, start: usize, end: usize, out: []u8) void {
    std.debug.assert(out.len == end - start);
    var i: usize = 0;
    if (start < b.gap_start) {
        const front_end = @min(end, b.gap_start);
        @memcpy(out[0 .. front_end - start], b.data[start..front_end]);
        i = front_end - start;
    }
    if (end > b.gap_start) {
        const from = @max(start, b.gap_start);
        const gap = b.gap_end - b.gap_start;
        @memcpy(out[i..], b.data[from + gap .. end + gap]);
    }
}

pub fn appendRange(b: *const Buffer, gpa: Allocator, list: *std.ArrayList(u8), start: usize, end: usize) Allocator.Error!void {
    const dst = try list.addManyAsSlice(gpa, end - start);
    b.copyRange(start, end, dst);
}

pub fn contiguous(b: *Buffer) []const u8 {
    b.moveGap(b.len());
    return b.data[0..b.gap_start];
}

pub fn halves(b: *const Buffer) [2][]const u8 {
    return .{ b.data[0..b.gap_start], b.data[b.gap_end..] };
}

pub fn reserve(b: *Buffer, gpa: Allocator, bytes: usize, newlines: usize) Allocator.Error!void {
    try b.line_starts.ensureUnusedCapacity(gpa, newlines);
    try b.ensureGap(gpa, bytes);
}

pub fn countNewlines(text: []const u8) usize {
    return std.mem.countScalar(u8, text, '\n');
}

pub fn insert(b: *Buffer, gpa: Allocator, pos: usize, text: []const u8) Allocator.Error!void {
    try b.reserve(gpa, text.len, countNewlines(text));
    b.insertAssumeCapacity(pos, text);
}

pub fn insertAssumeCapacity(b: *Buffer, pos: usize, text: []const u8) void {
    std.debug.assert(pos <= b.len());
    if (text.len == 0) return;
    const newlines = countNewlines(text);
    std.debug.assert(b.gap_end - b.gap_start >= text.len);
    std.debug.assert(b.line_starts.capacity - b.line_starts.items.len >= newlines);

    b.moveGap(pos);
    @memcpy(b.data[b.gap_start..][0..text.len], text);
    b.gap_start += text.len;

    const line = b.lineOfStarts(pos);
    for (b.line_starts.items[line + 1 ..]) |*s| s.* += text.len;
    if (newlines == 0) return;
    const slots = b.line_starts.addManyAtAssumeCapacity(line + 1, newlines);
    var k: usize = 0;
    for (text, 0..) |ch, i| {
        if (ch != '\n') continue;
        slots[k] = pos + i + 1;
        k += 1;
    }
}

pub fn delete(b: *Buffer, pos: usize, n: usize) void {
    std.debug.assert(pos + n <= b.len());
    if (n == 0) return;
    b.moveGap(pos);
    b.gap_end += n;

    const starts = &b.line_starts;
    var first = b.lineOfStarts(pos) + 1;
    var last = first;
    while (last < starts.items.len and starts.items[last] <= pos + n) last += 1;
    starts.replaceRangeAssumeCapacity(first, last - first, &.{});
    while (first < starts.items.len) : (first += 1) starts.items[first] -= n;
}

fn lineOfStarts(b: *const Buffer, pos: usize) usize {
    return b.lineOf(pos);
}

fn ensureGap(b: *Buffer, gpa: Allocator, need: usize) Allocator.Error!void {
    const gap = b.gap_end - b.gap_start;
    if (gap >= need) return;
    const used = b.len();
    const new_cap = @max(b.data.len * 2, used + need + min_gap);
    const fresh = try gpa.alloc(u8, new_cap);
    const back_len = b.data.len - b.gap_end;
    @memcpy(fresh[0..b.gap_start], b.data[0..b.gap_start]);
    @memcpy(fresh[new_cap - back_len ..], b.data[b.gap_end..]);
    gpa.free(b.data);
    b.data = fresh;
    b.gap_end = new_cap - back_len;
}

fn moveGap(b: *Buffer, pos: usize) void {
    if (pos == b.gap_start) return;
    const gap = b.gap_end - b.gap_start;
    if (pos < b.gap_start) {
        const n = b.gap_start - pos;
        std.mem.copyBackwards(u8, b.data[b.gap_end - n .. b.gap_end], b.data[pos..b.gap_start]);
    } else {
        const n = pos - b.gap_start;
        std.mem.copyForwards(u8, b.data[b.gap_start .. b.gap_start + n], b.data[b.gap_end .. b.gap_end + n]);
    }
    b.gap_start = pos;
    b.gap_end = pos + gap;
}

fn expectMatches(b: *Buffer, model: []const u8) !void {
    const testing = std.testing;
    try testing.expectEqualStrings(model, b.contiguous());
    var expected: usize = 1;
    for (model) |ch| {
        if (ch == '\n') expected += 1;
    }
    try testing.expectEqual(expected, b.lineCount());
    var line: usize = 0;
    try testing.expectEqual(@as(usize, 0), b.lineStart(0));
    for (model, 0..) |ch, i| {
        if (ch != '\n') continue;
        line += 1;
        try testing.expectEqual(i + 1, b.lineStart(line));
        try testing.expectEqual(i, b.lineEnd(line - 1));
    }
}

test "empty buffer has one empty line" {
    var b = try Buffer.init(std.testing.allocator, "");
    defer b.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), b.len());
    try std.testing.expectEqual(@as(usize, 1), b.lineCount());
    try std.testing.expectEqual(@as(usize, 0), b.lineEnd(0));
    try std.testing.expectEqual(@as(usize, 0), b.lineOf(0));
}

test "line index after inserts and deletes around newlines" {
    const gpa = std.testing.allocator;
    var b = try Buffer.init(gpa, "ab\ncd\n");
    defer b.deinit(gpa);
    try expectMatches(&b, "ab\ncd\n");
    try b.insert(gpa, 1, "X\nY");
    try expectMatches(&b, "aX\nYb\ncd\n");
    b.delete(2, 3);
    try expectMatches(&b, "aX\ncd\n");
    b.delete(0, b.len());
    try expectMatches(&b, "");
    try std.testing.expectEqual(@as(usize, 2), b.lineOf(2) + 2);
}

test "copyRange across the gap" {
    const gpa = std.testing.allocator;
    var b = try Buffer.init(gpa, "hello world");
    defer b.deinit(gpa);
    try b.insert(gpa, 5, ",");
    var out: [8]u8 = undefined;
    b.copyRange(2, 10, &out);
    try std.testing.expectEqualStrings("llo, wor", &out);
}

test "random edits match a plain model" {
    const gpa = std.testing.allocator;
    var prng: std.Random.DefaultPrng = .init(0xED17);
    const r = prng.random();
    var model: std.ArrayList(u8) = .empty;
    defer model.deinit(gpa);
    var b = try Buffer.init(gpa, "");
    defer b.deinit(gpa);
    const alphabet = "ab \n\t\xc3\xa9";
    var step: usize = 0;
    while (step < 4000) : (step += 1) {
        if (model.items.len == 0 or r.boolean()) {
            var chunk: [12]u8 = undefined;
            const n = r.intRangeAtMost(usize, 1, chunk.len);
            for (chunk[0..n]) |*ch| ch.* = alphabet[r.uintLessThan(usize, alphabet.len)];
            const pos = r.uintAtMost(usize, model.items.len);
            try model.insertSlice(gpa, pos, chunk[0..n]);
            try b.insert(gpa, pos, chunk[0..n]);
        } else {
            const pos = r.uintLessThan(usize, model.items.len);
            const n = r.intRangeAtMost(usize, 1, @min(9, model.items.len - pos));
            model.replaceRangeAssumeCapacity(pos, n, &.{});
            b.delete(pos, n);
        }
        if (step % 97 == 0) try expectMatches(&b, model.items);
    }
    try expectMatches(&b, model.items);
}

test "out of memory during insert leaves no leak" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(gpa: Allocator) !void {
            var text: [800]u8 = undefined;
            for (0..200) |i| @memcpy(text[i * 4 ..][0..4], "x\ny\n");
            var b = try Buffer.init(gpa, "one\ntwo\n");
            defer b.deinit(gpa);
            try b.insert(gpa, 4, &text);
            b.delete(0, 3);
        }
    }.run, .{});
}
