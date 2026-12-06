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

    while (trimmed.len > 0 and trimmed[trimmed.len - 1] == ':') {
        trimmed = trimmed[0 .. trimmed.len - 1];
    }

    // Parse left-to-right so rg/grep lines like "src/main.zig:42:7:const" work too
    if (std.mem.indexOfScalar(u8, trimmed, ':')) |c1| {
        const path = trimmed[0..c1];
        const rest1 = trimmed[c1 + 1 ..];
        const c2 = std.mem.indexOfScalar(u8, rest1, ':');
        const line_str = if (c2) |idx| rest1[0..idx] else rest1;
        if (std.fmt.parseInt(usize, line_str, 10)) |line_num| {
            var col_opt: ?usize = null;
            if (c2) |idx| {
                const rest2 = rest1[idx + 1 ..];
                const c3 = std.mem.indexOfScalar(u8, rest2, ':');
                const col_str = if (c3) |idx3| rest2[0..idx3] else rest2;
                if (std.fmt.parseInt(usize, col_str, 10)) |col_num| {
                    col_opt = if (col_num > 0) col_num - 1 else 0;
                } else |_| {}
            }
            return .{
                .path = path,
                .line = if (line_num > 0) line_num - 1 else 0,
                .col = col_opt,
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

pub const PipeResult = struct {
    output: []u8,
    exit_code: i32,
};

pub fn runShellWithStdin(
    allocator: std.mem.Allocator,
    cmd: []const u8,
    stdin_data: []const u8,
    max_bytes: usize,
) !PipeResult {
    const cmd_z = try allocator.allocSentinel(u8, cmd.len, 0);
    defer allocator.free(cmd_z);
    @memcpy(cmd_z[0..cmd.len], cmd);

    var in_pipe: [2]c_int = undefined;
    var out_pipe: [2]c_int = undefined;
    if (std.c.pipe(&in_pipe) != 0) return error.PipeFailed;
    if (std.c.pipe(&out_pipe) != 0) {
        _ = std.c.close(in_pipe[0]);
        _ = std.c.close(in_pipe[1]);
        return error.PipeFailed;
    }

    const pid = std.c.fork();
    if (pid < 0) {
        _ = std.c.close(in_pipe[0]);
        _ = std.c.close(in_pipe[1]);
        _ = std.c.close(out_pipe[0]);
        _ = std.c.close(out_pipe[1]);
        return error.ForkFailed;
    }

    if (pid == 0) {
        _ = std.c.close(in_pipe[1]);
        _ = std.c.close(out_pipe[0]);
        _ = std.c.dup2(in_pipe[0], posix.STDIN_FILENO);
        _ = std.c.dup2(out_pipe[1], posix.STDOUT_FILENO);
        _ = std.c.dup2(out_pipe[1], posix.STDERR_FILENO);
        _ = std.c.close(in_pipe[0]);
        _ = std.c.close(out_pipe[1]);

        var argv = [_:null]?[*:0]const u8{
            "/bin/sh",
            "-c",
            cmd_z.ptr,
            null,
        };
        _ = execvp("/bin/sh", &argv);
        std.c._exit(127);
    }

    _ = std.c.close(in_pipe[0]);
    _ = std.c.close(out_pipe[1]);

    // Set both parent ends non-blocking to avoid deadlocks when piping large buffers
    setNonBlocking(in_pipe[1]);
    setNonBlocking(out_pipe[0]);

    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);

    var write_fd: c_int = in_pipe[1];
    var read_fd: c_int = out_pipe[0];
    var written: usize = 0;

    if (stdin_data.len == 0) {
        _ = std.c.close(write_fd);
        write_fd = -1;
    }

    var buf: [4096]u8 = undefined;
    while (write_fd >= 0 or read_fd >= 0) {
        var pfds: [2]posix.pollfd = undefined;
        var count: usize = 0;
        var w_idx: ?usize = null;
        var r_idx: ?usize = null;

        if (write_fd >= 0) {
            w_idx = count;
            pfds[count] = .{ .fd = write_fd, .events = posix.POLL.OUT, .revents = 0 };
            count += 1;
        }
        if (read_fd >= 0) {
            r_idx = count;
            pfds[count] = .{ .fd = read_fd, .events = posix.POLL.IN, .revents = 0 };
            count += 1;
        }

        _ = posix.poll(pfds[0..count], 200) catch continue;

        if (w_idx) |wi| {
            const rev = pfds[wi].revents;
            if ((rev & (posix.POLL.ERR | posix.POLL.HUP | posix.POLL.NVAL)) != 0) {
                _ = std.c.close(write_fd);
                write_fd = -1;
            } else if ((rev & posix.POLL.OUT) != 0) {
                const n = std.c.write(write_fd, stdin_data.ptr + written, stdin_data.len - written);
                if (n > 0) {
                    written += @intCast(n);
                    if (written >= stdin_data.len) {
                        _ = std.c.close(write_fd);
                        write_fd = -1;
                    }
                } else {
                    _ = std.c.close(write_fd);
                    write_fd = -1;
                }
            }
        }

        if (r_idx) |ri| {
            const rev = pfds[ri].revents;
            if ((rev & (posix.POLL.IN | posix.POLL.HUP | posix.POLL.ERR)) != 0) {
                const n = std.c.read(read_fd, &buf, buf.len);
                if (n > 0) {
                    if (out.items.len < max_bytes) {
                        const take = @min(@as(usize, @intCast(n)), max_bytes - out.items.len);
                        try out.appendSlice(allocator, buf[0..take]);
                    }
                } else {
                    _ = std.c.close(read_fd);
                    read_fd = -1;
                }
            }
        }
    }

    var status: c_int = 0;
    _ = std.c.waitpid(pid, &status, 0);
    const exit_code: i32 = if ((status & 0x7f) == 0) (status >> 8) & 0xff else 1;

    return .{
        .output = try out.toOwnedSlice(allocator),
        .exit_code = exit_code,
    };
}

fn setNonBlocking(fd: c_int) void {
    const flags = std.c.fcntl(fd, posix.F.GETFL);
    if (flags >= 0) {
        const nonblock: c_int = @bitCast(posix.O{ .NONBLOCK = true });
        _ = std.c.fcntl(fd, posix.F.SETFL, flags | nonblock);
    }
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

    const d = parseFileTarget("editor.zig:42:10:const");
    try std.testing.expectEqualStrings("editor.zig", d.path);
    try std.testing.expectEqual(@as(?usize, 41), d.line);
    try std.testing.expectEqual(@as(?usize, 9), d.col);
}

test "runShellWithStdin pipes data through command" {
    const res = try runShellWithStdin(std.testing.allocator, "tr a-z A-Z", "hello plain\n", 1024);
    defer std.testing.allocator.free(res.output);
    try std.testing.expectEqual(@as(i32, 0), res.exit_code);
    try std.testing.expectEqualStrings("HELLO PLAIN\n", res.output);
}
