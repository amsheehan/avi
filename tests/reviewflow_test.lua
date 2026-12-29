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

-- What `gh` answers comes from files beside it: `mine`, `review` and `requested`
-- for the searches, `pr-<number>` for a pull request, `branch-<name>` for the
-- one of a checked-out branch. Every call is a line in `calls`; what was posted
-- is in `posted-<n>`, and refused with the text in `refuse-<n>` if there is one.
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
  "pr view "*" --repo "*) cat "$dir/pr-$3" ;;
  "pr view --json"*) cat "$dir/branch-$(git branch --show-current | tr / _)" ;;
  "api repos/"*/reviews*)
    n=$(($(ls "$dir" | grep -c '^posted-') + 1))
    cat > "$dir/posted-$n"
    if [ -f "$dir/refuse-$n" ]; then cat "$dir/refuse-$n" >&2; exit 1; fi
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

return T
