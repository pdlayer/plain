const std = @import("std");
const screen = @import("screen.zig");
const Style = screen.Style;

pub const Language = enum {
    none,
    zig,
    rust,
    c,
    python,
    shell,
    go,
    js,
    json,
    toml,
    yaml,
    markdown,
    makefile,
    nix,
    sql,
    diff,
};

pub const Token = enum(u8) {
    normal,
    keyword,      // declarations: fn, const, pub, struct, def, class
    control,      // branching/loops: if, else, for, while, switch, try, catch
    jump,         // exits/jumps: return, break, continue, unreachable, throw, goto
    type_name,    // types: u32, usize, void, String, Option
    enum_literal, // Zig .enum_val, booleans/null
    string,
    comment,
    number,
    preproc,
};

pub const LineState = enum {
    normal,
    block_comment, // /* ... */
    triple_double, // """ ... """
    triple_single, // ''' ... '''
};

pub const max_full_line_bytes: usize = 4096;

pub fn lineCommentPrefix(lang: Language) ?[]const u8 {
    return switch (lang) {
        .zig, .rust, .c, .go, .js, .json => "//",
        .python, .shell, .toml, .yaml, .makefile, .nix => "#",
        .sql => "--",
        .markdown, .diff, .none => null,
    };
}

pub fn prefersTabs(lang: Language) bool {
    return lang == .makefile or lang == .go;
}

pub fn styleForToken(tok: Token) Style {
    return switch (tok) {
        .normal => .{},
        .keyword => .{ .fg = .blue, .bold = true },
        .control => .{ .fg = .magenta, .bold = true },
        .jump => .{ .fg = .red, .bold = true },
        .type_name => .{ .fg = .yellow },
        .enum_literal => .{ .fg = .bright_magenta },
        .string => .{ .fg = .green },
        .comment => .{ .fg = .bright_black },
        .number => .{ .fg = .cyan },
        .preproc => .{ .fg = .bright_blue },
    };
}

pub fn detectLanguage(path: []const u8) Language {
    if (path.len == 0) return .none;
    const base = if (std.mem.lastIndexOfScalar(u8, path, '/')) |s| path[s + 1 ..] else path;
    if (base.len == 0) return .none;

    if (std.mem.eql(u8, base, "+Diff")) return .diff;
    if (std.mem.eql(u8, base, "Makefile") or
        std.mem.eql(u8, base, "BSDmakefile") or
        std.mem.eql(u8, base, "GNUmakefile") or
        std.mem.eql(u8, base, "makefile"))
        return .makefile;
    if (std.mem.eql(u8, base, "PKGBUILD") or
        std.mem.eql(u8, base, ".bashrc") or
        std.mem.eql(u8, base, ".zshrc") or
        std.mem.eql(u8, base, ".profile"))
        return .shell;

    const dot = std.mem.lastIndexOfScalar(u8, base, '.') orelse return .none;
    const ext = base[dot + 1 ..];

    if (std.mem.eql(u8, ext, "zig") or std.mem.eql(u8, ext, "zon")) return .zig;
    if (std.mem.eql(u8, ext, "rs")) return .rust;
    if (std.mem.eql(u8, ext, "c") or std.mem.eql(u8, ext, "h") or
        std.mem.eql(u8, ext, "cc") or std.mem.eql(u8, ext, "cpp") or
        std.mem.eql(u8, ext, "cxx") or std.mem.eql(u8, ext, "hpp") or
        std.mem.eql(u8, ext, "hh"))
        return .c;
    if (std.mem.eql(u8, ext, "py") or std.mem.eql(u8, ext, "pyi")) return .python;
    if (std.mem.eql(u8, ext, "sh") or std.mem.eql(u8, ext, "bash") or
        std.mem.eql(u8, ext, "zsh") or std.mem.eql(u8, ext, "fish"))
        return .shell;
    if (std.mem.eql(u8, ext, "go")) return .go;
    if (std.mem.eql(u8, ext, "js") or std.mem.eql(u8, ext, "mjs") or
        std.mem.eql(u8, ext, "cjs") or std.mem.eql(u8, ext, "ts") or
        std.mem.eql(u8, ext, "jsx") or std.mem.eql(u8, ext, "tsx"))
        return .js;
    if (std.mem.eql(u8, ext, "json") or std.mem.eql(u8, ext, "jsonc")) return .json;
    if (std.mem.eql(u8, ext, "toml") or std.mem.eql(u8, ext, "ini") or
        std.mem.eql(u8, ext, "cfg") or std.mem.eql(u8, ext, "conf"))
        return .toml;
    if (std.mem.eql(u8, ext, "yaml") or std.mem.eql(u8, ext, "yml")) return .yaml;
    if (std.mem.eql(u8, ext, "md") or std.mem.eql(u8, ext, "markdown")) return .markdown;
    if (std.mem.eql(u8, ext, "mk")) return .makefile;
    if (std.mem.eql(u8, ext, "nix")) return .nix;
    if (std.mem.eql(u8, ext, "sql")) return .sql;
    if (std.mem.eql(u8, ext, "diff") or std.mem.eql(u8, ext, "patch")) return .diff;

    return .none;
}

/// Scans lines [0..target_line) to compute the multi-line comment/string state entering `target_line`.
/// Caps total scanned bytes so huge minified files never stall rendering.
pub fn stateBeforeLine(lang: Language, data: []const u8, line_starts: []const usize, target_line: usize) LineState {
    if (lang == .none or target_line == 0) return .normal;
    const has_c_block = switch (lang) {
        .rust, .c, .go, .js, .nix, .sql => true,
        else => false,
    };
    const has_py_triple = (lang == .python);
    if (!has_c_block and !has_py_triple) return .normal;

    const limit = @min(target_line, line_starts.len);
    var state: LineState = .normal;
    var scanned_bytes: usize = 0;
    const max_scan_bytes: usize = 512 * 1024;
    var li: usize = 0;
    while (li < limit) : (li += 1) {
        const start = line_starts[li];
        var end = if (li + 1 < line_starts.len) line_starts[li + 1] else data.len;
        if (end > start and data[end - 1] == '\n') end -= 1;
        const line_len = end - start;
        if (line_len > max_full_line_bytes or scanned_bytes + line_len > max_scan_bytes) {
            return .normal;
        }
        scanned_bytes += line_len;
        state = advanceStateOnly(lang, data[start..end], state);
    }
    return state;
}

fn advanceStateOnly(lang: Language, line: []const u8, initial: LineState) LineState {
    var state = initial;
    var i: usize = 0;
    while (i < line.len) {
        switch (state) {
            .block_comment => {
                if (i + 1 < line.len and line[i] == '*' and line[i + 1] == '/') {
                    state = .normal;
                    i += 2;
                } else {
                    i += 1;
                }
            },
            .triple_double => {
                if (line[i] == '\\' and i + 1 < line.len) {
                    i += 2;
                } else if (i + 2 < line.len and line[i] == '"' and line[i + 1] == '"' and line[i + 2] == '"') {
                    state = .normal;
                    i += 3;
                } else {
                    i += 1;
                }
            },
            .triple_single => {
                if (line[i] == '\\' and i + 1 < line.len) {
                    i += 2;
                } else if (i + 2 < line.len and line[i] == '\'' and line[i + 1] == '\'' and line[i + 2] == '\'') {
                    state = .normal;
                    i += 3;
                } else {
                    i += 1;
                }
            },
            .normal => {
                if (lang == .python) {
                    if (line[i] == '#') return .normal;
                    if (i + 2 < line.len and line[i] == '"' and line[i + 1] == '"' and line[i + 2] == '"') {
                        state = .triple_double;
                        i += 3;
                        continue;
                    }
                    if (i + 2 < line.len and line[i] == '\'' and line[i + 1] == '\'' and line[i + 2] == '\'') {
                        state = .triple_single;
                        i += 3;
                        continue;
                    }
                } else {
                    if (i + 1 < line.len and line[i] == '/' and line[i + 1] == '/') return .normal;
                    if (lang == .sql and i + 1 < line.len and line[i] == '-' and line[i + 1] == '-') return .normal;
                    if (i + 1 < line.len and line[i] == '/' and line[i + 1] == '*') {
                        state = .block_comment;
                        i += 2;
                        continue;
                    }
                }
                if (line[i] == '"' or (line[i] == '\'' and lang != .rust)) {
                    const q = line[i];
                    i += 1;
                    while (i < line.len) {
                        if (line[i] == '\\' and i + 1 < line.len) {
                            i += 2;
                        } else if (line[i] == q) {
                            i += 1;
                            break;
                        } else {
                            i += 1;
                        }
                    }
                    continue;
                }
                i += 1;
            },
        }
    }
    return state;
}

/// Fills `out` (length == line.len) with a Token per byte of `line` and returns the LineState for the next line.
pub fn highlightLine(lang: Language, line: []const u8, initial: LineState, out: []Token) LineState {
    @memset(out, .normal);
    if (lang == .none or line.len == 0) return initial;

    if (lang == .markdown) {
        highlightMarkdown(line, out);
        return .normal;
    }
    if (lang == .diff) {
        if (std.mem.startsWith(u8, line, "+++") or std.mem.startsWith(u8, line, "---")) {
            @memset(out, .keyword);
        } else if (std.mem.startsWith(u8, line, "@@")) {
            @memset(out, .number);
        } else if (line[0] == '+') {
            @memset(out, .string);
        } else if (line[0] == '-') {
            @memset(out, .jump);
        }
        return .normal;
    }

    var state = initial;
    var i: usize = 0;

    const trimmed_start = skipSpaces(line, 0);
    if (state == .normal and trimmed_start < line.len) {
        if (lang == .c and line[trimmed_start] == '#') {
            var end = trimmed_start + 1;
            while (end < line.len and (isIdentContinue(line[end]) or line[end] == ' ' or line[end] == '\t')) : (end += 1) {
                if (end > trimmed_start + 1 and (line[end] == ' ' or line[end] == '\t')) break;
            }
            @memset(out[trimmed_start..end], .preproc);
            i = end;
        } else if (lang == .python and line[trimmed_start] == '@') {
            var end = trimmed_start + 1;
            while (end < line.len and (isIdentContinue(line[end]) or line[end] == '.')) : (end += 1) {}
            @memset(out[trimmed_start..end], .preproc);
            i = end;
        } else if (lang == .toml and line[trimmed_start] == '[') {
            var end = trimmed_start;
            while (end < line.len and line[end] != '#') : (end += 1) {}
            @memset(out[trimmed_start..end], .keyword);
            i = end;
        } else if (lang == .makefile) {
            if (std.mem.indexOfScalar(u8, line[trimmed_start..], ':')) |rel_col| {
                const col = trimmed_start + rel_col;
                if (std.mem.indexOfScalar(u8, line[trimmed_start..col], '=') == null and
                    line[trimmed_start] != '#' and line[0] != '\t')
                {
                    @memset(out[trimmed_start..col], .keyword);
                    i = col + 1;
                }
            }
        }
    }

    while (i < line.len) {
        if (state == .block_comment) {
            const start = i;
            while (i < line.len) {
                if (i + 1 < line.len and line[i] == '*' and line[i + 1] == '/') {
                    i += 2;
                    state = .normal;
                    break;
                }
                i += 1;
            }
            @memset(out[start..i], .comment);
            continue;
        }
        if (state == .triple_double or state == .triple_single) {
            const q: u8 = if (state == .triple_double) '"' else '\'';
            const start = i;
            while (i < line.len) {
                if (line[i] == '\\' and i + 1 < line.len) {
                    i += 2;
                } else if (i + 2 < line.len and line[i] == q and line[i + 1] == q and line[i + 2] == q) {
                    i += 3;
                    state = .normal;
                    break;
                } else {
                    i += 1;
                }
            }
            @memset(out[start..i], .string);
            continue;
        }

        const ch = line[i];

        // Zig multiline string literal: \\...
        if (lang == .zig and i + 1 < line.len and ch == '\\' and line[i + 1] == '\\') {
            @memset(out[i..line.len], .string);
            return .normal;
        }

        // Line comments
        if ((lang == .zig or lang == .rust or lang == .c or lang == .go or lang == .js or lang == .json) and
            i + 1 < line.len and ch == '/' and line[i + 1] == '/')
        {
            @memset(out[i..line.len], .comment);
            return .normal;
        }
        if ((lang == .python or lang == .shell or lang == .toml or lang == .yaml or lang == .makefile or lang == .nix) and ch == '#') {
            @memset(out[i..line.len], .comment);
            return .normal;
        }
        if (lang == .sql and i + 1 < line.len and ch == '-' and line[i + 1] == '-') {
            @memset(out[i..line.len], .comment);
            return .normal;
        }

        // Block comments /* ... */
        if ((lang == .rust or lang == .c or lang == .go or lang == .js or lang == .nix or lang == .sql) and
            i + 1 < line.len and ch == '/' and line[i + 1] == '*')
        {
            const start = i;
            i += 2;
            state = .block_comment;
            while (i < line.len) {
                if (i + 1 < line.len and line[i] == '*' and line[i + 1] == '/') {
                    i += 2;
                    state = .normal;
                    break;
                }
                i += 1;
            }
            @memset(out[start..i], .comment);
            continue;
        }

        // Python triple-quoted strings
        if (lang == .python and i + 2 < line.len and
            ((ch == '"' and line[i + 1] == '"' and line[i + 2] == '"') or
                (ch == '\'' and line[i + 1] == '\'' and line[i + 2] == '\'')))
        {
            const q = ch;
            const start = i;
            i += 3;
            state = if (q == '"') .triple_double else .triple_single;
            while (i < line.len) {
                if (line[i] == '\\' and i + 1 < line.len) {
                    i += 2;
                } else if (i + 2 < line.len and line[i] == q and line[i + 1] == q and line[i + 2] == q) {
                    i += 3;
                    state = .normal;
                    break;
                } else {
                    i += 1;
                }
            }
            @memset(out[start..i], .string);
            continue;
        }

        // Zig enum literals: .ident (when not preceded by ident, ')', ']', or '.')
        if (lang == .zig and ch == '.' and i + 1 < line.len and isIdentStart(line[i + 1]) and isEnumLiteralStart(line, i)) {
            const start = i;
            i += 1;
            while (i < line.len and isIdentContinue(line[i])) : (i += 1) {}
            @memset(out[start..i], .enum_literal);
            continue;
        }

        // Rust attributes #[...] / #![...]
        if (lang == .rust and ch == '#' and i + 1 < line.len and (line[i + 1] == '[' or (line[i + 1] == '!' and i + 2 < line.len and line[i + 2] == '['))) {
            const start = i;
            while (i < line.len and line[i] != ']') : (i += 1) {}
            if (i < line.len) i += 1;
            @memset(out[start..i], .preproc);
            continue;
        }

        // Zig builtins @import, @intCast, etc.
        if (lang == .zig and ch == '@' and i + 1 < line.len and isIdentStart(line[i + 1])) {
            const start = i;
            i += 1;
            while (i < line.len and isIdentContinue(line[i])) : (i += 1) {}
            @memset(out[start..i], .preproc);
            continue;
        }

        // Shell / Makefile variables: $VAR, ${VAR}, $(VAR)
        if ((lang == .shell or lang == .makefile) and ch == '$' and i + 1 < line.len) {
            const start = i;
            i += 1;
            if (line[i] == '{' or line[i] == '(') {
                const close: u8 = if (line[i] == '{') '}' else ')';
                i += 1;
                while (i < line.len and line[i] != close) : (i += 1) {}
                if (i < line.len) i += 1;
            } else {
                while (i < line.len and isIdentContinue(line[i])) : (i += 1) {}
            }
            @memset(out[start..i], .preproc);
            continue;
        }

        // Strings & char literals
        if (ch == '"' or ch == '`' or (ch == '\'' and !isRustLifetime(lang, line, i))) {
            const start = i;
            i += 1;
            while (i < line.len) {
                if (line[i] == '\\' and ch != '`' and i + 1 < line.len) {
                    i += 2;
                } else if (line[i] == ch) {
                    i += 1;
                    break;
                } else {
                    i += 1;
                }
            }
            const tok: Token = if (lang == .json and isFollowedByColon(line, i)) .preproc else .string;
            @memset(out[start..i], tok);
            continue;
        }

        // Numbers
        if (std.ascii.isDigit(ch) and (i == 0 or !isIdentContinue(line[i - 1]))) {
            const start = i;
            i += 1;
            while (i < line.len and (std.ascii.isAlphanumeric(line[i]) or line[i] == '_' or line[i] == '.')) : (i += 1) {}
            @memset(out[start..i], .number);
            continue;
        }

        // Identifiers, keywords, control flow, jumps, literals, and types
        if (isIdentStart(ch)) {
            const start = i;
            i += 1;
            while (i < line.len and isIdentContinue(line[i])) : (i += 1) {}
            const word = line[start..i];

            if ((lang == .toml or lang == .yaml) and isFollowedByKeySep(lang, line, i)) {
                @memset(out[start..i], .preproc);
            } else if (lang == .rust and i < line.len and line[i] == '!') {
                i += 1;
                @memset(out[start..i], .preproc);
            } else if (isJumpKeyword(lang, word)) {
                @memset(out[start..i], .jump);
            } else if (isControlKeyword(lang, word)) {
                @memset(out[start..i], .control);
            } else if (isDeclKeyword(lang, word)) {
                @memset(out[start..i], .keyword);
            } else if (isLiteralWord(lang, word)) {
                @memset(out[start..i], .enum_literal);
            } else if (isTypeName(lang, word)) {
                @memset(out[start..i], .type_name);
            }
            continue;
        }

        i += 1;
    }

    return state;
}

fn isEnumLiteralStart(line: []const u8, dot_idx: usize) bool {
    if (dot_idx == 0) return true;
    const prev = line[dot_idx - 1];
    if (isIdentContinue(prev) or prev == ')' or prev == ']' or prev == '.' or prev == '?' or prev == '}') {
        return false;
    }
    return true;
}

fn highlightMarkdown(line: []const u8, out: []Token) void {
    const start = skipSpaces(line, 0);
    if (start >= line.len) return;

    if (line[start] == '#') {
        @memset(out[start..], .keyword);
        return;
    }
    if (line[start] == '>') {
        @memset(out[start..], .comment);
        return;
    }
    if (std.mem.startsWith(u8, line[start..], "```")) {
        @memset(out[start..], .preproc);
        return;
    }

    var i: usize = start;
    while (i < line.len) {
        if (line[i] == '`') {
            const s = i;
            i += 1;
            while (i < line.len and line[i] != '`') : (i += 1) {}
            if (i < line.len) i += 1;
            @memset(out[s..i], .string);
            continue;
        }
        if (line[i] == '[' and std.mem.indexOfScalarPos(u8, line, i + 1, ']') != null) {
            const close = std.mem.indexOfScalarPos(u8, line, i + 1, ']').?;
            @memset(out[i .. close + 1], .preproc);
            i = close + 1;
            continue;
        }
        i += 1;
    }
}

fn isRustLifetime(lang: Language, line: []const u8, idx: usize) bool {
    if (lang != .rust) return false;
    if (idx + 2 < line.len and line[idx + 1] == '\\') return false;
    if (idx + 2 < line.len and line[idx + 2] == '\'') return false;
    return idx + 1 < line.len and isIdentStart(line[idx + 1]);
}

fn isFollowedByColon(line: []const u8, pos: usize) bool {
    const i = skipSpaces(line, pos);
    return i < line.len and line[i] == ':';
}

fn isFollowedByKeySep(lang: Language, line: []const u8, pos: usize) bool {
    const i = skipSpaces(line, pos);
    if (i >= line.len) return false;
    return if (lang == .toml) line[i] == '=' else line[i] == ':';
}

fn skipSpaces(line: []const u8, start: usize) usize {
    var i = start;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) : (i += 1) {}
    return i;
}

fn isIdentStart(ch: u8) bool {
    return std.ascii.isAlphabetic(ch) or ch == '_';
}

fn isIdentContinue(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

fn inList(word: []const u8, list: []const []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, word, item)) return true;
    }
    return false;
}

fn inListIgnoreCase(word: []const u8, list: []const []const u8) bool {
    for (list) |item| {
        if (std.ascii.eqlIgnoreCase(word, item)) return true;
    }
    return false;
}

fn isJumpKeyword(lang: Language, word: []const u8) bool {
    return switch (lang) {
        .zig => inList(word, &.{ "return", "break", "continue", "unreachable" }),
        .rust => inList(word, &.{ "return", "break", "continue" }),
        .c => inList(word, &.{ "return", "break", "continue", "goto", "throw" }),
        .python => inList(word, &.{ "return", "break", "continue", "raise", "yield", "pass" }),
        .shell => inList(word, &.{ "return", "exit", "break", "continue" }),
        .go => inList(word, &.{ "return", "break", "continue", "goto", "fallthrough" }),
        .js => inList(word, &.{ "return", "break", "continue", "throw", "yield" }),
        else => false,
    };
}

fn isControlKeyword(lang: Language, word: []const u8) bool {
    return switch (lang) {
        .zig => inList(word, &.{ "if", "else", "while", "for", "switch", "try", "catch", "defer", "errdefer", "orelse", "and", "or" }),
        .rust => inList(word, &.{ "if", "else", "match", "for", "in", "while", "loop", "async", "await", "where" }),
        .c => inList(word, &.{ "if", "else", "for", "while", "do", "switch", "case", "default", "try", "catch" }),
        .python => inList(word, &.{ "if", "elif", "else", "for", "while", "try", "except", "finally", "with", "match", "case", "and", "or", "not", "in", "is", "async", "await" }),
        .shell => inList(word, &.{ "if", "then", "else", "elif", "fi", "for", "in", "do", "done", "while", "until", "case", "esac" }),
        .go => inList(word, &.{ "if", "else", "for", "range", "switch", "case", "default", "go", "defer", "select" }),
        .js => inList(word, &.{ "if", "else", "for", "while", "do", "switch", "case", "default", "try", "catch", "finally", "async", "await", "in", "of" }),
        .makefile => inList(word, &.{ "ifeq", "ifneq", "ifdef", "ifndef", "else", "endif" }),
        .nix => inList(word, &.{ "if", "then", "else", "in", "with", "assert", "or" }),
        .sql => inListIgnoreCase(word, &.{ "WHERE", "AND", "OR", "NOT", "IN", "IS", "CASE", "WHEN", "THEN", "ELSE", "END", "HAVING", "ON" }),
        else => false,
    };
}

fn isDeclKeyword(lang: Language, word: []const u8) bool {
    return switch (lang) {
        .zig => inList(word, &.{
            "const",      "var",      "fn",       "pub",            "struct",      "enum",
            "union",      "error",    "comptime", "inline",         "extern",      "export",
            "packed",     "test",     "asm",      "volatile",       "allowzero",   "noalias",
            "nosuspend",  "threadlocal", "opaque", "usingnamespace",
        }),
        .rust => inList(word, &.{
            "fn",     "let",    "mut",    "const",  "static", "pub",   "use",  "mod",
            "struct", "enum",   "trait",  "impl",   "as",     "move",  "ref",  "type",
            "unsafe", "extern", "crate",  "self",   "Self",   "super", "dyn",
        }),
        .c => inList(word, &.{
            "struct",   "union",    "enum",      "typedef",  "sizeof",    "static",
            "extern",   "const",    "volatile",  "inline",   "register",  "restrict",
            "class",    "public",   "private",   "protected", "virtual",  "override",
            "namespace", "using",   "template",  "typename", "new",       "delete",
            "auto",     "constexpr",
        }),
        .python => inList(word, &.{ "def", "class", "import", "from", "as", "lambda", "global", "nonlocal", "assert", "del" }),
        .shell => inList(word, &.{ "function", "local", "export", "readonly", "unset", "shift", "set", "trap", "source" }),
        .go => inList(word, &.{ "package", "import", "func", "chan", "struct", "interface", "type", "var", "const", "map" }),
        .js => inList(word, &.{
            "function", "const",   "let",        "var",    "class",     "extends",
            "new",      "this",    "super",      "import", "export",    "from",
            "typeof",   "instanceof", "interface", "type", "enum",      "implements", "readonly",
        }),
        .makefile => inList(word, &.{ "include", "export", "define", "endef" }),
        .nix => inList(word, &.{ "let", "rec", "inherit", "import" }),
        .sql => inListIgnoreCase(word, &.{
            "SELECT", "FROM",   "INSERT", "INTO",   "VALUES", "UPDATE", "SET",    "DELETE",
            "CREATE", "TABLE",  "DROP",   "ALTER",  "INDEX",  "JOIN",   "LEFT",   "RIGHT",
            "INNER",  "OUTER",  "GROUP",  "BY",     "ORDER",  "ASC",    "DESC",   "LIMIT",
            "OFFSET", "AS",     "PRIMARY", "KEY",   "FOREIGN", "REFERENCES", "DISTINCT", "UNION",
        }),
        else => false,
    };
}

fn isLiteralWord(lang: Language, word: []const u8) bool {
    return switch (lang) {
        .zig => inList(word, &.{ "true", "false", "null", "undefined" }),
        .rust => inList(word, &.{ "true", "false", "Some", "None", "Ok", "Err" }),
        .c => inList(word, &.{ "true", "false", "NULL", "nullptr" }),
        .python => inList(word, &.{ "True", "False", "None" }),
        .shell => inList(word, &.{ "true", "false" }),
        .go => inList(word, &.{ "true", "false", "nil", "iota" }),
        .js => inList(word, &.{ "true", "false", "null", "undefined", "NaN", "Infinity" }),
        .json, .toml, .yaml, .nix => inList(word, &.{ "true", "false", "null", "True", "False" }),
        .sql => inListIgnoreCase(word, &.{ "NULL", "TRUE", "FALSE" }),
        else => false,
    };
}

fn isTypeName(lang: Language, word: []const u8) bool {
    return switch (lang) {
        .zig => blk: {
            if (inList(word, &.{
                "void",    "bool",     "usize",  "isize",   "c_int",  "c_uint",
                "c_char",  "c_long",   "c_ulong", "f16",    "f32",    "f64",
                "f128",    "anyerror", "anytype", "anyopaque", "type", "noreturn",
            })) break :blk true;
            if (word.len >= 2 and (word[0] == 'u' or word[0] == 'i') and std.ascii.isDigit(word[1])) {
                for (word[1..]) |c| {
                    if (!std.ascii.isDigit(c)) break :blk false;
                }
                break :blk true;
            }
            break :blk false;
        },
        .rust => inList(word, &.{
            "bool",  "char", "str",   "u8",    "u16",   "u32",  "u64",    "u128", "usize",
            "i8",    "i16",  "i32",   "i64",   "i128",  "isize", "f32",   "f64",
            "String", "Vec", "Option", "Result", "Box", "Rc",   "Arc",    "HashMap", "BTreeMap",
            "Path",  "PathBuf",
        }),
        .c => inList(word, &.{
            "void",   "char",    "short",   "int",     "long",     "float",    "double",
            "signed", "unsigned", "bool",   "size_t",  "ssize_t",  "ptrdiff_t", "intptr_t",
            "uintptr_t", "uint8_t", "uint16_t", "uint32_t", "uint64_t", "int8_t",
            "int16_t", "int32_t", "int64_t", "FILE",   "string",   "vector",
        }),
        .python => inList(word, &.{
            "int",  "float", "str",  "bool", "bytes", "list",  "dict",  "set",
            "tuple", "object", "len", "range", "print", "enumerate", "zip", "self",
        }),
        .go => inList(word, &.{
            "bool",  "byte", "rune", "string", "error", "any",
            "int",   "int8", "int16", "int32", "int64",
            "uint",  "uint8", "uint16", "uint32", "uint64", "uintptr",
            "float32", "float64",
        }),
        .js => inList(word, &.{
            "number", "string", "boolean", "void", "any", "unknown", "never",
            "object", "Promise", "Array", "Map", "Set", "Record",
        }),
        else => false,
    };
}

test "detectLanguage recognizes extensions and special filenames" {
    try std.testing.expectEqual(Language.zig, detectLanguage("src/main.zig"));
    try std.testing.expectEqual(Language.rust, detectLanguage("crates/witty-core/src/term.rs"));
    try std.testing.expectEqual(Language.python, detectLanguage("user/plain/template.py"));
    try std.testing.expectEqual(Language.makefile, detectLanguage("Makefile"));
    try std.testing.expectEqual(Language.shell, detectLanguage("PKGBUILD"));
    try std.testing.expectEqual(Language.none, detectLanguage("notes.txt"));
}

test "highlightLine separates decl, control, jump, and zig enum literals" {
    const line = "pub fn f(x: u32) void { if (x == 0) break; else return .ok; self.field = true; }";
    var toks: [line.len]Token = undefined;
    _ = highlightLine(.zig, line, .normal, &toks);

    try std.testing.expectEqual(Token.keyword, toks[0]);       // pub
    try std.testing.expectEqual(Token.keyword, toks[4]);       // fn
    try std.testing.expectEqual(Token.type_name, toks[12]);    // u32
    try std.testing.expectEqual(Token.control, toks[24]);      // if
    try std.testing.expectEqual(Token.jump, toks[36]);         // break
    try std.testing.expectEqual(Token.control, toks[43]);      // else
    try std.testing.expectEqual(Token.jump, toks[48]);         // return
    try std.testing.expectEqual(Token.enum_literal, toks[55]); // .ok
    try std.testing.expectEqual(Token.normal, toks[64]);       // .field (not enum literal!)
    try std.testing.expectEqual(Token.enum_literal, toks[73]); // true
}

test "highlightLine tracks multiline block comments in C/Rust" {
    const lines = "int a; /* start\nstill comment\nend */ int b;";
    const starts = [_]usize{ 0, 16, 30 };
    const st1 = stateBeforeLine(.c, lines, &starts, 1);
    try std.testing.expectEqual(LineState.block_comment, st1);

    const line2 = "end */ int b;";
    var toks: [line2.len]Token = undefined;
    const st_after = highlightLine(.c, line2, st1, &toks);
    try std.testing.expectEqual(LineState.normal, st_after);
    try std.testing.expectEqual(Token.comment, toks[0]);
    try std.testing.expectEqual(Token.type_name, toks[7]); // int
}
