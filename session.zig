const std = @import("std");
const layout_mod = @import("layout.zig");
const recovery = @import("recovery.zig");

pub const SessionPane = struct {
    col: usize,
    cursor: usize,
    scroll_y: usize,
    path: []u8,
};

pub fn defaultSessionPath(allocator: std.mem.Allocator) ![]u8 {
    var cwd_buf: [4096]u8 = undefined;
    const cwd_ptr = std.c.getcwd(&cwd_buf, cwd_buf.len) orelse return error.NoCwd;
    const cwd = std.mem.span(@as([*:0]const u8, @ptrCast(cwd_ptr)));

    const state_dir = if (std.c.getenv("XDG_STATE_HOME")) |p| blk: {
        const s = std.mem.span(p);
        if (s.len > 0) break :blk try std.fmt.allocPrint(allocator, "{s}/plain/sessions", .{s});
        return error.NoSessionDir;
    } else if (std.c.getenv("HOME")) |p| blk: {
        const s = std.mem.span(p);
        if (s.len > 0) break :blk try std.fmt.allocPrint(allocator, "{s}/.local/state/plain/sessions", .{s});
        return error.NoSessionDir;
    } else return error.NoSessionDir;
    defer allocator.free(state_dir);

    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(cwd, &digest, .{});
    var hex: [32]u8 = undefined;
    const alphabet = "0123456789abcdef";
    for (digest[0..16], 0..) |b, i| {
        hex[i * 2] = alphabet[b >> 4];
        hex[i * 2 + 1] = alphabet[b & 0x0f];
    }
    return std.fmt.allocPrint(allocator, "{s}/{s}.session", .{ state_dir, hex });
}

fn ensureParentDir(path: []const u8) void {
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return;
    if (slash == 0) return;
    var buf: [4096]u8 = undefined;
    if (slash >= buf.len) return;
    @memcpy(buf[0..slash], path[0..slash]);
    buf[slash] = 0;

    var i: usize = 1;
    while (i < slash) : (i += 1) {
        if (buf[i] == '/') {
            buf[i] = 0;
            _ = std.c.mkdir(@ptrCast(&buf), 0o700);
            buf[i] = '/';
        }
    }
    _ = std.c.mkdir(@ptrCast(&buf), 0o700);
}

pub fn dumpSession(allocator: std.mem.Allocator, io: std.Io, path: []const u8, layout: *const layout_mod.Layout) !void {
    ensureParentDir(path);

    var out = std.ArrayList(u8).empty;
    defer out.deinit(allocator);
    try out.appendSlice(allocator, "PLAINSES1\n");

    for (layout.columns.items, 0..) |col, ci| {
        for (col.panes.items) |pane| {
            const p = pane.filePath();
            if (p.len == 0) continue;
            if (std.mem.startsWith(u8, p, "+")) continue; // skip transient +Output/+Diff/+Search/+stdin
            const line = try std.fmt.allocPrint(allocator, "{d}\t{d}\t{d}\t{s}\n", .{
                ci,
                pane.body.cursor,
                pane.scroll_y,
                p,
            });
            defer allocator.free(line);
            try out.appendSlice(allocator, line);
        }
    }

    const file = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true });
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    var writer = file.writer(io, &buf);
    try writer.interface.writeAll(out.items);
    try writer.interface.flush();
}

pub fn loadSession(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ![]SessionPane {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);

    var raw = std.ArrayList(u8).empty;
    defer raw.deinit(allocator);
    var buf: [4096]u8 = undefined;
    var reader = file.reader(io, &buf);
    while (true) {
        const chunk = reader.interface.take(2048) catch |err| switch (err) {
            error.EndOfStream => {
                const rem = reader.interface.buffered();
                if (rem.len > 0) {
                    try raw.appendSlice(allocator, rem);
                    reader.interface.toss(rem.len);
                }
                break;
            },
            else => return err,
        };
        try raw.appendSlice(allocator, chunk);
    }

    var panes = std.ArrayList(SessionPane).empty;
    errdefer {
        for (panes.items) |sp| allocator.free(sp.path);
        panes.deinit(allocator);
    }

    var it = std.mem.splitScalar(u8, raw.items, '\n');
    const magic = it.next() orelse return error.InvalidSession;
    if (!std.mem.eql(u8, magic, "PLAINSES1")) return error.InvalidSession;

    while (it.next()) |line| {
        if (line.len == 0) continue;
        var fields = std.mem.splitScalar(u8, line, '\t');
        const col = std.fmt.parseInt(usize, fields.next() orelse continue, 10) catch continue;
        const cursor = std.fmt.parseInt(usize, fields.next() orelse continue, 10) catch continue;
        const scroll_y = std.fmt.parseInt(usize, fields.next() orelse continue, 10) catch continue;
        const p = fields.next() orelse continue;
        if (p.len == 0) continue;
        try panes.append(allocator, .{
            .col = col,
            .cursor = cursor,
            .scroll_y = scroll_y,
            .path = try allocator.dupe(u8, p),
        });
    }
    return panes.toOwnedSlice(allocator);
}

test "session dump and load roundtrip" {
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const io = std.testing.io;

    var dir_buf: [4096]u8 = undefined;
    const dir_len = try tmp_dir.dir.realPath(io, &dir_buf);
    const ses_path = try std.fmt.allocPrint(std.testing.allocator, "{s}/test.session", .{dir_buf[0..dir_len]});
    defer std.testing.allocator.free(ses_path);

    var layout = layout_mod.Layout.init(std.testing.allocator);
    defer layout.deinit();
    const p1 = try layout.addColumn("main.zig");
    p1.body.cursor = 42;
    p1.scroll_y = 10;
    _ = try layout.addColumn("README.md");

    try dumpSession(std.testing.allocator, io, ses_path, &layout);
    const loaded = try loadSession(std.testing.allocator, io, ses_path);
    defer {
        for (loaded) |sp| std.testing.allocator.free(sp.path);
        std.testing.allocator.free(loaded);
    }

    try std.testing.expectEqual(@as(usize, 2), loaded.len);
    try std.testing.expectEqual(@as(usize, 0), loaded[0].col);
    try std.testing.expectEqual(@as(usize, 42), loaded[0].cursor);
    try std.testing.expectEqual(@as(usize, 10), loaded[0].scroll_y);
    try std.testing.expectEqualStrings("main.zig", loaded[0].path);
    try std.testing.expectEqual(@as(usize, 1), loaded[1].col);
    try std.testing.expectEqualStrings("README.md", loaded[1].path);
}
