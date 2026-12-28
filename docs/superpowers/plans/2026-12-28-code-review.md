# Code Review Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A Code Review row that lists your pull requests, reviews the one you pick with a separate agent, posts the findings to GitHub and to the session that made the pull request, and lets that session fix them tests-first.

**Architecture:** The reviewer is an ordinary read-only chat in the pull request's workspace. A new daemon-side module, `reviewflow.lua`, drives the steps (review, post, ask, explain, fix, review again, commit and push) and keeps their state on the workspace. Questions between steps are requests the daemon raises itself and shows through the existing question display. `review.lua` holds everything with no side effects: prompts, reading the reviewer's findings, building the GitHub review.

**Tech Stack:** Lua, Neovim 0.10+, `git`, `gh`, the fake `claude` and `codex` in `tests/bin`, a fake `gh` per test.

**Spec:** `docs/superpowers/specs/2026-12-28-code-review-design.md`. Read it first; this plan does not repeat its reasons.

## Global Constraints

- No test may reach GitHub. Put a fake `gh` first on `PATH`, as `fake_gh` does in `tests/daemon_test.lua`.
- Run one test file: `nvim --headless -u NONE -i NONE -l tests/run.lua tests/<file> [name-filter]`. Run everything: `./avi test`. Both must end green before a commit.
- GitHub reviews are posted with the event `COMMENT` only. Never `APPROVE` or `REQUEST_CHANGES`.
- On a pull request that is not the user's own, nothing is posted before the user answers the "Post to GitHub?" question.
- A workspace made for someone else's code (`workspace.untrusted`) never gets copied `.env` files, a setup command or a dev server, by any route.
- The fix turn must not commit: avi's end-of-turn commit is off for that turn.
- Errors a user sees go through `fail(message)`; flags the UI acts on ride on the error table next to `avi`, as `dirty` does, and `M.call` must pass each new flag on.
- Match the code's style: no new dependencies, comments only where the reason is not obvious, user-facing text in plain sentences.
- Commit after each task with a short sentence-style message, as in `git log`.

## Phases and who can work at the same time

| Phase | Tasks | Agents |
| --- | --- | --- |
| 1. Foundations | 1, 2, and 3 then 4 | Three in parallel. Tasks 3 and 4 both edit `daemon.lua`, so one agent does them in order. |
| 2. The review itself | 5 | One. It needs all of phase 1 merged. |
| 3. What the user sees | 6, 7 | Two in parallel. |
| 4. Proof | 8 | One to run it for real, then a fresh one to review the branch. |

Parallel agents each work in their own git worktree branched from this branch, and their branches are merged before the next phase starts. Files do not overlap inside a phase.

## Review Focus

1. The reviewer's final block is not what was asked for: broken JSON, `findings` not a list, `line` given as text, no `file`, two blocks, a body containing code fences. Expected: never an error; the last usable block wins; otherwise the whole reply becomes one finding. (Task 2)
2. Posting fails (no network, 403, 422 for a misplaced line). Expected: the findings still appear in the session, the next question is still asked, and nothing is posted twice. (Task 5)
3. The background process restarts during a review or a fix, or with a question waiting. Expected: no spinner left running, the pull request can be picked again, and a waiting question still works when answered. (Tasks 4, 5)
4. The originating session or its workspace is closed, archived or deleted while the reviewer runs or a question waits. Expected: the review ends quietly, with no error. (Task 5)
5. Someone else's pull request: `s` (dev server), `r` (retry setup) and un-archiving must not run its commands or copy `.env` files later either. (Task 3)

---

### Task 1: GitHub calls in `git.lua`

**Files:** Modify `lua/avi/git.lua`; test `tests/git_test.lua`.

**Produces:**
- `git.github_repo(directory) -> "owner/name" | nil`, from `git remote get-url origin`. Accepts `https://github.com/o/n(.git)`, `git@github.com:o/n(.git)` and `ssh://git@github.com/o/n(.git)`.
- `git.github_login() -> login | nil, problem`. `gh api user --jq .login`, remembered for the life of the process.
- `git.review_list() -> { mine = {…}, review = {…}, team = {…} } | nil, problem`. Each entry: `{ repo = "owner/name", number, title, url, author, draft, updated_at }` (`updated_at` in seconds). Three `gh search prs --state open --limit 50 --json number,title,url,repository,author,isDraft,updatedAt` calls with `author:@me`, `user-review-requested:@me` and `review-requested:@me`; `team` is the third minus the second, by `url`. `problem` uses the existing `sign_in_problem`, or `"gh is not installed"`.
- `git.pull_request_details(repo, number) -> { repo, number, title, body, url, author, base, branch, head_repo, head_sha, draft } | nil, problem`. `gh pr view <number> --repo <repo> --json number,title,body,url,author,baseRefName,headRefName,headRepository,headRepositoryOwner,headRefOid,isDraft`. `head_repo` is `"owner/name"`.
- `git.fetch_pull_request(repository, number) -> sha | nil, error`. `git fetch origin +pull/<number>/head:refs/avi/pr/<number>`.
- `git.post_review(repo, number, review) -> url | nil, error`. `review = { commit, body, comments = { { path, line, body } } }`. `gh api repos/<repo>/pulls/<number>/reviews --method POST --input -` with `{ event = "COMMENT", commit_id, body, comments = [{ path, line, side = "RIGHT", body }] }` on stdin; returns the reply's `html_url`.
- `git.pull_request(directory, number)`: the existing function with an optional number, passed to `gh pr view` when the checkout has no branch.

- [ ] **First, confirm the search qualifiers and the review-request behaviour for real** (read-only): run the three searches with your own `gh` and check that a pull request requested from a team appears in the third and not the second. If it does not, list teams with `gh api user/teams` and search `team-review-requested:<org>/<slug>` for each instead. Read GitHub's REST documentation for "Create a review for a pull request" to confirm that a `COMMENT` review removes the review request. Write both results as comments above the functions.
- [ ] Tests, each with a fake `gh` that prints canned JSON and records its arguments and stdin:
  - `github_repo` for the three URL forms, with and without `.git`, and `nil` for a remote that is not GitHub.
  - `review_list` splits the groups, leaves out of `team` what is in `review`, and maps the fields.
  - `review_list` returns `nil, "GitHub sign-in needed"` when `gh` exits with 4.
  - `pull_request_details` maps every field, including `head_repo` for a fork.
  - `post_review` sends `event = "COMMENT"`, the commit and one comment with `side = "RIGHT"`, and returns the URL; a non-zero exit returns `nil` and `gh`'s message.
  - `pull_request(dir, 7)` passes `7` to `gh pr view`.
- [ ] See them fail, implement, see them pass, run the whole suite, commit.

### Task 2: `review.lua`, the parts with no side effects

**Files:** Create `lua/avi/review.lua`, `tests/review_test.lua`.

**Produces** (a `result` is `{ summary = "…", findings = { { id, severity, file, line, title, body } } }`; `id` is the finding's position, `severity` one of `critical`, `major`, `minor`):
- `review.reviewer_prompt({ pr, round, previous }) -> string`. `pr` is Task 1's details table; `previous` is the last round's `result` or `nil`. Content as the spec's "The reviewer" section: number, title, description, base; judge `git diff origin/<base>...` plus uncommitted changes, with the surrounding code; assume the change is wrong until shown otherwise; correctness, missed cases, regressions, security, tests that do not test what they claim; no style remarks; a concrete failure scenario for every finding; change nothing and do not run the project's code or tests; end with one fenced `avi-review` block of JSON in the shape above (without `id`).
- `review.format_prompt() -> string`: asks for the `avi-review` block again, and nothing else.
- `review.parse(text) -> result | nil`: the **last** fenced `avi-review` block that decodes to a table with a `findings` list. A fence is closed by a line that is exactly three backticks, so backticks inside JSON strings do not end it. Unknown severity becomes `major`; a `line` that is not a positive whole number is dropped; a finding without `title` and `body` is dropped; `file` is optional.
- `review.fallback(text) -> result`: `{ summary = "", findings = { { id = 1, severity = "major", title = "Review", body = text } } }`.
- `review.github(result, { inline, only }) -> { body, comments }`. `only` is a list of finding ids, or `nil` for all. With `inline`, a finding that has `file` and `line` becomes a comment `{ path, line, body }` whose body is `**<title>** (<severity>)` then the finding's body; every other finding is listed in `body`. The body's first line is exactly `_Review by an AI reviewer, run from avi._`, then the summary.
- `review.item(pr, round, result, posted, url) -> { type = "review", pr = { repo, number, title, url }, round, summary, findings, posted, url }`. `posted` is `"posted"`, `"held"`, `"none"`, `"failed"` or `"session"` (a later round, shown in the session only).
- `review.explain_prompt(result)`, `review.fix_prompt(result)`, `review.commit_prompt(result) -> string`. Each lists the findings in full. Fix: for each finding decide whether it is real and say why if not; write a regression test that reproduces it; run it and see it fail for the right reason; fix; run until it passes; run the whole suite; do not commit. Explain: what is wrong, why it matters, how it could be fixed; change nothing. Commit: commit with a message that describes the fixes, then push.
- `review.question(step, result) -> { header = "Review", question, options = { { label, description } }, multiSelect }` for these steps and labels, exactly:

| `step` | Labels |
| --- | --- |
| `next_mine` | `Fix the findings`, `Explain the issues`, `Leave it` |
| `post` | `Post all`, `Choose which`, `Post none` |
| `choose` | one per finding, `<id>. <title>`, with `multiSelect = true` |
| `next_theirs` | `Explain the issues`, `Leave it` |
| `after_explain` | `Fix the findings`, `Leave it` |
| `after_fix` | `Review again`, `Commit and push`, `Leave it` |

- `review.chosen(answer, result) -> { ids }`: the finding ids in a `choose` answer (the UI joins the chosen labels with `, `).

- [ ] Tests:
  - `parse` reads a well-formed block that follows prose, and numbers the findings.
  - `parse` takes the last of two blocks.
  - `parse` survives a finding body that contains a fenced code sample.
  - `parse` returns `nil` for: no block, broken JSON, `findings` a string.
  - `parse` drops `line = "12"` and `line = 0` but keeps the finding; maps severity `"blocker"` to `major`.
  - `github` with `inline = true` puts a placed finding in `comments` and an unplaced one in `body`; with `inline = false` all are in `body`; with `only = { 2 }` only finding 2 appears; the first body line is the fixed sentence.
  - `question("choose", result)` has one option per finding and `chosen` maps `"1. A, 3. C"` back to `{ 1, 3 }`, including a title that itself contains `, `.
  - `fix_prompt` contains every finding's title and the words `do not commit`.
- [ ] See them fail, implement, see them pass, run the whole suite, commit.

### Task 3: Worktrees on existing code, untrusted workspaces, un-archiving

**Files:** Modify `lua/avi/worktree.lua`, `lua/avi/daemon.lua` (`prepare`, `run_setup`, `dev_autostart`, `api.start`, `api.dev`, `api.retry`, `refresh_git`, `M.call`, new `api.unarchive`); tests in `tests/daemon_test.lua` and the file that already tests `worktree.create`.

**Consumes:** `git.pull_request(directory, number)` from Task 1 (until it is merged, call it with the extra argument; it is ignored).

**Produces:**
- `worktree.create(options)` accepts `options.branch` (check out that existing branch: the local one, or a new local branch tracking `origin/<branch>` when only that exists) or `options.detach` (a commit, checked out detached). With either, no `avi/<slug>` branch is made. `options.copy = false` copies nothing. Returns the same table; `branch` is `nil` when detached.
- `api.start` accepts `checkout = { branch = "…" } | { detach = "<sha>" }`, `untrusted = true` and `review_pr = { repo, number }`, stored on the workspace as `workspace.checkout`, `workspace.untrusted`, `workspace.review_pr`.
- `prepare` passes `workspace.checkout` to `worktree.create`. For an untrusted workspace it passes `copy = false`, and `run_setup`, `dev_autostart`, `api.dev` and `api.retry`'s setup do nothing (`api.dev` fails with `This workspace holds someone else's code, so avi does not run it.`).
- `refresh_git` on a workspace with `review_pr` asks for that pull request by number and skips the branch comparison.
- `api.unarchive({ workspace }) -> true`. Managed: status `preparing`, then `prepare` with `checkout = { branch = workspace.branch }` at the old path, then `ready`; clears `archived_at`, `worktree_deleted`, `cleanup_error`. Not managed: clears `archived_at`, after checking the checkout is on `workspace.branch`. Failures:
  - branch gone locally and on `origin`: `{ avi = "The branch <b> no longer exists, so this workspace cannot be un-archived.", branch_gone = true }`
  - old worktree directory still there: `The old worktree is still being removed. Try again in a moment.`
  - own checkout on another branch: `{ avi = "Your checkout is on <current>. Switch it to <b> first.", wrong_branch = true }`
- `M.call` passes `branch_gone`, `wrong_branch`, and Task 5's `archived`, `busy`, `no_project`, `name` on to the caller.

- [ ] Tests:
  - `worktree.create` with `branch` checks out an existing local branch with its commits, and creates no `avi/` branch.
  - `worktree.create` with `branch` that exists only as `origin/<branch>` makes a tracking local branch.
  - `worktree.create` with `detach` leaves the worktree with no branch at that commit.
  - Archiving a detached worktree whose commit is held by `refs/avi/pr/1` makes no `-rescued-` branch.
  - An untrusted workspace: `.env` is not copied, the configured setup command never runs (have it write a marker file), `call("dev", …)` fails with the sentence above, and `call("retry", …)` still runs nothing. *(Review Focus 5)*
  - Archive a managed workspace with a commit on its branch, un-archive it: same `dir`, same branch, the commit is there, status `ready`, `archived_at` is `nil`, and its chat accepts a message.
  - Un-archiving an untrusted workspace still copies and runs nothing. *(Review Focus 5)*
  - Un-archive after `git branch -D`: fails with `branch_gone`.
  - Un-archive a workspace in the user's own checkout that has since switched branch: fails with `wrong_branch`.
- [ ] See them fail, implement, see them pass, run the whole suite, commit.

### Task 4: Questions the daemon asks itself

**Files:** Modify `lua/avi/daemon.lua` (`public_request`, `api.respond`, `api.send`, `start_turn`, `M.turn_done`, `M.load`); test `tests/daemon_test.lua`.

**Produces** (on the daemon module, for `reviewflow.lua`):
- `M.ask(session, step, question, data) -> request id`. Adds `{ id = "own-<n>", kind = "question", own = step, questions = { question }, data = data }` to `session.requests` (and `public_request` keeps `own` and `data`), emits a `question` transcript item with the same `questions` and sets `request.item` to its id, marks the session unread. Fails if the session's agent is `active`.
- `M.on_answer(step, handler)`. `handler(session, answer, data)` is called by `api.respond` for an own request; `answer` is `response.answers[question.question]`, or `response.message`.
- `api.respond` on an own request needs no runtime, records the answer on the transcript item as it does for an agent's question, removes the request, then calls the handler.
- Starting a turn in a session withdraws its own requests first: they are removed, and their transcript items get `answer_text = "(not answered)"`. A message sent while one waits therefore runs as a normal turn.
- `M.load` keeps own requests and drops the others, as today. `M.turn_done` clears the requests before any `on_done` hook (Task 5) runs, so a question asked from that hook survives.

- [ ] Tests (register a test-only step with `daemon.on_answer`):
  - `ask` puts a request with `kind = "question"` and `own` in `session.requests`, adds a `question` item, and sets `unread`.
  - `respond` with `answers` calls the handler with the label and the data, empties `session.requests`, and records the answer on the item.
  - `respond` works with no agent process running for the session.
  - Sending a message while a question waits starts a turn, removes the request and never calls the handler.
  - After `daemon._reset()` without deleting the state file and a fresh `load`, the question is still in `session.requests` and answering it calls the handler. *(Review Focus 3)*
  - `ask` on a session whose turn is running fails.
- [ ] See them fail, implement, see them pass, run the whole suite, commit.

### Task 5: The review flow

**Files:** Create `lua/avi/reviewflow.lua`, `tests/reviewflow_test.lua`; modify `lua/avi/daemon.lua` (`api.reviews`, `api.review_start`, a call into the flow from `M.turn_done`, `M.load`, `api.archive`/`api.delete`/`api.session_delete`, `refresh_git` for `pr_session`, `start_turn` for per-message options).

**Consumes:** everything Tasks 1 to 4 produce.

**Produces:**
- `daemon.lua` hands `reviewflow.setup(host)` the few internals it needs: `host.state()`, `host.sessions_of(workspace_id)`, `host.new_session(workspace, params)`, `host.enqueue(session, message)` (queue and drain), `host.emit`, `host.notice`, `host.touch`, `host.transcript(id)`, `host.start` (`api.start`), `host.unarchive` (`api.unarchive`), `host.ask` and `host.on_answer`. Nothing else crosses.
- `start_turn` honours two fields on a queued message: `mode` (sets `session.mode`) and `autosave = false` (no end-of-turn commit for this turn).
- `workspace.pr_session`: set in `refresh_git` when `workspace.pr` goes from `nil` to a pull request, to the chat in that workspace whose turn is running, else the one with the newest `last_message_at`.
- `workspace.review = { repo, number, title, url, mine, round, origin, reviewer, stage, result, head_sha, asked_again }`. `stage` is `reviewing`, `asking`, `explaining`, `fixing`, `committing` or `over`. The reviewer chat has `session.review_role = "reviewer"`.
- `api.reviews({ refresh }) -> { loading, fetched_at, problem, groups = { mine, review, team } }`. Returns at once from a cache kept for 60 seconds and fetches in the background when it is older or `refresh` is set; `touch()` when a fetch ends. Each pull request also carries `project` (id or `nil`), `workspace`, `archived`, `status` (for the mark), `checks`, `stage`, and `session` (the chat `Enter` should open, if any).
- `api.review_start({ repo, number, unarchive, anyway, fresh }) -> { session, workspace, running, waiting }`, in this order:
  1. No project for `repo` (compare `git.github_repo(project.dir)` with the pull request's `repo` and `head_repo`): fail `{ avi = "avi has no project for <repo>.", no_project = true }`.
  2. A review with stage `reviewing`: return `{ session = reviewer, running = true }`. Stage `asking`: return `{ session = origin, waiting = true }`.
  3. Find the workspace as the spec's "Which session gets the review". Unless `fresh`: archived and not `unarchive` → fail `{ avi = "…", archived = true, name = <session name> }`; archived and `unarchive` → `host.unarchive` (its `branch_gone` and `wrong_branch` pass through); a chat working and not `anyway` → fail `{ avi = "A session in this workspace is still working.", busy = true }`.
  4. No workspace, or `fresh`: `host.start` in the project. Someone else's, or `head_repo` differs from the project's repository: `git.fetch_pull_request`, then `checkout = { detach = sha }`, `untrusted = true`, `review_pr`, name `Review: <title>`; an existing unarchived workspace with the same `review_pr` is reused after moving it to the new commit. The user's own in the project's repository: `checkout = { branch = pr.branch }`. The session `host.start` creates is the originating session.
  5. Create the reviewer: `host.new_session(workspace, { mode = "ask", provider = <the other installed one, else the same>, name = "Review #<n>" })` (`, round <r>` from round 2), queue `review.reviewer_prompt`, set `workspace.review` with stage `reviewing`.
- When the reviewer's turn ends `done`: `review.parse` its last reply; on `nil`, once only (`asked_again`), queue `review.format_prompt()`; on `nil` again, `review.fallback`. Then:
  - No findings: emit the `review` item with `posted = "none"`, a notice `The review found nothing.`, stage `over`.
  - Round 1, `mine`: post (`review.github` with `inline = true`; on failure, once more with `inline = false`), emit the item as `posted` or `failed` (with a notice carrying `gh`'s reason), ask `next_mine`.
  - Round 1, not `mine`: emit the item as `held`, ask `post`. `Choose which` asks `choose`. After posting (or `Post none`, which sets `none`), update the item and ask `next_theirs`.
  - Round 2 and later: emit the item as `session`, ask `next_mine`.
- Answers: `Explain the issues` queues `review.explain_prompt` (stage `explaining`; when that turn ends `done`, ask `after_explain` if `mine`, else stage `over`). `Fix the findings` queues `review.fix_prompt` with `mode = "code"`, `autosave = false` (stage `fixing`; when it ends `done`, ask `after_fix`). `Review again` starts round `n + 1` with `previous = result`. `Commit and push` queues `review.commit_prompt` (stage `committing`, then `over`). `Leave it` sets `over`.
- A reviewer, explain, fix or commit turn that ends failed or interrupted: stage `over`, and a notice in the originating session, `The review stopped. Pick the pull request again to start over.`
- `M.load`: any review in a stage other than `asking` or `over` becomes `over`, with the same notice.
- Closing, archiving or deleting the originating session or its workspace sets the review `over` and withdraws its question. Every step first checks that the originating session and workspace still exist.

- [ ] Extend the fakes: when the prompt contains `avi-review`, `tests/bin/claude` and `tests/bin/codex` reply with the contents of the file named by `FAKE_REVIEW_REPLY`, and otherwise behave as today. In the test file, a fake `gh` that answers `search prs`, `pr view`, `api user` and `api …/reviews` from files in a directory and records every call.
- [ ] Tests, end to end through `daemon.call`:
  - `reviews` returns the three groups, marks a pull request in an unknown repository with no `project`, and attaches the matching workspace and its `archived` flag.
  - A pull request whose branch name matches a workspace but whose `head_repo` is a fork does not match that workspace.
  - Own pull request with a workspace: `review_start` adds a reviewer in `ask` mode using the other provider; when it finishes, `gh` received one `COMMENT` review with the placed finding as a comment; the originating session has a `review` item with `posted = "posted"` and a question with the three `next_mine` labels.
  - `pr_session`: with two chats in the workspace, the one whose turn created the pull request gets the item.
  - Someone else's pull request with no workspace: a `Review: <title>` workspace, detached, untrusted, `.env` not copied; **nothing** sent to `gh api …/reviews` until `Post all` is answered; `Choose which` then `2. <title>` posts only finding 2; `Post none` posts nothing; `next_theirs` follows each.
  - Archived workspace: `review_start` fails with `archived` and the session's name; with `unarchive = true` the workspace is back and the review runs.
  - A chat working: fails with `busy`; `anyway = true` proceeds.
  - `review_start` twice in a row: one reviewer, the second call returns `running`. With a question waiting it returns `waiting` and the originating session.
  - Reply with no block: the format prompt is sent once; a second bad reply yields one finding holding the reply. *(Review Focus 1)*
  - `gh` rejects the review with 422: it is sent again with no comments and everything in the body. `gh` fails both times: item `posted = "failed"`, a notice with the reason, the question is still asked, and `gh` was called exactly twice. *(Review Focus 2)*
  - `Fix the findings`: the session gets the fix prompt, runs in `code` mode, and no commit is made at the end of that turn although `autosave` is `commit`; then `after_fix` is asked. `Review again` starts `Review #<n>, round 2` whose prompt contains round 1's finding titles, and its result is not posted. `Commit and push` sends the commit prompt and ends the review.
  - `Explain the issues` then `after_explain` on an own pull request; none after someone else's.
  - Restart (`_reset`, `load`) while the reviewer runs: stage `over`, a notice, and `review_start` starts a new round 1. Restart with `next_mine` waiting: answering `Leave it` still works. *(Review Focus 3)*
  - Delete the originating session while the reviewer runs; let the reviewer finish: no error, nothing posted, stage `over`. Archive the workspace with a question waiting: the question is gone. *(Review Focus 4)*
- [ ] See them fail, implement, see them pass, run the whole suite, commit.

### Task 6: The Code Review row and the list

**Files:** Create `lua/avi/ui/reviews.lua`; modify `lua/avi/ui/sidebar.lua` (the pinned rows), `lua/avi/init.lua` (`open_row`, the palette, the help text, the keys that refuse on pinned rows); test `tests/ui_test.lua`.

**Consumes:** `api.reviews`, `api.review_start` and the error flags from Task 5.

**Produces:**
- A fourth pinned row under Claude: icon `◆`, name `Code Review`, row data `{ reviews = true }`. `Enter` opens the list. Workspace keys answer `Code Review has no workspace.`
- `reviews.open(actions)`, a `picker` float titled `Code review`, footer `Enter review · o open in browser · r refresh`. Group headings `Yours`, `Needs your review`, `Needs your team's review`; an empty group is left out; with all empty, `No open pull requests.`; while loading, `Loading…`; a `problem` is shown as its text. A row: workspace mark, `<repository name> #<n>`, title, `@author` outside `Yours`, `draft`, checks, age; dimmed with `no project here` when `project` is `nil`. The list redraws when the daemon's state changes while it is open.
- `Enter` calls `review_start` and then:
  - success: close the list and open `session`.
  - `no_project`: show the message, stay.
  - `archived`: `picker.confirm('This pull request\'s session "<name>" is archived. Un-archive it to review?')`, then again with `unarchive = true`.
  - `busy`: `picker.confirm("A session in this workspace is still working. Review anyway?")`, then again with `anyway = true`.
  - `branch_gone`: `picker.confirm("Its branch no longer exists. Review in a new workspace instead?")`, then again with `fresh = true`.
  - anything else: show the message.
- `Code review` in the command palette, and a line for the row in the help text.

- [ ] Tests, with the daemon call stubbed as other UI tests do:
  - The sidebar draws `Code Review` as the fourth row, and `Enter` on it opens the list.
  - The list shows the three headings with their pull requests in order, omits an empty group, and dims a pull request without a project.
  - `Enter` on a pull request opens the returned session.
  - An `archived` error asks the un-archive question with the session's name; yes calls `review_start` again with `unarchive = true`; no calls nothing.
  - A `busy` error asks, and yes sends `anyway = true`.
  - `Enter` on a pull request with no project calls nothing that starts a review.
  - `r` calls `reviews` with `refresh = true`; `o` opens the URL.
- [ ] See them fail, implement, see them pass, run the whole suite, commit.

### Task 7: The review in the transcript, and the README

**Files:** Modify `lua/avi/ui/render.lua`, `README.md`; test `tests/ui_test.lua`.

**Consumes:** the `review` item from Task 2.

**Produces:** a `review` item drawn like a plan block: a heading `Review of #<n>` (`, round <r>` from round 2) with its state (`posted to GitHub`, `not posted yet`, `not posted`, `could not be posted`, `in this session only`), the summary, then each finding as `<severity>  <file>:<line>  <title>` with its body indented. `critical` uses the error colour, `major` the warning colour, `minor` dim. A finding without a file shows no location. No findings: `No findings.`

- [ ] Tests: the lines for a two-finding item; the round-2 heading; each of the five states; a finding with no file; an item with no findings.
- [ ] See them fail, implement, see them pass.
- [ ] README: add `Code Review` to "Chats outside projects" (it is now four rows) and to the sidebar key table; add a section "Code review" after "Changes, commits and pull requests" covering the list and its three groups, what `Enter` does in each case (own, someone else's, archived, no project), when findings are posted and that posting counts as your review on GitHub, the questions and what each answer does, that someone else's code is never run, and that only the first round is posted. Add `gh` scopes if Task 1 found any are needed.
- [ ] Run the whole suite, commit.

### Task 8: Proof

- [ ] Run `./avi test`. Expected last line: `ALL PASSED`.
- [ ] Use the `run` skill to start this checkout's avi. On a real pull request of the user's own in this repository that has an avi workspace (ask the user which one; do not pick a colleague's): open the list, start a review, watch the reviewer finish, confirm the review appears on GitHub as a comment-only review and in the session, answer `Explain the issues`, then `Fix the findings`, and confirm a test was written and seen failing before the fix, and that nothing was committed until `Commit and push`.
- [ ] Archive that workspace, pick the pull request again and confirm the un-archive question and that the review runs afterwards.
- [ ] Dispatch a fresh agent to review the whole branch against the spec and this plan's Review Focus, adversarially. Fix what it finds tests-first, and run the suite again.
- [ ] Report to the user what was verified, with the output, and what was not.
