# zig-editor

A terminal code editor written in Zig. Nano keys, a file tree on the left, terminal tabs at the bottom, and Claude Code sessions in the same window so you can keep several going and see which one needs you.

Early and moving fast. macOS only for now since it links the prebuilt libghostty-vt.

## Build

Needs Zig 0.17.1.

```
zig build -Doptimize=ReleaseSafe
./zig-out/bin/ze [folder or file]
```

`./dev.sh` runs it and reloads it every time a new build lands, keeping your tabs and sessions.

## Keys

- Ctrl+T terminal, press again to fold it
- Ctrl+] switch between Editor and AI
- Ctrl+N new file, Claude session or terminal, depending on where you are
- Ctrl+PgUp / Ctrl+PgDn previous / next tab
- Ctrl+L file tree
- F1 every key

Editing is nano with modern bindings: Ctrl+S save, Ctrl+O open, Ctrl+Q close, Ctrl+Z undo, Ctrl+X / Ctrl+C / Ctrl+V cut copy paste, Ctrl+F find, Ctrl+J go to line.

In AI mode each session runs `claude` in the project folder. A yellow dot means it's working, green means it finished or wants you while you were looking at something else. Sessions come back with `claude --resume` after a restart.

## Test

```
zig build test
```
