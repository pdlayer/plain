const std = @import("std");

pub const Pos = struct {
    line: usize,
    col: usize,
};

pub const Range = struct {
    start: usize,
    end: usize,
};

const EditKind = enum {
    insert,
    delete,
};

const EditOp = struct {
    kind: EditKind,
    pos: usize,
    text: []u8,
    cursor_before: usize,
    cursor_after: usize,

    fn deinit(self: *EditOp, allocator: std.mem.Allocator) void {
        allocator.free(self.text);
    }
};

pub const Buffer = struct {
    allocator: std.mem.Allocator,
    data: std.ArrayList(u8) = .empty,
    line_starts: std.ArrayList(usize) = .empty,
    cursor: usize = 0,
    anchor: ?usize = null,
    desired_col: ?usize = null,
    undo_stack: std.ArrayList(EditOp) = .empty,
    redo_stack: std.ArrayList(EditOp) = .empty,
    saved_undo_depth: ?usize = 0,
    is_dir: bool = false,

    pub fn init(allocator: std.mem.Allocator) !Buffer {
        var b = Buffer{ .allocator = allocator };
        try b.line_starts.append(allocator, 0);
        return b;
    }

    pub fn deinit(self: *Buffer) void {
        self.data.deinit(self.allocator);
        self.line_starts.deinit(self.allocator);
        self.clearHistory();
        self.undo_stack.deinit(self.allocator);
        self.redo_stack.deinit(self.allocator);
    }

    fn clearHistory(self: *Buffer) void {
        for (self.undo_stack.items) |*op| op.deinit(self.allocator);
        self.undo_stack.clearRetainingCapacity();
        for (self.redo_stack.items) |*op| op.deinit(self.allocator);
        self.redo_stack.clearRetainingCapacity();
    }

    fn clearRedo(self: *Buffer) void {
        for (self.redo_stack.items) |*op| op.deinit(self.allocator);
        self.redo_stack.clearRetainingCapacity();
    }

    pub fn isDirty(self: *const Buffer) bool {
        if (self.is_dir) return false;
        return if (self.saved_undo_depth) |d| d != self.undo_stack.items.len else true;
    }

    pub fn markSaved(self: *Buffer) void {
        self.saved_undo_depth = self.undo_stack.items.len;
    }

    pub fn setTextRaw(self: *Buffer, text: []const u8) !void {
        self.data.clearRetainingCapacity();
        try self.data.appendSlice(self.allocator, text);
        self.clearHistory();
        self.saved_undo_depth = 0;
        self.cursor = 0;
        self.anchor = null;
        self.desired_col = null;
        try self.rebuildLineIndex();
    }

    pub fn rebuildLineIndex(self: *Buffer) !void {
        self.line_starts.clearRetainingCapacity();
        try self.line_starts.append(self.allocator, 0);
        for (self.data.items, 0..) |ch, i| {
            if (ch == '\n') {
                try self.line_starts.append(self.allocator, i + 1);
            }
        }
    }

    pub fn lineCount(self: *const Buffer) usize {
        return self.line_starts.items.len;
    }

    pub fn lineRange(self: *const Buffer, line: usize) Range {
        const starts = self.line_starts.items;
        if (line >= starts.len) return .{ .start = self.data.items.len, .end = self.data.items.len };
        const start = starts[line];
        var end = if (line + 1 < starts.len) starts[line + 1] else self.data.items.len;
        if (end > start and self.data.items[end - 1] == '\n') {
            end -= 1;
        }
        return .{ .start = start, .end = end };
    }

    pub fn lineSlice(self: *const Buffer, line: usize) []const u8 {
        const r = self.lineRange(line);
        return self.data.items[r.start..r.end];
    }

    pub fn offsetToPos(self: *const Buffer, offset: usize) Pos {
        const clamped = @min(offset, self.data.items.len);
        const starts = self.line_starts.items;
        // Binary search for greatest start <= clamped
        var lo: usize = 0;
        var hi: usize = starts.len;
        while (lo + 1 < hi) {
            const mid = lo + (hi - lo) / 2;
            if (starts[mid] <= clamped) {
                lo = mid;
            } else {
                hi = mid;
            }
        }
        const line = lo;
        const col = utf8Count(self.data.items[starts[line]..clamped]);
        return .{ .line = line, .col = col };
    }

    pub fn posToOffset(self: *const Buffer, line: usize, col: usize) usize {
        if (self.line_starts.items.len == 0) return 0;
        const clamped_line = @min(line, self.line_starts.items.len - 1);
        const r = self.lineRange(clamped_line);
        const slice = self.data.items[r.start..r.end];
        return r.start + utf8ColToByte(slice, col);
    }

    pub fn selectionRange(self: *const Buffer) ?Range {
        const a = self.anchor orelse return null;
        if (a == self.cursor) return null;
        return if (a < self.cursor)
            .{ .start = a, .end = self.cursor }
        else
            .{ .start = self.cursor, .end = a };
    }

    pub fn selectedText(self: *const Buffer) []const u8 {
        const r = self.selectionRange() orelse return "";
        return self.data.items[r.start..r.end];
    }

    pub fn clearSelection(self: *Buffer) void {
        self.anchor = null;
    }

    fn applyInsertRaw(self: *Buffer, pos: usize, text: []const u8) !void {
        try self.data.insertSlice(self.allocator, pos, text);
        try self.rebuildLineIndex();
    }

    fn applyDeleteRaw(self: *Buffer, start: usize, end: usize) !void {
        if (end <= start or end > self.data.items.len) return;
        const remain = self.data.items.len - end;
        if (remain > 0) {
            std.mem.copyForwards(u8, self.data.items[start .. start + remain], self.data.items[end..]);
        }
        self.data.items.len -= (end - start);
        try self.rebuildLineIndex();
    }

    fn recordOp(self: *Buffer, kind: EditKind, pos: usize, text: []const u8, cursor_before: usize, cursor_after: usize) !void {
        if (self.saved_undo_depth) |d| {
            if (d > self.undo_stack.items.len) {
                self.saved_undo_depth = null;
            }
        }
        self.clearRedo();
        const copy = try self.allocator.dupe(u8, text);
        errdefer self.allocator.free(copy);
        try self.undo_stack.append(self.allocator, .{
            .kind = kind,
            .pos = pos,
            .text = copy,
            .cursor_before = cursor_before,
            .cursor_after = cursor_after,
        });
    }

    pub fn deleteSelection(self: *Buffer) !bool {
        const r = self.selectionRange() orelse return false;
        const before = self.cursor;
        try self.recordOp(.delete, r.start, self.data.items[r.start..r.end], before, r.start);
        try self.applyDeleteRaw(r.start, r.end);
        self.cursor = r.start;
        self.anchor = null;
        self.desired_col = null;
        return true;
    }

    pub fn insertText(self: *Buffer, text: []const u8) !void {
        if (text.len == 0) return;
        _ = try self.deleteSelection();
        const before = self.cursor;
        const after = before + text.len;
        try self.applyInsertRaw(before, text);
        try self.recordOp(.insert, before, text, before, after);
        self.cursor = after;
        self.anchor = null;
        self.desired_col = null;
    }

    pub fn insertCodepoint(self: *Buffer, cp: u21) !void {
        var buf: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(cp, &buf) catch return;
        try self.insertText(buf[0..len]);
    }

    pub fn insertTab(self: *Buffer) !void {
        try self.insertText("    ");
    }

    pub fn insertNewlineAutoIndent(self: *Buffer) !void {
        _ = try self.deleteSelection();
        const pos = self.offsetToPos(self.cursor);
        const line = self.lineSlice(pos.line);
        var indent_end: usize = 0;
        while (indent_end < line.len and (line[indent_end] == ' ' or line[indent_end] == '\t')) : (indent_end += 1) {}
        const cur_in_line = self.cursor - self.lineRange(pos.line).start;
        const take = @min(indent_end, cur_in_line);

        var out = std.ArrayList(u8).empty;
        defer out.deinit(self.allocator);
        try out.append(self.allocator, '\n');
        try out.appendSlice(self.allocator, line[0..take]);
        try self.insertText(out.items);
    }

    pub fn backspace(self: *Buffer) !void {
        if (try self.deleteSelection()) return;
        if (self.cursor == 0) return;
        const prev = prevUtf8Boundary(self.data.items, self.cursor);
        const before = self.cursor;
        try self.recordOp(.delete, prev, self.data.items[prev..before], before, prev);
        try self.applyDeleteRaw(prev, before);
        self.cursor = prev;
        self.desired_col = null;
    }

    pub fn deleteForward(self: *Buffer) !void {
        if (try self.deleteSelection()) return;
        if (self.cursor >= self.data.items.len) return;
        const next = nextUtf8Boundary(self.data.items, self.cursor);
        const before = self.cursor;
        try self.recordOp(.delete, before, self.data.items[before..next], before, before);
        try self.applyDeleteRaw(before, next);
        self.desired_col = null;
    }

    pub fn undo(self: *Buffer) !bool {
        if (self.undo_stack.items.len == 0) return false;
        const op = self.undo_stack.pop().?;
        switch (op.kind) {
            .insert => try self.applyDeleteRaw(op.pos, op.pos + op.text.len),
            .delete => try self.applyInsertRaw(op.pos, op.text),
        }
        self.cursor = @min(op.cursor_before, self.data.items.len);
        self.anchor = null;
        self.desired_col = null;
        try self.redo_stack.append(self.allocator, op);
        return true;
    }

    pub fn redo(self: *Buffer) !bool {
        if (self.redo_stack.items.len == 0) return false;
        const op = self.redo_stack.pop().?;
        switch (op.kind) {
            .insert => try self.applyInsertRaw(op.pos, op.text),
            .delete => try self.applyDeleteRaw(op.pos, op.pos + op.text.len),
        }
        self.cursor = @min(op.cursor_after, self.data.items.len);
        self.anchor = null;
        self.desired_col = null;
        try self.undo_stack.append(self.allocator, op);
        return true;
    }

    fn updateAnchorForMove(self: *Buffer, extend: bool) void {
        if (extend) {
            if (self.anchor == null) self.anchor = self.cursor;
        } else {
            self.anchor = null;
        }
    }

    pub fn moveLeft(self: *Buffer, extend: bool) void {
        if (!extend) {
            if (self.selectionRange()) |r| {
                self.cursor = r.start;
                self.anchor = null;
                self.desired_col = null;
                return;
            }
        }
        self.updateAnchorForMove(extend);
        if (self.cursor > 0) {
            self.cursor = prevUtf8Boundary(self.data.items, self.cursor);
        }
        self.desired_col = null;
    }

    pub fn moveRight(self: *Buffer, extend: bool) void {
        if (!extend) {
            if (self.selectionRange()) |r| {
                self.cursor = r.end;
                self.anchor = null;
                self.desired_col = null;
                return;
            }
        }
        self.updateAnchorForMove(extend);
        if (self.cursor < self.data.items.len) {
            self.cursor = nextUtf8Boundary(self.data.items, self.cursor);
        }
        self.desired_col = null;
    }

    pub fn moveWordLeft(self: *Buffer, extend: bool) void {
        self.updateAnchorForMove(extend);
        var i = self.cursor;
        while (i > 0 and !isWordByte(self.data.items[i - 1])) : (i -= 1) {}
        while (i > 0 and isWordByte(self.data.items[i - 1])) : (i -= 1) {}
        self.cursor = i;
        self.desired_col = null;
    }

    pub fn moveWordRight(self: *Buffer, extend: bool) void {
        self.updateAnchorForMove(extend);
        var i = self.cursor;
        while (i < self.data.items.len and !isWordByte(self.data.items[i])) : (i += 1) {}
        while (i < self.data.items.len and isWordByte(self.data.items[i])) : (i += 1) {}
        self.cursor = i;
        self.desired_col = null;
    }

    pub fn moveUp(self: *Buffer, extend: bool) void {
        self.updateAnchorForMove(extend);
        const pos = self.offsetToPos(self.cursor);
        const col = self.desired_col orelse pos.col;
        self.desired_col = col;
        if (pos.line == 0) {
            self.cursor = 0;
        } else {
            self.cursor = self.posToOffset(pos.line - 1, col);
        }
    }

    pub fn moveDown(self: *Buffer, extend: bool) void {
        self.updateAnchorForMove(extend);
        const pos = self.offsetToPos(self.cursor);
        const col = self.desired_col orelse pos.col;
        self.desired_col = col;
        if (pos.line + 1 >= self.lineCount()) {
            self.cursor = self.data.items.len;
        } else {
            self.cursor = self.posToOffset(pos.line + 1, col);
        }
    }

    pub fn moveHome(self: *Buffer, extend: bool) void {
        self.updateAnchorForMove(extend);
        const pos = self.offsetToPos(self.cursor);
        self.cursor = self.lineRange(pos.line).start;
        self.desired_col = null;
    }

    pub fn moveEnd(self: *Buffer, extend: bool) void {
        self.updateAnchorForMove(extend);
        const pos = self.offsetToPos(self.cursor);
        self.cursor = self.lineRange(pos.line).end;
        self.desired_col = null;
    }

    pub fn movePage(self: *Buffer, delta: isize, extend: bool) void {
        self.updateAnchorForMove(extend);
        const pos = self.offsetToPos(self.cursor);
        const col = self.desired_col orelse pos.col;
        self.desired_col = col;
        const cur_line: isize = @intCast(pos.line);
        const max_line: isize = @intCast(if (self.lineCount() > 0) self.lineCount() - 1 else 0);
        const target = std.math.clamp(cur_line + delta, 0, max_line);
        self.cursor = self.posToOffset(@intCast(target), col);
    }

    pub fn selectAll(self: *Buffer) void {
        self.anchor = 0;
        self.cursor = self.data.items.len;
        self.desired_col = null;
    }

    pub fn setCursorLineCol(self: *Buffer, line: usize, col: usize, extend: bool) void {
        self.updateAnchorForMove(extend);
        self.cursor = self.posToOffset(line, col);
        self.desired_col = null;
    }

    pub fn tokenAtCursor(self: *const Buffer) []const u8 {
        if (self.selectionRange()) |r| {
            return self.data.items[r.start..r.end];
        }
        const bytes = self.data.items;
        if (bytes.len == 0) return "";
        const pos = @min(self.cursor, bytes.len);
        var start = pos;
        var end = pos;
        if (start == bytes.len and start > 0) start -= 1;
        if (start < bytes.len and isTokenSep(bytes[start])) {
            if (start > 0 and !isTokenSep(bytes[start - 1])) {
                start -= 1;
                end = start + 1;
            } else {
                return "";
            }
        }
        while (start > 0 and !isTokenSep(bytes[start - 1])) : (start -= 1) {}
        while (end < bytes.len and !isTokenSep(bytes[end])) : (end += 1) {}
        return bytes[start..end];
    }

    pub fn findNext(self: *Buffer, query: []const u8) bool {
        if (query.len == 0) return false;
        const start = @min(self.cursor, self.data.items.len);
        if (std.mem.indexOfPos(u8, self.data.items, start, query)) |idx| {
            self.anchor = idx;
            self.cursor = idx + query.len;
            self.desired_col = null;
            return true;
        }
        if (std.mem.indexOfPos(u8, self.data.items, 0, query)) |idx| {
            self.anchor = idx;
            self.cursor = idx + query.len;
            self.desired_col = null;
            return true;
        }
        return false;
    }

    pub fn findPrev(self: *Buffer, query: []const u8) bool {
        if (query.len == 0) return false;
        const limit = if (self.selectionRange()) |r| r.start else self.cursor;
        if (std.mem.lastIndexOf(u8, self.data.items[0..limit], query)) |idx| {
            self.anchor = idx;
            self.cursor = idx + query.len;
            self.desired_col = null;
            return true;
        }
        if (std.mem.lastIndexOf(u8, self.data.items, query)) |idx| {
            self.anchor = idx;
            self.cursor = idx + query.len;
            self.desired_col = null;
            return true;
        }
        return false;
    }

    pub fn loadFromPath(self: *Buffer, io: std.Io, path: []const u8) !void {
        const cwd = std.Io.Dir.cwd();

        // Check if directory first
        if (cwd.openDir(io, path, .{ .iterate = true })) |dir_val| {
            var dir = dir_val;
            defer dir.close(io);

            var entries = std.ArrayList([]u8).empty;
            defer {
                for (entries.items) |e| self.allocator.free(e);
                entries.deinit(self.allocator);
            }

            var it = dir.iterate();
            while (try it.next(io)) |entry| {
                const suffix: []const u8 = if (entry.kind == .directory) "/" else "";
                const item = try std.fmt.allocPrint(self.allocator, "{s}{s}", .{ entry.name, suffix });
                try entries.append(self.allocator, item);
            }

            std.mem.sort([]u8, entries.items, {}, struct {
                fn lessThan(_: void, a: []u8, b: []u8) bool {
                    const a_dir = std.mem.endsWith(u8, a, "/");
                    const b_dir = std.mem.endsWith(u8, b, "/");
                    if (a_dir != b_dir) return a_dir;
                    return std.mem.order(u8, a, b) == .lt;
                }
            }.lessThan);

            var out = std.ArrayList(u8).empty;
            defer out.deinit(self.allocator);
            try out.appendSlice(self.allocator, "../\n");
            for (entries.items) |name| {
                try out.appendSlice(self.allocator, name);
                try out.append(self.allocator, '\n');
            }

            try self.setTextRaw(out.items);
            self.is_dir = true;
            return;
        } else |_| {}

        self.is_dir = false;
        const file = cwd.openFile(io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => {
                try self.setTextRaw("");
                return;
            },
            else => return err,
        };
        defer file.close(io);

        var content = std.ArrayList(u8).empty;
        defer content.deinit(self.allocator);
        var buf: [8192]u8 = undefined;
        var reader = file.reader(io, &buf);
        while (true) {
            const chunk = reader.interface.take(4096) catch |err| switch (err) {
                error.EndOfStream => {
                    const rem = reader.interface.buffered();
                    if (rem.len > 0) {
                        try content.appendSlice(self.allocator, rem);
                        reader.interface.toss(rem.len);
                    }
                    break;
                },
                else => return err,
            };
            try content.appendSlice(self.allocator, chunk);
        }

        try self.setTextRaw(content.items);
    }

    pub fn saveToPath(self: *Buffer, io: std.Io, path: []const u8) !void {
        const cwd = std.Io.Dir.cwd();
        const file = try cwd.createFile(io, path, .{ .truncate = true });
        defer file.close(io);
        var buf: [8192]u8 = undefined;
        var writer = file.writer(io, &buf);
        try writer.interface.writeAll(self.data.items);
        try writer.interface.flush();
        self.is_dir = false;
        self.markSaved();
    }
};

pub fn utf8Count(s: []const u8) usize {
    var count: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        i = @min(i + len, s.len);
        count += 1;
    }
    return count;
}

pub fn utf8ColToByte(s: []const u8, target_col: usize) usize {
    var col: usize = 0;
    var i: usize = 0;
    while (i < s.len and col < target_col) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        i = @min(i + len, s.len);
        col += 1;
    }
    return i;
}

fn prevUtf8Boundary(s: []const u8, pos: usize) usize {
    if (pos == 0) return 0;
    var i = pos - 1;
    while (i > 0 and (s[i] & 0b1100_0000) == 0b1000_0000) : (i -= 1) {}
    return i;
}

fn nextUtf8Boundary(s: []const u8, pos: usize) usize {
    if (pos >= s.len) return s.len;
    const len = std.unicode.utf8ByteSequenceLength(s[pos]) catch 1;
    return @min(pos + len, s.len);
}

fn isWordByte(b: u8) bool {
    return std.ascii.isAlphanumeric(b) or b == '_' or b >= 0x80;
}

fn isTokenSep(b: u8) bool {
    return switch (b) {
        ' ', '\t', '\n', '\r', '"', '\'', '(', ')', '[', ']', '{', '}', '<', '>', ',', ';' => true,
        else => false,
    };
}

test "buffer insert, undo, redo and dirty tracking" {
    var b = try Buffer.init(std.testing.allocator);
    defer b.deinit();

    try std.testing.expect(!b.isDirty());
    try b.insertText("hello");
    try std.testing.expect(b.isDirty());
    try std.testing.expectEqualStrings("hello", b.data.items);

    try b.insertText(" world");
    try std.testing.expectEqualStrings("hello world", b.data.items);

    try std.testing.expect(try b.undo());
    try std.testing.expectEqualStrings("hello", b.data.items);
    try std.testing.expect(b.isDirty());

    try std.testing.expect(try b.undo());
    try std.testing.expectEqualStrings("", b.data.items);
    try std.testing.expect(!b.isDirty());

    try std.testing.expect(try b.redo());
    try std.testing.expectEqualStrings("hello", b.data.items);
}

test "buffer search and tokenAtCursor" {
    var b = try Buffer.init(std.testing.allocator);
    defer b.deinit();

    try b.setTextRaw("open src/main.zig:42 now\nsecond line");
    b.cursor = 8;
    try std.testing.expectEqualStrings("src/main.zig:42", b.tokenAtCursor());

    b.cursor = 0;
    try std.testing.expect(b.findNext("second"));
    try std.testing.expectEqualStrings("second", b.selectedText());
}
