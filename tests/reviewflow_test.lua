-- The code review flow, end to end: fake agents, a fake `gh`, and a bare
-- repository on disk that git reaches as if it were on github.com.
local t = require("helpers")
local daemon = require("avi.daemon")
local T = {}

local function call(method, params)
  local reply = daemon.call(method, params)
  if reply.error then error(method .. ": " .. reply.error, 2) end
  return reply.result
end

local function session(id) return daemon._state().sessions[id] end
local function workspace(id) return daemon._state().workspaces[id] end
local function items(id, kind)
  return vim.tbl_filter(function(item) return not kind or item.type == kind end, daemon._transcript(id).items)
end
local function idle(id)
  t.wait(function()
    local s = session(id)
    return s and s.agent ~= "active" and s.agent ~= "not_started" and #s.queue == 0
  end, 10000, "session did not settle: " .. vim.inspect(session(id)))
end

-- Start a review and wait for how that ended: the reply as the UI gets it.
local function review_start(params)
  local reply = daemon.call("review_start", params)
  if reply.result and reply.result.starting then
    t.wait(function()
      reply = daemon.call("review_outcome", { repo = params.repo, number = params.number })
      return not (reply.result and reply.result.starting)
    end, 10000, "the start did not end")
  end
  return reply
end
local function begin_review(params)
  local reply = review_start(params)
  if reply.error then error("review_start: " .. reply.error, 2) end
  return reply.result
end

-- What `gh` answers comes from files beside it: `mine`, `review` and `requested`
-- for the searches, `pr-<number>` for a pull request, `branch-<name>` for the
-- one of a checked-out branch. Every call is a line in `calls`; what was posted
-- is in `posted-<n>`, and refused with the text in `refuse-<n>` if there is one,
-- or accepted with the reply in `reply-<n>`.
-- Posting takes as long as there is a file `hold`, and looking up a pull request
-- as long as there is a file `wait-<number>`.
local function fake_gh()
  local bin = t.tmp()
  t.write(bin .. "/gh", [[
#!/bin/sh
dir=$(dirname "$0")
printf '%s\n' "$*" >> "$dir/calls"
case "$*" in
  "search prs "*user-review-requested:@me) cat "$dir/review" ;;
  "search prs "*review-requested:@me) cat "$dir/requested" ;;
  "search prs "*author:@me) cat "$dir/mine" ;;
  "api user"*) echo me ;;
  "pr view "*" --repo "*)
    while [ -f "$dir/wait-$3" ]; do sleep 0.05; done
    cat "$dir/pr-$3" ;;
  "pr view --json"*) cat "$dir/branch-$(git branch --show-current | tr / _)" ;;
  "api repos/"*/reviews*)
    n=$(($(ls "$dir" | grep -c '^posted-') + 1))
    cat > "$dir/posted-$n"
    while [ -f "$dir/hold" ]; do sleep 0.05; done
    if [ -f "$dir/refuse-$n" ]; then cat "$dir/refuse-$n" >&2; exit 1; fi
    if [ -f "$dir/reply-$n" ]; then cat "$dir/reply-$n"; exit; fi
    echo '{"html_url":"https://github.com/me/app/pull/41#pullrequestreview-1"}' ;;
  *) exit 1 ;;
esac
]])
  t.sh(bin, "chmod +x gh")
  for _, group in ipairs({ "mine", "review", "requested" }) do t.write(bin .. "/" .. group, "[]") end
  local path = vim.env.PATH
  vim.env.PATH = bin .. ":" .. path
  t.defer(function() vim.env.PATH = path end)
  return bin
end

-- A repository whose origin is me/app on github.com, as far as git can tell:
-- the "ssh" it is told to use runs the other end here. Returns the
-- repository, the bare one behind it, and the directory of the fake `gh`.
local function world(settings)
  daemon._reset()
  t.reset() -- for the tests that need more than one
  t.defer(daemon._reset)
  local fake = t.tmp()
  vim.env.AVI_CLAUDE = vim.env.AVI_ROOT .. "/tests/bin/claude"
  vim.env.AVI_CODEX = vim.env.AVI_ROOT .. "/tests/bin/codex"
  vim.env.AVI_GEMINI, vim.env.AVI_GEMINI_DIR = vim.env.AVI_ROOT .. "/tests/bin/agy", t.tmp()
  vim.env.FAKE_CLAUDE_DIR, vim.env.FAKE_REVIEW_REPLY = fake, fake .. "/reply"
  t.defer(function() vim.env.FAKE_REVIEW_REPLY = nil end)
  vim.env.AVI_SOCKET = "avi-test-" .. vim.fn.getpid()
  t.write(vim.env.AVI_CONFIG, vim.json.encode(vim.tbl_extend("force", { dev_autostart = false }, settings or {})))
  local hub = t.tmp()
  local origin = hub .. "/me/app.git"
  t.sh(hub, "git init -q --bare me/app.git")
  t.write(hub .. "/ssh", "#!/bin/sh\nfor last; do :; done\ncd '" .. hub .. "' && eval \"$last\"\n")
  local repo = t.repo({ [".gitignore"] = ".env\n" })
  t.sh(repo, "chmod +x " .. hub .. "/ssh && git config core.sshCommand " .. hub .. "/ssh && git config ssh.variant simple"
    .. " && git remote add origin git@github.com:me/app.git && git push -q origin main")
  return { repo = repo, origin = origin, gh = fake_gh(), fake = fake }
end

-- One pull request as `gh search prs` lists it.
local function listed(repo, number, title, author)
  return {
    repository = { nameWithOwner = repo, name = vim.fs.basename(repo) }, number = number, title = title,
    url = "https://github.com/" .. repo .. "/pull/" .. number, author = { login = author or "me" }, isDraft = false,
    updatedAt = "2026-12-28T10:00:00Z",
  }
end

-- Put a pull request on the fake GitHub.
local function publish(w, pr)
  local owner, name = (pr.head_repo or pr.repo or "me/app"):match("^(.+)/(.+)$")
  t.write(w.gh .. "/pr-" .. pr.number, vim.json.encode({
    number = pr.number, title = pr.title, body = pr.body or "What it does.", author = { login = pr.author or "me" },
    url = "https://github.com/" .. (pr.repo or "me/app") .. "/pull/" .. pr.number, baseRefName = "main",
    headRefName = pr.branch, headRepository = { name = name }, headRepositoryOwner = { login = owner },
    headRefOid = pr.sha, isDraft = false,
  }))
end

-- A workspace whose first turn committed and pushed the pull request.
local function own_workspace(w, number, params)
  local started = call("start", vim.tbl_extend("force", { directory = w.repo, text = "COMMIT", name = "The feature" }, params or {}))
  idle(started.session)
  local ws = workspace(started.workspace)
  t.sh(ws.dir, "git push -q origin HEAD")
  publish(w, { number = number, title = "Add the feature", branch = ws.branch, sha = t.sh(ws.dir, "git rev-parse HEAD") })
  return ws, started.session
end

-- Let avi notice that pull request, as it does when it looks at the branch.
local function track(w, ws, number)
  t.write(w.gh .. "/branch-" .. ws.branch:gsub("/", "_"), vim.json.encode({
    url = "https://github.com/me/app/pull/" .. number, state = "OPEN", number = number, title = "Add the feature",
    headRefName = ws.branch, statusCheckRollup = { { conclusion = "FAILURE" } },
  }))
  call("refresh", { workspace = ws.id })
  t.wait(function() return ws.pr end, 5000, "the pull request should be noticed")
end

local function reviews(params)
  local list
  call("reviews", params)
  t.wait(function()
    list = call("reviews")
    return not list.loading
  end)
  return list
end

-- What the reviewer answers from now on. It works until there is an answer.
local function reply(w, text)
  t.write(w.fake .. "/next", text)
  assert(vim.uv.fs_rename(w.fake .. "/next", w.fake .. "/reply"))
end

local function block(findings)
  return "I read the change.\n\n```avi-review\n" .. vim.json.encode({ summary = "Two problems.", findings = findings }) .. "\n```"
end

local two = block({
  { severity = "critical", file = "feature.txt", line = 1, title = "Stale cache, for good", body = "It never expires." },
  { severity = "minor", title = "Weak test", body = "It passes without the change." },
})

local function posted(w, number)
  local text = t.read(w.gh .. "/posted-" .. (number or 1))
  return text and text ~= "" and vim.json.decode(text) or nil
end

local function review_of(id) return items(id, "review") end
local function questions(id)
  return vim.tbl_map(function(request) return request.questions[1] end, session(id).requests)
end
local function labels(id)
  return vim.tbl_map(function(option) return option.label end, (questions(id)[1] or { options = {} }).options)
end
local function asked(id, step)
  t.wait(function() return session(id) and #session(id).requests > 0 and session(id).requests[1].own == step end, 10000,
    "not asked " .. step .. ": " .. vim.inspect(session(id)))
end
local function answer(id, text)
  local request = session(id).requests[1]
  call("respond", { session = id, request = request.id, response = { answers = { [request.questions[1].question] = text } } })
end
local function notices(id)
  return table.concat(vim.tbl_map(function(item) return item.text end, items(id, "notice")), "\n")
end

local function gh_calls(w, pattern)
  local count = 0
  for line in (t.read(w.gh .. "/calls") or ""):gmatch("[^\n]+") do
    if line:find(pattern) then count = count + 1 end
  end
  return count
end

function T.the_list_has_three_groups_with_what_avi_knows_of_each()
  local w = world()
  local ws = own_workspace(w, 41)
  track(w, ws, 41)
  t.write(w.gh .. "/mine", vim.json.encode({ listed("me/app", 41, "Add the feature"), listed("me/other", 7, "Elsewhere") }))
  local direct = listed("me/app", 50, "Theirs", "maria")
  t.write(w.gh .. "/review", vim.json.encode({ direct }))
  t.write(w.gh .. "/requested", vim.json.encode({ direct, listed("me/app", 51, "For the team", "jo") }))

  local first = call("reviews")
  t.eq(true, first.loading)
  t.eq({ mine = {}, review = {}, team = {} }, first.groups)
  local rev = call("poll", {}).rev
  local list = reviews()
  t.ok(call("poll", {}).rev > rev, "the UI is told that the list has arrived")
  t.eq(nil, list.problem)
  t.ok(list.fetched_at)
  local mine, elsewhere = list.groups.mine[1], list.groups.mine[2]
  t.eq("Add the feature", mine.title)
  t.eq(ws.project, mine.project)
  t.eq(ws.id, mine.workspace)
  t.eq(false, mine.archived)
  t.eq("review", mine.status)
  t.eq("failing", mine.checks)
  t.eq(nil, mine.stage)
  t.eq("me/other", elsewhere.repo)
  t.eq(nil, elsewhere.project)
  t.eq(nil, elsewhere.workspace)
  t.eq({ 50 }, vim.tbl_map(function(pr) return pr.number end, list.groups.review))
  t.eq({ 51 }, vim.tbl_map(function(pr) return pr.number end, list.groups.team))
  t.eq(ws.project, list.groups.team[1].project)
  t.eq(nil, list.groups.team[1].workspace)

  call("archive", { workspace = ws.id })
  mine = call("reviews").groups.mine[1]
  t.eq(true, mine.archived)
  t.eq("archived", mine.status)
  t.eq(3, gh_calls(w, "^search prs"), "it is kept for a minute")
  reviews({ refresh = true })
  t.eq(6, gh_calls(w, "^search prs"))
  t.wait(function() return not vim.uv.fs_stat(ws.dir) end)
end

function T.a_problem_with_github_is_told_and_not_asked_about_again_at_once()
  local w = world()
  t.write(w.gh .. "/gh", "#!/bin/sh\necho \"$*\" >> " .. w.gh .. "/calls\nexit 4\n")
  t.eq("GitHub sign-in needed", reviews().problem)
  call("reviews")
  t.eq(1, gh_calls(w, "^search prs"))
end

function T.the_branch_of_your_own_fork_finds_the_project_and_the_workspace()
  local w = world()
  local ws = own_workspace(w, 41)
  t.write(w.gh .. "/mine", vim.json.encode({ listed("upstream/app", 41, "Add the feature") }))
  publish(w, { repo = "upstream/app", number = 41, title = "Add the feature", branch = ws.branch, head_repo = "me/app", sha = "abc" })
  local pr = reviews().groups.mine[1]
  t.eq(ws.project, pr.project)
  t.eq(ws.id, pr.workspace)
  reviews({ refresh = true })
  t.eq(1, gh_calls(w, "^pr view 41 "), "asked once")
end

function T.a_branch_name_alone_does_not_match_a_workspace()
  local w = world()
  local ws = own_workspace(w, 41)
  t.write(w.gh .. "/mine", vim.json.encode({ listed("me/app", 42, "From a fork") }))
  publish(w, { number = 42, title = "From a fork", branch = ws.branch, head_repo = "someone/app", sha = "abc" })
  local pr = reviews().groups.mine[1]
  t.eq(ws.project, pr.project)
  t.eq(nil, pr.workspace)
end

function T.a_review_of_your_own_pull_request_is_posted_and_then_asks_what_next()
  local w = world()
  local ws, id = own_workspace(w, 41)
  local started = begin_review({ repo = "me/app", number = 41 })
  t.eq(ws.id, started.workspace)
  local reviewer = session(started.session)
  t.ok(reviewer.id ~= id)
  t.eq("reviewer", reviewer.review_role)
  t.eq("ask", reviewer.mode)
  t.eq("codex", reviewer.provider, "not the agent that wrote the code")
  t.eq("", reviewer.model)
  t.eq("Review #41", reviewer.name)
  t.eq("reviewing", ws.review.stage)
  t.match("Review pull request #41 of me/app, .*Title: Add the feature\n", items(reviewer.id, "user")[1].text)
  t.match("What it does", items(reviewer.id, "user")[1].text)
  t.eq(nil, posted(w))

  reply(w, two)
  asked(id, "next_mine")
  t.eq("asking", ws.review.stage)
  t.eq({ "Fix the findings", "Explain the issues", "Leave it" }, labels(id))
  t.eq({ workspace = ws.id, reviewer = reviewer.id }, session(id).requests[1].data)
  local sent = posted(w)
  t.eq("COMMENT", sent.event)
  t.eq(t.sh(ws.dir, "git rev-parse HEAD"), sent.commit_id)
  t.eq(1, #sent.comments)
  t.eq("feature.txt", sent.comments[1].path)
  t.eq(1, sent.comments[1].line)
  t.match("Stale cache", sent.comments[1].body)
  t.match("Two problems", sent.body)
  t.match("Weak test", sent.body)
  t.eq(1, gh_calls(w, "/reviews"))
  local list = review_of(id)
  t.eq(1, #list)
  t.eq("posted", list[1].posted)
  t.match("^https://github.com/me/app/pull/41#", list[1].url)
  t.eq(1, list[1].round)
  t.eq({ "Stale cache, for good", "Weak test" }, vim.tbl_map(function(finding) return finding.title end, list[1].findings))
  t.eq({}, review_of(reviewer.id))
end

function T.the_answer_leave_it_ends_the_review()
  local w = world()
  local ws, id = own_workspace(w, 41)
  reply(w, two)
  begin_review({ repo = "me/app", number = 41 })
  asked(id, "next_mine")
  answer(id, "Leave it")
  t.eq("over", ws.review.stage)
  t.eq({}, session(id).requests)
  t.eq("done", session(id).agent)
end

function T.the_review_goes_to_the_chat_that_made_the_pull_request()
  local w = world()
  local started = call("start", { directory = w.repo, text = "ECHO", name = "First" })
  idle(started.session)
  local ws = workspace(started.workspace)
  local maker = call("session_create", { workspace = ws.id, text = "COMMIT", name = "Maker" }).session
  idle(maker)
  t.sh(ws.dir, "git push -q origin HEAD")
  publish(w, { number = 41, title = "Add the feature", branch = ws.branch, sha = t.sh(ws.dir, "git rev-parse HEAD") })
  session(started.session).last_message_at = session(maker).last_message_at - 60
  track(w, ws, 41)
  t.eq(maker, ws.pr_session)
  -- Later turns elsewhere, or the pull request coming back after an archive, do not change who made it.
  session(started.session).last_message_at = session(maker).last_message_at + 60
  ws.pr = nil
  track(w, ws, 41)
  t.eq(maker, ws.pr_session)

  reply(w, two)
  begin_review({ repo = "me/app", number = 41 })
  asked(maker, "next_mine")
  t.eq(1, #review_of(maker))
  t.eq({}, review_of(started.session))
end

function T.the_oldest_chat_gets_the_review_when_the_one_that_made_it_is_unknown()
  local w = world()
  local ws, id = own_workspace(w, 41)
  call("session_create", { workspace = ws.id, name = "Second" })
  ws.pr_session = "gone"
  reply(w, two)
  begin_review({ repo = "me/app", number = 41 })
  asked(id, "next_mine")
end

function T.a_review_that_finds_nothing_posts_nothing_and_is_over()
  local w = world()
  local ws, id = own_workspace(w, 41)
  reply(w, block({}))
  begin_review({ repo = "me/app", number = 41 })
  t.wait(function() return ws.review.stage == "over" end)
  t.eq("none", review_of(id)[1].posted)
  t.match("The review found nothing%.", notices(id))
  t.eq({}, session(id).requests)
  t.eq(true, session(id).unread)
  t.eq(nil, posted(w))
end

function T.your_own_pull_request_made_elsewhere_gets_a_workspace_on_its_branch()
  local w = world({ setup = "echo ran > setup-ran.txt" })
  call("project_create", { directory = w.repo })
  -- The local branch is a commit behind what was pushed from elsewhere.
  t.sh(w.repo, "git switch -q -c feature && echo one > feature.txt && git add -A && git commit -qm one"
    .. " && echo two > feature.txt && git commit -qam two && git push -q origin feature"
    .. " && git reset -q --hard HEAD~1 && git switch -q main")
  local sha = t.sh(w.repo, "git rev-parse origin/feature")
  publish(w, { number = 41, title = "Add the feature", branch = "feature", sha = sha })
  reply(w, two)
  local started = begin_review({ repo = "me/app", number = 41 })
  local ws = workspace(started.workspace)
  t.eq("Review: Add the feature", ws.name)
  t.eq({ branch = "feature" }, ws.checkout)
  t.eq(nil, ws.untrusted)
  local origin = ws.review.origin
  t.ok(origin ~= started.session)
  asked(origin, "next_mine")
  t.eq("feature", t.sh(ws.dir, "git branch --show-current"))
  t.eq(sha, t.sh(ws.dir, "git rev-parse HEAD"), "the commit that is on GitHub")
  t.eq("ran\n", t.read(ws.dir .. "/setup-ran.txt"))
  t.eq("posted", review_of(origin)[1].posted)
end

function T.a_branch_checked_out_elsewhere_stops_the_review_until_it_is_free()
  local w = world()
  call("project_create", { directory = w.repo })
  t.sh(w.repo, "git switch -q -c feature && git push -q origin feature")
  publish(w, { number = 41, title = "Add the feature", branch = "feature", sha = t.sh(w.repo, "git rev-parse HEAD") })
  reply(w, two)
  local ws = workspace(begin_review({ repo = "me/app", number = 41 }).workspace)
  t.wait(function() return ws.status == "failed" end)
  t.match(vim.pesc(w.repo), notices(ws.review.origin), "it says where")
  local refused = review_start({ repo = "me/app", number = 41 })
  t.match("could not be prepared.*" .. vim.pesc(w.repo) .. ".*Retry it from the sidebar", refused.error)
  t.sh(w.repo, "git switch -q main")
  local first = ws.review.reviewer
  call("retry", { workspace = ws.id })
  t.wait(function() return ws.status == "ready" end)
  local started = begin_review({ repo = "me/app", number = 41 })
  t.eq(ws.id, started.workspace)
  t.eq(nil, started.running)
  asked(ws.review.origin, "next_mine")
  t.eq("not_started", session(first).agent, "the reviewer of the review that ended does not run")
end

function T.a_pull_request_in_a_repository_without_a_project_is_refused()
  local w = world()
  own_workspace(w, 41)
  publish(w, { repo = "me/other", number = 7, title = "Elsewhere", branch = "x", sha = "abc" })
  local refused = review_start({ repo = "me/other", number = 7 })
  t.eq("avi has no project for me/other.", refused.error)
  t.eq(true, refused.no_project)
end

function T.the_reviewer_falls_back_to_the_same_agent_when_no_other_is_installed()
  local w = world()
  local _, id = own_workspace(w, 41)
  vim.env.AVI_CODEX, vim.env.AVI_GEMINI = "/nowhere/codex", "/nowhere/agy"
  reply(w, two)
  local started = begin_review({ repo = "me/app", number = 41 })
  t.eq("claude", session(started.session).provider)
  asked(id, "next_mine")
end

function T.the_configured_model_is_only_for_the_configured_agent()
  local w = world({ provider = "codex", model = "gpt-fake", effort = "high" })
  local _, id = own_workspace(w, 41, { provider = "claude", model = "opus" })
  reply(w, two)
  local reviewer = session(begin_review({ repo = "me/app", number = 41 }).session)
  t.eq({ "codex", "gpt-fake", "high" }, { reviewer.provider, reviewer.model, reviewer.effort })
  asked(id, "next_mine")
  answer(id, "Leave it")
  session(id).provider = "codex"
  reviewer = session(begin_review({ repo = "me/app", number = 41 }).session)
  t.eq({ "claude", "", "" }, { reviewer.provider, reviewer.model, reviewer.effort })
  asked(id, "next_mine")
end

function T.a_reviewers_title_does_not_name_the_workspace()
  local w = world()
  local ws, id = own_workspace(w, 41)
  ws.renamed, ws.name = nil, "The feature"
  reply(w, "<avi-title>Reviewing it</avi-title>\n" .. two)
  begin_review({ repo = "me/app", number = 41 })
  asked(id, "next_mine")
  t.eq("The feature", ws.name)
end

local function head(ws) return t.sh(ws.dir, "git rev-parse HEAD") end
local function last_prompt(id)
  local list = items(id, "user")
  return list[#list].text
end

-- A review of the user's own pull request that has just asked what next.
-- `word` in a finding drives the fake agent when it is given the findings.
local function reviewed(w, word, params)
  local ws, id = own_workspace(w, 41, params)
  reply(w, block({
    { severity = "critical", file = "feature.txt", line = 1, title = "Stale cache, for good", body = "It never expires. " .. (word or "") },
    { severity = "minor", title = "Weak test", body = "It passes without the change." },
  }))
  begin_review({ repo = "me/app", number = 41 })
  asked(id, "next_mine")
  return ws, id
end

function T.fixing_is_not_committed_until_the_user_says_so()
  local w = world()
  local ws, id = reviewed(w, "SAVEWORK")
  call("session_update", { session = id, fields = { mode = "plan" } })
  local before = head(ws)
  answer(id, "Fix the findings")
  t.eq("fixing", ws.review.stage)
  asked(id, "after_fix")
  t.match("Write a regression test", last_prompt(id))
  t.match("Stale cache, for good", last_prompt(id))
  t.eq("code", session(id).mode)
  t.eq(before, head(ws), "nothing is committed at the end of that turn")
  t.eq("?? work.txt", t.sh(ws.dir, "git status --porcelain"))
  t.eq({ "Review again", "Commit and push", "Leave it" }, labels(id))

  -- The next round, by a new reviewer, stays in the session.
  answer(id, "Review again")
  local second = session(ws.review.reviewer)
  t.eq("Review #41, round 2", second.name)
  t.eq("reviewing", ws.review.stage)
  t.match("round 2 of the review", items(second.id, "user")[1].text)
  t.match("Stale cache, for good", items(second.id, "user")[1].text)
  t.match("What it does", items(second.id, "user")[1].text)
  asked(id, "next_mine")
  t.eq({ 1, 2 }, vim.tbl_map(function(item) return item.round end, review_of(id)))
  t.eq("posted", review_of(id)[1].posted)
  t.eq("session", review_of(id)[2].posted)
  t.eq(1, gh_calls(w, "/reviews"), "only the first round is posted")

  answer(id, "Fix the findings")
  asked(id, "after_fix")
  answer(id, "Commit and push")
  t.eq("committing", ws.review.stage)
  idle(id)
  t.match("^Commit the fixes .* then push", last_prompt(id))
  t.eq("over", ws.review.stage)
  t.eq({}, session(id).requests)
  t.ok(before ~= head(ws), "turns after the fix save their work again")
end

function T.a_later_round_that_finds_nothing_still_offers_to_commit_the_fixes()
  local w = world()
  local ws, id = reviewed(w, "SAVEWORK")
  local before = head(ws)
  answer(id, "Fix the findings")
  asked(id, "after_fix")
  reply(w, block({}))
  answer(id, "Review again")
  asked(id, "after_fix")
  t.eq({ "posted", "none" }, vim.tbl_map(function(item) return item.posted end, review_of(id)))
  t.match("The review found nothing%.", notices(id))
  t.eq({ "Review again", "Commit and push", "Leave it" }, labels(id))
  t.eq({ session = id, workspace = ws.id, waiting = true }, begin_review({ repo = "me/app", number = 41 }))

  -- What was fixed is not forgotten, neither for another round nor for the commit.
  answer(id, "Review again")
  t.match("Stale cache, for good", items(ws.review.reviewer, "user")[1].text)
  asked(id, "after_fix")
  t.eq(3, ws.review.round)
  t.eq(before, head(ws))
  answer(id, "Commit and push")
  t.eq("committing", ws.review.stage)
  idle(id)
  t.match("^Commit the fixes .* then push.*Stale cache, for good", last_prompt(id))
  t.ok(before ~= head(ws))
  t.eq("", t.sh(ws.dir, "git status --porcelain"))
  t.eq("over", ws.review.stage)
  t.eq({}, session(id).requests)
  t.eq(1, gh_calls(w, "/reviews"))
end

function T.the_commit_names_what_every_round_fixed()
  local w = world()
  local ws, id = reviewed(w, "SAVEWORK")
  answer(id, "Fix the findings")
  asked(id, "after_fix")
  reply(w, block({ { severity = "major", title = "Lost update", body = "SAVEWORK Two writers race." } }))
  answer(id, "Review again")
  asked(id, "next_mine")
  answer(id, "Fix the findings")
  asked(id, "after_fix")
  daemon._reset()
  daemon.load()
  ws = workspace(ws.id)
  -- The next reviewer checks the last fixes only.
  reply(w, block({}))
  answer(id, "Review again")
  t.match("Lost update", items(ws.review.reviewer, "user")[1].text)
  t.ok(not items(ws.review.reviewer, "user")[1].text:find("Stale cache", 1, true))
  asked(id, "after_fix")
  answer(id, "Commit and push")
  local numbered = {}
  for number, title in last_prompt(id):gmatch("Finding (%d+): %*%*(.-)%*%*") do numbered[#numbered + 1] = number .. " " .. title end
  t.eq({ "1 Stale cache, for good", "2 Weak test", "3 Lost update" }, numbered)
  idle(id)
  t.eq("over", ws.review.stage)
end

function T.a_message_that_takes_over_the_fix_does_not_commit_either()
  local w = world()
  local ws, id = reviewed(w, "SLOW")
  local before = head(ws)
  answer(id, "Fix the findings")
  t.wait(function() return t.read(w.fake .. "/slow-started") end)
  call("send", { session = id, text = "SAVEWORK but keep the cache", steer = true })
  asked(id, "after_fix")
  t.match("SAVEWORK", last_prompt(id))
  t.eq(before, head(ws))
  t.eq("?? work.txt", t.sh(ws.dir, "git status --porcelain"))
end

function T.a_message_queued_during_the_fix_does_not_commit_it()
  local w = world({ autosave = "commit" })
  local ws, id = reviewed(w, "HOLD")
  local before = head(ws)
  answer(id, "Fix the findings")
  t.wait(function() return t.read(w.fake .. "/hold-started") end)
  call("send", { session = id, text = "SAVEWORK and rename it" })
  call("send", { session = id, text = "SAVEWORK once more" })
  t.write(w.fake .. "/release", "1")
  asked(id, "after_fix")
  t.eq("SAVEWORK once more", last_prompt(id))
  t.eq("work\nwork\n", t.read(ws.dir .. "/work.txt"))
  t.eq(before, head(ws), "nothing is committed before the answer")
  answer(id, "Leave it")
  call("send", { session = id, text = "SAVEWORK" })
  idle(id)
  t.ok(before ~= head(ws), "the work of later turns is saved again")
end

-- A review whose fix is made and whose second round found the same again. While
-- that round ran, a message was sent to the session that has the fix.
local function second_round(w)
  local ws, id = reviewed(w, "SAVEWORK")
  local before = head(ws)
  answer(id, "Fix the findings")
  asked(id, "after_fix")
  os.rename(w.fake .. "/reply", w.fake .. "/held-reply")
  answer(id, "Review again")
  call("send", { session = id, text = "SAVEWORK meanwhile" })
  idle(id)
  t.eq({ "reviewing", 2 }, { ws.review.stage, ws.review.round })
  t.eq("work\nwork\n", t.read(ws.dir .. "/work.txt"))
  t.eq(before, head(ws), "a message during the second round commits nothing")
  os.rename(w.fake .. "/held-reply", w.fake .. "/reply")
  asked(id, "next_mine")
  return ws, id, before
end

function T.a_fix_stays_uncommitted_through_later_rounds_until_commit_and_push()
  local w = world({ autosave = "commit" })
  local ws, id, before = second_round(w)
  daemon._reset()
  daemon.load()
  ws = workspace(ws.id)
  answer(id, "Explain the issues")
  asked(id, "after_explain")
  t.eq("work\nwork\nwork\n", t.read(ws.dir .. "/work.txt"))
  t.eq(before, head(ws), "explaining the second round commits nothing, also after a restart")
  answer(id, "Fix the findings")
  asked(id, "after_fix")
  t.eq(before, head(ws))
  answer(id, "Commit and push")
  idle(id)
  t.eq("over", ws.review.stage)
  t.ok(before ~= head(ws))
  t.eq("", t.sh(ws.dir, "git status --porcelain"))
end

function T.turns_commit_again_once_a_review_with_a_fix_is_over()
  for _, leave in ipairs({ true, false }) do
    local w = world({ autosave = "commit" })
    local ws, id, before = second_round(w)
    if leave then answer(id, "Leave it") end
    t.eq(before, head(ws))
    call("send", { session = id, text = "SAVEWORK" }) -- instead of an answer, if there was none
    idle(id)
    t.ok(before ~= head(ws), leave and "after Leave it" or "after a message instead of an answer")
  end
end

function T.a_review_without_a_fix_holds_no_commits()
  local w = world({ autosave = "commit" })
  local ws, id = reviewed(w, "SAVEWORK")
  local before = head(ws)
  answer(id, "Explain the issues")
  asked(id, "after_explain")
  t.ok(before ~= head(ws))
  t.eq("", t.sh(ws.dir, "git status --porcelain"))
end

function T.a_running_codex_is_told_not_to_commit_the_fix()
  local w = world()
  local ws = own_workspace(w, 41)
  local id = call("session_create", { workspace = ws.id, provider = "codex", text = "ECHO", name = "Codex" }).session
  idle(id)
  ws.pr_session = id
  reply(w, two)
  begin_review({ repo = "me/app", number = 41 })
  asked(id, "next_mine")
  answer(id, "Fix the findings")
  asked(id, "after_fix")
  call("send", { session = id, text = "ECHO" })
  idle(id)
  local told = {}
  for line in t.read(w.fake .. "/codex.jsonl"):gmatch("[^\n]+") do
    local entry = vim.json.decode(line)
    local thread = entry["thread/start"] or entry["thread/resume"]
    if thread then told[#told + 1] = thread.developerInstructions:find("save your work", 1, true) ~= nil end
  end
  t.eq({ true, false, true }, told)
end

function T.explaining_changes_nothing_and_then_offers_the_fix()
  local w = world()
  local ws, id = reviewed(w)
  answer(id, "Explain the issues")
  t.eq("explaining", ws.review.stage)
  asked(id, "after_explain")
  t.match("explain what is wrong", last_prompt(id))
  t.eq({ "Fix the findings", "Leave it" }, labels(id))
  answer(id, "Leave it")
  t.eq("over", ws.review.stage)
end

function T.an_answer_in_the_users_own_words_is_a_message_to_the_agent()
  local w = world()
  local ws, id = reviewed(w)
  answer(id, "ECHO only the first one")
  t.eq("over", ws.review.stage)
  idle(id)
  t.eq("ECHO only the first one", last_prompt(id))
  t.eq({}, session(id).requests)
end

-- Someone else's pull request on the fake GitHub, with a post-checkout hook in
-- the repository that leaves a mark when it runs. Returns its commit and the mark.
local function theirs(w)
  call("project_create", { directory = w.repo })
  t.write(w.repo .. "/.env", "SECRET=1\n")
  local mark = t.tmp() .. "/ran"
  t.write(w.repo .. "/.git/hooks/post-checkout", "#!/bin/sh\n[ ! -f feature.txt ] || echo hook >> " .. mark .. "\n")
  t.sh(w.repo, "git switch -q --detach && echo theirs > feature.txt && git add -A && git commit -qm theirs"
    .. " && git push -q origin HEAD:refs/pull/50/head && git switch -q main && chmod +x .git/hooks/post-checkout")
  local sha = t.sh(w.origin, "git rev-parse refs/pull/50/head")
  publish(w, { number = 50, title = "Their change", author = "maria", branch = "cache", head_repo = "maria/app", sha = sha })
  return sha, mark
end

local function start_theirs(w, params)
  local started = begin_review(vim.tbl_extend("force", { repo = "me/app", number = 50 }, params or {}))
  local ws = workspace(started.workspace)
  return ws, ws.review.origin
end

function T.someone_elses_pull_request_is_reviewed_apart_and_held_until_you_say_so()
  local mark = t.tmp() .. "/setup"
  local w = world({ setup = "echo ran > " .. mark })
  local sha, hook = theirs(w)
  reply(w, two)
  local ws, id = start_theirs(w)
  asked(id, "post")
  t.eq("Review: Their change", ws.name)
  t.eq(true, ws.untrusted)
  t.eq({ detach = sha }, ws.checkout)
  t.eq({ repo = "me/app", number = 50 }, ws.review_pr)
  t.eq(sha, head(ws))
  t.eq("", t.sh(ws.dir, "git branch --show-current"))
  t.eq(nil, t.read(ws.dir .. "/.env"))
  t.eq(nil, t.read(mark), "no setup")
  t.eq(nil, t.read(hook), "no hooks")
  t.eq({ "Post all", "Choose which", "Post none" }, labels(id))
  t.eq("held", review_of(id)[1].posted)
  t.eq(0, gh_calls(w, "/reviews"), "nothing is posted before the answer")

  answer(id, "Post all")
  asked(id, "next_theirs")
  t.eq(1, gh_calls(w, "/reviews"))
  t.eq("COMMENT", posted(w).event)
  t.eq(sha, posted(w).commit_id)
  t.match("Weak test", posted(w).body)
  t.eq(1, #review_of(id))
  t.eq("posted", review_of(id)[1].posted)
  t.eq({ "Explain the issues", "Leave it" }, labels(id))

  answer(id, "Explain the issues")
  idle(id)
  t.eq("over", ws.review.stage)
  t.eq({}, session(id).requests, "no fix for someone else's code")
end

function T.only_the_chosen_findings_are_posted()
  local w = world()
  theirs(w)
  reply(w, two)
  local _, id = start_theirs(w)
  asked(id, "post")
  answer(id, "Choose which")
  asked(id, "choose")
  t.eq({ "1. Stale cache, for good", "2. Weak test" }, labels(id))
  t.eq(true, questions(id)[1].multiSelect)
  t.eq(0, gh_calls(w, "/reviews"))
  answer(id, "2. Weak test")
  asked(id, "next_theirs")
  t.eq(1, gh_calls(w, "/reviews"))
  t.eq({}, posted(w).comments)
  t.match("Weak test", posted(w).body)
  t.ok(not posted(w).body:find("Stale cache", 1, true))
  t.eq("posted", review_of(id)[1].posted)
end

function T.choosing_nothing_posts_nothing()
  local w = world()
  theirs(w)
  reply(w, two)
  -- The answers to "Post to GitHub?" and then "Which findings should be posted?".
  for _, answers in ipairs({ { "Post none" }, { "post all of it, please" }, { "Choose which", "" }, { "Choose which", "the first" } }) do
    local _, id = start_theirs(w)
    asked(id, "post")
    answer(id, answers[1])
    if answers[2] then
      asked(id, "choose")
      answer(id, answers[2])
    end
    asked(id, "next_theirs")
    local list = review_of(id)
    t.eq("none", list[#list].posted)
    answer(id, "Leave it")
  end
  t.eq(0, gh_calls(w, "/reviews"))
end

function T.a_later_review_of_the_same_pull_request_moves_its_workspace_to_the_new_commit()
  local w = world()
  local old, hook = theirs(w)
  reply(w, two)
  local ws, id = start_theirs(w)
  asked(id, "post")
  answer(id, "Post none")
  asked(id, "next_theirs")
  answer(id, "Leave it")
  t.sh(w.repo, "git switch -q --detach refs/avi/pr/50 && echo more > feature.txt && git commit -qam more"
    .. " && git push -q origin HEAD:refs/pull/50/head && git switch -q main")
  os.remove(hook)
  local sha = t.sh(w.origin, "git rev-parse refs/pull/50/head")
  t.ok(sha ~= old)

  -- Not while a chat in it works.
  call("send", { session = id, text = "SLOW" })
  t.wait(function() return t.read(w.fake .. "/slow-started") end)
  local again = { repo = "me/app", number = 50, anyway = true }
  t.match("still working", review_start(again).error)
  t.eq(old, head(ws))
  call("interrupt", { session = id })
  idle(id)

  -- Nor over work that would be lost.
  t.write(ws.dir .. "/note.txt", "mine\n")
  t.match("Archive it", review_start(again).error)
  os.remove(ws.dir .. "/note.txt")
  t.eq(old, head(ws))
  t.eq({ detach = old }, ws.checkout)

  t.eq(ws, (start_theirs(w)))
  t.eq(sha, head(ws))
  t.eq({ detach = sha }, ws.checkout)
  t.eq(nil, t.read(hook), "moving runs no hooks")
  asked(id, "post")
  answer(id, "Post all")
  asked(id, "next_theirs")
  t.eq(sha, posted(w).commit_id)
  answer(id, "Leave it")

  call("archive", { workspace = ws.id })
  t.wait(function() return not vim.uv.fs_stat(ws.dir) end)
  local other, other_id = start_theirs(w)
  t.ok(other ~= ws, "an archived one is not used again")
  asked(other_id, "post")
end

function T.a_review_workspace_that_is_being_prepared_is_not_moved()
  local w = world()
  theirs(w)
  reply(w, two)
  local ws, id = start_theirs(w)
  asked(id, "post")
  answer(id, "Post none")
  answer(id, "Leave it")
  ws.status = "preparing"
  t.eq("The workspace is still being prepared.", review_start({ repo = "me/app", number = 50 }).error)
  ws.status = "ready"
  t.eq(ws, (start_theirs(w)))
  asked(id, "post")
end

function T.your_own_pull_request_from_a_fork_is_posted_but_cannot_be_fixed_here()
  local w = world()
  local sha = theirs(w)
  publish(w, { number = 50, title = "My change", author = "me", branch = "cache", head_repo = "me/fork", sha = sha })
  reply(w, two)
  local ws, id = start_theirs(w)
  asked(id, "next_theirs")
  t.eq(true, ws.untrusted)
  t.eq("posted", review_of(id)[1].posted)
end

function T.someone_elses_code_is_reviewed_by_claude_or_codex_only()
  local w = world({ provider = "gemini" })
  theirs(w)
  reply(w, two)
  local ws, id = start_theirs(w)
  t.eq("claude", session(id).provider)
  t.eq("codex", session(ws.review.reviewer).provider)
  asked(id, "post")
  answer(id, "Post none")
  asked(id, "next_theirs")
  answer(id, "Leave it")
  vim.env.AVI_CLAUDE, vim.env.AVI_CODEX = "/nowhere/claude", "/nowhere/codex"
  local refused = "Only Claude and Codex can review someone else's code, and neither is installed."
  local count = vim.tbl_count(daemon._state().sessions)
  t.eq(refused, review_start({ repo = "me/app", number = 50 }).error)
  t.eq(refused, review_start({ repo = "me/app", number = 50, fresh = true }).error)
  t.eq(count, vim.tbl_count(daemon._state().sessions))
end

local pick = { repo = "me/app", number = 41 }
local function again(params) return vim.tbl_extend("force", pick, params) end

function T.the_reviewer_is_never_on_full_auto_for_someone_elses_pull_request()
  local w = world({ permission = "auto" })
  local ws, id = own_workspace(w, 41)
  local sha = head(ws)
  publish(w, { number = 41, title = "Add the feature", author = "maria", branch = ws.branch, sha = sha })
  reply(w, two)
  local reviewer = session(begin_review(pick).session)
  t.eq(nil, ws.untrusted, "it is a workspace of the user's own")
  t.eq("auto", session(id).permission)
  t.eq("edits", reviewer.permission)
  asked(id, "post")
  t.eq("Full auto is off for the reviewer of someone else's pull request.",
    daemon.call("session_update", { session = reviewer.id, fields = { permission = "auto" } }).error)
  t.eq("edits", reviewer.permission)
  answer(id, "Post none")
  asked(id, "next_theirs")
  answer(id, "Leave it")

  -- A level that is stricter already is kept, and the user's own work is reviewed at the project's.
  call("session_update", { session = id, fields = { permission = "ask" } })
  t.eq("ask", session(begin_review(pick).session).permission)
  asked(id, "post")
  answer(id, "Post none")
  asked(id, "next_theirs")
  answer(id, "Leave it")
  call("session_update", { session = id, fields = { permission = "auto" } })
  publish(w, { number = 41, title = "Add the feature", branch = ws.branch, sha = sha })
  t.eq("auto", session(begin_review(pick).session).permission)
  asked(id, "next_mine")
end

-- Network calls that get no answer, given up after a moment instead of the 15
-- seconds that GitHub gets and the two minutes of a fetch.
local function impatient()
  local util = require("avi.util")
  local exec = util.exec
  t.defer(function() util.exec = exec end)
  util.exec = function(argv, options, callback)
    local normal = argv[1] == "gh" and 15000 or argv[4] == "fetch" and 120000
    if normal then
      t.eq(normal, options.timeout, table.concat(argv, " "))
      options = vim.tbl_extend("force", options, { timeout = 1000 })
    end
    return exec(argv, options, callback)
  end
end

-- From the `from`th fetch on, the other end of git's connection says nothing.
local function silent_remote(w, from)
  local ssh = t.sh(w.repo, "git config core.sshCommand")
  local before = t.read(ssh)
  t.write(ssh, "#!/bin/sh\necho >> " .. ssh .. "-calls\n[ $(wc -l < " .. ssh .. "-calls) -lt " .. from .. " ] || exec sleep 4\n"
    .. before:gsub("^#![^\n]*\n", ""))
  return function()
    t.write(ssh, before)
    os.remove(ssh .. "-calls")
  end
end

local github_silent = "GitHub did not answer. Try again."
local fetch_unfinished = "Fetching from the remote did not finish in time. Try again."

-- Pick a pull request and get told `why` it does not start, with nothing changed.
local function unanswered(why, params)
  local function known()
    local state = daemon._state()
    return vim.deepcopy({ vim.tbl_keys(state.workspaces), vim.tbl_keys(state.sessions),
      vim.tbl_map(function(ws) return { ws.archived_at or false, ws.status, ws.checkout or false, ws.review or false } end, state.workspaces) })
  end
  local before, began = known(), vim.uv.now()
  t.eq({ error = why }, review_start(params))
  t.ok(vim.uv.now() - began < 3500, "it gives up in time")
  t.eq(before, known())
end

function T.a_review_does_not_start_when_github_does_not_answer()
  local w = world()
  own_workspace(w, 41)
  impatient()
  t.write(w.gh .. "/gh", "#!/bin/sh\nexec sleep 4\n")
  unanswered(github_silent, pick)
end

function T.a_review_does_not_start_when_the_remote_does_not_answer()
  local w = world()
  theirs(w)
  t.sh(w.repo, "git push -q origin main:feature && git fetch -q && git branch -q feature origin/feature")
  publish(w, { number = 41, title = "Add the feature", branch = "feature", sha = t.sh(w.repo, "git rev-parse main") })
  impatient()
  local answers = silent_remote(w, 1)
  unanswered(fetch_unfinished, { repo = "me/app", number = 50 })
  unanswered(fetch_unfinished, pick)
  answers()
  reply(w, two)
  local ws, id = start_theirs(w)
  asked(id, "post")
  answer(id, "Post none")
  asked(id, "next_theirs")
  answer(id, "Leave it")
  -- The workspace is there now, and brought up to date with two fetches.
  t.eq("ready", ws.status)
  for fetch = 1, 2 do
    answers = silent_remote(w, fetch)
    unanswered(fetch_unfinished, { repo = "me/app", number = 50 })
    answers()
  end
end

function T.a_workspace_stays_archived_when_the_remote_does_not_answer()
  local w = world()
  local ws = own_workspace(w, 41)
  track(w, ws, 41)
  call("archive", { workspace = ws.id })
  t.wait(function() return pcall(t.sh, w.repo, "git branch -D " .. ws.branch) end)
  t.wait(function() return daemon.call("unarchive", { workspace = "none" }).error and not vim.uv.fs_stat(ws.dir) end)
  vim.wait(500)
  impatient()
  silent_remote(w, 1)
  unanswered(fetch_unfinished, again({ unarchive = true }))
  t.ok(ws.archived_at)
  t.eq({ error = fetch_unfinished }, daemon.call("unarchive", { workspace = ws.id }))
end

function T.an_archived_session_is_brought_back_only_when_asked_to()
  local w = world()
  local ws, id = own_workspace(w, 41)
  track(w, ws, 41)
  call("archive", { workspace = ws.id })
  t.wait(function() return not vim.uv.fs_stat(ws.dir) end)
  reply(w, two)
  local refused = review_start(pick)
  t.eq(true, refused.archived)
  t.eq("The feature", refused.name)
  t.match("The feature.* is archived", refused.error)
  t.ok(ws.archived_at)
  t.eq(nil, ws.review)
  t.wait(function()
    -- Git may still be letting go of the worktree.
    return not (review_start(again({ unarchive = true })).error or ""):find("still being removed")
  end)
  t.eq(nil, ws.archived_at)
  asked(id, "next_mine")
  t.eq("ready", ws.status)
  t.eq("posted", review_of(id)[1].posted)
end

function T.a_new_workspace_is_made_when_the_archived_ones_branch_is_gone()
  local w = world()
  local ws = own_workspace(w, 41)
  track(w, ws, 41)
  t.sh(ws.dir, "git push -q origin HEAD:renamed && git push -q origin :" .. ws.branch)
  publish(w, { number = 41, title = "Add the feature", branch = "renamed", sha = head(ws) })
  call("archive", { workspace = ws.id })
  t.wait(function() return pcall(t.sh, w.repo, "git branch -D " .. ws.branch) end)
  local refused
  t.wait(function()
    refused = review_start(again({ unarchive = true }))
    return not refused.error:find("still being removed")
  end)
  t.eq(true, refused.branch_gone)
  reply(w, two)
  local other = workspace(begin_review(again({ fresh = true })).workspace)
  t.ok(other ~= ws)
  asked(other.review.origin, "next_mine")
  t.ok(ws.archived_at)
end

function T.a_working_chat_is_mentioned_first_and_asked_only_once_it_is_idle()
  local w = world()
  local ws, id = own_workspace(w, 41)
  call("send", { session = id, text = "HOLD" })
  call("send", { session = id, text = "ECHO queued" })
  local refused = review_start(pick)
  t.eq("A session in this workspace is still working.", refused.error)
  t.eq(true, refused.busy)
  t.eq(nil, ws.review)
  reply(w, two)
  local started = begin_review(again({ anyway = true }))
  t.wait(function() return #review_of(id) == 1 end, 10000, "the review is shown right away")
  t.eq("active", session(id).agent)
  t.eq({}, session(id).requests)
  t.eq({ session = id, workspace = ws.id, waiting = true }, begin_review(pick))
  t.write(w.fake .. "/release", "1")
  asked(id, "next_mine")
  t.eq("ECHO queued", last_prompt(id))
  t.eq(1, #session(id).requests)
  t.eq(started.session, ws.review.reviewer)
end

function T.a_review_that_runs_or_waits_is_opened_instead_of_started_twice()
  local w = world()
  local ws, id = own_workspace(w, 41)
  track(w, ws, 41)
  t.write(w.gh .. "/mine", vim.json.encode({ listed("me/app", 41, "Add the feature") }))
  reviews()
  local reviewer = begin_review(pick).session
  t.eq({ session = reviewer, workspace = ws.id, running = true }, begin_review(pick))
  local entry = call("reviews").groups.mine[1]
  t.eq({ "reviewing", reviewer, ws.id }, { entry.stage, entry.session, entry.workspace })
  reply(w, two)
  asked(id, "next_mine")
  t.eq({ session = id, workspace = ws.id, waiting = true }, begin_review(pick))
  entry = call("reviews").groups.mine[1]
  t.eq({ "asking", id }, { entry.stage, entry.session })
  t.eq(2, #vim.tbl_filter(function(each) return each.workspace == ws.id end, vim.tbl_values(daemon._state().sessions)))
  t.eq(1, gh_calls(w, "/reviews"))
  answer(id, "Leave it")
  entry = call("reviews").groups.mine[1]
  t.eq({}, { entry.stage, entry.session })
end

function T.a_message_instead_of_an_answer_ends_the_review()
  local w = world()
  local ws, id = reviewed(w)
  call("send", { session = id, text = "ECHO never mind" })
  idle(id)
  t.eq({}, session(id).requests)
  local started = begin_review(pick)
  t.ok(not started.waiting)
  t.eq(started.session, ws.review.reviewer)
  t.eq(1, ws.review.round)
  asked(id, "next_mine")
  t.eq(2, #review_of(id))
end

function T.a_review_in_the_users_own_checkout_needs_it_on_that_branch()
  local w = world()
  t.sh(w.repo, "git switch -q -c feature")
  local ws, id = own_workspace(w, 41, { worktree = false })
  track(w, ws, 41)
  t.sh(w.repo, "git switch -q main")
  local refused = review_start(pick)
  t.eq("Your checkout is on main. Switch it to feature first.", refused.error)
  t.eq(true, refused.wrong_branch)
  t.sh(w.repo, "git switch -q feature")
  reply(w, two)
  t.eq(ws.id, begin_review(pick).workspace)
  asked(id, "next_mine")
end

function T.a_workspace_with_only_terminals_gets_a_chat_for_the_review()
  local w = world()
  local ws, id = own_workspace(w, 41)
  session(id).kind = "terminal"
  reply(w, two)
  begin_review(pick)
  local origin = ws.review.origin
  t.ok(origin ~= id)
  t.eq("Review: Add the feature", session(origin).name)
  asked(origin, "next_mine")
end

local stopped = "The review stopped. Pick the pull request again to start over."

-- Start a review of the user's own pull request whose reviewer is at work.
local function reviewing(w, params)
  local ws, id = own_workspace(w, 41, params)
  local reviewer = begin_review(pick).session
  t.wait(function() return session(reviewer).agent == "active" end)
  return ws, id, reviewer
end

local function over(ws, id)
  t.wait(function() return ws.review.stage == "over" end, 10000, "the review should be over: " .. vim.inspect(ws.review))
  if id then t.eq({}, session(id).requests) end
end

function T.a_reply_without_findings_in_the_right_form_is_asked_for_once_more()
  local w = world()
  local ws, id, reviewer = reviewing(w)
  reply(w, "The cache never expires, I think.")
  asked(id, "next_mine")
  local prompts = items(reviewer, "user")
  t.eq(2, #prompts)
  t.match("^Your findings could not be read", prompts[2].text)
  t.eq(1, #review_of(id))
  t.eq(1, #review_of(id)[1].findings)
  t.eq("The cache never expires, I think.", review_of(id)[1].findings[1].body)
  t.match("The cache never expires", posted(w).body)
  t.eq(1, gh_calls(w, "/reviews"))
  answer(id, "Leave it")
  over(ws, id)
end

function T.a_second_reply_in_the_right_form_is_used()
  local w = world()
  local _, id, reviewer = reviewing(w)
  reply(w, "```avi-review\n{ broken\n```")
  t.wait(function() return #items(reviewer, "user") == 2 end)
  reply(w, two)
  -- The fake reads its answer as the second turn starts, so either one may be in it.
  asked(id, "next_mine")
  t.eq(2, #items(reviewer, "user"))
end

function T.a_reviewer_that_says_nothing_at_all_stops_the_review()
  local w = world()
  local ws, id = reviewing(w)
  reply(w, "NULLSILENT")
  over(ws, id)
  t.match(vim.pesc(stopped), notices(id))
  t.eq({}, review_of(id))
  t.eq(nil, posted(w))
end

function T.a_review_github_refuses_is_sent_again_with_everything_in_the_body()
  local w = world()
  local _, id = own_workspace(w, 41)
  t.write(w.gh .. "/refuse-1", "gh: Unprocessable Entity (HTTP 422)\n")
  reply(w, two)
  begin_review(pick)
  asked(id, "next_mine")
  t.eq(2, gh_calls(w, "/reviews"))
  t.eq(1, #posted(w, 1).comments)
  t.eq({}, posted(w, 2).comments)
  t.eq("COMMENT", posted(w, 2).event)
  t.match("Stale cache", posted(w, 2).body)
  t.match("Weak test", posted(w, 2).body)
  t.eq("posted", review_of(id)[1].posted)
end

function T.a_review_that_cannot_be_posted_is_still_shown_with_the_reason()
  local w = world()
  local _, id = own_workspace(w, 41)
  t.write(w.gh .. "/refuse-1", "gh: Unprocessable Entity (HTTP 422)\n")
  t.write(w.gh .. "/refuse-2", "gh: Resource not accessible (HTTP 403)\n")
  reply(w, two)
  begin_review(pick)
  asked(id, "next_mine")
  t.eq(2, gh_calls(w, "/reviews"))
  t.eq("failed", review_of(id)[1].posted)
  t.eq(2, #review_of(id)[1].findings)
  t.match("could not be posted.*Resource not accessible", notices(id))
end

function T.a_review_that_github_may_have_taken_is_not_sent_again()
  for name, text in pairs({
    ["refuse-1"] = "gh: Bad Gateway (HTTP 502)\n", -- it may have been stored all the same
    ["reply-1"] = "<html>not what gh prints</html>",
  }) do
    local w = world()
    local ws, id = own_workspace(w, 41)
    t.write(w.gh .. "/" .. name, text)
    reply(w, two)
    begin_review(pick)
    asked(id, "next_mine")
    t.eq(1, gh_calls(w, "/reviews"), name)
    t.eq("failed", review_of(id)[1].posted)
    t.match(name == "refuse-1" and "could not be posted.*Bad Gateway" or "could not be posted.*could not be read", notices(id))
    t.eq("asking", ws.review.stage)
  end
end

function T.a_refused_review_that_had_no_comments_is_not_sent_again()
  local w = world()
  local _, id = own_workspace(w, 41)
  t.write(w.gh .. "/refuse-1", "gh: Unprocessable Entity (HTTP 422)\n")
  reply(w, block({ { severity = "minor", title = "Weak test", body = "It passes without the change." } }))
  begin_review(pick)
  asked(id, "next_mine")
  t.eq(1, gh_calls(w, "/reviews"))
  t.eq("failed", review_of(id)[1].posted)
  t.match("could not be posted.*Unprocessable Entity", notices(id))
end

function T.a_reviewer_that_fails_or_is_interrupted_stops_the_review()
  for _, way in ipairs({ "FAIL", "SLOW" }) do
    local w = world()
    local ws, id, reviewer = reviewing(w)
    reply(w, way)
    if way == "SLOW" then
      t.wait(function() return t.read(w.fake .. "/slow-started") end)
      call("interrupt", { session = reviewer })
    end
    over(ws, id)
    t.match(vim.pesc(stopped), notices(id))
    t.eq(true, session(id).unread)
    t.eq(nil, posted(w))
    reply(w, two)
    local next_one = begin_review(pick)
    t.eq(nil, next_one.running)
    t.ok(next_one.session ~= reviewer)
    asked(id, "next_mine")
  end
end

function T.a_message_to_the_reviewer_does_not_end_the_review()
  local w = world()
  local ws, id = own_workspace(w, 41, { provider = "codex", text = "ECHO" })
  reply(w, "SLOW")
  local reviewer = begin_review(pick).session
  t.wait(function() return t.read(w.fake .. "/slow-started") end)
  -- Claude takes no message during a turn: the turn is stopped for it.
  reply(w, two)
  call("send", { session = reviewer, text = "Look at the avi-review format too", steer = true })
  asked(id, "next_mine")
  t.eq("Look at the avi-review format too", last_prompt(reviewer))
  t.eq(2, #review_of(id)[1].findings)
  t.eq("asking", ws.review.stage)
end

function T.a_message_waiting_for_the_reviewer_is_answered_before_its_findings_are_read()
  local w = world()
  local _, id, reviewer = reviewing(w)
  call("send", { session = reviewer, text = "ECHO which files did you read?" })
  reply(w, two)
  asked(id, "next_mine")
  -- That answer has no findings in it, so they are asked for again.
  t.eq(3, #items(reviewer, "user"))
  t.match("^Your findings could not be read", last_prompt(reviewer))
  t.eq(2, #review_of(id)[1].findings)
end

function T.a_step_after_the_review_that_fails_ends_it_without_a_question()
  for _, choice in ipairs({ "Explain the issues", "Fix the findings" }) do
    local w = world()
    local ws, id = reviewed(w, "FAIL")
    answer(id, choice)
    over(ws, id)
    t.eq("failed", session(id).agent)
    t.match(vim.pesc(stopped), notices(id))
  end
end

function T.a_restart_during_the_review_stops_it()
  local w = world()
  local ws, id, reviewer = reviewing(w)
  daemon._reset()
  daemon.load()
  ws = workspace(ws.id)
  -- Checked without waiting: here, unlike after a real restart, the end of the old process is still noticed.
  t.eq("over", ws.review.stage)
  t.match(vim.pesc(stopped), notices(id))
  reply(w, two)
  local started = begin_review(pick)
  t.ok(started.session ~= reviewer)
  t.eq(1, ws.review.round)
  t.eq("Review #41", session(started.session).name)
  asked(id, "next_mine")
  t.eq("posted", review_of(id)[1].posted)
end

local maybe_posted = "avi restarted while this review was being posted, so it may already be on GitHub. "
  .. "Check the pull request before you review it again."

function T.a_restart_while_the_review_is_posted_keeps_the_findings()
  local w = world()
  local ws, id = own_workspace(w, 41)
  t.write(w.gh .. "/hold", "1")
  t.defer(function() os.remove(w.gh .. "/hold") end)
  reply(w, two)
  begin_review(pick)
  t.wait(function() return posted(w) end)
  t.eq({}, review_of(id))
  daemon._reset()
  daemon.load()
  ws = workspace(ws.id)
  t.eq("over", ws.review.stage)
  t.eq(1, #review_of(id))
  t.eq("failed", review_of(id)[1].posted)
  t.eq({ "Stale cache, for good", "Weak test" }, vim.tbl_map(function(finding) return finding.title end, review_of(id)[1].findings))
  t.match(vim.pesc(maybe_posted) .. ".*" .. vim.pesc(stopped), notices(id))
  t.eq({}, session(id).requests)
  t.eq(1, gh_calls(w, "/reviews"), "it is not posted again")
end

function T.a_restart_while_a_held_review_is_posted_updates_what_was_shown()
  local w = world()
  theirs(w)
  reply(w, two)
  local ws, id = start_theirs(w)
  asked(id, "post")
  t.write(w.gh .. "/hold", "1")
  t.defer(function() os.remove(w.gh .. "/hold") end)
  answer(id, "Post all")
  t.wait(function() return posted(w) end)
  daemon._reset()
  daemon.load()
  t.eq("over", workspace(ws.id).review.stage)
  t.eq({ "failed" }, vim.tbl_map(function(item) return item.posted end, review_of(id)))
  t.match(vim.pesc(maybe_posted), notices(id))
end

function T.a_restart_while_the_workspace_is_prepared_leaves_no_reviewer_behind()
  local w = world({ setup = "sleep 1" })
  call("project_create", { directory = w.repo })
  t.sh(w.repo, "git push -q origin main:feature && git fetch -q")
  publish(w, { number = 41, title = "Add the feature", branch = "feature", sha = t.sh(w.repo, "git rev-parse main") })
  reply(w, two)
  local started = begin_review(pick)
  daemon._reset()
  daemon.load()
  local ws = workspace(started.workspace)
  t.eq("over", ws.review.stage)
  t.eq({}, session(started.session).queue)
  t.match("Retry it from the sidebar", review_start(pick).error)
end

-- The user's own pull request on a branch no workspace has, in a project.
local function made_elsewhere(w)
  call("project_create", { directory = w.repo })
  t.sh(w.repo, "git push -q origin main:feature && git fetch -q")
  publish(w, { number = 41, title = "Add the feature", branch = "feature", sha = t.sh(w.repo, "git rev-parse main") })
  t.write(w.gh .. "/mine", vim.json.encode({ listed("me/app", 41, "Add the feature") }))
end

function T.removing_the_reviewers_prompt_before_it_starts_stops_the_review()
  local w = world({ setup = "sleep 1" })
  made_elsewhere(w)
  reply(w, two)
  local first = begin_review(pick)
  local ws = workspace(first.workspace)
  local origin = ws.review.origin
  t.eq("preparing", ws.status)
  call("queue_set", { session = first.session, queue = {} })
  t.eq("over", ws.review.stage)
  t.match(vim.pesc(stopped), notices(origin))
  local second = begin_review(pick)
  t.eq(nil, second.running)
  t.ok(second.session ~= first.session)
  asked(origin, "next_mine")
  t.eq("not_started", session(first.session).agent)
end

function T.a_workspace_that_cannot_be_prepared_ends_the_review()
  local w = world()
  made_elsewhere(w)
  t.sh(w.repo, "git switch -q feature")
  reply(w, two)
  local first = begin_review(pick)
  local ws = workspace(first.workspace)
  t.wait(function() return ws.status == "failed" end)
  t.eq("over", ws.review.stage)
  t.match("Could not prepare the workspace.*" .. vim.pesc(stopped), notices(ws.review.origin))
  t.eq({}, session(first.session).queue)
  local entry = reviews().groups.mine[1]
  t.eq({}, { entry.stage, entry.session })
  t.sh(w.repo, "git switch -q main")
  local second = begin_review(again({ fresh = true }))
  t.ok(second.workspace ~= ws.id)
  asked(workspace(second.workspace).review.origin, "next_mine")
end

function T.removing_the_message_that_was_to_take_over_a_turn_stops_the_review()
  for _, step in ipairs({ "review", "fix" }) do
    local w = world()
    local ws, id, working
    if step == "review" then
      ws, id = own_workspace(w, 41, { provider = "codex", text = "ECHO" })
      reply(w, "SLOW")
      working = begin_review(pick).session
    else
      ws, id = reviewed(w, "SLOW")
      working = id
      answer(id, "Fix the findings")
    end
    t.wait(function() return t.read(w.fake .. "/slow-started") end)
    call("send", { session = working, text = "ECHO instead", steer = true })
    t.eq(1, #session(working).queue)
    call("queue_set", { session = working, queue = {} })
    t.ok(ws.review.stage ~= "over", "the turn is still running")
    idle(working)
    over(ws, id)
    t.eq("stopped", session(working).agent)
    t.match("Interrupted", notices(working))
    t.match(vim.pesc(stopped), notices(id))
    reply(w, two)
    local started = begin_review(pick)
    t.eq(nil, started.running)
    t.eq(nil, started.waiting)
    asked(id, "next_mine")
  end
end

function T.a_review_whose_session_does_nothing_counts_as_over()
  local w = world()
  local ws, id = reviewed(w)
  t.write(w.gh .. "/mine", vim.json.encode({ listed("me/app", 41, "Add the feature") }))
  reviews()
  for _, stage in ipairs({ "reviewing", "explaining", "fixing", "committing" }) do
    session(id).requests, ws.review.stage = {}, stage
    t.eq(nil, call("reviews").groups.mine[1].stage, stage)
    local started = begin_review(pick)
    t.eq(nil, started.running, stage)
    asked(id, "next_mine")
  end
end

function T.a_question_still_works_after_a_restart()
  local w = world()
  local ws, id = reviewed(w)
  daemon._reset()
  daemon.load()
  ws = workspace(ws.id)
  t.eq("asking", ws.review.stage)
  t.eq("next_mine", session(id).requests[1].own)
  t.eq({ session = id, workspace = ws.id, waiting = true }, begin_review(pick))
  answer(id, "Leave it")
  over(ws, id)
end

function T.a_question_that_waited_for_a_turn_is_asked_after_a_restart()
  local w = world()
  local ws, id = own_workspace(w, 41)
  call("send", { session = id, text = "HOLD" })
  reply(w, two)
  begin_review(again({ anyway = true }))
  t.wait(function() return #review_of(id) == 1 end)
  t.eq({}, session(id).requests)
  daemon._reset()
  daemon.load()
  t.eq("next_mine", session(id).requests[1].own)
  answer(id, "Leave it")
  over(workspace(ws.id), id)
end

function T.deleting_the_session_that_waits_for_the_review_ends_it()
  local w = world()
  local ws, id, reviewer = reviewing(w)
  call("session_delete", { session = id })
  t.eq("over", ws.review.stage)
  reply(w, two)
  idle(reviewer)
  vim.wait(200)
  t.eq("done", session(reviewer).agent)
  t.eq("over", ws.review.stage)
  t.eq(nil, posted(w))
  t.eq({}, review_of(reviewer))
end

function T.deleting_the_reviewer_stops_the_review()
  local w = world()
  local ws, id, reviewer = reviewing(w)
  call("session_delete", { session = reviewer })
  over(ws, id)
  t.match(vim.pesc(stopped), notices(id))
end

function T.closing_an_old_reviewer_leaves_the_review_alone()
  local w = world()
  local ws, id = reviewed(w)
  call("session_delete", { session = ws.review.reviewer })
  t.eq("asking", ws.review.stage)
  answer(id, "Explain the issues")
  asked(id, "after_explain")
end

function T.archiving_withdraws_the_question()
  local w = world()
  local ws, id = reviewed(w)
  call("archive", { workspace = ws.id })
  over(ws, id)
  t.eq("(not answered)", items(id, "question")[1].answer_text)
  t.wait(function() return not vim.uv.fs_stat(ws.dir) end)
end

function T.archiving_or_deleting_the_workspace_ends_a_running_review()
  for _, method in ipairs({ "archive", "delete" }) do
    local w = world()
    local ws, id = reviewing(w)
    call(method, { workspace = ws.id })
    reply(w, two)
    t.wait(function() return not vim.uv.fs_stat(ws.dir) end)
    vim.wait(200)
    t.eq(nil, posted(w))
    if method == "archive" then
      over(ws, id)
      t.eq({}, review_of(id))
    end
  end
end

function T.a_session_that_goes_away_while_the_review_is_posted_is_not_asked()
  for _, method in ipairs({ "archive", "session_delete" }) do
    local w = world()
    local ws, id = own_workspace(w, 41)
    t.write(w.gh .. "/hold", "1")
    reply(w, two)
    begin_review(pick)
    t.wait(function() return posted(w) end)
    t.eq("posting", ws.review.stage)
    t.eq({ session = id, workspace = ws.id, running = true }, begin_review(pick))
    call(method, { workspace = ws.id, session = id })
    os.remove(w.gh .. "/hold")
    if method == "archive" then
      t.wait(function() return #review_of(id) == 1 end, 5000, "it is on GitHub, so it is shown")
      t.eq("posted", review_of(id)[1].posted)
      t.wait(function() return not vim.uv.fs_stat(ws.dir) end)
    else
      vim.wait(300)
      t.eq(nil, session(id))
      t.eq(nil, vim.uv.fs_stat(vim.env.AVI_STATE_DIR .. "/transcripts/" .. id .. ".jsonl"))
    end
    t.eq("over", ws.review.stage)
  end
end

function T.an_answer_to_a_review_that_is_gone_changes_nothing()
  local w = world()
  local ws, id = reviewed(w)
  ws.review = nil
  answer(id, "Fix the findings")
  t.match("This review is already over", notices(id))
  t.eq("done", session(id).agent)
  t.eq("COMMIT", last_prompt(id))
end

-- Starting in the background ------------------------------------------------------------

local function outcome(params)
  local reply = daemon.call("review_outcome", { repo = params.repo, number = params.number })
  return reply.error and reply or reply.result
end
local function ended(params)
  local result
  t.wait(function()
    result = outcome(params)
    return not result.starting
  end, 10000, "the start did not end")
  return result
end
local function rev() return call("poll", {}).rev end

-- Hold what `gh` says about a pull request. Returns what lets it answer.
local function hold_github(w, number)
  local file = w.gh .. "/wait-" .. number
  t.write(file, "1")
  t.defer(function() os.remove(file) end)
  return function() os.remove(file) end
end

-- Hold every fetch. Returns what lets them go on, and what waits until `count`
-- of them (one) are held.
local function hold_remote(w)
  local ssh = t.sh(w.repo, "git config core.sshCommand")
  local before, held = t.read(ssh), t.tmp()
  t.write(held .. "/hold", "1")
  t.write(ssh, "#!/bin/sh\necho >> " .. held .. "/calls\nwhile [ -f " .. held .. "/hold ]; do sleep 0.05; done\n"
    .. before:gsub("^#![^\n]*\n", ""))
  local function release() os.remove(held .. "/hold") end
  t.defer(release)
  return release, function(count)
    t.wait(function() return #(t.read(held .. "/calls") or "") >= (count or 1) end, 5000, "no fetch began")
  end
end

local function reviewers()
  return vim.tbl_filter(function(each) return each.review_role == "reviewer" end, vim.tbl_values(daemon._state().sessions))
end
local function counts()
  return { vim.tbl_count(daemon._state().workspaces), vim.tbl_count(daemon._state().sessions) }
end

-- A workspace of someone else's pull request whose review is over.
local function reviewed_theirs(w)
  theirs(w)
  reply(w, two)
  local ws, id = start_theirs(w)
  asked(id, "post")
  answer(id, "Post none")
  asked(id, "next_theirs")
  answer(id, "Leave it")
  t.eq("ready", ws.status)
  return ws, id
end
local pick_theirs = { repo = "me/app", number = 50 }

function T.starting_a_review_holds_up_nothing()
  local w = world()
  local ws = own_workspace(w, 41)
  local release = hold_github(w, 41)
  local began = vim.uv.now()
  t.eq({ starting = true }, call("review_start", pick))
  t.wait(function() return gh_calls(w, "^pr view 41 ") == 1 end)
  t.ok(call("poll", {}).state)
  t.ok(call("reviews").groups)
  t.eq({ starting = true }, outcome(pick))
  t.eq({ starting = true }, outcome(pick), "asking does not end it")
  t.eq({ starting = true }, call("review_start", { repo = "Me/App", number = 41 }), "a second one begins nothing")
  t.eq(true, call("busy"), "the process is not replaced meanwhile")
  t.ok(vim.uv.now() - began < 2000)
  t.eq(nil, ws.review)
  local before = rev()
  release()
  t.wait(function() return ws.review end)
  t.ok(rev() > before)
  local reviewer = ws.review.reviewer
  t.eq({ session = reviewer, workspace = ws.id }, outcome(pick))
  t.eq({}, outcome(pick), "it is told once")
  t.eq(1, gh_calls(w, "^pr view 41 "))
  t.eq(1, #reviewers())
  t.eq({ session = reviewer, workspace = ws.id, running = true }, call("review_start", pick))
  t.eq({}, outcome(pick))
end

function T.the_outcome_of_a_start_that_failed_is_told_once_with_its_flags()
  local w = world()
  call("project_create", { directory = w.repo })
  publish(w, { repo = "me/other", number = 7, title = "Elsewhere", branch = "x", sha = "abc" })
  local elsewhere = { repo = "me/other", number = 7 }
  t.eq({}, outcome(elsewhere), "nothing was started")
  local release, before = hold_github(w, 7), rev()
  call("review_start", elsewhere)
  release()
  -- As the list does: ask at each change of state, since other work changes it too.
  local told
  t.wait(function()
    local now = rev()
    if now == before then return false end
    before, told = now, outcome(elsewhere)
    return not told.starting
  end, 5000, "the UI is told that it ended")
  t.eq({ error = "avi has no project for me/other.", no_project = true }, told)
  t.eq({}, outcome(elsewhere))

  local ws = own_workspace(w, 41)
  track(w, ws, 41)
  call("archive", { workspace = ws.id })
  t.wait(function() return not vim.uv.fs_stat(ws.dir) end)
  call("review_start", pick)
  local refused = ended(pick)
  t.eq({ true, "The feature" }, { refused.archived, refused.name })
end

function T.a_new_start_forgets_how_the_last_one_ended()
  local w = world()
  local ws = own_workspace(w, 41)
  local details = t.read(w.gh .. "/pr-41")
  os.remove(w.gh .. "/pr-41")
  call("review_start", pick)
  t.wait(function() return not call("busy") end)
  t.write(w.gh .. "/pr-41", details)
  local release = hold_github(w, 41)
  t.eq({ starting = true }, call("review_start", pick))
  t.eq({ starting = true }, outcome(pick), "not the old failure")
  release()
  t.eq(ws.id, ended(pick).workspace)
end

function T.a_review_does_not_start_in_a_workspace_that_goes_away_meanwhile()
  for method, happened in pairs({ archive = "archived", delete = "deleted" }) do
    local w = world()
    local ws = reviewed_theirs(w)
    local known = #reviewers()
    local release, held = hold_remote(w)
    call("review_start", pick_theirs)
    held()
    call(method, { workspace = ws.id })
    release()
    t.eq({ error = "The workspace of this pull request was " .. happened .. " while the review was starting." }, ended(pick_theirs))
    t.eq(method == "archive" and { 1, 2 } or { 0, 0 }, counts())
    t.eq(method == "archive" and known or 0, #reviewers())
    t.eq("over", ws.review.stage)
    t.wait(function() return not vim.uv.fs_stat(ws.dir) end)
  end
end

function T.an_archived_workspace_that_is_deleted_while_it_is_brought_back_stays_gone()
  local w = world()
  local ws = own_workspace(w, 41)
  track(w, ws, 41)
  call("archive", { workspace = ws.id })
  t.wait(function() return pcall(t.sh, w.repo, "git branch -D " .. ws.branch) end)
  vim.wait(500)
  local release, held = hold_remote(w)
  call("review_start", again({ unarchive = true }))
  held()
  call("delete", { workspace = ws.id })
  release()
  t.eq({ error = "The workspace was deleted meanwhile." }, ended(pick))
  t.eq({ 0, 0 }, counts())
  vim.wait(200)
  t.eq(nil, vim.uv.fs_stat(ws.dir))
end

function T.a_chat_that_begins_to_work_meanwhile_keeps_its_commit()
  local w = world()
  local ws, id = reviewed_theirs(w)
  local old = head(ws)
  t.sh(w.repo, "git switch -q --detach refs/avi/pr/50 && echo more > feature.txt && git commit -qam more"
    .. " && git push -q origin HEAD:refs/pull/50/head && git switch -q main")
  local before = counts()
  local release, held = hold_remote(w)
  call("review_start", pick_theirs)
  held()
  call("send", { session = id, text = "HOLD" })
  release()
  t.match("still working, so avi cannot move it", ended(pick_theirs).error)
  t.eq(old, head(ws))
  t.eq({ detach = old }, ws.checkout)
  t.eq(before, counts())
  t.eq("over", ws.review.stage)

  -- With nothing to move to, it is asked about as ever.
  t.sh(w.repo, "git push -qf origin " .. old .. ":refs/pull/50/head")
  t.eq(true, review_start(pick_theirs).busy)
  t.eq(before, counts())
  t.write(w.fake .. "/release", "1")
  idle(id)
end

function T.a_chat_that_begins_to_work_right_before_the_checkout_keeps_its_commit()
  local w = world()
  local ws, id = reviewed_theirs(w)
  local old = head(ws)
  t.sh(w.repo, "git switch -q --detach refs/avi/pr/50 && echo more > feature.txt && git commit -qam more"
    .. " && git push -q origin HEAD:refs/pull/50/head && git switch -q main")
  local before = counts()
  -- Hold the last look at the workspace before the checkout.
  local git, util = require("avi.git"), require("avi.util")
  local is_dirty, holding, held = git.is_dirty, true, false
  t.defer(function() git.is_dirty, holding = is_dirty, false end)
  git.is_dirty = function(directory)
    -- The sidebar's refresh asks this too, at any time: hold only the start.
    if not debug.getinfo(2, "S").source:find("reviewflow%.lua$") then return is_dirty(directory) end
    local dirty = is_dirty(directory)
    held = true
    while holding do util.sleep(20) end
    return dirty
  end
  call("review_start", pick_theirs)
  t.wait(function() return held end, 5000, "the start did not get to the checkout")
  git.is_dirty = is_dirty
  call("send", { session = id, text = "HOLD" })
  t.eq("active", session(id).agent)
  holding = false
  t.match("still working, so avi cannot move it", ended(pick_theirs).error)
  t.eq(old, head(ws))
  t.eq({ detach = old }, ws.checkout)
  t.eq(before, counts())
  t.write(w.fake .. "/release", "1")
  idle(id)
end

function T.a_review_that_began_in_the_workspace_meanwhile_is_left_alone()
  local w = world()
  local ws = reviewed_theirs(w)
  local before = counts()
  local release, held = hold_remote(w)
  call("review_start", pick_theirs)
  held()
  local other = vim.tbl_extend("force", ws.review, { number = 51, stage = "asking", pending = "next_theirs" })
  ws.review = other
  release()
  t.eq({ error = "Another review began in this workspace while this one was starting." }, ended(pick_theirs))
  t.eq(other, ws.review)
  t.eq(before, counts())
end

function T.a_workspace_that_appears_meanwhile_is_not_doubled()
  local w = world()
  made_elsewhere(w)
  t.sh(w.repo, "git branch -q feature origin/feature")
  local release, held = hold_remote(w)
  call("review_start", pick)
  held()
  local mine = call("start", { directory = w.repo, checkout = { branch = "feature" }, name = "Mine" })
  release()
  t.eq({ error = "A workspace for this pull request appeared while the review was starting. Pick it again." }, ended(pick))
  t.eq({ 1, 1 }, counts())
  t.wait(function() return workspace(mine.workspace).status == "ready" end)
end

function T.a_project_that_is_deleted_meanwhile_gets_no_workspace()
  local w = world()
  theirs(w)
  local release, held = hold_remote(w)
  call("review_start", pick_theirs)
  held()
  call("project_delete", { project = vim.tbl_keys(daemon._state().projects)[1] })
  -- Another one gets its id.
  call("project_create", { directory = t.repo() })
  release()
  t.eq({ error = "The project of this pull request was deleted while the review was starting." }, ended(pick_theirs))
  t.eq({ 0, 0 }, counts())
end

function T.two_pull_requests_can_start_at_the_same_time()
  local w = world()
  local sha = theirs(w)
  t.sh(w.repo, "git push -q origin " .. sha .. ":refs/pull/51/head")
  publish(w, { number = 51, title = "Their other change", author = "jo", branch = "other", head_repo = "jo/app", sha = sha })
  -- Every name is picked from few, so that two at once would get the same.
  local names = require("avi.names")
  local animals = names.animals
  names.animals = { "bat", "crow" }
  t.defer(function() names.animals = animals end)
  reply(w, two)
  local release, held = hold_remote(w)
  local other = { repo = "me/app", number = 51 }
  t.eq({ starting = true }, call("review_start", pick_theirs))
  t.eq({ starting = true }, call("review_start", other))
  held(2)
  release()
  local first, second = ended(pick_theirs), ended(other)
  t.ok(first.workspace ~= second.workspace)
  t.eq({ 2, 4 }, counts())
  for number, started in pairs({ [50] = first, [51] = second }) do
    local ws = workspace(started.workspace)
    t.eq({ number, started.session, number }, { ws.review.number, ws.review.reviewer, ws.review_pr.number })
    asked(ws.review.origin, "post")
  end
end

return T
