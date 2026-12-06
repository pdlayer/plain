const std = @import("std");
const builtin = @import("builtin");

pub const Config = struct {
    line_numbers: bool = false,
    syntax: bool = true,
    auto_pairs: bool = true,
    tab_width: u8 = 4,
    scroll_lines: usize = 3,

    pub fn parse(self: *Config, text: []const u8) void {
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |raw_line| {
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;
            const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
            const key = std.mem.trim(u8, line[0..eq], " \t");
            const val = std.mem.trim(u8, line[eq + 1 ..], " \t\"'");

            if (std.mem.eql(u8, key, "line_numbers")) {
                if (parseBool(val)) |b| self.line_numbers = b;
            } else if (std.mem.eql(u8, key, "syntax")) {
                if (parseBool(val)) |b| self.syntax = b;
            } else if (std.mem.eql(u8, key, "auto_pairs")) {
                if (parseBool(val)) |b| self.auto_pairs = b;
            } else if (std.mem.eql(u8, key, "tab_width")) {
                if (std.fmt.parseInt(u8, val, 10)) |n| {
                    if (n == 2 or n == 4) self.tab_width = n;
                } else |_| {}
            } else if (std.mem.eql(u8, key, "scroll_lines")) {
                if (std.fmt.parseInt(usize, val, 10)) |n| {
                    if (n >= 1 and n <= 20) self.scroll_lines = n;
                } else |_| {}
            }
        }
    }
};

fn parseBool(s: []const u8) ?bool {
    if (std.ascii.eqlIgnoreCase(s, "true") or std.mem.eql(u8, s, "1") or std.ascii.eqlIgnoreCase(s, "yes") or std.ascii.eqlIgnoreCase(s, "on")) return true;
    if (std.ascii.eqlIgnoreCase(s, "false") or std.mem.eql(u8, s, "0") or std.ascii.eqlIgnoreCase(s, "no") or std.ascii.eqlIgnoreCase(s, "off")) return false;
    return null;
}

pub fn configDir(allocator: std.mem.Allocator) ![]u8 {
    if (std.c.getenv("XDG_CONFIG_HOME")) |xdg_ptr| {
        const xdg = std.mem.span(xdg_ptr);
        if (xdg.len > 0) return std.fmt.allocPrint(allocator, "{s}/plain", .{xdg});
    }
    if (std.c.getenv("HOME")) |home_ptr| {
        const home = std.mem.span(home_ptr);
        if (home.len > 0) return std.fmt.allocPrint(allocator, "{s}/.config/plain", .{home});
    }
    return error.NoConfigDir;
}

pub fn configPath(allocator: std.mem.Allocator) ![]u8 {
    const dir = try configDir(allocator);
    defer allocator.free(dir);
    return std.fmt.allocPrint(allocator, "{s}/config", .{dir});
}

pub fn loadConfig(allocator: std.mem.Allocator, io: std.Io) Config {
    var cfg = Config{};
    const path = configPath(allocator) catch return cfg;
    defer allocator.free(path);

    const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return cfg;
    defer file.close(io);

    var content = std.ArrayList(u8).empty;
    defer content.deinit(allocator);
    var buf: [4096]u8 = undefined;
    var reader = file.reader(io, &buf);
    while (true) {
        const chunk = reader.interface.take(2048) catch |err| switch (err) {
            error.EndOfStream => {
                const rem = reader.interface.buffered();
                if (rem.len > 0) {
                    content.appendSlice(allocator, rem) catch break;
                    reader.interface.toss(rem.len);
                }
                break;
            },
            else => break,
        };
        content.appendSlice(allocator, chunk) catch break;
    }

    cfg.parse(content.items);
    return cfg;
}

/// Watches ~/.config/plain for changes using Linux inotify (non-blocking).
/// On non-Linux platforms (FreeBSD, macOS), degrades cleanly to a no-op watcher.
pub const ConfigWatcher = struct {
    fd: c_int = -1,
    wd: c_int = -1,

    pub fn init(allocator: std.mem.Allocator) ConfigWatcher {
        if (comptime builtin.os.tag != .linux) return .{};

        const linux = std.os.linux;
        const dir = configDir(allocator) catch return .{};
        defer allocator.free(dir);

        const dir_z = allocator.allocSentinel(u8, dir.len, 0) catch return .{};
        defer allocator.free(dir_z);
        @memcpy(dir_z[0..dir.len], dir);

        const rc = linux.inotify_init1(linux.IN.NONBLOCK | linux.IN.CLOEXEC);
        if (@as(isize, @bitCast(rc)) < 0) return .{};
        const fd: c_int = @intCast(rc);

        const mask: u32 = linux.IN.CLOSE_WRITE | linux.IN.MOVED_TO | linux.IN.CREATE;
        const wrc = linux.inotify_add_watch(fd, dir_z.ptr, mask);
        if (@as(isize, @bitCast(wrc)) < 0) {
            _ = std.c.close(fd);
            return .{};
        }
        return .{ .fd = fd, .wd = @intCast(wrc) };
    }

    pub fn deinit(self: *ConfigWatcher) void {
        if (self.fd >= 0) {
            _ = std.c.close(self.fd);
            self.fd = -1;
            self.wd = -1;
        }
    }

    /// Non-blocking poll: returns true if `~/.config/plain/config` was modified.
    pub fn checkReload(self: *ConfigWatcher) bool {
        if (comptime builtin.os.tag != .linux) return false;
        if (self.fd < 0) return false;

        var buf: [4096]u8 align(@alignOf(std.os.linux.inotify_event)) = undefined;
        var changed = false;
        while (true) {
            const n = std.c.read(self.fd, &buf, buf.len);
            if (n <= 0) break;
            const total: usize = @intCast(n);
            var offset: usize = 0;
            while (offset + @sizeOf(std.os.linux.inotify_event) <= total) {
                const ev: *const std.os.linux.inotify_event = @ptrCast(@alignCast(&buf[offset]));
                const name_start = offset + @sizeOf(std.os.linux.inotify_event);
                const name_end = @min(name_start + ev.len, total);
                if (ev.len > 0) {
                    const raw_name = buf[name_start..name_end];
                    const name = std.mem.sliceTo(raw_name, 0);
                    if (std.mem.eql(u8, name, "config")) {
                        changed = true;
                    }
                }
                offset = name_end;
            }
        }
        return changed;
    }
};

test "Config parses key = value pairs and ignores comments" {
    var cfg = Config{};
    cfg.parse(
        \\# plain config
        \\line_numbers = true
        \\syntax = off
        \\auto_pairs = false
        \\tab_width = 2
        \\scroll_lines = 5
    );
    try std.testing.expect(cfg.line_numbers);
    try std.testing.expect(!cfg.syntax);
    try std.testing.expect(!cfg.auto_pairs);
    try std.testing.expectEqual(@as(u8, 2), cfg.tab_width);
    try std.testing.expectEqual(@as(usize, 5), cfg.scroll_lines);
}
