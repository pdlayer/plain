const std = @import("std");
const posix = std.posix;

/// Computes the directory used for crash-recovery files:
/// $XDG_STATE_HOME/plain/recovery, or $HOME/.local/state/plain/recovery, or /tmp/plain-recovery.
pub fn recoveryDir(allocator: std.mem.Allocator) ![]u8 {
    if (std.c.getenv("XDG_STATE_HOME")) |xdg_ptr| {
        const xdg = std.mem.span(xdg_ptr);
        if (xdg.len > 0) {
            return std.fmt.allocPrint(allocator, "{s}/plain/recovery", .{xdg});
        }
    }
    if (std.c.getenv("HOME")) |home_ptr| {
        const home = std.mem.span(home_ptr);
        if (home.len > 0) {
            return std.fmt.allocPrint(allocator, "{s}/.local/state/plain/recovery", .{home});
        }
    }
    return allocator.dupe(u8, "/tmp/plain-recovery");
}

/// Resolves a file path to an absolute canonical-ish key so the same file maps to
/// the same recovery entry regardless of relative path form.
pub fn canonicalKey(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    if (path.len == 0) return allocator.dupe(u8, "");
    if (path[0] == '/') return allocator.dupe(u8, path);

    var cwd_buf: [4096]u8 = undefined;
    const cwd_ptr = std.c.getcwd(&cwd_buf, cwd_buf.len) orelse return allocator.dupe(u8, path);
    const cwd = std.mem.span(@as([*:0]const u8, @ptrCast(cwd_ptr)));

    var cleaned = path;
    while (std.mem.startsWith(u8, cleaned, "./")) {
        cleaned = cleaned[2..];
    }
    return std.fmt.allocPrint(allocator, "{s}/{s}", .{ cwd, cleaned });
}

pub fn recoveryPathFor(allocator: std.mem.Allocator, dir: []const u8, file_path: []const u8) ![]u8 {
    const key = try canonicalKey(allocator, file_path);
    defer allocator.free(key);

    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(key, &digest, .{});

    var hex: [32]u8 = undefined;
    const alphabet = "0123456789abcdef";
    for (digest[0..16], 0..) |b, i| {
        hex[i * 2] = alphabet[b >> 4];
        hex[i * 2 + 1] = alphabet[b & 0x0f];
    }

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

/// Atomically writes recovery data for `file_path` via `<path>.tmp` + rename.
pub fn writeRecovery(allocator: std.mem.Allocator, io: std.Io, file_path: []const u8, content: []const u8) !void {
    if (file_path.len == 0) return;
    const dir = try recoveryDir(allocator);
    defer allocator.free(dir);
    try writeRecoveryInDir(allocator, io, dir, file_path, content);
}

pub fn writeRecoveryInDir(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: []const u8,
    file_path: []const u8,
    content: []const u8,
) !void {
    if (file_path.len == 0) return;
    ensureDirRecursive(dir);

    const rec_path = try recoveryPathFor(allocator, dir, file_path);
    defer allocator.free(rec_path);
    const tmp_path = try std.fmt.allocPrint(allocator, "{s}.tmp", .{rec_path});
    defer allocator.free(tmp_path);

    const cwd = std.Io.Dir.cwd();
    const file = try cwd.createFile(io, tmp_path, .{ .truncate = true });
    var closed = false;
    defer if (!closed) file.close(io);

    var buf: [8192]u8 = undefined;
    var writer = file.writer(io, &buf);
    try writer.interface.writeAll(content);
    try writer.interface.flush();
    file.close(io);
    closed = true;

    const tmp_z = try allocator.allocSentinel(u8, tmp_path.len, 0);
    defer allocator.free(tmp_z);
    @memcpy(tmp_z[0..tmp_path.len], tmp_path);

    const rec_z = try allocator.allocSentinel(u8, rec_path.len, 0);
    defer allocator.free(rec_z);
    @memcpy(rec_z[0..rec_path.len], rec_path);

    if (std.c.rename(tmp_z.ptr, rec_z.ptr) != 0) {
        _ = std.c.unlink(tmp_z.ptr);
        return error.RenameFailed;
    }
}

pub fn readRecovery(allocator: std.mem.Allocator, io: std.Io, file_path: []const u8) ?[]u8 {
    if (file_path.len == 0) return null;
    const dir = recoveryDir(allocator) catch return null;
    defer allocator.free(dir);
    return readRecoveryInDir(allocator, io, dir, file_path);
}

pub fn readRecoveryInDir(allocator: std.mem.Allocator, io: std.Io, dir: []const u8, file_path: []const u8) ?[]u8 {
    if (file_path.len == 0) return null;
    const rec_path = recoveryPathFor(allocator, dir, file_path) catch return null;
    defer allocator.free(rec_path);

    const cwd = std.Io.Dir.cwd();
    const file = cwd.openFile(io, rec_path, .{}) catch return null;
    defer file.close(io);

    var content = std.ArrayList(u8).empty;
    errdefer content.deinit(allocator);
    var buf: [8192]u8 = undefined;
    var reader = file.reader(io, &buf);
    while (true) {
        const chunk = reader.interface.take(4096) catch |err| switch (err) {
            error.EndOfStream => {
                const rem = reader.interface.buffered();
                if (rem.len > 0) {
                    content.appendSlice(allocator, rem) catch return null;
                    reader.interface.toss(rem.len);
                }
                break;
            },
            else => return null,
        };
        content.appendSlice(allocator, chunk) catch return null;
    }
    return content.toOwnedSlice(allocator) catch null;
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

    const rec_z = allocator.allocSentinel(u8, rec_path.len, 0) catch return;
    defer allocator.free(rec_z);
    @memcpy(rec_z[0..rec_path.len], rec_path);
    _ = std.c.unlink(rec_z.ptr);
}

test "recovery write, read, and remove roundtrip" {
    const dir = "/tmp/plain-test-recovery";
    const file_path = "sample_recovery_test.txt";
    const io = std.testing.io;

    try writeRecoveryInDir(std.testing.allocator, io, dir, file_path, "unsaved draft\n");
    const restored = readRecoveryInDir(std.testing.allocator, io, dir, file_path).?;
    defer std.testing.allocator.free(restored);
    try std.testing.expectEqualStrings("unsaved draft\n", restored);

    removeRecoveryInDir(std.testing.allocator, dir, file_path);
    try std.testing.expect(readRecoveryInDir(std.testing.allocator, io, dir, file_path) == null);
}
