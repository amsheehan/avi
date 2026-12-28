# Session Numbers Implementation Plan

**Goal:** Hold Cmd in the Sessions pane to number the sessions; Cmd-number opens one.

**Architecture:** The sidebar works out and draws the numbers. A small module runs
a macOS helper script that prints `1` or `0` as Cmd goes down or up. `init.lua`
starts and stops it with focus, and maps the keys.

**Spec:** docs/superpowers/specs/2026-12-28-session-numbers-design.md

## Review Focus

- A pinned session listed twice: one number.
- A list longer than the pane: only rows on screen, and at most nine.
- A redraw or scroll while Cmd is held: numbers stay on the right rows.
- Leaving the pane or avi with Cmd down (Cmd-Tab): the numbers go away.
- avi is killed: the helper ends by itself.

### Task 1: Numbers in the sidebar

Files: `lua/avi/ui/sidebar.lua`, `tests/ui_test.lua`

- [ ] Tests: order across pins, workspaces and agents; duplicates; nine at most;
      drawn at the right edge, kept by a redraw, removed on release.
- [ ] `sidebar.numbered() -> { row, ... }`: buffer rows, index = number.
- [ ] `sidebar.show_numbers(on)`: draws them in their own namespace; `draw()` and
      scrolling draw them again.

### Task 2: Know when Cmd is held

Files: `scripts/command-key.js`, `lua/avi/command_key.lua`, `tests/command_key_test.lua`

- [ ] Tests, with a stand-in command: reports down and up; nothing after `stop()`;
      the real script ends once its parent is gone.
- [ ] `command_key.start(on_change)`, `command_key.stop()`, `command_key.command`.

### Task 3: Keys, focus and documentation

Files: `lua/avi/init.lua`, `README.md`, `tests/ui_test.lua`

- [ ] Tests: `<M-2>` in the pane opens the second; a number with no session does
      nothing; `<M-1>` in the composer keeps Insert mode and types nothing.
- [ ] Start and stop the helper on `WinEnter`, focus, suspend and exit.
- [ ] Help, README (keys and the Ghostty lines), and the user's Ghostty config.
- [ ] Try it in a real terminal inside tmux.
