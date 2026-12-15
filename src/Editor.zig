const Editor = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const vaxis = @import("vaxis");
const Buffer = @import("Buffer.zig");
const History = @import("History.zig");

pub const Motion = enum {
    left,
    right,
    up,
    down,
    word_left,
    word_right,
    line_start,
    line_end,
    page_up,
    page_down,
    doc_start,
    doc_end,
};

pub const max_file_bytes: usize = 64 * 1024 * 1024;

gpa: Allocator,
buf: Buffer,
hist: History = .{},
cursor: usize = 0,
anchor: ?usize = null,
mark: bool = false,
want_col: ?usize = null,
clipboard: std.ArrayList(u8) = .empty,
clip_lines: bool = false,
last_line_cut: bool = false,
scratch: std.ArrayList(u8) = .empty,
tab_width: usize = 4,
width_method: vaxis.gwidth.Method = .unicode,
now_ms: i64 = 0,

pub fn init(gpa: Allocator, text: []const u8) Allocator.Error!Editor {
    return .{ .gpa = gpa, .buf = try Buffer.init(gpa, text) };
}

pub fn deinit(ed: *Editor) void {
    ed.buf.deinit(ed.gpa);
    ed.hist.deinit(ed.gpa);
    ed.clipboard.deinit(ed.gpa);
    ed.scratch.deinit(ed.gpa);
    ed.* = undefined;
}

pub fn lineText(ed: *Editor, line: usize) Allocator.Error![]const u8 {
    ed.scratch.clearRetainingCapacity();
    try ed.buf.appendRange(ed.gpa, &ed.scratch, ed.buf.lineStart(line), ed.buf.lineEnd(line));
    return ed.scratch.items;
}

pub fn cellWidth(ed: *const Editor, g: []const u8, col: usize) usize {
    if (g[0] == '\t') return ed.tab_width - (col % ed.tab_width);
    if (g[0] < 0x20 or g[0] == 0x7f) return 1;
    return @max(1, vaxis.gwidth.gwidth(g, ed.width_method));
}

pub fn colOf(ed: *Editor, pos: usize) Allocator.Error!usize {
    const line = ed.buf.lineOf(pos);
    const rel = pos - ed.buf.lineStart(line);
    const bytes = try ed.lineText(line);
    var it = vaxis.unicode.graphemeIterator(bytes);
    var col: usize = 0;
    while (it.next()) |g| {
        if (g.start >= rel) break;
        col += ed.cellWidth(g.bytes(bytes), col);
    }
    return col;
}

pub fn posAtCol(ed: *Editor, line: usize, target: usize) Allocator.Error!usize {
    const start = ed.buf.lineStart(line);
    const bytes = try ed.lineText(line);
    var it = vaxis.unicode.graphemeIterator(bytes);
    var col: usize = 0;
    while (it.next()) |g| {
        const w = ed.cellWidth(g.bytes(bytes), col);
        if (col + w > target) return start + g.start;
        col += w;
    }
    return start + bytes.len;
}

pub fn prevBoundary(ed: *Editor, pos: usize) Allocator.Error!usize {
    if (pos == 0) return 0;
    const line = ed.buf.lineOf(pos);
    const start = ed.buf.lineStart(line);
    if (pos == start) return pos - 1;
    const rel = pos - start;
    const bytes = try ed.lineText(line);
    var it = vaxis.unicode.graphemeIterator(bytes);
    var last: usize = 0;
    while (it.next()) |g| {
        if (g.start >= rel) break;
        last = g.start;
    }
    return start + last;
}

pub fn nextBoundary(ed: *Editor, pos: usize) Allocator.Error!usize {
    const total = ed.buf.len();
    if (pos >= total) return total;
    const line = ed.buf.lineOf(pos);
    const start = ed.buf.lineStart(line);
    if (pos == ed.buf.lineEnd(line)) return pos + 1;
    const rel = pos - start;
    const bytes = try ed.lineText(line);
    var it = vaxis.unicode.graphemeIterator(bytes);
    while (it.next()) |g| {
        if (g.start + g.len > rel) return start + g.start + g.len;
    }
    return start + bytes.len;
}

fn charClass(ch: u8) u2 {
    return switch (ch) {
        ' ', '\t', '\r' => 0,
        '\n' => 1,
        'a'...'z', 'A'...'Z', '0'...'9', '_', 0x80...0xff => 2,
        else => 3,
    };
}

fn wordRight(ed: *const Editor, from: usize) usize {
    const total = ed.buf.len();
    var p = from;
    while (p < total and charClass(ed.buf.byteAt(p)) < 2) p += 1;
    if (p >= total) return total;
    const cls = charClass(ed.buf.byteAt(p));
    while (p < total and charClass(ed.buf.byteAt(p)) == cls) p += 1;
    return p;
}

fn wordLeft(ed: *const Editor, from: usize) usize {
    var p = from;
    while (p > 0 and charClass(ed.buf.byteAt(p - 1)) < 2) p -= 1;
    if (p == 0) return 0;
    const cls = charClass(ed.buf.byteAt(p - 1));
    while (p > 0 and charClass(ed.buf.byteAt(p - 1)) == cls) p -= 1;
    return p;
}

fn firstNonBlank(ed: *const Editor, line: usize) usize {
    var p = ed.buf.lineStart(line);
    const end = ed.buf.lineEnd(line);
    while (p < end and charClass(ed.buf.byteAt(p)) == 0) p += 1;
    return p;
}

pub fn selection(ed: *const Editor) ?[2]usize {
    const a = ed.anchor orelse return null;
    if (a == ed.cursor) return null;
    return if (a < ed.cursor) .{ a, ed.cursor } else .{ ed.cursor, a };
}

pub fn toggleMark(ed: *Editor) void {
    ed.mark = !ed.mark;
    ed.anchor = if (ed.mark) ed.cursor else null;
}

pub fn move(ed: *Editor, m: Motion, extend: bool, page_rows: usize) Allocator.Error!void {
    ed.hist.seal();
    ed.last_line_cut = false;
    if (extend) {
        if (ed.anchor == null) ed.anchor = ed.cursor;
    } else if (ed.selection()) |sel| {
        ed.anchor = null;
        if (m == .left or m == .right) {
            ed.cursor = if (m == .left) sel[0] else sel[1];
            ed.want_col = null;
            return;
        }
    } else {
        ed.anchor = null;
    }

    const vertical = switch (m) {
        .up, .down, .page_up, .page_down => true,
        else => false,
    };
    if (!vertical) ed.want_col = null;

    switch (m) {
        .left => ed.cursor = try ed.prevBoundary(ed.cursor),
        .right => ed.cursor = try ed.nextBoundary(ed.cursor),
        .word_left => ed.cursor = ed.wordLeft(ed.cursor),
        .word_right => ed.cursor = ed.wordRight(ed.cursor),
        .line_start => {
            const line = ed.buf.lineOf(ed.cursor);
            const fnb = ed.firstNonBlank(line);
            ed.cursor = if (ed.cursor == fnb) ed.buf.lineStart(line) else fnb;
        },
        .line_end => ed.cursor = ed.buf.lineEnd(ed.buf.lineOf(ed.cursor)),
        .doc_start => ed.cursor = 0,
        .doc_end => ed.cursor = ed.buf.len(),
        .up, .down, .page_up, .page_down => {
            const col = ed.want_col orelse try ed.colOf(ed.cursor);
            const line = ed.buf.lineOf(ed.cursor);
            const last = ed.buf.lineCount() - 1;
            const step: usize = switch (m) {
                .up, .down => 1,
                else => @max(1, page_rows),
            };
            const target = switch (m) {
                .up, .page_up => line -| step,
                else => @min(last, line + step),
            };
            ed.cursor = try ed.posAtCol(target, col);
            ed.want_col = col;
        },
    }
}

pub fn moveTo(ed: *Editor, pos: usize, extend: bool) void {
    ed.hist.seal();
    ed.last_line_cut = false;
    ed.want_col = null;
    if (extend) {
        if (ed.anchor == null) ed.anchor = ed.cursor;
    } else {
        ed.anchor = null;
        ed.mark = false;
    }
    ed.cursor = @min(pos, ed.buf.len());
}

fn replaceRange(ed: *Editor, start: usize, end: usize, text: []const u8, kind: History.Kind) Allocator.Error!void {
    try ed.hist.replace(ed.gpa, &ed.buf, start, end - start, text, kind, ed.cursor, start + text.len, ed.now_ms);
    ed.cursor = start + text.len;
    ed.anchor = null;
    ed.mark = false;
    ed.want_col = null;
}

pub fn insertText(ed: *Editor, text: []const u8, kind: History.Kind) Allocator.Error!void {
    ed.last_line_cut = false;
    if (ed.selection()) |sel| {
        try ed.replaceRange(sel[0], sel[1], text, .other);
    } else {
        try ed.replaceRange(ed.cursor, ed.cursor, text, kind);
    }
}

pub fn newline(ed: *Editor) Allocator.Error!void {
    const line = ed.buf.lineOf(ed.cursor);
    const start = ed.buf.lineStart(line);
    const indent_end = @min(ed.firstNonBlank(line), ed.cursor);
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(ed.gpa);
    try text.append(ed.gpa, '\n');
    try ed.buf.appendRange(ed.gpa, &text, start, indent_end);
    try ed.insertText(text.items, .other);
}

pub fn backspace(ed: *Editor) Allocator.Error!void {
    ed.last_line_cut = false;
    if (ed.selection()) |sel| return ed.replaceRange(sel[0], sel[1], "", .other);
    if (ed.cursor == 0) return;
    const p = try ed.prevBoundary(ed.cursor);
    try ed.replaceRange(p, ed.cursor, "", .delete_back);
}

pub fn deleteForward(ed: *Editor) Allocator.Error!void {
    ed.last_line_cut = false;
    if (ed.selection()) |sel| return ed.replaceRange(sel[0], sel[1], "", .other);
    if (ed.cursor >= ed.buf.len()) return;
    const n = try ed.nextBoundary(ed.cursor);
    try ed.replaceRange(ed.cursor, n, "", .delete_forward);
}

fn lineSpan(ed: *const Editor, line: usize) [2]usize {
    const start = ed.buf.lineStart(line);
    const end = if (line + 1 < ed.buf.lineCount()) ed.buf.lineStart(line + 1) else ed.buf.lineEnd(line);
    return .{ start, end };
}

pub fn cut(ed: *Editor) Allocator.Error!void {
    if (ed.selection()) |sel| {
        ed.clipboard.clearRetainingCapacity();
        try ed.buf.appendRange(ed.gpa, &ed.clipboard, sel[0], sel[1]);
        ed.clip_lines = false;
        try ed.replaceRange(sel[0], sel[1], "", .other);
        ed.last_line_cut = false;
        return;
    }
    const line = ed.buf.lineOf(ed.cursor);
    const span = ed.lineSpan(line);
    if (span[0] == span[1]) return;
    if (!ed.last_line_cut) ed.clipboard.clearRetainingCapacity();
    try ed.buf.appendRange(ed.gpa, &ed.clipboard, span[0], span[1]);
    if (ed.clipboard.items[ed.clipboard.items.len - 1] != '\n') try ed.clipboard.append(ed.gpa, '\n');
    ed.clip_lines = true;
    ed.cursor = span[0];
    try ed.replaceRange(span[0], span[1], "", .other);
    ed.last_line_cut = true;
}

pub fn copy(ed: *Editor) Allocator.Error!void {
    ed.last_line_cut = false;
    ed.clipboard.clearRetainingCapacity();
    if (ed.selection()) |sel| {
        try ed.buf.appendRange(ed.gpa, &ed.clipboard, sel[0], sel[1]);
        ed.clip_lines = false;
    } else {
        const span = ed.lineSpan(ed.buf.lineOf(ed.cursor));
        try ed.buf.appendRange(ed.gpa, &ed.clipboard, span[0], span[1]);
        if (ed.clipboard.items.len == 0 or ed.clipboard.items[ed.clipboard.items.len - 1] != '\n')
            try ed.clipboard.append(ed.gpa, '\n');
        ed.clip_lines = true;
    }
    ed.anchor = null;
    ed.mark = false;
}

pub fn paste(ed: *Editor) Allocator.Error!void {
    ed.last_line_cut = false;
    if (ed.clipboard.items.len == 0) return;
    if (ed.clip_lines and ed.selection() == null) {
        const start = ed.buf.lineStart(ed.buf.lineOf(ed.cursor));
        const offset = ed.cursor - start;
        ed.cursor = start;
        try ed.replaceRange(start, start, ed.clipboard.items, .other);
        ed.cursor += offset;
        return;
    }
    try ed.insertText(ed.clipboard.items, .other);
}

pub fn undo(ed: *Editor) Allocator.Error!bool {
    const c = try ed.hist.undo(ed.gpa, &ed.buf) orelse return false;
    ed.afterHistory(c);
    return true;
}

pub fn redo(ed: *Editor) Allocator.Error!bool {
    const c = try ed.hist.redo(ed.gpa, &ed.buf) orelse return false;
    ed.afterHistory(c);
    return true;
}

fn afterHistory(ed: *Editor, c: usize) void {
    ed.cursor = @min(c, ed.buf.len());
    ed.anchor = null;
    ed.mark = false;
    ed.want_col = null;
    ed.last_line_cut = false;
}

fn matchAt(hay: []const u8, i: usize, needle: []const u8) bool {
    return i + needle.len <= hay.len and std.ascii.eqlIgnoreCase(hay[i..][0..needle.len], needle);
}

pub const FindResult = enum { found, wrapped, not_found };

pub fn find(ed: *Editor, needle: []const u8, forward: bool) FindResult {
    if (needle.len == 0) return .not_found;
    const hay = ed.buf.contiguous();
    if (needle.len > hay.len) return .not_found;
    const last_start = hay.len - needle.len;
    var hit: ?usize = null;
    var wrapped = false;
    if (forward) {
        const from = if (ed.selection()) |s| s[0] + 1 else ed.cursor;
        var i = from;
        while (i <= last_start) : (i += 1) {
            if (matchAt(hay, i, needle)) {
                hit = i;
                break;
            }
        }
        if (hit == null) {
            i = 0;
            while (i < @min(from, last_start + 1)) : (i += 1) {
                if (matchAt(hay, i, needle)) {
                    hit = i;
                    wrapped = true;
                    break;
                }
            }
        }
    } else {
        const before = if (ed.selection()) |s| s[0] else ed.cursor;
        var i = @min(before, last_start + 1);
        while (i > 0) {
            i -= 1;
            if (matchAt(hay, i, needle)) {
                hit = i;
                break;
            }
        }
        if (hit == null) {
            i = last_start + 1;
            while (i > before) {
                i -= 1;
                if (matchAt(hay, i, needle)) {
                    hit = i;
                    wrapped = true;
                    break;
                }
            }
        }
    }
    const at = hit orelse return .not_found;
    ed.hist.seal();
    ed.mark = false;
    ed.anchor = at;
    ed.cursor = at + needle.len;
    ed.want_col = null;
    return if (wrapped) .wrapped else .found;
}

pub fn gotoLine(ed: *Editor, line_number: usize) void {
    const line = @min(line_number -| 1, ed.buf.lineCount() - 1);
    ed.moveTo(ed.buf.lineStart(line), false);
}

pub fn isModified(ed: *const Editor) bool {
    return ed.hist.isModified();
}

pub fn load(gpa: Allocator, io: Io, path: []const u8) !Editor {
    const data = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_file_bytes)) catch |err| switch (err) {
        error.FileNotFound => return Editor.init(gpa, ""),
        else => return err,
    };
    defer gpa.free(data);
    return Editor.init(gpa, data);
}

pub fn save(ed: *Editor, io: Io, path: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    var target: []const u8 = path;
    var real: ?[:0]u8 = null;
    defer if (real) |r| ed.gpa.free(r);
    var permissions: std.Io.File.Permissions = .default_file;
    if (cwd.realPathFileAlloc(io, path, ed.gpa)) |r| {
        real = r;
        target = r;
        const st = try cwd.statFile(io, r, .{});
        permissions = st.permissions;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }

    var atomic = try cwd.createFileAtomic(io, target, .{ .replace = true, .permissions = permissions });
    defer atomic.deinit(io);
    var wbuf: [64 * 1024]u8 = undefined;
    var w = atomic.file.writer(io, &wbuf);
    const parts = ed.buf.halves();
    try w.interface.writeAll(parts[0]);
    try w.interface.writeAll(parts[1]);
    try w.interface.flush();
    try atomic.replace(io);
    ed.hist.markSaved();
}

const testing = std.testing;

fn typeAll(ed: *Editor, text: []const u8) !void {
    for (text) |ch| {
        if (ch == '\n') try ed.newline() else try ed.insertText(&.{ch}, .typing);
    }
}

test "cursor moves by grapheme over multibyte and wide text" {
    var ed = try Editor.init(testing.allocator, "h\u{e9}llo \u{4e16}\u{754c}\n");
    defer ed.deinit();
    try ed.move(.right, false, 0);
    try ed.move(.right, false, 0);
    try testing.expectEqual(@as(usize, 3), ed.cursor);
    try ed.move(.line_end, false, 0);
    try testing.expectEqual(@as(usize, 13), ed.cursor);
    try testing.expectEqual(@as(usize, 10), try ed.colOf(ed.cursor));
    try ed.move(.left, false, 0);
    try testing.expectEqual(@as(usize, 10), ed.cursor);
    try testing.expectEqual(@as(usize, 8), try ed.colOf(ed.cursor));
}

test "tabs expand to the next stop and vertical moves keep the column" {
    var ed = try Editor.init(testing.allocator, "\tab\nabcdefgh\nx\n");
    defer ed.deinit();
    try ed.move(.line_end, false, 0);
    try testing.expectEqual(@as(usize, 6), try ed.colOf(ed.cursor));
    try ed.move(.down, false, 0);
    try testing.expectEqual(@as(usize, 10), ed.cursor);
    try ed.move(.down, false, 0);
    try testing.expectEqual(@as(usize, 14), ed.cursor);
    try ed.move(.up, false, 0);
    try testing.expectEqual(@as(usize, 10), ed.cursor);
}

test "enter keeps indentation and undo removes it in one step" {
    var ed = try Editor.init(testing.allocator, "    let x = 1;");
    defer ed.deinit();
    try ed.move(.doc_end, false, 0);
    try ed.newline();
    try typeAll(&ed, "y");
    try testing.expectEqualStrings("    let x = 1;\n    y", ed.buf.contiguous());
    _ = try ed.undo();
    _ = try ed.undo();
    try testing.expectEqualStrings("    let x = 1;", ed.buf.contiguous());
}

test "cut lines accumulate and paste above the cursor line" {
    var ed = try Editor.init(testing.allocator, "one\ntwo\nthree\nfour");
    defer ed.deinit();
    try ed.cut();
    try ed.cut();
    try testing.expectEqualStrings("three\nfour", ed.buf.contiguous());
    try testing.expectEqualStrings("one\ntwo\n", ed.clipboard.items);
    try ed.move(.down, false, 0);
    try ed.paste();
    try testing.expectEqualStrings("three\none\ntwo\nfour", ed.buf.contiguous());
    try ed.move(.doc_end, false, 0);
    try ed.cut();
    try testing.expectEqualStrings("three\none\ntwo\n", ed.buf.contiguous());
    try testing.expectEqualStrings("four\n", ed.clipboard.items);
}

test "selection with shift, copy, and typing over it" {
    var ed = try Editor.init(testing.allocator, "hello world");
    defer ed.deinit();
    try ed.move(.word_right, true, 0);
    try testing.expectEqual(@as(?[2]usize, .{ 0, 5 }), ed.selection());
    try ed.copy();
    try testing.expectEqualStrings("hello", ed.clipboard.items);
    try testing.expectEqual(@as(?[2]usize, null), ed.selection());
    ed.moveTo(0, false);
    try ed.move(.doc_end, true, 0);
    try ed.insertText("bye", .typing);
    try testing.expectEqualStrings("bye", ed.buf.contiguous());
    _ = try ed.undo();
    try testing.expectEqualStrings("hello world", ed.buf.contiguous());
}

test "find wraps and selects, case insensitive" {
    var ed = try Editor.init(testing.allocator, "Alpha beta ALPHA gamma");
    defer ed.deinit();
    try testing.expectEqual(FindResult.found, ed.find("alpha", true));
    try testing.expectEqual(@as(?[2]usize, .{ 0, 5 }), ed.selection());
    try testing.expectEqual(FindResult.found, ed.find("alpha", true));
    try testing.expectEqual(@as(?[2]usize, .{ 11, 16 }), ed.selection());
    try testing.expectEqual(FindResult.wrapped, ed.find("alpha", true));
    try testing.expectEqual(@as(?[2]usize, .{ 0, 5 }), ed.selection());
    try testing.expectEqual(FindResult.wrapped, ed.find("alpha", false));
    try testing.expectEqual(@as(?[2]usize, .{ 11, 16 }), ed.selection());
    try testing.expectEqual(FindResult.not_found, ed.find("delta", true));
}

test "save is atomic, keeps permissions and clears the modified flag" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "run.sh", .data = "echo hi\n" });
    {
        const f = try tmp.dir.openFile(io, "run.sh", .{});
        defer f.close(io);
        try f.setPermissions(io, .fromMode(0o755));
    }
    const path = try tmp.dir.realPathFileAlloc(io, "run.sh", testing.allocator);
    defer testing.allocator.free(path);

    var ed = try Editor.load(testing.allocator, io, path);
    defer ed.deinit();
    try ed.move(.doc_end, false, 0);
    try typeAll(&ed, "echo bye\n");
    try testing.expect(ed.isModified());
    try ed.save(io, path);
    try testing.expect(!ed.isModified());

    const data = try tmp.dir.readFileAlloc(io, "run.sh", testing.allocator, .limited(1024));
    defer testing.allocator.free(data);
    try testing.expectEqualStrings("echo hi\necho bye\n", data);
    const st = try tmp.dir.statFile(io, "run.sh", .{});
    try testing.expectEqual(@as(std.posix.mode_t, 0o755), st.permissions.toMode() & 0o777);
}

test "load of a missing file gives an empty buffer" {
    var ed = try Editor.load(testing.allocator, testing.io, "/nonexistent/zig-editor-missing.txt");
    defer ed.deinit();
    try testing.expectEqual(@as(usize, 0), ed.buf.len());
}
