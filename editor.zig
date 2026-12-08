const std = @import("std");
const term = @import("term.zig");
const screen_mod = @import("screen.zig");
const buffer_mod = @import("buffer.zig");
const clipboard_mod = @import("clipboard.zig");
const exec = @import("exec.zig");
const layout_mod = @import("layout.zig");
const recovery = @import("recovery.zig");
const syntax = @import("syntax.zig");
const diff_mod = @import("diff.zig");
const config_mod = @import("config.zig");
const session_mod = @import("session.zig");
const symbols = @import("symbols.zig");

const Screen = screen_mod.Screen;
const Style = screen_mod.Style;
const Buffer = buffer_mod.Buffer;
const Clipboard = clipboard_mod.Clipboard;
const Layout = layout_mod.Layout;
const Pane = layout_mod.Pane;
const PaneButton = layout_mod.PaneButton;
const GlobalButton = layout_mod.GlobalButton;

const FocusTarget = enum {
    body,
    tag,
    search,
    replace_find,
    replace_with,
    goto_line,
    pipe_cmd,
    grep_cmd,
};

const DragMode = union(enum) {
    none,
    select_body: struct { col: usize, pane: usize },
    select_tag: struct { col: usize, pane: usize },
    resize_col: usize,
    resize_pane: struct { col: usize, pane: usize },
};

const JumpEntry = struct {
    path: []u8,
    cursor: usize,
    scroll_y: usize,

    fn deinit(self: *JumpEntry, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
    }
};

const GlobalBtnSpec = struct {
    kind: GlobalButton,
    label: []const u8,
};

const global_buttons = [_]GlobalBtnSpec{
    .{ .kind = .new_col, .label = "NewCol" },
    .{ .kind = .lines, .label = "Lines" },
    .{ .kind = .exit, .label = "Exit" },
};

const PaneBtnSpec = struct {
    kind: PaneButton,
    label: []const u8,
};

const pane_buttons = [_]PaneBtnSpec{
    .{ .kind = .new, .label = "New" },
    .{ .kind = .zerox, .label = "Zerox" },
    .{ .kind = .copy, .label = "Copy" },
    .{ .kind = .cut, .label = "Cut" },
    .{ .kind = .paste, .label = "Paste" },
    .{ .kind = .save, .label = "Save" },
    .{ .kind = .close, .label = "X" },
};

pub const Editor = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    terminal: term.Terminal,
    screen: Screen,
    layout: Layout,
    clipboard: Clipboard,
    search_buf: Buffer,
    replace_buf: Buffer,
    goto_buf: Buffer,
    pipe_buf: Buffer,
    grep_buf: Buffer,
    cfg: config_mod.Config = .{},
    cfg_watcher: config_mod.ConfigWatcher = .{},
    watch_cmd: ?[]u8 = null,
    jump_back: std.ArrayList(JumpEntry) = .empty,
    jump_forward: std.ArrayList(JumpEntry) = .empty,
    focus: FocusTarget = .body,
    show_lines: bool = false,
    syntax_enabled: bool = true,
    auto_pairs: bool = true,
    scroll_lines: usize = 3,
    running: bool = true,
    warn_exit: bool = false,
    pending_save: bool = false,
    drag: DragMode = .none,
    mouse_left_down: bool = false,
    mouse_middle_down: bool = false,
    mouse_right_down: bool = false,
    mouse_chord_fired: bool = false,
    pre_click_anchor: ?usize = null,
    pre_click_cursor: ?usize = null,
    last_click_ns: i96 = 0,
    last_click_x: u16 = 0,
    last_click_y: u16 = 0,
    click_count: u8 = 0,
    autosave_ticks: u32 = 0,
    status_msg: [256]u8 = undefined,
    status_len: usize = 0,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, files: []const []const u8, stdin_data: ?[]const u8, resume_session: bool) !Editor {
        var terminal = try term.Terminal.init(allocator);
        errdefer terminal.deinit();

        var screen = try Screen.init(allocator, terminal.size.cols, terminal.size.rows);
        errdefer screen.deinit();

        var layout = Layout.init(allocator);
        errdefer layout.deinit();

        var search_buf = try Buffer.init(allocator);
        errdefer search_buf.deinit();
        var replace_buf = try Buffer.init(allocator);
        errdefer replace_buf.deinit();
        var goto_buf = try Buffer.init(allocator);
        errdefer goto_buf.deinit();
        var pipe_buf = try Buffer.init(allocator);
        errdefer pipe_buf.deinit();
        var grep_buf = try Buffer.init(allocator);
        errdefer grep_buf.deinit();

        const cfg = config_mod.loadConfig(allocator, io);
        const cfg_watcher = config_mod.ConfigWatcher.init(allocator);

        var ed = Editor{
            .allocator = allocator,
            .io = io,
            .terminal = terminal,
            .screen = screen,
            .layout = layout,
            .clipboard = Clipboard.init(allocator),
            .search_buf = search_buf,
            .replace_buf = replace_buf,
            .goto_buf = goto_buf,
            .pipe_buf = pipe_buf,
            .grep_buf = grep_buf,
            .cfg = cfg,
            .cfg_watcher = cfg_watcher,
            .show_lines = cfg.line_numbers,
            .syntax_enabled = cfg.syntax,
            .auto_pairs = cfg.auto_pairs,
            .scroll_lines = cfg.scroll_lines,
        };

        if (stdin_data) |data| {
            const pane = try ed.layout.addColumn("+stdin");
            try pane.body.setTextRaw(data);
        }

        if (resume_session and files.len == 0 and stdin_data == null) {
            ed.actionLoadSession(null) catch {};
        }

        if (files.len == 0 and ed.layout.columns.items.len == 0) {
            const p = try ed.layout.addColumn("");
            p.body.indent_width = cfg.tab_width;
        } else if (files.len > 0) {
            for (files, 0..) |path, i| {
                const pane = if (ed.layout.columns.items.len == 0)
                    try ed.layout.addColumn(path)
                else if (i == 0 and stdin_data != null)
                    try ed.layout.addColumn(path)
                else if (i == 1 and files.len <= 2 and stdin_data == null)
                    try ed.layout.addColumn(path)
                else
                    try ed.layout.addPaneToColumn(ed.layout.columns.items.len - 1, path);
                pane.body.indent_width = cfg.tab_width;
                ed.loadPaneWithRecovery(pane, path);
            }
            ed.layout.active_col = 0;
            ed.layout.active_pane = 0;
        }

        return ed;
    }

    pub fn deinit(self: *Editor) void {
        if (self.watch_cmd) |w| self.allocator.free(w);
        for (self.jump_back.items) |*j| j.deinit(self.allocator);
        self.jump_back.deinit(self.allocator);
        for (self.jump_forward.items) |*j| j.deinit(self.allocator);
        self.jump_forward.deinit(self.allocator);
        self.cfg_watcher.deinit();
        self.grep_buf.deinit();
        self.pipe_buf.deinit();
        self.goto_buf.deinit();
        self.replace_buf.deinit();
        self.search_buf.deinit();
        self.clipboard.deinit();
        self.layout.deinit();
        self.screen.deinit();
        self.terminal.deinit();
    }

    pub fn setStatus(self: *Editor, msg: []const u8) void {
        const n = @min(msg.len, self.status_msg.len);
        @memcpy(self.status_msg[0..n], msg[0..n]);
        self.status_len = n;
    }

    pub fn setStatusFmt(self: *Editor, comptime fmt: []const u8, args: anytype) void {
        const res = std.fmt.bufPrint(&self.status_msg, fmt, args) catch {
            self.status_len = self.status_msg.len;
            return;
        };
        self.status_len = res.len;
    }

    pub fn run(self: *Editor) !void {
        while (self.running) {
            try self.render();
            const ev = try self.terminal.pollEvent(250);
            try self.handleEvent(ev);
            if (self.cfg_watcher.checkReload()) {
                self.reloadConfigLive();
            }
            self.autosave_ticks += 1;
            if (self.autosave_ticks >= 8) {
                self.autosave_ticks = 0;
                self.flushRecoveryAll();
                self.checkExternalFileChanges();
            }
        }
    }

    fn checkExternalFileChanges(self: *Editor) void {
        for (self.layout.columns.items) |col| {
            for (col.panes.items) |pane| {
                const path = pane.filePath();
                if (path.len == 0 or pane.body.is_dir or std.mem.startsWith(u8, path, "+")) continue;
                if (!pane.body.changedOnDisk(self.io, path)) {
                    pane.external_notified = false;
                    continue;
                }
                if (!pane.body.isDirty()) {
                    const old_cursor = pane.body.cursor;
                    const old_scroll_y = pane.scroll_y;
                    const w: u16 = if (pane.body_rect.w > 0) pane.body_rect.w else self.screen.width;
                    pane.body.loadFromPathWidth(self.io, path, w) catch continue;
                    pane.body.detectIndent(syntax.detectLanguage(path));
                    pane.body.cursor = @min(old_cursor, pane.body.data.items.len);
                    const max_scroll = if (pane.body.lineCount() > 1) pane.body.lineCount() - 1 else 0;
                    pane.scroll_y = @min(old_scroll_y, max_scroll);
                    pane.warn_external = false;
                    pane.external_notified = false;
                    self.setStatusFmt("Reloaded {s} (changed on disk)", .{path});
                } else if (!pane.external_notified) {
                    pane.external_notified = true;
                    self.setStatusFmt("File changed on disk: {s} (Alt+R to reload, Save twice to overwrite)", .{path});
                }
            }
        }
    }

    fn reloadConfigLive(self: *Editor) void {
        const cfg = config_mod.loadConfig(self.allocator, self.io);
        self.cfg = cfg;
        self.show_lines = cfg.line_numbers;
        self.syntax_enabled = cfg.syntax;
        self.auto_pairs = cfg.auto_pairs;
        self.scroll_lines = cfg.scroll_lines;
        self.setStatus("Config reloaded");
    }

    fn loadPaneWithRecovery(self: *Editor, pane: *Pane, path: []const u8) void {
        const w: u16 = if (pane.body_rect.w > 0) pane.body_rect.w else self.screen.width;
        pane.body.loadFromPathWidth(self.io, path, w) catch |err| {
            self.setStatusFmt("Open failed ({s}): {s}", .{ path, @errorName(err) });
            return;
        };
        if (pane.body.is_dir) return;
        pane.body.detectIndent(syntax.detectLanguage(path));
        if (recovery.readRecovery(self.allocator, self.io, path)) |rec_val| {
            var rec = rec_val;
            defer rec.deinit(self.allocator);
            if (!std.mem.eql(u8, rec.content, pane.body.data.items)) {
                const disk_mtime = pane.body.disk_mtime;
                const disk_changed = if (rec.base_mtime) |bm|
                    (if (disk_mtime) |dm| !bm.eql(dm) else true)
                else
                    false;

                pane.body.setTextRaw(rec.content) catch return;
                pane.body.saved_undo_depth = null; // mark dirty so user sees '*'
                pane.recovery_seq = pane.body.edit_seq;
                pane.recovery_written = true;
                pane.setRecoveryPath(path);

                if (disk_changed) {
                    // Keep base_mtime so actionSaveActive catches the mismatch and warns before overwriting
                    pane.body.disk_mtime = rec.base_mtime;
                    pane.warn_external = false;
                    self.setStatusFmt("Recovered draft for {s}, BUT file changed on disk! (Save twice to overwrite, Alt+R for disk)", .{path});
                } else {
                    pane.body.disk_mtime = disk_mtime;
                    self.setStatusFmt("Recovered unsaved changes for {s} (Save to keep, Alt+R to discard)", .{path});
                }
            } else {
                recovery.removeRecovery(self.allocator, path);
            }
        }
    }

    fn removePaneRecovery(self: *Editor, pane: *Pane) void {
        if (pane.recovery_path) |rp| {
            recovery.removeRecovery(self.allocator, rp);
        }
        const cur_path = pane.filePath();
        if (cur_path.len > 0) {
            recovery.removeRecovery(self.allocator, cur_path);
        }
        pane.clearRecoveryPath();
    }

    fn flushRecoveryAll(self: *Editor) void {
        for (self.layout.columns.items) |col| {
            for (col.panes.items) |pane| {
                const path = pane.filePath();
                if (path.len == 0 or pane.body.is_dir) continue;
                if (pane.body.isDirty()) {
                    const path_changed = if (pane.recovery_path) |rp| !std.mem.eql(u8, rp, path) else false;
                    if (!pane.recovery_written or pane.recovery_seq != pane.body.edit_seq or path_changed) {
                        if (path_changed) {
                            if (pane.recovery_path) |rp| recovery.removeRecovery(self.allocator, rp);
                        }
                        recovery.writeRecovery(
                            self.allocator,
                            self.io,
                            path,
                            pane.body.data.items,
                            pane.body.disk_mtime,
                        ) catch continue;
                        pane.recovery_seq = pane.body.edit_seq;
                        pane.recovery_written = true;
                        pane.setRecoveryPath(path);
                    }
                } else if (pane.recovery_written) {
                    self.removePaneRecovery(pane);
                }
            }
        }
    }

    fn clearRecoveryAll(self: *Editor) void {
        for (self.layout.columns.items) |col| {
            for (col.panes.items) |pane| {
                if (pane.recovery_written or pane.recovery_path != null) {
                    self.removePaneRecovery(pane);
                }
            }
        }
    }

    fn handleEvent(self: *Editor, ev: term.Event) !void {
        switch (ev) {
            .none => {},
            .terminate => {
                // Killed by SIGTERM/SIGHUP: flush unsaved buffers to recovery and exit cleanly
                self.flushRecoveryAll();
                self.running = false;
            },
            .resize => |sz| {
                try self.screen.resize(sz.cols, sz.rows);
            },
            .paste => |text| {
                self.warn_exit = false;
                const buf = self.focusedBuffer() orelse return;
                try buf.insertText(text);
                if (self.layout.activePane()) |p| {
                    p.warn_unsaved = false;
                    p.ensureCursorVisible(self.show_lines);
                }
            },
            .key => |ke| try self.handleKey(ke),
            .mouse => |me| try self.handleMouse(me),
        }
    }

    fn hasBottomBar(self: *const Editor) bool {
        return switch (self.focus) {
            .search, .replace_find, .replace_with, .goto_line, .pipe_cmd, .grep_cmd => true,
            .body, .tag => false,
        };
    }

    fn focusedBuffer(self: *Editor) ?*Buffer {
        return switch (self.focus) {
            .search, .replace_find => &self.search_buf,
            .replace_with => &self.replace_buf,
            .goto_line => &self.goto_buf,
            .pipe_cmd => &self.pipe_buf,
            .grep_cmd => &self.grep_buf,
            .tag => if (self.layout.activePane()) |p| &p.tag else null,
            .body => if (self.layout.activePane()) |p| p.body else null,
        };
    }

    fn switchActivePane(self: *Editor, new_col: usize, new_pane: usize) void {
        if (new_col == self.layout.active_col and new_pane == self.layout.active_pane) return;
        const old_pane = self.layout.activePane();
        if (old_pane) |op| {
            op.saved_cursor = op.body.cursor;
        }
        self.layout.active_col = new_col;
        self.layout.active_pane = new_pane;
        if (self.layout.activePane()) |np| {
            if (old_pane) |op| {
                if (op.shared == np.shared) {
                    np.body.cursor = @min(np.saved_cursor, np.body.data.items.len);
                    np.body.anchor = null;
                    np.body.desired_col = null;
                }
            }
        }
    }

    fn handlePromptKey(self: *Editor, ke: term.KeyEvent) !bool {
        if (!self.hasBottomBar()) return false;
        const prompt_buf = self.focusedBuffer() orelse return true;

        switch (ke.key) {
            .escape => {
                self.focus = .body;
                self.setStatus("");
                return true;
            },
            .tab => {
                if (self.focus == .replace_find) {
                    self.focus = .replace_with;
                    self.replace_buf.selectAll();
                } else if (self.focus == .replace_with) {
                    self.focus = .replace_find;
                    self.search_buf.selectAll();
                }
                return true;
            },
            .enter => {
                switch (self.focus) {
                    .search => {
                        if (self.layout.activePane()) |p| {
                            if (p.body.findNext(self.search_buf.data.items)) {
                                p.ensureCursorVisible(self.show_lines);
                                self.setStatus("Match found");
                            } else {
                                self.setStatus("No match");
                            }
                        }
                    },
                    .replace_find => {
                        self.focus = .replace_with;
                        self.replace_buf.selectAll();
                    },
                    .replace_with => {
                        if (self.layout.activePane()) |p| {
                            if (try p.body.replaceCurrentOrNext(self.search_buf.data.items, self.replace_buf.data.items)) {
                                p.warn_unsaved = false;
                                p.ensureCursorVisible(self.show_lines);
                                self.setStatus("Replaced match");
                            } else {
                                self.setStatus("No match");
                            }
                        }
                    },
                    .goto_line => {
                        try self.executeGotoLine();
                    },
                    .pipe_cmd => {
                        const cmd = std.mem.trim(u8, self.pipe_buf.data.items, " \t\r\n");
                        self.focus = .body;
                        if (cmd.len > 0) {
                            try self.pipeActiveThroughCommand(cmd);
                        }
                    },
                    .grep_cmd => {
                        const query = std.mem.trim(u8, self.grep_buf.data.items, " \t\r\n");
                        self.focus = .body;
                        if (query.len > 0) {
                            try self.runProjectSearch(query);
                        }
                    },
                    else => {},
                }
                return true;
            },
            .up => {
                if (self.focus == .search or self.focus == .replace_find or self.focus == .replace_with) {
                    if (self.layout.activePane()) |p| {
                        if (p.body.findPrev(self.search_buf.data.items)) {
                            p.ensureCursorVisible(self.show_lines);
                            self.setStatus("Previous match");
                        } else {
                            self.setStatus("No match");
                        }
                    }
                }
                return true;
            },
            .down => {
                if (self.focus == .search or self.focus == .replace_find or self.focus == .replace_with) {
                    if (self.layout.activePane()) |p| {
                        if (p.body.findNext(self.search_buf.data.items)) {
                            p.ensureCursorVisible(self.show_lines);
                            self.setStatus("Next match");
                        } else {
                            self.setStatus("No match");
                        }
                    }
                }
                return true;
            },
            .backspace => {
                if (ke.mods.ctrl or ke.mods.alt) {
                    try prompt_buf.deleteWordBackward();
                } else {
                    try prompt_buf.backspace();
                }
                return true;
            },
            .delete => {
                try prompt_buf.deleteForward();
                return true;
            },
            .left => {
                prompt_buf.moveLeft(ke.mods.shift);
                return true;
            },
            .right => {
                prompt_buf.moveRight(ke.mods.shift);
                return true;
            },
            .home => {
                prompt_buf.moveHome(ke.mods.shift);
                return true;
            },
            .end => {
                prompt_buf.moveEnd(ke.mods.shift);
                return true;
            },
            .char => |cp| {
                if (ke.mods.ctrl) {
                    if (cp == 'f' or cp == 'h' or cp == 'g' or cp == 'p') {
                        self.focus = .body;
                        return true;
                    }
                    if (cp == 'a' and (self.focus == .replace_find or self.focus == .replace_with)) {
                        if (self.layout.activePane()) |p| {
                            const count = try p.body.replaceAll(self.search_buf.data.items, self.replace_buf.data.items);
                            if (count > 0) p.warn_unsaved = false;
                            p.ensureCursorVisible(self.show_lines);
                            self.setStatusFmt("Replaced {d} occurrence(s)", .{count});
                            self.focus = .body;
                        }
                        return true;
                    }
                    if (cp == 'a') {
                        prompt_buf.selectAll();
                        return true;
                    }
                    if (cp == 'v') {
                        try self.actionPaste();
                        return true;
                    }
                    return true;
                }
                if (!ke.mods.alt) {
                    try prompt_buf.insertCodepoint(cp);
                }
                return true;
            },
            else => return true,
        }
    }

    fn executeGotoLine(self: *Editor) !void {
        const raw = std.mem.trim(u8, self.goto_buf.data.items, " \t\r\n");
        self.focus = .body;
        if (raw.len == 0) return;
        const pane = self.layout.activePane() orelse return;

        var line_num: usize = 1;
        var col_num: usize = 1;
        if (std.mem.indexOfScalar(u8, raw, ':')) |colon| {
            line_num = std.fmt.parseInt(usize, raw[0..colon], 10) catch {
                self.setStatus("Invalid line number");
                return;
            };
            col_num = std.fmt.parseInt(usize, raw[colon + 1 ..], 10) catch 1;
        } else {
            line_num = std.fmt.parseInt(usize, raw, 10) catch {
                self.setStatus("Invalid line number");
                return;
            };
        }

        const ln = if (line_num > 0) line_num - 1 else 0;
        const cl = if (col_num > 0) col_num - 1 else 0;
        try self.recordJump();
        pane.body.setCursorLineCol(ln, cl, false);
        pane.ensureCursorVisible(self.show_lines);
        self.setStatusFmt("Line {d}", .{ln + 1});
    }

    fn handleKey(self: *Editor, ke: term.KeyEvent) !void {
        if (try self.handlePromptKey(ke)) return;

        // Global / editor shortcuts
        if (ke.mods.ctrl and !ke.mods.alt) {
            switch (ke.key) {
                .char => |cp| switch (cp) {
                    'q' => {
                        self.requestExit();
                        return;
                    },
                    's' => {
                        self.warn_exit = false;
                        try self.actionSaveActive();
                        return;
                    },
                    'c' => {
                        self.warn_exit = false;
                        try self.actionCopy();
                        return;
                    },
                    'x' => {
                        self.warn_exit = false;
                        try self.actionCut();
                        return;
                    },
                    'v' => {
                        self.warn_exit = false;
                        try self.actionPaste();
                        return;
                    },
                    'z' => {
                        self.warn_exit = false;
                        if (self.focusedBuffer()) |b| {
                            if (try b.undo()) {
                                self.setStatus("Undo");
                            }
                        }
                        if (self.layout.activePane()) |p| p.ensureCursorVisible(self.show_lines);
                        return;
                    },
                    'y' => {
                        self.warn_exit = false;
                        if (self.focusedBuffer()) |b| {
                            if (try b.redo()) {
                                self.setStatus("Redo");
                            }
                        }
                        if (self.layout.activePane()) |p| p.ensureCursorVisible(self.show_lines);
                        return;
                    },
                    'a' => {
                        if (self.focusedBuffer()) |b| b.selectAll();
                        return;
                    },
                    'f' => {
                        self.warn_exit = false;
                        self.focus = .search;
                        self.search_buf.selectAll();
                        self.setStatus("Find (Enter: next, Up: prev, Esc: close)");
                        return;
                    },
                    'h' => {
                        self.warn_exit = false;
                        self.focus = .replace_find;
                        self.search_buf.selectAll();
                        self.setStatus("Replace (Tab: switch, Enter: next, Ctrl+A: all, Esc: close)");
                        return;
                    },
                    'g' => {
                        self.warn_exit = false;
                        self.focus = .goto_line;
                        self.goto_buf.selectAll();
                        self.setStatus("Go to line[:col]");
                        return;
                    },
                    'p' => {
                        self.warn_exit = false;
                        self.focus = .pipe_cmd;
                        self.pipe_buf.selectAll();
                        self.setStatus("Pipe selection (or buffer) through shell command");
                        return;
                    },
                    'd' => {
                        self.warn_exit = false;
                        if (self.focus == .body) {
                            if (self.layout.activePane()) |p| {
                                try p.body.duplicateLineOrSelection();
                                p.warn_unsaved = false;
                                p.ensureCursorVisible(self.show_lines);
                            }
                        }
                        return;
                    },
                    'k' => {
                        self.warn_exit = false;
                        if (self.focus == .body) {
                            if (self.layout.activePane()) |p| {
                                try p.body.deleteCurrentLines();
                                p.warn_unsaved = false;
                                p.ensureCursorVisible(self.show_lines);
                            }
                        }
                        return;
                    },
                    'n' => {
                        self.warn_exit = false;
                        _ = try self.layout.addPaneToColumn(self.layout.active_col, "");
                        self.focus = .body;
                        self.setStatus("New pane");
                        return;
                    },
                    'w' => {
                        self.warn_exit = false;
                        self.actionCloseActive();
                        return;
                    },
                    'l' => {
                        self.show_lines = !self.show_lines;
                        self.setStatus(if (self.show_lines) "Line numbers: on" else "Line numbers: off");
                        return;
                    },
                    'r' => {
                        self.warn_exit = false;
                        try self.actionRunCommand();
                        return;
                    },
                    'o' => {
                        self.warn_exit = false;
                        try self.actionOpenUnderCursor();
                        return;
                    },
                    '/' => {
                        self.warn_exit = false;
                        try self.actionToggleComment();
                        return;
                    },
                    else => {},
                },
                .left => {
                    if (self.focusedBuffer()) |b| b.moveWordLeft(ke.mods.shift);
                    if (self.layout.activePane()) |p| p.ensureCursorVisible(self.show_lines);
                    return;
                },
                .right => {
                    if (self.focusedBuffer()) |b| b.moveWordRight(ke.mods.shift);
                    if (self.layout.activePane()) |p| p.ensureCursorVisible(self.show_lines);
                    return;
                },
                .up => {
                    if (self.focus == .body) {
                        if (self.layout.activePane()) |p| {
                            if (try p.body.moveLinesUp()) {
                                p.warn_unsaved = false;
                                p.ensureCursorVisible(self.show_lines);
                            }
                        }
                    }
                    return;
                },
                .down => {
                    if (self.focus == .body) {
                        if (self.layout.activePane()) |p| {
                            if (try p.body.moveLinesDown()) {
                                p.warn_unsaved = false;
                                p.ensureCursorVisible(self.show_lines);
                            }
                        }
                    }
                    return;
                },
                .backspace => {
                    self.warn_exit = false;
                    if (self.focusedBuffer()) |b| {
                        try b.deleteWordBackward();
                        if (self.layout.activePane()) |p| {
                            if (self.focus == .body) p.warn_unsaved = false;
                            p.ensureCursorVisible(self.show_lines);
                        }
                    }
                    return;
                },
                else => {},
            }
        }

        // Alt shortcuts: focus navigation, command execution, open target
        if (ke.mods.alt and !ke.mods.ctrl) {
            switch (ke.key) {
                .enter => {
                    self.warn_exit = false;
                    try self.actionRunCommand();
                    return;
                },
                .left => {
                    if (ke.mods.shift) {
                        if (try self.layout.moveActivePaneColumn(-1)) {
                            self.setStatus("Moved pane left");
                        }
                    } else if (self.layout.active_col > 0) {
                        const nc = self.layout.active_col - 1;
                        const np = @min(self.layout.active_pane, self.layout.columns.items[nc].panes.items.len - 1);
                        self.switchActivePane(nc, np);
                        self.focus = .body;
                    }
                    return;
                },
                .right => {
                    if (ke.mods.shift) {
                        if (try self.layout.moveActivePaneColumn(1)) {
                            self.setStatus("Moved pane right");
                        }
                    } else if (self.layout.active_col + 1 < self.layout.columns.items.len) {
                        const nc = self.layout.active_col + 1;
                        const np = @min(self.layout.active_pane, self.layout.columns.items[nc].panes.items.len - 1);
                        self.switchActivePane(nc, np);
                        self.focus = .body;
                    }
                    return;
                },
                .up => {
                    if (ke.mods.shift) {
                        if (self.focus == .body) {
                            if (self.layout.activePane()) |p| {
                                if (try p.body.moveLinesUp()) {
                                    p.warn_unsaved = false;
                                    p.ensureCursorVisible(self.show_lines);
                                }
                            }
                        }
                    } else if (self.layout.active_pane > 0) {
                        self.switchActivePane(self.layout.active_col, self.layout.active_pane - 1);
                        self.focus = .body;
                    }
                    return;
                },
                .down => {
                    if (ke.mods.shift) {
                        if (self.focus == .body) {
                            if (self.layout.activePane()) |p| {
                                if (try p.body.moveLinesDown()) {
                                    p.warn_unsaved = false;
                                    p.ensureCursorVisible(self.show_lines);
                                }
                            }
                        }
                    } else {
                        const col = &self.layout.columns.items[self.layout.active_col];
                        if (self.layout.active_pane + 1 < col.panes.items.len) {
                            self.switchActivePane(self.layout.active_col, self.layout.active_pane + 1);
                            self.focus = .body;
                        }
                    }
                    return;
                },
                .backspace => {
                    self.warn_exit = false;
                    if (self.focusedBuffer()) |b| {
                        try b.deleteWordBackward();
                        if (self.layout.activePane()) |p| {
                            if (self.focus == .body) p.warn_unsaved = false;
                            p.ensureCursorVisible(self.show_lines);
                        }
                    }
                    return;
                },
                .char => |cp| switch (cp) {
                    'd' => {
                        self.warn_exit = false;
                        try self.actionZerox();
                        return;
                    },
                    'f' => {
                        self.warn_exit = false;
                        try self.actionSearchWordUnderCursor();
                        return;
                    },
                    'g' => {
                        self.warn_exit = false;
                        self.focus = .grep_cmd;
                        self.grep_buf.selectAll();
                        self.setStatus("Project search into +Search");
                        return;
                    },
                    'v' => {
                        self.warn_exit = false;
                        try self.actionShowDiff();
                        return;
                    },
                    '.' => {
                        self.warn_exit = false;
                        try self.actionGotoDefinition();
                        return;
                    },
                    'm' => {
                        self.warn_exit = false;
                        try self.actionShowOutline();
                        return;
                    },
                    '[' => {
                        self.warn_exit = false;
                        try self.actionJumpBack();
                        return;
                    },
                    ']' => {
                        self.warn_exit = false;
                        try self.actionJumpForward();
                        return;
                    },
                    'n' => {
                        self.warn_exit = false;
                        try self.actionFindNextQuick();
                        return;
                    },
                    'p' => {
                        self.warn_exit = false;
                        try self.actionFindPrevQuick();
                        return;
                    },
                    '=', '+' => {
                        self.warn_exit = false;
                        try self.actionIncrementNumber(1);
                        return;
                    },
                    '-' => {
                        self.warn_exit = false;
                        try self.actionIncrementNumber(-1);
                        return;
                    },
                    'h' => {
                        self.warn_exit = false;
                        self.focus = .replace_find;
                        self.search_buf.selectAll();
                        self.setStatus("Replace (Tab: switch, Enter: next, Ctrl+A: all, Esc: close)");
                        return;
                    },
                    'o' => {
                        try self.actionOpenUnderCursor();
                        return;
                    },
                    'r' => {
                        try self.actionReloadActive();
                        return;
                    },
                    's' => {
                        self.syntax_enabled = !self.syntax_enabled;
                        self.setStatus(if (self.syntax_enabled) "Syntax highlight: on" else "Syntax highlight: off");
                        return;
                    },
                    't' => {
                        self.focus = if (self.focus == .tag) .body else .tag;
                        return;
                    },
                    else => {},
                },
                else => {},
            }
        }

        self.warn_exit = false;
        const pane = self.layout.activePane() orelse return;
        const buf = if (self.focus == .tag) &pane.tag else pane.body;

        switch (ke.key) {
            .escape => {
                buf.clearSelection();
                if (self.focus == .tag) {
                    self.pending_save = false;
                    self.focus = .body;
                }
            },
            .enter => {
                if (self.focus == .tag) {
                    if (self.pending_save) {
                        self.pending_save = false;
                        try self.actionSaveActive();
                        if (pane.filePath().len > 0) {
                            self.focus = .body;
                        }
                    } else {
                        const cmd = pane.tagCommand();
                        if (cmd.len > 0) {
                            try self.runCommandIntoOutput(cmd);
                        } else {
                            const path = pane.filePath();
                            if (path.len > 0) {
                                if (pane.body.isDirty()) {
                                    self.focus = .body;
                                    self.setStatusFmt("Path set to {s} (Ctrl+S to save)", .{path});
                                } else {
                                    self.loadPaneWithRecovery(pane, path);
                                    self.focus = .body;
                                }
                            } else {
                                self.focus = .body;
                            }
                        }
                    }
                } else {
                    try buf.insertNewlineAutoIndent();
                    pane.warn_unsaved = false;
                }
            },
            .tab => {
                if (self.focus == .body) {
                    if (ke.mods.shift) {
                        try buf.outdent();
                    } else {
                        try buf.insertTab();
                    }
                    pane.warn_unsaved = false;
                } else if (self.focus == .tag) {
                    try self.completeTagPath();
                } else {
                    self.focus = .body;
                }
            },
            .backspace => {
                try buf.backspace();
                if (self.focus == .body) pane.warn_unsaved = false;
            },
            .delete => {
                try buf.deleteForward();
                if (self.focus == .body) pane.warn_unsaved = false;
            },
            .left => buf.moveLeft(ke.mods.shift),
            .right => buf.moveRight(ke.mods.shift),
            .up => if (self.focus == .body) buf.moveUp(ke.mods.shift),
            .down => if (self.focus == .body) buf.moveDown(ke.mods.shift),
            .home => buf.moveHome(ke.mods.shift),
            .end => buf.moveEnd(ke.mods.shift),
            .page_up => {
                if (self.focus == .body) {
                    const step: isize = @max(@as(isize, pane.body_rect.h) - 2, 1);
                    buf.movePage(-step, ke.mods.shift);
                }
            },
            .page_down => {
                if (self.focus == .body) {
                    const step: isize = @max(@as(isize, pane.body_rect.h) - 2, 1);
                    buf.movePage(step, ke.mods.shift);
                }
            },
            .char => |cp| {
                if (!ke.mods.ctrl and !ke.mods.alt) {
                    if (self.focus == .body) {
                        if (self.auto_pairs) {
                            try buf.insertCodepointAutoPair(cp);
                        } else {
                            try buf.insertCodepoint(cp);
                        }
                        pane.warn_unsaved = false;
                    } else {
                        try buf.insertCodepoint(cp);
                    }
                }
            },
            .f => |num| {
                if (num == 3) {
                    if (ke.mods.shift) {
                        try self.actionFindPrevQuick();
                    } else {
                        try self.actionFindNextQuick();
                    }
                    return;
                }
                if (num == 12) {
                    try self.actionGotoDefinition();
                    return;
                }
            },
        }

        if (self.focus == .body) {
            pane.ensureCursorVisible(self.show_lines);
        }
    }

    fn handleMouse(self: *Editor, me: term.MouseEvent) !void {
        self.layout.compute(self.screen.width, self.screen.height, self.hasBottomBar());

        switch (me.kind) {
            .scroll_up, .scroll_down => {
                if (self.findPaneAt(me.x, me.y)) |hit| {
                    const pane = self.layout.columns.items[hit.col].panes.items[hit.pane];
                    if (me.kind == .scroll_up) {
                        pane.scroll_y -|= self.scroll_lines;
                    } else {
                        const max_scroll = if (pane.body.lineCount() > 1) pane.body.lineCount() - 1 else 0;
                        pane.scroll_y = @min(pane.scroll_y + self.scroll_lines, max_scroll);
                    }
                }
            },
            .release => {
                self.drag = .none;
                if (me.button == .left) {
                    self.mouse_left_down = false;
                } else if (me.button == .middle) {
                    const fire_run = self.mouse_middle_down and !self.mouse_chord_fired;
                    self.mouse_middle_down = false;
                    if (fire_run) {
                        try self.actionRunCommand();
                    }
                } else if (me.button == .right) {
                    const fire_open = self.mouse_right_down and !self.mouse_chord_fired;
                    self.mouse_right_down = false;
                    if (fire_open) {
                        try self.actionOpenUnderCursor();
                    }
                }
                if (!self.mouse_left_down and !self.mouse_middle_down and !self.mouse_right_down) {
                    self.mouse_chord_fired = false;
                    self.pre_click_anchor = null;
                    self.pre_click_cursor = null;
                }
            },
            .drag => {
                if (self.mouse_chord_fired) return;
                switch (self.drag) {
                    .none => {},
                    .resize_col => |sep_idx| {
                        self.layout.resizeColumnSeparator(sep_idx, me.x);
                    },
                    .resize_pane => |target| {
                        self.layout.resizePaneVertical(target.col, target.pane, me.y);
                    },
                    .select_body => |target| {
                        if (target.col < self.layout.columns.items.len and
                            target.pane < self.layout.columns.items[target.col].panes.items.len)
                        {
                            const pane = self.layout.columns.items[target.col].panes.items[target.pane];
                            self.placeBodyCursorFromMouse(pane, me.x, me.y, true);
                            self.pre_click_anchor = null;
                            self.pre_click_cursor = null;
                        }
                    },
                    .select_tag => |target| {
                        if (target.col < self.layout.columns.items.len and
                            target.pane < self.layout.columns.items[target.col].panes.items.len)
                        {
                            const pane = self.layout.columns.items[target.col].panes.items[target.pane];
                            // Dragging a non-top pane's header vertically resizes the pane split
                            if (target.pane > 0 and me.y != pane.tag_rect.y) {
                                self.drag = .{ .resize_pane = .{ .col = target.col, .pane = target.pane } };
                                self.layout.resizePaneVertical(target.col, target.pane, me.y);
                            } else {
                                self.placeTagCursorFromMouse(pane, me.x, true);
                            }
                        }
                    },
                }
            },
            .press => {
                if (me.button == .left) self.mouse_left_down = true;
                if (me.button == .middle) self.mouse_middle_down = true;
                if (me.button == .right) self.mouse_right_down = true;

                // Mouse chords: LMB+RMB = Save, LMB+MMB = Cut, RMB+MMB = Paste.
                if (self.mouse_left_down and self.mouse_right_down) {
                    self.mouse_chord_fired = true;
                    self.drag = .none;
                    try self.actionSaveActive();
                    return;
                }
                if (self.mouse_left_down and self.mouse_middle_down) {
                    self.mouse_chord_fired = true;
                    self.drag = .none;
                    if (self.focusedBuffer()) |b| {
                        if (b.selectionRange() == null) {
                            if (self.pre_click_anchor) |a| {
                                if (self.pre_click_cursor) |c| {
                                    b.anchor = @min(a, b.data.items.len);
                                    b.cursor = @min(c, b.data.items.len);
                                }
                            }
                        }
                    }
                    try self.actionCut();
                    return;
                }
                if (self.mouse_right_down and self.mouse_middle_down) {
                    self.mouse_chord_fired = true;
                    self.drag = .none;
                    try self.actionPaste();
                    return;
                }

                if (me.y == 0 and me.button == .left) {
                    try self.handleGlobalBarClick(me.x);
                    return;
                }

                if (me.button == .left) {
                    if (self.layout.columnSeparatorAt(me.x, me.y)) |sep_idx| {
                        self.drag = .{ .resize_col = sep_idx };
                        return;
                    }
                }

                const hit = self.findPaneAt(me.x, me.y) orelse return;
                self.switchActivePane(hit.col, hit.pane);
                const pane = self.layout.columns.items[hit.col].panes.items[hit.pane];

                if (me.y == pane.tag_rect.y) {
                    if (me.button == .left) {
                        if (hitPaneButton(pane, me.x)) |btn| {
                            self.click_count = 0;
                            try self.handlePaneButton(hit.col, hit.pane, btn);
                            return;
                        }
                        self.focus = .tag;
                        const clicks = self.registerLeftClick(me.x, me.y);
                        self.placeTagCursorFromMouse(pane, me.x, me.mods.shift);
                        if (clicks == 2) {
                            pane.tag.selectWordAtCursor();
                            self.drag = .none;
                        } else if (clicks >= 3) {
                            pane.tag.selectAll();
                            self.drag = .none;
                        } else {
                            self.drag = .{ .select_tag = .{ .col = hit.col, .pane = hit.pane } };
                        }
                    } else if (me.button == .middle or me.button == .right) {
                        self.focus = .tag;
                        self.placeTagCursorFromMouse(pane, me.x, false);
                    }
                    return;
                }

                // Body click
                self.focus = .body;
                if (me.button == .left) {
                    if (pane.body.selectionRange() != null) {
                        self.pre_click_anchor = pane.body.anchor;
                        self.pre_click_cursor = pane.body.cursor;
                    } else {
                        self.pre_click_anchor = null;
                        self.pre_click_cursor = null;
                    }
                    if (me.mods.ctrl) {
                        self.click_count = 0;
                        self.placeBodyCursorFromMouse(pane, me.x, me.y, false);
                        try self.actionOpenUnderCursor();
                    } else {
                        const clicks = self.registerLeftClick(me.x, me.y);
                        self.placeBodyCursorFromMouse(pane, me.x, me.y, me.mods.shift);
                        if (clicks == 2) {
                            if (pane.body.is_dir) {
                                self.click_count = 0;
                                self.drag = .none;
                                try self.actionOpenUnderCursor();
                            } else {
                                pane.body.selectWordAtCursor();
                                self.drag = .none;
                            }
                        } else if (clicks >= 3) {
                            pane.body.selectLineAtCursor();
                            self.drag = .none;
                        } else {
                            self.drag = .{ .select_body = .{ .col = hit.col, .pane = hit.pane } };
                        }
                    }
                } else if (me.button == .middle or me.button == .right) {
                    if (pane.body.selectionRange() == null) {
                        self.placeBodyCursorFromMouse(pane, me.x, me.y, false);
                    }
                }
            },
        }
    }

    fn registerLeftClick(self: *Editor, x: u16, y: u16) u8 {
        const now = std.Io.Clock.awake.now(self.io).nanoseconds;
        const within_time = (now - self.last_click_ns) <= 400 * std.time.ns_per_ms;
        const dx = if (x >= self.last_click_x) x - self.last_click_x else self.last_click_x - x;
        const near_pos = (y == self.last_click_y and dx <= 1);
        if (within_time and near_pos) {
            self.click_count = if (self.click_count >= 3) 1 else self.click_count + 1;
        } else {
            self.click_count = 1;
        }
        self.last_click_ns = now;
        self.last_click_x = x;
        self.last_click_y = y;
        return self.click_count;
    }

    fn placeBodyCursorFromMouse(self: *Editor, pane: *Pane, mx: u16, my: u16, extend: bool) void {
        const gutter: u16 = if (self.show_lines) pane.gutterWidth() else 0;
        const rel_y: usize = if (my >= pane.body_rect.y) my - pane.body_rect.y else 0;
        const text_start_x = pane.body_rect.x + gutter;
        const rel_x: usize = if (mx >= text_start_x) mx - text_start_x else 0;
        pane.body.setCursorLineCol(pane.scroll_y + rel_y, pane.scroll_x + rel_x, extend);
    }

    fn placeTagCursorFromMouse(self: *Editor, pane: *Pane, mx: u16, extend: bool) void {
        _ = self;
        const start_x = pane.tag_rect.x + 2;
        const rel_x: usize = if (mx >= start_x) mx - start_x else 0;
        pane.tag.setCursorLineCol(0, pane.tag_scroll_x + rel_x, extend);
    }

    fn findPaneAt(self: *const Editor, x: u16, y: u16) ?struct { col: usize, pane: usize } {
        for (self.layout.columns.items, 0..) |col, ci| {
            for (col.panes.items, 0..) |pane, pi| {
                if (pane.rect.contains(x, y)) return .{ .col = ci, .pane = pi };
            }
        }
        return null;
    }

    fn handleGlobalBarClick(self: *Editor, x: u16) !void {
        var cur_x: u16 = 1;
        for (global_buttons) |btn| {
            const w: u16 = @intCast(btn.label.len);
            if (x >= cur_x and x < cur_x + w) {
                switch (btn.kind) {
                    .new_pane => {
                        self.warn_exit = false;
                        _ = try self.layout.addPaneToColumn(self.layout.active_col, "");
                        self.focus = .body;
                        self.setStatus("New pane");
                    },
                    .new_col => {
                        self.warn_exit = false;
                        _ = try self.layout.addColumn("");
                        self.focus = .body;
                        self.setStatus("New column");
                    },
                    .lines => {
                        self.show_lines = !self.show_lines;
                        self.setStatus(if (self.show_lines) "Line numbers: on" else "Line numbers: off");
                    },
                    .save_all => {
                        self.warn_exit = false;
                        try self.actionSaveAll();
                    },
                    .exit => {
                        self.requestExit();
                    },
                }
                return;
            }
            cur_x += w + 2;
        }
    }

    fn handlePaneButton(self: *Editor, col_idx: usize, pane_idx: usize, btn: PaneButton) !void {
        self.switchActivePane(col_idx, pane_idx);
        self.warn_exit = false;
        switch (btn) {
            .new => {
                _ = try self.layout.addPaneToColumn(col_idx, "");
                self.focus = .body;
                self.setStatus("New pane");
            },
            .zerox => try self.actionZerox(),
            .save => try self.actionSaveActive(),
            .copy => try self.actionCopy(),
            .cut => try self.actionCut(),
            .paste => try self.actionPaste(),
            .close => self.actionCloseActive(),
        }
    }

    fn requestExit(self: *Editor) void {
        if (self.layout.hasDirtyPanes() and !self.warn_exit) {
            self.warn_exit = true;
            self.setStatus("Unsaved changes — press Exit / Ctrl+Q again to quit");
            return;
        }
        self.actionDumpSession(null) catch {};
        self.clearRecoveryAll();
        self.running = false;
    }

    fn actionCloseActive(self: *Editor) void {
        const pane = self.layout.activePane() orelse return;
        const last_view = (pane.shared.ref_count <= 1);
        if (last_view and pane.body.isDirty() and !pane.warn_unsaved) {
            pane.warn_unsaved = true;
            self.setStatus("Unsaved changes — press X / Ctrl+W again to close");
            return;
        }
        if (last_view) {
            self.removePaneRecovery(pane);
        }
        _ = self.layout.closePane(self.layout.active_col, self.layout.active_pane);
        if (self.layout.columns.items.len == 0) {
            self.running = false;
        } else {
            self.focus = .body;
            self.setStatus("Closed pane");
        }
    }

    fn actionSaveActive(self: *Editor) !void {
        const pane = self.layout.activePane() orelse return;
        const path = pane.filePath();
        if (path.len == 0) {
            self.pending_save = true;
            self.focus = .tag;
            self.setStatus("Save as: type file path in tag and press Enter");
            return;
        }
        if (pane.body.changedOnDisk(self.io, path) and !pane.warn_external) {
            pane.warn_external = true;
            self.setStatus("File changed on disk — Save again to overwrite, or Alt+R to reload");
            return;
        }
        pane.body.saveToPath(self.io, path) catch |err| {
            self.setStatusFmt("Save failed ({s}): {s}", .{ path, @errorName(err) });
            return;
        };
        self.removePaneRecovery(pane);
        pane.body.detectIndent(syntax.detectLanguage(path));
        self.pending_save = false;
        pane.warn_unsaved = false;
        pane.warn_external = false;
        pane.external_notified = false;
        pane.warn_reload = false;
        self.setStatusFmt("Saved {s}", .{path});
        try self.runWatchIfActive();
    }

    fn actionReloadActive(self: *Editor) !void {
        const pane = self.layout.activePane() orelse return;
        const path = pane.filePath();
        if (path.len == 0) {
            self.setStatus("No file path to reload");
            return;
        }
        if (pane.body.isDirty() and !pane.warn_reload) {
            pane.warn_reload = true;
            self.setStatus("Unsaved changes — press Alt+R again to reload from disk");
            return;
        }
        const w: u16 = if (pane.body_rect.w > 0) pane.body_rect.w else self.screen.width;
        pane.body.loadFromPathWidth(self.io, path, w) catch |err| {
            self.setStatusFmt("Reload failed ({s}): {s}", .{ path, @errorName(err) });
            return;
        };
        self.removePaneRecovery(pane);
        pane.warn_unsaved = false;
        pane.warn_external = false;
        pane.external_notified = false;
        pane.warn_reload = false;
        pane.ensureCursorVisible(self.show_lines);
        self.setStatusFmt("Reloaded {s}", .{path});
    }

    fn actionSaveAll(self: *Editor) !void {
        var saved: usize = 0;
        var skipped: usize = 0;
        for (self.layout.columns.items) |col| {
            for (col.panes.items) |pane| {
                if (!pane.body.isDirty()) continue;
                const path = pane.filePath();
                if (path.len == 0) {
                    skipped += 1;
                    continue;
                }
                if (pane.body.changedOnDisk(self.io, path)) {
                    skipped += 1;
                    continue;
                }
                pane.body.saveToPath(self.io, path) catch {
                    skipped += 1;
                    continue;
                };
                self.removePaneRecovery(pane);
                pane.warn_unsaved = false;
                pane.warn_external = false;
                pane.warn_reload = false;
                saved += 1;
            }
        }
        if (skipped > 0) {
            self.setStatusFmt("Saved {d}, skipped {d} (unnamed/error)", .{ saved, skipped });
        } else {
            self.setStatusFmt("Saved {d} file(s)", .{saved});
        }
        if (saved > 0) try self.runWatchIfActive();
    }

    fn actionToggleComment(self: *Editor) !void {
        if (self.focus != .body) return;
        const pane = self.layout.activePane() orelse return;
        const lang = syntax.detectLanguage(pane.filePath());
        const prefix = syntax.lineCommentPrefix(lang) orelse {
            self.setStatus("No comment syntax for this file type");
            return;
        };
        if (try pane.body.toggleCommentLines(prefix)) {
            pane.warn_unsaved = false;
            pane.ensureCursorVisible(self.show_lines);
        }
    }

    fn actionSearchWordUnderCursor(self: *Editor) !void {
        const pane = self.layout.activePane() orelse return;
        const word = pane.body.wordAtCursor();
        if (word.len == 0) {
            self.setStatus("No word under cursor");
            return;
        }
        try self.search_buf.setTextRaw(word);
        if (pane.body.findNext(self.search_buf.data.items)) {
            pane.ensureCursorVisible(self.show_lines);
            self.setStatusFmt("Search: {s}", .{word});
        } else {
            self.setStatusFmt("No match: {s}", .{word});
        }
    }

    fn actionFindNextQuick(self: *Editor) !void {
        const pane = self.layout.activePane() orelse return;
        if (self.search_buf.data.items.len == 0) {
            try self.actionSearchWordUnderCursor();
            return;
        }
        if (pane.body.findNext(self.search_buf.data.items)) {
            pane.ensureCursorVisible(self.show_lines);
            self.setStatusFmt("Next: {s}", .{self.search_buf.data.items});
        } else {
            self.setStatusFmt("No match: {s}", .{self.search_buf.data.items});
        }
    }

    fn actionFindPrevQuick(self: *Editor) !void {
        const pane = self.layout.activePane() orelse return;
        if (self.search_buf.data.items.len == 0) {
            const word = pane.body.wordAtCursor();
            if (word.len == 0) {
                self.setStatus("No search query");
                return;
            }
            try self.search_buf.setTextRaw(word);
        }
        if (pane.body.findPrev(self.search_buf.data.items)) {
            pane.ensureCursorVisible(self.show_lines);
            self.setStatusFmt("Prev: {s}", .{self.search_buf.data.items});
        } else {
            self.setStatusFmt("No match: {s}", .{self.search_buf.data.items});
        }
    }

    fn actionIncrementNumber(self: *Editor, delta: i64) !void {
        if (self.focus != .body) return;
        const pane = self.layout.activePane() orelse return;
        if (try pane.body.incrementNumberAtCursor(delta)) {
            pane.warn_unsaved = false;
            pane.ensureCursorVisible(self.show_lines);
        } else {
            self.setStatus("No number under cursor");
        }
    }

    fn actionZerox(self: *Editor) !void {
        const src = self.layout.activePane() orelse return;
        src.saved_cursor = src.body.cursor;
        _ = try self.layout.addZeroxToColumn(self.layout.active_col, src);
        self.focus = .body;
        self.setStatus("Zerox: opened live view");
    }

    fn completeTagPath(self: *Editor) !void {
        const pane = self.layout.activePane() orelse return;
        const data = pane.tag.data.items;
        const cursor = @min(pane.tag.cursor, data.len);

        // Find start of whitespace-delimited token before cursor
        var tok_start = cursor;
        while (tok_start > 0 and data[tok_start - 1] != ' ' and data[tok_start - 1] != '\t') : (tok_start -= 1) {}
        const token = data[tok_start..cursor];

        const slash = std.mem.lastIndexOfScalar(u8, token, '/');
        const dir_part: []const u8 = if (slash) |s| (if (s == 0) "/" else token[0..s]) else ".";
        const prefix: []const u8 = if (slash) |s| token[s + 1 ..] else token;

        const cwd = std.Io.Dir.cwd();
        var dir = cwd.openDir(self.io, dir_part, .{ .iterate = true }) catch {
            self.setStatus("No path matches");
            return;
        };
        defer dir.close(self.io);

        var matches = std.ArrayList([]u8).empty;
        defer {
            for (matches.items) |m| self.allocator.free(m);
            matches.deinit(self.allocator);
        }

        var it = dir.iterate();
        while (try it.next(self.io)) |entry| {
            if (!std.mem.startsWith(u8, entry.name, prefix)) continue;
            // Skip hidden entries unless user explicitly typed a leading '.'
            if (prefix.len == 0 and std.mem.startsWith(u8, entry.name, ".")) continue;
            const suffix: []const u8 = if (entry.kind == .directory) "/" else "";
            const item = try std.fmt.allocPrint(self.allocator, "{s}{s}", .{ entry.name, suffix });
            try matches.append(self.allocator, item);
        }

        if (matches.items.len == 0) {
            self.setStatus("No path matches");
            return;
        }

        std.mem.sort([]u8, matches.items, {}, struct {
            fn lessThan(_: void, a: []u8, b: []u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lessThan);

        if (matches.items.len == 1) {
            const full = matches.items[0];
            if (full.len > prefix.len) {
                try pane.tag.insertText(full[prefix.len..]);
            }
            self.setStatusFmt("Completed: {s}", .{full});
            return;
        }

        // Longest common prefix across all matches
        var lcp = matches.items[0];
        for (matches.items[1..]) |m| {
            var k: usize = 0;
            while (k < lcp.len and k < m.len and lcp[k] == m[k]) : (k += 1) {}
            lcp = lcp[0..k];
        }
        if (lcp.len > prefix.len) {
            try pane.tag.insertText(lcp[prefix.len..]);
        }

        // Show candidate preview in status bar
        var preview = std.ArrayList(u8).empty;
        defer preview.deinit(self.allocator);
        for (matches.items, 0..) |m, idx| {
            if (idx > 0) try preview.appendSlice(self.allocator, "  ");
            if (preview.items.len + m.len > 180) {
                try preview.appendSlice(self.allocator, "...");
                break;
            }
            try preview.appendSlice(self.allocator, m);
        }
        self.setStatus(preview.items);
    }

    fn actionCopy(self: *Editor) !void {
        const buf = self.focusedBuffer() orelse return;
        const text = if (buf.selectionRange() != null)
            buf.selectedText()
        else blk: {
            const pos = buf.offsetToPos(buf.cursor);
            break :blk buf.lineSlice(pos.line);
        };
        if (text.len == 0) return;
        try self.clipboard.copy(text);
        self.setStatusFmt("Copied {d} byte(s)", .{text.len});
    }

    fn actionCut(self: *Editor) !void {
        const buf = self.focusedBuffer() orelse return;
        if (buf.selectionRange() != null) {
            const text = buf.selectedText();
            try self.clipboard.copy(text);
            const n = text.len;
            _ = try buf.deleteSelection();
            self.setStatusFmt("Cut {d} byte(s)", .{n});
        } else {
            const pos = buf.offsetToPos(buf.cursor);
            const r = buf.lineRange(pos.line);
            const end = if (r.end < buf.data.items.len and buf.data.items[r.end] == '\n') r.end + 1 else r.end;
            if (end > r.start) {
                try self.clipboard.copy(buf.data.items[r.start..end]);
                buf.anchor = r.start;
                buf.cursor = end;
                _ = try buf.deleteSelection();
                self.setStatus("Cut line");
            }
        }
        if (self.layout.activePane()) |p| {
            p.warn_unsaved = false;
            p.ensureCursorVisible(self.show_lines);
        }
    }

    fn actionPaste(self: *Editor) !void {
        const buf = self.focusedBuffer() orelse return;
        const text = try self.clipboard.paste(self.allocator);
        defer self.allocator.free(text);
        if (text.len == 0) {
            self.setStatus("Clipboard empty");
            return;
        }
        try buf.insertText(text);
        if (self.layout.activePane()) |p| {
            p.warn_unsaved = false;
            p.ensureCursorVisible(self.show_lines);
        }
        self.setStatusFmt("Pasted {d} byte(s)", .{text.len});
    }

    fn actionRunCommand(self: *Editor) !void {
        const pane = self.layout.activePane() orelse return;
        var cmd: []const u8 = "";
        if (self.focus == .tag) {
            if (pane.tag.selectionRange() != null) {
                cmd = pane.tag.selectedText();
            } else {
                cmd = pane.tagCommand();
            }
        } else {
            if (pane.body.selectionRange() != null) {
                cmd = pane.body.selectedText();
            } else {
                cmd = std.mem.trim(u8, pane.body.tokenAtCursor(), " \t\r\n");
            }
        }

        if (cmd.len == 0) {
            self.setStatus("Select a command or type one in the tag");
            return;
        }
        try self.runCommandIntoOutput(cmd);
    }

    fn runCommandIntoOutput(self: *Editor, raw_cmd: []const u8) !void {
        const trimmed = std.mem.trim(u8, raw_cmd, " \t\r\n");
        if (trimmed.len == 0) return;

        if (std.ascii.eqlIgnoreCase(trimmed, "zerox")) {
            try self.actionZerox();
            return;
        }
        if (std.ascii.eqlIgnoreCase(trimmed, "diff")) {
            try self.actionShowDiff();
            return;
        }
        if (std.ascii.eqlIgnoreCase(trimmed, "outline")) {
            try self.actionShowOutline();
            return;
        }
        if (std.ascii.eqlIgnoreCase(trimmed, "dump") or std.ascii.startsWithIgnoreCase(trimmed, "dump ")) {
            const arg = if (trimmed.len > 4) std.mem.trim(u8, trimmed[4..], " \t") else "";
            try self.actionDumpSession(if (arg.len > 0) arg else null);
            return;
        }
        if (std.ascii.eqlIgnoreCase(trimmed, "load") or std.ascii.startsWithIgnoreCase(trimmed, "load ")) {
            const arg = if (trimmed.len > 4) std.mem.trim(u8, trimmed[4..], " \t") else "";
            try self.actionLoadSession(if (arg.len > 0) arg else null);
            return;
        }
        if (std.ascii.eqlIgnoreCase(trimmed, "watch") or std.ascii.startsWithIgnoreCase(trimmed, "watch ")) {
            const arg = if (trimmed.len > 5) std.mem.trim(u8, trimmed[5..], " \t") else "";
            try self.actionSetWatch(arg);
            return;
        }

        // Acme-style '< cmd': insert stdout at cursor
        if (trimmed[0] == '<') {
            const sub = std.mem.trim(u8, trimmed[1..], " \t\r\n");
            if (sub.len == 0) {
                self.setStatus("Empty '<' command");
                return;
            }
            const output = exec.runShellCommand(self.allocator, sub, 2 * 1024 * 1024) catch |err| {
                self.setStatusFmt("Exec failed: {s}", .{@errorName(err)});
                return;
            };
            defer self.allocator.free(output);
            if (self.layout.activePane()) |p| {
                try p.body.insertText(output);
                p.warn_unsaved = false;
                p.ensureCursorVisible(self.show_lines);
                self.focus = .body;
                self.setStatusFmt("Inserted {d} bytes from: {s}", .{ output.len, sub });
            }
            return;
        }

        // Acme-style '> cmd': send selection (or whole buffer) to cmd stdin, show result in +Output
        if (trimmed[0] == '>') {
            const sub = std.mem.trim(u8, trimmed[1..], " \t\r\n");
            if (sub.len == 0) {
                self.setStatus("Empty '>' command");
                return;
            }
            const pane = self.layout.activePane() orelse return;
            const range = pane.body.selectionRange() orelse buffer_mod.Range{
                .start = 0,
                .end = pane.body.data.items.len,
            };
            const input = pane.body.data.items[range.start..range.end];
            const res = exec.runShellWithStdin(self.allocator, sub, input, 2 * 1024 * 1024) catch |err| {
                self.setStatusFmt("Exec failed: {s}", .{@errorName(err)});
                return;
            };
            defer self.allocator.free(res.output);
            try self.showNamedPane("+Output", res.output, true);
            self.setStatusFmt("> {s} (exit {d}, {d} bytes)", .{ sub, res.exit_code, res.output.len });
            return;
        }

        // Acme-style pipe: leading '|' pipes selection (or entire buffer) through shell command
        if (trimmed[0] == '|') {
            const pipe_cmd = std.mem.trim(u8, trimmed[1..], " \t\r\n");
            if (pipe_cmd.len == 0) {
                self.setStatus("Empty pipe command");
                return;
            }
            try self.pipeActiveThroughCommand(pipe_cmd);
            return;
        }

        const cmd = trimmed;
        self.setStatusFmt("Running: {s}", .{cmd});
        const output = exec.runShellCommand(self.allocator, cmd, 2 * 1024 * 1024) catch |err| {
            self.setStatusFmt("Exec failed: {s}", .{@errorName(err)});
            return;
        };
        defer self.allocator.free(output);

        try self.showOutputPane(output);
        self.setStatusFmt("Done: {s} ({d} bytes)", .{ cmd, output.len });
    }

    fn pipeActiveThroughCommand(self: *Editor, cmd: []const u8) !void {
        const pane = self.layout.activePane() orelse return;
        const range = pane.body.selectionRange() orelse buffer_mod.Range{
            .start = 0,
            .end = pane.body.data.items.len,
        };
        const input = pane.body.data.items[range.start..range.end];
        const res = exec.runShellWithStdin(self.allocator, cmd, input, 4 * 1024 * 1024) catch |err| {
            self.setStatusFmt("Pipe failed: {s}", .{@errorName(err)});
            return;
        };
        defer self.allocator.free(res.output);

        if (res.exit_code != 0) {
            try self.showOutputPane(res.output);
            self.setStatusFmt("Pipe failed (exit {d}): {s}", .{ res.exit_code, cmd });
            return;
        }

        try pane.body.replaceRange(range.start, range.end, res.output);
        pane.warn_unsaved = false;
        pane.ensureCursorVisible(self.show_lines);
        self.focus = .body;
        self.setStatusFmt("Piped through: {s} ({d} bytes)", .{ cmd, res.output.len });
    }

    fn showOutputPane(self: *Editor, output: []const u8) !void {
        try self.showNamedPane("+Output", output, true);
    }

    fn showNamedPane(self: *Editor, tag_name: []const u8, output: []const u8, focus_pane: bool) !void {
        const prev_col = self.layout.active_col;
        const prev_pane = self.layout.active_pane;
        const out_pane = if (self.layout.findPaneByPath(tag_name)) |found| blk: {
            if (focus_pane) self.switchActivePane(found.col, found.pane);
            break :blk self.layout.columns.items[found.col].panes.items[found.pane];
        } else blk: {
            const target_col = if (self.layout.columns.items.len > 1)
                (self.layout.active_col + 1) % self.layout.columns.items.len
            else
                0;
            const p = try self.layout.addPaneToColumn(target_col, tag_name);
            if (!focus_pane) {
                self.layout.active_col = prev_col;
                self.layout.active_pane = prev_pane;
            }
            break :blk p;
        };

        try out_pane.body.setTextRaw(output);
        out_pane.scroll_y = 0;
        out_pane.scroll_x = 0;
        if (focus_pane) self.focus = .body;
    }

    fn actionSetWatch(self: *Editor, cmd: []const u8) !void {
        if (self.watch_cmd) |old| {
            self.allocator.free(old);
            self.watch_cmd = null;
        }
        if (cmd.len == 0) {
            self.setStatus("Watch disabled");
            return;
        }
        self.watch_cmd = try self.allocator.dupe(u8, cmd);
        self.setStatusFmt("Watch set: {s}", .{cmd});
        try self.runWatchIfActive();
    }

    fn runWatchIfActive(self: *Editor) !void {
        const cmd = self.watch_cmd orelse return;
        const output = exec.runShellCommand(self.allocator, cmd, 2 * 1024 * 1024) catch return;
        defer self.allocator.free(output);
        try self.showNamedPane("+Output", output, false);
    }

    fn actionGotoDefinition(self: *Editor) !void {
        const pane = self.layout.activePane() orelse return;
        const word = pane.body.wordAtCursor();
        if (word.len == 0) {
            self.setStatus("No symbol under cursor");
            return;
        }

        const cur_path = pane.filePath();
        const cur_line = pane.body.offsetToPos(pane.body.cursor).line;

        var hits = std.ArrayList(symbols.SymbolHit).empty;
        defer {
            for (hits.items) |*h| h.deinit(self.allocator);
            hits.deinit(self.allocator);
        }

        // 1. Search current open buffer first (so unsaved definitions are found)
        if (cur_path.len > 0 and !pane.body.is_dir) {
            try symbols.findInText(self.allocator, cur_path, pane.body.data.items, word, &hits);
        }

        // 2. If not found in current file, check ctags `tags` file, then scan project
        if (hits.items.len == 0) {
            try symbols.findInCtags(self.allocator, self.io, word, &hits);
        }
        if (hits.items.len == 0) {
            try symbols.findInProject(self.allocator, self.io, word, cur_path, &hits);
        } else if (hits.items.len == 1 and
            std.mem.eql(u8, hits.items[0].path, cur_path) and
            hits.items[0].line == cur_line)
        {
            // Cursor is already on the local definition: look across the rest of the project too
            try symbols.findInProject(self.allocator, self.io, word, cur_path, &hits);
        }

        if (hits.items.len == 0) {
            self.setStatusFmt("Definition not found: {s}", .{word});
            return;
        }

        if (hits.items.len == 1) {
            const h = hits.items[0];
            try self.recordJump();
            try self.openPathAtLineCol(h.path, h.line, h.col);
            self.setStatusFmt("Definition: {s} ({s}:{d})", .{ word, h.path, h.line + 1 });
            return;
        }

        var out = std.ArrayList(u8).empty;
        defer out.deinit(self.allocator);
        for (hits.items) |h| {
            const line_s = try std.fmt.allocPrint(self.allocator, "{s}:{d}:{d}: {s}\n", .{
                h.path,
                h.line + 1,
                h.col + 1,
                h.preview,
            });
            defer self.allocator.free(line_s);
            try out.appendSlice(self.allocator, line_s);
        }
        try self.showNamedPane("+Defs", out.items, true);
        self.setStatusFmt("Definitions for {s}: {d}", .{ word, hits.items.len });
    }

    fn actionShowOutline(self: *Editor) !void {
        const pane = self.layout.activePane() orelse return;
        const path = pane.filePath();
        if (path.len == 0 or pane.body.is_dir) {
            self.setStatus("No file for outline");
            return;
        }

        var hits = std.ArrayList(symbols.SymbolHit).empty;
        defer {
            for (hits.items) |*h| h.deinit(self.allocator);
            hits.deinit(self.allocator);
        }
        try symbols.collectOutline(self.allocator, path, pane.body.data.items, &hits);

        if (hits.items.len == 0) {
            self.setStatus("No outline symbols found");
            return;
        }

        var out = std.ArrayList(u8).empty;
        defer out.deinit(self.allocator);
        for (hits.items) |h| {
            const line_s = try std.fmt.allocPrint(self.allocator, "{s}:{d}:{d}: {s}\n", .{
                h.path,
                h.line + 1,
                h.col + 1,
                h.preview,
            });
            defer self.allocator.free(line_s);
            try out.appendSlice(self.allocator, line_s);
        }
        try self.showNamedPane("+Outline", out.items, true);
        self.setStatusFmt("Outline: {d} symbol(s)", .{hits.items.len});
    }

    fn openPathAtLineCol(self: *Editor, path: []const u8, line: usize, col: usize) !void {
        const dest_pane = if (self.layout.findPaneByPath(path)) |found| blk: {
            self.switchActivePane(found.col, found.pane);
            break :blk self.layout.columns.items[found.col].panes.items[found.pane];
        } else blk: {
            const target_col = if (self.layout.columns.items.len > 1)
                (self.layout.active_col + 1) % self.layout.columns.items.len
            else
                0;
            const p = try self.layout.addPaneToColumn(target_col, path);
            self.loadPaneWithRecovery(p, path);
            break :blk p;
        };
        self.layout.compute(self.screen.width, self.screen.height, self.hasBottomBar());
        dest_pane.body.setCursorLineCol(line, col, false);
        if (dest_pane.body_rect.h > 0) {
            dest_pane.scroll_y = line -| (dest_pane.body_rect.h / 3);
        }
        dest_pane.ensureCursorVisible(self.show_lines);
        self.focus = .body;
    }

    fn actionShowDiff(self: *Editor) !void {
        const pane = self.layout.activePane() orelse return;
        const path = pane.filePath();
        if (path.len == 0 or pane.body.is_dir) {
            self.setStatus("No file to diff");
            return;
        }

        const disk_data: ?[]u8 = std.Io.Dir.cwd().readFileAlloc(self.io, path, self.allocator, .limited(64 * 1024 * 1024)) catch null;
        defer if (disk_data) |d| self.allocator.free(d);

        const diff_text = try diff_mod.unifiedDiff(
            self.allocator,
            path,
            "buffer",
            disk_data orelse "",
            pane.body.data.items,
        );
        defer self.allocator.free(diff_text);

        try self.showNamedPane("+Diff", diff_text, true);
        self.setStatusFmt("Diff: {s}", .{path});
    }

    fn runProjectSearch(self: *Editor, query: []const u8) !void {
        var out = std.ArrayList(u8).empty;
        defer out.deinit(self.allocator);

        var matches: usize = 0;
        try self.searchDirRecursive(".", query, 0, &out, &matches);

        const body: []const u8 = if (out.items.len > 0) out.items else "(no matches)\n";
        try self.showNamedPane("+Search", body, true);
        self.setStatusFmt("Search: {s} ({d} match(es))", .{ query, matches });
    }

    fn searchDirRecursive(
        self: *Editor,
        dir_path: []const u8,
        query: []const u8,
        depth: usize,
        out: *std.ArrayList(u8),
        matches: *usize,
    ) !void {
        if (depth > 16 or matches.* >= 2000 or out.items.len >= 2 * 1024 * 1024) return;

        const cwd = std.Io.Dir.cwd();
        var dir = cwd.openDir(self.io, dir_path, .{ .iterate = true }) catch return;
        defer dir.close(self.io);

        var it = dir.iterate();
        while (it.next(self.io) catch null) |entry| {
            if (matches.* >= 2000 or out.items.len >= 2 * 1024 * 1024) break;
            if (entry.kind == .directory) {
                if (shouldSkipSearchDir(entry.name)) continue;
                const sub = if (std.mem.eql(u8, dir_path, "."))
                    try self.allocator.dupe(u8, entry.name)
                else
                    try std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ dir_path, entry.name });
                defer self.allocator.free(sub);
                try self.searchDirRecursive(sub, query, depth + 1, out, matches);
            } else if (entry.kind == .file) {
                const file_path = if (std.mem.eql(u8, dir_path, "."))
                    try self.allocator.dupe(u8, entry.name)
                else
                    try std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ dir_path, entry.name });
                defer self.allocator.free(file_path);
                try self.searchSingleFile(file_path, query, out, matches);
            }
        }
    }

    fn searchSingleFile(
        self: *Editor,
        file_path: []const u8,
        query: []const u8,
        out: *std.ArrayList(u8),
        matches: *usize,
    ) !void {
        const cwd = std.Io.Dir.cwd();
        const st = cwd.statFile(self.io, file_path, .{}) catch return;
        if (st.size == 0 or st.size > 4 * 1024 * 1024) return;

        const data = cwd.readFileAlloc(self.io, file_path, self.allocator, .limited(4 * 1024 * 1024)) catch return;
        defer self.allocator.free(data);

        // Skip binary files (NUL byte in prefix).
        const probe_len = @min(data.len, 512);
        if (std.mem.indexOfScalar(u8, data[0..probe_len], 0) != null) return;

        var line_num: usize = 1;
        var line_start: usize = 0;
        while (line_start <= data.len and matches.* < 2000 and out.items.len < 2 * 1024 * 1024) {
            const nl = std.mem.indexOfScalarPos(u8, data, line_start, '\n');
            const line_end = nl orelse data.len;
            const line = data[line_start..line_end];

            if (std.mem.indexOf(u8, line, query)) |col_idx| {
                const preview = if (line.len > 200) line[0..200] else line;
                const formatted = try std.fmt.allocPrint(self.allocator, "{s}:{d}:{d}:{s}\n", .{
                    file_path,
                    line_num,
                    col_idx + 1,
                    preview,
                });
                defer self.allocator.free(formatted);
                try out.appendSlice(self.allocator, formatted);
                matches.* += 1;
            }

            if (nl) |pos| {
                line_start = pos + 1;
                line_num += 1;
            } else {
                break;
            }
        }
    }

    fn recordJump(self: *Editor) !void {
        const pane = self.layout.activePane() orelse return;
        const path = pane.filePath();
        if (path.len == 0) return;

        for (self.jump_forward.items) |*j| j.deinit(self.allocator);
        self.jump_forward.clearRetainingCapacity();

        if (self.jump_back.items.len >= 64) {
            var old = self.jump_back.orderedRemove(0);
            old.deinit(self.allocator);
        }
        try self.jump_back.append(self.allocator, .{
            .path = try self.allocator.dupe(u8, path),
            .cursor = pane.body.cursor,
            .scroll_y = pane.scroll_y,
        });
    }

    fn jumpToEntry(self: *Editor, entry: JumpEntry) !void {
        const dest_pane = if (self.layout.findPaneByPath(entry.path)) |found| blk: {
            self.switchActivePane(found.col, found.pane);
            break :blk self.layout.columns.items[found.col].panes.items[found.pane];
        } else blk: {
            const p = try self.layout.addPaneToColumn(self.layout.active_col, entry.path);
            self.loadPaneWithRecovery(p, entry.path);
            break :blk p;
        };
        dest_pane.body.cursor = @min(entry.cursor, dest_pane.body.data.items.len);
        dest_pane.body.anchor = null;
        dest_pane.scroll_y = entry.scroll_y;
        dest_pane.ensureCursorVisible(self.show_lines);
        self.focus = .body;
    }

    fn actionJumpBack(self: *Editor) !void {
        if (self.jump_back.items.len == 0) {
            self.setStatus("Jump history empty");
            return;
        }
        if (self.layout.activePane()) |cur| {
            const p = cur.filePath();
            if (p.len > 0) {
                try self.jump_forward.append(self.allocator, .{
                    .path = try self.allocator.dupe(u8, p),
                    .cursor = cur.body.cursor,
                    .scroll_y = cur.scroll_y,
                });
            }
        }
        var target = self.jump_back.pop().?;
        defer target.deinit(self.allocator);
        try self.jumpToEntry(target);
        self.setStatusFmt("Jump back: {s}", .{target.path});
    }

    fn actionJumpForward(self: *Editor) !void {
        if (self.jump_forward.items.len == 0) {
            self.setStatus("Jump forward empty");
            return;
        }
        if (self.layout.activePane()) |cur| {
            const p = cur.filePath();
            if (p.len > 0) {
                try self.jump_back.append(self.allocator, .{
                    .path = try self.allocator.dupe(u8, p),
                    .cursor = cur.body.cursor,
                    .scroll_y = cur.scroll_y,
                });
            }
        }
        var target = self.jump_forward.pop().?;
        defer target.deinit(self.allocator);
        try self.jumpToEntry(target);
        self.setStatusFmt("Jump forward: {s}", .{target.path});
    }

    fn actionDumpSession(self: *Editor, custom_path: ?[]const u8) !void {
        var owned: ?[]u8 = null;
        defer if (owned) |o| self.allocator.free(o);
        const path = if (custom_path) |cp| cp else blk: {
            owned = session_mod.defaultSessionPath(self.allocator) catch return;
            break :blk owned.?;
        };
        session_mod.dumpSession(self.allocator, self.io, path, &self.layout) catch |err| {
            self.setStatusFmt("Dump failed: {s}", .{@errorName(err)});
            return;
        };
        self.setStatus("Session saved");
    }

    fn actionLoadSession(self: *Editor, custom_path: ?[]const u8) !void {
        var owned: ?[]u8 = null;
        defer if (owned) |o| self.allocator.free(o);
        const path = if (custom_path) |cp| cp else blk: {
            owned = session_mod.defaultSessionPath(self.allocator) catch return;
            break :blk owned.?;
        };
        const entries = session_mod.loadSession(self.allocator, self.io, path) catch |err| {
            self.setStatusFmt("Load session failed: {s}", .{@errorName(err)});
            return;
        };
        defer {
            for (entries) |e| self.allocator.free(e.path);
            self.allocator.free(entries);
        }
        if (entries.len == 0) return;

        // Clear existing panes only if loading an explicit session or starting fresh
        while (self.layout.columns.items.len > 0) {
            _ = self.layout.closePane(0, 0);
        }

        for (entries) |e| {
            while (self.layout.columns.items.len <= e.col) {
                const p = try self.layout.addColumn(e.path);
                if (self.layout.columns.items.len - 1 == e.col) {
                    self.loadPaneWithRecovery(p, e.path);
                    p.body.cursor = @min(e.cursor, p.body.data.items.len);
                    p.scroll_y = e.scroll_y;
                    break;
                }
            } else {
                const p = try self.layout.addPaneToColumn(e.col, e.path);
                self.loadPaneWithRecovery(p, e.path);
                p.body.cursor = @min(e.cursor, p.body.data.items.len);
                p.scroll_y = e.scroll_y;
            }
        }
        self.layout.active_col = 0;
        self.layout.active_pane = 0;
        self.focus = .body;
        self.setStatusFmt("Loaded session ({d} panes)", .{entries.len});
    }

    fn actionOpenUnderCursor(self: *Editor) !void {
        const pane = self.layout.activePane() orelse return;
        const raw = if (self.focus == .tag) pane.tag.tokenAtCursor() else pane.body.tokenAtCursor();
        const target = exec.parseFileTarget(raw);
        if (target.path.len == 0) {
            self.setStatus("No file path under cursor");
            return;
        }
        try self.recordJump();

        // Resolve relative to current directory buffer if active pane is a directory
        var resolved_owned: ?[]u8 = null;
        defer if (resolved_owned) |r| self.allocator.free(r);

        const open_path: []const u8 = blk: {
            if (pane.body.is_dir and !std.mem.startsWith(u8, target.path, "/")) {
                const base = std.mem.trimEnd(u8, pane.filePath(), "/");
                if (base.len > 0 and !std.mem.eql(u8, base, ".")) {
                    resolved_owned = try std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ base, target.path });
                    break :blk resolved_owned.?;
                }
            }
            break :blk target.path;
        };

        const dest_pane = if (self.layout.findPaneByPath(open_path)) |found| blk: {
            self.layout.active_col = found.col;
            self.layout.active_pane = found.pane;
            break :blk self.layout.columns.items[found.col].panes.items[found.pane];
        } else blk: {
            const target_col = if (self.layout.columns.items.len > 1)
                (self.layout.active_col + 1) % self.layout.columns.items.len
            else
                0;
            const p = try self.layout.addPaneToColumn(target_col, open_path);
            self.loadPaneWithRecovery(p, open_path);
            break :blk p;
        };

        if (target.line) |ln| {
            self.layout.compute(self.screen.width, self.screen.height, self.hasBottomBar());
            dest_pane.body.setCursorLineCol(ln, target.col orelse 0, false);
            if (dest_pane.body_rect.h > 0) {
                dest_pane.scroll_y = ln -| (dest_pane.body_rect.h / 3);
            }
            dest_pane.ensureCursorVisible(self.show_lines);
        }
        self.focus = .body;
        self.setStatusFmt("Opened {s}", .{open_path});
    }

    fn render(self: *Editor) !void {
        const has_bottom = self.hasBottomBar();
        self.layout.compute(self.screen.width, self.screen.height, has_bottom);
        self.screen.clear();

        self.renderGlobalBar();
        self.renderColumns();
        if (has_bottom) {
            self.renderBottomBar();
        }
        self.updateCursor();

        try self.screen.flush();
    }

    fn renderGlobalBar(self: *Editor) void {
        const bar_style = Style{ .dim = true, .underline = true };
        const btn_style = Style{ .underline = true };
        self.screen.fillRect(0, 0, self.screen.width, 1, ' ', bar_style);

        var x: u16 = 1;
        for (global_buttons) |btn| {
            if (x >= self.screen.width) break;
            const drawn = self.screen.drawText(x, 0, self.screen.width - x, btn.label, btn_style);
            x += drawn + 2;
        }

        // Right-aligned cursor pos or status message
        var right_buf: [320]u8 = undefined;
        const right_text = blk: {
            if (self.status_len > 0) {
                break :blk self.status_msg[0..self.status_len];
            }
            if (self.layout.activePane()) |p| {
                const pos = p.body.offsetToPos(p.body.cursor);
                break :blk std.fmt.bufPrint(&right_buf, "Ln {d}, Col {d}", .{ pos.line + 1, pos.col + 1 }) catch "";
            }
            break :blk "";
        };

        const avail = if (self.screen.width > x + 2) self.screen.width - (x + 2) else 0;
        if (avail > 0 and right_text.len > 0) {
            const text_len: u16 = @intCast(@min(buffer_mod.utf8Count(right_text), avail));
            const start_x = self.screen.width - 1 - text_len;
            _ = self.screen.drawText(start_x, 0, avail, right_text, bar_style);
        }
    }

    fn renderColumns(self: *Editor) void {
        const sep_style = Style{ .fg = .bright_black, .dim = true };
        for (self.layout.columns.items, 0..) |col, ci| {
            // Thin vertical separator to the right of every column except the last
            if (ci + 1 < self.layout.columns.items.len) {
                const sep_x = col.rect.x + col.rect.w;
                var y: u16 = col.rect.y;
                while (y < col.rect.y + col.rect.h) : (y += 1) {
                    self.screen.putCell(sep_x, y, '▏', sep_style);
                }
            }

            for (col.panes.items, 0..) |pane, pi| {
                const is_active = (ci == self.layout.active_col and pi == self.layout.active_pane);
                self.renderPaneTag(pane, is_active);
                self.renderPaneBody(pane, is_active);
            }
        }
    }

    fn renderPaneTag(self: *Editor, pane: *Pane, is_active: bool) void {
        const r = pane.tag_rect;
        if (r.w == 0) return;

        const tag_style = if (is_active)
            Style{ .bold = true, .underline = true }
        else
            Style{ .dim = true, .underline = true };

        const btn_style = Style{ .dim = true, .underline = true };

        self.screen.fillRect(r.x, r.y, r.w, 1, ' ', tag_style);

        // Compute total width of right-aligned buttons (+ 1 col right padding)
        const btn_total = paneButtonsTotalWidth();
        const right_reserved: u16 = btn_total + 1;
        const text_start_offset: u16 = 2; // leading space + dirty marker
        const text_avail: u16 = if (r.w > right_reserved + text_start_offset + 1)
            r.w - right_reserved - text_start_offset - 1
        else
            0;

        // Dirty / external-change marker on columns 0..1 of tag
        if (pane.external_notified and r.w > 0) {
            self.screen.putCell(r.x, r.y, '!', tag_style);
        }
        const dirty_ch: u21 = if (pane.body.isDirty()) '*' else ' ';
        if (r.w > 1) self.screen.putCell(r.x + 1, r.y, dirty_ch, tag_style);

        // Editable tag text
        if (text_avail > 0) {
            const tag_line = pane.tag.data.items;
            const cur_col = pane.tag.offsetToPos(pane.tag.cursor).col;
            if (cur_col < pane.tag_scroll_x) {
                pane.tag_scroll_x = cur_col;
            } else if (cur_col >= pane.tag_scroll_x + text_avail) {
                pane.tag_scroll_x = cur_col - text_avail + 1;
            }
            const start_byte = buffer_mod.utf8ColToByte(tag_line, pane.tag_scroll_x);
            const slice = tag_line[start_byte..];
            const sel = pane.tag.selectionRange();
            var col_idx: u16 = 0;
            var i: usize = 0;
            while (i < slice.len and col_idx < text_avail) {
                const byte_pos = start_byte + i;
                const len = std.unicode.utf8ByteSequenceLength(slice[i]) catch 1;
                const end = @min(i + len, slice.len);
                const cp = std.unicode.utf8Decode(slice[i..end]) catch '?';
                const in_sel = if (sel) |sr| (byte_pos >= sr.start and byte_pos < sr.end) else false;
                const cell_style = if (in_sel) Style{ .reverse = true } else tag_style;
                self.screen.putCell(r.x + text_start_offset + col_idx, r.y, cp, cell_style);
                col_idx += 1;
                i = end;
            }
            pane.tag_text_end_x = r.x + text_start_offset + text_avail;
        } else {
            pane.tag_text_end_x = r.x + @min(text_start_offset, r.w);
        }

        // Right-aligned clickable buttons with 1-cell right margin
        if (r.w >= right_reserved + 1) {
            var bx: u16 = r.x + r.w - right_reserved;
            for (pane_buttons, 0..) |btn, idx| {
                const w = self.screen.drawText(bx, r.y, r.x + r.w - bx, btn.label, btn_style);
                bx += w;
                if (idx + 1 < pane_buttons.len and bx + 1 < r.x + r.w) {
                    self.screen.putCell(bx, r.y, ' ', tag_style);
                    bx += 1;
                    self.screen.putCell(bx, r.y, ' ', tag_style);
                    bx += 1;
                }
            }
        }
    }

    fn renderPaneBody(self: *Editor, pane: *Pane, is_active: bool) void {
        const r = pane.body_rect;
        if (r.w == 0 or r.h == 0) return;

        const normal_style = Style{};
        const sel_style = Style{ .reverse = true };
        const match_style = Style{ .underline = true, .bold = true };
        const bracket_style = Style{ .bold = true, .underline = true };
        const gutter_style = Style{ .fg = .bright_black, .dim = true };
        const gutter_w: u16 = if (self.show_lines) pane.gutterWidth() else 0;
        const text_x = r.x + gutter_w;
        const text_w: u16 = if (r.w > gutter_w) r.w - gutter_w else 0;
        const sel = if (is_active) pane.body.selectionRange() else null;
        const brackets = if (is_active) pane.body.matchingBracket() else null;
        const highlight_query: []const u8 = if (is_active and
            (self.focus == .search or self.focus == .replace_find or self.focus == .replace_with))
            self.search_buf.data.items
        else
            "";
        const lang: syntax.Language = if (self.syntax_enabled and !pane.body.is_dir)
            syntax.detectLanguage(pane.filePath())
        else
            .none;
        var line_state: syntax.LineState = if (lang != .none)
            syntax.stateBeforeLine(lang, pane.body.data.items, pane.body.line_starts.items, pane.scroll_y)
        else
            .normal;
        var tok_buf: [syntax.max_full_line_bytes]syntax.Token = undefined;

        var row: u16 = 0;
        while (row < r.h) : (row += 1) {
            const line_idx = pane.scroll_y + row;
            const sy = r.y + row;

            if (line_idx >= pane.body.lineCount()) {
                continue;
            }

            if (self.show_lines and gutter_w >= 2) {
                var num_buf: [16]u8 = undefined;
                const num_str = std.fmt.bufPrint(&num_buf, "{d}", .{line_idx + 1}) catch "";
                const num_w: u16 = @intCast(@min(num_str.len, gutter_w - 2));
                const pad_x = r.x + (gutter_w - 2 - num_w);
                _ = self.screen.drawText(pad_x, sy, num_w, num_str, gutter_style);
            }

            if (text_w == 0) continue;
            const lr = pane.body.lineRange(line_idx);
            const line = pane.body.data.items[lr.start..lr.end];
            const start_in_line = buffer_mod.utf8ColToByte(line, pane.scroll_x);
            const slice = line[start_in_line..];

            // Highlight from col 0 for normal lines (<= 4 KiB), or only the visible window for huge lines.
            var tok_base: usize = 0;
            var tok_len: usize = 0;
            if (lang != .none) {
                if (line.len <= tok_buf.len) {
                    tok_base = 0;
                    tok_len = line.len;
                    line_state = syntax.highlightLine(lang, line, line_state, tok_buf[0..tok_len]);
                } else {
                    tok_base = start_in_line;
                    const win_max = @min(slice.len, @min(@as(usize, text_w) * 4 + 64, tok_buf.len));
                    tok_len = win_max;
                    _ = syntax.highlightLine(lang, slice[0..tok_len], .normal, tok_buf[0..tok_len]);
                    line_state = .normal;
                }
            }

            var col_idx: u16 = 0;
            var i: usize = 0;
            while (i < slice.len and col_idx < text_w) {
                const line_byte = start_in_line + i;
                const byte_pos = lr.start + line_byte;
                const len = std.unicode.utf8ByteSequenceLength(slice[i]) catch 1;
                const end = @min(i + len, slice.len);
                const cp = std.unicode.utf8Decode(slice[i..end]) catch '?';
                const in_sel = if (sel) |sr| (byte_pos >= sr.start and byte_pos < sr.end) else false;
                const in_bracket = !in_sel and if (brackets) |br| (byte_pos == br.a or byte_pos == br.b) else false;
                const in_match = !in_sel and isInQueryMatch(line, line_byte, highlight_query);
                const base_style = if (lang != .none and line_byte >= tok_base and (line_byte - tok_base) < tok_len)
                    syntax.styleForToken(tok_buf[line_byte - tok_base])
                else
                    normal_style;
                const style = if (in_sel) sel_style else if (in_match) match_style else if (in_bracket) bracket_style else base_style;

                if (cp == '\t') {
                    var spaces: u16 = 0;
                    while (spaces < 4 and col_idx < text_w) : (spaces += 1) {
                        self.screen.putCell(text_x + col_idx, sy, ' ', style);
                        col_idx += 1;
                    }
                } else {
                    const cw = screen_mod.charWidth(cp);
                    if (cw == 0) {
                        i = end;
                        continue;
                    }
                    if (col_idx + cw > text_w) break;
                    self.screen.putWideCell(text_x + col_idx, sy, cp, cw, style);
                    col_idx += cw;
                }
                i = end;
            }
        }
    }

    fn renderBottomBar(self: *Editor) void {
        const y = self.screen.height - 1;
        const bar_style = Style{ .reverse = true };
        const label_style = Style{ .reverse = true, .bold = true };
        self.screen.fillRect(0, y, self.screen.width, 1, ' ', bar_style);

        switch (self.focus) {
            .search => {
                const px = self.screen.drawText(0, y, self.screen.width, " Find: ", label_style);
                if (self.screen.width > px) {
                    _ = self.screen.drawText(px, y, self.screen.width - px, self.search_buf.data.items, bar_style);
                }
            },
            .replace_find, .replace_with => {
                var x: u16 = 0;
                x += self.screen.drawText(x, y, self.screen.width -| x, " Find: ", label_style);
                const half_w: u16 = @max((self.screen.width / 2) -| 10, 8);
                x += self.screen.drawText(x, y, @min(half_w, self.screen.width -| x), self.search_buf.data.items, bar_style);
                x += self.screen.drawText(x, y, self.screen.width -| x, "  Replace: ", label_style);
                _ = self.screen.drawText(x, y, self.screen.width -| x, self.replace_buf.data.items, bar_style);
            },
            .goto_line => {
                const px = self.screen.drawText(0, y, self.screen.width, " Line[:Col]: ", label_style);
                if (self.screen.width > px) {
                    _ = self.screen.drawText(px, y, self.screen.width - px, self.goto_buf.data.items, bar_style);
                }
            },
            .pipe_cmd => {
                const px = self.screen.drawText(0, y, self.screen.width, " Pipe | ", label_style);
                if (self.screen.width > px) {
                    _ = self.screen.drawText(px, y, self.screen.width - px, self.pipe_buf.data.items, bar_style);
                }
            },
            .grep_cmd => {
                const px = self.screen.drawText(0, y, self.screen.width, " Grep: ", label_style);
                if (self.screen.width > px) {
                    _ = self.screen.drawText(px, y, self.screen.width - px, self.grep_buf.data.items, bar_style);
                }
            },
            else => {},
        }
    }

    fn updateCursor(self: *Editor) void {
        if (self.hasBottomBar()) {
            const y = self.screen.height - 1;
            const cx: u16 = switch (self.focus) {
                .search => @intCast(@min(7 + self.search_buf.offsetToPos(self.search_buf.cursor).col, self.screen.width - 1)),
                .replace_find => @intCast(@min(7 + self.search_buf.offsetToPos(self.search_buf.cursor).col, self.screen.width - 1)),
                .replace_with => blk: {
                    const half_w: usize = @max((self.screen.width / 2) -| 10, 8);
                    const find_shown = @min(buffer_mod.utf8Count(self.search_buf.data.items), half_w);
                    const base = 7 + find_shown + 11;
                    const col = self.replace_buf.offsetToPos(self.replace_buf.cursor).col;
                    break :blk @intCast(@min(base + col, self.screen.width - 1));
                },
                .goto_line => @intCast(@min(13 + self.goto_buf.offsetToPos(self.goto_buf.cursor).col, self.screen.width - 1)),
                .pipe_cmd => @intCast(@min(8 + self.pipe_buf.offsetToPos(self.pipe_buf.cursor).col, self.screen.width - 1)),
                .grep_cmd => @intCast(@min(7 + self.grep_buf.offsetToPos(self.grep_buf.cursor).col, self.screen.width - 1)),
                else => 0,
            };
            self.screen.setCursor(cx, y, true);
            return;
        }

        const pane = self.layout.activePane() orelse {
            self.screen.setCursor(0, 0, false);
            return;
        };

        if (self.focus == .tag) {
            const col = pane.tag.offsetToPos(pane.tag.cursor).col;
            const rel: u16 = @intCast(col -| pane.tag_scroll_x);
            const cx = @min(pane.tag_rect.x + 2 + rel, if (pane.tag_text_end_x > 0) pane.tag_text_end_x - 1 else pane.tag_rect.x);
            self.screen.setCursor(cx, pane.tag_rect.y, true);
            return;
        }

        const pos = pane.body.offsetToPos(pane.body.cursor);
        if (pos.line < pane.scroll_y or pos.line >= pane.scroll_y + pane.body_rect.h) {
            self.screen.setCursor(0, 0, false);
            return;
        }
        const gutter: u16 = if (self.show_lines) pane.gutterWidth() else 0;
        const rel_y: u16 = @intCast(pos.line - pane.scroll_y);
        const rel_x: u16 = @intCast(pos.col -| pane.scroll_x);
        const cx = @min(pane.body_rect.x + gutter + rel_x, pane.body_rect.x + pane.body_rect.w -| 1);
        const cy = pane.body_rect.y + rel_y;
        self.screen.setCursor(cx, cy, true);
    }
};

fn shouldSkipSearchDir(name: []const u8) bool {
    return std.mem.eql(u8, name, ".git") or
        std.mem.eql(u8, name, ".zig-cache") or
        std.mem.eql(u8, name, "zig-out") or
        std.mem.eql(u8, name, "target") or
        std.mem.eql(u8, name, "node_modules") or
        std.mem.eql(u8, name, ".cache") or
        std.mem.eql(u8, name, "bldroot");
}

fn isInQueryMatch(line: []const u8, byte_idx: usize, query: []const u8) bool {
    if (query.len == 0 or line.len < query.len) return false;
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, line, pos, query)) |idx| {
        if (byte_idx >= idx and byte_idx < idx + query.len) return true;
        if (idx > byte_idx) return false;
        pos = idx + 1;
    }
    return false;
}

fn paneButtonsTotalWidth() u16 {
    var total: u16 = 0;
    for (pane_buttons, 0..) |btn, idx| {
        total += @intCast(btn.label.len);
        if (idx + 1 < pane_buttons.len) total += 2;
    }
    return total;
}

fn hitPaneButton(pane: *const Pane, mx: u16) ?PaneButton {
    const r = pane.tag_rect;
    const btn_total = paneButtonsTotalWidth();
    const right_reserved = btn_total + 1;
    if (r.w < right_reserved + 1) return null;
    var bx: u16 = r.x + r.w - right_reserved;
    for (pane_buttons) |btn| {
        const w: u16 = @intCast(btn.label.len);
        if (mx >= bx and mx < bx + w) return btn.kind;
        bx += w + 2;
    }
    return null;
}
