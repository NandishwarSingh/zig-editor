const std = @import("std");
const vaxis = @import("vaxis");
const Workspace = @import("Workspace.zig");
const Agent = @import("Agent.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const panic = vaxis.panic_handler;

pub const std_options: std.Options = .{
    .log_level = .info,
    .logFn = fileLog,
};

const Event = union(enum) {
    key_press: vaxis.Key,
    mouse: vaxis.Mouse,
    winsize: vaxis.Winsize,
    paste: []const u8,
    tick,
    pane,
};

const reload_exit_code: u8 = 75;
const tick_ms = 500;

var log_file: ?Io.File = null;
var log_io: Io = undefined;
var log_offset: std.atomic.Value(u64) = .init(0);

fn fileLog(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    const file = log_file orelse return;
    var buf: [1024]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "{t}({t}): " ++ format ++ "\n", .{ level, scope } ++ args) catch return;
    const off = log_offset.fetchAdd(line.len, .monotonic);
    file.writePositionalAll(log_io, line, off) catch {};
}

const TabState = struct {
    path: []const u8,
    cursor: usize = 0,
    top: usize = 0,
};

const Session = struct {
    root: []const u8,
    tabs: []const TabState = &.{},
    active: usize = 0,
    focus: Workspace.Focus = .editor,
    mode: Workspace.Mode = .editor,
    show_tree: bool = true,
    tree_width: u16 = 30,
    show_term: bool = false,
    term_height: u16 = 12,
    expanded: []const []const u8 = &.{},
    tree_sel: usize = 0,
    tree_top: usize = 0,
    agents: []const []const u8 = &.{},
    agent_active: usize = 0,
    terms: usize = 0,
    term_active: usize = 0,
};

fn saveSession(ws: *Workspace, gpa: Allocator, path: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const tabs = try arena.alloc(TabState, ws.docs.items.len);
    for (ws.docs.items, tabs) |d, *t| t.* = .{ .path = d.path, .cursor = d.ed.cursor, .top = d.top };
    const agents = try arena.alloc([]const u8, ws.agents.items.len);
    for (ws.agents.items, agents) |a, *id| id.* = &a.id;
    const session: Session = .{
        .root = ws.tree.root,
        .tabs = tabs,
        .active = ws.active,
        .focus = ws.focus,
        .mode = ws.mode,
        .show_tree = ws.show_tree,
        .tree_width = ws.tree_width,
        .show_term = ws.show_term,
        .term_height = ws.term_height,
        .expanded = try ws.tree.expandedPaths(arena),
        .tree_sel = ws.tree.sel,
        .tree_top = ws.tree.top,
        .agents = agents,
        .agent_active = ws.agent_active,
        .terms = ws.terms.items.len,
        .term_active = ws.term_active,
    };
    const json = try std.json.Stringify.valueAlloc(arena, session, .{});
    const cwd = Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |dir| try cwd.createDirPath(ws.io, dir);
    try cwd.writeFile(ws.io, .{ .sub_path = path, .data = json });
}

fn restoreSession(gpa: Allocator, io: Io, path: []const u8) !Workspace {
    const data = try Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 20));
    defer gpa.free(data);
    const parsed = try std.json.parseFromSlice(Session, gpa, data, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const s = parsed.value;

    var ws = try Workspace.init(gpa, io, s.root);
    errdefer ws.deinit();
    for (s.expanded) |p| _ = try ws.tree.reveal(io, p, true);
    for (s.tabs) |t| {
        if (t.path.len == 0) continue;
        try ws.openFile(t.path);
        const d = ws.doc() orelse continue;
        d.ed.cursor = @min(t.cursor, d.ed.buf.len());
        d.top = t.top;
        d.follow = false;
    }
    ws.message = "";
    if (ws.docs.items.len > 0) ws.activate(@min(s.active, ws.docs.items.len - 1));
    if (ws.doc()) |d| d.follow = false;
    ws.focus = s.focus;
    ws.mode = s.mode;
    if (ws.focus == .terminal and !s.show_term) ws.focus = .editor;
    ws.show_tree = s.show_tree;
    ws.tree_width = s.tree_width;
    ws.show_term = s.show_term;
    ws.term_height = s.term_height;
    ws.tree.sel = @min(s.tree_sel, ws.tree.rows.items.len -| 1);
    ws.tree.top = s.tree_top;
    ws.tree_follow = false;
    for (s.agents) |id| {
        if (!Agent.validId(id)) continue;
        try ws.pending_agents.append(gpa, id[0..36].*);
    }
    ws.pending_agent_active = s.agent_active;
    ws.pending_terms = @min(s.terms, 9);
    ws.pending_term_active = s.term_active;
    return ws;
}

fn openWorkspace(gpa: Allocator, io: Io, arg: ?[]const u8) !Workspace {
    const cwd = Io.Dir.cwd();
    const here = try cwd.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(here);
    const target = arg orelse return Workspace.init(gpa, io, here);

    const real = cwd.realPathFileAlloc(io, target, gpa) catch |err| switch (err) {
        error.FileNotFound => {
            var ws = try Workspace.init(gpa, io, here);
            errdefer ws.deinit();
            const abs = if (std.fs.path.isAbsolute(target)) try gpa.dupe(u8, target) else try std.fs.path.join(gpa, &.{ here, target });
            defer gpa.free(abs);
            try ws.openFile(abs);
            return ws;
        },
        else => return err,
    };
    defer gpa.free(real);
    const st = try cwd.statFile(io, real, .{});
    if (st.kind == .directory) return Workspace.init(gpa, io, real);

    const inside = std.mem.startsWith(u8, real, here) and real.len > here.len and real[here.len] == '/';
    const root = if (inside) here else std.fs.path.dirname(real) orelse here;
    var ws = try Workspace.init(gpa, io, root);
    errdefer ws.deinit();
    try ws.openFile(real);
    return ws;
}

const Watch = struct {
    path: [:0]u8,
    mtime: i96,
    seen: i96,

    fn changed(w: *Watch, io: Io) bool {
        const st = Io.Dir.cwd().statFile(io, w.path, .{}) catch return false;
        const now = st.mtime.nanoseconds;
        if (now == w.mtime) return false;
        if (now != w.seen) {
            w.seen = now;
            return false;
        }
        return true;
    }
};

fn wakeLoop(ctx: *anyopaque) void {
    const loop: *vaxis.Loop(Event) = @ptrCast(@alignCast(ctx));
    _ = loop.tryPostEvent(.pane) catch false;
}

fn tickTask(io: Io, loop: *vaxis.Loop(Event)) void {
    while (true) {
        io.sleep(.fromMilliseconds(tick_ms), .awake) catch return;
        loop.postEvent(.tick) catch return;
    }
}

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();

    const home = init.environ_map.get("HOME") orelse return error.NoHome;
    const state_dir = try std.fs.path.join(arena, &.{ home, ".local", "state", "zig-editor" });
    const session_path = try std.fs.path.join(arena, &.{ state_dir, "session.json" });
    const log_path = try std.fs.path.join(arena, &.{ state_dir, "editor.log" });

    log_io = io;
    Io.Dir.cwd().createDirPath(io, state_dir) catch {};
    if (Io.Dir.createFileAbsolute(io, log_path, .{ .truncate = false })) |f| {
        log_offset.store(f.length(io) catch 0, .monotonic);
        log_file = f;
    } else |_| {}
    defer if (log_file) |f| {
        log_file = null;
        f.close(io);
    };

    const args = try init.minimal.args.toSlice(arena);
    var dev = false;
    var restore = false;
    var target: ?[]const u8 = null;
    for (args[1..]) |a| {
        if (std.mem.eql(u8, a, "--dev")) {
            dev = true;
        } else if (std.mem.eql(u8, a, "--restore")) {
            restore = true;
        } else target = a;
    }

    var ws = if (restore)
        restoreSession(gpa, io, session_path) catch |err| blk: {
            std.log.warn("restore failed: {t}", .{err});
            break :blk try openWorkspace(gpa, io, target);
        }
    else
        try openWorkspace(gpa, io, target);
    defer ws.deinit();
    std.log.info("start root={s} tabs={d} dev={} restore={}", .{ ws.tree.root, ws.docs.items.len, dev, restore });

    var watch: ?Watch = null;
    if (dev) {
        const exe = try std.process.executablePathAlloc(io, arena);
        const st = try Io.Dir.cwd().statFile(io, exe, .{});
        watch = .{ .path = exe, .mtime = st.mtime.nanoseconds, .seen = st.mtime.nanoseconds };
    }

    var tty_buf: [16 * 1024]u8 = undefined;
    var tty: vaxis.Tty = try .init(io, &tty_buf);
    defer tty.deinit();
    const writer = tty.writer();

    var vx = try vaxis.init(io, gpa, init.environ_map, .{});
    defer vx.deinit(gpa, writer);
    vx.setPasteAllocator(gpa);

    var loop: vaxis.Loop(Event) = .init(io, &tty, &vx);
    try loop.start();
    defer loop.stop();

    try vx.enterAltScreen(writer);
    try vx.queryTerminal(writer, .fromSeconds(1));
    try vx.setBracketedPaste(writer, true);
    try vx.setMouseMode(writer, true);
    try vx.setTitle(writer, ws.tree.rootName());
    ws.width_method = vx.screen.width_method;
    for (ws.docs.items) |d| d.ed.width_method = vx.screen.width_method;

    try init.environ_map.put("TERM", "xterm-256color");
    try init.environ_map.put("COLORTERM", "truecolor");
    _ = init.environ_map.swapRemove("CLAUDECODE");
    _ = init.environ_map.swapRemove("CLAUDE_CODE_ENTRYPOINT");
    const envp = try init.environ_map.createPosixBlock(arena, .{});
    ws.spawn_env = envp.slice.ptr;
    ws.shell = init.environ_map.get("SHELL") orelse "/bin/zsh";
    ws.home = home;
    ws.wake = .{ .ctx = &loop, .func = wakeLoop };
    ws.startPending();

    var ticker = try io.concurrent(tickTask, .{ io, &loop });
    defer ticker.cancel(io);

    var frame_arena: std.heap.ArenaAllocator = .init(gpa);
    defer frame_arena.deinit();

    try ws.draw(vx.window(), frame_arena.allocator());
    try vx.render(writer);

    var exit_code: u8 = 0;
    while (!ws.quit) {
        const first = try loop.nextEvent();
        const t0 = Io.Clock.awake.now(io);
        var input = false;
        var redraw = false;
        var pending: ?Event = first;
        while (pending) |ev| : (pending = try loop.tryEvent()) {
            const now_ms: i64 = @intCast(@divTrunc(Io.Clock.awake.now(io).nanoseconds, std.time.ns_per_ms));
            for (ws.docs.items) |d| d.ed.now_ms = now_ms;
            switch (ev) {
                .key_press => |key| {
                    try ws.handleKey(key);
                    input = true;
                },
                .mouse => |m| {
                    try ws.handleMouse(m);
                    input = true;
                },
                .paste => |text| {
                    defer gpa.free(text);
                    try ws.handlePaste(text);
                    input = true;
                },
                .winsize => |w| {
                    try vx.resize(gpa, writer, w);
                    redraw = true;
                },
                .pane => redraw = true,
                .tick => {
                    if (try ws.tick()) redraw = true;
                    if (watch) |*w| {
                        if (w.changed(io)) {
                            if (ws.anyModified() or ws.anyAgentBusy()) {
                                if (!ws.reload_waiting) redraw = true;
                                ws.reload_waiting = true;
                            } else {
                                saveSession(&ws, gpa, session_path) catch |err| std.log.err("save session: {t}", .{err});
                                std.log.info("new build, reloading", .{});
                                exit_code = reload_exit_code;
                                ws.quit = true;
                            }
                        }
                    }
                },
            }
            if (ws.quit) break;
        }
        if (ws.quit) break;
        if (ws.pollPanes()) redraw = true;
        if (!input and !redraw) continue;

        if (ws.clip_out) |text| {
            vx.copyToSystemClipboard(writer, text, gpa) catch |err| std.log.warn("clipboard: {t}", .{err});
            ws.clip_out = null;
        }
        _ = frame_arena.reset(.retain_capacity);
        try ws.draw(vx.window(), frame_arena.allocator());
        try vx.render(writer);
        if (input) {
            const us: u64 = @intCast(@divTrunc(t0.untilNow(io, .awake).toNanoseconds(), std.time.ns_per_us));
            ws.last_key_us = @intCast(@min(us, std.math.maxInt(u32)));
        }
    }
    return exit_code;
}

test {
    _ = @import("Buffer.zig");
    _ = @import("History.zig");
    _ = @import("Editor.zig");
    _ = @import("Tree.zig");
    _ = @import("Doc.zig");
    _ = @import("Workspace.zig");
    _ = @import("Pane.zig");
    _ = @import("Agent.zig");
}
