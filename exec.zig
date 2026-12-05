const std = @import("std");
const posix = std.posix;

extern "c" fn execvp(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;

pub const FileTarget = struct {
    path: []const u8,
    line: ?usize = null,
    col: ?usize = null,
};

pub fn parseFileTarget(token: []const u8) FileTarget {
    var trimmed = std.mem.trim(u8, token, " \t\r\n");
    if (trimmed.len == 0) return .{ .path = "" };

    // Strip trailing punctuation like ':' or '.'
    while (trimmed.len > 0 and trimmed[trimmed.len - 1] == ':') {
        trimmed = trimmed[0 .. trimmed.len - 1];
    }

    // Check for path:line:col or path:line
    if (std.mem.lastIndexOfScalar(u8, trimmed, ':')) |last_colon| {
        const tail = trimmed[last_colon + 1 ..];
        if (std.fmt.parseInt(usize, tail, 10)) |num1| {
            const before = trimmed[0..last_colon];
            if (std.mem.lastIndexOfScalar(u8, before, ':')) |prev_colon| {
                const mid = before[prev_colon + 1 ..];
                if (std.fmt.parseInt(usize, mid, 10)) |num0| {
                    return .{
                        .path = before[0..prev_colon],
                        .line = if (num0 > 0) num0 - 1 else 0,
                        .col = if (num1 > 0) num1 - 1 else 0,
                    };
                } else |_| {}
            }
            return .{
                .path = before,
                .line = if (num1 > 0) num1 - 1 else 0,
                .col = null,
            };
        } else |_| {}
    }

    return .{ .path = trimmed };
}

pub fn runShellCommand(allocator: std.mem.Allocator, cmd: []const u8, max_bytes: usize) ![]u8 {
    const cmd_z = try allocator.allocSentinel(u8, cmd.len, 0);
    defer allocator.free(cmd_z);
    @memcpy(cmd_z[0..cmd.len], cmd);

    var pipefd: [2]c_int = undefined;
    if (std.c.pipe(&pipefd) != 0) return error.PipeFailed;

    const pid = std.c.fork();
    if (pid < 0) {
        _ = std.c.close(pipefd[0]);
        _ = std.c.close(pipefd[1]);
        return error.ForkFailed;
    }

    if (pid == 0) {
        // Child
        _ = std.c.close(pipefd[0]);
        _ = std.c.dup2(pipefd[1], posix.STDOUT_FILENO);
        _ = std.c.dup2(pipefd[1], posix.STDERR_FILENO);
        _ = std.c.close(pipefd[1]);

        const devnull = std.c.open("/dev/null", .{ .ACCMODE = .RDONLY }, @as(std.c.mode_t, 0));
        if (devnull >= 0) {
            _ = std.c.dup2(devnull, posix.STDIN_FILENO);
            _ = std.c.close(devnull);
        }

        var argv = [_:null]?[*:0]const u8{
            "/bin/sh",
            "-c",
            cmd_z.ptr,
            null,
        };
        _ = execvp("/bin/sh", &argv);
        std.c._exit(127);
    }

    // Parent
    _ = std.c.close(pipefd[1]);
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);

    var buf: [4096]u8 = undefined;
    while (out.items.len < max_bytes) {
        const n = std.c.read(pipefd[0], &buf, buf.len);
        if (n <= 0) break;
        const take = @min(@as(usize, @intCast(n)), max_bytes - out.items.len);
        try out.appendSlice(allocator, buf[0..take]);
    }
    _ = std.c.close(pipefd[0]);

    var status: c_int = 0;
    _ = std.c.waitpid(pid, &status, 0);

    return out.toOwnedSlice(allocator);
}

pub fn writeStdinToCommand(argv_slices: []const []const u8, input: []const u8) bool {
    var pipefd: [2]c_int = undefined;
    if (std.c.pipe(&pipefd) != 0) return false;

    const pid = std.c.fork();
    if (pid < 0) {
        _ = std.c.close(pipefd[0]);
        _ = std.c.close(pipefd[1]);
        return false;
    }

    if (pid == 0) {
        _ = std.c.close(pipefd[1]);
        _ = std.c.dup2(pipefd[0], posix.STDIN_FILENO);
        _ = std.c.close(pipefd[0]);

        const devnull = std.c.open("/dev/null", .{ .ACCMODE = .WRONLY }, @as(std.c.mode_t, 0));
        if (devnull >= 0) {
            _ = std.c.dup2(devnull, posix.STDOUT_FILENO);
            _ = std.c.dup2(devnull, posix.STDERR_FILENO);
            _ = std.c.close(devnull);
        }

        var argv_buf: [16:null]?[*:0]const u8 = @splat(null);
        var storage: [512]u8 = undefined;
        var offset: usize = 0;
        for (argv_slices, 0..) |arg, idx| {
            if (idx >= 15 or offset + arg.len + 1 > storage.len) std.c._exit(127);
            @memcpy(storage[offset .. offset + arg.len], arg);
            storage[offset + arg.len] = 0;
            argv_buf[idx] = @ptrCast(&storage[offset]);
            offset += arg.len + 1;
        }
        _ = execvp(argv_buf[0].?, &argv_buf);
        std.c._exit(127);
    }

    _ = std.c.close(pipefd[0]);
    var written: usize = 0;
    while (written < input.len) {
        const n = std.c.write(pipefd[1], input.ptr + written, input.len - written);
        if (n <= 0) break;
        written += @intCast(n);
    }
    _ = std.c.close(pipefd[1]);

    var status: c_int = 0;
    _ = std.c.waitpid(pid, &status, 0);
    return status == 0;
}

pub fn readStdoutFromCommand(allocator: std.mem.Allocator, argv_slices: []const []const u8, max_bytes: usize) ?[]u8 {
    var pipefd: [2]c_int = undefined;
    if (std.c.pipe(&pipefd) != 0) return null;

    const pid = std.c.fork();
    if (pid < 0) {
        _ = std.c.close(pipefd[0]);
        _ = std.c.close(pipefd[1]);
        return null;
    }

    if (pid == 0) {
        _ = std.c.close(pipefd[0]);
        _ = std.c.dup2(pipefd[1], posix.STDOUT_FILENO);
        _ = std.c.close(pipefd[1]);

        const devnull = std.c.open("/dev/null", .{ .ACCMODE = .RDWR }, @as(std.c.mode_t, 0));
        if (devnull >= 0) {
            _ = std.c.dup2(devnull, posix.STDIN_FILENO);
            _ = std.c.dup2(devnull, posix.STDERR_FILENO);
            _ = std.c.close(devnull);
        }

        var argv_buf: [16:null]?[*:0]const u8 = @splat(null);
        var storage: [512]u8 = undefined;
        var offset: usize = 0;
        for (argv_slices, 0..) |arg, idx| {
            if (idx >= 15 or offset + arg.len + 1 > storage.len) std.c._exit(127);
            @memcpy(storage[offset .. offset + arg.len], arg);
            storage[offset + arg.len] = 0;
            argv_buf[idx] = @ptrCast(&storage[offset]);
            offset += arg.len + 1;
        }
        _ = execvp(argv_buf[0].?, &argv_buf);
        std.c._exit(127);
    }

    _ = std.c.close(pipefd[1]);
    var out = std.ArrayList(u8).empty;
    var buf: [4096]u8 = undefined;
    while (out.items.len < max_bytes) {
        const n = std.c.read(pipefd[0], &buf, buf.len);
        if (n <= 0) break;
        const take = @min(@as(usize, @intCast(n)), max_bytes - out.items.len);
        out.appendSlice(allocator, buf[0..take]) catch {
            out.deinit(allocator);
            _ = std.c.close(pipefd[0]);
            var st: c_int = 0;
            _ = std.c.waitpid(pid, &st, 0);
            return null;
        };
    }
    _ = std.c.close(pipefd[0]);

    var status: c_int = 0;
    _ = std.c.waitpid(pid, &status, 0);
    if (status != 0) {
        out.deinit(allocator);
        return null;
    }
    return out.toOwnedSlice(allocator) catch null;
}

test "parseFileTarget extracts path, line and col" {
    const a = parseFileTarget("src/main.zig:42:7");
    try std.testing.expectEqualStrings("src/main.zig", a.path);
    try std.testing.expectEqual(@as(?usize, 41), a.line);
    try std.testing.expectEqual(@as(?usize, 6), a.col);

    const b = parseFileTarget("notes.txt:10");
    try std.testing.expectEqualStrings("notes.txt", b.path);
    try std.testing.expectEqual(@as(?usize, 9), b.line);
    try std.testing.expectEqual(@as(?usize, null), b.col);

    const c = parseFileTarget("README.md");
    try std.testing.expectEqualStrings("README.md", c.path);
    try std.testing.expectEqual(@as(?usize, null), c.line);
}
