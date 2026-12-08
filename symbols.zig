const std = @import("std");
const syntax = @import("syntax.zig");

pub const SymbolHit = struct {
    path: []u8,
    line: usize, // 0-based
    col: usize, // 0-based
    preview: []u8,

    pub fn deinit(self: *SymbolHit, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        allocator.free(self.preview);
    }
};

pub const LineMatch = struct {
    name: []const u8,
    col: usize,
    is_outline: bool,
};

/// Checks if `line` defines a symbol in `lang`.
/// Returns the symbol name, its 0-based byte column, and whether it belongs in Outline.
pub fn extractDefinition(lang: syntax.Language, line: []const u8) ?LineMatch {
    if (line.len == 0) return null;
    const indent = skipSpaces(line, 0);
    if (indent >= line.len) return null;
    const rest = line[indent..];

    return switch (lang) {
        .zig => extractZig(line, indent, rest),
        .rust => extractRust(line, indent, rest),
        .c => extractC(line, indent, rest),
        .python => extractPython(line, indent, rest),
        .go => extractGo(line, indent, rest),
        .js => extractJs(line, indent, rest),
        .shell => extractShell(line, indent, rest),
        .makefile => extractMakefile(line, indent, rest),
        .nix => extractNix(line, indent, rest),
        .sql => extractSql(line, indent, rest),
        .toml => extractToml(line, indent, rest),
        .yaml => extractYaml(line, indent, rest),
        .markdown => extractMarkdown(line, indent, rest),
        else => null,
    };
}

fn extractZig(line: []const u8, indent: usize, rest: []const u8) ?LineMatch {
    if (std.mem.startsWith(u8, rest, "//")) return null;
    var p = indent;
    // Optional modifiers: pub, inline, extern, export, comptime
    while (true) {
        const w = readIdent(line, p) orelse break;
        if (std.mem.eql(u8, w, "pub") or
            std.mem.eql(u8, w, "inline") or
            std.mem.eql(u8, w, "export") or
            std.mem.eql(u8, w, "comptime"))
        {
            p = skipSpaces(line, p + w.len);
            continue;
        }
        if (std.mem.eql(u8, w, "extern")) {
            p = skipSpaces(line, p + w.len);
            // Skip optional ABI string like extern "c"
            if (p < line.len and line[p] == '"') {
                p += 1;
                while (p < line.len and line[p] != '"') : (p += 1) {}
                if (p < line.len) p += 1;
                p = skipSpaces(line, p);
            }
            continue;
        }
        break;
    }

    const kw = readIdent(line, p) orelse return null;
    if (std.mem.eql(u8, kw, "fn")) {
        const name_pos = skipSpaces(line, p + kw.len);
        const name = readIdent(line, name_pos) orelse return null;
        return .{ .name = name, .col = name_pos, .is_outline = true };
    }
    if (std.mem.eql(u8, kw, "const") or std.mem.eql(u8, kw, "var")) {
        const name_pos = skipSpaces(line, p + kw.len);
        const name = readIdent(line, name_pos) orelse return null;
        // Outline top-level types (struct/enum/union/error) or pub consts
        const is_type_def = std.mem.indexOf(u8, line[name_pos..], "struct") != null or
            std.mem.indexOf(u8, line[name_pos..], "enum") != null or
            std.mem.indexOf(u8, line[name_pos..], "union") != null or
            std.mem.indexOf(u8, line[name_pos..], "error{") != null;
        return .{ .name = name, .col = name_pos, .is_outline = (indent == 0 and is_type_def) };
    }
    return null;
}

fn extractRust(line: []const u8, indent: usize, rest: []const u8) ?LineMatch {
    if (std.mem.startsWith(u8, rest, "//")) return null;
    var p = indent;
    while (true) {
        const w = readIdent(line, p) orelse break;
        if (std.mem.eql(u8, w, "pub")) {
            p += w.len;
            if (p < line.len and line[p] == '(') {
                while (p < line.len and line[p] != ')') : (p += 1) {}
                if (p < line.len) p += 1;
            }
            p = skipSpaces(line, p);
            continue;
        }
        if (std.mem.eql(u8, w, "async") or std.mem.eql(u8, w, "unsafe") or
            std.mem.eql(u8, w, "const") or std.mem.eql(u8, w, "extern") or
            std.mem.eql(u8, w, "default"))
        {
            p = skipSpaces(line, p + w.len);
            if (p < line.len and line[p] == '"') {
                p += 1;
                while (p < line.len and line[p] != '"') : (p += 1) {}
                if (p < line.len) p += 1;
                p = skipSpaces(line, p);
            }
            continue;
        }
        break;
    }

    const kw = readIdent(line, p) orelse return null;
    if (std.mem.eql(u8, kw, "fn") or std.mem.eql(u8, kw, "struct") or
        std.mem.eql(u8, kw, "enum") or std.mem.eql(u8, kw, "trait") or
        std.mem.eql(u8, kw, "type") or std.mem.eql(u8, kw, "mod") or
        std.mem.eql(u8, kw, "static"))
    {
        const name_pos = skipSpaces(line, p + kw.len);
        const name = readIdent(line, name_pos) orelse return null;
        return .{ .name = name, .col = name_pos, .is_outline = true };
    }
    if (std.mem.eql(u8, kw, "macro_rules")) {
        var q = p + kw.len;
        if (q < line.len and line[q] == '!') q += 1;
        const name_pos = skipSpaces(line, q);
        const name = readIdent(line, name_pos) orelse return null;
        return .{ .name = name, .col = name_pos, .is_outline = true };
    }
    return null;
}

fn extractC(line: []const u8, indent: usize, rest: []const u8) ?LineMatch {
    if (std.mem.startsWith(u8, rest, "//") or std.mem.startsWith(u8, rest, "/*")) return null;

    if (rest[0] == '#') {
        const after_hash = skipSpaces(line, indent + 1);
        const dir = readIdent(line, after_hash) orelse return null;
        if (std.mem.eql(u8, dir, "define")) {
            const name_pos = skipSpaces(line, after_hash + dir.len);
            const name = readIdent(line, name_pos) orelse return null;
            return .{ .name = name, .col = name_pos, .is_outline = true };
        }
        return null;
    }

    if (indent == 0) {
        const first = readIdent(line, 0) orelse return null;
        if (std.mem.eql(u8, first, "struct") or std.mem.eql(u8, first, "enum") or
            std.mem.eql(u8, first, "union") or std.mem.eql(u8, first, "class") or
            std.mem.eql(u8, first, "namespace"))
        {
            const name_pos = skipSpaces(line, first.len);
            const name = readIdent(line, name_pos) orelse return null;
            if (std.mem.indexOfScalar(u8, line[name_pos..], '{') != null) {
                return .{ .name = name, .col = name_pos, .is_outline = true };
            }
        }

        // Top-level C function definition: has '(' and does not end with ';'
        const trimmed_end = std.mem.trimEnd(u8, line, " \t\r");
        if (trimmed_end.len > 0 and trimmed_end[trimmed_end.len - 1] != ';') {
            if (std.mem.indexOfScalar(u8, line, '(')) |paren| {
                if (paren > 0) {
                    var end = paren;
                    while (end > 0 and (line[end - 1] == ' ' or line[end - 1] == '\t')) : (end -= 1) {}
                    var start = end;
                    while (start > 0 and isIdentContinue(line[start - 1])) : (start -= 1) {}
                    if (end > start and isIdentStart(line[start])) {
                        const name = line[start..end];
                        if (!std.mem.eql(u8, name, "if") and !std.mem.eql(u8, name, "for") and
                            !std.mem.eql(u8, name, "while") and !std.mem.eql(u8, name, "switch") and
                            !std.mem.eql(u8, name, "return"))
                        {
                            return .{ .name = name, .col = start, .is_outline = true };
                        }
                    }
                }
            }
        }
    }
    return null;
}

fn extractPython(line: []const u8, indent: usize, rest: []const u8) ?LineMatch {
    if (rest[0] == '#') return null;
    var p = indent;
    const kw1 = readIdent(line, p) orelse return null;
    if (std.mem.eql(u8, kw1, "async")) {
        p = skipSpaces(line, p + kw1.len);
    }
    const kw = readIdent(line, p) orelse return null;
    if (std.mem.eql(u8, kw, "def") or std.mem.eql(u8, kw, "class")) {
        const name_pos = skipSpaces(line, p + kw.len);
        const name = readIdent(line, name_pos) orelse return null;
        return .{ .name = name, .col = name_pos, .is_outline = true };
    }
    // Top-level assignment: FOO = ...
    if (indent == 0) {
        const after = skipSpaces(line, kw.len);
        if (after < line.len and line[after] == '=' and (after + 1 >= line.len or line[after + 1] != '=')) {
            return .{ .name = kw, .col = 0, .is_outline = false };
        }
    }
    return null;
}

fn extractGo(line: []const u8, indent: usize, rest: []const u8) ?LineMatch {
    if (std.mem.startsWith(u8, rest, "//")) return null;
    const kw = readIdent(line, indent) orelse return null;
    if (std.mem.eql(u8, kw, "func")) {
        var p = skipSpaces(line, indent + kw.len);
        // Optional receiver: func (r *Recv) Name(
        if (p < line.len and line[p] == '(') {
            while (p < line.len and line[p] != ')') : (p += 1) {}
            if (p < line.len) p += 1;
            p = skipSpaces(line, p);
        }
        const name = readIdent(line, p) orelse return null;
        return .{ .name = name, .col = p, .is_outline = true };
    }
    if (std.mem.eql(u8, kw, "type") or std.mem.eql(u8, kw, "const") or std.mem.eql(u8, kw, "var")) {
        const name_pos = skipSpaces(line, indent + kw.len);
        const name = readIdent(line, name_pos) orelse return null;
        return .{ .name = name, .col = name_pos, .is_outline = std.mem.eql(u8, kw, "type") };
    }
    return null;
}

fn extractJs(line: []const u8, indent: usize, rest: []const u8) ?LineMatch {
    if (std.mem.startsWith(u8, rest, "//")) return null;
    var p = indent;
    while (true) {
        const w = readIdent(line, p) orelse break;
        if (std.mem.eql(u8, w, "export") or std.mem.eql(u8, w, "default") or std.mem.eql(u8, w, "async") or std.mem.eql(u8, w, "declare")) {
            p = skipSpaces(line, p + w.len);
            continue;
        }
        break;
    }
    const kw = readIdent(line, p) orelse return null;
    if (std.mem.eql(u8, kw, "function") or std.mem.eql(u8, kw, "class") or
        std.mem.eql(u8, kw, "interface") or std.mem.eql(u8, kw, "type") or std.mem.eql(u8, kw, "enum"))
    {
        var name_pos = skipSpaces(line, p + kw.len);
        if (name_pos < line.len and line[name_pos] == '*') name_pos = skipSpaces(line, name_pos + 1);
        const name = readIdent(line, name_pos) orelse return null;
        return .{ .name = name, .col = name_pos, .is_outline = true };
    }
    if (std.mem.eql(u8, kw, "const") or std.mem.eql(u8, kw, "let") or std.mem.eql(u8, kw, "var")) {
        const name_pos = skipSpaces(line, p + kw.len);
        const name = readIdent(line, name_pos) orelse return null;
        const is_fn = std.mem.indexOf(u8, line[name_pos..], "=>") != null or
            std.mem.indexOf(u8, line[name_pos..], "function") != null;
        return .{ .name = name, .col = name_pos, .is_outline = (indent == 0 and is_fn) };
    }
    return null;
}

fn extractShell(line: []const u8, indent: usize, rest: []const u8) ?LineMatch {
    if (rest[0] == '#') return null;
    const kw = readIdent(line, indent) orelse return null;
    if (std.mem.eql(u8, kw, "function")) {
        const name_pos = skipSpaces(line, indent + kw.len);
        const name = readIdent(line, name_pos) orelse return null;
        return .{ .name = name, .col = name_pos, .is_outline = true };
    }
    const after = skipSpaces(line, indent + kw.len);
    if (after + 1 < line.len and line[after] == '(' and line[after + 1] == ')') {
        return .{ .name = kw, .col = indent, .is_outline = true };
    }
    if (indent == 0 and after < line.len and line[after] == '=') {
        return .{ .name = kw, .col = 0, .is_outline = false };
    }
    return null;
}

fn extractMakefile(line: []const u8, indent: usize, rest: []const u8) ?LineMatch {
    if (indent > 0 or rest[0] == '#') return null;
    const name = readIdent(line, 0) orelse return null;
    const after = skipSpaces(line, name.len);
    if (after < line.len and line[after] == ':') {
        return .{ .name = name, .col = 0, .is_outline = true };
    }
    if (after < line.len and line[after] == '=') {
        return .{ .name = name, .col = 0, .is_outline = false };
    }
    return null;
}

fn extractNix(line: []const u8, indent: usize, rest: []const u8) ?LineMatch {
    if (rest[0] == '#') return null;
    const name = readIdent(line, indent) orelse return null;
    const after = skipSpaces(line, indent + name.len);
    if (after < line.len and line[after] == '=' and (after + 1 >= line.len or line[after + 1] != '=')) {
        return .{ .name = name, .col = indent, .is_outline = (indent <= 2) };
    }
    return null;
}

fn extractSql(line: []const u8, indent: usize, rest: []const u8) ?LineMatch {
    if (std.mem.startsWith(u8, rest, "--")) return null;
    const kw = readIdent(line, indent) orelse return null;
    if (!std.ascii.eqlIgnoreCase(kw, "CREATE")) return null;
    var p = skipSpaces(line, indent + kw.len);
    while (p < line.len) {
        const w = readIdent(line, p) orelse return null;
        p = skipSpaces(line, p + w.len);
        if (std.ascii.eqlIgnoreCase(w, "TABLE") or std.ascii.eqlIgnoreCase(w, "VIEW") or
            std.ascii.eqlIgnoreCase(w, "FUNCTION") or std.ascii.eqlIgnoreCase(w, "PROCEDURE") or
            std.ascii.eqlIgnoreCase(w, "INDEX"))
        {
            const next = readIdent(line, p) orelse return null;
            if (std.ascii.eqlIgnoreCase(next, "IF")) {
                // Skip IF NOT EXISTS
                p = skipSpaces(line, p + next.len);
                if (readIdent(line, p)) |n2| p = skipSpaces(line, p + n2.len);
                if (readIdent(line, p)) |n3| p = skipSpaces(line, p + n3.len);
            }
            const name = readIdent(line, p) orelse return null;
            return .{ .name = name, .col = p, .is_outline = true };
        }
    }
    return null;
}

fn extractToml(line: []const u8, indent: usize, rest: []const u8) ?LineMatch {
    if (rest[0] == '#') return null;
    if (rest[0] == '[') {
        const s = indent + 1 + @as(usize, if (indent + 1 < line.len and line[indent + 1] == '[') 1 else 0);
        const end = std.mem.indexOfScalarPos(u8, line, s, ']') orelse return null;
        if (end > s) return .{ .name = line[s..end], .col = s, .is_outline = true };
    }
    return null;
}

fn extractYaml(line: []const u8, indent: usize, rest: []const u8) ?LineMatch {
    if (indent > 0 or rest[0] == '#') return null;
    const name = readIdent(line, 0) orelse return null;
    if (name.len < line.len and line[name.len] == ':') {
        return .{ .name = name, .col = 0, .is_outline = true };
    }
    return null;
}

fn extractMarkdown(line: []const u8, indent: usize, rest: []const u8) ?LineMatch {
    if (rest[0] != '#') return null;
    var p = indent;
    while (p < line.len and line[p] == '#') : (p += 1) {}
    p = skipSpaces(line, p);
    if (p < line.len) {
        return .{ .name = std.mem.trimEnd(u8, line[p..], " \t\r"), .col = p, .is_outline = true };
    }
    return null;
}

/// Collects all outline symbols in a single buffer.
pub fn collectOutline(
    allocator: std.mem.Allocator,
    path: []const u8,
    data: []const u8,
    out: *std.ArrayList(SymbolHit),
) !void {
    const lang = syntax.detectLanguage(path);
    if (lang == .none) return;

    var line_num: usize = 0;
    var start: usize = 0;
    while (start <= data.len) {
        const nl = std.mem.indexOfScalarPos(u8, data, start, '\n');
        const end = nl orelse data.len;
        const line = data[start..end];

        if (extractDefinition(lang, line)) |m| {
            if (m.is_outline) {
                const trimmed = std.mem.trim(u8, line, " \t\r");
                const prev = if (trimmed.len > 140) trimmed[0..140] else trimmed;
                try out.append(allocator, .{
                    .path = try allocator.dupe(u8, path),
                    .line = line_num,
                    .col = m.col,
                    .preview = try allocator.dupe(u8, prev),
                });
            }
        }

        if (nl) |pos| {
            start = pos + 1;
            line_num += 1;
        } else break;
    }
}

/// Finds definitions of `symbol` in a single buffer's text.
pub fn findInText(
    allocator: std.mem.Allocator,
    path: []const u8,
    data: []const u8,
    symbol: []const u8,
    out: *std.ArrayList(SymbolHit),
) !void {
    const lang = syntax.detectLanguage(path);
    if (lang == .none or symbol.len == 0) return;

    var line_num: usize = 0;
    var start: usize = 0;
    while (start <= data.len) {
        const nl = std.mem.indexOfScalarPos(u8, data, start, '\n');
        const end = nl orelse data.len;
        const line = data[start..end];

        if (std.mem.indexOf(u8, line, symbol) != null) {
            if (extractDefinition(lang, line)) |m| {
                if (std.mem.eql(u8, m.name, symbol)) {
                    const trimmed = std.mem.trim(u8, line, " \t\r");
                    const prev = if (trimmed.len > 140) trimmed[0..140] else trimmed;
                    try out.append(allocator, .{
                        .path = try allocator.dupe(u8, path),
                        .line = line_num,
                        .col = m.col,
                        .preview = try allocator.dupe(u8, prev),
                    });
                }
            }
        }

        if (nl) |pos| {
            start = pos + 1;
            line_num += 1;
        } else break;
    }
}

/// Optional ctags lookup: if a `tags` file exists in cwd, searches for exact `symbol` matches.
pub fn findInCtags(
    allocator: std.mem.Allocator,
    io: std.Io,
    symbol: []const u8,
    out: *std.ArrayList(SymbolHit),
) !void {
    const file = std.Io.Dir.cwd().openFile(io, "tags", .{}) catch return;
    defer file.close(io);

    var raw = std.ArrayList(u8).empty;
    defer raw.deinit(allocator);
    var buf: [8192]u8 = undefined;
    var reader = file.reader(io, &buf);
    while (raw.items.len < 16 * 1024 * 1024) {
        const chunk = reader.interface.take(4096) catch |err| switch (err) {
            error.EndOfStream => {
                const rem = reader.interface.buffered();
                if (rem.len > 0) {
                    try raw.appendSlice(allocator, rem);
                    reader.interface.toss(rem.len);
                }
                break;
            },
            else => return,
        };
        try raw.appendSlice(allocator, chunk);
    }

    var it = std.mem.splitScalar(u8, raw.items, '\n');
    while (it.next()) |line| {
        if (line.len == 0 or line[0] == '!') continue;
        var fields = std.mem.splitScalar(u8, line, '\t');
        const name = fields.next() orelse continue;
        if (!std.mem.eql(u8, name, symbol)) continue;
        const fpath = fields.next() orelse continue;
        const addr_full = fields.next() orelse continue;
        const addr = if (std.mem.indexOf(u8, addr_full, ";\"")) |semi| addr_full[0..semi] else addr_full;

        var line_num: usize = 0;
        if (std.fmt.parseInt(usize, addr, 10)) |n| {
            line_num = if (n > 0) n - 1 else 0;
        } else |_| {
            // Pattern like /^...$/
            if (addr.len >= 2 and addr[0] == '/') {
                var pat = addr[1..];
                if (std.mem.lastIndexOfScalar(u8, pat, '/')) |end_s| pat = pat[0..end_s];
                if (pat.len > 0 and pat[0] == '^') pat = pat[1..];
                if (pat.len > 0 and pat[pat.len - 1] == '$') pat = pat[0 .. pat.len - 1];
                line_num = locatePatternInFile(allocator, io, fpath, pat) orelse 0;
            }
        }

        try out.append(allocator, .{
            .path = try allocator.dupe(u8, fpath),
            .line = line_num,
            .col = 0,
            .preview = try allocator.dupe(u8, std.mem.trim(u8, addr, " \t\r")),
        });
        if (out.items.len >= 64) break;
    }
}

fn locatePatternInFile(allocator: std.mem.Allocator, io: std.Io, path: []const u8, pat: []const u8) ?usize {
    if (pat.len == 0) return null;
    const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer file.close(io);

    var raw = std.ArrayList(u8).empty;
    defer raw.deinit(allocator);
    var buf: [8192]u8 = undefined;
    var reader = file.reader(io, &buf);
    while (raw.items.len < 4 * 1024 * 1024) {
        const chunk = reader.interface.take(4096) catch |err| switch (err) {
            error.EndOfStream => {
                const rem = reader.interface.buffered();
                if (rem.len > 0) {
                    raw.appendSlice(allocator, rem) catch return null;
                    reader.interface.toss(rem.len);
                }
                break;
            },
            else => return null,
        };
        raw.appendSlice(allocator, chunk) catch return null;
    }

    var line_num: usize = 0;
    var it = std.mem.splitScalar(u8, raw.items, '\n');
    while (it.next()) |l| : (line_num += 1) {
        if (std.mem.indexOf(u8, l, pat) != null) return line_num;
    }
    return null;
}

/// Searches the project directory recursively in pure Zig for definitions of `symbol`.
pub fn findInProject(
    allocator: std.mem.Allocator,
    io: std.Io,
    symbol: []const u8,
    skip_path: []const u8,
    out: *std.ArrayList(SymbolHit),
) !void {
    try scanDir(allocator, io, ".", symbol, skip_path, 0, out);
}

fn scanDir(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir_path: []const u8,
    symbol: []const u8,
    skip_path: []const u8,
    depth: usize,
    out: *std.ArrayList(SymbolHit),
) !void {
    if (depth > 16 or out.items.len >= 64) return;
    const cwd = std.Io.Dir.cwd();
    var dir = cwd.openDir(io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(io);

    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (out.items.len >= 64) break;
        if (entry.kind == .directory) {
            if (shouldSkipDir(entry.name)) continue;
            const sub = if (std.mem.eql(u8, dir_path, "."))
                try allocator.dupe(u8, entry.name)
            else
                try std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir_path, entry.name });
            defer allocator.free(sub);
            try scanDir(allocator, io, sub, symbol, skip_path, depth + 1, out);
        } else if (entry.kind == .file) {
            const fpath = if (std.mem.eql(u8, dir_path, "."))
                try allocator.dupe(u8, entry.name)
            else
                try std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir_path, entry.name });
            defer allocator.free(fpath);
            if (skip_path.len > 0 and std.mem.eql(u8, fpath, skip_path)) continue;
            if (syntax.detectLanguage(fpath) == .none) continue;

            const st = cwd.statFile(io, fpath, .{}) catch continue;
            if (st.size == 0 or st.size > 2 * 1024 * 1024) continue;

            const file = cwd.openFile(io, fpath, .{}) catch continue;
            defer file.close(io);

            var content = std.ArrayList(u8).empty;
            defer content.deinit(allocator);
            var buf: [8192]u8 = undefined;
            var reader = file.reader(io, &buf);
            while (true) {
                const chunk = reader.interface.take(4096) catch |err| switch (err) {
                    error.EndOfStream => {
                        const rem = reader.interface.buffered();
                        if (rem.len > 0) {
                            try content.appendSlice(allocator, rem);
                            reader.interface.toss(rem.len);
                        }
                        break;
                    },
                    else => break,
                };
                try content.appendSlice(allocator, chunk);
            }
            try findInText(allocator, fpath, content.items, symbol, out);
        }
    }
}

fn shouldSkipDir(name: []const u8) bool {
    return std.mem.eql(u8, name, ".git") or
        std.mem.eql(u8, name, ".zig-cache") or
        std.mem.eql(u8, name, "zig-out") or
        std.mem.eql(u8, name, "target") or
        std.mem.eql(u8, name, "node_modules") or
        std.mem.eql(u8, name, ".cache") or
        std.mem.eql(u8, name, "bldroot");
}

fn skipSpaces(s: []const u8, start: usize) usize {
    var i = start;
    while (i < s.len and (s[i] == ' ' or s[i] == '\t')) : (i += 1) {}
    return i;
}

fn readIdent(s: []const u8, start: usize) ?[]const u8 {
    if (start >= s.len or !isIdentStart(s[start])) return null;
    var end = start + 1;
    while (end < s.len and isIdentContinue(s[end])) : (end += 1) {}
    return s[start..end];
}

fn isIdentStart(ch: u8) bool {
    return std.ascii.isAlphabetic(ch) or ch == '_';
}

fn isIdentContinue(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

test "extractDefinition finds Zig, Rust, Python, and C definitions" {
    const z1 = extractDefinition(.zig, "pub fn actionSaveActive(self: *Editor) !void {").?;
    try std.testing.expectEqualStrings("actionSaveActive", z1.name);
    try std.testing.expect(z1.is_outline);

    const z2 = extractDefinition(.zig, "pub const SharedBuffer = struct {").?;
    try std.testing.expectEqualStrings("SharedBuffer", z2.name);
    try std.testing.expect(z2.is_outline);

    const r1 = extractDefinition(.rust, "    pub(crate) async fn handle_event(&mut self) {").?;
    try std.testing.expectEqualStrings("handle_event", r1.name);

    const p1 = extractDefinition(.python, "def build(self):").?;
    try std.testing.expectEqualStrings("build", p1.name);

    const c1 = extractDefinition(.c, "#define MAX_PATH 4096").?;
    try std.testing.expectEqualStrings("MAX_PATH", c1.name);

    const c2 = extractDefinition(.c, "static int parse_line(const char *s) {").?;
    try std.testing.expectEqualStrings("parse_line", c2.name);
}
