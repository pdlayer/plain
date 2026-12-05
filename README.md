# plain

Minimal tiling TUI text editor written in Zig — `micro`-like controls with `acme`-like column tiling and editable window tags.

## Features

- **Acme-style tiling**: columns left-to-right, panes stacked top-to-bottom, draggable column separators.
- **Familiar controls**: `Ctrl+S / C / X / V / Z / Y / F / A / N / W / Q`, mouse selection, scroll wheel, and clickable header buttons (`New`, `Save`, `Copy`, `Cut`, `Paste`, `X`).
- **Editable pane tags**: edit the file path or append a shell command right in the pane header.
- **Command execution & file jumping**: `Alt+Enter` / `Ctrl+R` / Middle-Click runs the selection or tag command into `+Output`; `Ctrl+Click` / `Alt+O` opens `path[:line[:col]]` or directories in a tile.
- **System clipboard**: OSC 52 plus automatic integration with `wl-copy`/`wl-paste`, `xclip`, and `xsel`.
- **Respects your terminal**: uses default terminal colors and standard ANSI attributes, zero external dependencies.

## Build

Requires Zig `0.17.1`.

```sh
zig build -Dtarget=x86_64-linux-musl -Doptimize=ReleaseSmall
zig build test -Dtarget=x86_64-linux-musl
```

## Usage

```sh
./zig-out/bin/plain [file_or_dir ...]
```
