# Floating terminal

Size: a small change.

## Intent

LunarVim shows a floating terminal on `Ctrl-\` (`Cmd-\` in Ghostty). The user
wants the same in avi, and will probably run servers in it. So it has to be
one keypress away from anywhere, and what runs in it has to survive hiding the
window and quitting avi.

## Goals

- `Ctrl-\` shows and hides a floating shell from any avi window.
- Each workspace has its own shell, in its own worktree.
- With no workspace, the shell opens in the main checkout, where Spotlight
  expects a server to run.
- A server keeps running while the window is hidden and after avi quits.

## Non-goals

- LunarVim's `Alt-1/2/3` split terminals.
- Listing the shell in the sidebar, or marking that something runs in it.
- Changing avi's own dev servers. `dev_autostart` keeps its default.

## Approaches

1. **A separate tmux shell per workspace, unknown to the sidebar. Chosen by
   the user.** Closest to LunarVim, and works without a workspace. Nothing on
   screen shows that a hidden server is still running.
2. **Float the workspace's existing Shell session.** Visible in the sidebar,
   but adds a row per workspace and needs a workspace to exist.
3. **A plain Neovim terminal, as LunarVim does.** Ruled out: it ends with the
   editor, and servers with it.

## Behaviour

**Which shell.** The workspace avi's other commands would act on: the row under
the cursor in the sidebar, otherwise the open session's workspace. On a project
heading, or with no workspace, the repository's main checkout. It is a login
shell (`$SHELL -l`), created on first use and reattached afterwards.

**More than one.** As in LunarVim, a number typed first in Normal mode picks a
terminal: `2 Ctrl-\` opens the workspace's second. Without a number, the one
used last opens or, if it has ended, the lowest-numbered one still running.
(Added after the first version, at the user's request.)

**The window.** Centred, rounded border, 20 columns narrower and 10 lines
shorter than the screen (at least 80x20, never larger than the screen). It
follows a resize. The title names the workspace or repository. It opens ready
to type in.

**Hiding.** `Ctrl-\` again, or moving to another window. Focus returns to the
window it was opened from, in Insert mode if that is where the user was.

**Ending.** `exit` ends the shell and closes the window. Archiving or deleting
the workspace ends its shell, including the automatic archive after a merge.
The main checkout's shell ends only with `exit`; deleting the project leaves
it alone.

**Keys.** `Ctrl-\` works in Normal, Insert and Terminal mode, including from
avi's terminal sessions. Inside the float, `Ctrl-]` goes to the sidebar and
`Ctrl-Z` suspends avi, as in avi's other terminals. Everything else, including
`Ctrl-H/J/K/L`, goes to the shell. While another popup (a list, the help, the
`Ctrl-F` pane) has focus, `Ctrl-\` does nothing.

**Scrolling and copying.** The mouse wheel scrolls back through tmux's history.
Dragging selects text and copies it to the macOS clipboard.

**When it cannot open.** A message, and no window: tmux is missing, the
workspace is archived, or its worktree is not ready yet.

## Constraints

- Uses avi's private tmux server (`lua/avi/tmux.lua`), so the shell outlives
  both the UI and the background process.
- Neovim's own scrollback cannot see tmux's history, hence tmux mouse mode.
  Checked with Neovim 0.10.4 and tmux 3.7b: the wheel scrolls inside a float.
- tmux session names are derived, not stored: `float-<workspace id>`, or
  `float-<hash of the directory>` for a main checkout, then `_2` and so on for
  further terminals. The background process kills all of a workspace's on
  archive and delete.

## Calls made here, not by the user

- Returning to Insert mode after hiding.
- Dragging copies to the clipboard. With tmux's mouse mode on, a selection
  would otherwise stay inside tmux.
- `Ctrl-]` and `Ctrl-Z` matching avi's other terminals.
- A command palette entry and an `:AviTerminal` command, like other features.

## Left to the builder

File layout, function names, and test structure. Tests should cover: toggling,
one shell per workspace, the main checkout, survival after the UI detaches,
archive and delete ending the shell, and `exit` closing the window. Update the
in-app help and the README.
