const std = @import("std");
const builtin = @import("builtin");
const term = @import("term.zig");
const exec = @import("exec.zig");

pub const Clipboard = struct {
    allocator: std.mem.Allocator,
    internal: std.ArrayList(u8) = .empty,

    pub fn init(allocator: std.mem.Allocator) Clipboard {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Clipboard) void {
        self.internal.deinit(self.allocator);
    }

    pub fn copy(self: *Clipboard, text: []const u8) !void {
        self.internal.clearRetainingCapacity();
        try self.internal.appendSlice(self.allocator, text);

        // 1. Always emit OSC 52 so copy works over SSH and in modern terminals
        try emitOsc52(self.allocator, text);

        // 2. Best-effort sync to macOS / Wayland / X11 clipboard utilities
        if (comptime builtin.os.tag == .macos) {
            if (exec.writeStdinToCommand(&.{"pbcopy"}, text)) return;
        }
        if (std.c.getenv("WAYLAND_DISPLAY") != null) {
            if (exec.writeStdinToCommand(&.{ "wl-copy", "--type", "text/plain;charset=utf-8" }, text)) return;
        }
        if (std.c.getenv("DISPLAY") != null) {
            if (exec.writeStdinToCommand(&.{ "xclip", "-selection", "clipboard", "-in" }, text)) return;
            if (exec.writeStdinToCommand(&.{ "xsel", "--clipboard", "--input" }, text)) return;
        }
    }

    pub fn paste(self: *Clipboard, allocator: std.mem.Allocator) ![]u8 {
        if (comptime builtin.os.tag == .macos) {
            if (exec.readStdoutFromCommand(allocator, &.{"pbpaste"}, 1024 * 1024)) |out| {
                return out;
            }
        }
        if (std.c.getenv("WAYLAND_DISPLAY") != null) {
            if (exec.readStdoutFromCommand(allocator, &.{ "wl-paste", "--no-newline" }, 1024 * 1024)) |out| {
                return out;
            }
        }
        if (std.c.getenv("DISPLAY") != null) {
            if (exec.readStdoutFromCommand(allocator, &.{ "xclip", "-selection", "clipboard", "-out" }, 1024 * 1024)) |out| {
                return out;
            }
            if (exec.readStdoutFromCommand(allocator, &.{ "xsel", "--clipboard", "--output" }, 1024 * 1024)) |out| {
                return out;
            }
        }
        return allocator.dupe(u8, self.internal.items);
    }
};

fn emitOsc52(allocator: std.mem.Allocator, text: []const u8) !void {
    const encoder = std.base64.standard.Encoder;
    const enc_len = encoder.calcSize(text.len);
    const b64 = try allocator.alloc(u8, enc_len);
    defer allocator.free(b64);
    _ = encoder.encode(b64, text);

    var seq = std.ArrayList(u8).empty;
    defer seq.deinit(allocator);
    try seq.appendSlice(allocator, "\x1b]52;c;");
    try seq.appendSlice(allocator, b64);
    try seq.append(allocator, 0x07);
    term.writeStdout(seq.items) catch {};
}
