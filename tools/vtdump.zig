const std = @import("std");
const c = @import("vt");

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 4 and args.len != 5) {
        std.log.err("usage: vtdump <bytes-file> <cols> <rows> [html]", .{});
        return 2;
    }
    const html = args.len == 5 and std.mem.eql(u8, args[4], "html");
    const data = try std.Io.Dir.cwd().readFileAlloc(io, args[1], gpa, .limited(64 << 20));
    defer gpa.free(data);
    const cols = try std.fmt.parseInt(u16, args[2], 10);
    const rows = try std.fmt.parseInt(u16, args[3], 10);

    var term: c.GhosttyTerminal = null;
    if (c.ghostty_terminal_new(null, &term, cols, rows) != c.GHOSTTY_SUCCESS) return error.TerminalNew;
    defer c.ghostty_terminal_free(term);
    c.ghostty_terminal_vt_write(term, data.ptr, data.len);

    var fmt: c.GhosttyFormatter = null;
    if (c.ghostty_formatter_terminal_new(null, &fmt, term) != c.GHOSTTY_SUCCESS) return error.FormatterNew;
    defer c.ghostty_formatter_free(fmt);
    if (html) {
        const emit: c.GhosttyFormatterFormat = c.GHOSTTY_FORMATTER_FORMAT_HTML;
        const trim = false;
        if (c.ghostty_formatter_set(fmt, c.GHOSTTY_FORMATTER_OPT_EMIT, &emit) != c.GHOSTTY_SUCCESS) return error.FormatterSet;
        if (c.ghostty_formatter_set(fmt, c.GHOSTTY_FORMATTER_OPT_TRIM, &trim) != c.GHOSTTY_SUCCESS) return error.FormatterSet;
    }
    const per_cell: usize = if (html) 256 else 8;
    const out = try gpa.alloc(u8, @as(usize, cols) * rows * per_cell + rows);
    defer gpa.free(out);
    var written: usize = 0;
    if (c.ghostty_formatter_format_buf(fmt, out.ptr, out.len, &written) != c.GHOSTTY_SUCCESS) return error.Format;

    var buf: [4096]u8 = undefined;
    var w: std.Io.File.Writer = .initStreaming(.stdout(), io, &buf);
    try w.interface.writeAll(out[0..written]);
    try w.interface.writeAll("\n");
    try w.interface.flush();
    return 0;
}
