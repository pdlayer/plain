const std = @import("std");
const posix = std.posix;
const editor_mod = @import("editor.zig");

const version_str = "plain 0.5.3\n";
const help_str =
    \\plain — minimal tiling TUI editor (micro-like controls, acme-like layout)
    \\
    \\Usage:
    \\  plain [--resume] [file_or_dir ...]
    \\  cmd | plain
    \\
    \\Shortcuts:
    \\  Ctrl+S          Save active pane
    \\  Ctrl+C/X/V      Copy / Cut / Paste (system clipboard + OSC 52)
    \\  Ctrl+Z/Y        Undo / Redo (grouped by word/action)
    \\  Ctrl+F          Find in active pane (highlights all matches)
    \\  Alt+F           Search word under cursor without opening Find bar
    \\  Alt+G           Built-in project search into +Search
    \\  F3 / Shift+F3   Next / previous match (also Alt+N / Alt+P)
    \\  Ctrl+H / Alt+H  Find & Replace (Tab: switch, Enter: next, Ctrl+A: all)
    \\  Ctrl+G          Go to line[:col]
    \\  Ctrl+/          Toggle line/block comment
    \\  Alt+= / Alt+-   Increment / decrement number under cursor
    \\  Alt+D           Zerox: open live shared view of active pane
    \\  Alt+V           Diff unsaved changes against disk into +Diff
    \\  F12 / Alt+.     Go to definition (in-process + ctags fallback)
    \\  Alt+M           Outline: list functions/types of current file (+Outline)
    \\  Alt+[ / Alt+]   Jump back / forward in location history
    \\  Ctrl+P          Pipe selection (or whole buffer) through shell command
    \\  Ctrl+Backspace  Delete word backward (also Alt+Backspace)
    \\  Ctrl+D          Duplicate line or selection
    \\  Ctrl+K          Delete current line(s)
    \\  Tab / Shift+Tab Indent / outdent (in tag: Tab completes file paths)
    \\  Ctrl+A          Select all
    \\  Ctrl+N          New pane in current column
    \\  Ctrl+W          Close active pane (press twice if unsaved)
    \\  Ctrl+L          Toggle ghost line numbers
    \\  Ctrl+Q          Exit (press twice if unsaved)
    \\  Ctrl+Click      Open file/dir under cursor (supports path:line:col)
    \\  Alt+O / Ctrl+O  Open file/dir under cursor
    \\  Alt+Enter       Run command (+Output), |cmd (pipe), <cmd (insert), >cmd (send)
    \\  Alt+Arrows      Move focus between panes and columns
    \\  Alt+Shift+L/R   Move active pane to adjacent column
    \\  Ctrl+Up/Down    Move current line(s) up / down (or Alt+Shift+Up/Down)
    \\  Alt+R           Reload active file from disk
    \\  Alt+S           Toggle syntax highlighting
    \\  Alt+T           Toggle focus between pane tag and body
    \\
    \\Tag commands:
    \\  Watch <cmd>     Re-run <cmd> into +Output on every Save (bare 'Watch' disables)
    \\  Diff            Show built-in unified diff against disk in +Diff
    \\  Outline         List functions and types in current file (+Outline)
    \\  Dump / Load     Save or restore session layout
    \\  Zerox           Open a second live view of the current buffer
    \\
    \\Mouse:
    \\  LMB + RMB       Save active pane (either order)
    \\  LMB + MMB       Cut selection / line (either order)
    \\  RMB + MMB       Paste at cursor (either order)
    \\  Right Click     Open file/dir under cursor (supports path:line:col)
    \\  Middle Click    Run command, |cmd, <cmd, >cmd, or tag command
    \\  Drag header     Resize pane height vertically within its column
    \\  Drag separator  Resize adjacent columns horizontally
    \\
;

pub fn main(init: std.process.Init) !void {
    const allocator = std.heap.c_allocator;

    var args_it = std.process.Args.Iterator.init(init.minimal.args);
    _ = args_it.next(); // program name

    var files = std.ArrayList([]const u8).empty;
    defer files.deinit(allocator);
    var resume_session = false;

    while (args_it.next()) |arg| {
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            try std.Io.File.stdout().writeStreamingAll(init.io, help_str);
            return;
        }
        if (std.mem.eql(u8, arg, "-v") or std.mem.eql(u8, arg, "--version")) {
            try std.Io.File.stdout().writeStreamingAll(init.io, version_str);
            return;
        }
        if (std.mem.eql(u8, arg, "-r") or std.mem.eql(u8, arg, "--resume")) {
            resume_session = true;
            continue;
        }
        try files.append(allocator, arg);
    }

    var stdin_owned: ?[]u8 = null;
    defer if (stdin_owned) |buf| allocator.free(buf);
    if (std.c.isatty(posix.STDIN_FILENO) == 0) {
        stdin_owned = try readAllStdin(allocator, 32 * 1024 * 1024);
    }

    var ed = try editor_mod.Editor.init(allocator, init.io, files.items, stdin_owned, resume_session);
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

test {
    _ = @import("term.zig");
    _ = @import("screen.zig");
    _ = @import("buffer.zig");
    _ = @import("clipboard.zig");
    _ = @import("exec.zig");
    _ = @import("layout.zig");
    _ = @import("recovery.zig");
    _ = @import("syntax.zig");
    _ = @import("diff.zig");
    _ = @import("config.zig");
    _ = @import("session.zig");
    _ = @import("symbols.zig");
    _ = @import("editor.zig");
}
