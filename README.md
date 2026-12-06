# plain

Minimal tiling TUI text editor written in Zig — `micro`-like controls with `acme`-like column tiling, editable window tags, live shared views, and zero external dependencies.

## Features

- **Acme-style tiling**: columns left-to-right, panes stacked top-to-bottom, draggable column separators and pane headers (vertical resize), live shared views (`Zerox`), `Dump`/`Load` sessions (`plain --resume`), and keyboard pane movement (`Alt+Shift+Left/Right`).
- **Editable pane tags & clickable buttons**: edit the file path or append a command right in the pane header; `Tab` completes file paths; click `New`, `Zerox`, `Copy`, `Cut`, `Paste`, `Save`, `X` with LMB.
- **Familiar editing**: grouped word-level Undo/Redo (`Ctrl+Z`/`Ctrl+Y`), auto-closing brackets/quotes (`()`, `[]`, `{}`, `""`, `''`), matching bracket highlight, per-filetype/auto-detected tabs & spaces (`Makefile`, Go, 2/4 spaces), `Ctrl+/` comments, `Alt+=`/`Alt+-` number inc/dec (decimal & `0x` hex), `Ctrl+Backspace` word delete, `Ctrl+D` duplicate line/selection, `Ctrl+K` delete line(s), `Ctrl+Up/Down` move line(s).
- **Search, replace & navigation**: `Ctrl+F` (highlights all matches), `Alt+F` / `F3` / `Shift+F3` quick word search, `Alt+G` built-in pure-Zig project search into `+Search` (no external `rg`/`grep`), `Ctrl+H` / `Alt+H` find & replace, `Ctrl+G` go to `line[:col]`, `Alt+[` / `Alt+]` jump history, ghost line numbers (`Ctrl+L` / `Lines`), and multi-column directory listings (`plain .`).
- **ANSI syntax highlighting**: built-in highlighting for Zig, Rust, C/C++, Python, Shell/`PKGBUILD`, Go, JS/TS, JSON, TOML/INI, YAML, Markdown, Makefile, Nix, SQL, and Diff (`Alt+S` to toggle). Respects your terminal's ANSI palette and windows huge/minified lines so rendering stays fast.
- **Built-in Diff & Watch**: `Diff` / `Alt+V` computes a unified diff against disk in pure Zig (`+Diff`, zero external processes); `Watch <cmd>` re-runs `<cmd>` into `+Output` on every save.
- **System clipboard**: OSC 52 plus automatic integration with `pbcopy`/`pbpaste` (macOS), `wl-copy`/`wl-paste` (Wayland), and `xclip`/`xsel` (X11).
- **Atomic saves & crash recovery**: atomic temp-file + `fsync` + `rename` saves preserving file permissions and symlinks, external modification guard + `Alt+R` reload, and periodic crash-recovery drafts (mode `0600`, `SIGTERM`/`SIGHUP` flush).
- **Live-reloading config**: `~/.config/plain/config` watched via `inotify` on Linux.
- **Layout-independent shortcuts**: works under non-Latin keyboard layouts and Caps Lock.

## Build

Requires Zig `0.17.1`.

```sh
# Static Linux musl build (ReleaseSafe)
zig build -Dtarget=x86_64-linux-musl -Doptimize=ReleaseSafe

# Native build (Linux / macOS / FreeBSD)
zig build -Doptimize=ReleaseSafe

# Run unit tests
zig build test
```

## Usage

```sh
plain [file_or_dir ...]
plain .
plain --resume
git diff | plain
```

## Mouse

| Action | Behavior |
| --- | --- |
| `LMB` click / drag | Place cursor / select text (or click header/top-bar buttons) |
| `Double Click` | Select word (in a directory buffer: open file or subdirectory) |
| `Triple Click` | Select entire line (in a tag: select entire tag) |
| `LMB + RMB` | **Save** active pane (either press order) |
| `LMB + MMB` | **Cut** selection or current line (either press order) |
| `RMB + MMB` | **Paste** at cursor (either press order) |
| `Right Click` | **Open** `path[:line[:col]]` or directory under cursor |
| `Middle Click` | **Run** selected text, tag command, `\|cmd`, `<cmd`, or `>cmd` |
| `Ctrl + LMB` | **Open** `path[:line[:col]]` or directory under cursor |
| `Drag pane header` | Resize pane height vertically within its column |
| `Drag column separator` | Resize adjacent columns horizontally |
| `Scroll wheel` | Scroll pane under pointer |

## Tag Commands

Type a command after the file path in a pane header (or in an empty header) and run it with `Enter`, `Alt+Enter`, or `Middle Click`:

| Command | Behavior |
| --- | --- |
| `\| cmd` | Pipe selection (or entire buffer) through `cmd` and replace with stdout |
| `< cmd` | Insert stdout of `cmd` at the cursor |
| `> cmd` | Send selection (or buffer) to `cmd` stdin and show output in `+Output` |
| `Watch <cmd>` | Automatically re-run `<cmd>` into `+Output` on every Save (bare `Watch` disables) |
| `Diff` | Show built-in unified diff against disk in `+Diff` |
| `Zerox` | Open a second live view sharing the same buffer |
| `Dump [file]` | Save current columns, open files, and cursor positions |
| `Load [file]` | Restore a previously saved session |

## Shortcuts

| Binding | Action |
| --- | --- |
| `Ctrl+S` | Save active pane |
| `Ctrl+C` / `Ctrl+X` / `Ctrl+V` | Copy / Cut / Paste |
| `Ctrl+Z` / `Ctrl+Y` | Undo / Redo |
| `Ctrl+F` | Find (highlights all matches) |
| `Alt+F` | Search word under cursor without opening Find bar |
| `F3` / `Shift+F3` (`Alt+N` / `Alt+P`) | Next / previous match |
| `Alt+G` | Built-in project search into `+Search` |
| `Ctrl+H` / `Alt+H` | Find & Replace (`Tab` switch, `Enter` next, `Ctrl+A` all) |
| `Ctrl+G` | Go to `line[:col]` |
| `Alt+[` / `Alt+]` | Jump back / forward in location history |
| `Ctrl+/` | Toggle line/block comment |
| `Alt+=` / `Alt+-` | Increment / decrement number under cursor (decimal or `0x` hex) |
| `Alt+D` | Zerox: open live shared view of active pane |
| `Alt+V` | Built-in unified diff against disk into `+Diff` |
| `Ctrl+P` | Pipe selection (or buffer) through shell command |
| `Ctrl+Backspace` / `Alt+Backspace` | Delete word backward |
| `Ctrl+D` | Duplicate line or selection |
| `Ctrl+K` | Delete current line(s) |
| `Ctrl+Up/Down` (`Alt+Shift+Up/Down`) | Move current line(s) up / down |
| `Tab` / `Shift+Tab` | Indent / outdent (auto-detects tabs/spaces; in tag: `Tab` completes paths) |
| `Ctrl+A` | Select all |
| `Ctrl+N` | New pane in current column |
| `Ctrl+W` | Close active pane (press twice if unsaved) |
| `Ctrl+L` | Toggle ghost line numbers |
| `Ctrl+Q` | Exit (press twice if unsaved) |
| `Alt+Arrows` | Move focus between panes and columns |
| `Alt+Shift+Left/Right` | Move active pane to adjacent column |
| `Alt+O` / `Ctrl+O` | Open file or directory under cursor |
| `Alt+Enter` / `Ctrl+R` | Run command (`+Output`), `\|cmd`, `<cmd`, or `>cmd` |
| `Alt+R` | Reload active file from disk |
| `Alt+S` | Toggle syntax highlighting |
| `Alt+T` | Toggle focus between pane tag and body |

## Configuration

`plain` reads `$XDG_CONFIG_HOME/plain/config` (default `~/.config/plain/config`) on startup and automatically reloads it on Linux via `inotify`:

```ini
line_numbers = false
syntax = true
auto_pairs = true
tab_width = 4
scroll_lines = 3
```

## Recovery & Sessions

- Crash-recovery drafts: `$XDG_STATE_HOME/plain/recovery/` (or `~/.local/state/plain/recovery/`, mode `0600`), automatically removed on normal save/close/exit.
- Sessions (`--resume`, `Dump`, `Load`): `$XDG_STATE_HOME/plain/sessions/`.
- See `man plain` (`plain.1`) for the full manual.
