# Mark where the answer starts

Status: approved 2026-12-28.

**Why.** Progress notes, steps and the final answer looked alike, so it was hard
to tell at a glance where to start reading when the agent was done.

**What.** A divider above the answer, and everything before it faded:

```
  ● Ran  make test                         ← faded

━━ ✦ Answer ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━  ← bold green
All tests pass.
```

- The answer is what the agent wrote after its last step. Its divider appears
  when the turn ends; earlier turns keep theirs.
- Everything above the latest answer is faded, except while the cursor is up
  there. Nothing is faded while the agent works. The pinned prompt stays bright.
- An answer taller than the window is shown from its start, if you were at the
  end when the turn ended, or when you open a session with an unread answer.
- The divider is not part of the text, so it is never copied.
- Views of delegated agents are unchanged.
- The colours are the highlight groups `AviAnswer` and `AviFaded`.

## Approaches

1. A divider above the answer. *Chosen*, with fading (3) added.
2. A coloured bar down the whole answer. Too much like the bar on your prompts.
3. Only fade what came before. Subtle, and makes the progress notes harder to
   read; hence full brightness while the cursor is there.
