# Session numbers: hold Cmd to jump to a session

Status: approved 2026-12-28.

**Why.** Reaching a session in the Sessions pane takes several `j`/`k` presses.
The Claude desktop app numbers its sessions while Cmd is held; avi should too.

**What.** With the cursor in the Sessions pane, holding Cmd shows a number at the
right edge of each session and sub-agent on screen. Cmd and that number opens it,
as `Enter` on its row would.

```
 Pinned
 ✓ Fix login redirect          1
 aVi  ~/Developer/avi
 ⠋ Jump to sessions            2
   ▾ 2 agents
     ├ ⠋ Explore sidebar       3
     └ ✓ Check tmux            4
```

- Numbers run from the top, across projects, for the first nine sessions and
  sub-agents on screen. They cover the time, and follow scrolling.
- Not numbered: headings, folded agents, a workspace's row when its sessions are
  listed below it, and the Dot, ChatGPT and Claude rows.
- A pinned session is numbered once, where it appears first.
- Elsewhere in avi, Cmd and a number does nothing.

## Approaches

1. **A macOS helper reports Cmd; Ghostty sends Cmd-1 as Alt-1 (chosen).** Works
   through tmux. Costs Ghostty's own Cmd-number tab switching, which the user
   accepted, and works only where avi runs on the Mac itself.
2. The terminal's own key reporting. tmux does not pass a held modifier on.
3. A key such as `'` that shows the numbers. No setup, but not hold-Cmd.

## Builder's calls

- The helper runs only while avi has focus and the cursor is in the pane.
- Alt and a number works without the helper, so also over SSH, without numbers shown.
- Cmd-number itself is mapped too, for terminals that pass it on.
