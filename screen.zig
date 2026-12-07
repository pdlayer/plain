const std = @import("std");
const term = @import("term.zig");

pub const Color = enum(u8) {
    default,
    black,
    red,
    green,
    yellow,
    blue,
    magenta,
    cyan,
    white,
    bright_black,
    bright_red,
    bright_green,
    bright_yellow,
    bright_blue,
    bright_magenta,
    bright_cyan,
    bright_white,
};

pub const Style = struct {
    fg: Color = .default,
    bg: Color = .default,
    bold: bool = false,
    dim: bool = false,
    underline: bool = false,
    reverse: bool = false,

    pub fn eql(a: Style, b: Style) bool {
        return std.meta.eql(a, b);
    }
};

pub const Cell = struct {
    cp: u21 = ' ',
    style: Style = .{},
    width: u8 = 1, // 1 = normal, 2 = leading wide, 0 = trailing continuation

    pub fn eql(a: Cell, b: Cell) bool {
        return std.meta.eql(a, b);
    }
};

pub const Screen = struct {
    allocator: std.mem.Allocator,
    width: u16 = 0,
    height: u16 = 0,
    front: []Cell = &.{},
    back: []Cell = &.{},
    out: std.ArrayList(u8) = .empty,
    cursor_x: u16 = 0,
    cursor_y: u16 = 0,
    cursor_visible: bool = true,
    force_full: bool = true,

    pub fn init(allocator: std.mem.Allocator, width: u16, height: u16) !Screen {
        var s = Screen{ .allocator = allocator };
        try s.resize(width, height);
        return s;
    }

    pub fn deinit(self: *Screen) void {
        if (self.front.len > 0) self.allocator.free(self.front);
        if (self.back.len > 0) self.allocator.free(self.back);
        self.out.deinit(self.allocator);
    }

    pub fn resize(self: *Screen, width: u16, height: u16) !void {
        const w = @max(width, 1);
        const h = @max(height, 1);
        const count = @as(usize, w) * @as(usize, h);

        if (self.front.len > 0) self.allocator.free(self.front);
        if (self.back.len > 0) self.allocator.free(self.back);

        self.front = try self.allocator.alloc(Cell, count);
        self.back = try self.allocator.alloc(Cell, count);
        @memset(self.front, Cell{});
        @memset(self.back, Cell{});
        self.width = w;
        self.height = h;
        self.force_full = true;
    }

    pub fn clear(self: *Screen) void {
        @memset(self.back, Cell{});
    }

    pub fn putCell(self: *Screen, x: u16, y: u16, cp: u21, style: Style) void {
        if (x >= self.width or y >= self.height) return;
        const idx = @as(usize, y) * @as(usize, self.width) + @as(usize, x);
        self.back[idx] = .{ .cp = cp, .style = style, .width = 1 };
    }

    pub fn putWideCell(self: *Screen, x: u16, y: u16, cp: u21, width: u16, style: Style) void {
        if (x >= self.width or y >= self.height) return;
        const idx = @as(usize, y) * @as(usize, self.width) + @as(usize, x);
        if (width >= 2 and x + 1 < self.width) {
            self.back[idx] = .{ .cp = cp, .style = style, .width = 2 };
            self.back[idx + 1] = .{ .cp = ' ', .style = style, .width = 0 };
        } else if (width >= 2) {
            // Wide char doesn't fit on the last column: draw space instead of overflowing
            self.back[idx] = .{ .cp = ' ', .style = style, .width = 1 };
        } else {
            self.back[idx] = .{ .cp = cp, .style = style, .width = 1 };
        }
    }

    pub fn fillRect(self: *Screen, x: u16, y: u16, w: u16, h: u16, cp: u21, style: Style) void {
        var row: u16 = 0;
        while (row < h) : (row += 1) {
            const ry = y + row;
            if (ry >= self.height) break;
            var col: u16 = 0;
            while (col < w) : (col += 1) {
                const cx = x + col;
                if (cx >= self.width) break;
                self.putCell(cx, ry, cp, style);
            }
        }
    }

    pub fn drawText(self: *Screen, x: u16, y: u16, max_w: u16, text: []const u8, style: Style) u16 {
        if (y >= self.height or max_w == 0) return 0;
        var col: u16 = 0;
        var i: usize = 0;
        while (i < text.len and col < max_w) {
            const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
            const end = @min(i + len, text.len);
            const cp = std.unicode.utf8Decode(text[i..end]) catch '?';
            const display_cp: u21 = if (cp < 0x20 or cp == 0x7f) ' ' else cp;
            const w = charWidth(display_cp);
            if (w == 0) {
                i = end;
                continue;
            }
            if (col + w > max_w) break;
            self.putWideCell(x + col, y, display_cp, w, style);
            col += w;
            i = end;
        }
        return col;
    }

    pub fn setCursor(self: *Screen, x: u16, y: u16, visible: bool) void {
        self.cursor_x = @min(x, if (self.width > 0) self.width - 1 else 0);
        self.cursor_y = @min(y, if (self.height > 0) self.height - 1 else 0);
        self.cursor_visible = visible;
    }

    pub fn flush(self: *Screen) !void {
        self.out.clearRetainingCapacity();

        // Hide cursor during redraw to prevent flicker
        try self.out.appendSlice(self.allocator, "\x1b[?25l");

        var cur_style: ?Style = null;
        var last_x: ?u16 = null;
        var last_y: ?u16 = null;

        var y: u16 = 0;
        while (y < self.height) : (y += 1) {
            var x: u16 = 0;
            while (x < self.width) : (x += 1) {
                const idx = @as(usize, y) * @as(usize, self.width) + @as(usize, x);
                const cell = self.back[idx];
                if (!self.force_full and cell.eql(self.front[idx])) continue;
                self.front[idx] = cell;

                // Continuation cell of a 2-column wide character is already covered by the leading glyph
                if (cell.width == 0) continue;

                if (last_y == null or last_y.? != y or last_x == null or last_x.? != x) {
                    var pos_buf: [32]u8 = undefined;
                    const pos_seq = std.fmt.bufPrint(&pos_buf, "\x1b[{d};{d}H", .{ y + 1, x + 1 }) catch unreachable;
                    try self.out.appendSlice(self.allocator, pos_seq);
                }

                if (cur_style == null or !cur_style.?.eql(cell.style)) {
                    try appendStyle(self.allocator, &self.out, cell.style);
                    cur_style = cell.style;
                }

                var utf8_buf: [4]u8 = undefined;
                const cp = if (cell.cp < 0x20 or cell.cp == 0x7f) @as(u21, ' ') else cell.cp;
                const n = std.unicode.utf8Encode(cp, &utf8_buf) catch blk: {
                    utf8_buf[0] = '?';
                    break :blk @as(usize, 1);
                };
                try self.out.appendSlice(self.allocator, utf8_buf[0..n]);

                last_x = x + cell.width;
                last_y = y;
            }
        }

        self.force_full = false;
        try self.out.appendSlice(self.allocator, "\x1b[0m");

        if (self.cursor_visible) {
            var pos_buf: [32]u8 = undefined;
            const pos_seq = std.fmt.bufPrint(&pos_buf, "\x1b[{d};{d}H\x1b[?25h", .{
                self.cursor_y + 1,
                self.cursor_x + 1,
            }) catch unreachable;
            try self.out.appendSlice(self.allocator, pos_seq);
        }

        try term.writeStdout(self.out.items);
    }
};

pub fn charWidth(cp: u21) u16 {
    return switch (cp) {
        0...0x1f,
        0x7f...0x9f,
        0x0300...0x036f,
        0x1ab0...0x1aff,
        0x1dc0...0x1dff,
        0x200b...0x200d,
        0x20d0...0x20ff,
        0xfe00...0xfe0f,
        0xfe20...0xfe2f,
        0xfeff,
        => 0,
        0x1100...0x115f,
        0x2329,
        0x232a,
        0x2e80...0x303e,
        0x3040...0x33ff,
        0x3400...0x4dbf,
        0x4e00...0xa4cf,
        0xac00...0xd7a3,
        0xf900...0xfaff,
        0xfe10...0xfe19,
        0xfe30...0xfe6f,
        0xff00...0xff60,
        0xffe0...0xffe6,
        0x1f300...0x1faff,
        0x20000...0x3fffd,
        => 2,
        else => 1,
    };
}

fn appendStyle(allocator: std.mem.Allocator, out: *std.ArrayList(u8), style: Style) !void {
    try out.appendSlice(allocator, "\x1b[0");
    if (style.bold) try out.appendSlice(allocator, ";1");
    if (style.dim) try out.appendSlice(allocator, ";2");
    if (style.underline) try out.appendSlice(allocator, ";4");
    if (style.reverse) try out.appendSlice(allocator, ";7");

    if (fgCode(style.fg)) |code| {
        var buf: [8]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, ";{d}", .{code}) catch unreachable;
        try out.appendSlice(allocator, s);
    }
    if (bgCode(style.bg)) |code| {
        var buf: [8]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, ";{d}", .{code}) catch unreachable;
        try out.appendSlice(allocator, s);
    }
    try out.append(allocator, 'm');
}

fn fgCode(c: Color) ?u8 {
    return switch (c) {
        .default => null,
        .black => 30,
        .red => 31,
        .green => 32,
        .yellow => 33,
        .blue => 34,
        .magenta => 35,
        .cyan => 36,
        .white => 37,
        .bright_black => 90,
        .bright_red => 91,
        .bright_green => 92,
        .bright_yellow => 93,
        .bright_blue => 94,
        .bright_magenta => 95,
        .bright_cyan => 96,
        .bright_white => 97,
    };
}

fn bgCode(c: Color) ?u8 {
    return if (fgCode(c)) |code| code + 10 else null;
}
