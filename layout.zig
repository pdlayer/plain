const std = @import("std");
const Buffer = @import("buffer.zig").Buffer;

pub const Rect = struct {
    x: u16 = 0,
    y: u16 = 0,
    w: u16 = 0,
    h: u16 = 0,

    pub fn contains(self: Rect, px: u16, py: u16) bool {
        return px >= self.x and px < self.x + self.w and py >= self.y and py < self.y + self.h;
    }
};

pub const PaneButton = enum {
    new,
    zerox,
    copy,
    cut,
    paste,
    save,
    close,
};

pub const GlobalButton = enum {
    new_pane,
    new_col,
    lines,
    save_all,
    exit,
};

pub const ButtonBox = struct {
    x: u16,
    w: u16,
    label: []const u8,
};

pub const SharedBuffer = struct {
    allocator: std.mem.Allocator,
    buf: Buffer,
    ref_count: usize = 1,

    pub fn create(allocator: std.mem.Allocator) !*SharedBuffer {
        const sb = try allocator.create(SharedBuffer);
        errdefer allocator.destroy(sb);
        sb.* = .{
            .allocator = allocator,
            .buf = try Buffer.init(allocator),
            .ref_count = 1,
        };
        return sb;
    }

    pub fn retain(self: *SharedBuffer) void {
        self.ref_count += 1;
    }

    pub fn release(self: *SharedBuffer) void {
        self.ref_count -= 1;
        if (self.ref_count == 0) {
            self.buf.deinit();
            self.allocator.destroy(self);
        }
    }
};

pub const Pane = struct {
    allocator: std.mem.Allocator,
    tag: Buffer,
    shared: *SharedBuffer,
    body: *Buffer,
    saved_cursor: usize = 0,
    scroll_y: usize = 0,
    scroll_x: usize = 0,
    tag_scroll_x: usize = 0,
    weight: u32 = 100,
    warn_unsaved: bool = false,
    warn_external: bool = false,
    external_notified: bool = false,
    warn_reload: bool = false,
    recovery_seq: u64 = 0,
    recovery_written: bool = false,
    recovery_path: ?[]u8 = null,
    rect: Rect = .{},
    tag_rect: Rect = .{},
    body_rect: Rect = .{},
    tag_text_end_x: u16 = 0,

    pub fn create(allocator: std.mem.Allocator, initial_tag: []const u8) !*Pane {
        const sb = try SharedBuffer.create(allocator);
        errdefer sb.release();
        return createWithShared(allocator, initial_tag, sb);
    }

    pub fn createZerox(allocator: std.mem.Allocator, src: *Pane) !*Pane {
        src.shared.retain();
        errdefer src.shared.release();
        const clone = try createWithShared(allocator, src.tag.data.items, src.shared);
        clone.scroll_y = src.scroll_y;
        clone.scroll_x = src.scroll_x;
        clone.saved_cursor = src.body.cursor;
        return clone;
    }

    fn createWithShared(allocator: std.mem.Allocator, initial_tag: []const u8, sb: *SharedBuffer) !*Pane {
        const p = try allocator.create(Pane);
        errdefer allocator.destroy(p);
        var tag = try Buffer.init(allocator);
        errdefer tag.deinit();
        try tag.setTextRaw(initial_tag);
        tag.cursor = tag.data.items.len;

        p.* = .{
            .allocator = allocator,
            .tag = tag,
            .shared = sb,
            .body = &sb.buf,
        };
        return p;
    }

    pub fn destroy(self: *Pane) void {
        if (self.recovery_path) |rp| self.allocator.free(rp);
        self.tag.deinit();
        self.shared.release();
        self.allocator.destroy(self);
    }

    pub fn setRecoveryPath(self: *Pane, path: []const u8) void {
        if (self.recovery_path) |rp| {
            if (std.mem.eql(u8, rp, path)) return;
            self.allocator.free(rp);
            self.recovery_path = null;
        }
        self.recovery_path = self.allocator.dupe(u8, path) catch null;
    }

    pub fn clearRecoveryPath(self: *Pane) void {
        if (self.recovery_path) |rp| {
            self.allocator.free(rp);
            self.recovery_path = null;
        }
        self.recovery_written = false;
    }

    /// First whitespace-delimited token in the editable tag is treated as the file path.
    pub fn filePath(self: *const Pane) []const u8 {
        const trimmed = std.mem.trimStart(u8, self.tag.data.items, " \t");
        if (trimmed.len == 0) return "";
        if (std.mem.indexOfAny(u8, trimmed, " \t\n")) |idx| {
            return trimmed[0..idx];
        }
        return trimmed;
    }

    /// Any text after the first token in the tag can be run directly as a shell command.
    /// If the tag itself starts with a built-in command or '|', '<', '>', returns the whole tag.
    pub fn tagCommand(self: *const Pane) []const u8 {
        const trimmed = std.mem.trim(u8, self.tag.data.items, " \t\r\n");
        if (trimmed.len == 0) return "";
        if (trimmed[0] == '|' or trimmed[0] == '<' or trimmed[0] == '>') return trimmed;
        if (std.ascii.eqlIgnoreCase(trimmed, "diff") or
            std.ascii.eqlIgnoreCase(trimmed, "zerox") or
            std.ascii.eqlIgnoreCase(trimmed, "dump") or
            std.ascii.eqlIgnoreCase(trimmed, "load") or
            std.ascii.eqlIgnoreCase(trimmed, "watch") or
            std.ascii.startsWithIgnoreCase(trimmed, "watch ") or
            std.ascii.startsWithIgnoreCase(trimmed, "dump ") or
            std.ascii.startsWithIgnoreCase(trimmed, "load "))
        {
            return trimmed;
        }
        if (std.mem.indexOfAny(u8, trimmed, " \t")) |idx| {
            return std.mem.trim(u8, trimmed[idx + 1 ..], " \t\r\n");
        }
        return "";
    }

    pub fn ensureCursorVisible(self: *Pane, show_lines: bool) void {
        const vis_h: usize = self.body_rect.h;
        const gutter: usize = if (show_lines) self.gutterWidth() else 0;
        const vis_w: usize = if (self.body_rect.w > gutter) self.body_rect.w - gutter else 1;
        if (vis_h == 0) return;

        const pos = self.body.offsetToPos(self.body.cursor);
        if (pos.line < self.scroll_y) {
            self.scroll_y = pos.line;
        } else if (pos.line >= self.scroll_y + vis_h) {
            self.scroll_y = pos.line - vis_h + 1;
        }

        if (pos.col < self.scroll_x) {
            self.scroll_x = pos.col;
        } else if (pos.col >= self.scroll_x + vis_w) {
            self.scroll_x = pos.col - vis_w + 1;
        }
    }

    pub fn gutterWidth(self: *const Pane) u16 {
        var n = self.body.lineCount();
        var digits: u16 = 1;
        while (n >= 10) : (n /= 10) {
            digits += 1;
        }
        return @max(digits, 3) + 2; // e.g. " 12 │"
    }
};

pub const Column = struct {
    panes: std.ArrayList(*Pane) = .empty,
    weight: u32 = 100,
    rect: Rect = .{},

    pub fn deinit(self: *Column, allocator: std.mem.Allocator) void {
        for (self.panes.items) |p| p.destroy();
        self.panes.deinit(allocator);
    }
};

pub const Layout = struct {
    allocator: std.mem.Allocator,
    columns: std.ArrayList(Column) = .empty,
    active_col: usize = 0,
    active_pane: usize = 0,

    pub fn init(allocator: std.mem.Allocator) Layout {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Layout) void {
        for (self.columns.items) |*col| col.deinit(self.allocator);
        self.columns.deinit(self.allocator);
    }

    pub fn addColumn(self: *Layout, initial_tag: []const u8) !*Pane {
        var col = Column{};
        errdefer col.deinit(self.allocator);
        const pane = try Pane.create(self.allocator, initial_tag);
        try col.panes.append(self.allocator, pane);
        try self.columns.append(self.allocator, col);
        self.active_col = self.columns.items.len - 1;
        self.active_pane = 0;
        return pane;
    }

    pub fn addPaneToColumn(self: *Layout, col_idx: usize, initial_tag: []const u8) !*Pane {
        if (col_idx >= self.columns.items.len) {
            return self.addColumn(initial_tag);
        }
        const pane = try Pane.create(self.allocator, initial_tag);
        try self.columns.items[col_idx].panes.append(self.allocator, pane);
        self.active_col = col_idx;
        self.active_pane = self.columns.items[col_idx].panes.items.len - 1;
        return pane;
    }

    pub fn addZeroxToColumn(self: *Layout, col_idx: usize, src: *Pane) !*Pane {
        const target_col = if (col_idx < self.columns.items.len) col_idx else 0;
        const clone = try Pane.createZerox(self.allocator, src);
        try self.columns.items[target_col].panes.append(self.allocator, clone);
        self.active_col = target_col;
        self.active_pane = self.columns.items[target_col].panes.items.len - 1;
        return clone;
    }

    pub fn activePane(self: *Layout) ?*Pane {
        if (self.active_col >= self.columns.items.len) return null;
        const col = &self.columns.items[self.active_col];
        if (self.active_pane >= col.panes.items.len) return null;
        return col.panes.items[self.active_pane];
    }

    pub fn closePane(self: *Layout, col_idx: usize, pane_idx: usize) bool {
        if (col_idx >= self.columns.items.len) return false;
        const col = &self.columns.items[col_idx];
        if (pane_idx >= col.panes.items.len) return false;

        const pane = col.panes.orderedRemove(pane_idx);
        pane.destroy();

        if (col.panes.items.len == 0) {
            var removed = self.columns.orderedRemove(col_idx);
            removed.deinit(self.allocator);
        }

        if (self.columns.items.len == 0) {
            self.active_col = 0;
            self.active_pane = 0;
            return true;
        }

        if (self.active_col >= self.columns.items.len) {
            self.active_col = self.columns.items.len - 1;
        }
        const cur_col = &self.columns.items[self.active_col];
        if (self.active_pane >= cur_col.panes.items.len) {
            self.active_pane = cur_col.panes.items.len - 1;
        }
        return true;
    }

    pub fn moveActivePaneColumn(self: *Layout, delta: i8) !bool {
        if (self.active_col >= self.columns.items.len) return false;
        const src_col = &self.columns.items[self.active_col];
        if (self.active_pane >= src_col.panes.items.len) return false;

        if (delta < 0) {
            if (self.active_col == 0) {
                if (src_col.panes.items.len <= 1) return false;
                // Pop into a new leftmost column
                const pane = src_col.panes.orderedRemove(self.active_pane);
                var new_col = Column{};
                try new_col.panes.append(self.allocator, pane);
                try self.columns.insert(self.allocator, 0, new_col);
                self.active_col = 0;
                self.active_pane = 0;
                return true;
            }
            const pane = src_col.panes.orderedRemove(self.active_pane);
            const target_col = self.active_col - 1;
            try self.columns.items[target_col].panes.append(self.allocator, pane);
            if (self.columns.items[self.active_col].panes.items.len == 0) {
                var removed = self.columns.orderedRemove(self.active_col);
                removed.deinit(self.allocator);
            }
            self.active_col = target_col;
            self.active_pane = self.columns.items[target_col].panes.items.len - 1;
            return true;
        } else {
            if (self.active_col + 1 >= self.columns.items.len) {
                if (src_col.panes.items.len <= 1) return false;
                const pane = src_col.panes.orderedRemove(self.active_pane);
                var new_col = Column{};
                try new_col.panes.append(self.allocator, pane);
                try self.columns.append(self.allocator, new_col);
                self.active_col = self.columns.items.len - 1;
                self.active_pane = 0;
                return true;
            }
            const pane = src_col.panes.orderedRemove(self.active_pane);
            var target_col = self.active_col + 1;
            try self.columns.items[target_col].panes.append(self.allocator, pane);
            if (self.columns.items[self.active_col].panes.items.len == 0) {
                var removed = self.columns.orderedRemove(self.active_col);
                removed.deinit(self.allocator);
                target_col -= 1;
            }
            self.active_col = target_col;
            self.active_pane = self.columns.items[target_col].panes.items.len - 1;
            return true;
        }
    }

    pub fn hasDirtyPanes(self: *const Layout) bool {
        for (self.columns.items) |col| {
            for (col.panes.items) |pane| {
                if (pane.body.isDirty()) return true;
            }
        }
        return false;
    }

    pub fn findPaneByPath(self: *Layout, path: []const u8) ?struct { col: usize, pane: usize } {
        if (path.len == 0) return null;
        for (self.columns.items, 0..) |col, ci| {
            for (col.panes.items, 0..) |pane, pi| {
                if (std.mem.eql(u8, pane.filePath(), path)) {
                    return .{ .col = ci, .pane = pi };
                }
            }
        }
        return null;
    }

    pub fn compute(self: *Layout, screen_w: u16, screen_h: u16, has_bottom_bar: bool) void {
        const top_y: u16 = 1; // row 0 is global bar
        const bottom_reserved: u16 = if (has_bottom_bar) 1 else 0;
        if (screen_h <= top_y + bottom_reserved or self.columns.items.len == 0) return;

        const avail_h: u16 = screen_h - top_y - bottom_reserved;
        const n_cols = self.columns.items.len;
        const sep_count: u16 = if (n_cols > 1) @intCast(n_cols - 1) else 0;
        const avail_w: u16 = if (screen_w > sep_count) screen_w - sep_count else 1;

        var total_col_w: u64 = 0;
        for (self.columns.items) |col| total_col_w += @max(col.weight, 1);

        var cur_x: u16 = 0;
        for (self.columns.items, 0..) |*col, ci| {
            const w: u16 = if (ci + 1 == n_cols)
                (if (screen_w > cur_x) screen_w - cur_x else 1)
            else
                @max(@as(u16, @intCast((@as(u64, avail_w) * @max(col.weight, 1)) / total_col_w)), 6);

            col.rect = .{ .x = cur_x, .y = top_y, .w = w, .h = avail_h };
            cur_x = @min(screen_w, cur_x + w + 1);

            const n_panes = col.panes.items.len;
            if (n_panes == 0) continue;

            var total_pane_w: u64 = 0;
            for (col.panes.items) |p| total_pane_w += @max(p.weight, 1);

            var cur_y: u16 = top_y;
            const bottom_y = top_y + avail_h;
            for (col.panes.items, 0..) |pane, pi| {
                const h: u16 = if (pi + 1 == n_panes)
                    (if (bottom_y > cur_y) bottom_y - cur_y else 1)
                else
                    @max(@as(u16, @intCast((@as(u64, avail_h) * @max(pane.weight, 1)) / total_pane_w)), 2);

                pane.rect = .{ .x = col.rect.x, .y = cur_y, .w = col.rect.w, .h = h };
                pane.tag_rect = .{ .x = col.rect.x, .y = cur_y, .w = col.rect.w, .h = 1 };
                pane.body_rect = .{
                    .x = col.rect.x,
                    .y = cur_y + 1,
                    .w = col.rect.w,
                    .h = if (h > 1) h - 1 else 0,
                };
                cur_y = @min(bottom_y, cur_y + h);
            }
        }
    }

    pub fn columnSeparatorAt(self: *const Layout, x: u16, y: u16) ?usize {
        if (y == 0) return null;
        if (self.columns.items.len < 2) return null;
        for (self.columns.items[0 .. self.columns.items.len - 1], 0..) |col, ci| {
            if (x == col.rect.x + col.rect.w) return ci;
        }
        return null;
    }

    pub fn resizeColumnSeparator(self: *Layout, sep_idx: usize, new_x: u16) void {
        if (sep_idx + 1 >= self.columns.items.len) return;
        const left = &self.columns.items[sep_idx];
        const right = &self.columns.items[sep_idx + 1];
        const total_px = left.rect.w + right.rect.w;
        if (total_px < 12) return;

        const min_x = left.rect.x + 6;
        const max_x = left.rect.x + total_px - 6;
        const clamped_x = std.math.clamp(new_x, min_x, max_x);
        const new_left_px: u32 = clamped_x - left.rect.x;

        const total_weight = left.weight + right.weight;
        left.weight = @max((total_weight * new_left_px) / total_px, 10);
        right.weight = @max(total_weight - left.weight, 10);
    }

    pub fn resizePaneVertical(self: *Layout, col_idx: usize, pane_idx: usize, new_y: u16) void {
        if (col_idx >= self.columns.items.len or pane_idx == 0) return;
        const col = &self.columns.items[col_idx];
        if (pane_idx >= col.panes.items.len) return;

        const above = col.panes.items[pane_idx - 1];
        const below = col.panes.items[pane_idx];
        const total_px = above.rect.h + below.rect.h;
        if (total_px < 6) return;

        const min_y = above.rect.y + 3;
        const max_y = above.rect.y + total_px - 3;
        const clamped_y = std.math.clamp(new_y, min_y, max_y);
        const new_above_px: u32 = clamped_y - above.rect.y;

        const total_weight = above.weight + below.weight;
        above.weight = @max((total_weight * new_above_px) / total_px, 10);
        below.weight = @max(total_weight - above.weight, 10);
    }
};

test "layout computes columns and panes cleanly" {
    var layout = Layout.init(std.testing.allocator);
    defer layout.deinit();

    _ = try layout.addColumn("a.zig");
    _ = try layout.addPaneToColumn(0, "b.zig");
    _ = try layout.addColumn("c.zig");

    layout.compute(81, 25, false);
    try std.testing.expectEqual(@as(usize, 2), layout.columns.items.len);
    try std.testing.expectEqual(@as(u16, 40), layout.columns.items[0].rect.w);
    try std.testing.expectEqual(@as(u16, 40), layout.columns.items[1].rect.w);
    try std.testing.expectEqual(@as(?usize, 0), layout.columnSeparatorAt(40, 5));

    layout.active_col = 0;
    layout.active_pane = 1;
    try std.testing.expect(try layout.moveActivePaneColumn(1));
    try std.testing.expectEqual(@as(usize, 1), layout.columns.items[0].panes.items.len);
    try std.testing.expectEqual(@as(usize, 2), layout.columns.items[1].panes.items.len);

    // Zerox shares the same underlying buffer across panes
    const orig = layout.activePane().?;
    try orig.body.insertText("shared text");
    const clone = try layout.addZeroxToColumn(layout.active_col, orig);
    try std.testing.expectEqual(@as(usize, 2), orig.shared.ref_count);
    try std.testing.expectEqualStrings("shared text", clone.body.data.items);
    try clone.body.insertText("!");
    try std.testing.expectEqualStrings("shared text!", orig.body.data.items);
}
