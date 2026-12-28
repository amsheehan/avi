# Project Terminals Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Floating terminals belong to projects, and the sidebar shows what runs in them.

**Architecture:** `lua/avi/floats.lua` knows the tmux names and finds what runs, from one `tmux list-panes` and one `ps`. The daemon asks it every 5 ticks and sends the result beside the state in `poll`; the sidebar draws it.

**Tech Stack:** Lua, Neovim 0.10+, tmux, `ps`.

**Spec:** `docs/superpowers/specs/2026-12-28-project-terminals-design.md`

## Global Constraints

- Names: `float-<first 12 of sha256(folder)>`, then `_2`, `_3`.
- Commands never reach `state.json`.
- Test: `nvim --headless -u NONE -i NONE -l tests/run.lua tests/<file>`.

## Review Focus

1. A background job and a foreground command together: the foreground one is shown. (Task 1)
2. Two projects with one folder: deleting one keeps the terminals. (Task 1)
3. Many terminals in a narrow sidebar: every number stays visible. (Task 2)
4. A draft of a new session: its project's terminals open. (Task 2)
5. The project's folder is gone: say so; do not open in the home folder. (Task 2)

### Task 1: Find what runs, and end terminals with their project

**Files:** Create `lua/avi/floats.lua`; modify `lua/avi/daemon.lua`, `lua/avi/client.lua`; test `tests/daemon_test.lua`.

**Produces:** `floats.name(directory)`, `floats.session(name, number)`, `floats.number(name, session) -> number|nil`, `floats.running() -> { [name] = { { number, command }, ... } }` sorted by number, `floats.kill(name)`; `client.terminals[project id]`, the same lists.

- [ ] Tests: idle shells are not listed; foreground, background and both; folders dropped from commands; the list empties when the command ends; nothing in `state.json`; deleting a project ends its terminals and nobody else's; shared folder; archiving leaves terminals alone.
- [ ] See them fail, implement, see them pass, commit.

### Task 2: Open from projects and sessions, and show what runs

**Files:** Modify `lua/avi/init.lua`, `lua/avi/ui/terminal.lua`, `lua/avi/ui/sidebar.lua`, `lua/avi/ui/render.lua`, `README.md`; test `tests/terminal_test.lua`, `tests/ui_test.lua`.

**Consumes:** Task 1. **Produces:** highlights `AviTerminal1` to `AviTerminal6`; `floats.highlight(number)`.

- [ ] Tests: heading, session, worktree session and draft open the same terminal in the project's folder; message on a chat and with nothing selected; missing folder; the line, its colours and its narrow form; the border's colour; the delete confirmation.
- [ ] See them fail, implement, see them pass. Update help, README and palette text. Commit.
