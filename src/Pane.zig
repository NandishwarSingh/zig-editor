const std = @import("std");
const vaxis = @import("vaxis");
const c = @import("vt");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const Pane = @This();

pub const Progress = enum(u8) { none, working, done, err, paused };

pub const Wake = struct {
    ctx: *anyopaque,
    func: *const fn (*anyopaque) void,
};

pub const Env = [*:null]const ?[*:0]const u8;

const scrollback_lines: usize = 10_000;
const bracketed_paste_mode: c.GhosttyMode = 2004;

const Winsize = extern struct {
    ws_row: u16,
    ws_col: u16,
    ws_xpixel: u16,
    ws_ypixel: u16,
};

const TIOCSWINSZ: c_ulong = 0x80087467;
const SIGHUP: c_int = 1;
const SIGKILL: c_int = 9;
const WNOHANG: c_int = 1;

extern "c" fn forkpty(amaster: *c_int, name: ?[*]u8, termp: ?*const anyopaque, winp: ?*const Winsize) c_int;
extern "c" fn execve(path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) c_int;
extern "c" fn chdir(path: [*:0]const u8) c_int;
extern "c" fn _exit(code: c_int) noreturn;
extern "c" fn ioctl(fd: c_int, request: c_ulong, ...) c_int;
extern "c" fn kill(pid: c_int, sig: c_int) c_int;
extern "c" fn waitpid(pid: c_int, status: ?*c_int, options: c_int) c_int;

gpa: Allocator,
io: Io,
term: c.GhosttyTerminal = null,
master: Io.File = undefined,
pid: c_int = -1,
mutex: Io.Mutex = .init,
reader: ?Io.Future(void) = null,
wake: Wake,
wake_pending: std.atomic.Value(bool) = .init(false),
exited: std.atomic.Value(bool) = .init(false),
bells: std.atomic.Value(u32) = .init(0),
notifications: std.atomic.Value(u32) = .init(0),
output: std.atomic.Value(u32) = .init(0),
progress: std.atomic.Value(u8) = .init(@backingInt(Progress.none)),
cols: u16,
rows: u16,
enc: c.GhosttyKeyEncoder = null,
kev: c.GhosttyKeyEvent = null,
state: c.GhosttyRenderState = null,
row_it: c.GhosttyRenderStateRowIterator = null,
cells: c.GhosttyRenderStateRowCells = null,
draw_arena: std.heap.ArenaAllocator,

fn check(r: c.GhosttyResult, what: []const u8) !void {
    if (r == c.GHOSTTY_SUCCESS) return;
    std.log.err("ghostty {s} failed: {d}", .{ what, r });
    return error.GhosttyCall;
}

pub fn spawn(gpa: Allocator, io: Io, argv: []const []const u8, cwd: []const u8, env: Env, cols: u16, rows: u16, wake: Wake) !*Pane {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var argv_z = try arena.alloc(?[*:0]const u8, argv.len + 2);
    argv_z[0] = "env";
    for (argv, 1..) |a, i| argv_z[i] = try arena.dupeSentinel(u8, a, 0);
    argv_z[argv.len + 1] = null;
    const argv_ptr: [*:null]const ?[*:0]const u8 = @ptrCast(argv_z.ptr);
    const cwd_z = try arena.dupeSentinel(u8, cwd, 0);

    const p = try gpa.create(Pane);
    p.* = .{ .gpa = gpa, .io = io, .wake = wake, .cols = @max(cols, 2), .rows = @max(rows, 1), .draw_arena = .init(gpa) };
    errdefer p.destroyParts();

    try check(c.ghostty_terminal_new(null, &p.term, p.cols, p.rows), "terminal_new");
    const lines: usize = scrollback_lines;
    try check(c.ghostty_terminal_set(p.term, c.GHOSTTY_TERMINAL_OPT_USERDATA, @ptrCast(p)), "set userdata");
    try check(c.ghostty_terminal_set(p.term, c.GHOSTTY_TERMINAL_OPT_WRITE_PTY, @ptrCast(&onWritePty)), "set write_pty");
    try check(c.ghostty_terminal_set(p.term, c.GHOSTTY_TERMINAL_OPT_BELL, @ptrCast(&onBell)), "set bell");
    try check(c.ghostty_terminal_set(p.term, c.GHOSTTY_TERMINAL_OPT_DESKTOP_NOTIFICATION, @ptrCast(&onNotification)), "set notification");
    try check(c.ghostty_terminal_set(p.term, c.GHOSTTY_TERMINAL_OPT_PROGRESS_REPORT, @ptrCast(&onProgress)), "set progress");
    try check(c.ghostty_terminal_set(p.term, c.GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_LINES, @ptrCast(&lines)), "set scrollback");
    try check(c.ghostty_key_encoder_new(null, &p.enc), "key_encoder_new");
    try check(c.ghostty_key_event_new(null, &p.kev), "key_event_new");
    try check(c.ghostty_render_state_new(null, &p.state), "render_state_new");
    try check(c.ghostty_render_state_row_iterator_new(null, &p.row_it), "row_iterator_new");
    try check(c.ghostty_render_state_row_cells_new(null, &p.cells), "row_cells_new");

    var master_fd: c_int = -1;
    const ws: Winsize = .{ .ws_row = p.rows, .ws_col = p.cols, .ws_xpixel = 0, .ws_ypixel = 0 };
    const pid = forkpty(&master_fd, null, null, &ws);
    if (pid < 0) return error.ForkPtyFailed;
    if (pid == 0) {
        _ = chdir(cwd_z.ptr);
        _ = execve("/usr/bin/env", argv_ptr, env);
        _exit(127);
    }
    p.pid = pid;
    p.master = .{ .handle = master_fd, .flags = .{ .nonblocking = false } };
    p.reader = io.concurrent(readerTask, .{p}) catch |err| {
        p.stopChild();
        return err;
    };
    return p;
}

pub fn destroy(p: *Pane) void {
    p.stopChild();
    p.destroyParts();
}

fn stopChild(p: *Pane) void {
    if (p.pid > 0) _ = kill(p.pid, SIGHUP);
    if (p.reader) |*r| r.cancel(p.io);
    p.reader = null;
    if (p.pid > 0) {
        var status: c_int = 0;
        var reaped = false;
        for (0..20) |_| {
            if (waitpid(p.pid, &status, WNOHANG) != 0) {
                reaped = true;
                break;
            }
            p.io.sleep(.fromMilliseconds(5), .awake) catch break;
        }
        if (!reaped) {
            _ = kill(p.pid, SIGKILL);
            _ = waitpid(p.pid, &status, 0);
        }
        p.master.close(p.io);
        p.pid = -1;
    }
}

fn destroyParts(p: *Pane) void {
    if (p.cells != null) c.ghostty_render_state_row_cells_free(p.cells);
    if (p.row_it != null) c.ghostty_render_state_row_iterator_free(p.row_it);
    if (p.state != null) c.ghostty_render_state_free(p.state);
    if (p.kev != null) c.ghostty_key_event_free(p.kev);
    if (p.enc != null) c.ghostty_key_encoder_free(p.enc);
    if (p.term != null) c.ghostty_terminal_free(p.term);
    p.draw_arena.deinit();
    p.gpa.destroy(p);
}

fn notify(p: *Pane) void {
    if (!p.wake_pending.swap(true, .acq_rel)) p.wake.func(p.wake.ctx);
}

pub fn takeWake(p: *Pane) bool {
    return p.wake_pending.swap(false, .acq_rel);
}

fn readerTask(p: *Pane) void {
    var buf: [16 * 1024]u8 = undefined;
    var reader = p.master.readerStreaming(p.io, &buf);
    while (true) {
        const data = reader.interface.peekGreedy(1) catch break;
        p.mutex.lockUncancelable(p.io);
        c.ghostty_terminal_vt_write(p.term, data.ptr, data.len);
        p.mutex.unlock(p.io);
        reader.interface.toss(data.len);
        _ = p.output.fetchAdd(1, .monotonic);
        p.notify();
    }
    p.exited.store(true, .release);
    p.notify();
}

fn writePty(p: *Pane, bytes: []const u8) void {
    p.master.writeStreamingAll(p.io, bytes) catch |err| std.log.warn("pty write: {t}", .{err});
}

fn onWritePty(_: c.GhosttyTerminal, userdata: ?*anyopaque, data: [*c]const u8, len: usize) callconv(.c) void {
    const p: *Pane = @ptrCast(@alignCast(userdata.?));
    p.writePty(data[0..len]);
}

fn onBell(_: c.GhosttyTerminal, userdata: ?*anyopaque) callconv(.c) void {
    const p: *Pane = @ptrCast(@alignCast(userdata.?));
    _ = p.bells.fetchAdd(1, .monotonic);
}

fn onNotification(_: c.GhosttyTerminal, userdata: ?*anyopaque, _: [*c]const c.GhosttyTerminalDesktopNotification) callconv(.c) void {
    const p: *Pane = @ptrCast(@alignCast(userdata.?));
    _ = p.notifications.fetchAdd(1, .monotonic);
}

fn onProgress(_: c.GhosttyTerminal, userdata: ?*anyopaque, report: [*c]const c.GhosttyTerminalProgressReport) callconv(.c) void {
    const p: *Pane = @ptrCast(@alignCast(userdata.?));
    const state: Progress = switch (report.*.state) {
        c.GHOSTTY_TERMINAL_PROGRESS_STATE_SET, c.GHOSTTY_TERMINAL_PROGRESS_STATE_INDETERMINATE => .working,
        c.GHOSTTY_TERMINAL_PROGRESS_STATE_ERROR => .err,
        c.GHOSTTY_TERMINAL_PROGRESS_STATE_PAUSE => .paused,
        else => .done,
    };
    p.progress.store(@backingInt(state), .monotonic);
}

pub fn title(p: *Pane, buf: []u8) []const u8 {
    var s: c.GhosttyString = .{ .ptr = null, .len = 0 };
    p.mutex.lockUncancelable(p.io);
    defer p.mutex.unlock(p.io);
    if (c.ghostty_terminal_get(p.term, c.GHOSTTY_TERMINAL_DATA_TITLE, @ptrCast(&s)) != c.GHOSTTY_SUCCESS) return "";
    if (s.ptr == null or s.len == 0) return "";
    const n = @min(s.len, buf.len);
    @memcpy(buf[0..n], s.ptr[0..n]);
    return buf[0..n];
}

pub fn resize(p: *Pane, cols: u16, rows: u16) !void {
    const cc = @max(cols, 2);
    const rr = @max(rows, 1);
    if (cc == p.cols and rr == p.rows) return;
    p.cols = cc;
    p.rows = rr;
    p.mutex.lockUncancelable(p.io);
    const r = c.ghostty_terminal_resize(p.term, cc, rr, 0, 0);
    p.mutex.unlock(p.io);
    try check(r, "terminal_resize");
    const ws: Winsize = .{ .ws_row = rr, .ws_col = cc, .ws_xpixel = 0, .ws_ypixel = 0 };
    if (p.pid > 0) _ = ioctl(p.master.handle, TIOCSWINSZ, &ws);
}

fn ghosttyKey(cp: u21) c.GhosttyKey {
    const K = vaxis.Key;
    const v: c_int = switch (cp) {
        'a'...'z' => c.GHOSTTY_KEY_A + (cp - 'a'),
        'A'...'Z' => c.GHOSTTY_KEY_A + (cp - 'A'),
        '0'...'9' => c.GHOSTTY_KEY_DIGIT_0 + (cp - '0'),
        '`' => c.GHOSTTY_KEY_BACKQUOTE,
        '\\' => c.GHOSTTY_KEY_BACKSLASH,
        '[' => c.GHOSTTY_KEY_BRACKET_LEFT,
        ']' => c.GHOSTTY_KEY_BRACKET_RIGHT,
        ',' => c.GHOSTTY_KEY_COMMA,
        '=' => c.GHOSTTY_KEY_EQUAL,
        '-' => c.GHOSTTY_KEY_MINUS,
        '.' => c.GHOSTTY_KEY_PERIOD,
        '\'' => c.GHOSTTY_KEY_QUOTE,
        ';' => c.GHOSTTY_KEY_SEMICOLON,
        '/' => c.GHOSTTY_KEY_SLASH,
        K.space => c.GHOSTTY_KEY_SPACE,
        K.enter => c.GHOSTTY_KEY_ENTER,
        K.tab => c.GHOSTTY_KEY_TAB,
        K.backspace => c.GHOSTTY_KEY_BACKSPACE,
        K.escape => c.GHOSTTY_KEY_ESCAPE,
        K.insert => c.GHOSTTY_KEY_INSERT,
        K.delete => c.GHOSTTY_KEY_DELETE,
        K.left => c.GHOSTTY_KEY_ARROW_LEFT,
        K.right => c.GHOSTTY_KEY_ARROW_RIGHT,
        K.up => c.GHOSTTY_KEY_ARROW_UP,
        K.down => c.GHOSTTY_KEY_ARROW_DOWN,
        K.page_up => c.GHOSTTY_KEY_PAGE_UP,
        K.page_down => c.GHOSTTY_KEY_PAGE_DOWN,
        K.home => c.GHOSTTY_KEY_HOME,
        K.end => c.GHOSTTY_KEY_END,
        K.f1...K.f12 => c.GHOSTTY_KEY_F1 + (cp - K.f1),
        else => c.GHOSTTY_KEY_UNIDENTIFIED,
    };
    return @intCast(v);
}

fn ghosttyMods(m: vaxis.Key.Modifiers) c.GhosttyMods {
    var out: c.GhosttyMods = 0;
    if (m.shift) out |= c.GHOSTTY_MODS_SHIFT;
    if (m.ctrl) out |= c.GHOSTTY_MODS_CTRL;
    if (m.alt) out |= c.GHOSTTY_MODS_ALT;
    if (m.super) out |= c.GHOSTTY_MODS_SUPER;
    if (m.caps_lock) out |= c.GHOSTTY_MODS_CAPS_LOCK;
    return out;
}

fn scrollToBottomLocked(p: *Pane) void {
    var bottom: c.GhosttyTerminalScrollViewport = std.mem.zeroes(c.GhosttyTerminalScrollViewport);
    bottom.tag = c.GHOSTTY_TERMINAL_SCROLL_VIEWPORT_BOTTOM;
    _ = c.ghostty_terminal_scroll_viewport(p.term, bottom);
}

pub fn sendKey(p: *Pane, key: vaxis.Key) !void {
    const base: u21 = key.base_layout_codepoint orelse key.codepoint;
    _ = c.ghostty_key_event_set_action(p.kev, c.GHOSTTY_KEY_ACTION_PRESS);
    _ = c.ghostty_key_event_set_key(p.kev, ghosttyKey(base));
    _ = c.ghostty_key_event_set_mods(p.kev, ghosttyMods(key.mods));
    _ = c.ghostty_key_event_set_unshifted_codepoint(p.kev, if (base < 0xE000 or base > 0xF8FF) base else 0);
    const text = key.text orelse "";
    _ = c.ghostty_key_event_set_utf8(p.kev, .{ .ptr = text.ptr, .len = text.len });

    var out: [128]u8 = undefined;
    var written: usize = 0;
    p.mutex.lockUncancelable(p.io);
    defer p.mutex.unlock(p.io);
    try check(c.ghostty_key_encoder_set_from_terminal(p.enc, p.term), "key_encoder_set_from_terminal");
    try check(c.ghostty_key_encoder_encode(p.enc, p.kev, &out, out.len, &written), "key_encoder_encode");
    if (written > 0) p.writePty(out[0..written]);
    p.scrollToBottomLocked();
}

pub fn sendPaste(p: *Pane, text: []const u8) !void {
    var mode: c.GhosttyTerminalModeConfig = .{ .mode = bracketed_paste_mode, .value = false };
    p.mutex.lockUncancelable(p.io);
    _ = c.ghostty_terminal_get(p.term, c.GHOSTTY_TERMINAL_DATA_MODE, @ptrCast(&mode));
    p.mutex.unlock(p.io);

    const copy = try p.gpa.dupe(u8, text);
    defer p.gpa.free(copy);
    var written: usize = 0;
    const need = c.ghostty_paste_encode(copy.ptr, copy.len, mode.value, null, 0, &written);
    if (need != c.GHOSTTY_OUT_OF_SPACE and need != c.GHOSTTY_SUCCESS) return check(need, "paste_encode size");
    const out = try p.gpa.alloc(u8, written);
    defer p.gpa.free(out);
    try check(c.ghostty_paste_encode(copy.ptr, copy.len, mode.value, out.ptr, out.len, &written), "paste_encode");
    p.mutex.lockUncancelable(p.io);
    defer p.mutex.unlock(p.io);
    p.writePty(out[0..written]);
    p.scrollToBottomLocked();
}

pub fn scroll(p: *Pane, delta: isize) void {
    var sv: c.GhosttyTerminalScrollViewport = std.mem.zeroes(c.GhosttyTerminalScrollViewport);
    sv.tag = c.GHOSTTY_TERMINAL_SCROLL_VIEWPORT_DELTA;
    sv.value.delta = delta;
    p.mutex.lockUncancelable(p.io);
    defer p.mutex.unlock(p.io);
    _ = c.ghostty_terminal_scroll_viewport(p.term, sv);
}

fn rgb(v: c.GhosttyColorRgb) vaxis.Color {
    return .{ .rgb = .{ v.r, v.g, v.b } };
}

pub fn draw(p: *Pane, win: vaxis.Window, show_cursor: bool) !void {
    _ = p.draw_arena.reset(.retain_capacity);
    const ar = p.draw_arena.allocator();

    p.mutex.lockUncancelable(p.io);
    const upd = c.ghostty_render_state_update(p.state, p.term);
    p.mutex.unlock(p.io);
    try check(upd, "render_state_update");

    try check(c.ghostty_render_state_get(p.state, c.GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR, @ptrCast(&p.row_it)), "row_iterator");
    var y: u16 = 0;
    while (c.ghostty_render_state_row_iterator_next(p.row_it)) : (y += 1) {
        if (y >= win.height) break;
        try check(c.ghostty_render_state_row_get(p.row_it, c.GHOSTTY_RENDER_STATE_ROW_DATA_CELLS, @ptrCast(&p.cells)), "row_cells");
        var x: u16 = 0;
        while (c.ghostty_render_state_row_cells_next(p.cells)) : (x += 1) {
            if (x >= win.width) break;
            var raw: c.GhosttyCell = undefined;
            _ = c.ghostty_render_state_row_cells_get(p.cells, c.GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_RAW, &raw);
            var wide: c.GhosttyCellWide = c.GHOSTTY_CELL_WIDE_NARROW;
            _ = c.ghostty_cell_get(raw, c.GHOSTTY_CELL_DATA_WIDE, &wide);
            if (wide == c.GHOSTTY_CELL_WIDE_SPACER_TAIL) continue;

            var style: c.GhosttyStyle = std.mem.zeroes(c.GhosttyStyle);
            _ = c.ghostty_render_state_row_cells_get(p.cells, c.GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_STYLE, &style);
            var fg: c.GhosttyColorRgb = undefined;
            var bg: c.GhosttyColorRgb = undefined;
            const has_fg = c.ghostty_render_state_row_cells_get(p.cells, c.GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_FG_COLOR, &fg) == c.GHOSTTY_SUCCESS;
            const has_bg = c.ghostty_render_state_row_cells_get(p.cells, c.GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_BG_COLOR, &bg) == c.GHOSTTY_SUCCESS;

            var gbuf: [64]u8 = undefined;
            var gb: c.GhosttyBuffer = .{ .ptr = &gbuf, .cap = gbuf.len, .len = 0 };
            const gr = c.ghostty_render_state_row_cells_get(p.cells, c.GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_UTF8, &gb);
            const grapheme: []const u8 = if (gr == c.GHOSTTY_SUCCESS and gb.len > 0) try ar.dupe(u8, gbuf[0..gb.len]) else " ";

            const flags = style.flags;
            const ul_bits = (flags >> 8) & 0x7;
            win.writeCell(x, y, .{
                .char = .{ .grapheme = grapheme, .width = if (wide == c.GHOSTTY_CELL_WIDE_WIDE) 2 else 1 },
                .style = .{
                    .fg = if (has_fg) rgb(fg) else .default,
                    .bg = if (has_bg) rgb(bg) else .default,
                    .bold = flags & c.GHOSTTY_STYLE_FLAG_BOLD != 0,
                    .italic = flags & c.GHOSTTY_STYLE_FLAG_ITALIC != 0,
                    .dim = flags & c.GHOSTTY_STYLE_FLAG_FAINT != 0,
                    .reverse = flags & c.GHOSTTY_STYLE_FLAG_INVERSE != 0,
                    .strikethrough = flags & c.GHOSTTY_STYLE_FLAG_STRIKETHROUGH != 0,
                    .ul_style = if (ul_bits != 0) .single else .off,
                },
            });
        }
    }

    if (!show_cursor) return;
    var has_cursor = false;
    var visible = false;
    var cx: u16 = 0;
    var cy: u16 = 0;
    _ = c.ghostty_render_state_get(p.state, c.GHOSTTY_RENDER_STATE_DATA_CURSOR_VIEWPORT_HAS_VALUE, &has_cursor);
    _ = c.ghostty_render_state_get(p.state, c.GHOSTTY_RENDER_STATE_DATA_CURSOR_VISIBLE, &visible);
    if (has_cursor and visible) {
        _ = c.ghostty_render_state_get(p.state, c.GHOSTTY_RENDER_STATE_DATA_CURSOR_VIEWPORT_X, &cx);
        _ = c.ghostty_render_state_get(p.state, c.GHOSTTY_RENDER_STATE_DATA_CURSOR_VIEWPORT_Y, &cy);
        if (cx < win.width and cy < win.height) win.showCursor(cx, cy);
    }
}

const testing = std.testing;

test "key mapping covers letters, digits and specials" {
    try testing.expectEqual(@as(c.GhosttyKey, @intCast(c.GHOSTTY_KEY_A)), ghosttyKey('a'));
    try testing.expectEqual(@as(c.GhosttyKey, @intCast(c.GHOSTTY_KEY_Z)), ghosttyKey('Z'));
    try testing.expectEqual(@as(c.GhosttyKey, @intCast(c.GHOSTTY_KEY_DIGIT_9)), ghosttyKey('9'));
    try testing.expectEqual(@as(c.GhosttyKey, @intCast(c.GHOSTTY_KEY_ENTER)), ghosttyKey(vaxis.Key.enter));
    try testing.expectEqual(@as(c.GhosttyKey, @intCast(c.GHOSTTY_KEY_UNIDENTIFIED)), ghosttyKey(0x1F600));
}

fn noWake(_: *anyopaque) void {}

test "a shell pane runs a command, shows its output, and exits" {
    const io = testing.io;
    const gpa = testing.allocator;
    var dummy: u8 = 0;
    const env: Env = &[_:null]?[*:0]const u8{ "TERM=xterm-256color", "PATH=/usr/bin:/bin" };
    const p = try spawn(gpa, io, &.{ "/bin/sh", "-c", "printf 'pane-ok'; sleep 0.2" }, "/", env, 40, 5, .{ .ctx = &dummy, .func = noWake });
    defer p.destroy();
    var waited: usize = 0;
    while (!p.exited.load(.acquire) and waited < 200) : (waited += 1) try io.sleep(.fromMilliseconds(10), .awake);
    try testing.expect(p.exited.load(.acquire));
    var x: u16 = 0;
    try check(c.ghostty_terminal_get(p.term, c.GHOSTTY_TERMINAL_DATA_CURSOR_X, &x), "cursor_x");
    try testing.expectEqual(@as(u16, 7), x);
    try testing.expect(p.output.load(.monotonic) > 0);
}

test "a pane reports the title a program sets" {
    const io = testing.io;
    const gpa = testing.allocator;
    var dummy: u8 = 0;
    const env: Env = &[_:null]?[*:0]const u8{ "TERM=xterm-256color", "PATH=/usr/bin:/bin" };
    const p = try spawn(gpa, io, &.{ "/bin/sh", "-c", "printf '\\033]0;my title\\007'; sleep 0.2" }, "/", env, 40, 5, .{ .ctx = &dummy, .func = noWake });
    defer p.destroy();
    var waited: usize = 0;
    while (!p.exited.load(.acquire) and waited < 200) : (waited += 1) try io.sleep(.fromMilliseconds(10), .awake);
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("my title", p.title(&buf));
}
