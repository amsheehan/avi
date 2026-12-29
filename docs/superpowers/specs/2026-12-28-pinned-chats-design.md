# Pinned chats: Dot, ChatGPT and Claude above the sessions

Status: approved 2026-12-28. The Dot launch was proven by hand the same day.

**Why.** Some questions don't belong to a repository or a worktree. Today every
conversation has to be a session in a project.

**What.** Three fixed rows at the top of the Sessions pane, above all projects:

```
 ◇ Dot
 ○ ChatGPT ●                12m
 ○ Claude                    2h

 avi  ~/Developer/avi
 ✓ Fix login redirect        5m
```

`Enter` on ChatGPT or Claude opens a float listing that agent's chats, newest
first. `Enter` on Dot opens the Dot conversation straight away.

```
╭ Claude chats ────────────────────────────╮
│  + New chat                              │
│  ○ Explain Postgres advisory locks    2h │
│  ✓ Trip packing list                  3d │
╰ Enter open · n new · R rename · D delete ╯
```

## Decided by the user

- Claude and ChatGPT each have many chats: create new ones, and pick from a
  list in a floating pane.
- Dot is a separate, single conversation, and its row is above the other two.

## ChatGPT and Claude chats

- They use avi's normal chat view: composer, streaming, attachments, model
  picker, interrupt, unread marks and notifications.
- ChatGPT chats run through Codex with its ChatGPT login; Claude chats run
  through Claude Code. They are avi's own conversations: chats from chatgpt.com
  and claude.ai do not appear here, nor these there.
- "New chat" opens a draft; the first message creates the chat, and the agent
  names it. `/clear` starts a new chat with the same agent.
- All chats run in one shared folder, `<state>/pinned-chats`, with no repository,
  worktree, setup command or dev server. Permissions follow the configuration.
- The configured model and effort apply only to the configured provider; the
  other agent uses its CLI's default.
- A row shows the state that most needs attention among its chats, a `●` for
  unread ones and the time of the latest message.
- Switching a chat's agent with `<Leader>m` moves it to that agent's list.
- Forking a chat makes another chat. `Ctrl-P` and Recent sessions list chats
  too. Chats stay until deleted, and deleting asks first.
- Workspace actions (changes, pull request, dev server, archive, add) do
  nothing on the pinned rows.

## Dot

- Shows Codex's own Dot screen in the main pane, in avi's private tmux server,
  so it stays connected while hidden. `Ctrl-]` returns to the sidebar.
- avi starts `codex --no-daemon --enable tui_dots` and types `/dot` once Codex
  is ready. `--no-daemon` matters: Codex's shared background server otherwise
  asks to restart, which can interrupt other work and saves the setting.
  Passing `/dot` as the launch prompt does not work: Codex 0.180.0 sends it to
  the model as an ordinary message.
- `Ctrl-C`, Codex's key for closing Dot, returns to the sidebar instead: closing
  would leave a coding prompt behind the Dot row.
- It looks and behaves like Codex, and the row has no unread mark or time.
- It needs tmux, a ChatGPT login in Codex, and a Codex with this feature, which
  OpenAI marks "under development". Without them, `Enter` says what is missing.

## Approaches

Dot:
1. Codex's Dot screen in the main pane. *Recommended.* Real conversation, and
   Codex owns login and transport; looks unlike avi and is experimental.
2. Native avi chat over the private endpoints Codex uses. Consistent and can
   show unread marks, but avi would handle the ChatGPT login and could break
   or breach terms without warning.

Chats:
1. A workspace marked as a chat, with no project. *Recommended.* Reuses
   sending, queueing, storage and the chat view.
2. A hidden "Chats" project. Less daemon code, but every list, picker and
   project action would need to hide it.

## Not included

Importing chatgpt.com or claude.ai history, folders or search within chats,
several Dots, and Dot notifications.

## Left to the builder

Icons, how readiness is detected before typing `/dot`, and state field names.
Tests cover the rows, the float, new/open/rename/delete, `/clear`, forking,
reloading saved chats without giving them a project, and the Dot launch using
the fake `codex`.
