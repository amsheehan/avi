# A browser the agent and you both see

Status: approved 2026-12-28. The cloud test (step 2 of the order of work) has the go-ahead.

## Why

When you and the agent talk about a web page, each of you is looking at
something different: you at your browser, the agent at whatever it fetched.
With one page that both can see and the agent can drive, "this button" means
the same thing to both. On a cloud machine it matters more: the agent can use
the browser while your computer is off, and show you the page it is on when
you look in.

## Goals

- Each workspace can have one browser that you see as the real page, live and
  clickable, and that the agent reads and drives.
- The same key, and the same words to the agent, on this computer and on a
  cloud machine.
- On a cloud machine the agent can browse with nobody connected.

## Not goals

- Drawing the page inside avi's own screen (see Approaches).
- Terminals other than Ghostty on your computer, and systems other than macOS
  there. A cloud machine is Linux.
- Closing the browser when a workspace is archived; it may come back.
- A setting to turn the agent's instructions off. Removing `kb` does that.
- A cloud agent opening a window on your computer by itself. You press `O`.

## Anti-goals

- A forgotten browser window must not keep a cloud machine awake, spending
  against its limit, for hours.
- The browser must not be installed or started through anything but
  [kittybrowser](https://github.com/graiz/kittybrowser)'s documented commands;
  it is young ("early but usable") and its insides will change.

## How it works

The browser is kittybrowser (`kb`), which runs Chrome without a window of its
own and draws the page in a terminal, as pictures in Ghostty. A running `kb`
has a name; `kb ctl -i <name> …` drives it from any shell on the same machine.
A `kb` is either hidden (`kb --headless`, no picture, quits after ten idle
minutes) or in a terminal. Nothing can attach to a running one, and two cannot
share a name.

Each workspace's browser is named `avi-<workspace id>`, for example
`avi-finch`. Its logins are kept between runs, per name. Workspace ids are
reused, so when a workspace is deleted for good, avi stops its browser and
removes its profile (`~/.kittybrowser/profiles/<name>`); a later workspace of
the same name starts signed out. *(My call.)*

### On this computer (stage 1)

- `O` in the sidebar, in the dev server's log and in the command palette
  ("Open the shared browser") opens the workspace's browser in a new Ghostty
  window. It starts on the dev server's URL when there is one, otherwise on
  kb's empty page. `o` still opens your ordinary browser.
- If that browser is already running, `O` says so instead.
- Without `kb`, `O` says how to install it (`brew install
  graiz/tap/kittybrowser`). The README lists it as optional, next to tmux and
  `gh`.
- Every session's standing instructions gain a paragraph when `kb` is
  installed: the browser's name; that the user sees the same page; the
  `kb ctl -i <name>` commands worth knowing (`open`, `text`, `click`, `type`,
  `screenshot`, `console`); and the command that opens the Ghostty window when
  the browser is not running. So the agent can put a page in front of you by
  itself. Sessions outside managed worktrees, and the ChatGPT and Claude
  chats, get the paragraph too.
- The agent's `kb` commands are shell commands like any other and follow the
  session's permission level; avi allows nothing extra for them. *(My call.)*
  So an agent that must ask before running commands also asks before browsing,
  and with nobody there to answer, it waits.

### On a cloud machine (stage 2)

All of avi runs on the machine, and your computer only shows its screen. The
browser runs on the machine too, so the agent has it with nobody connected.

- **Install.** Setting a Sprite up also installs Chrome and `kb` (a fixed
  version, checked against its checksum, like Neovim). On your own server
  (`"ssh"`) avi installs nothing, as today; without `kb` there, `O` says so.
- **The agent.** Its paragraph differs in one line: when the browser is not
  running, it starts a hidden one (`kb --headless --name <name> <url>`).
- **`O` on the machine.** avi there cannot open a window on your computer, so
  it asks: it writes a private escape sequence with the browser's name and the
  dev server's URL to its terminal. avi on your computer, which shows the
  machine in a tab (`C`), catches it and opens a Ghostty window running
  `avi cloud browser <name> [url]`.
- **`avi cloud browser <name> [url]`** (new, on your computer) connects to the
  machine with a terminal and there: if a hidden browser of that name is
  running, notes its page and stops it; then starts `kb --name <name>` in the
  terminal, on that page, or else on the URL given. So you see where the agent
  is. The page loads again: logins are kept, a half-filled form is not.
  Hours after the agent finished, its hidden browser has quit, and `O` opens
  the dev server's URL; avi does not remember the last page. *(My call.)*
- If the browser is already in a window, `O` on the machine says so and sends
  nothing.
- **From a plain shell.** `avi cloud` run outside avi has nothing to catch the
  request. avi on your computer tells the machine whether it is there to
  listen; when it is not, `O` shows the command to run yourself in another
  Ghostty window: `avi cloud browser <name>`.
- **Closing.** Closing the window ends that browser. The agent's next use
  starts a hidden one again.
- **Cost.** An open window is a connection, and keeps the machine awake. The
  window closes itself after 30 minutes without a key or the mouse from you,
  even while the agent is using the browser: the agent goes on with a hidden
  one. *(My call: the limit on spending wins over watching hands-off.)* A
  hidden browser already quits after ten idle minutes.

## Approaches

Where you see the page:

1. A Ghostty window beside avi. *Chosen.* The real page, live. It sits outside
   avi's screen, because pictures do not pass through a Neovim terminal pane or
   through tmux.
2. A float inside avi, like the terminals. Stays in the cockpit, but kb can
   only draw the page out of characters there.
3. avi paints snapshots of the page itself. Pictures inside avi, but not a live
   page, and a much larger build.

Where a cloud session's browser runs:

1. On the cloud machine. *Chosen.* The agent can browse while your computer is
   off. It needs Chrome on the machine, is slower to look at, reloads the page
   when it goes from hidden to shown, and an open window keeps the machine
   awake.
2. On your computer, reached by the cloud agent through the connection. Fast
   and nothing to install, but no browser for the agent when you are away, and
   a cloud agent would hold a handle into a browser on your computer.

## Constraints

- Anything running as you on a machine can drive pages you are logged in to in
  its `kb`. That is kb's design. Names keep one workspace's logins apart from
  another's by convention, not by permission.
- kb on Linux has had little use, by its author's account.
- Requires Neovim 0.10, which has the event (`TermRequest`) for escape
  sequences a terminal buffer does not know.
- Cloud settings come from the user's own file only; nothing here changes that.

## Order of work

1. Stage 1, complete and merged on its own.
2. A test on a real cloud machine, by hand, before any stage 2 code: Chrome
   and `kb` installed on a Sprite, a hidden browser driven with `kb ctl`, and
   the page seen from the Mac in Ghostty over the same SSH command avi uses.
   It costs a few minutes of machine time and needs the user's go-ahead. If it
   fails, stop and return to the user.
3. Stage 2.

## Left to the builder

- The exact command that opens a Ghostty window running a command (expected:
  `open -na Ghostty --args -e …`); try it by hand first, on Ghostty 1.4.0.
- How to tell a browser is running, and whether hidden or shown (expected:
  `kb ctl -i <name> status` and the pane column of `kb list`).
- The escape sequence's number and layout. Only a name and an http(s) URL are
  accepted from it, and they reach the shell as separate arguments.
- What Chrome needs on a Sprite (expected: Google's `.deb`, and
  `KB_CHROME_ARGS=--no-sandbox` if the container refuses its sandbox), and
  whether Codex's sandbox lets the agent start `kb` and reach its socket, here
  and there. If it does not, return to the user with what would have to be
  allowed; do not widen the sandbox unasked.
- Whether a `kb` in a terminal quits when the connection drops; if it does
  not, `avi cloud browser` stops it on the way out.
- How the 30 idle minutes are measured (expected: the terminal device's last
  input time on the machine). If nothing reliable exists, return to the user
  rather than ship without it.
- Tests for the instruction paragraph, the commands avi builds and the
  handling of the escape sequence; the windows are checked by hand.

## What the hand tests showed (2026-12-28)

On this computer, kb 0.4.0, Ghostty 1.4.0:

- `open -na Ghostty --args -e <kb> --name <name> <url>` opens the window.
- `kb ctl -i <name> status` exits 0 only while that browser runs. `kb list`
  shows `none (headless; …)` in its third column for a hidden one, and nothing
  there for one in a Ghostty window.
- Chrome outlives kb's answer to `quit` by about half a second and writes its
  profile on the way out; its processes carry `--user-data-dir=<profile>`.
- Codex's sandbox (`workspace-write`) blocks kb: `kb ctl` reports the browser
  as not running, and starting one fails with `locking: Operation not
  permitted`. With kb's folder allowed as a Unix socket
  (`codex sandbox --allow-unix-socket ~/.kittybrowser`), driving works.
  Opening a Ghostty window from inside the sandbox fails either way.

On the Sprite `avi-avi-573dcb` (Ubuntu 26.04, x86_64, 2 CPUs, 4 GB):

- Google's `.deb` installs with `apt-get` in 44 s and takes about 0.9 GB of
  disk; kb's `install.sh` puts 0.4.0 in `~/.local/bin`. Both are still there.
- Chrome needs no `--no-sandbox`, no display and no extra flags.
- A hidden browser starts and is driven with `kb ctl`. With it running, about
  0.7 GB of the 4 GB is left free.
- A Ghostty window on the Mac running avi's own SSH command with a terminal,
  and `kb --name <name> <url>` on the machine, shows the page "in pixels, with
  kitty graphics". Stopping the hidden browser first and starting the shown
  one on its URL (the second column of `kb list`) works.
- kb chose scale 1 there; a Mac viewer wants `--scale 2`.
- The last input time of kb's terminal is `stat -c %X /dev/<its tty>`; it did
  not move while only the page was drawn.
- When the connection drops, kb and Chrome on the machine stop by themselves.
- Codex's sandbox blocks `kb ctl` there too.

Letting Codex's sandbox reach kb (tried with `codex sandbox`, 0.180.0, macOS):

- The old settings avi uses (`sandbox = "workspace-write"`,
  `sandbox_workspace_write.*`) have no key for Unix sockets.
- A permission profile works, and keeps the internet closed, only in this
  form: `features.network_proxy = true`, and a profile that extends
  `:workspace` with `network.enabled = true`, `network.mode = "limited"` and
  `network.unix_sockets = { "<~/.kittybrowser/kb-NAME.sock>" = "allow" }`.
- `network.enabled = true` without the proxy opens the whole internet to the
  sandbox; the socket entry without `enabled` does nothing.
- Codex's documentation says profiles do not combine with the old settings:
  where `sandbox` is given, the profile is ignored. Not tried: the profile
  through avi's own connection to Codex, on Linux, or with the write access
  avi gives to the repository's Git folder.

Stage 2 on the Sprite `avi-avi-573dcb` (2026-12-30):

- avi's own install put the pinned kb 0.4.0 in `~/.avi-tools/bin` in 12 s.
  Chrome was already there, so the Chrome step has not run on a new machine.
- `avi cloud browser`, started in a Ghostty window by the command avi builds,
  swapped a hidden browser for a shown one on the same page, at scale 2, "in
  pixels, with kitty graphics".
- The terminal's idle time is not reset by an animated page or by the agent's
  `kb ctl` commands. A real 30-minute close was not waited for.
- A request written by avi's code in the machine's Neovim (0.13.0) arrived
  through SSH in a Neovim terminal here and was parsed. `O` pressed in a live
  cloud tab has not been tried.
