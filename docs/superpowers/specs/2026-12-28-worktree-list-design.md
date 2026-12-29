# Worktree list: see every worktree, clear leftovers

Status: approved 2026-12-28.

**Why.** A worktree can outlive its workspace, for example when cleanup after
an archive fails. The sidebar and `avi ls` start from avi's list of workspaces,
so neither shows it.

**What.** "Worktrees" in the command palette opens a float built from what is
on disk, leftovers first:

```
╭ Worktrees ─────────────────────────────────────────╮
│ ! test    sm-os   no workspace · 298M              │
│   badger  avi     Does archiving a session clean…  │
╰ D delete leftover ─────────────────────────────────╯
```

- A leftover is a worktree with no workspace, or whose workspace is archived.
- Only leftovers can be deleted here; archiving removes the others.
- Deleting asks first, and again if there are uncommitted changes. Branches with
  unmerged commits are kept, as when archiving.
- Worktrees avi did not make are left out: they may be in use, and avi can't tell.
- If the repository is gone, avi says so and leaves the folder alone.

## Approaches

1. A list in the command palette. *Chosen.* Shows everything and clears
   leftovers in one place, but has to be opened.
2. A sidebar section shown only when there are leftovers. Noticed without
   looking, but takes space, polls the disk and doesn't show all worktrees.
3. An `avi worktrees` command. Smallest, but outside the UI.
