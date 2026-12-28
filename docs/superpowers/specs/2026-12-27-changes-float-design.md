# Changes view: file tree and diff in a float

**Why.** The changes view was one buffer of raw `git diff` text: no line
numbers, no language colours, header noise, and a file list that scrolled away.
Reviewing an agent's work should feel like GitHub's "Files changed".

**What.** A large float over the whole UI. Left: branch, pull request and
totals above a tree of the changed files. Right: the selected file's diff.

- One file at a time; moving in the tree updates the diff, `]f` / `[f` step
  through files from either pane.
- Unified by default, with old and new line numbers in the gutter, syntax
  colours, full-width red and green lines, and long lines wrapped. `t` switches
  to side by side, which cuts long lines.
- Every action of the old view keeps its key. `q` returns to where you were.
- Leaving for another window closes the float; pickers open above it.

**Approaches.** Unified (chosen: each line gets the full pane) or side by side
(easier to compare, but about 60 characters a side on a 160-column screen).

**Not included.** Folding directories, word-level highlights, expanding
context, and any change to Spotlight's own diff screen.
