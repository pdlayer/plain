const std = @import("std");
const posix = std.posix;
const Mtime = @import("buffer.zig").Mtime;

extern "c" fn realpath(path: [*:0]const u8, resolved_path: [*]u8) ?[*:0]u8;
extern "c" fn fsync(fd: c_int) c_int;

const header_magic = "PLAINREC1\n";

pub const RecoveryEntry = struct {
    base_mtime: ?Mtime,
    content: []u8,

    pub fn deinit(self: *RecoveryEntry, allocator: std.mem.Allocator) void {
        allocator.free(self.content);
    }
};

/// Recovery dir under $XDG_STATE_HOME or $HOME/.local/state (never /tmp).
pub fn recoveryDir(allocator: std.mem.Allocator) ![]u8 {
    if (std.c.getenv("XDG_STATE_HOME")) |xdg_ptr| {
        const xdg = std.mem.span(xdg_ptr);
        if (xdg.len > 0) return std.fmt.allocPrint(allocator, "{s}/plain/recovery", .{xdg});
    }
    if (std.c.getenv("HOME")) |home_ptr| {
        const home = std.mem.span(home_ptr);
        if (home.len > 0) return std.fmt.allocPrint(allocator, "{s}/.local/state/plain/recovery", .{home});
    }
    return error.NoRecoveryDir;
}

/// Resolves symlinks and relative segments so aliases share one recovery key.
pub fn canonicalKey(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    if (path.len == 0) return allocator.dupe(u8, "");

    const path_z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(path_z);

    var resolved_buf: [4096]u8 = undefined;
    if (realpath(path_z.ptr, &resolved_buf)) |res_ptr| {
        return allocator.dupe(u8, std.mem.span(res_ptr));
    }

    // File does not exist yet: resolve parent directory + basename.
    const dir_part: []const u8, const base_part: []const u8 = if (std.mem.cutScalarLast(u8, path, '/')) |parts|
        .{ if (parts[0].len == 0) "/" else parts[0], parts[1] }
    else
        .{ ".", path };

    const dir_z = try allocator.dupeSentinel(u8, dir_part, 0);
    defer allocator.free(dir_z);

    if (realpath(dir_z.ptr, &resolved_buf)) |res_dir_ptr| {
        const res_dir = std.mem.span(res_dir_ptr);
        return if (std.mem.eql(u8, res_dir, "/"))
            std.fmt.allocPrint(allocator, "/{s}", .{base_part})
        else
            std.fmt.allocPrint(allocator, "{s}/{s}", .{ res_dir, base_part });
    }

    // Fallback: join with cwd and normalize lexically.
    var cwd_buf: [4096]u8 = undefined;
    const raw_abs = if (path[0] == '/')
        try allocator.dupe(u8, path)
    else blk: {
        const cwd_ptr = std.c.getcwd(&cwd_buf, cwd_buf.len) orelse break :blk try allocator.dupe(u8, path);
        const cwd = std.mem.span(@as([*:0]const u8, @ptrCast(cwd_ptr)));
        break :blk try std.fmt.allocPrint(allocator, "{s}/{s}", .{ cwd, path });
    };
    defer allocator.free(raw_abs);
    return normalizeLexical(allocator, raw_abs);
}

fn normalizeLexical(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    var parts = std.ArrayList([]const u8).empty;
    defer parts.deinit(allocator);

    const is_abs = path.len > 0 and path[0] == '/';
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            if (parts.items.len > 0) _ = parts.pop();
            continue;
        }
        try parts.append(allocator, seg);
    }

    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    if (is_abs) try out.append(allocator, '/');
    for (parts.items, 0..) |seg, i| {
        if (i > 0) try out.append(allocator, '/');
        try out.appendSlice(allocator, seg);
    }
    return out.toOwnedSlice(allocator);
}

pub fn recoveryPathFor(allocator: std.mem.Allocator, dir: []const u8, file_path: []const u8) ![]u8 {
    const key = try canonicalKey(allocator, file_path);
    defer allocator.free(key);

    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(key, &digest, .{});
    const hex = std.fmt.bytesToHex(digest[0..16], .lower);
    return std.fmt.allocPrint(allocator, "{s}/{s}.rec", .{ dir, hex });
}

fn ensureDirRecursive(dir_path: []const u8) void {
    var buf: [4096]u8 = undefined;
    if (dir_path.len >= buf.len) return;
    @memcpy(buf[0..dir_path.len], dir_path);
    buf[dir_path.len] = 0;

    var i: usize = 1;
    while (i < dir_path.len) : (i += 1) {
        if (buf[i] == '/') {
            buf[i] = 0;
            _ = std.c.mkdir(@ptrCast(&buf), 0o700);
            buf[i] = '/';
        }
    }
    _ = std.c.mkdir(@ptrCast(&buf), 0o700);
}

/// Atomically writes recovery data for `file_path` via `<path>.tmp.<pid>` + fsync + rename.
pub fn writeRecovery(
    allocator: std.mem.Allocator,
    io: std.Io,
    file_path: []const u8,
    content: []const u8,
    base_mtime: ?Mtime,
) !void {
    if (file_path.len == 0) return;
    const dir = try recoveryDir(allocator);
    defer allocator.free(dir);
    try writeRecoveryInDir(allocator, io, dir, file_path, content, base_mtime);
}

pub fn writeRecoveryInDir(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: []const u8,
    file_path: []const u8,
    content: []const u8,
    base_mtime: ?Mtime,
) !void {
    if (file_path.len == 0) return;
    ensureDirRecursive(dir);

    const rec_path = try recoveryPathFor(allocator, dir, file_path);
    defer allocator.free(rec_path);

    const tmp_z = try std.fmt.allocPrintSentinel(allocator, "{s}.tmp.{d}", .{ rec_path, std.c.getpid() }, 0);
    defer allocator.free(tmp_z);
    const rec_z = try allocator.dupeSentinel(u8, rec_path, 0);
    defer allocator.free(rec_z);

    // Unlink stale same-pid tmp, then create atomically with mode 0600.
    _ = std.c.unlink(tmp_z.ptr);
    const fd = std.c.open(
        tmp_z.ptr,
        .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true },
        @as(std.c.mode_t, 0o600),
    );
    if (fd < 0) return error.OpenFailed;
    var closed = false;
    errdefer {
        if (!closed) _ = std.c.close(fd);
        _ = std.c.unlink(tmp_z.ptr);
    }

    try writeAllFd(fd, header_magic);
    var mtime_buf: [64]u8 = undefined;
    const mtime_line = if (base_mtime) |mt|
        std.fmt.bufPrint(&mtime_buf, "{d}\n", .{mt.nanoseconds}) catch unreachable
    else
        "none\n";
    try writeAllFd(fd, mtime_line);
    try writeAllFd(fd, content);

    if (fsync(fd) != 0) return error.FsyncFailed;
    _ = std.c.close(fd);
    closed = true;

    if (std.c.rename(tmp_z.ptr, rec_z.ptr) != 0) {
        _ = std.c.unlink(tmp_z.ptr);
        return error.RenameFailed;
    }
    fsyncDir(allocator, dir);
    _ = io;
}

fn writeAllFd(fd: c_int, data: []const u8) !void {
    var written: usize = 0;
    while (written < data.len) {
        const n = std.c.write(fd, data.ptr + written, data.len - written);
        if (n <= 0) return error.WriteFailed;
        written += @intCast(n);
    }
}

pub fn fsyncDir(allocator: std.mem.Allocator, dir_path: []const u8) void {
    const dir_z = allocator.dupeSentinel(u8, dir_path, 0) catch return;
    defer allocator.free(dir_z);
    const dfd = std.c.open(dir_z.ptr, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, @as(std.c.mode_t, 0));
    if (dfd >= 0) {
        _ = fsync(dfd);
        _ = std.c.close(dfd);
    }
}

pub fn readRecovery(allocator: std.mem.Allocator, io: std.Io, file_path: []const u8) ?RecoveryEntry {
    if (file_path.len == 0) return null;
    const dir = recoveryDir(allocator) catch return null;
    defer allocator.free(dir);
    return readRecoveryInDir(allocator, io, dir, file_path);
}

pub fn readRecoveryInDir(allocator: std.mem.Allocator, io: std.Io, dir: []const u8, file_path: []const u8) ?RecoveryEntry {
    if (file_path.len == 0) return null;
    const rec_path = recoveryPathFor(allocator, dir, file_path) catch return null;
    defer allocator.free(rec_path);

    const raw = std.Io.Dir.cwd().readFileAlloc(io, rec_path, allocator, .limited(64 * 1024 * 1024)) catch return null;
    if (std.mem.cutPrefix(u8, raw, header_magic)) |rest| {
        defer allocator.free(raw);
        const mtime_str, const body_slice = std.mem.cutScalar(u8, rest, '\n') orelse return null;
        const base_mtime: ?Mtime = if (std.mem.eql(u8, mtime_str, "none"))
            null
        else if (std.fmt.parseInt(i96, mtime_str, 10)) |ns|
            .{ .nanoseconds = ns }
        else |_|
            null;
        const body = allocator.dupe(u8, body_slice) catch return null;
        return .{ .base_mtime = base_mtime, .content = body };
    }

    // Legacy headerless recovery file.
    return .{ .base_mtime = null, .content = raw };
}

pub fn removeRecovery(allocator: std.mem.Allocator, file_path: []const u8) void {
    if (file_path.len == 0) return;
    const dir = recoveryDir(allocator) catch return;
    defer allocator.free(dir);
    removeRecoveryInDir(allocator, dir, file_path);
}

pub fn removeRecoveryInDir(allocator: std.mem.Allocator, dir: []const u8, file_path: []const u8) void {
    if (file_path.len == 0) return;
    const rec_path = recoveryPathFor(allocator, dir, file_path) catch return;
    defer allocator.free(rec_path);

    const rec_z = allocator.dupeSentinel(u8, rec_path, 0) catch return;
    defer allocator.free(rec_z);
    _ = std.c.unlink(rec_z.ptr);
}

test "recovery write, read with base_mtime, canonicalKey, and remove" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const io = std.testing.io;

    var dir_buf: [4096]u8 = undefined;
    const dir_len = try tmp_dir.dir.realPath(io, &dir_buf);
    const dir = dir_buf[0..dir_len];

    const key_a = try canonicalKey(std.testing.allocator, "./sub/../sample_test.txt");
    defer std.testing.allocator.free(key_a);
    const key_b = try canonicalKey(std.testing.allocator, "sample_test.txt");
    defer std.testing.allocator.free(key_b);
    try std.testing.expectEqualStrings(key_b, key_a);

    const mt = Mtime{ .nanoseconds = 123456789 };
    try writeRecoveryInDir(std.testing.allocator, io, dir, "sample_test.txt", "unsaved draft\n", mt);
    var restored = readRecoveryInDir(std.testing.allocator, io, dir, "./sub/../sample_test.txt").?;
    defer restored.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("unsaved draft\n", restored.content);
    try std.testing.expect(restored.base_mtime != null);
    try std.testing.expect(restored.base_mtime.?.eql(mt));

    removeRecoveryInDir(std.testing.allocator, dir, "sample_test.txt");
    try std.testing.expect(readRecoveryInDir(std.testing.allocator, io, dir, "sample_test.txt") == null);
}
