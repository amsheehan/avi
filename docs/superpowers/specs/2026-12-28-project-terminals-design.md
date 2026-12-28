# Project terminals

Size: a small change. Approved by the user on 2026-12-28. It replaces the parts
of `2026-12-27-floating-terminal-design.md` on which shell opens, and its
non-goal of marking that something runs.

## Intent

A server left running in a hidden floating terminal is easy to forget, because
nothing in avi shows it. And a set of terminals for every worktree is more than
the user needs: terminals should belong to the project.

## Behaviour

- **Whose terminals.** A project has one numbered set. `Ctrl-\` opens it from the
  project's heading and from any of its sessions, including a new session that
  is still a draft. On Dot, on a chat, or with nothing selected, a message says
  to go to a project or one of its sessions.
- **Folder.** Terminals start in the project's folder, also from a session that
  works in a worktree. If the folder is gone, a message says so.
- **What is running.** A line under the project's heading lists each terminal
  that is running something: `▶ 1 npm run dev  ▶ 3 sleep 60`. Terminals at a
  prompt are not listed; with none running there is no line. It is updated about
  every 5 seconds. When space is short, commands are cut and at last left out,
  as in `▶ 1 2 3 4`; every number stays.
- **Colours.** Terminal 1, 2, 3 and so on each have their own colour, the same in
  the sidebar and on the terminal's border and title. Six colours, then again
  from the first. None is the red avi uses for failures.
- **Ending.** Deleting the project ends its terminals; the confirmation counts
  the running ones. Archiving or deleting a session leaves them alone.

Everything else (numbers, hiding, keys, scrolling) stays as it was.

## Approaches

1. **Look at what each terminal's shell has started. Chosen.** Shows the real
   command and catches jobs started with `&`.
2. **Ask tmux for the foreground program.** Simpler, but shows `node` for
   `npm run dev` and misses background jobs.
3. **Have the shell report its commands.** Exact, but needs changes to the
   user's zsh setup.

For opening, the user first asked for the heading only, then chose to allow
sessions too.

## Constraints

- tmux session names stay `float-<hash of the folder>`, then `_2` and so on, so
  the main checkout terminals that are already running carry over.
- Two projects may have the same folder. They share terminals, which end when
  the last of them is deleted.
- Command lines can contain secrets, so they are never written to disk.

## Calls made here, not by the user

- "Color code them" is read as one colour per terminal, since every terminal in
  the line is running and a status colour would be the same for all.
- The folders of a program and its script are left out: `/opt/homebrew/bin/node`
  shows as `node`.
- Archiving or deleting a workspace still ends the terminals that an older avi
  gave it, which nothing can open any more.
