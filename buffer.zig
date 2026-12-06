const std = @import("std");
const screen_mod = @import("screen.zig");
const syntax = @import("syntax.zig");

extern "c" fn realpath(path: [*:0]const u8, resolved_path: [*]u8) ?[*:0]u8;
extern "c" fn fsync(fd: c_int) c_int;
extern "c" fn fchmod(fd: c_int, mode: std.c.mode_t) c_int;

pub const Mtime = struct {
    nanoseconds: i96,

    pub fn eql(a: Mtime, b: Mtime) bool {
        return a.nanoseconds == b.nanoseconds;
    }
};

pub const BracketPair = struct {
    a: usize,
    b: usize,
};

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
    group_id: u32,
    mergeable: bool = false,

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
    use_tabs: bool = false,
    indent_width: u8 = 4,
    disk_mtime: ?Mtime = null,
    edit_seq: u64 = 0,
    next_group_id: u32 = 1,
    active_group_id: ?u32 = null,
    undo_break: bool = true,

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

    pub fn breakUndoGroup(self: *Buffer) void {
        self.undo_break = true;
    }

    pub fn beginGroup(self: *Buffer) void {
        self.undo_break = true;
        if (self.active_group_id == null) {
            self.active_group_id = self.next_group_id;
            self.next_group_id +%= 1;
            if (self.next_group_id == 0) self.next_group_id = 1;
        }
    }

    pub fn endGroup(self: *Buffer) void {
        self.active_group_id = null;
        self.undo_break = true;
    }

    fn allocGroupId(self: *Buffer) u32 {
        if (self.active_group_id) |gid| return gid;
        const gid = self.next_group_id;
        self.next_group_id +%= 1;
        if (self.next_group_id == 0) self.next_group_id = 1;
        return gid;
    }

    pub fn isDirty(self: *const Buffer) bool {
        if (self.is_dir) return false;
        return if (self.saved_undo_depth) |d| d != self.undo_stack.items.len else true;
    }

    pub fn markSaved(self: *Buffer) void {
        self.saved_undo_depth = self.undo_stack.items.len;
        self.undo_break = true;
    }

    pub fn setTextRaw(self: *Buffer, text: []const u8) !void {
        self.data.clearRetainingCapacity();
        try self.data.appendSlice(self.allocator, text);
        self.clearHistory();
        self.saved_undo_depth = 0;
        self.cursor = 0;
        self.anchor = null;
        self.desired_col = null;
        self.undo_break = true;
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
        self.edit_seq +%= 1;
        try self.rebuildLineIndex();
    }

    fn applyDeleteRaw(self: *Buffer, start: usize, end: usize) !void {
        if (end <= start or end > self.data.items.len) return;
        const remain = self.data.items.len - end;
        if (remain > 0) {
            std.mem.copyForwards(u8, self.data.items[start .. start + remain], self.data.items[end..]);
        }
        self.data.items.len -= (end - start);
        self.edit_seq +%= 1;
        try self.rebuildLineIndex();
    }

    fn recordOp(
        self: *Buffer,
        kind: EditKind,
        pos: usize,
        text: []const u8,
        cursor_before: usize,
        cursor_after: usize,
        mergeable: bool,
    ) !void {
        if (self.saved_undo_depth) |d| {
            if (d > self.undo_stack.items.len) {
                self.saved_undo_depth = null;
            }
        }
        self.clearRedo();

        // Coalesce contiguous single-character typing / backspacing into word-like undo chunks
        if (mergeable and !self.undo_break and self.active_group_id == null and self.undo_stack.items.len > 0) {
            const top = &self.undo_stack.items[self.undo_stack.items.len - 1];
            const at_saved_boundary = if (self.saved_undo_depth) |d| d == self.undo_stack.items.len else false;
            if (!at_saved_boundary and top.mergeable and top.kind == kind) {
                if (kind == .insert and top.pos + top.text.len == pos and text.len > 0 and text[0] != '\n') {
                    const prev_is_space = top.text.len > 0 and std.ascii.isWhitespace(top.text[top.text.len - 1]);
                    const cur_is_space = std.ascii.isWhitespace(text[0]);
                    // Break group when transitioning from whitespace to a new word
                    if (!(prev_is_space and !cur_is_space)) {
                        const merged = try self.allocator.alloc(u8, top.text.len + text.len);
                        @memcpy(merged[0..top.text.len], top.text);
                        @memcpy(merged[top.text.len..], text);
                        self.allocator.free(top.text);
                        top.text = merged;
                        top.cursor_after = cursor_after;
                        return;
                    }
                } else if (kind == .delete and text.len > 0 and text[0] != '\n') {
                    // Backspace merges leftward; Delete merges rightward
                    if (pos + text.len == top.pos) {
                        const merged = try self.allocator.alloc(u8, text.len + top.text.len);
                        @memcpy(merged[0..text.len], text);
                        @memcpy(merged[text.len..], top.text);
                        self.allocator.free(top.text);
                        top.text = merged;
                        top.pos = pos;
                        top.cursor_after = cursor_after;
                        return;
                    } else if (pos == top.pos) {
                        const merged = try self.allocator.alloc(u8, top.text.len + text.len);
                        @memcpy(merged[0..top.text.len], top.text);
                        @memcpy(merged[top.text.len..], text);
                        self.allocator.free(top.text);
                        top.text = merged;
                        top.cursor_after = cursor_after;
                        return;
                    }
                }
            }
        }

        const copy = try self.allocator.dupe(u8, text);
        errdefer self.allocator.free(copy);
        try self.undo_stack.append(self.allocator, .{
            .kind = kind,
            .pos = pos,
            .text = copy,
            .cursor_before = cursor_before,
            .cursor_after = cursor_after,
            .group_id = self.allocGroupId(),
            .mergeable = mergeable,
        });
        self.undo_break = !mergeable;
    }

    pub fn deleteSelection(self: *Buffer) !bool {
        const r = self.selectionRange() orelse return false;
        const before = self.cursor;
        try self.recordOp(.delete, r.start, self.data.items[r.start..r.end], before, r.start, false);
        try self.applyDeleteRaw(r.start, r.end);
        self.cursor = r.start;
        self.anchor = null;
        self.desired_col = null;
        return true;
    }

    pub fn insertText(self: *Buffer, text: []const u8) !void {
        if (text.len == 0) return;
        const had_sel = self.selectionRange() != null;
        if (had_sel) self.beginGroup();
        defer if (had_sel) self.endGroup();

        _ = try self.deleteSelection();
        const before = self.cursor;
        const after = before + text.len;
        try self.applyInsertRaw(before, text);
        try self.recordOp(.insert, before, text, before, after, false);
        self.cursor = after;
        self.anchor = null;
        self.desired_col = null;
    }

    pub fn insertCodepoint(self: *Buffer, cp: u21) !void {
        var buf: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(cp, &buf) catch return;
        const had_sel = self.selectionRange() != null;
        if (had_sel) {
            try self.insertText(buf[0..len]);
            return;
        }
        const before = self.cursor;
        const after = before + len;
        try self.applyInsertRaw(before, buf[0..len]);
        try self.recordOp(.insert, before, buf[0..len], before, after, cp != '\n');
        self.cursor = after;
        self.anchor = null;
        self.desired_col = null;
    }

    /// Inserts a codepoint with auto-closing pairs for (), [], {}, "", ''.
    /// - With a selection: wraps the selection in the pair.
    /// - Overtyping a closing bracket/quote directly ahead skips over it.
    /// - Otherwise inserts the pair and places the cursor inside.
    pub fn insertCodepointAutoPair(self: *Buffer, cp: u21) !void {
        const pair: ?struct { open: u8, close: u8 } = switch (cp) {
            '(' => .{ .open = '(', .close = ')' },
            '[' => .{ .open = '[', .close = ']' },
            '{' => .{ .open = '{', .close = '}' },
            '"' => .{ .open = '"', .close = '"' },
            '\'' => .{ .open = '\'', .close = '\'' },
            else => null,
        };

        // Wrap selection if user typed an opening delimiter
        if (pair) |p| {
            if (self.selectionRange()) |r| {
                const selected = try self.allocator.dupe(u8, self.data.items[r.start..r.end]);
                defer self.allocator.free(selected);
                var wrapped = try self.allocator.alloc(u8, selected.len + 2);
                defer self.allocator.free(wrapped);
                wrapped[0] = p.open;
                @memcpy(wrapped[1 .. 1 + selected.len], selected);
                wrapped[1 + selected.len] = p.close;

                try self.replaceRange(r.start, r.end, wrapped);
                self.anchor = r.start + 1;
                self.cursor = r.start + 1 + selected.len;
                return;
            }
        }

        // Overtype closing bracket or matching quote if cursor is already right before it
        if (self.selectionRange() == null and self.cursor < self.data.items.len) {
            const next_ch = self.data.items[self.cursor];
            if ((cp == ')' or cp == ']' or cp == '}' or cp == '"' or cp == '\'') and next_ch == @as(u8, @intCast(cp))) {
                self.cursor += 1;
                self.desired_col = null;
                self.undo_break = true;
                return;
            }
        }

        if (pair) |p| {
            // Avoid auto-pairing quotes right after an alphanumeric (e.g. don't)
            if (p.open == p.close and self.cursor > 0 and isWordByte(self.data.items[self.cursor - 1])) {
                try self.insertCodepoint(cp);
                return;
            }
            const before = self.cursor;
            const both = [_]u8{ p.open, p.close };
            try self.applyInsertRaw(before, &both);
            try self.recordOp(.insert, before, &both, before, before + 1, false);
            self.cursor = before + 1;
            self.anchor = null;
            self.desired_col = null;
            return;
        }

        try self.insertCodepoint(cp);
    }

    pub fn replaceRange(self: *Buffer, start: usize, end: usize, replacement: []const u8) !void {
        self.beginGroup();
        defer self.endGroup();

        if (end > start and end <= self.data.items.len) {
            const before = self.cursor;
            try self.recordOp(.delete, start, self.data.items[start..end], before, start, false);
            try self.applyDeleteRaw(start, end);
        }
        if (replacement.len > 0) {
            try self.applyInsertRaw(start, replacement);
            try self.recordOp(.insert, start, replacement, start, start + replacement.len, false);
        }
        self.cursor = start + replacement.len;
        self.anchor = null;
        self.desired_col = null;
    }

    pub fn detectIndent(self: *Buffer, lang: syntax.Language) void {
        if (syntax.prefersTabs(lang)) {
            self.use_tabs = true;
            self.indent_width = 4;
            return;
        }
        const max_lines = @min(self.lineCount(), 200);
        var li: usize = 0;
        while (li < max_lines) : (li += 1) {
            const line = self.lineSlice(li);
            if (line.len == 0) continue;
            if (line[0] == '\t') {
                self.use_tabs = true;
                self.indent_width = 4;
                return;
            }
            if (line[0] == ' ') {
                var spaces: usize = 0;
                while (spaces < line.len and line[spaces] == ' ') : (spaces += 1) {}
                // Ignore blank lines or comment-only continuation lines like " * ..."
                if (spaces < line.len and line[spaces] != '*') {
                    if (spaces == 2) {
                        self.use_tabs = false;
                        self.indent_width = 2;
                        return;
                    }
                    if (spaces >= 4) {
                        self.use_tabs = false;
                        self.indent_width = 4;
                        return;
                    }
                }
            }
        }
        self.use_tabs = false;
        self.indent_width = 4;
    }

    fn indentUnit(self: *const Buffer) []const u8 {
        if (self.use_tabs) return "\t";
        return if (self.indent_width == 2) "  " else "    ";
    }

    pub fn insertTab(self: *Buffer) !void {
        if (self.selectionRange()) |r| {
            const start_pos = self.offsetToPos(r.start);
            const end_pos = self.offsetToPos(r.end);
            if (start_pos.line != end_pos.line) {
                try self.indentLines(start_pos.line, end_pos.line, true);
                return;
            }
        }
        try self.insertText(self.indentUnit());
    }

    pub fn outdent(self: *Buffer) !void {
        if (self.selectionRange()) |r| {
            const start_pos = self.offsetToPos(r.start);
            const end_pos = self.offsetToPos(r.end);
            try self.indentLines(start_pos.line, end_pos.line, false);
        } else {
            const pos = self.offsetToPos(self.cursor);
            try self.indentLines(pos.line, pos.line, false);
        }
    }

    fn indentLines(self: *Buffer, first_line: usize, last_line: usize, add: bool) !void {
        self.beginGroup();
        defer self.endGroup();

        const had_sel = self.selectionRange() != null;
        const orig_start_line = first_line;
        const orig_end_line = @min(last_line, self.lineCount() - 1);
        const unit = self.indentUnit();
        const max_spaces: usize = self.indent_width;

        var line = orig_end_line;
        while (true) {
            const lr = self.lineRange(line);
            if (add) {
                try self.applyInsertRaw(lr.start, unit);
                try self.recordOp(.insert, lr.start, unit, self.cursor, lr.start + unit.len, false);
                if (self.cursor >= lr.start) self.cursor += unit.len;
            } else {
                const slice = self.data.items[lr.start..lr.end];
                var remove: usize = 0;
                if (slice.len > 0 and slice[0] == '\t') {
                    remove = 1;
                } else {
                    while (remove < max_spaces and remove < slice.len and slice[remove] == ' ') : (remove += 1) {}
                }
                if (remove > 0) {
                    const before = self.cursor;
                    try self.recordOp(.delete, lr.start, self.data.items[lr.start .. lr.start + remove], before, lr.start, false);
                    try self.applyDeleteRaw(lr.start, lr.start + remove);
                    if (self.cursor >= lr.start + remove) {
                        self.cursor -= remove;
                    } else if (self.cursor > lr.start) {
                        self.cursor = lr.start;
                    }
                }
            }
            if (line == orig_start_line) break;
            line -= 1;
        }

        if (had_sel) {
            self.anchor = self.lineRange(orig_start_line).start;
            self.cursor = self.lineRange(orig_end_line).end;
        } else {
            self.anchor = null;
        }
        self.desired_col = null;
    }

    pub fn toggleCommentLines(self: *Buffer, prefix: []const u8) !bool {
        if (prefix.len == 0) return false;
        const LineSpan = struct { first: usize, last: usize };
        const had_sel = self.selectionRange() != null;
        const span: LineSpan = if (self.selectionRange()) |r|
            .{ .first = self.offsetToPos(r.start).line, .last = self.offsetToPos(r.end).line }
        else blk: {
            const l = self.offsetToPos(self.cursor).line;
            break :blk .{ .first = l, .last = l };
        };

        var all_commented = true;
        var any_non_empty = false;
        var min_indent: usize = std.math.maxInt(usize);
        var li = span.first;
        while (li <= span.last and li < self.lineCount()) : (li += 1) {
            const line = self.lineSlice(li);
            var ind: usize = 0;
            while (ind < line.len and (line[ind] == ' ' or line[ind] == '\t')) : (ind += 1) {}
            if (ind == line.len) continue;
            any_non_empty = true;
            min_indent = @min(min_indent, ind);
            if (!std.mem.startsWith(u8, line[ind..], prefix)) {
                all_commented = false;
            }
        }
        if (!any_non_empty) return false;

        self.beginGroup();
        defer self.endGroup();

        var with_space_buf: [16]u8 = undefined;
        const insert_str = std.fmt.bufPrint(&with_space_buf, "{s} ", .{prefix}) catch prefix;

        var line = @min(span.last, self.lineCount() - 1);
        while (true) {
            const lr = self.lineRange(line);
            const slice = self.data.items[lr.start..lr.end];
            var ind: usize = 0;
            while (ind < slice.len and (slice[ind] == ' ' or slice[ind] == '\t')) : (ind += 1) {}
            if (ind < slice.len) {
                if (all_commented) {
                    const pos = lr.start + ind;
                    var rem_len = prefix.len;
                    if (ind + rem_len < slice.len and slice[ind + rem_len] == ' ') rem_len += 1;
                    const before = self.cursor;
                    try self.recordOp(.delete, pos, self.data.items[pos .. pos + rem_len], before, pos, false);
                    try self.applyDeleteRaw(pos, pos + rem_len);
                    if (self.cursor >= pos + rem_len) {
                        self.cursor -= rem_len;
                    } else if (self.cursor > pos) {
                        self.cursor = pos;
                    }
                } else {
                    const pos = lr.start + @min(min_indent, slice.len);
                    try self.applyInsertRaw(pos, insert_str);
                    try self.recordOp(.insert, pos, insert_str, self.cursor, pos + insert_str.len, false);
                    if (self.cursor >= pos) self.cursor += insert_str.len;
                }
            }
            if (line == span.first) break;
            line -= 1;
        }

        if (had_sel) {
            self.anchor = self.lineRange(span.first).start;
            self.cursor = self.lineRange(@min(span.last, self.lineCount() - 1)).end;
        } else {
            self.anchor = null;
        }
        self.desired_col = null;
        return true;
    }

    /// Increments or decrements a decimal (possibly negative) or 0x hex integer under or adjacent to the cursor.
    pub fn incrementNumberAtCursor(self: *Buffer, delta: i64) !bool {
        const bytes = self.data.items;
        if (bytes.len == 0) return false;
        const pos = self.offsetToPos(self.cursor);
        const lr = self.lineRange(pos.line);
        const line = bytes[lr.start..lr.end];
        if (line.len == 0) return false;

        var rel = self.cursor - lr.start;
        if (rel >= line.len) rel = line.len - 1;
        if (!std.ascii.isAlphanumeric(line[rel]) and line[rel] != '-') {
            if (rel > 0 and std.ascii.isAlphanumeric(line[rel - 1])) {
                rel -= 1;
            } else {
                return false;
            }
        }

        // Expand around `rel` to capture optional 0x hex or signed decimal
        var start = rel;
        var end = rel + 1;
        while (start > 0 and (std.ascii.isHex(line[start - 1]) or line[start - 1] == 'x' or line[start - 1] == 'X')) : (start -= 1) {}
        while (end < line.len and (std.ascii.isHex(line[end]) or line[end] == 'x' or line[end] == 'X')) : (end += 1) {}

        var is_hex = false;
        var is_upper_hex = false;
        var num_start = start;
        var num_end = end;

        if (num_end - num_start >= 3 and line[num_start] == '0' and (line[num_start + 1] == 'x' or line[num_start + 1] == 'X')) {
            is_hex = true;
            is_upper_hex = line[num_start + 1] == 'X';
            for (line[num_start + 2 .. num_end]) |c| {
                if (c >= 'A' and c <= 'F') is_upper_hex = true;
            }
        } else {
            // Re-scan strictly decimal digits around rel
            var d_start = rel;
            if (!std.ascii.isDigit(line[d_start])) {
                if (d_start + 1 < line.len and line[d_start] == '-' and std.ascii.isDigit(line[d_start + 1])) {
                    d_start += 1;
                } else {
                    return false;
                }
            }
            var d_end = d_start + 1;
            while (d_start > 0 and std.ascii.isDigit(line[d_start - 1])) : (d_start -= 1) {}
            while (d_end < line.len and std.ascii.isDigit(line[d_end])) : (d_end += 1) {}
            if (d_start > 0 and line[d_start - 1] == '-') {
                // Treat '-' as sign only if not preceded by identifier/digit/closing paren
                const is_sign = if (d_start == 1)
                    true
                else
                    !isWordByte(line[d_start - 2]) and line[d_start - 2] != ')' and line[d_start - 2] != ']';
                if (is_sign) d_start -= 1;
            }
            num_start = d_start;
            num_end = d_end;
        }

        const token = line[num_start..num_end];
        var out_buf: [64]u8 = undefined;
        const formatted: []const u8 = if (is_hex) blk: {
            const digits = token[2..];
            const val = std.fmt.parseInt(u64, digits, 16) catch return false;
            const new_val: u64 = if (delta >= 0)
                val +| @as(u64, @intCast(delta))
            else
                val -| @as(u64, @intCast(-delta));
            const min_w: usize = if (digits.len > 1 and digits[0] == '0') digits.len else 1;
            var raw_buf: [32]u8 = undefined;
            const raw = if (is_upper_hex)
                std.fmt.bufPrint(&raw_buf, "{X}", .{new_val}) catch return false
            else
                std.fmt.bufPrint(&raw_buf, "{x}", .{new_val}) catch return false;
            var idx: usize = 0;
            out_buf[idx] = '0';
            idx += 1;
            out_buf[idx] = if (token[1] == 'X') 'X' else 'x';
            idx += 1;
            if (raw.len < min_w) {
                const pad = min_w - raw.len;
                @memset(out_buf[idx .. idx + pad], '0');
                idx += pad;
            }
            @memcpy(out_buf[idx .. idx + raw.len], raw);
            idx += raw.len;
            break :blk out_buf[0..idx];
        } else blk: {
            const val = std.fmt.parseInt(i64, token, 10) catch return false;
            const new_val = if (delta >= 0) val +| delta else val -| (-delta);
            const digits = if (token[0] == '-') token[1..] else token;
            const min_w: usize = if (digits.len > 1 and digits[0] == '0') digits.len else 1;
            const neg = new_val < 0;
            const abs_val: u64 = @abs(new_val);
            var raw_buf: [32]u8 = undefined;
            const raw = std.fmt.bufPrint(&raw_buf, "{d}", .{abs_val}) catch return false;
            var idx: usize = 0;
            if (neg) {
                out_buf[idx] = '-';
                idx += 1;
            }
            if (raw.len < min_w) {
                const pad = min_w - raw.len;
                @memset(out_buf[idx .. idx + pad], '0');
                idx += pad;
            }
            @memcpy(out_buf[idx .. idx + raw.len], raw);
            idx += raw.len;
            break :blk out_buf[0..idx];
        };

        try self.replaceRange(lr.start + num_start, lr.start + num_end, formatted);
        return true;
    }

    pub fn duplicateLineOrSelection(self: *Buffer) !void {
        self.beginGroup();
        defer self.endGroup();

        if (self.selectionRange()) |r| {
            const copy = try self.allocator.dupe(u8, self.data.items[r.start..r.end]);
            defer self.allocator.free(copy);
            const insert_pos = r.end;
            try self.applyInsertRaw(insert_pos, copy);
            try self.recordOp(.insert, insert_pos, copy, self.cursor, insert_pos + copy.len, false);
            self.anchor = insert_pos;
            self.cursor = insert_pos + copy.len;
            self.desired_col = null;
            return;
        }

        const pos = self.offsetToPos(self.cursor);
        const lr = self.lineRange(pos.line);
        const line_copy = try self.allocator.alloc(u8, (lr.end - lr.start) + 1);
        defer self.allocator.free(line_copy);
        line_copy[0] = '\n';
        @memcpy(line_copy[1..], self.data.items[lr.start..lr.end]);

        const insert_pos = lr.end;
        const new_cursor = insert_pos + 1 + @min(self.cursor - lr.start, lr.end - lr.start);
        try self.applyInsertRaw(insert_pos, line_copy);
        try self.recordOp(.insert, insert_pos, line_copy, self.cursor, new_cursor, false);
        self.cursor = new_cursor;
        self.anchor = null;
        self.desired_col = null;
    }

    pub fn deleteCurrentLines(self: *Buffer) !void {
        self.beginGroup();
        defer self.endGroup();

        const LineSpan = struct { first: usize, last: usize };
        const lines: LineSpan = if (self.selectionRange()) |r|
            .{ .first = self.offsetToPos(r.start).line, .last = self.offsetToPos(r.end).line }
        else blk: {
            const l = self.offsetToPos(self.cursor).line;
            break :blk .{ .first = l, .last = l };
        };

        var start = self.lineRange(lines.first).start;
        var end = self.lineRange(lines.last).end;
        if (end < self.data.items.len and self.data.items[end] == '\n') {
            end += 1;
        } else if (start > 0 and self.data.items[start - 1] == '\n') {
            start -= 1;
        }

        if (end <= start) return;
        const before = self.cursor;
        try self.recordOp(.delete, start, self.data.items[start..end], before, start, false);
        try self.applyDeleteRaw(start, end);
        self.cursor = @min(start, self.data.items.len);
        self.anchor = null;
        self.desired_col = null;
    }

    pub fn moveLinesUp(self: *Buffer) !bool {
        const LineSpan = struct { first: usize, last: usize };
        const span: LineSpan = if (self.selectionRange()) |r|
            .{ .first = self.offsetToPos(r.start).line, .last = self.offsetToPos(r.end).line }
        else blk: {
            const l = self.offsetToPos(self.cursor).line;
            break :blk .{ .first = l, .last = l };
        };
        if (span.first == 0) return false;

        const prev_r = self.lineRange(span.first - 1);
        const block_start = self.lineRange(span.first).start;
        const block_end = self.lineRange(span.last).end;

        const prev_line = try self.allocator.dupe(u8, self.data.items[prev_r.start..prev_r.end]);
        defer self.allocator.free(prev_line);
        const block_text = try self.allocator.dupe(u8, self.data.items[block_start..block_end]);
        defer self.allocator.free(block_text);

        var swapped = std.ArrayList(u8).empty;
        defer swapped.deinit(self.allocator);
        try swapped.appendSlice(self.allocator, block_text);
        try swapped.append(self.allocator, '\n');
        try swapped.appendSlice(self.allocator, prev_line);

        const had_sel = self.selectionRange();
        const cursor_delta = self.cursor - block_start;

        try self.replaceRange(prev_r.start, block_end, swapped.items);
        if (had_sel) |sr| {
            const shift = prev_line.len + 1;
            self.anchor = sr.start - shift;
            self.cursor = sr.end - shift;
        } else {
            self.cursor = prev_r.start + cursor_delta;
        }
        self.desired_col = null;
        return true;
    }

    pub fn moveLinesDown(self: *Buffer) !bool {
        const LineSpan = struct { first: usize, last: usize };
        const span: LineSpan = if (self.selectionRange()) |r|
            .{ .first = self.offsetToPos(r.start).line, .last = self.offsetToPos(r.end).line }
        else blk: {
            const l = self.offsetToPos(self.cursor).line;
            break :blk .{ .first = l, .last = l };
        };
        if (span.last + 1 >= self.lineCount()) return false;

        const block_start = self.lineRange(span.first).start;
        const block_end = self.lineRange(span.last).end;
        const next_r = self.lineRange(span.last + 1);

        const block_text = try self.allocator.dupe(u8, self.data.items[block_start..block_end]);
        defer self.allocator.free(block_text);
        const next_line = try self.allocator.dupe(u8, self.data.items[next_r.start..next_r.end]);
        defer self.allocator.free(next_line);

        var swapped = std.ArrayList(u8).empty;
        defer swapped.deinit(self.allocator);
        try swapped.appendSlice(self.allocator, next_line);
        try swapped.append(self.allocator, '\n');
        try swapped.appendSlice(self.allocator, block_text);

        const had_sel = self.selectionRange();
        const cursor_delta = self.cursor - block_start;
        const shift = next_line.len + 1;

        try self.replaceRange(block_start, next_r.end, swapped.items);
        if (had_sel) |sr| {
            self.anchor = sr.start + shift;
            self.cursor = sr.end + shift;
        } else {
            self.cursor = block_start + shift + cursor_delta;
        }
        self.desired_col = null;
        return true;
    }

    pub fn matchingBracket(self: *const Buffer) ?BracketPair {
        const bytes = self.data.items;
        if (bytes.len == 0) return null;

        // Prefer bracket directly under cursor, then immediately before cursor
        var pos: ?usize = null;
        if (self.cursor < bytes.len and isBracket(bytes[self.cursor])) {
            pos = self.cursor;
        } else if (self.cursor > 0 and isBracket(bytes[self.cursor - 1])) {
            pos = self.cursor - 1;
        }
        const start = pos orelse return null;
        const ch = bytes[start];

        const info = bracketInfo(ch) orelse return null;
        var depth: usize = 0;
        if (info.forward) {
            var i = start;
            while (i < bytes.len) : (i += 1) {
                if (bytes[i] == ch) {
                    depth += 1;
                } else if (bytes[i] == info.match) {
                    depth -= 1;
                    if (depth == 0) return .{ .a = start, .b = i };
                }
            }
        } else {
            var i = start;
            while (true) {
                if (bytes[i] == ch) {
                    depth += 1;
                } else if (bytes[i] == info.match) {
                    depth -= 1;
                    if (depth == 0) return .{ .a = i, .b = start };
                }
                if (i == 0) break;
                i -= 1;
            }
        }
        return null;
    }

    pub fn insertNewlineAutoIndent(self: *Buffer) !void {
        self.beginGroup();
        defer self.endGroup();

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

        const before = self.cursor;
        const after = before + out.items.len;
        try self.applyInsertRaw(before, out.items);
        try self.recordOp(.insert, before, out.items, before, after, false);
        self.cursor = after;
        self.anchor = null;
        self.desired_col = null;
    }

    pub fn backspace(self: *Buffer) !void {
        if (try self.deleteSelection()) return;
        if (self.cursor == 0) return;
        // If cursor is inside an empty pair (e.g. (|), [|], {|}, "|", '|'), delete both
        if (self.cursor < self.data.items.len and isEmptyPair(self.data.items[self.cursor - 1], self.data.items[self.cursor])) {
            const start = self.cursor - 1;
            const end = self.cursor + 1;
            const before = self.cursor;
            try self.recordOp(.delete, start, self.data.items[start..end], before, start, false);
            try self.applyDeleteRaw(start, end);
            self.cursor = start;
            self.desired_col = null;
            return;
        }
        const prev = prevUtf8Boundary(self.data.items, self.cursor);
        const before = self.cursor;
        const mergeable = (before - prev <= 4 and self.data.items[prev] != '\n');
        try self.recordOp(.delete, prev, self.data.items[prev..before], before, prev, mergeable);
        try self.applyDeleteRaw(prev, before);
        self.cursor = prev;
        self.desired_col = null;
    }

    pub fn deleteWordBackward(self: *Buffer) !void {
        if (try self.deleteSelection()) return;
        if (self.cursor == 0) return;

        const before = self.cursor;
        var start = before;
        // If immediately after a newline, just delete that newline
        if (self.data.items[start - 1] == '\n') {
            start -= 1;
        } else {
            // Skip horizontal whitespace first
            while (start > 0 and (self.data.items[start - 1] == ' ' or self.data.items[start - 1] == '\t')) : (start -= 1) {}
            if (start > 0 and self.data.items[start - 1] != '\n') {
                if (isWordByte(self.data.items[start - 1])) {
                    while (start > 0 and isWordByte(self.data.items[start - 1])) : (start -= 1) {}
                } else {
                    while (start > 0 and !isWordByte(self.data.items[start - 1]) and
                        self.data.items[start - 1] != ' ' and
                        self.data.items[start - 1] != '\t' and
                        self.data.items[start - 1] != '\n') : (start -= 1)
                    {}
                }
            }
        }
        if (start == before) return;
        try self.recordOp(.delete, start, self.data.items[start..before], before, start, false);
        try self.applyDeleteRaw(start, before);
        self.cursor = start;
        self.desired_col = null;
    }

    pub fn deleteForward(self: *Buffer) !void {
        if (try self.deleteSelection()) return;
        if (self.cursor >= self.data.items.len) return;
        const next = nextUtf8Boundary(self.data.items, self.cursor);
        const before = self.cursor;
        const mergeable = (next - before <= 4 and self.data.items[before] != '\n');
        try self.recordOp(.delete, before, self.data.items[before..next], before, before, mergeable);
        try self.applyDeleteRaw(before, next);
        self.desired_col = null;
    }

    pub fn undo(self: *Buffer) !bool {
        if (self.undo_stack.items.len == 0) return false;
        self.undo_break = true;
        const target_group = self.undo_stack.items[self.undo_stack.items.len - 1].group_id;
        while (self.undo_stack.items.len > 0 and self.undo_stack.items[self.undo_stack.items.len - 1].group_id == target_group) {
            const op = self.undo_stack.pop().?;
            switch (op.kind) {
                .insert => try self.applyDeleteRaw(op.pos, op.pos + op.text.len),
                .delete => try self.applyInsertRaw(op.pos, op.text),
            }
            self.cursor = @min(op.cursor_before, self.data.items.len);
            try self.redo_stack.append(self.allocator, op);
        }
        self.anchor = null;
        self.desired_col = null;
        return true;
    }

    pub fn redo(self: *Buffer) !bool {
        if (self.redo_stack.items.len == 0) return false;
        self.undo_break = true;
        const target_group = self.redo_stack.items[self.redo_stack.items.len - 1].group_id;
        while (self.redo_stack.items.len > 0 and self.redo_stack.items[self.redo_stack.items.len - 1].group_id == target_group) {
            const op = self.redo_stack.pop().?;
            switch (op.kind) {
                .insert => try self.applyInsertRaw(op.pos, op.text),
                .delete => try self.applyDeleteRaw(op.pos, op.pos + op.text.len),
            }
            self.cursor = @min(op.cursor_after, self.data.items.len);
            try self.undo_stack.append(self.allocator, op);
        }
        self.anchor = null;
        self.desired_col = null;
        return true;
    }

    fn updateAnchorForMove(self: *Buffer, extend: bool) void {
        self.undo_break = true;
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
                self.undo_break = true;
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
                self.undo_break = true;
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
        self.undo_break = true;
        self.anchor = 0;
        self.cursor = self.data.items.len;
        self.desired_col = null;
    }

    pub fn selectWordAtCursor(self: *Buffer) void {
        self.undo_break = true;
        const bytes = self.data.items;
        if (bytes.len == 0) return;
        const pos = @min(self.cursor, bytes.len - 1);
        var start = pos;
        var end = pos + 1;
        if (isWordByte(bytes[pos])) {
            while (start > 0 and isWordByte(bytes[start - 1])) : (start -= 1) {}
            while (end < bytes.len and isWordByte(bytes[end])) : (end += 1) {}
        } else if (bytes[pos] == ' ' or bytes[pos] == '\t') {
            while (start > 0 and (bytes[start - 1] == ' ' or bytes[start - 1] == '\t')) : (start -= 1) {}
            while (end < bytes.len and (bytes[end] == ' ' or bytes[end] == '\t')) : (end += 1) {}
        } else {
            // Single UTF-8 punctuation character
            start = pos;
            while (start > 0 and (bytes[start] & 0b1100_0000) == 0b1000_0000) : (start -= 1) {}
            end = nextUtf8Boundary(bytes, start);
        }
        self.anchor = start;
        self.cursor = end;
        self.desired_col = null;
    }

    pub fn selectLineAtCursor(self: *Buffer) void {
        self.undo_break = true;
        const pos = self.offsetToPos(self.cursor);
        const lr = self.lineRange(pos.line);
        self.anchor = lr.start;
        self.cursor = lr.end;
        self.desired_col = null;
    }

    pub fn setCursorLineCol(self: *Buffer, line: usize, col: usize, extend: bool) void {
        self.updateAnchorForMove(extend);
        self.cursor = self.posToOffset(line, col);
        self.desired_col = null;
    }

    pub fn wordAtCursor(self: *const Buffer) []const u8 {
        if (self.selectionRange()) |r| {
            return self.data.items[r.start..r.end];
        }
        const bytes = self.data.items;
        if (bytes.len == 0) return "";
        var pos = @min(self.cursor, bytes.len - 1);
        if (!isWordByte(bytes[pos])) {
            if (pos > 0 and isWordByte(bytes[pos - 1])) {
                pos -= 1;
            } else {
                return "";
            }
        }
        var start = pos;
        var end = pos + 1;
        while (start > 0 and isWordByte(bytes[start - 1])) : (start -= 1) {}
        while (end < bytes.len and isWordByte(bytes[end])) : (end += 1) {}
        return bytes[start..end];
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

    pub fn replaceCurrentOrNext(self: *Buffer, query: []const u8, replacement: []const u8) !bool {
        if (query.len == 0) return false;
        if (self.selectionRange()) |r| {
            if (std.mem.eql(u8, self.data.items[r.start..r.end], query)) {
                try self.replaceRange(r.start, r.end, replacement);
                _ = self.findNext(query);
                return true;
            }
        }
        if (self.findNext(query)) {
            if (self.selectionRange()) |r| {
                try self.replaceRange(r.start, r.end, replacement);
                _ = self.findNext(query);
                return true;
            }
        }
        return false;
    }

    pub fn replaceAll(self: *Buffer, query: []const u8, replacement: []const u8) !usize {
        if (query.len == 0) return 0;
        self.beginGroup();
        defer self.endGroup();

        var count: usize = 0;
        var pos: usize = 0;
        while (std.mem.indexOfPos(u8, self.data.items, pos, query)) |idx| {
            try self.recordOp(.delete, idx, self.data.items[idx .. idx + query.len], self.cursor, idx, false);
            try self.applyDeleteRaw(idx, idx + query.len);
            if (replacement.len > 0) {
                try self.applyInsertRaw(idx, replacement);
                try self.recordOp(.insert, idx, replacement, idx, idx + replacement.len, false);
            }
            pos = idx + replacement.len;
            self.cursor = pos;
            count += 1;
        }
        self.anchor = null;
        self.desired_col = null;
        return count;
    }

    pub fn loadFromPath(self: *Buffer, io: std.Io, path: []const u8) !void {
        try self.loadFromPathWidth(io, path, 80);
    }

    pub fn loadFromPathWidth(self: *Buffer, io: std.Io, path: []const u8, pane_width: u16) !void {
        const cwd = std.Io.Dir.cwd();

        if (cwd.openDir(io, path, .{ .iterate = true })) |dir_val| {
            var dir = dir_val;
            defer dir.close(io);

            var entries = std.ArrayList([]u8).empty;
            defer {
                for (entries.items) |e| self.allocator.free(e);
                entries.deinit(self.allocator);
            }

            try entries.append(self.allocator, try self.allocator.dupe(u8, "../"));

            var it = dir.iterate();
            while (try it.next(io)) |entry| {
                const suffix: []const u8 = if (entry.kind == .directory) "/" else "";
                const item = try std.fmt.allocPrint(self.allocator, "{s}{s}", .{ entry.name, suffix });
                try entries.append(self.allocator, item);
            }

            if (entries.items.len > 1) {
                std.mem.sort([]u8, entries.items[1..], {}, struct {
                    fn lessThan(_: void, a: []u8, b: []u8) bool {
                        const a_dir = std.mem.endsWith(u8, a, "/");
                        const b_dir = std.mem.endsWith(u8, b, "/");
                        if (a_dir != b_dir) return a_dir;
                        return std.mem.order(u8, a, b) == .lt;
                    }
                }.lessThan);
            }

            const formatted = try formatDirColumns(self.allocator, entries.items, pane_width);
            defer self.allocator.free(formatted);

            try self.setTextRaw(formatted);
            self.is_dir = true;
            return;
        } else |_| {}

        self.is_dir = false;
        const file = cwd.openFile(io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => {
                try self.setTextRaw("");
                self.disk_mtime = null;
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
        self.disk_mtime = queryFileMtime(io, path);
    }

    pub fn changedOnDisk(self: *const Buffer, io: std.Io, path: []const u8) bool {
        const prev = self.disk_mtime orelse return false;
        const cur = queryFileMtime(io, path) orelse return false;
        return !prev.eql(cur);
    }

    pub fn saveToPath(self: *Buffer, io: std.Io, path: []const u8) !void {
        const cwd = std.Io.Dir.cwd();

        // If target is a symlink to an existing file, write to its resolved target
        // so atomic rename updates the target instead of replacing the symlink.
        var target_owned: ?[]u8 = null;
        defer if (target_owned) |t| self.allocator.free(t);
        const target_path: []const u8 = blk: {
            const path_z = try self.allocator.allocSentinel(u8, path.len, 0);
            defer self.allocator.free(path_z);
            @memcpy(path_z[0..path.len], path);
            var resolved_buf: [4096]u8 = undefined;
            if (realpath(path_z.ptr, &resolved_buf)) |res_ptr| {
                target_owned = try self.allocator.dupe(u8, std.mem.span(res_ptr));
                break :blk target_owned.?;
            }
            break :blk path;
        };

        // Preserve existing file mode if the file already exists
        const existing_mode: ?std.c.mode_t = blk: {
            const st = cwd.statFile(io, target_path, .{}) catch break :blk null;
            break :blk @intCast(@intFromEnum(st.permissions));
        };

        const pid = std.c.getpid();
        const slash = std.mem.lastIndexOfScalar(u8, target_path, '/');
        const parent_dir: []const u8 = if (slash) |s| (if (s == 0) "/" else target_path[0..s]) else ".";
        const tmp_path = if (slash) |s|
            try std.fmt.allocPrint(self.allocator, "{s}/.{s}.plain.tmp.{d}", .{
                if (s == 0) "" else target_path[0..s],
                target_path[s + 1 ..],
                pid,
            })
        else
            try std.fmt.allocPrint(self.allocator, ".{s}.plain.tmp.{d}", .{ target_path, pid });
        defer self.allocator.free(tmp_path);

        const tmp_z = try self.allocator.allocSentinel(u8, tmp_path.len, 0);
        defer self.allocator.free(tmp_z);
        @memcpy(tmp_z[0..tmp_path.len], tmp_path);

        const target_z = try self.allocator.allocSentinel(u8, target_path.len, 0);
        defer self.allocator.free(target_z);
        @memcpy(target_z[0..target_path.len], target_path);

        // Create temp file with 0600 (or 0666&~umask for brand-new files) to avoid
        // any TOCTOU window exposing restricted files like 0600 .env / ssh configs.
        _ = std.c.unlink(tmp_z.ptr);
        const create_mode: std.c.mode_t = if (existing_mode != null) 0o600 else 0o666;
        const fd = std.c.open(
            tmp_z.ptr,
            .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true },
            create_mode,
        );
        if (fd < 0) return error.OpenFailed;
        var closed = false;
        errdefer {
            if (!closed) _ = std.c.close(fd);
            _ = std.c.unlink(tmp_z.ptr);
        }

        if (existing_mode) |m| {
            _ = fchmod(fd, m & 0o7777);
        }

        var written: usize = 0;
        while (written < self.data.items.len) {
            const n = std.c.write(fd, self.data.items.ptr + written, self.data.items.len - written);
            if (n <= 0) return error.WriteFailed;
            written += @intCast(n);
        }

        if (fsync(fd) != 0) return error.FsyncFailed;
        _ = std.c.close(fd);
        closed = true;

        if (std.c.rename(tmp_z.ptr, target_z.ptr) != 0) {
            _ = std.c.unlink(tmp_z.ptr);
            return error.RenameFailed;
        }

        // Best-effort fsync of parent directory so the rename is durable
        const dir_z = self.allocator.allocSentinel(u8, parent_dir.len, 0) catch null;
        if (dir_z) |dz| {
            defer self.allocator.free(dz);
            @memcpy(dz[0..parent_dir.len], parent_dir);
            const dfd = std.c.open(dz.ptr, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, @as(std.c.mode_t, 0));
            if (dfd >= 0) {
                _ = fsync(dfd);
                _ = std.c.close(dfd);
            }
        }

        self.is_dir = false;
        self.markSaved();
        self.disk_mtime = queryFileMtime(io, target_path);
    }
};

fn formatDirColumns(allocator: std.mem.Allocator, entries: []const []u8, pane_width: u16) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    if (entries.len == 0) return out.toOwnedSlice(allocator);

    var max_w: usize = 0;
    for (entries) |name| {
        max_w = @max(max_w, utf8Count(name));
    }
    const col_w = max_w + 2;
    const avail: usize = @max(pane_width, 1);
    const num_cols: usize = @max(avail / col_w, 1);
    const num_rows: usize = (entries.len + num_cols - 1) / num_cols;

    var row: usize = 0;
    while (row < num_rows) : (row += 1) {
        var col: usize = 0;
        while (col < num_cols) : (col += 1) {
            const idx = col * num_rows + row;
            if (idx >= entries.len) continue;
            const name = entries[idx];
            try out.appendSlice(allocator, name);

            // Pad between columns (no trailing spaces on the last item of a row)
            const next_idx = (col + 1) * num_rows + row;
            if (col + 1 < num_cols and next_idx < entries.len) {
                const name_w = utf8Count(name);
                const pad = col_w -| name_w;
                var p: usize = 0;
                while (p < pad) : (p += 1) {
                    try out.append(allocator, ' ');
                }
            }
        }
        try out.append(allocator, '\n');
    }

    return out.toOwnedSlice(allocator);
}

fn queryFileMtime(io: std.Io, path: []const u8) ?Mtime {
    if (path.len == 0) return null;
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return null;
    return .{ .nanoseconds = st.mtime.nanoseconds };
}

fn isEmptyPair(open: u8, close: u8) bool {
    return (open == '(' and close == ')') or
        (open == '[' and close == ']') or
        (open == '{' and close == '}') or
        (open == '"' and close == '"') or
        (open == '\'' and close == '\'');
}

fn isBracket(ch: u8) bool {
    return switch (ch) {
        '(', ')', '[', ']', '{', '}' => true,
        else => false,
    };
}

fn bracketInfo(ch: u8) ?struct { match: u8, forward: bool } {
    return switch (ch) {
        '(' => .{ .match = ')', .forward = true },
        '[' => .{ .match = ']', .forward = true },
        '{' => .{ .match = '}', .forward = true },
        ')' => .{ .match = '(', .forward = false },
        ']' => .{ .match = '[', .forward = false },
        '}' => .{ .match = '{', .forward = false },
        else => null,
    };
}

pub fn utf8Count(s: []const u8) usize {
    var width: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        const end = @min(i + len, s.len);
        const cp = std.unicode.utf8Decode(s[i..end]) catch '?';
        width += if (cp == '\t') 4 else screen_mod.charWidth(cp);
        i = end;
    }
    return width;
}

pub fn utf8ColToByte(s: []const u8, target_col: usize) usize {
    var col: usize = 0;
    var i: usize = 0;
    while (i < s.len and col < target_col) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        const end = @min(i + len, s.len);
        const cp = std.unicode.utf8Decode(s[i..end]) catch '?';
        const w: usize = if (cp == '\t') 4 else screen_mod.charWidth(cp);
        if (col + w > target_col) break;
        col += w;
        i = end;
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

test "buffer grouped undo/redo coalesces typing by words" {
    var b = try Buffer.init(std.testing.allocator);
    defer b.deinit();

    for ("hello world") |ch| {
        try b.insertCodepoint(ch);
    }
    try std.testing.expectEqualStrings("hello world", b.data.items);

    try std.testing.expect(try b.undo());
    try std.testing.expectEqualStrings("hello ", b.data.items);

    try std.testing.expect(try b.undo());
    try std.testing.expectEqualStrings("", b.data.items);
    try std.testing.expect(!b.isDirty());

    try std.testing.expect(try b.redo());
    try std.testing.expectEqualStrings("hello ", b.data.items);
    try std.testing.expect(try b.redo());
    try std.testing.expectEqualStrings("hello world", b.data.items);
}

test "buffer block indent, outdent, duplicate, delete line, and replaceAll" {
    var b = try Buffer.init(std.testing.allocator);
    defer b.deinit();

    try b.setTextRaw("one\ntwo\nthree");
    b.anchor = 0;
    b.cursor = 7;
    try b.insertTab();
    try std.testing.expectEqualStrings("    one\n    two\nthree", b.data.items);

    try b.outdent();
    try std.testing.expectEqualStrings("one\ntwo\nthree", b.data.items);

    // Undo restores the indented block in one step
    try std.testing.expect(try b.undo());
    try std.testing.expectEqualStrings("    one\n    two\nthree", b.data.items);

    try b.setTextRaw("foo bar foo");
    const n = try b.replaceAll("foo", "baz");
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqualStrings("baz bar baz", b.data.items);
    try std.testing.expect(try b.undo());
    try std.testing.expectEqualStrings("foo bar foo", b.data.items);

    try b.setTextRaw("alpha\nbeta");
    b.cursor = 2;
    try b.duplicateLineOrSelection();
    try std.testing.expectEqualStrings("alpha\nalpha\nbeta", b.data.items);

    try b.deleteCurrentLines();
    try std.testing.expectEqualStrings("alpha\nbeta", b.data.items);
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

test "buffer matching brackets, moveLinesUp/Down, and wide char width" {
    var b = try Buffer.init(std.testing.allocator);
    defer b.deinit();

    try b.setTextRaw("fn main() { a[0] }");
    b.cursor = 10; // '{'
    const pair = b.matchingBracket().?;
    try std.testing.expectEqual(@as(usize, 10), pair.a);
    try std.testing.expectEqual(@as(usize, 17), pair.b);

    try b.setTextRaw("first\nsecond\nthird");
    b.cursor = 7; // on 'second'
    try std.testing.expect(try b.moveLinesUp());
    try std.testing.expectEqualStrings("second\nfirst\nthird", b.data.items);
    try std.testing.expect(try b.moveLinesDown());
    try std.testing.expectEqualStrings("first\nsecond\nthird", b.data.items);

    try std.testing.expectEqual(@as(usize, 4), utf8Count("a中b"));
    try std.testing.expectEqual(@as(usize, 4), utf8ColToByte("a中b", 3));
}

test "buffer auto-closing pairs and deleteWordBackward" {
    var b = try Buffer.init(std.testing.allocator);
    defer b.deinit();

    try b.insertCodepointAutoPair('(');
    try std.testing.expectEqualStrings("()", b.data.items);
    try std.testing.expectEqual(@as(usize, 1), b.cursor);

    // Backspace inside empty pair deletes both
    try b.backspace();
    try std.testing.expectEqualStrings("", b.data.items);

    // Wrap selection with brackets
    try b.setTextRaw("hello");
    b.anchor = 0;
    b.cursor = 5;
    try b.insertCodepointAutoPair('[');
    try std.testing.expectEqualStrings("[hello]", b.data.items);

    // Overtype closing bracket
    b.anchor = null;
    b.cursor = 6; // right before ']'
    try b.insertCodepointAutoPair(']');
    try std.testing.expectEqualStrings("[hello]", b.data.items);
    try std.testing.expectEqual(@as(usize, 7), b.cursor);

    // Ctrl+Backspace deletes whole word
    try b.setTextRaw("foo bar   ");
    b.cursor = b.data.items.len;
    try b.deleteWordBackward();
    try std.testing.expectEqualStrings("foo ", b.data.items);
    try b.deleteWordBackward();
    try std.testing.expectEqualStrings("", b.data.items);

    // Double / triple click selection helpers
    try b.setTextRaw("hello_world second\nline two");
    b.cursor = 4;
    b.selectWordAtCursor();
    try std.testing.expectEqualStrings("hello_world", b.selectedText());
    b.selectLineAtCursor();
    try std.testing.expectEqualStrings("hello_world second", b.selectedText());
}

test "buffer indent detection, toggleCommentLines, and incrementNumberAtCursor" {
    var b = try Buffer.init(std.testing.allocator);
    defer b.deinit();

    // Makefile always uses tabs
    try b.setTextRaw("all:\n\techo hi");
    b.detectIndent(.makefile);
    try std.testing.expect(b.use_tabs);
    b.cursor = 5;
    try b.insertTab();
    try std.testing.expectEqualStrings("all:\n\t\techo hi", b.data.items);

    // 2-space indent auto-detection
    try b.setTextRaw("fn a() {\n  return 1;\n}");
    b.detectIndent(.js);
    try std.testing.expect(!b.use_tabs);
    try std.testing.expectEqual(@as(u8, 2), b.indent_width);

    // Comment & uncomment block
    try b.setTextRaw("    one\n    two");
    b.anchor = 0;
    b.cursor = b.data.items.len;
    try std.testing.expect(try b.toggleCommentLines("//"));
    try std.testing.expectEqualStrings("    // one\n    // two", b.data.items);
    try std.testing.expect(try b.toggleCommentLines("//"));
    try std.testing.expectEqualStrings("    one\n    two", b.data.items);

    // Increment / decrement decimal, negative, and hex
    try b.setTextRaw("x = 41; y = -1; z = 0x1f;");
    b.cursor = 4;
    try std.testing.expect(try b.incrementNumberAtCursor(1));
    try std.testing.expectEqualStrings("x = 42; y = -1; z = 0x1f;", b.data.items);

    b.cursor = 13;
    try std.testing.expect(try b.incrementNumberAtCursor(-1));
    try std.testing.expectEqualStrings("x = 42; y = -2; z = 0x1f;", b.data.items);

    b.cursor = 21;
    try std.testing.expect(try b.incrementNumberAtCursor(1));
    try std.testing.expectEqualStrings("x = 42; y = -2; z = 0x20;", b.data.items);

    // Edge cases: -1 -> 0, 0x05 -> 0x06, 0x0f -> 0x10, 007 -> 008, UTF-8 text
    try b.setTextRaw("привет -1 0x05 0x0f 007");
    b.cursor = 0; // on Cyrillic 'п'
    try std.testing.expect(!try b.incrementNumberAtCursor(1));

    b.cursor = std.mem.indexOf(u8, b.data.items, "-1").?;
    try std.testing.expect(try b.incrementNumberAtCursor(1));
    try std.testing.expectEqualStrings("привет 0 0x05 0x0f 007", b.data.items);

    b.cursor = std.mem.indexOf(u8, b.data.items, "0x05").?;
    try std.testing.expect(try b.incrementNumberAtCursor(1));
    try std.testing.expectEqualStrings("привет 0 0x06 0x0f 007", b.data.items);

    b.cursor = std.mem.indexOf(u8, b.data.items, "0x0f").?;
    try std.testing.expect(try b.incrementNumberAtCursor(1));
    try std.testing.expectEqualStrings("привет 0 0x06 0x10 007", b.data.items);

    b.cursor = std.mem.indexOf(u8, b.data.items, "007").?;
    try std.testing.expect(try b.incrementNumberAtCursor(1));
    try std.testing.expectEqualStrings("привет 0 0x06 0x10 008", b.data.items);
}

test "formatDirColumns arranges entries into acme-style multi-column grid" {
    var items = [_][]u8{
        @constCast("../"),
        @constCast("src/"),
        @constCast("LICENSE"),
        @constCast("Makefile"),
        @constCast("README.md"),
        @constCast("main.zig"),
    };
    const grid = try formatDirColumns(std.testing.allocator, &items, 40);
    defer std.testing.allocator.free(grid);
    // max_w = 9 ("README.md"), col_w = 11, num_cols = 40/11 = 3, num_rows = 2
    try std.testing.expectEqualStrings(
        "../        LICENSE    README.md\n" ++
            "src/       Makefile   main.zig\n",
        grid,
    );
}
