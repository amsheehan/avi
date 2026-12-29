# Cloud sessions in the same list

Status: requested 2026-12-28. Replaces avi's own screen on the cloud machine.

**Why.** Cloud sessions were in a second avi, on the machine. Nothing on the
computer's own list said they existed, and seeing them meant switching.

**What.** A project lists its sessions wherever they run. One on its cloud
machine has a cloud after its name, and in the bar above its conversation. It
opens, answers, shows changes and archives like any other.

```
 aVi  ~/Developer/avi
 ⠋ Fix login redirect 󰅟        1m
   heron +12 −3
 ✓ Jump to sessions            2h
```

`C` on a project starts a session there. The first time it sets the machine up,
in the floating pane.

## How

- `avi bridge` runs on the machine and talks to its background process. The UI
  starts it over SSH; each side writes JSON, one message per line.
- `remote.lua` holds the machines. The client merges their state into its own.
  Ids get `@<machine>` and folders become `cloud://<machine>/…`, so a call, a
  Git command or an opened file finds its own way.
- The last known state is kept on disk, so the list is complete while the
  machine sleeps.

## Approaches

1. **JSON lines over SSH (chosen).**
2. Neovim's own RPC to the machine. Less code, but RPC goes both ways: the
   machine, or an agent on it, could run code on the user's computer.
3. Syncing state files. Cannot answer an approval or stream a turn.

## Builder's calls

- An open connection keeps a Sprite awake, and billed. avi connects when a cloud
  session is used, stays while an agent works, and leaves after two quiet
  minutes; with a terminal, log or preview open, after thirty.
- A dropped connection is retried only while work was going on there.
- Not in the cloud: Spotlight, which needs the commits on this computer.
- The machine belongs to the repository. A project can't be deleted while it has
  sessions there, or they would vanish while the machine goes on costing money.
