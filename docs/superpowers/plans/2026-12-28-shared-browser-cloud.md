# Shared Browser, Stage 2 (cloud machines) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** On a cloud machine the agent browses in a hidden kittybrowser, and `O` shows that browser's page in a Ghostty window on the user's computer.

**Architecture:** The browser runs on the machine. avi there cannot open a window here, so `O` writes a private escape sequence to its terminal; avi here, which shows the machine in a tab, catches it (`TermRequest`) and opens a Ghostty window running the new `avi cloud browser <name> [url]`. That command connects with a terminal and, on the machine, swaps the hidden browser for one drawn in that terminal.

**Tech Stack:** Lua on Neovim 0.10+, POSIX shell on the machine, `kb` 0.4.0, Google Chrome for Linux, Ghostty.

**Spec:** `docs/superpowers/specs/2026-12-28-shared-browser-design.md`: "On a cloud machine (stage 2)" and "What the hand tests showed". Stage 1 is built (`lua/avi/browser.lua`, pull request 2); this branch starts from it.

## Global Constraints

- Only kb's documented commands: `kb --headless --name`, `kb --name`, `kb --scale`, `kb list`, `kb ctl -i <name> status|quit`.
- avi installs on Sprites only. On the user's own server (`"ssh"`) it installs nothing.
- kb is pinned: `v0.4.0`, `kb-x86_64-unknown-linux-gnu.tar.gz`, sha256 `ff835032ae1d1f4383036c7df8251b5200525b19c46458298be0abf0aa2c76f3`. The archive holds `kb-x86_64-unknown-linux-gnu/kb`; it goes to `~/.avi-tools/bin/kb`.
- Chrome is `https://dl.google.com/linux/direct/google-chrome-stable_current_amd64.deb`, installed with `apt-get` only when `google-chrome` is missing. Google publishes no fixed version there, so it has no checksum.
- From the escape sequence only a name matching `^avi%-[a-z0-9_-]+$` (at most 32 characters) and an empty or `^https?://` URL without spaces, `;` or control characters are accepted. They reach commands as separate arguments, never through a shell string built here.
- The window closes itself after 30 minutes (1800 seconds) without input.
- Codex's sandbox is left as it is.
- Tests never reach a real machine, `kb` or window: `AVI_SSH`, `AVI_KB`, `AVI_OPEN` stand-ins.
- Run the tests with `./avi test`.

## Review Focus

1. A crafted escape sequence from the machine (a compromised page printing to the terminal cannot reach it, but anything running there can): it must not run anything but `avi cloud browser` with a checked name and URL. (Task 4)
2. `O` on the machine when avi was opened from a plain shell: it must say what to run, not send a sequence nobody reads. (Task 3)
3. `avi cloud browser` for a project with no machine yet: it must not create one. (Task 2)
4. The hidden browser quit ten minutes ago: `avi cloud browser` opens on the URL it was given, or kb's empty page. (Task 2)
5. A machine set up before this change: the next `avi cloud` installs Chrome and kb; a machine that has them is not slowed by a second download. (Task 1)

---

### Task 1: Chrome and kb on a Sprite, and the agent's paragraph there

**Files:**
- Modify: `lua/avi/cloud.lua` (the `needs` script in `M.install`), `lua/avi/browser.lua` (`M.instructions`)
- Test: `tests/cloud_test.lua`, `tests/browser_test.lua`

**Interfaces (produces):** `browser.instructions(name)` gives the cloud wording when `vim.env.AVI_CLOUD` is set. `cloud.kittybrowser = { version = "v0.4.0", sha256 = "ff83…76f3" }`, used like the existing `neovim` table.

- [ ] **Step 1: Failing tests.**

```lua
-- tests/browser_test.lua
function T.on_a_cloud_machine_the_agent_starts_a_hidden_browser()
  setup()
  vim.env.AVI_CLOUD = "1"
  t.defer(function() vim.env.AVI_CLOUD = nil end)
  local text = browser.instructions("avi-finch")
  t.match("kb %-%-headless %-%-name avi%-finch <url>", text)
  t.ok(not text:find("Ghostty", 1, true))
  t.match("press O", text)
end

-- tests/cloud_test.lua, beside installing_keeps_a_servers_own_avi
function T.a_sprite_gets_chrome_and_a_pinned_kittybrowser()
  -- cloud.install(machine("avi-app-1"), "42") against the ssh stand-in, with stand-ins
  -- for curl, sudo, sha256sum, tar, npm and claude on PATH that log their arguments:
  --   the log has the Chrome .deb URL and "apt-get install" of it
  --   the log has releases/download/v0.4.0/kb-x86_64-unknown-linux-gnu.tar.gz
  --   the checksum line is "ff835032…76f3  /tmp/avi-kb.tgz"
  -- a second install with `google-chrome` and `~/.avi-tools/bin/kb` present downloads neither
  -- installing on { host = "me@box" } (the user's own server) downloads neither
end
```

Write the second out with this file's helpers; each comment line is one assertion. If standing in for that many tools proves heavier than the code it tests, split the new shell into `cloud.browser_needs()` (returns the script text) and assert on the text plus one run with stand-ins for `curl`, `sudo`, `sha256sum` and `tar` only.

- [ ] **Step 2: Run; expect both to FAIL** (no `--headless` in the text; no Chrome URL in the log).

- [ ] **Step 3: Implement.** In `needs` (Sprites only), after Neovim: Chrome when `command -v google-chrome` fails (download to `/tmp/avi-chrome.deb`, `sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq`, remove the file, output to `/dev/null`); kb when `~/.avi-tools/bin/kb --version` does not print `kb 0.4.0` (download, `sha256sum -c --quiet`, extract, `install -m 755` into `~/.avi-tools/bin`). A failure of either stops the install with its message, as the Neovim step does. In `browser.instructions`, when `vim.env.AVI_CLOUD` is set, replace the sentence about opening the window with exactly: ``If it is not running, start it hidden with: `kb --headless --name <name> <url>`. The user sees the page when they press O in avi; until then only you do.``

- [ ] **Step 4: `./avi test`; expect `ALL PASSED`.**
- [ ] **Step 5: Commit** (`Install Chrome and kittybrowser on a Sprite`).

### Task 2: `avi cloud browser <name> [url]`

**Files:**
- Modify: `lua/avi/cloud.lua` (new `M.browser_command`), `lua/avi/cloud_cli.lua` (the `browser` action), `lua/avi/cli.lua` (usage text), `lua/avi/browser.lua` (new `M.valid`)
- Test: `tests/cloud_test.lua`, `tests/browser_test.lua`

**Interfaces (produces):**
- `browser.valid(name: string, url: string?) -> boolean` (the rule in Global Constraints; an empty or nil URL is valid)
- `cloud.browser_command(machine, name: string, url: string?, scale: integer) -> string[]` (an SSH command with a terminal)
- CLI: `avi cloud browser <name> [url]`

- [ ] **Step 1: Failing tests.**

```lua
-- tests/browser_test.lua
function T.only_plain_names_and_web_addresses_are_valid()
  t.ok(browser.valid("avi-finch"))
  t.ok(browser.valid("avi-finch-2", "http://localhost:3000/a?b=c"))
  t.ok(browser.valid("avi-finch", ""))
  for _, name in ipairs({ "finch", "avi-", "avi-Finch", "avi-a b", "avi-a;b", "avi-" .. ("x"):rep(40), "avi-a\n" }) do
    t.ok(not browser.valid(name), name)
  end
  for _, url in ipairs({ "file:///etc/passwd", "javascript:1", "http://a b", "http://a;b", "http://a\27]", "-e" }) do
    t.ok(not browser.valid("avi-finch", url), url)
  end
end

-- tests/cloud_test.lua: run cloud.browser_command(machine("avi-app-1"), "avi-finch", "http://localhost:3000", 2)
-- through the ssh stand-in, with tests/bin (the kb stand-in) first on PATH and FAKE_KB_DIR set.
function T.the_browser_command_swaps_a_hidden_browser_for_a_shown_one()
  -- the kb stand-in answers `list` with "avi-finch\thttps://example.com/docs\tnone (headless…)\tavi-finch"
  -- kb.log then has, in order: "ctl -i avi-finch quit", "--scale 2 --name avi-finch https://example.com/docs"
end
function T.the_browser_command_opens_the_given_url_when_nothing_runs()
  -- `list` answers nothing: kb.log has no quit, and ends "--scale 2 --name avi-finch http://localhost:3000"
  -- with no url given: it ends "--scale 2 --name avi-finch"
end
function T.the_browser_command_is_asked_for_with_a_terminal()
  -- the argv contains "-t"
end
function T.avi_cloud_browser_refuses_bad_names_and_missing_machines()
  -- cloud_cli.run({ "browser", "avi-a;b" }, say, die): die is called with a message matching "name"
  -- with no Sprite for the repository: die matches "no cloud machine"; the fly stand-in's log has no "create"
end
```

Extend `tests/bin/kb` to answer `list` from the file `$FAKE_KB_DIR/list` when it exists.

- [ ] **Step 2: Run; expect FAIL** (`browser.valid` and `cloud.browser_command` are nil).

- [ ] **Step 3: Implement.** `cloud.browser_command` returns `M.ssh(machine, environment(machine) .. script, true)`. The script, with the name, URL and scale put in through `M.quote`:

```sh
name=…; given=…; scale=…
url=$(kb list 2>/dev/null | awk -F'\t' -v n="$name" '$1 == n { print $2 }')
if [ -n "$url" ]; then
  kb ctl -i "$name" quit >/dev/null 2>&1
  # Chrome writes its profile for a moment after kb answers.
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    pgrep -f -- "--user-data-dir=$HOME/.kittybrowser/profiles/$name( |\$)" >/dev/null || break
    sleep 0.5
  done
fi
terminal=$(tty)
( while sleep 60; do
    kb ctl -i "$name" status >/dev/null 2>&1 || exit 0
    [ $(( $(date +%s) - $(stat -c %X "$terminal") )) -lt 1800 ] || kb ctl -i "$name" quit >/dev/null 2>&1
  done ) >/dev/null 2>&1 &
set -- --scale "$scale" --name "$name"
[ -z "${url:-$given}" ] || set -- "$@" "${url:-$given}"
exec kb "$@"
```

In `cloud_cli.run`, handle `browser` after the machine is resolved and before anything that creates or installs: refuse an invalid name or URL (`"Give a browser's name, such as avi-finch, and optionally a web address."`); a Fly machine with no Sprite → `"This project has no cloud machine."`; else `interactive(cloud.browser_command(machine, name, url, scale))` with scale 2 on macOS (`vim.uv.os_uname().sysname == "Darwin"`) and 1 elsewhere. Exit status 255 → the same "connection closed" message `open` uses. Add the usage line `avi cloud browser NAME [URL]   Show a cloud session's browser in this terminal`.

- [ ] **Step 4: `./avi test`; expect `ALL PASSED`.**
- [ ] **Step 5: Commit** (`Add avi cloud browser`).

### Task 3: `O` on the machine asks for the window

**Files:**
- Modify: `lua/avi/browser.lua` (new `M.state`, `M.request`), `lua/avi/init.lua` (`M.browser`, `M.cloud`), `lua/avi/cloud.lua` (`M.open_command`)
- Test: `tests/browser_test.lua`, `tests/ui_test.lua`, `tests/cloud_test.lua`

**Interfaces:**
- Produces: `browser.state(name) -> "hidden" | "shown" | nil` (from `kb list`: the third tab-separated column starts with `none` for a hidden one).
- Produces: `browser.request(name, url) -> string` (the escape sequence): `"\27]7770;avi-browser;" .. name .. ";" .. (url or "") .. "\27\\"`.
- The environment variable `AVI_CLOUD_TAB=1`: set by `M.cloud()` for its `avi cloud` job, and passed on by `cloud.open_command` to avi on the machine, meaning "avi on the user's computer is listening".

- [ ] **Step 1: Failing tests.**

```lua
-- tests/browser_test.lua
function T.state_tells_hidden_from_shown()
  local dir = setup()
  t.eq(nil, browser.state("avi-finch"))
  t.write(dir .. "/list", "avi-finch\thttps://example.com/\tnone (headless; it quits after 10 minutes without a command)\tavi-finch\n")
  t.eq("hidden", browser.state("avi-finch"))
  t.write(dir .. "/list", "avi-finch-2\thttps://a/\t\tavi-finch-2\navi-finch\thttps://example.com/\t\tavi-finch\n")
  t.eq("shown", browser.state("avi-finch"))
end
function T.the_request_is_one_escape_sequence()
  t.eq("\27]7770;avi-browser;avi-finch;http://localhost:3000\27\\", browser.request("avi-finch", "http://localhost:3000"))
  t.eq("\27]7770;avi-browser;avi-finch;\27\\", browser.request("avi-finch"))
end

-- tests/cloud_test.lua
function T.the_machine_is_told_when_avi_is_listening()
  -- with vim.env.AVI_CLOUD_TAB = "1": the last element of cloud.open_command(machine("a")) contains "AVI_CLOUD_TAB=1"
  -- without it: it does not
end

-- tests/ui_test.lua, with AVI_CLOUD = "1", the kb stand-in, and avi._send_to_terminal replaced by a recorder
function T.on_a_cloud_machine_O_asks_the_users_computer_for_the_window()
  -- AVI_CLOUD_TAB = "1", workspace.dev.url = "http://localhost:4000": O records
  --   "\27]7770;avi-browser;avi-<id>;http://localhost:4000\27\\"; open.log does not exist
  -- the list file says shown: O records nothing and notifies "The shared browser is already open."
  -- AVI_CLOUD_TAB unset: O records nothing and notifies a message containing "avi cloud browser avi-<id>"
  -- AVI_KB missing: O notifies "kittybrowser is not installed on this machine."
end
```

- [ ] **Step 2: Run; expect FAIL.**

- [ ] **Step 3: Implement.** `M._send_to_terminal(text)` in `init.lua` is `vim.api.nvim_chan_send(2, text)` (Neovim's own terminal). In `M.browser`, when `vim.env.AVI_CLOUD` is set, take the branch the test describes, in that order of checks: kb missing, already shown, listening → send, else the hint `"Run this in a Ghostty window on your computer: avi cloud browser <name>"`. `M.cloud()` adds `AVI_CLOUD_TAB = "1"` to its job's `env`; `cloud.open_command` adds `AVI_CLOUD_TAB=1` to its `export` when `vim.env.AVI_CLOUD_TAB` is set.

- [ ] **Step 4: `./avi test`; expect `ALL PASSED`.**
- [ ] **Step 5: Commit** (`Ask the user's computer for the browser window`).

### Task 4: avi on the user's computer opens the window

**Files:**
- Modify: `lua/avi/browser.lua` (new `M.parse_request`, `M.cloud_window_command`), `lua/avi/init.lua` (`M.cloud`), `README.md`
- Test: `tests/browser_test.lua`, `tests/ui_test.lua`

**Interfaces:**
- Consumes: `browser.valid`, `browser.request`'s layout.
- Produces: `browser.parse_request(sequence: string) -> name?, url?` (nil unless the sequence is exactly a valid request; the terminator may be absent, as Neovim strips it).
- Produces: `browser.cloud_window_command(directory, name, url?) -> string[]`: `{ open, "-na", "Ghostty", "--args", "--working-directory=" .. directory, "-e", AVI_ROOT .. "/avi", "cloud", "browser", name [, url] }`.

- [ ] **Step 1: Failing tests.**

```lua
-- tests/browser_test.lua
function T.only_a_whole_valid_request_is_parsed()
  t.eq({ "avi-finch", "http://localhost:3000" }, { browser.parse_request("\27]7770;avi-browser;avi-finch;http://localhost:3000") })
  t.eq({ "avi-finch", "" }, { browser.parse_request(browser.request("avi-finch")) })
  for _, bad in ipairs({
    "\27]52;c;aGk=", "\27]7770;avi-browser;avi-finch", "\27]7770;avi-browser;avi-a b;",
    "\27]7770;avi-browser;avi-finch;file:///etc/passwd", "\27]7770;avi-browser;avi-finch;http://a;extra",
    "\27]7770;other;avi-finch;",
  }) do
    t.eq(nil, (browser.parse_request(bad)), vim.inspect(bad))
  end
end
function T.the_cloud_window_runs_avi_cloud_browser_in_the_projects_directory()
  setup()
  t.eq({ vim.env.AVI_OPEN, "-na", "Ghostty", "--args", "--working-directory=/tmp/my app", "-e",
    vim.env.AVI_ROOT .. "/avi", "cloud", "browser", "avi-finch", "http://localhost:3000" },
    browser.cloud_window_command("/tmp/my app", "avi-finch", "http://localhost:3000"))
end

-- tests/ui_test.lua
function T.a_request_from_the_cloud_tab_opens_the_window()
  -- open the cloud tab with `avi cloud` replaced by a job that prints browser.request("avi-finch", "http://localhost:4000")
  -- open.log gains "cloud browser avi-finch http://localhost:4000"
  -- a job that prints "\27]7770;avi-browser;avi-a b;\27\\" adds nothing to open.log
end
```

If the cloud tab's job cannot be replaced from a test without new production code, add the smallest seam (`M._cloud_command()` returning the argv) and say so in the commit.

- [ ] **Step 2: Run; expect FAIL.**

- [ ] **Step 3: Implement.** In `M.cloud()`, a `TermRequest` autocommand for that buffer: the sequence is `args.data.sequence` (Neovim 0.11 and later) or `vim.v.termrequest` (0.10); `parse_request` it; when valid, run `cloud_window_command(directory, name, url ~= "" and url or nil)` with `util.exec` and `vim.notify` a failure as `"Could not open a Ghostty window: …"`.

- [ ] **Step 4: README.** In "The shared browser": a paragraph on cloud machines (the agent browses hidden with nobody connected; `O` shows its page in a Ghostty window on your computer and the page loads again; the window closes after 30 idle minutes because it keeps the machine awake; from a plain shell use `avi cloud browser NAME`). In "Cloud sessions": that a Sprite also gets Chrome and kittybrowser, and your own server needs them installed by you; add `avi cloud browser NAME [URL]` to the commands table.

- [ ] **Step 5: `./avi test`; expect `ALL PASSED`.**

- [ ] **Step 6: By hand on the real machine** (a few minutes of machine time): `./avi`, `C`, and on the machine a workspace; ask its agent to open example.com in the shared browser; press `O` → a Ghostty window here shows example.com as a picture; `O` again → "already open"; close the window; `./avi cloud` from a plain shell, `O` → the hint; run the hinted command → the window. Check that `--working-directory` reached `avi cloud browser` (it found the machine), and note anything Ghostty does with a directory that has a space.

- [ ] **Step 7: Commit** (`Open a cloud session's browser from its tab`).
