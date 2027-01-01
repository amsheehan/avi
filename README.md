<p align="center"><img src="assets/logo.svg" alt="aVi logo" width="240"></p>

# avi

A Neovim cockpit for AI coding sessions. Describe a task; avi creates a git
worktree for it, installs dependencies, starts a dev server on its own port,
and runs Claude Code, Codex or Gemini there, all in the background. You watch,
steer, review the diff and ship from one keyboard-driven screen, and run as
many sessions side by side as you like.

Requires Neovim 0.13 or newer, Git, and at least one of `claude`, `codex` or
`agy` (Google's Antigravity CLI, which runs Gemini).
tmux is needed only for terminals and Dot, `gh` for pull request status and
code review, and [kittybrowser](https://github.com/graiz/kittybrowser) for the
[shared browser](#the-shared-browser).

## Install

Download a version from [GitHub Releases](https://github.com/amsheehan/avi/releases).
The repository is private, so sign in to the GitHub CLI with an account that
has access. On macOS, [Homebrew](https://brew.sh) can install the prerequisites
with `brew install neovim git gh`. On Linux, install Neovim 0.13 or newer,
Git, and the GitHub CLI through your package manager or their upstream releases.

```sh
tag=v0.1.0-beta.1
(
  set -e
  gh auth status || gh auth login
  download=$(mktemp -d)
  trap 'rm -rf "$download"' EXIT
  gh release download "$tag" --repo amsheehan/avi --dir "$download"
  sh "$download/install.sh" "$tag"
)
```

The installer verifies the tarball and links `avi` into `~/.local/bin`. Add
that directory to your shell's `PATH` if needed. To upgrade or switch back to
an earlier version, repeat the command with that release's tag. If you used
the old clone-based install, remove its launcher symlink from your Homebrew
`bin` directory so your shell picks up the new one.

Install and sign in to one of `claude`, `codex`, or `agy`. Then:

```sh
cd your/project
avi                              # open the UI
avi new "fix the login redirect" # start a session without opening the UI
avi ls                           # list sessions, branches and preview URLs
avi stop                         # stop the background process and dev servers
avi cloud                        # set up a cloud machine for this project (optional)
```

From a source checkout run `./avi`. `./avi test` runs the test suite.

avi opens on a welcome screen with single-key shortcuts: `n` new session,
`N` new project, `p` pick a project to start a session in, `r` recent
sessions, `f` find a file, `t` find text, `c` edit the configuration file in
the [IDE](#ide-mode) of the main checkout, `?` keys and `q` quit. `Ctrl-]` goes
to the sidebar from anywhere.

## How it works

A **project** is a named place to work: one directory (a Git repository, or
any folder) and, optionally, the branch its sessions start from. It also
remembers the permission level you last chose in it. A
**workspace** is one checkout (normally a managed worktree on its own
branch) with one or more **sessions**: chats with an agent, or terminals.
Every workspace belongs to one project.
A background process owns all of it. Agent turns, queued messages, setup
commands, dev servers and pull request tracking keep running when you quit
or suspend the UI, and conversations are saved to disk. The process exits
by itself after five minutes with no UI and no work (thirty if dev servers
are running). After an update of avi, restart the UI; it replaces the older
process once no agent has worked for a few seconds, and starts the dev servers
that ran in it again.

## Starting a session

Press `n` in the sidebar, type a prompt, and send it with `Enter`. Then,
automatically:

1. avi fetches `origin` and creates a worktree on a branch `avi/<animal>`
   from the newest version of the base branch.
2. Git-ignored `.env` files are copied in from your checkout.
3. The setup command runs (`pnpm install`, `npm install`, and so on, chosen
   from the lockfile). The prompt waits for it; a failed setup does not block
   the agent, and `r` in the sidebar retries it.
4. The agent starts on your prompt.
5. The dev server starts with a free port in `$PORT`. The sidebar shows the
   port once it accepts connections; `o` opens it in the browser.

The agent names the session. The name also becomes the branch name
(`avi/otter-fix-login-redirect`) until the branch has been pushed.

Before sending, the draft accepts `<Leader>m` (agent, model, effort),
`Shift-Tab` (mode), `<Leader>P` (permissions), `<Leader>w` (worktree or this
checkout) and `<Leader>b` (base branch). An empty prompt creates an empty
session. Outside a Git repository the session runs in the directory itself.

## Projects

The first session in a directory creates a project named after it, so you
never have to set one up. Create one yourself with `N` in the sidebar (a
directory, then a name) when you want a project listed before it has any
work, or a second project on the same repository to keep two lines of work
apart. A directory inside a repository means the whole repository.

On a project's heading, `n` or `Enter` starts a session in it, `R` renames
it and `D` deletes it. A project can be deleted only once it has no active
workspaces. Archived ones (`za` shows them) are deleted with it, along with
their conversations; the question says how many there are. `b`, on a
heading or any of the project's workspaces, picks the branch new sessions
start from; it takes precedence over `base` in the configuration, and
`<Leader>b` in a draft still overrides it for one session. `avi new` and a
new session in an unlisted directory join the oldest project for that
directory.

## Chats outside projects

The five rows at the very top of the sidebar belong to no project. The first
four are for questions; the last is [Code Review](#code-review).

**ChatGPT**, **Claude** and **Gemini** each keep a list of chats. `Enter` opens the list:
`Enter` opens a chat, `n` starts one, `R` renames and `D` deletes. `n` on the
row itself starts a chat right away, and `/clear` in a chat starts another
with the same agent. Press `/` on the row or in its chat list to search chat
titles and messages. `Enter` opens the selected match. An open chat can be pinned from the command palette, like
any session. They run through Codex, Claude Code and the Antigravity
CLI in one shared folder, with no worktree, so they are not the conversations you
have on chatgpt.com, claude.ai or gemini.google.com.

**Dot** opens the conversation with your ChatGPT Dot. It is Codex's own
screen, so its keys are Codex's, except that `Ctrl-C` and `Ctrl-]` return to
the sidebar, `Esc` leaves Insert mode (`i` returns to it) and `Ctrl-W` with
`h`, `j`, `k` or `l` goes to another pane. `Ctrl-G Esc` sends Codex an `Esc`,
and `PageUp` scrolls back. It needs tmux and a Codex with the Dot screen (0.180.0 has it),
signed in with ChatGPT. avi starts it in the background when avi itself starts,
so that it is ready when you open it; what you type goes to Dot once it is open. OpenAI still marks that screen as under development.

Press `/` on the Dot row or `Ctrl-F` in the open conversation to search the
conversation with Codex's finder, which loads older messages as it searches.
Use `Ctrl-G Esc` to send Escape to the finder. Avi uses the name shown by Codex
when it provides one. Set `dot_name` in `~/.config/avi/config.json` to give the
row a name when Codex shows the generic “Dot” label.

**Code Review** opens the list of [pull requests to review](#code-review).

## The sidebar

Workspaces are grouped by project, with projects in alphabetical order, and
sorted within each by what needs you first. A project with no workspaces
stays listed.

`P` pins a session, from any project. Pinned sessions are listed above the
projects, in the order you pinned them, each with its project's name; they also
stay in their place under their workspace. A pin is kept until you remove it
with `P`, and is hidden while its workspace is archived.

| Mark | Meaning |
| --- | --- |
| `?` | The agent is waiting for an approval, an answer or a plan review, or avi has a question. |
| `✗` | The last turn or the worktree setup failed. |
| spinner | Working, or preparing the worktree. |
| `◆` | Has an open pull request (green once merged). |
| `✓` `■` `○` | Finished, stopped by you, not started. |
| `●` after the name | Finished or asked for something while you were elsewhere. |

The session open in the chat pane has a bar down its left edge and its name in
the same colour (the highlight group `AviOpen`).

The line under each workspace shows its slug, lines added and removed,
unpushed commits, the dev server (`▶ :5173`) and the pull request with its
check status.

A row glows for a moment when its work ends: green when it finished, amber
when it needs you, red when it failed. The dev server's port does the same
once the server accepts connections.

| Key | Action |
| --- | --- |
| `j` / `k`, `Enter` | Move, open. |
| `Enter` on Code Review | List the pull requests to review. |
| Hold `Cmd` | Number the sessions and agents on screen; `Cmd` and a number opens that one. See below. |
| `Enter` on an agent count | Fold or unfold the session's delegated work. |
| `gA` | Pick an agent in the session under the cursor. |
| `n` | New session in the project under the cursor, or a new chat on ChatGPT, Claude or Gemini. |
| `N` / `b` | New project / the project's base branch. |
| `C` | New session on the project's [cloud machine](#cloud-sessions-optional). |
| `a` | Add to the workspace: another chat (fresh, or continuing this conversation), a shell, a Claude Code, Codex or Gemini terminal, or a custom command. |
| `d` | Changes: diff, commit, push. |
| `p` | Pull request: create, open, merge. |
| `s` / `o` | Dev server log (starts the server if needed) / open the preview. |
| `O` | Open the [shared browser](#the-shared-browser), which the agent sees too. |
| `S` | Spotlight: show the workspace's commits in your main checkout. |
| `A` / `D` | Archive (stops everything and removes the worktree, keeps the conversation) / delete. On a heading, `D` deletes the project. |
| `R` / `u` / `x` | Rename (on a heading, the project) / toggle unread / close one session. |
| `P` | Pin the session to the top of the sidebar, or unpin it. |
| `r` | Retry a failed setup, or refresh Git and pull request status. |
| `f` / `/` | Find a workspace file / search text. On a chat row, `/` searches conversations. |
| `za` | Show archived workspaces. |
| `?` / `q` | Help / quit. Work keeps running. |

`Ctrl-P` opens the command palette (in Normal mode, and from the composer in
any mode); it also lists every session. `Ctrl-F` opens the pane for looking
around the code, from the same places. `Ctrl-\` shows and hides a floating
terminal, from anywhere. `Ctrl-]` returns to the sidebar.
`Ctrl-Z` suspends avi.

**Jumping by number.** While you hold `Cmd` in the sidebar, the first nine
sessions and agents on screen show a number, whichever project they are in.
This needs avi to run on your Mac, not over SSH. Terminals also keep `Cmd-1`
to `Cmd-9` for their own tabs, so yours has to send `Alt` and the number
instead. In Ghostty, add this to the configuration file and reload it with
`Cmd-Shift-,`; those keys then no longer switch Ghostty's tabs:

```
keybind = super+digit_1=esc:1
keybind = super+digit_2=esc:2
keybind = super+digit_3=esc:3
keybind = super+digit_4=esc:4
keybind = super+digit_5=esc:5
keybind = super+digit_6=esc:6
keybind = super+digit_7=esc:7
keybind = super+digit_8=esc:8
keybind = super+digit_9=esc:9
```

`Alt` and a number does the same without any setup, if your terminal sends
`Alt`.

Archiving refuses to discard uncommitted work unless you confirm. A branch
is deleted with its worktree only when avi created it and it has no commits
of its own. Commits left on a detached HEAD are kept on a branch named
`avi/<slug>-rescued-<commit>`.

"Worktrees" in the command palette lists every worktree avi made, with the
workspace it belongs to. Leftovers, marked `!`, have no active workspace, for
example because cleaning up after an archive failed; they come first, with
their size, and `D` deletes one after asking. Branches are kept or deleted as
above. Worktrees made by other tools are not listed.

## The conversation

The prompt that started the session is pinned to the top of the
transcript, marked 📌, and stays there however far you scroll; a long one
wraps to at most three lines. Your later messages are bold on a band of
background, so they stand apart from the agent's replies.

The transcript shows your prompts, the agent's replies and one line per tool
call (`Explored`, `Ran`, `Read`, `Edit +3 −1`, `Agent … · 4 steps`). What is
running right now moves; while the agent waits for you, nothing does. The
toolbar above the input shows the session, model, branch, and context usage.
The `ctx` meter turns yellow at 70% and red at 90%.

When a turn ends, a green `✦ Answer` divider marks where to start reading, and
everything above it is faded. Move the cursor above the divider to bring it
back to full brightness. An answer taller than the window is shown from its
start, unless you had scrolled elsewhere. The colours are the highlight groups
`AviAnswer` and `AviFaded`.

### Delegated work

When Claude or Codex delegates work, the sidebar shows a count under the
session, with how many are running or failed. Press `Enter` on it to unfold
the tree, where each agent has its own task and status; going to an agent
unfolds it too. Press `Enter` on an agent to follow its assignment,
tool calls, replies and result. The detail available depends on what the
provider reports.

Press `gA` in the transcript or composer (`Ctrl-G a` in Insert mode) to pick
an agent or return to the main session. Short lists accept number keys and
long ones let you type to filter. `Ctrl-P` finds agents across sessions.
Use `]a` and `[a` to cycle through the tree and `q` in the transcript to go
up one level. Your place and unsent draft are kept as you switch.

Agent views are read-only. The composer, approvals and interrupt controls
still belong to the main session.

### Conversation keys

| Key (transcript) | Action |
| --- | --- |
| `Enter` | Expand a tool call (command and output, or the edit as a diff, or a subagent's steps). On the last lines: answer the pending request. |
| `go` | Open the agent under the cursor. |
| `gA`, `]a` / `[a`, `q` | Pick an agent, next / previous agent, return to the parent. |
| `]]` / `[[` | Next / previous prompt. |
| `gq` (Visual) | Quote the selection into the composer. |
| `y` (Visual) | Copy the selection to the clipboard. This works in every pane; deleting text leaves the clipboard alone. |
| `gy` | Copy the message. |
| `gF` | Fork: a new workspace branched from this workspace's current commit, with the conversation up to this message. |
| `ga` / `gI` | Answer the pending request / interrupt. |
| `gd` / `gs` | Changes / dev server. |
| `gS` | Spotlight the workspace (toggle). `<Leader>S` in the composer. |

| Key (composer) | Action |
| --- | --- |
| `Enter`, `Ctrl-S` | Send, in Normal or Insert mode, and return to Normal mode. While the agent works, the message is queued and sent when the turn ends. |
| `Cmd-Enter`, `Ctrl-G Enter` | Add a line (Insert mode). `Cmd-Enter` needs a terminal that passes it on; `Ctrl-G Enter` works everywhere. |
| `<Leader>Enter` | Send now and steer the running turn. |
| `Shift-Tab` | Cycle **code → plan → ask**. Plan mode produces a plan for review; ask mode is read-only. |
| `<Leader>a` | Answer an approval, question or plan. |
| `<Leader>i` | Interrupt. Queued messages are held: the next message you send goes first, and the queue follows when its turn ends. |
| `<Leader>m` / `<Leader>P` | Agent, model and effort / permissions. Leader keys work in Normal mode; in Insert mode use `Ctrl-G m`. |
| `Tab` | Accept the suggested prompt shown dimmed in the empty composer, to edit or send. Typing anything else dismisses it. |
| `/` | Typed first, lists the slash commands. Keep typing to narrow the list, `Up` / `Down` to move, `Tab` to complete, `Enter` to run. |
| `/model`, `/effort` | Pick another model (at its default effort), or another effort. `/model` lists the latest version of each model of every installed agent and switches agent when needed; type to filter. Add a value to skip the list and stay with the current agent: `/model opus`, `/effort high`, `/model default`. |
| `<Leader>q` | Queued messages: edit, send any of them now (`s`), reorder, remove. |
| `<Leader>h`, `Up` / `Down` | Earlier prompts: a list, or one at a time. The arrows step through them from the first and last line of the composer, and `Down` past the newest brings back what you were typing. |
| `<Leader>r` | Rename the session. A chosen name is kept when the agent suggests a title. |
| `<Leader>@`, `Ctrl-G f` | Mention a file. |
| `<Leader>f` / `<Leader>F` / `<Leader>p` | Attach a file / remove one / paste files or a screenshot from the clipboard. In Insert mode, `Ctrl-V` pastes the same way. The terminal's own paste (`Cmd-V`) can only deliver text, so it cannot paste an image. |
| `/login` | Sign in to the session's agent, on the computer it runs on: this one or the cloud machine. "Sign in to an agent…" in the palette (`Ctrl-P`) offers all of them. |
| `/clear` | Start a fresh session in the same workspace. |

The leader key is Space (in Normal mode).

**Requests.** When the agent needs you, the sidebar shows `?` and the
transcript shows what it wants. `<Leader>a` opens the choices: allow once,
allow for the session or deny; pick answers to a question (number keys work);
approve a plan, approve it in a new session with fresh context, or revise it.
Typing a reply instead answers the request in your own words: it declines an
approval with guidance, answers a question, or sends plan feedback. The
questions avi asks itself, during a [code review](#code-review), are different:
a typed message sets the question aside and runs as any other message.

**Suggested prompts.** After a turn the agent may guess what you will ask
next, and the empty composer shows it as dimmed text. Nothing is sent until
you accept it with `Tab` and press `Enter`. There is not always one: Claude Code
skips it in plan mode and, usually, after a session's first turn. Each guess
is one short request to the session's model that reuses the conversation's
prompt cache; it counts towards your plan or API usage, but not in the cost
shown in the toolbar. Set `suggestions` to `false` to turn them off. Gemini
sessions have none.

**Permissions.** `ask first` asks before edits and commands, `auto-edit`
(the default) applies edits and asks before other actions, `full auto` never
asks. The level you choose with `<Leader>P`, in a session or in a draft, is
remembered by the project: its next sessions start with it, also after avi
restarts. Sessions that are already open keep their own level. Changed
while the agent is working, the level applies from the end of that turn;
the composer's status line shows both until then. Commands you already allow in Claude Code's own settings are not asked
about again. For Codex, `ask first` and `auto-edit` both use the
workspace-write sandbox with approvals on request; `full auto` turns the
sandbox off. For Gemini, avi's level replaces the `toolPermission` in your
Antigravity settings, and your own permission rules still apply. avi writes
that copy of the settings under `~/.gemini/antigravity-cli/avi/`.

**Switching agents.** `/model` and `<Leader>m` can move a conversation between Claude,
Codex and Gemini. The new agent receives the transcript as context. The same replay
happens if a CLI loses its saved conversation.

Attachments: PNG, JPEG, GIF and WebP are sent as images. Up to 64 KiB of
UTF-8 text is inlined per send, and other files are passed by path.

## Changes, commits and pull requests

`d` (or `gd`, `<Leader>d`) shows everything the workspace changed since its
base branch, committed or not, in a large floating pane: a tree of the changed
files on the left, the selected file's diff on the right. Moving through the
tree changes the diff. Going to another pane closes it.

| Key | Action |
| --- | --- |
| `j` / `k` | In the tree: next / previous file. |
| `]f` / `[f` | Next / previous file, from either side. |
| `Tab` | Switch between the tree and the diff. |
| `Enter` | In the tree: go to the diff. On a diff line: open the file there, in the [IDE](#ide-mode). |
| `e` | Open the file in the IDE, from either side. |
| `Ctrl-D` / `Ctrl-U` | Scroll the diff, from either side. |
| `t` | Switch between unified and side by side. Side by side cuts long lines. |
| `b` | Switch between all changes since the base and uncommitted changes only. |
| `c` | Commit everything, with your message or the agent's. |
| `x` | Discard uncommitted changes to the selected file. |
| `P` | Push the branch. |
| `p` | Pull request: ask the agent to create or merge it, or open it. |
| `S` | Ask the agent to merge the latest base branch and fix conflicts. |
| `gq` (Visual) | Quote the selected diff lines, with file and line, into the composer. |
| `r` | Refresh. |
| `q`, `Esc` | Close, back to where you were. |

In a managed worktree the agent commits its work at the end of each turn
(set `autosave` to `"push"` to also push, or `"off"`). avi never commits in
your own checkout. With `gh` installed, avi checks pushed branches for a pull
request every minute. A merged pull request archives the workspace unless it
has uncommitted changes or an agent is still working in it. `gh sign-in` in the
sidebar means GitHub refused the check: run `gh auth login`, and approve access
to your organization if it uses single sign-on.

## Code review

`Enter` on **Code Review** at the top of the sidebar, or "Code review" in the
command palette, lists open pull requests. A reviewer agent reviews the one you
pick, and avi then asks what to do about what it found. This needs `gh`, signed
in.

### The list

The pull requests are in three groups: **Yours**, **Needs your review** and
**Needs your team's review**. A row shows the mark of the pull request's
workspace if avi has one (`▫` when it is archived), the repository and number,
the title, the author outside Yours, `draft`, the checks and the age. The
checks show only for a pull request avi already tracks in a workspace, so a
blank there does not mean the pull request has no checks. avi keeps the list
for a minute.

| Key | Action |
| --- | --- |
| `Enter` | Review the pull request. |
| `o` | Open it in the browser. |
| `r` | Fetch the list again. |
| `q`, `Esc` | Close. |

A pull request can be reviewed when one of your projects has its repository as
`origin` (for your own pull requests, the repository of its branch counts too).
The others are dimmed and say `no project here`.

### Where the review goes

- **A workspace of yours has the pull request or its branch.** The review runs
  there, and its results go to the session that made the pull request, or else
  the workspace's oldest chat. It judges the worktree as it stands, with what
  you have not committed or pushed. If the workspace uses your own checkout, the
  checkout has to be on the pull request's branch. This goes for someone else's
  pull request too, and avi then uses your workspace
  [as it is](#someone-elses-code-is-not-run).
- **That workspace is archived.** avi asks before un-archiving it. If its branch
  no longer exists, it offers a new workspace instead.
- **A chat there is still working.** avi asks before reviewing code that is
  still changing.
- **Your own pull request with no workspace.** When its branch is in the
  project's `origin`, avi makes one on that branch, named `Review: <title>`,
  and prepares it like any other. If the branch is checked out somewhere else,
  git refuses and the review stops.
- **Someone else's pull request, with no workspace of yours.** avi makes a
  workspace detached at its newest commit. Picking it again reuses that
  workspace, moved to the newest commit, unless you archived it.

Starting a review happens in the background. The list says
`Starting the review…` and stays usable, and avi and its other sessions keep
working meanwhile. If GitHub or git's remote does not answer in time, avi says
so and starts nothing, so you can try again. You can close the list: the new
session appears in the sidebar, and avi says so if the review could not start.
The list starts one review at a time.

The reviewer is a chat in that workspace named `Review #<n>`, in ask mode. When
another agent is installed it uses that one rather than the session's, which on
your own work is the one that wrote the code. It is told to change nothing and
not to run the project's code or tests. You can watch it, steer it and interrupt
it like any chat. On someone else's pull request it never runs at full auto,
whatever the project's permission level is. `Enter` on a pull request whose
review is under way opens the reviewer, or the session that is working on the
findings or has a question for you.

### Findings and posting

The findings appear in the session as a list: how severe each is (critical,
major or minor), where it is, and what goes wrong.

- **Your own pull request:** they are posted to GitHub straight away.
- **Someone else's:** you see them first, and nothing is posted unless you say
  so.

A posted review is a comment, never an approval or a request for changes, and
it says an AI reviewer wrote it. Posting one still counts as having reviewed on
GitHub, so the pull request leaves "Needs your review". Findings are comments on
their lines; those with no line go in the text of the review, and so do all of
them if GitHub refuses a line. With no findings, nothing is posted. Only the
first round is posted: later rounds judge fixes that may not be on GitHub yet.
If posting fails, the session says why.

### The questions

After the review the session has a question, shown with `?` in the sidebar.
`<Leader>a` or `ga` answers it. A first round that finds nothing asks none: the
session shows the review, says "The review found nothing." and the review ends.

| Question | When | Answers |
| --- | --- | --- |
| Post to GitHub? | Someone else's pull request. | **Post all**, **Choose which** (pick the findings) or **Post none**. |
| What next? | Your own, after the review. | **Fix the findings**, **Explain the issues** or **Leave it**. |
| What next? | Someone else's, after posting or not. | **Explain the issues** or **Leave it**. |
| Fix them? | Your own, after an explanation. | **Fix the findings** or **Leave it**. |
| What next? | After a fix. | **Review again**, **Commit and push** or **Leave it**. |

- **Explain the issues:** the session says, for each finding, what is wrong,
  why it matters and how it could be fixed, and changes nothing.
- **Fix the findings:** in code mode, the session decides whether each finding
  is real, writes a regression test for it, sees the test fail, fixes the fault
  and then runs the whole suite. It does not commit.
- **Review again:** a new reviewer starts the next round and checks the earlier
  findings.
- **Commit and push:** the session's agent commits the fixes and pushes them,
  which ends the review.
- **Leave it:** ends the review and leaves the files as they are.

The fixes are not committed at the end of the turn, so you can choose. That
holds until the review ends: if you send a message instead of answering, the
question goes away, the review is over and turns commit as usual again. This
covers the session that has the review. Another chat in the same workspace still
commits at the end of its own turns, and that commit takes in the fixes too.
Picking the pull request afterwards starts a new review, posted like the first.
A review also stops, with a notice, if the reviewer's or the session's turn
fails or is interrupted, or if the background process restarts in the middle of
one. Questions already asked survive a restart. If it restarts while a review is
being posted, the session shows the findings and tells you to check the pull
request, since the review may be on GitHub already.

### Someone else's code is not run

A workspace avi creates to review someone else's pull request gets no setup
command, no dev server and no copied `.env` files. Agents do not load the
checkout's own agent settings, full auto is off, Gemini is not available, and
only Claude or Codex reviews. avi does not commit or push from it or show it
with Spotlight, and git hooks are off for avi's own git commands there. You
cannot add a Claude Code, Codex or Gemini terminal to it. A plain shell is
available.

This is not so for a workspace of your own that is on that pull request or its
branch, such as your own checkout switched to a colleague's branch. The
workspace avi made for an earlier review of the pull request is not one of
those. avi uses your own workspace as it is: its settings, commit and push, and
the permissions of every chat but the reviewer, all behave as in any workspace
of yours. The findings are still held until you choose what to post, and fix is
still not offered.

The limits, in a workspace avi made for someone else's pull request:

- **Your git configuration.** A program that it names by a path inside the
  checkout (`core.fsmonitor`, a `filter` or `textconv`, `hook.<name>.command`)
  still runs.
- **Your editor.** Opening a file from that workspace lets your own language
  tools run on it, and some of them run code from the checkout. avi therefore
  asks before it opens the first one, once for each workspace every time you run
  avi.
- **Your agent settings.** Commands you have allowed in your own Claude Code or
  Codex settings are still allowed there. A rule that allows a project script,
  such as `./test.sh`, runs the pull request's version of it.
- **What the agents read.** They read the pull request's text and files, which
  can contain instructions aimed at them. avi restricts what they may do without
  asking. Whether to approve a command they ask for is your decision.

Your own pull request from a fork, or from any repository other than the
project's `origin`, is treated as someone else's code when no workspace of your
own is on it: it cannot be fixed here. The workspace avi made for an earlier
review of it does not count. It is still posted straight away.

avi on your computer and avi on a cloud machine keep separate sessions. Review
a pull request where its session lives; elsewhere it gets a new workspace.

## Looking around the code

`Ctrl-F` (or `f` in the sidebar) opens a floating pane over the workspace:
type to find a file by name, with a preview beside the list. `Tab` switches
to searching the text of every file (`/` in the sidebar starts there) and
back, keeping what you typed. Text is matched literally, ignoring case unless
you type a capital letter. Files ignored by Git are left out of both.

| Key | Action |
| --- | --- |
| `Ctrl-N` / `Ctrl-P`, arrows | Move through the results. |
| `Ctrl-D` / `Ctrl-U` | Scroll the preview. |
| `Enter` | Open the file, at the matching line, in the [IDE](#ide-mode). |
| `Tab` | Switch between files and text. |
| `Esc` | Close. |

With no workspace selected the pane looks at the repository itself. Files
open in your own Neovim, the IDE of the workspace or checkout the pane looked
at, so you can edit alongside the agent. Files of a [cloud
session](#cloud-sessions-optional) open in avi's main window instead.

## IDE mode

`<Leader>;` switches the whole screen from avi to your own Neovim, and the same
key there switches back. In avi, Leader is Space; in your Neovim it is the one
your configuration sets (`\` when it sets none). Leader keys need Normal mode
on both sides; from the composer's Insert mode use `Ctrl-G ;`.

The IDE opens on the worktree of the workspace you are pointing at: the one
under the cursor in the sidebar, otherwise the open session's. On a project's
heading, or with no workspace, it opens on the main checkout. Each directory
has its own IDE. Both sides stay alive while you look at the other: agents keep
working, and the IDE keeps its files, windows and unsaved edits. Files an agent
changed meanwhile are read again when you come back to them. One with unsaved
edits keeps them, and Neovim's warning about it (W12) is shown; `:e!` reads the
file from disk instead.

While the IDE is on screen, avi's notifications and sound come for every session,
also for the one you had open, which stays unread until you are back. The right end
of the IDE's top row says what needs you, for example `avi  cograph 2 · tabby 1`:
for each project, how many of its workspaces have `?` (an approval, a question or a
plan to review), `✗` (failed) or `●` (unread) in avi's sidebar. Chats outside
projects are counted under their agent, such as `Claude 1`. It follows along as
that changes, takes no keys, and is gone when nothing is waiting. Its colour is the
highlight group `AviIdeBadge`.

Quitting the IDE (`:qa`) ends it and returns the screen to avi. Neovim asks or
refuses as usual when files are unsaved. When the terminal closes, on either
side, avi's screen stops within a few seconds and so does every IDE with nothing
unsaved. An IDE with unsaved files keeps running until they are saved, and the
next switch to its directory returns to it. Agents and dev servers carry on as
always.

Quitting avi with `q` stops the IDEs you switched to, and archiving or deleting a
workspace stops its IDE. When files in them are unsaved, avi shows them first, in
a pane like the Changes pane: the files of each IDE on the left, and on the right
what saving the selected one would change on disk. Archiving and deleting ask their
usual question first; the IDE is not touched before you have answered both.

| Key | Action |
| --- | --- |
| `s` | Save all and go on. What cannot be saved, such as a buffer without a name, stays in the pane, and avi goes no further. |
| `x` | Go on without saving: the edits are lost. |
| `q`, `Esc` | Cancel: nothing is saved, stopped or lost. |

`j` / `k`, `Tab` and `Ctrl-D` / `Ctrl-U` work as in the Changes pane. An IDE that
does not answer is listed as such, as avi cannot tell what is unsaved in it: `x`
leaves it running when you quit, but archiving or deleting removes its directory
all the same. One that another avi is using is left alone when you quit, and its
workspace cannot be archived or deleted while it is on that screen. An IDE that
takes more than a few seconds to quit puts the archiving or deleting off: avi says
so, and you try again once it has ended. A merged pull request does not archive a
workspace whose IDE has unsaved files. A workspace without a worktree of its own
uses the main checkout's IDE, which archiving or deleting it leaves alone.

On a machine with no Neovim configuration, where `~/.config/nvim` is missing or
empty, avi asks the first time whether to set up
[LazyVim](https://www.lazyvim.org) there. `y` fetches its official starter with
Git and then opens the IDE, where LazyVim installs its plugins; from then on the
configuration is yours to change. `n` writes nothing and stays in avi, which
asks again the next time. A directory that has anything in it is used as it is,
and avi never writes into it.

The IDE is your own Neovim configuration, with your plugins, keys and colours.
avi adds only the `<Leader>;` key, the transition and the note about what needs
you, and writes nothing into a configuration you have. `"animations": false` switches without the transition.

## The floating terminal

`Ctrl-\` opens a shell in a floating window, from any mode, and hides it
again. For more than one, type a number first in Normal mode: `2 Ctrl-\` opens
terminal 2. `Ctrl-\` alone brings back the one you used last. Terminals belong
to a project and start in its folder, not in a worktree: open them from the
project's heading or from any of its sessions. What runs in one keeps running
while it is hidden and after you quit avi, so it is a good place for a server.
It needs tmux.

A line under the project's heading shows what is running, such as
`▶ 1 npm run dev  ▶ 3 sleep 60`, and catches up within about 5 seconds. Each
number has its own colour, which its terminal's border shares. Terminals at a
prompt are not listed.

`exit` ends a shell. Deleting the project ends all of its shells; archiving or
deleting a session leaves them alone. The mouse wheel scrolls back, and
dragging copies to the macOS clipboard. `Ctrl-]` goes to the sidebar and
`Ctrl-Z` suspends avi; every other key goes to the shell. In avi's other
terminals, too, `Ctrl-\` is taken, so `Ctrl-\ Ctrl-N` does not leave Terminal
mode.

## Dev servers

Each workspace gets its own server, so several branches can be previewed at
once. The command comes from the config or from `package.json` (`dev`, then
`start`). avi sets `PORT`, and also reads the URL the server prints, for tools
that pick their own port. At most three servers run at a time; the one you
used least recently stops first. `s` shows the log, where `R` restarts and `S`
stops the server.

## The shared browser

`O` opens a web page that you and the agent both look at, so that "this
button" means the same thing to both of you. It needs
[kittybrowser](https://github.com/graiz/kittybrowser), Chrome and
[Ghostty](https://ghostty.org):

```sh
brew install graiz/tap/kittybrowser
```

The page opens in a Ghostty window of its own, live and clickable, on the dev
server's URL when the workspace has one. `O` is also in the dev server's log
and in the command palette; `o` still opens your ordinary browser. `Ctrl-Q` in
the window closes it.

When kittybrowser is installed, every agent is told about its workspace's
browser. It reads and drives the same page from its shell (`kb ctl`), and can
open the window by itself to show you something. Those are shell commands like
any other and follow the session's permission level. Codex's sandbox cannot
reach kittybrowser, so a Codex session below `auto` asks before each of them.

Each workspace has a browser of its own, named `avi-<workspace>`. What you
sign in to there stays signed in until the workspace is deleted; archiving
keeps it. Anything that runs as you can drive pages you are signed in to in
kittybrowser, so sign in there only to what you would let an agent use.

## Spotlight

Some projects can only run one dev server (fixed ports, one database). For
those, press `S` in the sidebar (or `gS` in the transcript, `<Leader>S` in
the composer) to spotlight a workspace: your main checkout
is detached at the workspace's latest commit, so the server you already run
there shows the agent's work, and it follows each new commit. Only committed
work appears, which the per-turn commits take care of.

Spotlight never overwrites uncommitted changes to tracked files in the main
checkout. When they are in the way of turning it on or off, avi shows them
(the files, then the diff side by side: the old version on the left, the new
one on the right, removed lines in red and added lines in green) and asks
what to do: `s` stashes them, `r`
reapplies them after the switch so they stay uncommitted, `x` discards them
after a confirmation, and `q` cancels. If reapplying conflicts, the changes
stay in the stash instead. Following a new commit never touches your edits:
the sidebar shows `◉ paused`, and `S` offers the same choices. Press `S` again to return
the checkout to its original branch. Spotlighting another workspace switches
over directly, and archiving the workspace restores the checkout.

## Cloud sessions (optional)

Sessions normally run on your computer and stop when it sleeps. `C` on a project
in the sidebar starts one on a Linux machine of the project's own instead, where
the agent keeps working after you close your laptop. avi works without any of
this.

Cloud sessions are in the same list as the others, under the same project. A
cloud, 󰅟, follows their name there and in the bar above the conversation; it is
dim while the machine may be asleep. They open, answer, and show changes, files, dev
server logs and terminals like any other session, only from the machine.

**You bring the machine and pay for it.** There is no shared account and no
default: until you add your own, avi creates nothing. Put one of these in
`~/.config/avi/config.json` (a repository's `.avi.json` cannot set it):

```json
{ "cloud": { "fly_org": "your-fly-organization", "monthly_cap": 50, "machine_cap": 10 } }
{ "cloud": { "ssh": "you@your-server" } }
```

- **[Fly.io Sprites](https://docs.fly.io/sprites)**: install `flyctl`, run
  `fly auth login`, and name an organization that you own. Joining someone
  else's organization would put your machines on their bill.
- **Your own server**: any Linux machine you can reach with `ssh` that has
  Neovim 0.13 or newer, Git, tmux, `gh`, and `codex`, `claude` or `agy`. avi sets
  no spending limit there.

Then press `C` on a project with a GitHub `origin`. The first time, a floating
pane asks before creating the machine, has you sign in, and clones the project
from GitHub, so push what you want to see there. Git-ignored files such as `.env`
are not copied. To the agents it is an ordinary computer: all sessions of the
project share it, with its sign-ins.

**Signing in.** Agents use your ChatGPT, Claude or Google subscription, not an
API key. You sign in to the unmodified `codex`, `claude`, `agy` and `gh` on each
machine once, and need only one of the agents. To add one later, send `/login`
in a session of that agent, or run `avi cloud` again. avi never sees, stores or
copies a login. If ChatGPT refuses the one-time code, turn on device code login
in ChatGPT's security settings. avi removes API keys from the environment there,
and does not open a machine whose agent is signed in with one. For Gemini choose
your Google account: `agy` also offers to bill a Google Cloud project, which avi
cannot tell apart. `gh` gives the machine access to your GitHub; at its prompt
you can paste a token limited to one repository instead.

**What it costs.** A Sprite costs about $0.17 an hour when fully busy, and about
$0.20 a month asleep. A connection keeps it awake, so avi connects when you use
a cloud session, stays while an agent works, and leaves after two quiet minutes,
or thirty with a terminal, log or preview open. The Sprite then sleeps within
about three minutes. A dev server or a command in a terminal does not keep it
awake. While it sleeps the list and the conversations show what avi last knew.

**While it wakes.** Opening a session, or starting to type in one, wakes the
machine in a few seconds, and avi does not make you wait for it. Messages,
answers, names and settings show at once and reach the machine in order. If it
cannot be reached they are taken back, and a message returns to the composer
with its attachments. Changes, files and terminals open at once and fill in.
Only saving a file waits. Conversations you have opened are kept in
`~/.local/state/nvim/avi/cloud/transcripts` until their session is deleted.

Archiving or deleting a session also stops what its agent left running in the
worktree, and removes the Sprite services and systemd units it set up to run from
there. System units need `sudo` without a password. Processes in a terminal, and
anything else the agent installed on the machine, stay.

**The cap.** Fly has no spending limit for an organization, only for each
Sprite, so avi divides `monthly_cap` among them: every machine gets a limit of
up to `machine_cap` dollars before it first runs, and avi creates no machine
that could take the total over the cap. At its limit a machine stops, even in
the middle of a turn, and keeps its disk; Fly checks about every five minutes.
The cap covers Sprites that avi knows about. Anything else in the organization,
a limit you change outside avi, and machines deleted from another computer are
not counted, so set a spend alert in Fly's billing page too.

| Command | |
| --- | --- |
| `avi cloud` | Set up the project's machine, as the first `C` does. |
| `avi cloud login [codex\|claude\|gemini\|github]` | Sign in, or sign in again. |
| `avi cloud ls` | Machines, their limits and what they spent this month. |
| `avi cloud limit 20` | Change this machine's monthly limit, within the cap. |
| `avi cloud rm` | Delete the machine, after listing work that is not on GitHub. |

**What differs.** `o` brings the dev server's port to your computer before it
opens the browser. Attached files are copied to the machine. `Ctrl-\` in a cloud
session opens a terminal over there; what you copy in it lands in your own
clipboard if your terminal accepts OSC 52, as most do. Files open in avi's main
window, where `:w` saves them on the machine. The [IDE](#ide-mode), Spotlight and
the [shared browser](#the-shared-browser) only work for sessions on this
computer. Commits stay on the machine until they are pushed.

**The icon** comes from [Nerd Fonts](https://www.nerdfonts.com), which Ghostty,
kitty and WezTerm have built in. If you see an empty box, use a patched font or
choose another mark: `"cloud": { "icon": "@", … }`.

## Configuration

Settings come from `~/.config/avi/config.json`, then that file's
`repos["<path>"]` entry, then `.avi.json` in the repository. All keys are
optional.

```json
{
  "provider": "claude",
  "model": "",
  "effort": "",
  "permission": "edits",
  "worktree": true,
  "base": "main",
  "setup": "pnpm install",
  "dev": "pnpm dev --port $PORT",
  "dev_autostart": true,
  "max_dev_servers": 3,
  "copy": [".env", ".env.*"],
  "autosave": "commit",
  "suggestions": true,
  "auto_archive_merged": true,
  "notify": true,
  "sound": "Glass",
  "animations": true
}
```

`permission` is `ask`, `edits` or `auto`. `setup` and `dev` are detected when
unset; set them to `false` to turn them off. `sound` is off when unset; it
names a macOS sound from `/System/Library/Sounds`, played when a session you
are not looking at needs an approval, an answer or a plan review. `"animations": false` keeps
everything still; it is read from your own file only, when avi starts. On macOS,
notifications come from a small aVi app that avi makes the first time; allow it
when macOS asks. Clicking one brings your terminal to the front. Sessions, transcripts, logs and
worktrees live under `~/.local/state/nvim/avi` (`AVI_STATE_DIR` overrides it).
