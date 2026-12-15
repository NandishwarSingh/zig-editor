const std = @import("std");
const Pane = @import("Pane.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const Agent = @This();

pub const Status = enum { idle, working, waiting };

const working_after_ticks = 3;
const quiet_after_ticks = 3;
const settle_ticks = 10;

pane: *Pane,
id: [36]u8,
title_buf: [96]u8 = undefined,
title_len: usize = 0,
seen_output: u32 = 0,
seen_bells: u32 = 0,
seen_notes: u32 = 0,
active_ticks: u8 = 0,
quiet_ticks: u8 = 0,
age_ticks: u16 = 0,
working: bool = false,
attention: bool = false,

pub fn newId(io: Io) [36]u8 {
    var b: [16]u8 = undefined;
    io.random(&b);
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    var out: [36]u8 = undefined;
    const hex = "0123456789abcdef";
    var o: usize = 0;
    for (b, 0..) |byte, i| {
        if (i == 4 or i == 6 or i == 8 or i == 10) {
            out[o] = '-';
            o += 1;
        }
        out[o] = hex[byte >> 4];
        out[o + 1] = hex[byte & 0xf];
        o += 2;
    }
    return out;
}

pub fn validId(id: []const u8) bool {
    if (id.len != 36) return false;
    for (id, 0..) |ch, i| {
        const dash = i == 8 or i == 13 or i == 18 or i == 23;
        if (dash != (ch == '-')) return false;
        if (!dash and !std.ascii.isHex(ch)) return false;
    }
    return true;
}

pub fn transcriptExists(io: Io, home: []const u8, id: []const u8) bool {
    if (home.len == 0) return false;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const projects = std.fmt.bufPrint(&path_buf, "{s}/.claude/projects", .{home}) catch return false;
    var dir = Io.Dir.cwd().openDir(io, projects, .{ .iterate = true }) catch return false;
    defer dir.close(io);
    var it = dir.iterate();
    var seen: usize = 0;
    var name_buf: [std.fs.max_path_bytes]u8 = undefined;
    while (it.next(io) catch null) |entry| {
        seen += 1;
        if (seen > 5000) break;
        if (entry.kind != .directory) continue;
        const sub = std.fmt.bufPrint(&name_buf, "{s}/{s}.jsonl", .{ entry.name, id }) catch continue;
        if (dir.statFile(io, sub, .{})) |_| return true else |_| {}
    }
    return false;
}

pub fn start(gpa: Allocator, io: Io, home: []const u8, id: [36]u8, cwd: []const u8, env: Pane.Env, cols: u16, rows: u16, wake: Pane.Wake) !*Agent {
    const resuming = transcriptExists(io, home, &id);
    const flag: []const u8 = if (resuming) "--resume" else "--session-id";
    const a = try gpa.create(Agent);
    errdefer gpa.destroy(a);
    a.* = .{ .pane = undefined, .id = id };
    const argv = [_][]const u8{ "claude", flag, &a.id };
    a.pane = try Pane.spawn(gpa, io, &argv, cwd, env, cols, rows, wake);
    std.log.info("claude session {s} {s}", .{ &a.id, if (resuming) "resumed" else "started" });
    return a;
}

pub fn destroy(a: *Agent, gpa: Allocator) void {
    a.pane.destroy();
    gpa.destroy(a);
}

pub fn busy(a: *const Agent) bool {
    return a.working or a.quiet_ticks < quiet_after_ticks;
}

pub fn status(a: *const Agent) Status {
    if (a.working) return .working;
    if (a.attention) return .waiting;
    return .idle;
}

pub fn tick(a: *Agent, viewed: bool) bool {
    const before = a.status();
    const out = a.pane.output.load(.monotonic);
    const active = out != a.seen_output;
    a.seen_output = out;
    a.age_ticks +|= 1;
    if (active) {
        a.active_ticks +|= 1;
        a.quiet_ticks = 0;
    } else {
        a.quiet_ticks +|= 1;
        a.active_ticks = 0;
    }

    const progress: Pane.Progress = @fromBackingInt(a.pane.progress.load(.monotonic));
    const was_working = a.working;
    if (progress == .working or a.active_ticks >= working_after_ticks) {
        a.working = true;
    } else if (a.quiet_ticks >= quiet_after_ticks) {
        a.working = false;
    }
    const settled = a.age_ticks > settle_ticks;
    if (was_working and !a.working and !viewed and settled) a.attention = true;

    const bells = a.pane.bells.load(.monotonic);
    const notes = a.pane.notifications.load(.monotonic);
    if ((bells != a.seen_bells or notes != a.seen_notes) and !viewed and settled) a.attention = true;
    a.seen_bells = bells;
    a.seen_notes = notes;
    if (viewed) a.attention = false;
    const renamed = a.refreshTitle();
    return renamed or a.status() != before;
}

pub fn markSeen(a: *Agent) void {
    a.attention = false;
}

pub fn refreshTitle(a: *Agent) bool {
    var raw_buf: [256]u8 = undefined;
    const raw = a.pane.title(&raw_buf);
    const clean = cleanTitle(raw);
    const n = @min(clean.len, a.title_buf.len);
    if (n == a.title_len and std.mem.eql(u8, a.title_buf[0..n], clean[0..n])) return false;
    @memcpy(a.title_buf[0..n], clean[0..n]);
    a.title_len = n;
    return true;
}

pub fn title(a: *const Agent) []const u8 {
    if (a.title_len == 0) return "claude";
    return a.title_buf[0..a.title_len];
}

pub fn cleanTitle(raw: []const u8) []const u8 {
    var i: usize = 0;
    while (i < raw.len) {
        const ch = raw[i];
        if (ch < 0x80) {
            if (std.ascii.isAlphanumeric(ch)) break;
            i += 1;
            continue;
        }
        const n = std.unicode.utf8ByteSequenceLength(ch) catch 1;
        i += n;
    }
    const rest = std.mem.trimEnd(u8, raw[@min(i, raw.len)..], " ");
    var end = rest.len;
    while (end > 0 and !std.unicode.utf8ValidateSlice(rest[0..end])) end -= 1;
    return rest[0..end];
}

const testing = std.testing;

test "session ids are uuid v4" {
    const id = newId(testing.io);
    try testing.expect(validId(&id));
    try testing.expectEqual(@as(u8, '4'), id[14]);
    try testing.expect(std.mem.indexOfScalar(u8, "89ab", id[19]) != null);
    try testing.expect(!validId("not-a-uuid"));
    try testing.expect(!validId("0123456789abcdef0123456789abcdef0123"));
}

test "titles lose their spinner glyphs" {
    try testing.expectEqualStrings("Fix the parser", cleanTitle("\xe2\x9c\xb3 Fix the parser"));
    try testing.expectEqualStrings("Claude Code", cleanTitle("\xe2\xa0\x82 Claude Code  "));
    try testing.expectEqualStrings("", cleanTitle("\xe2\x9c\xb3 "));
    try testing.expectEqualStrings("zsh", cleanTitle("zsh"));
}

test "transcript lookup finds nothing in an empty home" {
    try testing.expect(!transcriptExists(testing.io, "", "x"));
    try testing.expect(!transcriptExists(testing.io, "/nonexistent-home-dir", "x"));
}
