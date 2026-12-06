const std = @import("std");

const DiffOp = enum {
    equal,
    delete,
    insert,
};

const Edit = struct {
    op: DiffOp,
    old_idx: usize,
    new_idx: usize,
};

/// Computes a pure-Zig unified diff between `old_text` (disk) and `new_text` (buffer)
/// without spawning any external commands.
pub fn unifiedDiff(
    allocator: std.mem.Allocator,
    old_label: []const u8,
    new_label: []const u8,
    old_text: []const u8,
    new_text: []const u8,
) ![]u8 {
    if (std.mem.eql(u8, old_text, new_text)) {
        return allocator.dupe(u8, "(no differences)\n");
    }

    var old_lines = std.ArrayList([]const u8).empty;
    defer old_lines.deinit(allocator);
    var new_lines = std.ArrayList([]const u8).empty;
    defer new_lines.deinit(allocator);

    try splitLines(allocator, old_text, &old_lines);
    try splitLines(allocator, new_text, &new_lines);

    // Trim common prefix and suffix to keep DP table tiny even on large files
    var prefix: usize = 0;
    while (prefix < old_lines.items.len and prefix < new_lines.items.len and
        std.mem.eql(u8, old_lines.items[prefix], new_lines.items[prefix])) : (prefix += 1)
    {}

    var old_end = old_lines.items.len;
    var new_end = new_lines.items.len;
    while (old_end > prefix and new_end > prefix and
        std.mem.eql(u8, old_lines.items[old_end - 1], new_lines.items[new_end - 1]))
    {
        old_end -= 1;
        new_end -= 1;
    }

    var edits = std.ArrayList(Edit).empty;
    defer edits.deinit(allocator);

    for (0..prefix) |i| {
        try edits.append(allocator, .{ .op = .equal, .old_idx = i, .new_idx = i });
    }

    const mid_old = old_lines.items[prefix..old_end];
    const mid_new = new_lines.items[prefix..new_end];

    // Guard DP memory for extreme diffs (fallback to delete-all + insert-all for middle)
    if (mid_old.len * mid_new.len <= 2_000_000) {
        try computeLcsEdits(allocator, mid_old, mid_new, prefix, &edits);
    } else {
        for (0..mid_old.len) |i| {
            try edits.append(allocator, .{ .op = .delete, .old_idx = prefix + i, .new_idx = prefix });
        }
        for (0..mid_new.len) |j| {
            try edits.append(allocator, .{ .op = .insert, .old_idx = old_end, .new_idx = prefix + j });
        }
    }

    const suffix_len = old_lines.items.len - old_end;
    for (0..suffix_len) |k| {
        try edits.append(allocator, .{ .op = .equal, .old_idx = old_end + k, .new_idx = new_end + k });
    }

    return formatUnified(allocator, old_label, new_label, old_lines.items, new_lines.items, edits.items, 3);
}

fn splitLines(allocator: std.mem.Allocator, text: []const u8, out: *std.ArrayList([]const u8)) !void {
    if (text.len == 0) return;
    var start: usize = 0;
    for (text, 0..) |ch, i| {
        if (ch == '\n') {
            try out.append(allocator, text[start..i]);
            start = i + 1;
        }
    }
    if (start < text.len) {
        try out.append(allocator, text[start..]);
    }
}

fn computeLcsEdits(
    allocator: std.mem.Allocator,
    a: []const []const u8,
    b: []const []const u8,
    base: usize,
    out: *std.ArrayList(Edit),
) !void {
    const m = a.len;
    const n = b.len;
    const cols = n + 1;
    const dp = try allocator.alloc(u32, (m + 1) * cols);
    defer allocator.free(dp);
    @memset(dp, 0);

    var i: usize = m;
    while (i > 0) {
        i -= 1;
        var j: usize = n;
        while (j > 0) {
            j -= 1;
            if (std.mem.eql(u8, a[i], b[j])) {
                dp[i * cols + j] = dp[(i + 1) * cols + (j + 1)] + 1;
            } else {
                dp[i * cols + j] = @max(dp[(i + 1) * cols + j], dp[i * cols + (j + 1)]);
            }
        }
    }

    var ai: usize = 0;
    var bi: usize = 0;
    while (ai < m and bi < n) {
        if (std.mem.eql(u8, a[ai], b[bi])) {
            try out.append(allocator, .{ .op = .equal, .old_idx = base + ai, .new_idx = base + bi });
            ai += 1;
            bi += 1;
        } else if (dp[(ai + 1) * cols + bi] >= dp[ai * cols + (bi + 1)]) {
            try out.append(allocator, .{ .op = .delete, .old_idx = base + ai, .new_idx = base + bi });
            ai += 1;
        } else {
            try out.append(allocator, .{ .op = .insert, .old_idx = base + ai, .new_idx = base + bi });
            bi += 1;
        }
    }
    while (ai < m) : (ai += 1) {
        try out.append(allocator, .{ .op = .delete, .old_idx = base + ai, .new_idx = base + bi });
    }
    while (bi < n) : (bi += 1) {
        try out.append(allocator, .{ .op = .insert, .old_idx = base + ai, .new_idx = base + bi });
    }
}

fn formatUnified(
    allocator: std.mem.Allocator,
    old_label: []const u8,
    new_label: []const u8,
    old_lines: []const []const u8,
    new_lines: []const []const u8,
    edits: []const Edit,
    ctx: usize,
) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);

    try appendFmt(allocator, &out, "--- {s}\n+++ {s}\n", .{ old_label, new_label });

    var i: usize = 0;
    while (i < edits.len) {
        while (i < edits.len and edits[i].op == .equal) : (i += 1) {}
        if (i >= edits.len) break;

        const hunk_start = i -| ctx;
        var hunk_end = i;
        while (hunk_end < edits.len) {
            if (edits[hunk_end].op != .equal) {
                hunk_end += 1;
                continue;
            }
            var eq_run: usize = 0;
            while (hunk_end + eq_run < edits.len and edits[hunk_end + eq_run].op == .equal) : (eq_run += 1) {}
            if (hunk_end + eq_run >= edits.len or eq_run > ctx * 2) {
                hunk_end += @min(eq_run, ctx);
                break;
            }
            hunk_end += eq_run;
        }

        const first = edits[hunk_start];
        var old_count: usize = 0;
        var new_count: usize = 0;
        for (edits[hunk_start..hunk_end]) |e| {
            switch (e.op) {
                .equal => {
                    old_count += 1;
                    new_count += 1;
                },
                .delete => old_count += 1,
                .insert => new_count += 1,
            }
        }

        const old_start: usize = if (old_count == 0) first.old_idx else first.old_idx + 1;
        const new_start: usize = if (new_count == 0) first.new_idx else first.new_idx + 1;
        try out.appendSlice(allocator, "@@ -");
        if (old_count == 1) {
            try appendFmt(allocator, &out, "{d}", .{old_start});
        } else {
            try appendFmt(allocator, &out, "{d},{d}", .{ old_start, old_count });
        }
        try out.appendSlice(allocator, " +");
        if (new_count == 1) {
            try appendFmt(allocator, &out, "{d}", .{new_start});
        } else {
            try appendFmt(allocator, &out, "{d},{d}", .{ new_start, new_count });
        }
        try out.appendSlice(allocator, " @@\n");

        for (edits[hunk_start..hunk_end]) |e| {
            switch (e.op) {
                .equal => {
                    try out.append(allocator, ' ');
                    try out.appendSlice(allocator, old_lines[e.old_idx]);
                    try out.append(allocator, '\n');
                },
                .delete => {
                    try out.append(allocator, '-');
                    try out.appendSlice(allocator, old_lines[e.old_idx]);
                    try out.append(allocator, '\n');
                },
                .insert => {
                    try out.append(allocator, '+');
                    try out.appendSlice(allocator, new_lines[e.new_idx]);
                    try out.append(allocator, '\n');
                },
            }
        }

        i = hunk_end;
    }

    return out.toOwnedSlice(allocator);
}

fn appendFmt(allocator: std.mem.Allocator, out: *std.ArrayList(u8), comptime fmt: []const u8, args: anytype) !void {
    const s = try std.fmt.allocPrint(allocator, fmt, args);
    defer allocator.free(s);
    try out.appendSlice(allocator, s);
}

test "unifiedDiff produces clean unified hunk without external commands" {
    const old_t = "one\ntwo\nthree\nfour\n";
    const new_t = "one\ntwo modified\nthree\nfour\nfive\n";
    const res = try unifiedDiff(std.testing.allocator, "disk", "buffer", old_t, new_t);
    defer std.testing.allocator.free(res);

    try std.testing.expect(std.mem.indexOf(u8, res, "--- disk\n+++ buffer\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, res, "-two\n+two modified\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, res, "+five\n") != null);

    // Match GNU/POSIX diff -u headers on empty-file edge cases
    const added = try unifiedDiff(std.testing.allocator, "disk", "buffer", "", "hello\nworld\n");
    defer std.testing.allocator.free(added);
    try std.testing.expectEqualStrings("--- disk\n+++ buffer\n@@ -0,0 +1,2 @@\n+hello\n+world\n", added);

    const deleted = try unifiedDiff(std.testing.allocator, "disk", "buffer", "hello\n", "");
    defer std.testing.allocator.free(deleted);
    try std.testing.expectEqualStrings("--- disk\n+++ buffer\n@@ -1 +0,0 @@\n-hello\n", deleted);
}
