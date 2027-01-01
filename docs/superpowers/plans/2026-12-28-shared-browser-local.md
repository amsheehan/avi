# Shared Browser, Stage 1 (this computer) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** `O` opens a workspace's kittybrowser (`kb`) in a Ghostty window, and every agent is told how to drive that same browser.

**Architecture:** One new module, `lua/avi/browser.lua`, owns everything that touches `kb`: the browser's name, the commands, the agent's paragraph, and forgetting a deleted workspace's browser. The UI calls it for `O`; the daemon calls it when it builds a session's standing instructions and when a workspace is deleted for good.

**Tech Stack:** Lua on Neovim 0.10+, `kb` 0.4.0 (Homebrew `graiz/tap/kittybrowser`), Ghostty 1.4.0, macOS `open`.

**Spec:** `docs/superpowers/specs/2026-12-28-shared-browser-design.md` (the part "On this computer (stage 1)", and the deletion rule under "How it works"). Stage 2, cloud machines, gets its own plan after the test on a real machine.

## Global Constraints

- Only kb's documented commands: `kb --name`, `kb ctl -i <name> status|quit`.
- The browser of workspace `<id>` is named `avi-<id>`.
- `kb` is optional. With no `kb`, nothing about avi changes except what `O` says.
- avi allows no extra permissions for `kb` commands.
- Tests never run the real `kb` or open a real window: they use stand-ins through `AVI_KB` and `AVI_OPEN`, the way `AVI_FLY` and `AVI_SSH` work in `tests/cloud_test.lua`.
- Run the tests with `./avi test`; one file with `nvim --headless -u NONE -l tests/run.lua tests/browser_test.lua`.

## Seen working by hand (2026-12-28, kb 0.4.0, Ghostty 1.4.0)

- `open -na Ghostty --args -e /opt/homebrew/bin/kb --name avi-spike https://example.com` opens a window running kb; exit 0.
- `kb ctl -i <name> status` exits 0 when that browser runs, 1 when it does not.
- `kb ctl -i <name> quit` stops it and its window closes.
- Logins live in `~/.kittybrowser/profiles/<name>`.

## Review Focus

1. `kb` is installed but Ghostty is not: `O` must say so, not fail silently. (Task 1)
2. A workspace id that kb would refuse as a name (it allows a lowercase letter, then up to 31 of `a-z0-9-_`): the name must still be valid. (Task 1)
3. Deleting a workspace on a computer that never had `kb`: no error, no delay. (Task 3)
4. `kb` installed after avi's background process started: the next turn's instructions include the paragraph. (Task 2)
5. A workspace with no dev server, or a chat: `O` still opens the browser, on kb's empty page. (Task 4)

---

### Task 1: The browser module

**Files:**
- Create: `lua/avi/browser.lua`
- Create: `tests/browser_test.lua`, `tests/bin/kb`, `tests/bin/open`
- Modify: `tests/helpers.lua` (`M.reset`)

**Interfaces (produces):**
- `browser.name(workspace_id: string) -> string`
- `browser.available() -> boolean`
- `browser.window_command(name: string, url: string?) -> string[]`
- `browser.open(name: string, url: string?) -> boolean, string?` (false and a message for the user)
- `browser.instructions(name: string) -> string`
- `browser.forget(name: string)` (returns nothing, never raises)

- [ ] **Step 1: Stand-ins.** `tests/bin/kb`: a `/bin/sh` script that appends `"$*"` to `$FAKE_KB_DIR/kb.log`; for `ctl -i NAME status` it exits 0 if the file `$FAKE_KB_DIR/running-NAME` exists, else 1; for `ctl -i NAME quit` it removes that file. `tests/bin/open`: appends `"$*"` to `$FAKE_KB_DIR/open.log` and exits `${FAKE_OPEN_EXIT:-0}`, printing `Unable to find application named 'Ghostty'` to stderr when that is not 0. In `tests/helpers.lua` `M.reset`, set `vim.env.AVI_KB = "/nonexistent/kb"` and `vim.env.AVI_OPEN = nil`, so no other test file ever sees an installed `kb`.

- [ ] **Step 2: Write the failing tests** in `tests/browser_test.lua` (a `setup()` that points `AVI_KB` and `AVI_OPEN` at the stand-ins and `FAKE_KB_DIR` and `HOME` at `t.tmp()` directories, restoring `HOME` with `t.defer`):

```lua
function T.names_are_ones_kb_accepts()
  t.eq("avi-finch", browser.name("finch"))
  t.eq("avi-finch-2", browser.name("finch-2"))
  local odd = browser.name("Some.Odd Id " .. ("x"):rep(40))
  t.ok(#odd <= 32 and odd:match("^[a-z][a-z0-9_-]*$") ~= nil)
end

function T.the_window_command_runs_kb_in_ghostty()
  setup()
  t.eq({ vim.env.AVI_OPEN, "-na", "Ghostty", "--args", "-e", vim.env.AVI_KB, "--name", "avi-finch", "http://localhost:3000" },
    browser.window_command("avi-finch", "http://localhost:3000"))
  t.eq("avi-finch", browser.window_command("avi-finch")[#browser.window_command("avi-finch")])
end

function T.open_starts_a_window_once()
  local dir = setup()
  t.eq(true, (browser.open("avi-finch", "http://localhost:3000")))
  t.match("%-na Ghostty %-%-args %-e .*kb %-%-name avi%-finch http://localhost:3000", t.read(dir .. "/open.log"))
  t.write(dir .. "/running-avi-finch", "")
  local ok, why = browser.open("avi-finch")
  t.eq(false, ok)
  t.eq("The shared browser is already open.", why)
end

function T.open_says_what_is_missing()
  setup()
  vim.env.FAKE_OPEN_EXIT = "1"
  t.defer(function() vim.env.FAKE_OPEN_EXIT = nil end)
  local ok, why = browser.open("avi-finch")
  t.eq(false, ok)
  t.match("Could not open a Ghostty window: Unable to find application", why)
  vim.env.AVI_KB = "/nonexistent/kb"
  ok, why = browser.open("avi-finch")
  t.eq(false, ok)
  t.eq("The shared browser needs kittybrowser. Install it with: brew install graiz/tap/kittybrowser", why)
end

function T.the_agent_is_told_the_name_and_how_to_open_the_window()
  setup()
  local text = browser.instructions("avi-finch")
  t.match("kb ctl %-i avi%-finch", text)
  t.match("%-na Ghostty %-%-args %-e .*kb %-%-name avi%-finch", text)
end

function T.forget_stops_the_browser_and_removes_its_logins()
  local dir = setup()
  local profile = vim.env.HOME .. "/.kittybrowser/profiles/avi-finch"
  vim.fn.mkdir(profile, "p")
  t.write(dir .. "/running-avi-finch", "")
  browser.forget("avi-finch")
  t.wait(function() return vim.uv.fs_stat(profile) == nil end)
  t.match("ctl %-i avi%-finch quit", t.read(dir .. "/kb.log"))
end

function T.forget_does_nothing_without_a_profile()
  local dir = setup()
  browser.forget("avi-finch")
  t.eq(nil, vim.uv.fs_stat(dir .. "/kb.log"))
end
```

If `tests/helpers.lua` has no `t.wait`, use the waiting helper the other test files use (`vim.wait` with a condition).

- [ ] **Step 3: Run them; expect FAIL** with `module 'avi.browser' not found`.

- [ ] **Step 4: Implement `lua/avi/browser.lua`.**
  - The kb binary is `vim.env.AVI_KB or "kb"`; the opener is `vim.env.AVI_OPEN or "open"`. `available()` is `vim.fn.executable(kb) == 1`. `window_command` passes `vim.fn.exepath(kb)` (a Ghostty window does not have Homebrew on its `PATH`), and appends the URL only when it starts with `http://` or `https://`.
  - `name`: `"avi-"` plus the id lowercased, every character outside `a-z0-9_-` replaced by `-`, cut to 32 characters in all.
  - `open`: not available → the install message; `kb ctl -i <name> status` succeeds → already open; else run `window_command` with `util.exec`; on failure `"Could not open a Ghostty window: " .. vim.trim(stderr)`.
  - `forget`: return at once unless the profile folder `$HOME/.kittybrowser/profiles/<name>` exists. Otherwise run `kb ctl -i <name> quit` with `util.exec`'s callback form (never blocking the caller), ignore its result, then `vim.fn.delete(profile, "rf")`. When `kb` is not available, skip the quit and only delete.
  - `instructions(name)` returns exactly this, with `<name>` and `<window>` (the `window_command(name)` joined by spaces) filled in:

```
A shared browser: you and the user can look at the same web page. It is kittybrowser, and this workspace's is named <name>. The user sees it in a window of its own; you drive it from the shell with `kb ctl -i <name> <command>`: `open <url>`, `text`, `find <text>`, `click <selector>`, `type <selector> <text>`, `screenshot --out <file>`, `console`. `kb ctl --help` lists the rest. If it is not running, open its window with: `<window> <url>`. Use it when the user refers to a page you should both see, or to show them one; it is not for reading the web in general.
```

- [ ] **Step 5: Run the file; expect every test `ok`.** Then `./avi test`; expect `ALL PASSED`.

- [ ] **Step 6: Commit** (`Add the shared browser module`).

### Task 2: Every session is told about the browser

**Files:**
- Modify: `lua/avi/provider/common.lua` (`M.instructions`), `lua/avi/daemon.lua` (`start_turn`, where `session.instructions` is set)
- Test: `tests/daemon_test.lua`

**Interfaces:**
- Consumes: `browser.available()`, `browser.name(id)`, `browser.instructions(name)`.
- Produces: `common.instructions(options)` accepts `options.browser: string?`, a paragraph appended last.

- [ ] **Step 1: Write the failing test** next to `worktree_sessions_are_told_to_commit_and_allowed_to`, reusing its `setup`, `call`, `idle`, `invocations`:

```lua
function T.sessions_are_told_about_the_shared_browser_when_kb_is_installed()
  local fake = setup({})
  local function prompt(index)
    local args = invocations(fake)[index].args
    return args[vim.fn.index(args, "--append-system-prompt") + 2]
  end
  local first = call("start", { directory = t.repo(), text = "ECHO go" })
  idle(first.session)
  t.ok(not prompt(1):find("kb ctl", 1, true), "nothing without kb")

  -- Installed while avi runs: the next turn knows.
  vim.env.AVI_KB = vim.env.AVI_ROOT .. "/tests/bin/kb"
  call("send", { session = first.session, text = "ECHO again" })
  idle(first.session)
  local workspace = daemon.call("state").result.sessions[first.session].workspace
  t.match("kb ctl %-i avi%-" .. vim.pesc(workspace), prompt(2))

  -- Not only managed worktrees.
  local plain = call("start", { directory = t.repo(), text = "ECHO go", worktree = false })
  idle(plain.session)
  t.match("kb ctl %-i avi%-", prompt(3))
  t.match("avi%-title", prompt(3))
end
```

Use whatever this file already uses to read the state and a session's workspace; the assertion is what matters. If the stand-in agent is not started again for a second turn of one session (so there is no second invocation), start a second session after setting `AVI_KB` instead.

- [ ] **Step 2: Run it; expect FAIL** on the `kb ctl` match.

- [ ] **Step 3: Implement.** In `common.instructions`, append `options.browser` when it is given. In `start_turn`, set `session.instructions` for every workspace, not only managed ones: `autosave` and `base` stay as they are for managed workspaces and are nil otherwise (which yields the title instruction alone, as today); `browser` is `browser.instructions(browser.name(workspace.id))` when `browser.available()`, else nil.

- [ ] **Step 4: Run `./avi test`; expect `ALL PASSED`.**

- [ ] **Step 5: Commit** (`Tell every session about the shared browser`).

### Task 3: A deleted workspace's browser is forgotten

**Files:**
- Modify: `lua/avi/daemon.lua` (`delete_workspace`)
- Test: `tests/daemon_test.lua`

**Interfaces:** Consumes `browser.forget(name)`, `browser.name(id)`.

- [ ] **Step 1: Write the failing test:**

```lua
function T.deleting_a_workspace_removes_its_browsers_logins()
  setup({})
  local home = vim.env.HOME
  vim.env.HOME = t.tmp()
  t.defer(function() vim.env.HOME = home end)
  local started = call("start", { directory = t.repo(), text = "ECHO go" })
  idle(started.session)
  local workspace = daemon.call("state").result.sessions[started.session].workspace
  local profile = vim.env.HOME .. "/.kittybrowser/profiles/avi-" .. workspace
  vim.fn.mkdir(profile, "p")

  call("archive", { workspace = workspace, force = true })
  t.ok(vim.uv.fs_stat(profile), "archiving keeps the logins: the workspace may come back")
  call("delete", { workspace = workspace })
  t.ok(vim.wait(2000, function() return vim.uv.fs_stat(profile) == nil end, 20))
end
```

`AVI_KB` is the missing path here (set by `t.reset`), which also covers a computer without `kb`.

- [ ] **Step 2: Run it; expect FAIL** on the last line.

- [ ] **Step 3: Implement:** `delete_workspace` calls `browser.forget(browser.name(workspace.id))`.

- [ ] **Step 4: Run `./avi test`; expect `ALL PASSED`.**

- [ ] **Step 5: Commit** (`Forget a deleted workspace's browser`).

### Task 4: `O` in the UI, and the README

**Files:**
- Modify: `lua/avi/init.lua` (new `M.browser`, the sidebar keys near `map("o", …)`, the dev log's keys in `dev_view`, the palette list, the commands table, `help_lines`), `README.md`
- Test: `tests/ui_test.lua`

**Interfaces:** Consumes `browser.open(name, url)`, `browser.name(id)`. Produces `require("avi").browser(workspace_id?)` and the command `:AviBrowser`.

- [ ] **Step 1: Write the failing tests** in `tests/ui_test.lua`, with this file's own way of opening the UI on a workspace and of capturing `vim.notify`:

```lua
function T.O_opens_the_workspaces_browser_on_the_dev_servers_url()
  -- kb and open are the stand-ins; the workspace has dev.url = "http://localhost:4000"
  -- press O in the sidebar
  -- open.log matches "%-%-name avi%-<workspace id> http://localhost:4000"
end

function T.O_works_without_a_dev_server_and_says_when_kb_is_missing()
  -- a workspace with no dev server, kb stand-in: O → open.log ends "--name avi-<workspace id>"
  -- AVI_KB missing: O → a notification matching "brew install graiz/tap/kittybrowser", and open.log unchanged
end
```

Write them out fully against the helpers in that file; each comment line is one assertion.

- [ ] **Step 2: Run them; expect FAIL** (`O` does nothing).

- [ ] **Step 3: Implement `M.browser(workspace_id)`:** the workspace as `M.preview` finds it; none → `vim.notify("Select a workspace first.")`. Call `browser.open(browser.name(workspace.id), workspace.dev and workspace.dev.url)` and `vim.notify` its message when it returns false. Chats are allowed. Map `O` in the sidebar and in the dev server's log; add the palette entry `"Open the shared browser"` after `"Open preview in the browser"`; add `AviBrowser`; add the help line `"  O           open the shared browser, which the agent sees too"` after the `o` line.

- [ ] **Step 4: README.** In the requirements sentence add that kittybrowser is needed only for the shared browser. Add `O` to the key table after the `s` / `o` row. Add a section "The shared browser" after the dev server's: what it is for, `brew install graiz/tap/kittybrowser`, that it opens in a Ghostty window of its own, that the agent drives the same page and can open the window itself, that its commands follow the session's permission level, that each workspace has its own with logins kept until the workspace is deleted, and that anything running as you can drive pages you are signed in to in it.

- [ ] **Step 5: Run `./avi test`; expect `ALL PASSED`.**

- [ ] **Step 6: By hand, with the real `kb`:** `./avi`, a workspace with a dev server, `O` → a Ghostty window with the page as a picture. `O` again → "The shared browser is already open." In a session ask: "Open example.com in the shared browser and tell me its heading." → the window shows example.com and the agent answers "Example Domain". `Ctrl-Q` in the window closes it.

- [ ] **Step 7: Commit** (`Open the shared browser with O`).
