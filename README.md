# plain

Minimal tiling TUI text editor written in Zig — `micro`-like controls with `acme`-like column tiling, editable window tags, and zero external dependencies.

## Features

- **Acme-style tiling**: columns left-to-right, panes stacked top-to-bottom, draggable column separators and pane headers (vertical resize), live shared views (`Zerox`), `Dump`/`Load` sessions (`plain --resume`), and keyboard pane movement (`Alt+Shift+Left/Right`).
- **Editable pane tags & clickable buttons**: edit the file path or append a shell command right in the pane header; click `New`, `Copy`, `Cut`, `Paste`, `Save`, `X` with LMB.
- **Familiar editing**: grouped word-level Undo/Redo (`Ctrl+Z`/`Ctrl+Y`), auto-closing brackets/quotes (`()`, `[]`, `{}`, `""`, `''`), matching bracket highlight, block `Tab`/`Shift+Tab`, `Ctrl+Backspace` word delete, `Ctrl+D` duplicate line/selection, `Ctrl+K` delete line(s), `Ctrl+Up/Down` move line(s), and double/triple-click selection.
- **Search, replace & navigation**: `Ctrl+F` (highlights all matches), `Alt+F` / `F3` / `Shift+F3` quick word search, `Alt+G` built-in pure-Zig project search into `+Search`, `Ctrl+H` / `Alt+H` find & replace, `Ctrl+G` go to `line[:col]`, `Alt+[` / `Alt+]` jump history, and ghost line numbers (`Ctrl+L` / `Lines`).
- **ANSI syntax highlighting**: built-in, zero-dependency highlighting for Zig, Rust, C/C++, Python, Shell/`PKGBUILD`, Go, JS/TS, JSON, TOML/INI, YAML, Markdown, Makefile, Nix, SQL, and Diff (`Alt+S` to toggle). Uses standard terminal ANSI colors and windows long/minified lines so rendering stays fast.
- **Built-in Diff, Watch & Unix integration**:
  - `Diff` / `Alt+V`: pure-Zig unified diff against disk in `+Diff` (zero external commands)
  - `Watch <cmd>`: re-run `<cmd>` into `+Output` automatically on every Save
  - `| cmd` / `Ctrl+P` (pipe & replace), `< cmd` (insert output), `> cmd` (send to stdin → `+Output`)
  - `LMB + RMB` (**Save**), `LMB + MMB` (**Cut**), `RMB + MMB` (**Paste**), `Right Click` (**Open**), `Middle Click` (**Run**)
  - `cmd | plain`: read from `stdin` into `+stdin` while attaching TUI input to `/dev/tty`
- **Live-reloading config**: `~/.config/plain/config` (`line_numbers`, `syntax`, `auto_pairs`, `tab_width`, `scroll_lines`), watched via `inotify` on Linux.
- **System clipboard**: OSC 52 plus automatic integration with `pbcopy`/`pbpaste` (macOS), `wl-copy`/`wl-paste` (Wayland), and `xclip`/`xsel` (X11).
- **Atomic saves & crash recovery**: atomic temp-file + `fsync` + `rename` saves preserving file permissions and symlinks, external modification guard + `Alt+R` reload, and periodic crash-recovery drafts in `$XDG_STATE_HOME/plain/recovery` (with `SIGTERM`/`SIGHUP` flush).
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
git diff | plain
```

## Shortcuts

| Binding | Action |
| --- | --- |
| `Ctrl+S` | Save active pane |
| `Ctrl+C` / `Ctrl+X` / `Ctrl+V` | Copy / Cut / Paste |
| `Ctrl+Z` / `Ctrl+Y` | Undo / Redo |
| `Ctrl+F` | Find (highlights all matches) |
| `Alt+F` | Search word under cursor without opening Find bar |
| `F3` / `Shift+F3` (`Alt+N` / `Alt+P`) | Next / previous match |
| `Ctrl+H` / `Alt+H` | Find & Replace (`Tab` switch, `Enter` next, `Ctrl+A` all) |
| `Ctrl+G` | Go to `line[:col]` |
| `Ctrl+/` | Toggle line/block comment |
| `Alt+=` / `Alt+-` | Increment / decrement number under cursor (decimal or `0x` hex) |
| `Alt+D` | Zerox: clone active pane (also `Zerox` command in tag) |
| `Ctrl+P` | Pipe selection (or buffer) through shell command |
| `Ctrl+Backspace` / `Alt+Backspace` | Delete word backward |
| `Ctrl+D` | Duplicate line or selection |
| `Ctrl+K` | Delete current line(s) |
| `Ctrl+Up/Down` (`Alt+Shift+Up/Down`) | Move current line(s) up / down |
| `Tab` / `Shift+Tab` | Indent / outdent (auto-detects tabs/spaces per file; in tag: `Tab` completes paths) |
| `Ctrl+A` | Select all |
| `Ctrl+N` | New pane in current column |
| `Ctrl+W` | Close active pane (press twice if unsaved) |
| `Ctrl+L` | Toggle ghost line numbers |
| `Ctrl+Q` | Exit (press twice if unsaved) |
| `Alt+Arrows` | Move focus between panes and columns |
| `Alt+Shift+Left/Right` | Move active pane to adjacent column |
| `Alt+O` / `Ctrl+O` | Open file or directory under cursor |
| `Alt+Enter` / `Ctrl+R` | Run command into `+Output` (prefix `\|` to pipe) |
| `Alt+R` | Reload active file from disk |
| `Alt+S` | Toggle syntax highlighting |
| `Alt+T` | Toggle focus between pane tag and body |
