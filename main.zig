const std = @import("std");
const posix = std.posix;
const editor_mod = @import("editor.zig");

const version_str = "plain 0.4.1\n";
const help_str =
    \\plain — minimal tiling TUI editor (micro-like controls, acme-like layout)
    \\
    \\Usage:
    \\  plain [file_or_dir ...]
    \\  cmd | plain
    \\
    \\Shortcuts:
    \\  Ctrl+S          Save active pane
    \\  Ctrl+C/X/V      Copy / Cut / Paste (system clipboard + OSC 52)
    \\  Ctrl+Z/Y        Undo / Redo (grouped by word/action)
    \\  Ctrl+F          Find in active pane (highlights all matches)
    \\  Alt+F           Search word under cursor without opening Find bar
    \\  F3 / Shift+F3   Next / previous match (also Alt+N / Alt+P)
    \\  Ctrl+H / Alt+H  Find & Replace (Tab: switch, Enter: next, Ctrl+A: all)
    \\  Ctrl+G          Go to line[:col]
    \\  Ctrl+/          Toggle line/block comment
    \\  Alt+= / Alt+-   Increment / decrement number under cursor
    \\  Alt+D           Zerox: clone active pane (or run 'Zerox' in tag)
    \\  Ctrl+P          Pipe selection (or whole buffer) through shell command
    \\  Ctrl+Backspace  Delete word backward (also Alt+Backspace)
    \\  Ctrl+D          Duplicate line or selection
    \\  Ctrl+K          Delete current line(s)
    \\  Tab / Shift+Tab Indent / outdent (in tag: Tab completes file paths)
    \\  Ctrl+A          Select all
    \\  Ctrl+N          New pane in current column
    \\  Ctrl+W          Close active pane (press twice if unsaved)
    \\  Ctrl+L          Toggle line numbers
    \\  Ctrl+Q          Exit (press twice if unsaved)
    \\  Ctrl+Click      Open file/dir under cursor (supports path:line:col)
    \\  Alt+O / Ctrl+O  Open file/dir under cursor
    \\  Alt+Enter       Run command into +Output (prefix with '|' to pipe)
    \\  Middle Click    Run selected command or word (prefix with '|' to pipe)
    \\  Alt+Arrows      Move focus between panes and columns
    \\  Alt+Shift+L/R   Move active pane to adjacent column
    \\  Ctrl+Up/Down    Move current line(s) up / down (or Alt+Shift+Up/Down)
    \\  Alt+R           Reload active file from disk
    \\  Alt+S           Toggle syntax highlighting
    \\  Alt+T           Toggle focus between pane tag and body
    \\
    \\Mouse:
    \\  LMB + RMB       Save active pane (either order)
    \\  LMB + MMB       Cut selection / line (either order)
    \\  RMB + MMB       Paste at cursor (either order)
    \\  Right Click     Open file/dir under cursor (supports path:line:col)
    \\  Middle Click    Run selected command or word (prefix with '|' to pipe)
    \\
;

pub fn main(init: std.process.Init) !void {
    const allocator = std.heap.c_allocator;

    var args_it = std.process.Args.Iterator.init(init.minimal.args);
    _ = args_it.next(); // program name

    var files = std.ArrayList([]const u8).empty;
    defer files.deinit(allocator);

    while (args_it.next()) |arg| {
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            try writeFileAll(init.io, std.Io.File.stdout(), help_str);
            return;
        }
        if (std.mem.eql(u8, arg, "-v") or std.mem.eql(u8, arg, "--version")) {
            try writeFileAll(init.io, std.Io.File.stdout(), version_str);
            return;
        }
        try files.append(allocator, arg);
    }

    var stdin_owned: ?[]u8 = null;
    defer if (stdin_owned) |buf| allocator.free(buf);
    if (std.c.isatty(posix.STDIN_FILENO) == 0) {
        stdin_owned = try readAllStdin(allocator, 32 * 1024 * 1024);
    }

    var ed = try editor_mod.Editor.init(allocator, init.io, files.items, stdin_owned);
    defer ed.deinit();

    try ed.run();
}

fn readAllStdin(allocator: std.mem.Allocator, max_bytes: usize) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    var buf: [4096]u8 = undefined;
    while (out.items.len < max_bytes) {
        const n = std.c.read(posix.STDIN_FILENO, &buf, buf.len);
        if (n <= 0) break;
        const take = @min(@as(usize, @intCast(n)), max_bytes - out.items.len);
        try out.appendSlice(allocator, buf[0..take]);
    }
    return out.toOwnedSlice(allocator);
}

fn writeFileAll(io: std.Io, file: std.Io.File, data: []const u8) !void {
    var buf: [4096]u8 = undefined;
    var writer = file.writer(io, &buf);
    try writer.interface.writeAll(data);
    try writer.interface.flush();
}

test {
    _ = @import("term.zig");
    _ = @import("screen.zig");
    _ = @import("buffer.zig");
    _ = @import("clipboard.zig");
    _ = @import("exec.zig");
    _ = @import("layout.zig");
    _ = @import("recovery.zig");
    _ = @import("syntax.zig");
    _ = @import("editor.zig");
}
