# A browser the agent and you both see

Status: proposed 2026-12-28.

**Why.** When you and the agent talk about a web page, each of you is looking
at something different: you at your browser, the agent at whatever it fetched.
With one page that both can see and the agent can drive, "this button" means
the same thing to both.

**What.** Each workspace can have one shared browser, run by
[kittybrowser](https://github.com/graiz/kittybrowser) (`kb`). It shows in its
own Ghostty window beside avi, as the real page, live and clickable. The agent
reads and drives the same page from its shell with `kb ctl`.

- `O` in the sidebar, in the dev server's log and in the command palette
  ("Open the shared browser") opens the workspace's browser in a new Ghostty
  window. It starts on the dev server's URL when there is one, otherwise on
  kb's empty page. `o` still opens your ordinary browser.
- The browser is named after the workspace (`avi-<workspace id>`), so several
  workspaces each have their own, and its logins last between runs.
- If the browser is already running, `O` says so instead of opening another.
- Every session's standing instructions gain a paragraph, only when `kb` is
  installed: the browser's name, that the user sees the same page, the
  `kb ctl -i <name>` commands worth knowing (`open`, `text`, `click`, `type`,
  `screenshot`, `console`), and the command that opens the window when it is
  not running. So the agent can also put a page in front of you by itself.
  Sessions outside managed worktrees, and the ChatGPT and Claude chats, get the
  paragraph too.
- Without `kb`, `O` says how to install it (`brew install
  graiz/tap/kittybrowser`). The README lists it as optional, next to tmux and
  `gh`.

## Approaches

1. A Ghostty window beside avi. *Chosen.* The real page, live. It sits outside
   avi's screen, because pictures do not pass through a Neovim terminal pane or
   through tmux.
2. A float inside avi, like the terminals. Stays in the cockpit, but kb can
   only draw the page out of characters there.
3. avi paints snapshots of the page itself. Pictures inside avi, but not a live
   page, and a much larger build.

## Not included

- Cloud sessions: the window opens on this machine only.
- Terminals other than Ghostty, and systems other than macOS.
- Closing the browser when a workspace is archived. kb's window closes with
  `Ctrl-Q`; a leftover profile is a small folder under `~/.kittybrowser`.
- A setting to turn the instructions off. Removing `kb` does that.

## Constraints

- kb is young ("early but usable"). avi only calls its documented commands:
  `kb --name`, `kb ctl -i`.
- Anything running as you can drive pages you are logged in to in kb. That is
  kb's design; the per-workspace profiles keep one project's logins away from
  another's agent only by name, not by permission.

## Left to the builder

- The exact command that opens a Ghostty window running kb (expected:
  `open -na Ghostty --args -e kb --name <name> <url>`); try it by hand first,
  on Ghostty 1.4.0.
- How to tell that the browser is already running (expected: the exit status
  of `kb ctl -i <name> status`).
- Tests for the instruction paragraph and for the command avi builds; the
  window itself is checked by hand.
