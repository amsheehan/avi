# IDE mode

Size: a project.

## Intent

avi's screen is built for steering agents: a sidebar, a transcript, a composer.
Files do open in it, but as plain buffers with no language support. The user
wants to flip the whole screen to a conventional editor and back with one key,
so that editing by hand has formatting, linting, LSP, Treesitter, icons and a
file tree. They asked for LazyVim to provide all of that rather than avi
growing its own. The user did not say more about why than this.

They are also replacing LunarVim, which has been removed from their machine,
so this editor becomes their everyday Neovim too.

## Goals

- One key switches from the agent view to the IDE, and the same key switches
  back.
- The IDE is LazyVim, running as the user's normal Neovim configuration
  (`~/.config/nvim`), so `nvim` in any shell is the same editor.
- Each mode has full control of its own keys. The switch key is the only key
  the two share, and it collides with nothing in either.
- Both sides stay alive while hidden. Coming back to the IDE finds the same
  files open, unsaved edits intact and language servers warm. Coming back to
  avi finds the same session, scroll position and unsent draft.
- The switch plays a transition: the aVi logo dithers across the current
  view until it is covered, and clears from the other.
- The IDE opens on the workspace the user is pointing at.
- A file chosen in one of avi's panes opens in the IDE, at the chosen line.
- While in the IDE, the user can see at a glance how many things need them
  in avi, by project.

## Non-goals

- Showing in the sidebar that a workspace has an IDE running.
- avi shipping or maintaining its own editor configuration or plugin list.
- A setting for the switch key.
- Supporting Neovim older than 0.13.

## Anti-goals

- LazyVim's keys, statusline, theme or autocommands appearing in the agent
  view, or avi's in the IDE. The one exception is the attention badge below,
  which the user asked for.
- avi writing into `~/.config/nvim` after the one-time setup the user agrees
  to.
- Losing unsaved edits because of a switch, a quit, or a closed terminal.
- Leaving Neovim processes running for ever with nothing attached to them.

## Approaches

1. **Two Neovims, one screen, swapped with `:connect`. Chosen by the user.**
   avi's UI and the IDE each run as their own Neovim server. The terminal's
   Neovim client shows one at a time, and `:connect` moves it to the other.
   The IDE gets the real terminal, so every key and colour behaves as when
   LazyVim runs alone, and both servers keep running while hidden. It relies
   on a feature that is new (0.12, reworked in 0.13), so avi's minimum
   Neovim becomes 0.13.
2. **LazyVim in a full-screen terminal window inside avi.** Works on 0.11.2
   and reuses what avi's terminals do. Its keys would pass through Neovim's
   terminal emulator, whose support for modern key encoding is still marked
   experimental, so the IDE would not have full control of its keys.
3. **Load LazyVim into avi's own Neovim.** Ruled out: its global keys,
   statusline and theme would bleed into the agent view.
4. **Quit avi's UI and start the editor, then the reverse.** Ruled out: every
   switch would restart a process, losing open files, and nothing could draw
   a continuous transition.

## What the spike showed

A throwaway test of approach 1 on Neovim 0.13.0, driven through tmux, first
with two bare Neovims and then with LazyVim's official starter as the IDE, in
a scratch directory. None of its code or files is kept.

- `:detach! | connect <address>` moves the screen to the other server. Six
  round trips in a row worked, driven by a mapping on each side, and each
  server kept its buffers while hidden.
- `:detach!` has to be issued each time before `:connect`. Without it the
  server being left is stopped.
- Connecting to an address where nothing listens leaves the screen where it
  was, with an error message. Nothing is lost.
- When the server on screen quits, the terminal's client exits with it and
  the user lands in their shell, while the hidden server keeps running. An
  `ExitPre` autocommand on the IDE side that runs `connect <avi's address>`
  hands the screen back to avi first. This worked.
- When the terminal is closed while the IDE is on screen, both servers keep
  running in the background with no screen. Nothing stops them.
- LazyVim works as the second server when it is started the way a terminal
  client starts its own (`nvim --embed --listen <address>`): startup waits
  until the screen attaches. Its plugin installer ran on screen on the first
  attach, then its start screen showed. A language server attached to an
  opened file and reported a diagnostic. An unsaved edit survived a round
  trip to the other side. Started with `--headless` instead, startup would
  run with no screen, which this design does not rely on.
- With the `ExitPre` hook, `:qa!` in LazyVim returned the screen to the other
  side and the IDE's process ended.
- A full-screen float with `winblend=100` covers only the cells that hold a
  character and shows the screen beneath through the cells that hold a
  space. So a transition can cover and uncover single cells over a live
  view. Building and drawing a frame at 220x60 took 0.4 ms on the Lua side.
- An `--embed --listen` server started with `/dev/null` as its input stays
  alive before any screen attaches and after its terminal is killed, and
  `UILeave` fires in it when that happens.
- avi's own server is a child of the terminal's client, so it can tell that
  the terminal has gone by watching its parent process. After a round trip,
  killing the terminal leaves avi's server running with no screen; nothing
  in Neovim stops it.
- A Neovim that inherits `VIMRUNTIME` from another Neovim of a different
  version cannot load its own Lua modules. avi's Neovim passes `VIMRUNTIME`,
  `NVIM` and `NVIM_LOG_FILE` to everything it starts.

## Behaviour

**Switching to the IDE.** From Normal mode anywhere in avi, the switch key
dissolves the agent view out, moves the screen to the IDE and dissolves the
IDE in. `:AviIde` and an entry in the command palette do the same.

**Which IDE.** The workspace avi's other commands would act on: the row under
the cursor in the sidebar, otherwise the open session's workspace. On a
project's heading, or with no workspace, the repository's main checkout. This
is the rule `Ctrl-\` and `Ctrl-F` follow. Each directory has its own IDE, and
its working directory is that directory.

**First time and later times.** The first switch for a directory starts its
IDE, which opens on LazyVim's own start screen. Later switches return to it as
it was left.

**Switching back.** The same key, in Normal mode in the IDE, dissolves back to
avi as it was left. LazyVim's key hints list the key.

**Files the agent changed meanwhile.** On arriving in the IDE, open files that
changed on disk are reloaded. A file that also has unsaved edits gets
Neovim's usual warning instead.

**An agent needs the user while the IDE is on screen.** avi treats this as
the user not looking at avi: the macOS notification and the sound fire for
every session, including the one that was open when they switched, and that
session keeps its unread mark.

**The attention badge.** While anything needs the user, the IDE shows one
short line at the right end of its top row, for example
`avi  cograph 2 · tabby 1`: each project with the number of its workspaces
that need them. A workspace needs them when its sidebar row would show `?`
(an approval, a question or a plan review), `✗` (a failed turn or setup) or
`●` (finished or asked while they were elsewhere). The badge updates as
that changes and disappears when nothing is waiting. It takes no keys and
never takes focus; the switch key is how to act on it.

**Opening a file from avi.** `Enter` in the `Ctrl-F` pane, `Enter` and `e` in
the Changes pane, and `c` on the welcome screen open the file in the IDE at
that line, with the same transition as the switch key. The IDE is the one
for the directory the pane was looking at. avi's main window no longer
shows files itself.

**Quitting the IDE.** `:qa`, or LazyVim's own quit key, ends that IDE and
returns the screen to avi. Neovim's usual prompt about unsaved files applies.

**Quitting avi.** IDEs with nothing unsaved are stopped. If any has unsaved
files, avi shows them in a pane like the Changes pane: the unsaved files on
the left, grouped by IDE, and on the right the selected file's unsaved edits
as a diff against the file on disk. From there: save all and quit, quit
without saving, or cancel.

**The terminal closes while the IDE is on screen.** An IDE with unsaved files
keeps running, and the next switch to its directory returns to it. IDEs with
nothing unsaved stop. avi's own hidden UI stops, as it does today when its
terminal closes. Agents and dev servers carry on in the background process
as always.

**Archiving or deleting a workspace.** Its IDE is stopped. If it has unsaved
files, the same pane is shown first, with the same three choices. A
workspace whose IDE has unsaved files is not archived automatically after
its pull request merges.

**The transition.** The aVi logo put through a retro-computer dither, at the
user's request, after dithereffect.com's "Retro Computer" method in its
Spectrum style: cells two characters wide with one ink colour each, pixels
an eighth of a character (braille dots), a 4x4 ordered dither. The logo
appears in the middle of the outgoing view as dither dots, the dots spread
outward, cells snap into flat blocks of colour, and the screen ends as a
solid mosaic that hides the move to the other side. The other side starts
from the same mosaic and plays it back. Three of that site's controls are
animated: Threshold Bias, Flat Areas, and slightly Columns. The whole switch
lasts 450 ms, half on each side. `"animations": false` switches at once with
no transition. The look is the user's to judge by eye through a demo
command; that check does not hold up the rest of the work.

**The switch key.** A Leader key, at the user's request, mapped in Normal mode
on both sides. In avi's composer in Insert mode it is also on `Ctrl-G`
followed by the same key, as avi's other Leader keys are. In the IDE in
Insert mode, and in any terminal on either side, leave that mode first. The
key is `<Leader>;`, chosen by the user. It is free on both sides, checked
against avi's mappings and LazyVim's published keymaps including its extras.

**No Neovim configuration yet.** If `~/.config/nvim` does not exist, the first
switch asks whether to set up LazyVim. On yes, avi installs LazyVim's official
starter there and opens the IDE, which downloads its plugins on that first
run. On no, nothing is written and the screen stays on avi. If a
configuration exists, avi uses it as it is, whatever it contains.

**When it cannot open.** A message, and the screen stays on avi: the workspace
is archived, its worktree is not ready, or the IDE failed to start.

**Neovim older than 0.13.** avi does not start: it says which version it
needs and which it found, and exits.

## This machine

Neovim 0.13.0 is installed from Homebrew. The old 0.10.4 in `~/.local/bin`
still comes first on `PATH`, because avi was running on it when the upgrade
was done; the user removes it, with its runtime, while avi is stopped. That
has to happen before an avi that requires 0.13 is used here. The plan can
assume `nvim` is 0.13 and must not remove anything itself.

## The user's own configuration

Separate from avi's code, and done once on this machine: a LazyVim
configuration in `~/.config/nvim` that restores what their LunarVim setup did.
From the removed `config.lua`:

- Format on save. Prettier for TypeScript, JavaScript, CSS, HTML, JSON and
  Markdown; Black for Python; StandardRB for Ruby.
- ESLint. Ruby with Solargraph for completion only, StandardRB for
  diagnostics and formatting. Rendered Markdown.
- Tokyonight, relative line numbers, two-space indent, system clipboard,
  `Shift-H` / `Shift-L` between buffers. These are LazyVim's defaults.
- The file tree stays rooted at the directory the editor was opened in.
- Text search includes hidden and ignored files, except `.git`,
  `node_modules`, `.next`, `dist` and `pnpm-lock.yaml`.

Not carried over: the `Ctrl-\` floating terminal (avi has its own, and
LazyVim has `Ctrl-/`), the dashboard art, and Tailwind's language server,
which the old configuration had switched off.

## Constraints

- Neovim 0.13 or newer for all of avi. The README's stated minimum and
  install line change with it. avi's existing tests pass on 0.13.0.
- The IDE runs the user's configuration with nothing of avi's in
  `~/.config/nvim`. avi's side of it (the switch key, the transition, handing
  the screen back on quit, reloading changed files) is loaded from avi's own
  directory when avi starts the IDE.
- The IDE must be started without `VIMRUNTIME`, `NVIM` and `NVIM_LOG_FILE`
  from avi's Neovim.
- An IDE can outlive the avi UI that started it, and avi's UI gets a new
  address every run. So the IDE has to be told avi's current address at each
  switch, not once at start.
- An IDE has to be findable again from its directory alone, after avi
  restarts, as avi's tmux terminals are.
- The address to connect to must be checked before the transition starts, so
  a failed switch never leaves the screen covered.

## Calls made here, not by the user

- The IDE opens on LazyVim's start screen, not on a particular file.
- avi refuses to start on a Neovim older than 0.13, where a softer choice
  would keep the rest working and only disable the IDE.
- While the IDE is on screen, notifications and sounds behave as when avi
  is out of sight.
- Where the attention badge lives, what it counts, and that it only shows
  while something is waiting.
- Archiving and deleting show the same unsaved-files pane as quitting, and
  the automatic archive after a merge holds back for unsaved files.
- `c` on the welcome screen opens the configuration file in the IDE too.
- Quitting avi stops IDEs, asking first when files are unsaved.
- An IDE with unsaved files survives a closed terminal; others stop.
- Quitting the IDE returns to avi and does not leave the user in the shell.
- `Ctrl-G` plus the key from the composer's Insert mode.
- LazyVim's official starter for a machine with no configuration, behind a
  question.
- A command palette entry and `:AviIde`, like other features.
- The transition's starting look and speed.

## Found along the way, not part of this design

avi's Neovim hands `VIMRUNTIME` to agents, dev servers and its long-lived tmux
server. With Homebrew's Neovim that path, and the path avi uses to restart its
background process, contain the version number
(`/opt/homebrew/Cellar/neovim/0.13.0/…`). After a later `brew upgrade neovim`,
`nvim` typed in a floating terminal, or run by an agent, would fail until avi
and its terminals are restarted. Worth its own fix.

## Left to the builder

Module and file layout, function names, how IDE servers are started, named,
found and stopped, which process owns them, how the two sides pass avi's
address and the transition's colour, and test structure. Tests should cover:
the directory an IDE starts in, one IDE per directory, a second switch
returning to the same IDE with an unsaved buffer intact, switching back,
quitting the IDE returning to avi, archive and delete stopping the IDE, the
unsaved-files pane and its three choices, the attention badge, opening a
file at a line, the cleaned environment, a missing configuration, a failed
connect leaving avi on screen, and `animations` off.
The spike drove a real terminal client through tmux; the tests can do the
same. Update the in-app help and the README.
