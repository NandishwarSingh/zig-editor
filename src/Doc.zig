const std = @import("std");
const vaxis = @import("vaxis");
const Editor = @import("Editor.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const Doc = @This();

ed: Editor,
path: []u8,
top: usize = 0,
left: usize = 0,
follow: bool = true,
rows: usize = 1,
cols: usize = 1,
gutter: usize = 0,

pub fn open(gpa: Allocator, io: Io, path: []const u8) !*Doc {
    const doc = try gpa.create(Doc);
    errdefer gpa.destroy(doc);
    const owned = try gpa.dupe(u8, path);
    errdefer gpa.free(owned);
    doc.* = .{ .ed = try Editor.load(gpa, io, path), .path = owned };
    return doc;
}

pub fn empty(gpa: Allocator) !*Doc {
    const doc = try gpa.create(Doc);
    errdefer gpa.destroy(doc);
    const owned = try gpa.dupe(u8, "");
    errdefer gpa.free(owned);
    doc.* = .{ .ed = try Editor.init(gpa, ""), .path = owned };
    return doc;
}

pub fn destroy(doc: *Doc) void {
    const gpa = doc.ed.gpa;
    doc.ed.deinit();
    gpa.free(doc.path);
    gpa.destroy(doc);
}

pub fn name(doc: *const Doc) []const u8 {
    return std.fs.path.basename(doc.path);
}

pub fn setPath(doc: *Doc, path: []const u8) Allocator.Error!void {
    const owned = try doc.ed.gpa.dupe(u8, path);
    doc.ed.gpa.free(doc.path);
    doc.path = owned;
}

pub fn scrollToCursor(doc: *Doc) Allocator.Error!void {
    const ed = &doc.ed;
    const line = ed.buf.lineOf(ed.cursor);
    if (line < doc.top) doc.top = line;
    if (line >= doc.top + doc.rows) doc.top = line + 1 - doc.rows;
    const col = try ed.colOf(ed.cursor);
    if (col < doc.left) doc.left = col;
    if (col >= doc.left + doc.cols) doc.left = col + 1 - doc.cols;
}

pub fn scroll(doc: *Doc, delta: isize) void {
    const last = doc.ed.buf.lineCount() -| 1;
    if (delta < 0) {
        doc.top -|= @abs(delta);
    } else {
        doc.top = @min(doc.top + @as(usize, @intCast(delta)), last);
    }
    doc.follow = false;
}

pub fn posAt(doc: *Doc, row: usize, col: usize) Allocator.Error!?usize {
    if (row >= doc.rows or col < doc.gutter) return null;
    const line = @min(doc.top + row, doc.ed.buf.lineCount() - 1);
    return try doc.ed.posAtCol(line, doc.left + col - doc.gutter);
}

pub fn draw(doc: *Doc, win: vaxis.Window, arena: Allocator, show_cursor: bool) Allocator.Error!void {
    const ed = &doc.ed;
    const lines = ed.buf.lineCount();
    var digits: usize = 1;
    var n = lines;
    while (n >= 10) : (n /= 10) digits += 1;
    doc.gutter = digits + 2;
    doc.rows = @max(win.height, 1);
    doc.cols = @max(win.width -| doc.gutter, 1);
    if (doc.follow) try doc.scrollToCursor();

    const sel = ed.selection();
    const dim: vaxis.Style = .{ .dim = true };
    const current: vaxis.Style = .{ .fg = .{ .index = 3 }, .bold = true };
    const selected: vaxis.Style = .{ .reverse = true };
    const cur_line = ed.buf.lineOf(ed.cursor);

    var row: usize = 0;
    while (row < win.height) : (row += 1) {
        const line = doc.top + row;
        if (line >= lines) break;
        const y: u16 = @intCast(row);
        const num = try std.fmt.allocPrint(arena, "{d: >[1]} ", .{ line + 1, digits + 1 });
        _ = win.printSegment(.{ .text = num, .style = if (line == cur_line) current else dim }, .{ .row_offset = y, .wrap = .none });

        const start = ed.buf.lineStart(line);
        const end = ed.buf.lineEnd(line);
        const bytes = try arena.alloc(u8, end - start);
        ed.buf.copyRange(start, end, bytes);

        var it = vaxis.unicode.graphemeIterator(bytes);
        var col: usize = 0;
        while (it.next()) |g| {
            const gb = g.bytes(bytes);
            const w = ed.cellWidth(gb, col);
            defer col += w;
            if (col < doc.left) continue;
            const x = col - doc.left;
            if (x + w > doc.cols) break;
            const pos = start + g.start;
            const in_sel = if (sel) |s| pos >= s[0] and pos < s[1] else false;
            const style: vaxis.Style = if (in_sel) selected else .{};
            const sx: u16 = @intCast(doc.gutter + x);
            if (gb[0] == '\t') {
                var k: usize = 0;
                while (k < w) : (k += 1) win.writeCell(sx + @as(u16, @intCast(k)), y, .{ .char = .{ .grapheme = " ", .width = 1 }, .style = style });
            } else if (gb[0] < 0x20 or gb[0] == 0x7f) {
                win.writeCell(sx, y, .{ .char = .{ .grapheme = "?", .width = 1 }, .style = .{ .reverse = !in_sel, .dim = true } });
            } else {
                win.writeCell(sx, y, .{ .char = .{ .grapheme = gb, .width = @intCast(w) }, .style = style });
            }
        }
        if (sel) |s| {
            if (end >= s[0] and end < s[1] and col >= doc.left and col - doc.left < doc.cols)
                win.writeCell(@intCast(doc.gutter + col - doc.left), y, .{ .char = .{ .grapheme = " ", .width = 1 }, .style = selected });
        }
    }

    if (!show_cursor) return;
    const cur_col = try ed.colOf(ed.cursor);
    if (cur_line >= doc.top and cur_line < doc.top + doc.rows and cur_col >= doc.left and cur_col - doc.left < doc.cols)
        win.showCursor(@intCast(doc.gutter + cur_col - doc.left), @intCast(cur_line - doc.top));
}
