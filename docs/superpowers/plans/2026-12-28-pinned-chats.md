# Pinned Chats Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Dot, ChatGPT and Claude rows above the projects in the Sessions pane.

**Architecture:** A chat is a workspace with `chat = true`, no project and no repository, so sending, storage and the chat view are reused. The sidebar draws three pinned rows; a picker lists each agent's chats. Dot is Codex's own screen in avi's private tmux server.

**Tech Stack:** Lua, Neovim 0.10+, tmux, the fake `claude` and `codex` in `tests/bin`.

**Spec:** `docs/superpowers/specs/2026-12-28-pinned-chats-design.md`

## Global Constraints

- Row order and names: `Dot`, `ChatGPT` (provider `codex`), `Claude` (provider `claude`).
- Chats run in `<state>/pinned-chats`. Never touch `<state>/chats`, which holds files of an older avi.
- Dot launch: `codex --no-daemon --enable tui_dots`, then `/dot`. Never restart Codex's shared server.
- Test files run in parallel: `nvim --headless -u NONE -i NONE -l tests/run.lua tests/<file>`.

## Review Focus

1. A Codex without a Dot screen: say so; never send `/dot` to the model. (Task 3)
2. Codex showing a question instead of its prompt: leave it for the user; press nothing. (Task 3)
3. A configured model for the other agent must not reach a chat. (Task 2)
4. An unsent Claude draft must not come back when opening a ChatGPT draft. (Task 2)
5. Archiving a chat from the palette must not hide it for good: it deletes, after asking. (Task 2)

### Task 1: Chats in the daemon

**Files:** Modify `lua/avi/daemon.lua` (`api.start`, `api.fork`, `M.load`), `lua/avi/client.lua`; test `tests/daemon_test.lua`.

**Produces:** `api.start({ chat = true, provider, text, ... })`; `workspace.chat == true`; `client.chats(provider) -> { session, ... }`, newest first.

- [ ] Test: a started chat has no project, repository or worktree, runs in `<state>/pinned-chats`, and creates no project.
- [ ] Test: saving and loading leaves a chat without a project.
- [ ] Test: forking a chat makes another chat with the conversation.
- [ ] See them fail, implement, see them pass, commit.

### Task 2: Pinned rows and the chat list

**Files:** Create `lua/avi/ui/chats.lua`; modify `lua/avi/ui/sidebar.lua`, `lua/avi/init.lua`, `lua/avi/ui/chat.lua`; test `tests/ui_test.lua`.

**Consumes:** Task 1. **Produces:** sidebar rows `{ pinned = "dot" | "codex" | "claude" }`; `chats.open(provider, actions)` with actions `open(id)`, `new(provider)`, `rename(session, done)`, `delete(session, done)`; `M.new_chat(provider)` in `init.lua`.

- [ ] Tests: row order above projects; `Enter` lists only that agent's chats; `n`, `R`, `D` in the list; `/clear` opens a draft for the same agent; unread mark; Review Focus 3, 4 and 5.
- [ ] See them fail, implement, see them pass, commit.

### Task 3: Dot

**Files:** Create `lua/avi/ui/dot.lua`; modify `lua/avi/init.lua`, `tests/bin/codex`; test `tests/dot_test.lua` (new).

**Produces:** `dot.id == "dot"`; `dot.start() -> true | nil, message`, which launches Codex if needed and types `/dot` only at Codex's prompt, pressing Enter only once its menu offers "open your Dot conversation".

- [ ] Tests, against a fake Codex screen in real tmux: Dot opens; hiding and reopening keeps the same process; `Ctrl-C` returns to the sidebar; Review Focus 1 and 2; missing Codex is reported.
- [ ] See them fail, implement, see them pass, commit.

### Task 4: Documentation and real check

**Files:** Modify `README.md`, help and palette in `lua/avi/init.lua`.

- [ ] Document the rows, keys and requirements.
- [ ] Run every test file; run avi with a throwaway state directory and check the rows, a list and Dot.
- [ ] Fresh review of the whole branch; fix what it finds; commit.
