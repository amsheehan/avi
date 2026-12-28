# Mark the open session in the sidebar

Status: approved 2026-12-28.

**Why.** The session open in the chat pane had the same grey band as the
cursor's row. With the cursor elsewhere, two bands looked alike and nothing said
which one was open.

**What.** The grey band is only the cursor. The open session has a bar at the
left edge, on both of its lines, and its name in the same colour:

```
  my-app  ~/dev/my-app
▌ ✓ Fix login redirect        4m   ← open
▌   dragonfly +12 −3
  ⠋ Add dark mode             now  ← cursor: grey band
    panther +40 −8
```

- The block cursor is hidden on the open session's rows, so it does not cover
  the bar; the grey band still shows where the cursor is.
- Status marks, the unread dot and the glow when work ends stay as they are.
- The same goes for pinned rows, sessions nested under a workspace, delegated
  agents, and the Dot, ChatGPT and Claude rows. A pinned session is marked in
  both places.
- The colour is the highlight group `AviOpen`, linked to `AviAccent`.

## Approaches

1. A bar and a coloured name. *Chosen.* Clear in any colour scheme, and still
   seen when the cursor is on the same row.
2. Another background colour. Smaller, but faint in many colour schemes and lost
   under the cursor's band.
3. A status icon of its own. Hides whether the session is running, done or
   waiting for you.
