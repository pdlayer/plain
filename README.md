# plain

plain is a terminal text editor that combines `micro`-style keybindings with `acme`-style column tiling. Files open in columns of stacked panes; each pane has an editable header with clickable actions, and everything works without external runtime dependencies.

```
$ plain main.zig
$ plain .
$ plain --resume
$ git diff | plain
```

## What you get

- **Column tiling** — arrange files side by side and stacked vertically. Drag column borders horizontally or pane headers vertically to resize; open a second live view of the same buffer with `Zerox`.
- **Familiar editing** — `Ctrl+S/C/X/V/Z/Y/F/H/G/A`, grouped word-level undo, auto-closing brackets and quotes, matching bracket highlight, per-filetype/auto-detected tabs and spaces (`Makefile` and Go use tabs), `Ctrl+/` comments, and `Alt+=`/`Alt+-` number inc/dec.
- **Built-in search, definitions, and diff** — `Alt+G` searches across project files in-process (no `rg`/`grep` spawned) into `+Search`; `F12` / `Alt+.` jumps to symbol definitions without LSP (with optional `ctags` `tags` file support) and `Alt+M` lists file symbols in `+Outline`; `Alt+V` or `Diff` shows a pure-Zig unified diff against disk in `+Diff`.
- **ANSI syntax highlighting** — respects your terminal theme across 15 languages (Zig, Rust, C/C++, Python, Shell/`PKGBUILD`, Go, JS/TS, JSON, TOML, YAML, Markdown, Makefile, Nix, SQL, Diff) and windows huge minified lines so scrolling stays fast.
- **Safe saves and recovery** — atomic temp-file + `fsync` + `rename` saves preserving permissions and symlinks, external-change warnings with `Alt+R` reload, and periodic `0600` crash-recovery drafts in `$XDG_STATE_HOME/plain/recovery/`.
- **System clipboard and stdin** — copies via OSC 52 plus `pbcopy`, `wl-copy`, `xclip`, or `xsel`. Piping into `plain` opens `+stdin` and attaches TUI input to `/dev/tty`.
- **Layout-independent shortcuts** — `Ctrl`/`Alt` bindings follow physical keys under non-Latin layouts and Caps Lock.

## Mouse and tags

Each pane starts with an editable tag line showing its file path on the left and clickable buttons (`New`, `Zerox`, `Copy`, `Cut`, `Paste`, `Save`, `X`) on the right. Press `Tab` inside a tag to complete file paths.

- **Click / drag (LMB)** — move cursor, select text, or click buttons. Double-click selects a word (or opens a file/folder in a directory pane); triple-click selects the whole line.
- **Chords (press in either order)** — `LMB+RMB` saves the active pane, `LMB+MMB` cuts selection/line, `RMB+MMB` pastes at cursor.
- **Right click** (or `Ctrl+LMB`) — opens `path[:line[:col]]` or a directory in a pane.
- **Middle click** (or `Alt+Enter`) — runs selected text or a tag command:
  - `| cmd` pipes the selection (or whole buffer) through `cmd` and replaces it;
  - `< cmd` inserts stdout at the cursor;
  - `> cmd` sends selection/buffer to `cmd` and shows output in `+Output`;
  - `Watch <cmd>` re-runs `<cmd>` into `+Output` on every save (bare `Watch` stops it);
  - `Diff`, `Zerox`, `Dump [file]`, and `Load [file]` run directly without a shell.

## Keybindings

| Key | Action |
|---|---|
| `Ctrl+S` / `Ctrl+W` / `Ctrl+Q` | Save / close pane / quit (press twice if unsaved) |
| `Ctrl+C` / `Ctrl+X` / `Ctrl+V` | Copy / cut / paste |
| `Ctrl+Z` / `Ctrl+Y` | Undo / redo |
| `Ctrl+F` / `Ctrl+H` (`Alt+H`) | Find / find & replace |
| `Alt+F`, `F3` / `Shift+F3` | Search word under cursor; next / previous match |
| `Alt+G` / `Ctrl+G` | Project search (`+Search`) / go to `line[:col]` |
| `F12` (`Alt+.`) / `Alt+M` | Go to definition (`+Defs`) / file symbol outline (`+Outline`) |
| `Alt+[` / `Alt+]` | Jump back / forward in location history |
| `Ctrl+/` | Toggle line or block comment |
| `Alt+=` / `Alt+-` | Increment / decrement decimal or `0x` hex number |
| `Ctrl+Backspace` | Delete word backward |
| `Ctrl+D` / `Ctrl+K` / `Ctrl+Up/Down` | Duplicate / delete / move current line(s) |
| `Ctrl+P` | Pipe selection or buffer through a shell command |
| `Alt+D` / `Alt+V` | `Zerox` live view / built-in `Diff` against disk |
| `Ctrl+L` / `Alt+S` / `Alt+R` | Toggle ghost line numbers / syntax / reload from disk |
| `Alt+Arrows` / `Alt+Shift+L/R` | Move focus / move pane to adjacent column |

## Build

Requires Zig 0.17.1.

```
git clone https://github.com/pdlayer/plain
cd plain
zig build -Doptimize=ReleaseSafe
zig build test
```

For a static Linux binary: `zig build -Dtarget=x86_64-linux-musl -Doptimize=ReleaseSafe`.

## Configure

Create `$XDG_CONFIG_HOME/plain/config` (default `~/.config/plain/config`). On Linux, changes are reloaded live via `inotify`:

```
line_numbers = false
syntax = true
auto_pairs = true
tab_width = 4
scroll_lines = 3
```

## Documentation

- `plain --help` for a quick summary
- `man 1 plain` (`plain.1`) for the full reference

## License

BSD 3-Clause. See [LICENSE](LICENSE).
