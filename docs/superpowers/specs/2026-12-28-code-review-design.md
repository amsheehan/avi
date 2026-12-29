# Code review: review a pull request from avi, then fix what it finds

Status: approved 2026-12-28.

**Why.** ChatGPT has a "Code Review" entry that lists your pull requests and
reviews the one you pick. The user wants the same in avi, taken further: the
review lands where the work was done, and the session that wrote the code can
fix what the review found, tests first.

**What.** A fourth fixed row at the top of the Sessions pane, under Claude:

```
 ◇ Dot
 ○ ChatGPT ●                12m
 ○ Claude                    2h
 ◆ Code Review
```

`Enter` on it (or "Code review" in the command palette) opens a float:

```
╭ Code review ─────────────────────────────────────────────────╮
│ Yours                                                         │
│  ◆ avi #41   Show when GitHub needs a new sign-in    ✓   2h   │
│  ▫ api #212  Rate-limit the export endpoint          ✗   1d   │
│ Needs your review                                             │
│    api #230  Cache the tenant lookup         @maria  ●   3h   │
│ Needs your team's review                                      │
│    web #88   Move settings to a drawer       no project here  │
╰ Enter review · o open in browser · r refresh · Esc close ─────╯
```

The mark before a pull request is its avi workspace's mark (`▫` archived,
none when avi has no workspace for it). `✓ ✗ ●` are its checks, shown where
avi already tracks the pull request in a workspace. A pull request
that is being reviewed shows a spinner, and `Enter` on it opens the reviewer.

## Decided by the user

- The list has three groups: authored by me, needing my review, needing my
  team's review.
- Picking one starts an agent that performs an adversarial review and posts
  its findings to GitHub and to the session that created the pull request.
- An archived session is un-archived first, after a confirmation.
- After the review the session asks: fix the findings, or explain the issues.
- Fix uses TDD: failing regression tests first, then work until they pass.
- After the fix the session asks: review again, or commit and push.
- A pull request with no avi session (mostly other people's) gets a new
  workspace on its code. Findings are shown there with **explain** only.
  **Fix** is offered only on the user's own pull requests, so avi never
  pushes to a colleague's branch unasked.
- Posting: straight away on the user's own pull requests. On other people's,
  avi shows the findings first and asks: post all, choose which, or none.
- The reviewer is an ordinary avi chat in the workspace, and avi (not an
  agent) drives the steps between review, questions, fix and push.

## Goals, non-goals, anti-goals

- Goal: from the list to a posted review in one keypress on your own work.
- Goal: every step after the review is a single answer to a question.
- Non-goal: reviewing pull requests in repositories avi has no project for.
- Non-goal: approving or requesting changes. That verdict stays the user's.
- Anti-goal: anything reaching a colleague's pull request, or their branch,
  that the user did not see and approve.
- Anti-goal: a fix that has no test that failed before it.

## The list

- Three GitHub searches for open pull requests, through `gh`:
  `author:@me`, `user-review-requested:@me`, and `review-requested:@me`.
  The last one also matches requests to the user's teams, so "team" is the
  third result minus the second. Drafts are listed and marked `draft`.
  *(Builder: confirm these qualifiers against real `gh search prs` output
  before building on them. If the team split does not hold, list the user's
  teams with `gh api user/teams` and search `team-review-requested:` each.)*
- The daemon fetches the list (`api.reviews`), without blocking, and keeps it
  for a minute. `r` fetches again. The float opens at once and fills in.
- A pull request belongs to a project when the project's `origin` remote is
  the repository the pull request is in, or the one its branch is in (your
  own fork). Without a project it is dimmed, says
  `no project here`, and `Enter` only explains why. `o` still opens it.
- `gh` missing or refused: the float says so, with the existing sign-in
  wording (`git.lua`, `sign_in_problem`).

## Which session gets the review

- The workspace: a non-chat workspace of that project whose `pr.number`
  matches, or whose `branch` matches while the pull request's branch is in
  the project's `origin` repository. A branch name alone never matches, or a
  stranger's fork could reach one of your sessions. An active workspace wins
  over an archived one, then the newest.
- A matched workspace that runs in the user's own checkout is used only when
  that checkout is on the pull request's branch. Otherwise avi refuses and
  says which branch to switch to. *(My call.)*
- The session: `workspace.pr_session`, which the daemon records when it first
  sees a pull request appear on a workspace: the chat whose turn is running
  or ended last. When it is unset (older workspaces) or that session is gone:
  the workspace's oldest chat that is not a reviewer.
- No workspace: see "Pull requests with no session".

## Un-archiving (new)

Archiving today removes the worktree and keeps the conversation; nothing
brings one back. `api.unarchive({ workspace })`:

- Managed workspace: fetch, then recreate the worktree at its old path on its
  old branch (the local branch, or `origin/<branch>` when only that is left),
  copy the ignored files, run setup, then `ready`. This is the existing
  `prepare` path with an existing branch instead of a new `avi/<slug>` one.
- Workspace that ran in the user's own checkout: clear `archived_at` only.
- The branch is gone everywhere: refuse and say so. The float then offers to
  review in a new workspace instead (as for a pull request with no session).
- A worktree whose removal is still in progress or failed: refuse and say so.

The float asks before doing it: `This pull request's session "<name>" is
archived. Un-archive it to review? [y/N]`. Un-archiving is offered only here;
a sidebar key for it is not part of this work.

## Pull requests with no session

A new workspace in the pull request's project, named `Review: <title>`:

- **Someone else's** (and any pull request whose branch is in a repository
  other than the project's `origin`, your own included): the worktree is
  detached at the pull request's head commit, fetched into a private ref
  (`refs/avi/pr/<number>`) so that archiving does not "rescue" it onto a
  branch. Nothing here can be pushed, and only **explain** is offered. The
  workspace records the pull request itself, since no branch ties it to one.
- Such a workspace holds code avi's user did not write, so it gets **no**
  copied `.env` files, **no** setup command and **no** dev server. *(My
  call: one `Enter` must not run a stranger's install scripts next to your
  secrets.)* Reviewing the same pull request again later reuses this
  workspace, moved to the new head commit, unless it was archived.
- **The user's own, made outside avi:** the worktree is on the pull request's
  branch, so a fix can be pushed, and is prepared like any workspace. If
  that branch is checked out somewhere else, git refuses; avi says where and
  stops.
- The review's results go to a chat avi creates in that workspace, which
  plays the part of the originating session.

## The reviewer

- A chat added to the workspace, in `ask` mode (read-only for both agents),
  named `Review #<n>` (`Review #<n>, round 2` later). The user can open it,
  watch it, steer it and interrupt it like any chat. It stays afterwards;
  `x` closes it.
- Agent: when both Claude and Codex are installed, the one the originating
  session does **not** use, at its default model. Otherwise the same one.
  *(My call: a different model shares fewer of the author's blind spots.)*
- It reads and reasons; it does not run the project's code or tests, and its
  prompt says so. It runs at the project's permission level, so a command it
  does want (in practice `git` and searches, which Claude Code allows
  unasked) surfaces as a normal approval. Codex in `ask` mode is sandboxed
  read-only. *(My call.)*
- If a chat in the workspace is working when the user picks the pull request,
  avi asks before reviewing code that is still changing.
- One review per pull request at a time. A review is over after "Commit and
  push", after "Leave it", or when a step stopped (failed or interrupted).
  `Enter` on a pull request whose review is running opens the reviewer; with
  a question waiting, it opens that session; once over, it starts a new
  review from round 1, which is posted like any first round.
- Prompt (in a new `lua/avi/review.lua`, with the other prepared prompts):
  the pull request's number, title, description and base; the diff to judge
  is the worktree against the base, read with the surrounding code; assume
  the change is wrong until shown otherwise; look for correctness bugs,
  missed cases, regressions, security problems, and tests that do not test
  what they claim; no style remarks; every finding needs a concrete failure
  scenario; change nothing. In later rounds: the earlier findings, to check
  each was really fixed, and to look for faults the fixes introduced.
- It must end with one fenced block, `avi-review`, holding JSON:
  `{ "summary": "...", "findings": [ { "severity": "critical|major|minor",
  "file": "...", "line": 12, "title": "...", "body": "..." } ] }`.
- When its turn ends, avi reads that block from the last reply. If it is
  missing or broken, avi asks once for it again. If it is still unusable, the
  whole reply is treated as one finding with no file or line.
- The reviewer's turn fails or is interrupted: the review stops, the
  originating session gets a notice, and picking the pull request again
  starts over.

## Posting to GitHub

- One pull request review with the event `COMMENT`: the summary as its body,
  each finding as a comment on its line. Never `APPROVE` or
  `REQUEST_CHANGES`. The body's first line says it was written by an AI
  reviewer run from avi.
- Posting a review, even comment-only, counts as having reviewed: GitHub
  drops the review request and the pull request leaves "Needs your review".
  The user accepted this; approving or requesting changes afterwards is
  still done on GitHub. *(Builder: confirm against GitHub.)*
- Findings GitHub cannot place (the line is not in the pull request's diff,
  or the code is not pushed yet) go into the body. If GitHub rejects the
  review for a misplaced comment, avi posts it again with everything in the
  body.
- No findings: nothing is posted, and the session says the review found
  nothing. *(My call.)*
- Only the first round is posted. Later rounds judge fixes that are not
  pushed yet, so they stay in the session. *(My call.)*
- A failed post is reported in the session with `gh`'s reason, and the
  findings are still shown there.

## In the session

- The originating session gets a new transcript item, `review`: the pull
  request, the round, the summary, each finding (severity, `file:line`,
  title, body) and whether it was posted, held or not posted. It is drawn as
  a list, like a plan.
- avi itself then asks, using the same question display agents use. This
  needs one addition to the daemon: a request that avi raises and answers
  itself, with no agent waiting on it. Such a request names its follow-up
  step by a string, so it is saved with the session and survives a restart
  of the background process. It is withdrawn when the user sends a message
  instead, and the sidebar shows `?` for it as for any request.

The steps, with the choices offered:

| After | Question | Choices |
| --- | --- | --- |
| Review of your own pull request | What next? | Fix the findings · Explain the issues · Leave it |
| Review of someone else's | Post to GitHub? | Post all · Choose which · Post none |
| …then | What next? | Explain the issues · Leave it |
| Explain, on your own | Fix them? | Fix the findings · Leave it |
| Fix | What next? | Review again · Commit and push · Leave it |

"Leave it" is my addition, so a question never has to sit unanswered.
"Choose which" is a multiple-choice question listing the findings.

- **Explain** sends the session a prepared prompt: for each finding, say what
  is wrong, why it matters and how it could be fixed; change nothing.
- **Fix** sends a prepared prompt: for each finding, first decide whether it
  is real, and say why if not; write a regression test that reproduces it;
  run it and see it fail for the right reason; fix; run until it passes; run
  the whole suite; do not commit. That turn runs in code mode with avi's
  end-of-turn commit switched off, so "commit and push" stays a choice.
  If the turn fails or is interrupted, no question follows.
- **Review again** starts a new reviewer for the next round.
- **Commit and push** asks the session's agent to commit with a message that
  describes the fixes and to push, as avi already does for pull requests.
  That ends the review.
- The state of a review (pull request, round, sessions, findings, step) is
  kept on the workspace and saved. After a restart during a review or a fix,
  the step in progress is marked stopped; questions already asked remain.

## Approaches

1. **The reviewer is an ordinary chat and avi drives the steps.** *Chosen.*
   Visible and steerable; the "show me first" rule is enforced by avi; costs
   a chat row per review and a fixed output format.
2. The reviewer runs hidden in the background. Tidier sidebar, but new
   plumbing to run an agent outside a session, and nothing to watch or stop.
3. One prompt asks the originating session to do everything. Least to build,
   but posting rules become a request to an agent and the steps can drift.

## Constraints

- `main` is ahead of this branch (session numbers, cloud sessions). Merge it
  first. On a cloud machine avi runs as it does locally, so nothing here is
  cloud-specific beyond `gh` being signed in there.
- Known limit: avi on your computer and avi on a cloud machine keep separate
  sessions. A pull request whose session lives on the other one looks like a
  pull request with no session here, and gets a new workspace on the same
  branch. Review it where its session lives. *(My call: accepted for now.)*
- Tests run headless with fake `claude` and `codex` in `tests/bin`; a fake
  `gh` is put on `PATH` per test (see `tests/daemon_test.lua` near line 981).
  No test may reach GitHub.
- The README documents every key and behaviour; it is updated with this.

## Phases

Each phase lists work that separate agents can do at the same time. Files do
not overlap inside a phase, except where one agent is named for both.

1. **Foundations.**
   - A: `git.lua`: the three searches, a pull request's details, the
     repository a remote points to, posting a review. Tests with a fake `gh`.
   - B: `review.lua` (new, no side effects): the prompts, reading the
     `avi-review` block, building the GitHub review, the `review` item.
   - C (one agent, in order, both in `worktree.lua` and `daemon.lua`):
     worktrees on an existing branch or detached at a commit; `api.unarchive`;
     then requests that avi raises itself, kept across restarts.
2. **The review itself** (one agent, `daemon.lua`): `api.reviews`,
   `api.review_start`, `pr_session`, the reviewer session, posting, the
   steps and their saved state. Tests drive it end to end with the fakes.
3. **What the user sees.**
   - D: the Code Review row, the float, the palette entry, the un-archive and
     still-working confirmations (`ui/reviews.lua` new, `sidebar.lua`,
     `init.lua`).
   - E: drawing the `review` item (`ui/render.lua`) and the README.
4. **Proof.** One agent runs the whole suite and the feature in a real avi
   against a real pull request of the user's own; a second, fresh agent
   reviews the branch adversarially.

## Left to the builder

- How the float shows group headings in `ui/picker.lua` (rows that cannot be
  chosen, or a prefix on each row).
- The exact wording of prompts, questions and notices.
- Field names of the saved review state and of the new daemon calls.
- How `pr_session` picks between two chats that ended in the same second.

## Not included

Un-archiving from the sidebar; reviewing a pull request in a repository with
no project; approving or requesting changes; replying to or resolving review
threads on GitHub; posting later rounds; reviews started automatically when
a pull request opens; a configuration key for any of this.

## Decided during the build (2026-12-28 and 29)

These were settled while building, by the builder, and are for the user to
check. Where one differs from a section above, this one is what was built.

- **Someone else's code is a boundary with more parts than first written.**
  In a workspace avi makes for someone else's pull request: Claude Code is
  started without the checkout's own settings; Codex asks before every
  command and its questions go to the user; Gemini does not run there; an
  agent's own terminal cannot be added (a plain shell can); full auto is off;
  avi does not commit or push from it, nor send the "merge the base" or "open
  the pull request" prompts; git hooks are off for avi's own git commands;
  opening a file in the editor asks first, once per workspace.
- **Limits that remain**, all named in the README: programs the user's own
  git configuration names by a path inside the checkout; the user's own agent
  allow rules; the user's editor tooling once they agree to open a file; text
  in the pull request aimed at the agents, where approving a command is the
  user's decision.
- **A workspace of the user's own that already holds a colleague's pull
  request is used as it is.** Findings are still held before posting, fix is
  not offered, and the reviewer never runs at full auto.
- **Posting again happens only when GitHub rejected the review (422) and it
  had line comments.** Any other failure is reported once, so a review is
  never posted twice.
- **"Choose which" leaves the reviewer's summary out**, since it can name
  findings the user left out.
- **A later round that finds nothing still asks** review again, commit and
  push, or leave it. A first round that finds nothing ends the review.
- **Fixes stay uncommitted from the first fix until the review is over**, in
  the session with the review. Another chat in the same workspace still
  commits at the end of its own turns.
- **Starting a review or un-archiving waits at most 15 seconds** for each
  GitHub or git call.
- **After a restart while posting**, the findings are shown as "could not be
  posted" with a note to check the pull request first.
- **Un-archiving** reuses an intact old worktree, returns a detached
  workspace to the commit it was on, and does not re-archive for a merge
  that happened while archived.
- **Not done, and known:** confirmations default to yes; a typed "Other…"
  answer to "Post to GitHub?" posts nothing; un-archiving sends messages that
  were still queued; remotes using an SSH host alias or GitHub Enterprise are
  not matched to a project; the team group rests on GitHub's documented
  search behaviour and was not observed with a real team request.
