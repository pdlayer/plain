const std = @import("std");
const posix = std.posix;

pub const Modifiers = packed struct {
    shift: bool = false,
    alt: bool = false,
    ctrl: bool = false,
};

pub const Key = union(enum) {
    char: u21,
    enter,
    tab,
    backspace,
    delete,
    escape,
    up,
    down,
    left,
    right,
    home,
    end,
    page_up,
    page_down,
    f: u8,
};

pub const KeyEvent = struct {
    key: Key,
    mods: Modifiers = .{},
};

pub const MouseButton = enum {
    left,
    middle,
    right,
    none,
};

pub const MouseKind = enum {
    press,
    release,
    drag,
    scroll_up,
    scroll_down,
};

pub const MouseEvent = struct {
    kind: MouseKind,
    button: MouseButton,
    x: u16,
    y: u16,
    mods: Modifiers = .{},
};

pub const Size = struct {
    cols: u16,
    rows: u16,
};

pub const Event = union(enum) {
    key: KeyEvent,
    mouse: MouseEvent,
    paste: []const u8,
    resize: Size,
    terminate,
    none,
};

var winch_flag = std.atomic.Value(bool).init(false);
var term_flag = std.atomic.Value(bool).init(false);

fn handleSigwinch(_: std.c.SIG) callconv(.c) void {
    winch_flag.store(true, .release);
}

fn handleSigterm(_: std.c.SIG) callconv(.c) void {
    term_flag.store(true, .release);
}

pub const Terminal = struct {
    allocator: std.mem.Allocator,
    tty_fd: posix.fd_t,
    owns_tty_fd: bool = false,
    orig_termios: posix.termios,
    raw_enabled: bool = false,
    size: Size = .{ .cols = 80, .rows = 24 },
    in_buf: std.ArrayList(u8) = .empty,
    paste_buf: std.ArrayList(u8) = .empty,
    in_paste: bool = false,

    pub fn init(allocator: std.mem.Allocator) !Terminal {
        var fd: posix.fd_t = posix.STDIN_FILENO;
        var owns_fd = false;
        if (std.c.isatty(fd) == 0) {
            const opened = std.c.open("/dev/tty", .{ .ACCMODE = .RDWR }, @as(std.c.mode_t, 0));
            if (opened < 0) return error.NotATerminal;
            fd = opened;
            owns_fd = true;
        }
        errdefer if (owns_fd) {
            _ = std.c.close(fd);
        };
        const orig = try posix.tcgetattr(fd);

        var term = Terminal{
            .allocator = allocator,
            .tty_fd = fd,
            .owns_tty_fd = owns_fd,
            .orig_termios = orig,
        };
        try term.enableRawMode();
        term.installSigwinch();
        term.size = term.querySize();
        try term.enterUi();
        return term;
    }

    pub fn deinit(self: *Terminal) void {
        self.leaveUi();
        if (self.raw_enabled) {
            posix.tcsetattr(self.tty_fd, .FLUSH, self.orig_termios) catch {};
            self.raw_enabled = false;
        }
        if (self.owns_tty_fd) {
            _ = std.c.close(self.tty_fd);
            self.owns_tty_fd = false;
        }
        self.in_buf.deinit(self.allocator);
        self.paste_buf.deinit(self.allocator);
    }

    fn enableRawMode(self: *Terminal) !void {
        var raw = self.orig_termios;
        raw.iflag.BRKINT = false;
        raw.iflag.ICRNL = false;
        raw.iflag.INPCK = false;
        raw.iflag.ISTRIP = false;
        raw.iflag.IXON = false;

        raw.oflag.OPOST = false;

        raw.cflag.CSIZE = .CS8;

        raw.lflag.ECHO = false;
        raw.lflag.ICANON = false;
        raw.lflag.IEXTEN = false;
        raw.lflag.ISIG = false;

        raw.cc[@intFromEnum(posix.V.MIN)] = 0;
        raw.cc[@intFromEnum(posix.V.TIME)] = 0;

        try posix.tcsetattr(self.tty_fd, .FLUSH, raw);
        self.raw_enabled = true;
    }

    fn installSigwinch(self: *Terminal) void {
        _ = self;
        var sa = std.mem.zeroes(posix.Sigaction);
        sa.handler = .{ .handler = handleSigwinch };
        posix.sigaction(posix.SIG.WINCH, &sa, null);

        var sa_term = std.mem.zeroes(posix.Sigaction);
        sa_term.handler = .{ .handler = handleSigterm };
        posix.sigaction(posix.SIG.TERM, &sa_term, null);
        posix.sigaction(posix.SIG.HUP, &sa_term, null);
    }

    fn enterUi(self: *Terminal) !void {
        _ = self;
        // Alternate screen, SGR mouse + drag tracking, bracketed paste, Kitty keyboard (disambiguate + alternate/base keys)
        try writeStdout("\x1b[?1049h\x1b[?1000h\x1b[?1002h\x1b[?1006h\x1b[?2004h\x1b[>5u\x1b[2J\x1b[H");
    }

    fn leaveUi(self: *Terminal) void {
        _ = self;
        writeStdout("\x1b[<1u\x1b[?2004l\x1b[?1006l\x1b[?1002l\x1b[?1000l\x1b[?25h\x1b[0m\x1b[?1049l") catch {};
    }

    pub fn querySize(self: *Terminal) Size {
        var ws: posix.winsize = .{ .row = 24, .col = 80, .xpixel = 0, .ypixel = 0 };
        const rc = std.c.ioctl(self.tty_fd, posix.T.IOCGWINSZ, @intFromPtr(&ws));
        if (rc == 0 and ws.col > 0 and ws.row > 0) {
            return .{ .cols = ws.col, .rows = ws.row };
        }
        return self.size;
    }

    pub fn pollEvent(self: *Terminal, timeout_ms: i32) !Event {
        if (term_flag.swap(false, .acq_rel)) {
            return .terminate;
        }
        if (winch_flag.swap(false, .acq_rel)) {
            self.size = self.querySize();
            return .{ .resize = self.size };
        }

        if (self.tryParseBuffered(false)) |ev| {
            return ev;
        }

        var pfds = [_]posix.pollfd{.{
            .fd = self.tty_fd,
            .events = posix.POLL.IN,
            .revents = 0,
        }};

        const wait_ms: i32 = if (self.in_buf.items.len > 0) 25 else timeout_ms;
        const ready = posix.poll(&pfds, wait_ms) catch {
            if (term_flag.swap(false, .acq_rel)) return .terminate;
            if (winch_flag.swap(false, .acq_rel)) {
                self.size = self.querySize();
                return .{ .resize = self.size };
            }
            return .none;
        };

        if (term_flag.swap(false, .acq_rel)) return .terminate;
        if (winch_flag.swap(false, .acq_rel)) {
            self.size = self.querySize();
            return .{ .resize = self.size };
        }

        if (ready > 0 and (pfds[0].revents & posix.POLL.IN) != 0) {
            var tmp: [4096]u8 = undefined;
            const n = std.c.read(self.tty_fd, &tmp, tmp.len);
            if (n > 0) {
                try self.in_buf.appendSlice(self.allocator, tmp[0..@intCast(n)]);
            }
        }

        const flush_incomplete = (ready == 0 and self.in_buf.items.len > 0);
        if (self.tryParseBuffered(flush_incomplete)) |ev| {
            return ev;
        }
        return .none;
    }

    fn consume(self: *Terminal, n: usize) void {
        const remain = self.in_buf.items.len - n;
        if (remain > 0) {
            std.mem.copyForwards(u8, self.in_buf.items[0..remain], self.in_buf.items[n..]);
        }
        self.in_buf.items.len = remain;
    }

    fn tryParseBuffered(self: *Terminal, flush_esc: bool) ?Event {
        if (self.in_paste) {
            const end_seq = "\x1b[201~";
            if (std.mem.indexOf(u8, self.in_buf.items, end_seq)) |idx| {
                self.paste_buf.appendSlice(self.allocator, self.in_buf.items[0..idx]) catch return null;
                self.consume(idx + end_seq.len);
                self.in_paste = false;
                return .{ .paste = self.paste_buf.items };
            }
            // Keep up to 5 trailing bytes in case end_seq is split across reads
            if (self.in_buf.items.len > end_seq.len) {
                const safe = self.in_buf.items.len - (end_seq.len - 1);
                self.paste_buf.appendSlice(self.allocator, self.in_buf.items[0..safe]) catch return null;
                self.consume(safe);
            }
            return null;
        }

        const buf = self.in_buf.items;
        if (buf.len == 0) return null;

        const b0 = buf[0];

        if (b0 == 0x1b) {
            if (buf.len == 1) {
                if (flush_esc) {
                    self.consume(1);
                    return .{ .key = .{ .key = .escape } };
                }
                return null;
            }
            if (buf[1] == '[') {
                // Bracketed paste start
                const paste_start = "\x1b[200~";
                if (buf.len >= paste_start.len and std.mem.eql(u8, buf[0..paste_start.len], paste_start)) {
                    self.consume(paste_start.len);
                    self.paste_buf.clearRetainingCapacity();
                    self.in_paste = true;
                    return self.tryParseBuffered(flush_esc);
                }
                if (buf.len < paste_start.len and std.mem.startsWith(u8, paste_start, buf)) {
                    if (!flush_esc) return null;
                }
                return self.parseCsi(flush_esc);
            }
            if (buf[1] == 'O') {
                if (buf.len < 3) {
                    if (!flush_esc) return null;
                    self.consume(1);
                    return .{ .key = .{ .key = .escape } };
                }
                const key: Key = switch (buf[2]) {
                    'H' => .home,
                    'F' => .end,
                    'P' => .{ .f = 1 },
                    'Q' => .{ .f = 2 },
                    'R' => .{ .f = 3 },
                    'S' => .{ .f = 4 },
                    'A' => .up,
                    'B' => .down,
                    'C' => .right,
                    'D' => .left,
                    else => {
                        self.consume(3);
                        return .none;
                    },
                };
                self.consume(3);
                return .{ .key = .{ .key = key } };
            }
            // Alt + key
            if (buf[1] == '\r' or buf[1] == '\n') {
                self.consume(2);
                return .{ .key = .{ .key = .enter, .mods = .{ .alt = true } } };
            }
            if (buf[1] == 0x7f or buf[1] == 0x08) {
                self.consume(2);
                return .{ .key = .{ .key = .backspace, .mods = .{ .alt = true } } };
            }
            if (buf[1] >= 1 and buf[1] <= 26) {
                const ch: u21 = @as(u21, buf[1] - 1 + 'a');
                self.consume(2);
                return .{ .key = .{ .key = .{ .char = ch }, .mods = .{ .alt = true, .ctrl = true } } };
            }
            if (buf[1] >= 0x20 and buf[1] < 0x7f) {
                const ch: u21 = normalizeShortcutCp(buf[1]);
                self.consume(2);
                return .{ .key = .{ .key = .{ .char = ch }, .mods = .{ .alt = true } } };
            }
            // Alt + UTF-8 character (e.g. Alt+Cyrillic in legacy terminals)
            if (buf[1] >= 0x80) {
                const seq_len = std.unicode.utf8ByteSequenceLength(buf[1]) catch {
                    self.consume(1);
                    return .{ .key = .{ .key = .escape } };
                };
                if (buf.len < 1 + seq_len) {
                    if (!flush_esc) return null;
                    self.consume(1);
                    return .{ .key = .{ .key = .escape } };
                }
                if (std.unicode.utf8Decode(buf[1 .. 1 + seq_len])) |cp| {
                    self.consume(1 + seq_len);
                    return .{ .key = .{ .key = .{ .char = normalizeShortcutCp(cp) }, .mods = .{ .alt = true } } };
                } else |_| {}
            }
            self.consume(1);
            return .{ .key = .{ .key = .escape } };
        }

        // Control characters
        switch (b0) {
            '\r', '\n' => {
                self.consume(1);
                return .{ .key = .{ .key = .enter } };
            },
            '\t' => {
                self.consume(1);
                return .{ .key = .{ .key = .tab } };
            },
            0x7f => {
                self.consume(1);
                return .{ .key = .{ .key = .backspace } };
            },
            0x08 => {
                self.consume(1);
                return .{ .key = .{ .key = .backspace, .mods = .{ .ctrl = true } } };
            },
            0x1f => {
                // Ctrl+/ (and Ctrl+_) in standard terminals
                self.consume(1);
                return .{ .key = .{ .key = .{ .char = '/' }, .mods = .{ .ctrl = true } } };
            },
            1...7, 11...12, 14...26 => {
                const ch: u21 = @as(u21, b0 - 1 + 'a');
                self.consume(1);
                return .{ .key = .{ .key = .{ .char = ch }, .mods = .{ .ctrl = true } } };
            },
            else => {},
        }

        // UTF-8 sequence
        const seq_len = std.unicode.utf8ByteSequenceLength(b0) catch {
            self.consume(1);
            return .none;
        };
        if (buf.len < seq_len) {
            if (flush_esc) {
                self.consume(1);
                return .none;
            }
            return null;
        }
        const cp = std.unicode.utf8Decode(buf[0..seq_len]) catch {
            self.consume(1);
            return .none;
        };
        self.consume(seq_len);
        return .{ .key = .{ .key = .{ .char = cp } } };
    }

    fn parseCsi(self: *Terminal, flush_esc: bool) ?Event {
        const buf = self.in_buf.items;
        // Find final byte in 0x40..0x7E
        var end: usize = 2;
        while (end < buf.len) : (end += 1) {
            const c = buf[end];
            if (c >= 0x40 and c <= 0x7e) break;
        }
        if (end >= buf.len) {
            if (flush_esc) {
                self.consume(1);
                return .{ .key = .{ .key = .escape } };
            }
            return null;
        }

        const params = buf[2..end];
        const final = buf[end];
        const total = end + 1;

        // SGR mouse: ESC [ < Cb ; Cx ; Cy (M|m)
        if (params.len > 0 and params[0] == '<' and (final == 'M' or final == 'm')) {
            const ev = parseSgrMouse(params[1..], final == 'm');
            self.consume(total);
            return ev orelse .none;
        }

        // Parse semicolon-separated parameters, supporting colon-separated Kitty subparameters
        // e.g. CSI codepoint:shifted:base_layout ; modifiers:event_type u
        var nums: [4]u32 = .{ 0, 0, 0, 0 };
        var sub0: [3]u32 = .{ 0, 0, 0 };
        var count: usize = 0;
        if (params.len > 0) {
            var it = std.mem.splitScalar(u8, params, ';');
            while (it.next()) |part| {
                if (count < nums.len) {
                    var sub_it = std.mem.splitScalar(u8, part, ':');
                    const first_sub = sub_it.next() orelse "";
                    nums[count] = std.fmt.parseInt(u32, first_sub, 10) catch 0;
                    if (count == 0) {
                        sub0[0] = nums[0];
                        if (sub_it.next()) |s1| sub0[1] = std.fmt.parseInt(u32, s1, 10) catch 0;
                        if (sub_it.next()) |s2| sub0[2] = std.fmt.parseInt(u32, s2, 10) catch 0;
                    }
                    count += 1;
                }
            }
        }

        const mod_code: u32 = if (count >= 2 and nums[1] > 0) nums[1] else 1;
        const mods = decodeModifiers(mod_code);

        const key: ?Key = switch (final) {
            'A' => .up,
            'B' => .down,
            'C' => .right,
            'D' => .left,
            'H' => .home,
            'F' => .end,
            'P' => .{ .f = 1 },
            'Q' => .{ .f = 2 },
            'R' => .{ .f = 3 },
            'S' => .{ .f = 4 },
            'Z' => {
                self.consume(total);
                return .{ .key = .{ .key = .tab, .mods = .{ .shift = true } } };
            },
            '~' => switch (nums[0]) {
                1, 7 => .home,
                3 => .delete,
                4, 8 => .end,
                5 => .page_up,
                6 => .page_down,
                11 => .{ .f = 1 },
                12 => .{ .f = 2 },
                13 => .{ .f = 3 },
                14 => .{ .f = 4 },
                15 => .{ .f = 5 },
                17 => .{ .f = 6 },
                18 => .{ .f = 7 },
                19 => .{ .f = 8 },
                20 => .{ .f = 9 },
                21 => .{ .f = 10 },
                23 => .{ .f = 11 },
                24 => .{ .f = 12 },
                else => null,
            },
            'u' => blk: {
                // Kitty / CSI u keyboard protocol
                const cp = sub0[0];
                const base_cp = sub0[2];
                break :blk switch (cp) {
                    13 => .enter,
                    9 => .tab,
                    27 => .escape,
                    8, 127 => .backspace,
                    else => inner: {
                        // For Ctrl/Alt shortcuts, prefer base_layout_key (physical key) over active layout
                        if (mods.ctrl or mods.alt) {
                            if (base_cp >= 32 and base_cp < 127) {
                                break :inner .{ .char = normalizeShortcutCp(@intCast(base_cp)) };
                            }
                            if (cp >= 32 and cp <= 0x10FFFF) {
                                break :inner .{ .char = normalizeShortcutCp(@intCast(cp)) };
                            }
                        }
                        if (cp >= 32 and cp <= 0x10FFFF) {
                            break :inner .{ .char = @intCast(cp) };
                        }
                        break :inner null;
                    },
                };
            },
            else => null,
        };

        self.consume(total);
        if (key) |k| {
            return .{ .key = .{ .key = k, .mods = mods } };
        }
        return .none;
    }
};

/// Normalizes a shortcut key codepoint to lowercase ASCII physical QWERTY key
/// so Ctrl/Alt bindings work under Caps Lock and non-Latin layouts (e.g. Russian JCUKEN).
fn normalizeShortcutCp(cp: u21) u21 {
    if (cp >= 'A' and cp <= 'Z') return cp + ('a' - 'A');
    return switch (cp) {
        'й', 'Й' => 'q',
        'ц', 'Ц' => 'w',
        'у', 'У' => 'e',
        'к', 'К' => 'r',
        'е', 'Е' => 't',
        'н', 'Н' => 'y',
        'г', 'Г' => 'u',
        'ш', 'Ш' => 'i',
        'щ', 'Щ' => 'o',
        'з', 'З' => 'p',
        'ф', 'Ф' => 'a',
        'ы', 'Ы' => 's',
        'в', 'В' => 'd',
        'а', 'А' => 'f',
        'п', 'П' => 'g',
        'р', 'Р' => 'h',
        'о', 'О' => 'j',
        'л', 'Л' => 'k',
        'д', 'Д' => 'l',
        'я', 'Я' => 'z',
        'ч', 'Ч' => 'x',
        'с', 'С' => 'c',
        'м', 'М' => 'v',
        'и', 'И' => 'b',
        'т', 'Т' => 'n',
        'ь', 'Ь' => 'm',
        else => cp,
    };
}

fn decodeModifiers(code: u32) Modifiers {
    if (code <= 1) return .{};
    const bits = code - 1;
    return .{
        .shift = (bits & 1) != 0,
        .alt = (bits & 2) != 0,
        .ctrl = (bits & 4) != 0,
    };
}

fn parseSgrMouse(body: []const u8, is_release: bool) ?Event {
    var it = std.mem.splitScalar(u8, body, ';');
    const cb = std.fmt.parseInt(u32, it.next() orelse return null, 10) catch return null;
    const cx = std.fmt.parseInt(u16, it.next() orelse return null, 10) catch return null;
    const cy = std.fmt.parseInt(u16, it.next() orelse return null, 10) catch return null;

    const x: u16 = if (cx > 0) cx - 1 else 0;
    const y: u16 = if (cy > 0) cy - 1 else 0;

    const mods = Modifiers{
        .shift = (cb & 4) != 0,
        .alt = (cb & 8) != 0,
        .ctrl = (cb & 16) != 0,
    };

    const is_motion = (cb & 32) != 0;
    const is_wheel = (cb & 64) != 0;
    const btn_bits = cb & 3;

    if (is_wheel) {
        const kind: MouseKind = if (btn_bits == 0) .scroll_up else .scroll_down;
        return .{ .mouse = .{
            .kind = kind,
            .button = .none,
            .x = x,
            .y = y,
            .mods = mods,
        } };
    }

    const button: MouseButton = switch (btn_bits) {
        0 => .left,
        1 => .middle,
        2 => .right,
        else => .none,
    };

    const kind: MouseKind = if (is_release)
        .release
    else if (is_motion)
        .drag
    else
        .press;

    return .{ .mouse = .{
        .kind = kind,
        .button = button,
        .x = x,
        .y = y,
        .mods = mods,
    } };
}

pub fn writeStdout(data: []const u8) !void {
    var written: usize = 0;
    while (written < data.len) {
        const n = std.c.write(posix.STDOUT_FILENO, data.ptr + written, data.len - written);
        if (n < 0) return error.WriteFailed;
        if (n == 0) return error.WriteFailed;
        written += @intCast(n);
    }
}

test "parseSgrMouse decodes left press, drag, release and scroll" {
    const press = parseSgrMouse("0;10;5", false).?.mouse;
    try std.testing.expectEqual(MouseKind.press, press.kind);
    try std.testing.expectEqual(MouseButton.left, press.button);
    try std.testing.expectEqual(@as(u16, 9), press.x);
    try std.testing.expectEqual(@as(u16, 4), press.y);

    const ctrl_click = parseSgrMouse("16;3;2", false).?.mouse;
    try std.testing.expect(ctrl_click.mods.ctrl);
    try std.testing.expectEqual(MouseButton.left, ctrl_click.button);

    const release = parseSgrMouse("0;10;5", true).?.mouse;
    try std.testing.expectEqual(MouseKind.release, release.kind);

    const scroll = parseSgrMouse("64;1;1", false).?.mouse;
    try std.testing.expectEqual(MouseKind.scroll_up, scroll.kind);
}

test "kitty base_layout_key and Cyrillic shortcut normalization" {
    var t = Terminal{
        .allocator = std.testing.allocator,
        .tty_fd = 0,
        .orig_termios = undefined,
    };
    defer t.in_buf.deinit(std.testing.allocator);

    // Kitty CSI u with base_layout_key: Ctrl+Ы (1099::115;5u -> Ctrl+s)
    try t.in_buf.appendSlice(std.testing.allocator, "\x1b[1099::115;5u");
    const ev1 = t.tryParseBuffered(false).?.key;
    try std.testing.expect(ev1.mods.ctrl);
    try std.testing.expectEqual(Key{ .char = 's' }, ev1.key);

    // Fallback without base_layout_key: Ctrl+с (1089;5u -> Ctrl+c)
    try t.in_buf.appendSlice(std.testing.allocator, "\x1b[1089;5u");
    const ev2 = t.tryParseBuffered(false).?.key;
    try std.testing.expect(ev2.mods.ctrl);
    try std.testing.expectEqual(Key{ .char = 'c' }, ev2.key);

    // Caps Lock: Ctrl+S (83;5u -> Ctrl+s)
    try t.in_buf.appendSlice(std.testing.allocator, "\x1b[83;5u");
    const ev3 = t.tryParseBuffered(false).?.key;
    try std.testing.expect(ev3.mods.ctrl);
    try std.testing.expectEqual(Key{ .char = 's' }, ev3.key);
}
