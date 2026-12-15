const std = @import("std");
const vaxis = @import("vaxis");
const Doc = @import("Doc.zig");
const Tree = @import("Tree.zig");
const Pane = @import("Pane.zig");
const Agent = @import("Agent.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Key = vaxis.Key;

const Workspace = @This();

pub const Focus = enum { tree, editor, terminal };
pub const Mode = enum { editor, ai };
pub const PromptKind = enum { find, find_back, goto_line, save_as, open, close_confirm, quit_confirm };
const Drag = enum { none, tree_edge, term_edge, text };
const Tone = enum { info, err };

const Rect = struct {
    x: u16 = 0,
    y: u16 = 0,
    w: u16 = 0,
    h: u16 = 0,

    fn contains(r: Rect, col: u16, row: u16) bool {
        return col >= r.x and col < r.x + r.w and row >= r.y and row < r.y + r.h;
    }
};

const Span = struct { x0: u16, x1: u16 };

gpa: Allocator,
io: Io,
tree: Tree,
docs: std.ArrayList(*Doc) = .empty,
active: usize = 0,
focus: Focus = .editor,
mode: Mode = .editor,
show_tree: bool = true,
tree_width: u16 = 30,
show_term: bool = false,
term_height: u16 = 12,
show_help: bool = false,
tree_follow: bool = true,
drag: Drag = .none,
prompt: ?PromptKind = null,
input: std.ArrayList(u8) = .empty,
last_find: std.ArrayList(u8) = .empty,
message_buf: [256]u8 = undefined,
message: []const u8 = "",
tone: Tone = .info,
quit: bool = false,
close_after_save: bool = false,
clip_out: ?[]const u8 = null,
last_key_us: u32 = 0,
width_method: vaxis.gwidth.Method = .unicode,
reload_waiting: bool = false,
terms: std.ArrayList(*Pane) = .empty,
term_active: usize = 0,
agents: std.ArrayList(*Agent) = .empty,
agent_active: usize = 0,
pending_agents: std.ArrayList([36]u8) = .empty,
pending_agent_active: usize = 0,
pending_terms: usize = 0,
pending_term_active: usize = 0,
spawn_env: ?Pane.Env = null,
shell: []const u8 = "/bin/zsh",
home: []const u8 = "",
wake: ?Pane.Wake = null,

r_tree: Rect = .{},
r_tabs: Rect = .{},
r_text: Rect = .{},
r_term: Rect = .{},
term_bar_row: ?u16 = null,
tree_edge_col: ?u16 = null,
body_h: u16 = 0,
tab_spans: std.ArrayList(Span) = .empty,
term_spans: std.ArrayList(Span) = .empty,
r_mode_editor: Rect = .{},
r_mode_ai: Rect = .{},
r_term_tab: Rect = .{},
screen_h: u16 = 0,

pub fn init(gpa: Allocator, io: Io, root: []const u8) !Workspace {
    return .{ .gpa = gpa, .io = io, .tree = try Tree.init(gpa, io, root) };
}

pub fn deinit(ws: *Workspace) void {
    for (ws.terms.items) |p| p.destroy();
    ws.terms.deinit(ws.gpa);
    for (ws.agents.items) |a| a.destroy(ws.gpa);
    ws.agents.deinit(ws.gpa);
    ws.pending_agents.deinit(ws.gpa);
    for (ws.docs.items) |d| d.destroy();
    ws.docs.deinit(ws.gpa);
    ws.tree.deinit();
    ws.input.deinit(ws.gpa);
    ws.last_find.deinit(ws.gpa);
    ws.tab_spans.deinit(ws.gpa);
    ws.term_spans.deinit(ws.gpa);
}

pub fn say(ws: *Workspace, comptime fmt: []const u8, args: anytype) void {
    ws.message = std.fmt.bufPrint(&ws.message_buf, fmt, args) catch ws.message_buf[0..];
    ws.tone = .info;
}

pub fn fail(ws: *Workspace, comptime fmt: []const u8, args: anytype) void {
    ws.say(fmt, args);
    ws.tone = .err;
}

pub fn doc(ws: *Workspace) ?*Doc {
    if (ws.docs.items.len == 0) return null;
    return ws.docs.items[ws.active];
}

pub fn agent(ws: *Workspace) ?*Agent {
    if (ws.agents.items.len == 0) return null;
    return ws.agents.items[ws.agent_active];
}

pub fn term(ws: *Workspace) ?*Pane {
    if (ws.terms.items.len == 0) return null;
    return ws.terms.items[ws.term_active];
}

pub fn anyModified(ws: *const Workspace) bool {
    for (ws.docs.items) |d| {
        if (d.ed.isModified()) return true;
    }
    return false;
}

pub fn anyAgentBusy(ws: *const Workspace) bool {
    for (ws.agents.items) |a| {
        if (a.busy()) return true;
    }
    return false;
}

fn resolve(ws: *Workspace, text: []const u8, out: *std.ArrayList(u8)) Allocator.Error!void {
    out.clearRetainingCapacity();
    const trimmed = std.mem.trim(u8, text, " ");
    if (std.fs.path.isAbsolute(trimmed)) {
        try out.appendSlice(ws.gpa, trimmed);
        return;
    }
    try out.appendSlice(ws.gpa, ws.tree.root);
    try out.append(ws.gpa, '/');
    try out.appendSlice(ws.gpa, trimmed);
}

pub fn openFile(ws: *Workspace, path: []const u8) !void {
    for (ws.docs.items, 0..) |d, i| {
        if (std.mem.eql(u8, d.path, path)) {
            ws.activate(i);
            return;
        }
    }
    const d = Doc.open(ws.gpa, ws.io, path) catch |err| {
        ws.fail("Could not open {s}: {t}", .{ std.fs.path.basename(path), err });
        return;
    };
    try ws.addDoc(d);
    ws.say("Opened {s}, {d} lines", .{ d.name(), d.ed.buf.lineCount() });
}

fn addDoc(ws: *Workspace, d: *Doc) !void {
    d.ed.width_method = ws.width_method;
    ws.docs.append(ws.gpa, d) catch |err| {
        d.destroy();
        return err;
    };
    ws.activate(ws.docs.items.len - 1);
}

fn newDoc(ws: *Workspace) !void {
    try ws.addDoc(try Doc.empty(ws.gpa));
    ws.say("New file. Ctrl+S asks for its name", .{});
}

pub fn activate(ws: *Workspace, i: usize) void {
    if (i >= ws.docs.items.len) return;
    ws.active = i;
    ws.focus = .editor;
    ws.mode = .editor;
    const d = ws.docs.items[i];
    if (ws.tree.relOfAbs(d.path)) |rel| {
        if (rel.len > 0) {
            _ = ws.tree.reveal(ws.io, rel, false) catch |err| std.log.warn("reveal: {t}", .{err});
            ws.tree_follow = true;
        }
    }
}

fn closeActive(ws: *Workspace) void {
    if (ws.docs.items.len == 0) return;
    const d = ws.docs.orderedRemove(ws.active);
    ws.say("Closed {s}", .{if (d.path.len > 0) d.name() else "new file"});
    d.destroy();
    if (ws.active >= ws.docs.items.len) ws.active = ws.docs.items.len -| 1;
}

fn requestClose(ws: *Workspace) !void {
    const d = ws.doc() orelse {
        if (ws.agents.items.len > 0) return ws.startPrompt(.quit_confirm, "");
        ws.quit = true;
        return;
    };
    if (d.ed.isModified()) {
        try ws.startPrompt(.close_confirm, "");
    } else ws.closeActive();
}

fn startPrompt(ws: *Workspace, kind: PromptKind, initial: []const u8) !void {
    ws.prompt = kind;
    ws.input.clearRetainingCapacity();
    try ws.input.appendSlice(ws.gpa, initial);
}

fn saveTo(ws: *Workspace, d: *Doc, path: []const u8) !bool {
    d.ed.save(ws.io, path) catch |err| {
        ws.fail("Could not save {s}: {t}", .{ path, err });
        return false;
    };
    if (!std.mem.eql(u8, d.path, path)) try d.setPath(path);
    ws.say("Wrote {d} lines to {s}", .{ d.ed.buf.lineCount(), d.name() });
    return true;
}

fn save(ws: *Workspace, then_close: bool) !void {
    const d = ws.doc() orelse return;
    if (d.path.len == 0) {
        ws.close_after_save = then_close;
        return ws.startPrompt(.save_as, "");
    }
    const p = try ws.gpa.dupe(u8, d.path);
    defer ws.gpa.free(p);
    if (try ws.saveTo(d, p) and then_close) ws.closeActive();
}

fn findNext(ws: *Workspace, forward: bool) void {
    const d = ws.doc() orelse return;
    if (ws.last_find.items.len == 0) {
        ws.say("No previous search", .{});
        return;
    }
    d.follow = true;
    switch (d.ed.find(ws.last_find.items, forward)) {
        .found => {},
        .wrapped => ws.say("Search wrapped", .{}),
        .not_found => ws.fail("\"{s}\" not found", .{ws.last_find.items}),
    }
}

fn submitPrompt(ws: *Workspace) !void {
    const kind = ws.prompt.?;
    ws.prompt = null;
    const text = ws.input.items;
    var path: std.ArrayList(u8) = .empty;
    defer path.deinit(ws.gpa);
    switch (kind) {
        .find, .find_back => {
            if (text.len > 0) {
                ws.last_find.clearRetainingCapacity();
                try ws.last_find.appendSlice(ws.gpa, text);
            }
            ws.findNext(kind == .find);
        },
        .goto_line => {
            const d = ws.doc() orelse return;
            const n = std.fmt.parseInt(usize, std.mem.trim(u8, text, " "), 10) catch {
                ws.fail("Not a line number: {s}", .{text});
                return;
            };
            d.ed.gotoLine(n);
            d.follow = true;
        },
        .save_as => {
            const d = ws.doc() orelse return;
            if (text.len == 0) return;
            try ws.resolve(text, &path);
            if (try ws.saveTo(d, path.items) and ws.close_after_save) ws.closeActive();
            ws.close_after_save = false;
        },
        .open => {
            if (text.len == 0) return;
            try ws.resolve(text, &path);
            try ws.openFile(path.items);
        },
        .close_confirm, .quit_confirm => unreachable,
    }
}

fn handlePromptKey(ws: *Workspace, key: Key) !void {
    const kind = ws.prompt.?;
    if (kind == .close_confirm or kind == .quit_confirm) {
        if (key.matches('y', .{}) or key.matches('Y', .{})) {
            ws.prompt = null;
            if (kind == .quit_confirm) {
                ws.quit = true;
            } else try ws.save(true);
        } else if (key.matches('n', .{}) or key.matches('N', .{})) {
            ws.prompt = null;
            if (kind == .close_confirm) ws.closeActive() else ws.say("Cancelled", .{});
        } else if (key.matches(Key.escape, .{}) or key.matches('c', .{ .ctrl = true })) {
            ws.prompt = null;
            ws.say("Cancelled", .{});
        }
        return;
    }
    if (key.matches(Key.escape, .{}) or key.matches('c', .{ .ctrl = true }) or key.matches('q', .{ .ctrl = true })) {
        ws.prompt = null;
        ws.close_after_save = false;
        ws.say("Cancelled", .{});
    } else if (key.matches(Key.enter, .{})) {
        try ws.submitPrompt();
    } else if (key.matches(Key.backspace, .{})) {
        while (ws.input.items.len > 0) {
            const b = ws.input.pop().?;
            if (b & 0xC0 != 0x80) break;
        }
    } else if (key.text) |t| {
        if (!key.mods.ctrl and !key.mods.super) try ws.input.appendSlice(ws.gpa, t);
    }
}

fn isTerminalToggle(key: Key) bool {
    return key.matches('t', .{ .ctrl = true });
}

fn isModeSwitch(key: Key) bool {
    return key.matches(']', .{ .ctrl = true }) or key.codepoint == 0x1D;
}

fn paneSize(r: Rect, fallback_rows: u16) [2]u16 {
    return .{ if (r.w > 0) r.w else 80, if (r.h > 0) r.h else fallback_rows };
}

fn newTerminal(ws: *Workspace) void {
    const env = ws.spawn_env orelse return;
    const wake = ws.wake orelse return;
    const size = paneSize(ws.r_term, ws.term_height);
    const p = Pane.spawn(ws.gpa, ws.io, &.{ ws.shell, "-l" }, ws.tree.root, env, size[0], size[1], wake) catch |err| {
        ws.fail("Could not start the shell: {t}", .{err});
        return;
    };
    ws.terms.append(ws.gpa, p) catch |err| {
        p.destroy();
        ws.fail("Could not start the shell: {t}", .{err});
        return;
    };
    ws.term_active = ws.terms.items.len - 1;
    ws.show_term = true;
    ws.focus = .terminal;
}

fn startAgent(ws: *Workspace, id: ?[36]u8) void {
    const env = ws.spawn_env orelse return;
    const wake = ws.wake orelse return;
    const size = paneSize(ws.r_text, 24);
    const new_id = id orelse Agent.newId(ws.io);
    const a = Agent.start(ws.gpa, ws.io, ws.home, new_id, ws.tree.root, env, size[0], size[1], wake) catch |err| {
        ws.fail("Could not start Claude: {t}", .{err});
        return;
    };
    ws.agents.append(ws.gpa, a) catch |err| {
        a.destroy(ws.gpa);
        ws.fail("Could not start Claude: {t}", .{err});
        return;
    };
    ws.showAgent(ws.agents.items.len - 1);
    ws.focus = .editor;
}

fn showAgent(ws: *Workspace, i: usize) void {
    if (i >= ws.agents.items.len) return;
    ws.agent_active = i;
    ws.mode = .ai;
    if (ws.focus != .tree) ws.focus = .editor;
    ws.agents.items[i].markSeen();
}

pub fn startPending(ws: *Workspace) void {
    const mode = ws.mode;
    const focus = ws.focus;
    const show_term = ws.show_term;
    for (ws.pending_agents.items) |id| ws.startAgent(id);
    ws.pending_agents.clearAndFree(ws.gpa);
    if (ws.agents.items.len > 0) ws.agent_active = @min(ws.pending_agent_active, ws.agents.items.len - 1);
    var want = ws.pending_terms;
    if (show_term and want == 0) want = 1;
    for (0..want) |_| ws.newTerminal();
    if (ws.terms.items.len > 0) ws.term_active = @min(ws.pending_term_active, ws.terms.items.len - 1);
    ws.mode = mode;
    ws.focus = focus;
    ws.show_term = show_term and ws.terms.items.len > 0;
    if (ws.focus == .terminal and !ws.show_term) ws.focus = .editor;
    if (ws.mode == .ai) if (ws.agent()) |a| a.markSeen();
}

fn toggleTerminal(ws: *Workspace) void {
    if (ws.focus == .terminal) {
        ws.show_term = false;
        ws.focus = .editor;
        return;
    }
    if (ws.terms.items.len == 0) return ws.newTerminal();
    ws.show_term = true;
    ws.focus = .terminal;
}

fn switchMode(ws: *Workspace) void {
    if (ws.mode == .editor) {
        ws.mode = .ai;
        if (ws.agent()) |a| a.markSeen();
    } else ws.mode = .editor;
    ws.focus = .editor;
}

fn cycle(ws: *Workspace, forward: bool) void {
    if (ws.focus == .terminal) {
        const n = ws.terms.items.len;
        if (n == 0) return;
        ws.term_active = if (forward) (ws.term_active + 1) % n else (ws.term_active + n - 1) % n;
        return;
    }
    if (ws.mode == .ai) {
        const n = ws.agents.items.len;
        if (n == 0) return;
        ws.showAgent(if (forward) (ws.agent_active + 1) % n else (ws.agent_active + n - 1) % n);
        return;
    }
    const n = ws.docs.items.len;
    if (n == 0) return;
    ws.activate(if (forward) (ws.active + 1) % n else (ws.active + n - 1) % n);
}

fn newThing(ws: *Workspace) !void {
    if (ws.focus == .terminal) return ws.newTerminal();
    if (ws.mode == .ai) return ws.startAgent(null);
    try ws.newDoc();
}

pub fn handleKey(ws: *Workspace, key: Key) !void {
    ws.message = "";
    if (ws.show_help) {
        ws.show_help = false;
        return;
    }
    if (ws.prompt != null) return ws.handlePromptKey(key);

    if (isTerminalToggle(key)) return ws.toggleTerminal();
    if (isModeSwitch(key)) return ws.switchMode();
    if (key.matches('n', .{ .ctrl = true })) return ws.newThing();
    if (key.matches(Key.page_up, .{ .ctrl = true })) return ws.cycle(false);
    if (key.matches(Key.page_down, .{ .ctrl = true })) return ws.cycle(true);
    if (key.matches(Key.f1, .{})) {
        ws.show_help = true;
        return;
    }

    if (ws.focus == .terminal) {
        if (ws.term()) |p| return p.sendKey(key);
        ws.focus = .editor;
        return;
    }
    if (ws.mode == .ai and ws.focus == .editor) {
        if (ws.agent()) |a| return a.pane.sendKey(key);
    }

    if (key.matches('l', .{ .ctrl = true })) {
        if (ws.focus == .tree) {
            ws.show_tree = false;
            ws.focus = .editor;
        } else {
            ws.show_tree = true;
            ws.focus = .tree;
            ws.tree_follow = true;
        }
        return;
    }
    if (ws.focus == .tree) return ws.handleTreeKey(key);

    if (key.matches('o', .{ .ctrl = true })) return ws.startPrompt(.open, "");
    if (key.matches('h', .{ .ctrl = true })) {
        ws.show_help = true;
        return;
    }
    if (ws.mode == .ai) {
        if (key.text != null or key.matches('q', .{ .ctrl = true })) ws.say("Ctrl+N starts a Claude session here. Ctrl+] goes back to the editor", .{});
        return;
    }
    if (key.matches('q', .{ .ctrl = true })) return ws.requestClose();
    const d = ws.doc() orelse {
        if (key.text != null) ws.say("No file open. Ctrl+O opens one, Ctrl+N makes a new one, Ctrl+L shows the files", .{});
        return;
    };
    try ws.handleEditorKey(d, key);
}

fn handleTreeKey(ws: *Workspace, key: Key) !void {
    const t = &ws.tree;
    const page: isize = @intCast(@max(ws.r_tree.h -| 2, 1));
    ws.tree_follow = true;
    if (key.matches('q', .{ .ctrl = true })) {
        if (ws.mode == .ai) return;
        return ws.requestClose();
    }
    if (key.matches('o', .{ .ctrl = true })) return ws.startPrompt(.open, "");
    if (key.matches('h', .{ .ctrl = true })) {
        ws.show_help = true;
        return;
    }
    if (key.matches(Key.escape, .{})) {
        ws.focus = .editor;
    } else if (key.codepoint == Key.up) {
        t.moveSel(-1);
    } else if (key.codepoint == Key.down) {
        t.moveSel(1);
    } else if (key.codepoint == Key.page_up) {
        t.moveSel(-page);
    } else if (key.codepoint == Key.page_down) {
        t.moveSel(page);
    } else if (key.codepoint == Key.home) {
        t.sel = 0;
    } else if (key.codepoint == Key.end) {
        t.sel = t.rows.items.len -| 1;
    } else if (key.codepoint == Key.left) {
        try t.collapseOrParent(ws.io);
    } else if (key.codepoint == Key.right) {
        const idx = t.selected() orelse return;
        if (t.nodes.items[idx].is_dir) {
            if (t.nodes.items[idx].expanded) t.moveSel(1) else try t.setExpanded(ws.io, idx, true);
        }
    } else if (key.matches(Key.enter, .{}) or key.matches(Key.space, .{})) {
        try ws.activateTreeRow(t.sel);
    }
}

fn activateTreeRow(ws: *Workspace, row: usize) !void {
    const t = &ws.tree;
    if (row >= t.rows.items.len) return;
    t.sel = row;
    const idx = t.rows.items[row];
    if (t.nodes.items[idx].is_dir) return t.toggle(ws.io, idx);
    var path: std.ArrayList(u8) = .empty;
    defer path.deinit(ws.gpa);
    try t.absPath(idx, &path);
    try ws.openFile(path.items);
}

fn handleEditorKey(ws: *Workspace, d: *Doc, key: Key) !void {
    const ed = &d.ed;
    const extend = key.mods.shift or ed.mark;
    const page = d.rows -| 1;
    d.follow = true;

    if (key.matches('s', .{ .ctrl = true })) {
        try ws.save(false);
    } else if (key.matches('w', .{ .ctrl = true })) {
        const initial = ws.tree.relOfAbs(d.path) orelse d.path;
        try ws.startPrompt(.save_as, initial);
    } else if (key.matches('z', .{ .ctrl = true })) {
        if (!try ed.undo()) ws.say("Nothing to undo", .{});
    } else if (key.matches('y', .{ .ctrl = true })) {
        if (!try ed.redo()) ws.say("Nothing to redo", .{});
    } else if (key.matches('x', .{ .ctrl = true })) {
        try ed.cut();
        ws.clip_out = ed.clipboard.items;
    } else if (key.matches('c', .{ .ctrl = true })) {
        try ed.copy();
        ws.clip_out = ed.clipboard.items;
        ws.say("Copied {d} bytes", .{ed.clipboard.items.len});
    } else if (key.matches('v', .{ .ctrl = true })) {
        try ed.paste();
    } else if (key.matches('f', .{ .ctrl = true })) {
        try ws.startPrompt(.find, ws.last_find.items);
    } else if (key.matches('b', .{ .ctrl = true })) {
        try ws.startPrompt(.find_back, ws.last_find.items);
    } else if (key.matches('g', .{ .ctrl = true })) {
        ws.findNext(true);
    } else if (key.matches('d', .{ .ctrl = true })) {
        ws.findNext(false);
    } else if (key.matches('a', .{ .ctrl = true })) {
        ed.toggleMark();
        ws.say("Mark {s}", .{if (ed.mark) "set" else "unset"});
    } else if (key.matches('j', .{ .ctrl = true })) {
        try ws.startPrompt(.goto_line, "");
    } else if (key.matches('p', .{ .ctrl = true })) {
        const line = ed.buf.lineOf(ed.cursor);
        ws.say("line {d}/{d}, col {d}, byte {d}/{d}", .{ line + 1, ed.buf.lineCount(), try ed.colOf(ed.cursor) + 1, ed.cursor, ed.buf.len() });
    } else if (key.matches('r', .{ .ctrl = true }) or key.matches('e', .{ .ctrl = true })) {
        ws.say("Not built yet", .{});
    } else if (key.matches(Key.left, .{ .alt = true }) or key.matches(Key.left, .{ .ctrl = true }) or key.matches(Key.left, .{ .alt = true, .shift = true }) or key.matches(Key.left, .{ .ctrl = true, .shift = true })) {
        try ed.move(.word_left, extend, page);
    } else if (key.matches(Key.right, .{ .alt = true }) or key.matches(Key.right, .{ .ctrl = true }) or key.matches(Key.right, .{ .alt = true, .shift = true }) or key.matches(Key.right, .{ .ctrl = true, .shift = true })) {
        try ed.move(.word_right, extend, page);
    } else if (key.matches(Key.left, .{ .super = true }) or key.matches(Key.left, .{ .super = true, .shift = true })) {
        try ed.move(.line_start, extend, page);
    } else if (key.matches(Key.right, .{ .super = true }) or key.matches(Key.right, .{ .super = true, .shift = true })) {
        try ed.move(.line_end, extend, page);
    } else if (key.matches(Key.up, .{ .super = true }) or key.matches(Key.home, .{ .ctrl = true }) or key.matches(Key.up, .{ .super = true, .shift = true }) or key.matches(Key.home, .{ .ctrl = true, .shift = true })) {
        try ed.move(.doc_start, extend, page);
    } else if (key.matches(Key.down, .{ .super = true }) or key.matches(Key.end, .{ .ctrl = true }) or key.matches(Key.down, .{ .super = true, .shift = true }) or key.matches(Key.end, .{ .ctrl = true, .shift = true })) {
        try ed.move(.doc_end, extend, page);
    } else if (key.codepoint == Key.left) {
        try ed.move(.left, extend, page);
    } else if (key.codepoint == Key.right) {
        try ed.move(.right, extend, page);
    } else if (key.codepoint == Key.up) {
        try ed.move(.up, extend, page);
    } else if (key.codepoint == Key.down) {
        try ed.move(.down, extend, page);
    } else if (key.codepoint == Key.home) {
        try ed.move(.line_start, extend, page);
    } else if (key.codepoint == Key.end) {
        try ed.move(.line_end, extend, page);
    } else if (key.codepoint == Key.page_up) {
        try ed.move(.page_up, extend, page);
    } else if (key.codepoint == Key.page_down) {
        try ed.move(.page_down, extend, page);
    } else if (key.matches(Key.enter, .{}) or key.matches(Key.enter, .{ .shift = true })) {
        try ed.newline();
    } else if (key.matches(Key.tab, .{})) {
        try ed.insertText("\t", .typing);
    } else if (key.codepoint == Key.backspace) {
        try ed.backspace();
    } else if (key.codepoint == Key.delete) {
        try ed.deleteForward();
    } else if (key.matches(Key.escape, .{})) {
        ed.anchor = null;
        ed.mark = false;
    } else if (key.text) |t| {
        if (!key.mods.ctrl and !key.mods.super and t.len > 0) try ed.insertText(t, .typing);
    }
}

pub fn handlePaste(ws: *Workspace, text: []const u8) !void {
    if (ws.prompt != null) {
        try ws.input.appendSlice(ws.gpa, std.mem.sliceTo(text, '\n'));
        return;
    }
    if (ws.focus == .terminal) {
        if (ws.term()) |p| try p.sendPaste(text);
        return;
    }
    if (ws.focus != .editor) return;
    if (ws.mode == .ai) {
        if (ws.agent()) |a| try a.pane.sendPaste(text);
        return;
    }
    const d = ws.doc() orelse return;
    try d.ed.insertText(text, .other);
    d.follow = true;
}

pub fn handleMouse(ws: *Workspace, m: vaxis.Mouse) !void {
    if (m.row < 0 or m.col < 0) return;
    const col: u16 = @intCast(m.col);
    const row: u16 = @intCast(m.row);

    if (ws.drag != .none) {
        if (m.type == .release) {
            ws.drag = .none;
            return;
        }
        if (m.type == .drag) {
            switch (ws.drag) {
                .tree_edge => ws.tree_width = @max(col, 12),
                .term_edge => ws.term_height = @max((ws.body_h + 1) -| row -| 1, 3),
                .text => try ws.mouseText(col, row, true),
                .none => {},
            }
            return;
        }
    }

    const wheel: isize = switch (m.button) {
        .wheel_up => -3,
        .wheel_down => 3,
        else => 0,
    };
    if (wheel != 0) {
        if (ws.show_tree and ws.r_tree.contains(col, row)) {
            const max_top = ws.tree.rows.items.len -| 1;
            const top: isize = @intCast(ws.tree.top);
            ws.tree.top = @intCast(std.math.clamp(top + wheel, 0, @as(isize, @intCast(max_top))));
            ws.tree_follow = false;
        } else if (ws.r_text.contains(col, row)) {
            switch (ws.mode) {
                .editor => if (ws.doc()) |d| d.scroll(wheel),
                .ai => if (ws.agent()) |a| a.pane.scroll(wheel),
            }
        } else if (ws.show_term and ws.r_term.contains(col, row)) {
            if (ws.term()) |p| p.scroll(wheel);
        }
        return;
    }
    if (m.button != .left or m.type != .press) return;

    if (row == 0) {
        if (ws.r_mode_editor.contains(col, row)) {
            ws.mode = .editor;
            ws.focus = .editor;
        } else if (ws.r_mode_ai.contains(col, row)) {
            if (ws.mode != .ai) ws.switchMode();
            ws.focus = .editor;
        } else {
            for (ws.tab_spans.items, 0..) |sp, i| {
                if (col < sp.x0 or col >= sp.x1) continue;
                switch (ws.mode) {
                    .editor => ws.activate(i),
                    .ai => {
                        ws.focus = .editor;
                        ws.showAgent(i);
                    },
                }
            }
        }
        return;
    }
    if (ws.screen_h > 0 and row == ws.screen_h - 1) {
        for (ws.term_spans.items, 0..) |sp, i| {
            if (col < sp.x0 or col >= sp.x1) continue;
            ws.term_active = i;
            ws.show_term = true;
            ws.focus = .terminal;
            return;
        }
        if (ws.r_term_tab.contains(col, row)) ws.toggleTerminal();
        return;
    }
    if (ws.tree_edge_col) |edge| {
        if (col == edge and row >= 1 and row <= ws.body_h) {
            ws.drag = .tree_edge;
            return;
        }
    }
    if (ws.term_bar_row) |bar| {
        if (row == bar and col >= ws.r_term.x) {
            ws.drag = .term_edge;
            return;
        }
    }
    if (ws.show_tree and ws.r_tree.contains(col, row)) {
        ws.focus = .tree;
        const r = ws.tree.top + (row - ws.r_tree.y);
        ws.tree_follow = false;
        if (r < ws.tree.rows.items.len) try ws.activateTreeRow(r);
        return;
    }
    if (ws.r_text.contains(col, row)) {
        ws.focus = .editor;
        if (ws.mode == .ai) return;
        ws.drag = .text;
        return ws.mouseText(col, row, m.mods.shift);
    }
    if (ws.show_term and ws.r_term.contains(col, row)) {
        if (ws.terms.items.len == 0) return ws.newTerminal();
        ws.focus = .terminal;
    }
}

fn removedAt(active: *usize, i: usize, len_after: usize) void {
    if (active.* > i) active.* -= 1;
    if (active.* >= len_after) active.* = len_after -| 1;
}

pub fn pollPanes(ws: *Workspace) bool {
    var changed = false;
    var i: usize = 0;
    while (i < ws.terms.items.len) {
        const p = ws.terms.items[i];
        if (p.takeWake()) changed = true;
        if (!p.exited.load(.acquire)) {
            i += 1;
            continue;
        }
        p.destroy();
        _ = ws.terms.orderedRemove(i);
        removedAt(&ws.term_active, i, ws.terms.items.len);
        changed = true;
        ws.say("Terminal {d} closed", .{i + 1});
        if (ws.terms.items.len == 0) {
            ws.show_term = false;
            if (ws.focus == .terminal) ws.focus = .editor;
        }
    }
    i = 0;
    while (i < ws.agents.items.len) {
        const a = ws.agents.items[i];
        if (a.pane.takeWake()) changed = true;
        if (!a.pane.exited.load(.acquire)) {
            i += 1;
            continue;
        }
        const early = a.age_ticks < 4;
        a.destroy(ws.gpa);
        _ = ws.agents.orderedRemove(i);
        removedAt(&ws.agent_active, i, ws.agents.items.len);
        changed = true;
        if (early) {
            ws.fail("Claude closed right after starting. Is claude on your PATH?", .{});
        } else ws.say("Claude session {d} ended", .{i + 1});
    }
    return changed;
}

fn mouseText(ws: *Workspace, col: u16, row: u16, extend: bool) !void {
    const d = ws.doc() orelse return;
    const r = @min(row -| ws.r_text.y, ws.r_text.h -| 1);
    const c = col -| ws.r_text.x;
    const pos = (try d.posAt(r, @max(c, @as(u16, @intCast(d.gutter))))) orelse return;
    d.ed.moveTo(pos, extend);
    d.follow = true;
}

pub fn tick(ws: *Workspace) !bool {
    var changed = false;
    for (ws.agents.items, 0..) |a, i| {
        if (a.tick(ws.mode == .ai and i == ws.agent_active)) changed = true;
    }
    if (ws.show_tree and ws.tree.changedOnDisk(ws.io)) {
        try ws.tree.reload(ws.io);
        changed = true;
    }
    return changed;
}

const red: vaxis.Color = .{ .index = 1 };
const green: vaxis.Color = .{ .index = 2 };
const yellow: vaxis.Color = .{ .index = 3 };
const blue: vaxis.Color = .{ .index = 4 };
const magenta: vaxis.Color = .{ .index = 5 };
const cyan: vaxis.Color = .{ .index = 6 };

const dim: vaxis.Style = .{ .dim = true };
const bold: vaxis.Style = .{ .bold = true };

fn chip(color: vaxis.Color) vaxis.Style {
    return .{ .fg = color, .reverse = true, .bold = true };
}

fn ink(color: vaxis.Color) vaxis.Style {
    return .{ .fg = color };
}

fn inkBold(color: vaxis.Color) vaxis.Style {
    return .{ .fg = color, .bold = true };
}

fn accent(ws: *const Workspace) vaxis.Color {
    if (ws.focus == .terminal) return green;
    if (ws.mode == .ai) return magenta;
    return blue;
}

fn hline(win: vaxis.Window, y: u16, x0: u16, x1: u16, style: vaxis.Style) void {
    var x = x0;
    while (x < x1) : (x += 1) win.writeCell(x, y, .{ .char = .{ .grapheme = "─", .width = 1 }, .style = style });
}

fn vline(win: vaxis.Window, x: u16, y0: u16, y1: u16, style: vaxis.Style) void {
    var y = y0;
    while (y < y1) : (y += 1) win.writeCell(x, y, .{ .char = .{ .grapheme = "│", .width = 1 }, .style = style });
}

fn put(win: vaxis.Window, x: u16, text: []const u8, style: vaxis.Style) u16 {
    if (x >= win.width) return 0;
    const res = win.child(.{ .x_off = x, .height = 1 }).printSegment(.{ .text = text, .style = style }, .{ .wrap = .none });
    return res.col;
}

pub fn draw(ws: *Workspace, win: vaxis.Window, arena: Allocator) !void {
    win.clear();
    win.hideCursor();
    ws.tab_spans.clearRetainingCapacity();
    ws.term_spans.clearRetainingCapacity();
    ws.tree_edge_col = null;
    ws.term_bar_row = null;
    ws.r_mode_editor = .{};
    ws.r_mode_ai = .{};
    ws.r_term_tab = .{};
    ws.r_tabs = .{};
    ws.screen_h = win.height;
    if (win.height < 6 or win.width < 40) {
        _ = win.printSegment(.{ .text = "window too small" }, .{});
        return;
    }

    const W = win.width;
    const H = win.height;
    ws.body_h = H - 2;
    const body_h = ws.body_h;

    var main_x: u16 = 0;
    if (ws.show_tree) {
        const tw = std.math.clamp(ws.tree_width, 14, W -| 30);
        ws.tree_width = tw;
        ws.r_tree = .{ .x = 0, .y = 1, .w = tw, .h = body_h };
        ws.tree_edge_col = tw;
        main_x = tw + 1;
        vline(win, tw, 1, 1 + body_h, if (ws.drag == .tree_edge) bold else dim);
        try ws.drawTree(win);
    } else {
        ws.r_tree = .{};
    }
    const main_w = W - main_x;

    var area_h = body_h;
    if (ws.show_term) {
        const th = std.math.clamp(ws.term_height, 3, body_h -| 4);
        ws.term_height = th;
        area_h = body_h - th - 1;
        ws.term_bar_row = 1 + area_h;
        ws.r_term = .{ .x = main_x, .y = 2 + area_h, .w = main_w, .h = th };
        try ws.drawTerminal(win);
    } else {
        ws.r_term = .{};
    }

    ws.r_text = .{ .x = main_x, .y = 1, .w = main_w, .h = area_h };
    const text_win = win.child(.{ .x_off = ws.r_text.x, .y_off = ws.r_text.y, .width = ws.r_text.w, .height = ws.r_text.h });
    const cursor_here = ws.focus == .editor and ws.prompt == null and !ws.show_help;
    switch (ws.mode) {
        .editor => {
            if (ws.doc()) |d| {
                try d.draw(text_win, arena, cursor_here);
            } else drawGuide(text_win, "No file open", &empty_guide, blue);
        },
        .ai => {
            for (ws.agents.items) |a| a.pane.resize(ws.r_text.w, ws.r_text.h) catch |err| std.log.warn("resize claude: {t}", .{err});
            if (ws.agent()) |a| {
                try a.pane.draw(text_win, cursor_here);
            } else drawGuide(text_win, "No Claude sessions yet", &ai_guide, magenta);
        },
    }

    try ws.drawTop(win, arena, if (ws.show_tree) ws.tree_width else 14);
    try ws.drawBottom(win, arena);
    if (ws.show_help) drawHelp(win.child(.{ .y_off = 1, .height = body_h }));
}

fn agentCounts(ws: *const Workspace) [2]usize {
    var working: usize = 0;
    var waiting: usize = 0;
    for (ws.agents.items) |a| switch (a.status()) {
        .working => working += 1,
        .waiting => waiting += 1,
        .idle => {},
    };
    return .{ working, waiting };
}

fn drawTop(ws: *Workspace, win: vaxis.Window, arena: Allocator, seg_w: u16) !void {
    const W = win.width;
    const top = win.child(.{ .height = 1 });

    const editor_on = ws.mode == .editor;
    _ = put(top, 1, " Editor ", if (editor_on) chip(blue) else dim);
    _ = put(top, 10, " AI ", if (!editor_on) chip(magenta) else dim);
    ws.r_mode_editor = .{ .x = 1, .y = 0, .w = 8, .h = 1 };
    ws.r_mode_ai = .{ .x = 10, .y = 0, .w = 4, .h = 1 };
    vline(win, seg_w, 0, 1, dim);

    var segs: std.ArrayList(vaxis.Segment) = .empty;
    if (ws.mode == .editor) {
        if (ws.doc()) |d| {
            const ed = &d.ed;
            try segs.append(arena, .{ .text = try std.fmt.allocPrint(arena, "{d}:{d}", .{ ed.buf.lineOf(ed.cursor) + 1, try ed.colOf(ed.cursor) + 1 }), .style = dim });
            if (ed.mark) try segs.append(arena, .{ .text = " mark", .style = ink(yellow) });
            try segs.append(arena, .{ .text = "  │ ", .style = dim });
        }
    }
    const counts = ws.agentCounts();
    if (ws.agents.items.len == 0) {
        try segs.append(arena, .{ .text = "no Claude sessions", .style = dim });
    } else {
        try segs.append(arena, .{ .text = try std.fmt.allocPrint(arena, "Claude {d}", .{ws.agents.items.len}), .style = dim });
        if (counts[0] > 0) {
            try segs.append(arena, .{ .text = "  ●", .style = ink(yellow) });
            try segs.append(arena, .{ .text = try std.fmt.allocPrint(arena, " {d} working", .{counts[0]}), .style = .{} });
        }
        if (counts[1] > 0) {
            try segs.append(arena, .{ .text = "  ●", .style = inkBold(green) });
            try segs.append(arena, .{ .text = try std.fmt.allocPrint(arena, " {d} waiting", .{counts[1]}), .style = bold });
        }
    }
    try segs.append(arena, .{ .text = " " });
    var rw_total: usize = 0;
    for (segs.items) |s| rw_total += vaxis.gwidth.gwidth(s.text, ws.width_method);
    const rw: u16 = @intCast(@min(rw_total, W / 2));
    _ = top.child(.{ .x_off = W - rw, .width = rw, .height = 1 }).print(segs.items, .{ .wrap = .none });

    const tabs_x = seg_w + 2;
    const tabs_w = (W - rw) -| tabs_x -| 1;
    ws.r_tabs = .{ .x = tabs_x, .y = 0, .w = tabs_w, .h = 1 };
    const bar = top.child(.{ .x_off = tabs_x, .width = tabs_w, .height = 1 });

    switch (ws.mode) {
        .ai => try ws.drawAgentTabs(bar, arena, tabs_x),
        .editor => try ws.drawDocTabs(bar, arena, tabs_x),
    }
}

fn cutUtf8(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var n = max;
    while (n > 0 and s[n] & 0xC0 == 0x80) n -= 1;
    return s[0..n];
}

fn firstVisible(widths: []const u16, active: usize, avail: u16) usize {
    var start: usize = 0;
    while (start < active) {
        var total: u32 = 0;
        for (widths[start .. active + 1]) |w| total += w + 1;
        if (total <= avail) break;
        start += 1;
    }
    return start;
}

fn drawDocTabs(ws: *Workspace, bar: vaxis.Window, arena: Allocator, tabs_x: u16) !void {
    if (ws.docs.items.len == 0) {
        _ = put(bar, 0, ws.tree.rootName(), bold);
        return;
    }
    const n = ws.docs.items.len;
    var names = try arena.alloc([]const u8, n);
    var widths = try arena.alloc(u16, n);
    for (ws.docs.items, 0..) |d, i| {
        names[i] = if (d.path.len > 0) d.name() else "new file";
        const extra: usize = if (d.ed.isModified()) 3 else 2;
        widths[i] = @intCast(@min(vaxis.gwidth.gwidth(names[i], ws.width_method) + extra, 60));
    }
    const start = firstVisible(widths, ws.active, bar.width);
    for (0..start) |_| try ws.tab_spans.append(ws.gpa, .{ .x0 = 0, .x1 = 0 });
    var x: u16 = 0;
    for (start..n) |i| {
        if (x >= bar.width) break;
        const on = i == ws.active;
        const base: vaxis.Style = if (on) (if (ws.focus == .editor) chip(blue) else inkBold(blue)) else dim;
        const x0 = x;
        x += put(bar, x, " ", base);
        x += put(bar, x, names[i], base);
        if (ws.docs.items[i].ed.isModified()) x += put(bar, x, "*", if (on and ws.focus == .editor) base else inkBold(yellow));
        x += put(bar, x, " ", base);
        try ws.tab_spans.append(ws.gpa, .{ .x0 = tabs_x + x0, .x1 = tabs_x + x });
        x += 1;
    }
}

fn drawAgentTabs(ws: *Workspace, bar: vaxis.Window, arena: Allocator, tabs_x: u16) !void {
    if (ws.agents.items.len == 0) {
        _ = put(bar, 0, ws.tree.rootName(), bold);
        return;
    }
    const n = ws.agents.items.len;
    var labels = try arena.alloc([]const u8, n);
    var widths = try arena.alloc(u16, n);
    for (ws.agents.items, 0..) |a, i| {
        _ = a.refreshTitle();
        const short = cutUtf8(a.title(), 28);
        labels[i] = try std.fmt.allocPrint(arena, " {d} {s} ", .{ i + 1, short });
        widths[i] = @intCast(vaxis.gwidth.gwidth(labels[i], ws.width_method) + 1);
    }
    const start = firstVisible(widths, ws.agent_active, bar.width);
    for (0..start) |_| try ws.tab_spans.append(ws.gpa, .{ .x0 = 0, .x1 = 0 });
    var x: u16 = 0;
    for (start..n) |i| {
        if (x >= bar.width) break;
        const a = ws.agents.items[i];
        const on = i == ws.agent_active;
        const st = a.status();
        const base: vaxis.Style = if (on)
            (if (ws.focus == .editor) chip(magenta) else inkBold(magenta))
        else if (st == .waiting) inkBold(green) else dim;
        const x0 = x;
        x += put(bar, x, labels[i], base);
        x += switch (st) {
            .working => put(bar, x, "●", ink(yellow)),
            .waiting => put(bar, x, "●", inkBold(green)),
            .idle => put(bar, x, " ", .{}),
        };
        try ws.tab_spans.append(ws.gpa, .{ .x0 = tabs_x + x0, .x1 = tabs_x + x });
        x += 1;
    }
}

fn drawTree(ws: *Workspace, win: vaxis.Window) !void {
    const r = ws.r_tree;
    const side = win.child(.{ .x_off = r.x, .y_off = r.y, .width = r.w, .height = r.h });
    const focused = ws.focus == .tree;
    const t = &ws.tree;
    const list_h: usize = r.h;
    if (ws.tree_follow and list_h > 0) {
        if (t.sel < t.top) t.top = t.sel;
        if (t.sel >= t.top + list_h) t.top = t.sel + 1 - list_h;
    }
    const active_path = if (ws.mode == .editor) (if (ws.doc()) |d| ws.tree.relOfAbs(d.path) else null) else null;
    var rel: std.ArrayList(u8) = .empty;
    defer rel.deinit(ws.gpa);
    const bar = chip(blue);

    var i: usize = 0;
    while (i < list_h) : (i += 1) {
        const ri = t.top + i;
        if (ri >= t.rows.items.len) break;
        const idx = t.rows.items[ri];
        const n = t.nodes.items[idx];
        var is_active = false;
        if (active_path) |ap| {
            if (!n.is_dir) {
                try t.relPath(idx, &rel);
                is_active = std.mem.eql(u8, rel.items, ap);
            }
        }
        const selected = ri == t.sel;
        const on_bar = selected and focused;
        var style: vaxis.Style = if (n.is_dir) ink(blue) else if (is_active) inkBold(cyan) else if (n.name.len > 0 and n.name[0] == '.') dim else .{};
        if (selected and !focused) style.ul_style = .single;
        if (on_bar) style = bar;
        const row_win = side.child(.{ .y_off = @intCast(i), .height = 1 });
        if (on_bar) row_win.fill(.{ .style = bar });
        const marker = if (n.is_dir) (if (n.expanded) "▾ " else "▸ ") else "  ";
        var col: u16 = 1 + @as(u16, @intCast(@min((n.depth -| 1) * 2, 40)));
        col += put(row_win, col, marker, if (on_bar) bar else dim);
        _ = put(row_win, col, n.name, style);
    }
    if (t.rows.items.len == 0) _ = put(side, 1, "(empty folder)", dim);
}

fn drawTerminal(ws: *Workspace, win: vaxis.Window) !void {
    const r = ws.r_term;
    const focused = ws.focus == .terminal;
    const bar_y = ws.term_bar_row.?;
    hline(win, bar_y, r.x, r.x + r.w, if (ws.drag == .term_edge) bold else if (focused) ink(green) else dim);
    const body = win.child(.{ .x_off = r.x, .y_off = r.y, .width = r.w, .height = r.h });
    for (ws.terms.items) |p| p.resize(r.w, r.h) catch |err| std.log.warn("resize shell: {t}", .{err});
    const p = ws.term() orelse {
        _ = put(body, 1, "Starting the shell...", dim);
        return;
    };
    try p.draw(body, focused and ws.prompt == null and !ws.show_help);
}

const Hint = struct { key: []const u8, label: []const u8 };

fn hintsFor(ws: *Workspace) []const Hint {
    if (ws.focus == .terminal) return &.{
        .{ .key = "Ctrl+T", .label = "Fold" },
        .{ .key = "Ctrl+N", .label = "New terminal" },
        .{ .key = "Ctrl+PgUp/PgDn", .label = "Switch" },
        .{ .key = "Ctrl+]", .label = "Editor/AI" },
        .{ .key = "", .label = "exit closes it, other keys go to the shell" },
    };
    if (ws.focus == .tree) return &.{
        .{ .key = "Enter", .label = "Open" },
        .{ .key = "Left/Right", .label = "Fold" },
        .{ .key = "Esc", .label = "Back" },
        .{ .key = "Ctrl+L", .label = "Hide files" },
        .{ .key = "Ctrl+O", .label = "Open by name" },
        .{ .key = "Ctrl+T", .label = "Terminal" },
        .{ .key = "Ctrl+]", .label = "Editor/AI" },
        .{ .key = "F1", .label = "Help" },
    };
    if (ws.mode == .ai) {
        if (ws.agents.items.len > 0) return &.{
            .{ .key = "Ctrl+N", .label = "New session" },
            .{ .key = "Ctrl+PgUp/PgDn", .label = "Switch" },
            .{ .key = "Ctrl+]", .label = "Editor" },
            .{ .key = "Ctrl+T", .label = "Terminal" },
            .{ .key = "F1", .label = "Help" },
            .{ .key = "", .label = "other keys go to Claude" },
        };
        return &.{
            .{ .key = "Ctrl+N", .label = "New Claude session" },
            .{ .key = "Ctrl+]", .label = "Editor" },
            .{ .key = "Ctrl+L", .label = "Files" },
            .{ .key = "Ctrl+T", .label = "Terminal" },
            .{ .key = "F1", .label = "Help" },
        };
    }
    return &.{
        .{ .key = "Ctrl+S", .label = "Save" },
        .{ .key = "Ctrl+Q", .label = "Close" },
        .{ .key = "Ctrl+O", .label = "Open" },
        .{ .key = "Ctrl+N", .label = "New" },
        .{ .key = "Ctrl+F", .label = "Find" },
        .{ .key = "Ctrl+L", .label = "Files" },
        .{ .key = "Ctrl+T", .label = "Terminal" },
        .{ .key = "Ctrl+]", .label = "AI" },
        .{ .key = "F1", .label = "Help" },
        .{ .key = "Ctrl+Z", .label = "Undo" },
        .{ .key = "Ctrl+X", .label = "Cut" },
        .{ .key = "Ctrl+C", .label = "Copy" },
        .{ .key = "Ctrl+V", .label = "Paste" },
    };
}

fn drawBottom(ws: *Workspace, win: vaxis.Window, arena: Allocator) !void {
    const H = win.height;
    const W = win.width;
    const bottom = win.child(.{ .y_off = H - 1, .height = 1 });
    const shell_name = std.fs.path.basename(ws.shell);

    var tx: u16 = W;
    if (ws.terms.items.len == 0) {
        const label = " Terminal ";
        tx = W - @as(u16, @intCast(label.len));
        _ = put(bottom, tx, label, dim);
        ws.r_term_tab = .{ .x = tx, .y = H - 1, .w = @intCast(label.len), .h = 1 };
    } else {
        const labels = try arena.alloc([]const u8, ws.terms.items.len);
        var total: usize = 0;
        for (labels, 0..) |*l, i| {
            l.* = try std.fmt.allocPrint(arena, " {d} {s} ", .{ i + 1, shell_name });
            total += l.len + 1;
        }
        tx = W - @as(u16, @intCast(@min(total, W / 2)));
        var x = tx;
        for (labels, 0..) |l, i| {
            if (x >= W) break;
            const on = i == ws.term_active;
            const style: vaxis.Style = if (!on) dim else if (ws.show_term and ws.focus == .terminal) chip(green) else if (ws.show_term) inkBold(green) else bold;
            const w = put(bottom, x, l, style);
            try ws.term_spans.append(ws.gpa, .{ .x0 = x, .x1 = x + w });
            x += w + 1;
        }
    }
    if (tx > 0) win.writeCell(tx - 1, H - 1, .{ .char = .{ .grapheme = "│", .width = 1 }, .style = dim });

    const left = bottom.child(.{ .width = tx -| 2, .height = 1 });
    if (ws.prompt) |kind| {
        const label = switch (kind) {
            .find => "Search",
            .find_back => "Search backwards",
            .goto_line => "Go to line",
            .save_as => "Save as",
            .open => "Open file",
            .close_confirm => "Save changes before closing? (y/n, Esc cancels)",
            .quit_confirm => try std.fmt.allocPrint(arena, "Quit and stop {d} Claude session{s}? (y/n)", .{ ws.agents.items.len, if (ws.agents.items.len == 1) "" else "s" }),
        };
        var x: u16 = 1;
        x += put(left, x, label, inkBold(yellow));
        if (kind != .close_confirm and kind != .quit_confirm) {
            x += put(left, x, ": ", inkBold(yellow));
            x += put(left, x, ws.input.items, .{});
        }
        left.showCursor(@min(x, left.width -| 1), 0);
        return;
    }
    if (ws.message.len > 0) {
        _ = put(left, 1, ws.message, if (ws.tone == .err) inkBold(red) else ink(green));
        return;
    }
    if (ws.reload_waiting) {
        _ = put(left, 1, "New build ready: it loads once your files are saved and Claude is idle", inkBold(yellow));
        return;
    }
    const key_style = inkBold(ws.accent());
    var x: u16 = 1;
    for (hintsFor(ws)) |h| {
        const need: usize = (if (h.key.len > 0) h.key.len + 1 else 0) + h.label.len;
        if (x + need > left.width) break;
        if (h.key.len > 0) x += put(left, x, h.key, key_style) + 1;
        x += put(left, x, h.label, if (h.key.len > 0) .{} else dim) + 2;
    }
}

const empty_guide = [_]Hint{
    .{ .key = "Ctrl+L", .label = "files: arrows to move, Enter to open" },
    .{ .key = "Ctrl+O", .label = "open a file by name" },
    .{ .key = "Ctrl+N", .label = "new file" },
    .{ .key = "Ctrl+T", .label = "terminal" },
    .{ .key = "Ctrl+]", .label = "Claude sessions" },
    .{ .key = "F1", .label = "every key" },
};

const ai_guide = [_]Hint{
    .{ .key = "Ctrl+N", .label = "start Claude in this folder" },
    .{ .key = "Ctrl+PgUp/PgDn", .label = "move between sessions" },
    .{ .key = "Ctrl+]", .label = "back to the editor" },
    .{ .key = "", .label = "" },
    .{ .key = "", .label = "A yellow dot means working, green means it" },
    .{ .key = "", .label = "finished or wants you while you were elsewhere." },
};

fn drawGuide(win: vaxis.Window, title: []const u8, lines: []const Hint, color: vaxis.Color) void {
    const h: u16 = @intCast(lines.len + 2);
    const top: u16 = if (win.height > h) (win.height - h) / 3 else 0;
    const x: u16 = if (win.width > 56) (win.width - 56) / 2 else 0;
    const area = win.child(.{ .x_off = x, .y_off = top });
    _ = put(area.child(.{ .height = 1 }), 0, title, bold);
    for (lines, 0..) |l, i| {
        const row = area.child(.{ .y_off = @intCast(i + 2), .height = 1 });
        if (l.key.len == 0) {
            _ = put(row, 0, l.label, dim);
            continue;
        }
        _ = put(row, 0, l.key, inkBold(color));
        _ = put(row, 16, l.label, .{});
    }
}

const Section = struct { title: []const u8, keys: []const Hint };

const help_sections = [_]Section{
    .{ .title = "Anywhere", .keys = &.{
        .{ .key = "Ctrl+T", .label = "terminal, again folds it" },
        .{ .key = "Ctrl+]", .label = "switch Editor and AI" },
        .{ .key = "Ctrl+N", .label = "new file, session, terminal" },
        .{ .key = "Ctrl+PgUp/PgDn", .label = "previous / next tab" },
        .{ .key = "F1", .label = "this help" },
    } },
    .{ .title = "Files", .keys = &.{
        .{ .key = "Ctrl+L", .label = "file tree, again hides it" },
        .{ .key = "Enter", .label = "open file or folder" },
        .{ .key = "Left/Right", .label = "close / open a folder" },
        .{ .key = "Esc", .label = "back to the code" },
    } },
    .{ .title = "Editing (nano)", .keys = &.{
        .{ .key = "Ctrl+S", .label = "save" },
        .{ .key = "Ctrl+W", .label = "save as" },
        .{ .key = "Ctrl+O", .label = "open" },
        .{ .key = "Ctrl+Q", .label = "close tab" },
        .{ .key = "Ctrl+Z", .label = "undo" },
        .{ .key = "Ctrl+Y", .label = "redo" },
        .{ .key = "Ctrl+X", .label = "cut" },
        .{ .key = "Ctrl+C", .label = "copy" },
        .{ .key = "Ctrl+V", .label = "paste" },
        .{ .key = "Ctrl+A", .label = "mark" },
        .{ .key = "Ctrl+F", .label = "find" },
        .{ .key = "Ctrl+B", .label = "find back" },
        .{ .key = "Ctrl+G", .label = "next match" },
        .{ .key = "Ctrl+D", .label = "previous match" },
        .{ .key = "Ctrl+J", .label = "go to line" },
        .{ .key = "Ctrl+P", .label = "position" },
    } },
    .{ .title = "Terminal and Claude", .keys = &.{
        .{ .key = "", .label = "Inside them only Ctrl+T, Ctrl+], Ctrl+N, Ctrl+PgUp/PgDn and F1 stay here." },
        .{ .key = "", .label = "Type exit in a terminal or /exit in Claude to close it." },
    } },
};

fn drawHelp(win: vaxis.Window) void {
    const w: u16 = @min(win.width -| 2, 92);
    const inner: u16 = w -| 2;
    var lines: u16 = 1;
    for (help_sections) |s| {
        var kw: usize = 0;
        var lw: usize = 0;
        var text_only: usize = 0;
        for (s.keys) |k| {
            if (k.key.len == 0) text_only += 1;
            kw = @max(kw, k.key.len);
            lw = @max(lw, k.label.len);
        }
        const cell = kw + 2 + lw + 3;
        const cols = @max(1, @min(3, inner / @max(cell, 1)));
        const pairs = s.keys.len - text_only;
        lines += 2 + @as(u16, @intCast((pairs + cols - 1) / cols + text_only));
    }
    const h: u16 = @min(win.height -| 1, lines + 2);
    const box = win.child(.{
        .x_off = (win.width -| w) / 2,
        .y_off = (win.height -| h) / 3,
        .width = w,
        .height = h,
        .border = .{ .where = .all, .style = ink(blue) },
    });
    box.clear();

    var y: u16 = 0;
    for (help_sections) |s| {
        if (y >= box.height) break;
        _ = put(box.child(.{ .y_off = y, .height = 1 }), 1, s.title, inkBold(yellow));
        y += 1;
        var kw: usize = 0;
        var lw: usize = 0;
        for (s.keys) |k| {
            kw = @max(kw, k.key.len);
            lw = @max(lw, k.label.len);
        }
        const cell: u16 = @intCast(kw + 2 + lw + 3);
        const cols: u16 = @max(1, @min(3, inner / @max(cell, 1)));
        var i: u16 = 0;
        for (s.keys) |k| {
            if (k.key.len == 0) {
                if (i % cols != 0) y += 1;
                i = 0;
                if (y < box.height) _ = put(box.child(.{ .y_off = y, .height = 1 }), 3, k.label, .{});
                y += 1;
                continue;
            }
            if (y >= box.height) break;
            const row = box.child(.{ .y_off = y, .height = 1 });
            const x: u16 = 3 + (i % cols) * cell;
            _ = put(row, x, k.key, inkBold(cyan));
            _ = put(row, x + @as(u16, @intCast(kw)) + 2, k.label, .{});
            i += 1;
            if (i % cols == 0) y += 1;
        }
        if (i % cols != 0) y += 1;
        y += 1;
    }
    if (y < box.height) _ = put(box.child(.{ .y_off = y, .height = 1 }), 1, "Any key closes this.", dim);
}
