-- A code review from start to end: the list to pick from, the reviewer's chat,
-- what is posted to GitHub, and the questions the originating session gets.
-- Where a review stands is kept on its workspace, as `workspace.review`.
-- daemon.lua owns the sessions and calls in here when a turn ends or a session
-- goes away; what this file needs of it is `host`.
local common = require("avi.provider.common")
local config = require("avi.config")
local git = require("avi.git")
local reviews = require("avi.review")
local util = require("avi.util")
local worktree = require("avi.worktree")
local M = {}

local list_seconds = 60
local github_timeout = 15000 -- for each question to GitHub while a review starts

local host
local list -- what GitHub said last
local starts -- "owner/name#number" -> the start of its review: { running } or { ok, result }, until that is told

local function fail(message, flags) error(vim.tbl_extend("force", { avi = message }, flags or {}), 0) end

-- GitHub does not tell upper case from lower case in the names of repositories.
local function same(a, b) return a ~= nil and b ~= nil and a:lower() == b:lower() end

-- Finding the project and the workspace -------------------------------------------

local function repositories()
  local found = {}
  for _, project in ipairs(vim.tbl_values(host.state().projects)) do found[project.id] = git.github_repo(project.dir) end
  return found
end

-- The projects a pull request can be reviewed in: those whose origin it is in
-- or, for the user's own, those whose origin its branch is in (their fork).
-- One that has its branch comes first, then the oldest.
local function projects_for(pr, mine, repos)
  local found = {}
  for id, repo in pairs(repos) do
    if host.state().projects[id] and (same(repo, pr.repo) or mine and same(repo, pr.head_repo)) then
      found[#found + 1] = { id = id, repo = repo, number = tonumber(id:match("%d+$")) or 0, has_branch = same(repo, pr.head_repo) }
    end
  end
  table.sort(found, function(a, b)
    if a.has_branch ~= b.has_branch then return a.has_branch end
    return a.number < b.number
  end)
  return found
end

local function matches(workspace, pr, repo)
  if workspace.review_pr then
    -- Made for this pull request alone. Once archived, the next review gets a new one.
    return not workspace.archived_at and same(workspace.review_pr.repo, pr.repo) and workspace.review_pr.number == pr.number
  end
  if workspace.pr and workspace.pr.url == pr.url then return true end
  -- The name alone would let a stranger's fork reach one of the user's sessions.
  local branch = workspace.branch or (workspace.checkout or {}).branch
  return pr.branch ~= nil and branch == pr.branch and same(repo, pr.head_repo)
end

local function workspace_for(pr, projects)
  local repos, found = {}, nil
  for _, project in ipairs(projects) do repos[project.id] = project.repo end
  for _, workspace in pairs(host.state().workspaces) do
    local repo = repos[workspace.project or ""]
    if repo and not workspace.chat and matches(workspace, pr, repo) then
      local better = not found
      if found and (found.archived_at == nil) ~= (workspace.archived_at == nil) then
        better = workspace.archived_at == nil
      elseif found then
        better = workspace.created_at > found.created_at
      end
      if better then found = workspace end
    end
  end
  return found
end

-- The chat that made the pull request, or else the oldest one.
local function origin_of(workspace)
  local oldest
  for _, session in ipairs(host.sessions_of(workspace.id)) do
    if session.kind == "chat" and not session.review_role then
      if session.id == workspace.pr_session then return session end
      oldest = oldest or session
    end
  end
  return oldest
end

-- A workspace has a pull request it did not have before: remember which chat
-- made it, the one whose turn is running or else the one that ended last.
function M.pull_request_appeared(workspace, pr)
  if workspace.pr_session_for == pr.url then return end -- known before, as from before an archive
  local latest = -1
  for _, session in ipairs(host.sessions_of(workspace.id)) do
    local time = session.agent == "active" and math.huge or session.last_message_at or 0
    if session.kind == "chat" and not session.review_role and time >= latest then
      latest, workspace.pr_session, workspace.pr_session_for = time, session.id, pr.url
    end
  end
end

-- Rounds -------------------------------------------------------------------------------

local agents = { "claude", "codex", "gemini" }
-- avi can keep only these from loading the configuration of someone else's code.
local untrusted_agents = { "claude", "codex" }

local function installed(provider) return vim.fn.executable(common.command(provider)) == 1 end

local function installed_agent(untrusted, except)
  return vim.iter(untrusted and untrusted_agents or agents):find(function(provider)
    return provider ~= except and installed(provider)
  end)
end

-- The configured model belongs to the configured agent; another one uses its own default.
local function agent(repository, provider)
  if provider == config.load(repository).provider then return { provider = provider } end
  return { provider = provider, model = "", effort = "" }
end

local function start_round(workspace, origin, pr, round, previous)
  local params = agent(workspace.repository, installed_agent(workspace.untrusted, origin.provider) or origin.provider)
  params.mode = "ask"
  params.name = "Review #" .. pr.number .. (round > 1 and ", round " .. round or "")
  local reviewer = host.new_session(workspace, params)
  reviewer.review_role = "reviewer"
  if not pr.mine then
    -- It reads what a stranger wrote, also in a workspace of the user's own.
    reviewer.never_auto = true
    if reviewer.permission == "auto" then reviewer.permission = "edits" end
  end
  workspace.review = {
    repo = pr.repo, number = pr.number, title = pr.title, url = pr.url, base = pr.base, body = pr.body, mine = pr.mine,
    head_sha = pr.head_sha, round = round, origin = origin.id, reviewer = reviewer.id, stage = "reviewing",
    previous = previous, fixes = pr.fixes,
  }
  host.enqueue(reviewer, { text = reviews.reviewer_prompt({ pr = workspace.review, round = round, previous = previous }) })
  return reviewer
end

-- The steps ----------------------------------------------------------------------------

local function origin_session(review) return host.state().sessions[review.origin] end

local function tell(review, text, level)
  host.notice(review.origin, text, level)
  origin_session(review).unread = true
end

local function finish(review)
  review.stage, review.pending = "over", nil
  host.touch()
end

-- A step ended without doing what it was for.
local function stop(review)
  finish(review)
  local reviewer = host.state().sessions[review.reviewer]
  -- Its prompt may still wait for a workspace that was being prepared.
  if reviewer and reviewer.agent == "not_started" then reviewer.queue = {} end
  if origin_session(review) then
    tell(review, "The review stopped. Pick the pull request again to start over.")
  end
end

-- Show the review in the originating session, or what has become of it since.
local function show(review, posted, url)
  local item = reviews.item(review, review.round, review.result, posted, url)
  item.id = review.item
  review.item = host.emit(review.origin, item).id
  origin_session(review).unread = true
  host.touch()
end

-- A turn in the originating session would withdraw the question, so while one
-- runs or waits there the question is `pending` until the session is idle.
local function ask(workspace, review, step)
  local origin = origin_session(review)
  review.stage, review.pending = "asking", step
  if origin.agent ~= "active" and #origin.queue == 0 then
    review.pending = nil
    host.ask(origin, step, reviews.question(step, review.result), { workspace = workspace.id, reviewer = review.reviewer })
  end
  host.touch()
end

-- Whether the review is at a step that a session works on, while that session
-- does nothing and has nothing to do: no turn will end and take it further.
local function stalled(review)
  local worker = ({ reviewing = "reviewer", explaining = "origin", fixing = "origin", committing = "origin" })[review.stage]
  local session = worker and host.state().sessions[review[worker]]
  return worker ~= nil and not (session and (session.agent == "active" or #session.queue > 0))
end

-- The review of a workspace, unless it is over. It is also over when nothing is
-- left to answer, as after a message that was sent instead of an answer.
local function current(workspace)
  local review = workspace.review
  if not review or review.stage == "over" or workspace.archived_at or stalled(review) then return nil end
  if review.stage ~= "asking" or review.pending then return review end
  for _, request in ipairs((origin_session(review) or {}).requests or {}) do
    if request.own and request.data and request.data.reviewer == review.reviewer then return review end
  end
end

local function current_for(repo, number)
  for _, workspace in pairs(host.state().workspaces) do
    local review = current(workspace)
    if review and same(review.repo, repo) and review.number == number then return workspace, review end
  end
end

-- A fix needs a branch of the user's own to push to.
local function can_fix(workspace, review) return review.mine and not workspace.untrusted end

-- The question that comes once it is settled what is on GitHub.
local function ask_next(workspace, review)
  ask(workspace, review, can_fix(workspace, review) and "next_mine" or "next_theirs")
end

-- Post the findings, or `only` those with these ids.
local function post(workspace, review, only)
  local origin = origin_session(review)
  review.stage = "posting"
  host.touch()
  util.async(function()
    local function send(inline)
      local message = reviews.github(review.result, { inline = inline, only = only })
      message.commit = review.head_sha
      local url, problem, unprocessable = git.post_review(review.repo, review.number, message)
      return url, problem, unprocessable and #message.comments > 0
    end
    local url, problem, misplaced = send(true)
    -- GitHub refuses a review whole for one comment on a line it cannot place,
    -- so the second attempt has no comments. No other failure gets one: the
    -- review may be on GitHub already.
    if misplaced then url, problem = send(false) end
    if origin_session(review) ~= origin then return end -- deleted meanwhile
    show(review, url and "posted" or "failed", url)
    if not url then tell(review, "The review could not be posted to GitHub: " .. problem, "error") end
    if review.stage == "posting" then ask_next(workspace, review) end
  end)
end

-- The agent's last message of the turn that just ended.
local function last_reply(session)
  local items = host.transcript(session.id).items
  for index = #items, 1, -1 do
    local item = items[index]
    if item.type == "user" then break end
    if item.type == "assistant" and not item.parent then return item.text end
  end
  return ""
end

local function reviewed(workspace, review, reviewer)
  local reply = last_reply(reviewer)
  local result = reviews.parse(reply)
  if not result and not review.asked_again then
    review.asked_again = true
    return host.enqueue(reviewer, { text = reviews.format_prompt() })
  end
  if not result and vim.trim(reply) == "" then return stop(review) end
  review.result = result or reviews.fallback(reply)
  if #review.result.findings == 0 then
    show(review, "none")
    tell(review, "The review found nothing.")
    -- After a fix there is still something to commit.
    if review.round > 1 then ask(workspace, review, "after_fix") else finish(review) end
  elseif review.round > 1 then
    -- It judged fixes that are not on GitHub yet, so it stays here.
    show(review, "session")
    ask_next(workspace, review)
  elseif review.mine then
    post(workspace, review)
  else
    show(review, "held")
    ask(workspace, review, "post")
  end
end

-- Have the originating session do something about the findings.
local function work(review, stage, message)
  review.stage = stage
  host.touch()
  host.enqueue(origin_session(review), message)
end

-- Remember what this round found as fixed, numbered on from the rounds before.
local function add_fixes(review)
  review.fixes = review.fixes or {}
  for _, finding in ipairs(review.result.findings) do
    table.insert(review.fixes, vim.tbl_extend("force", finding, { id = #review.fixes + 1 }))
  end
end

-- The findings that were fixed last. A round that found nothing has none of its own.
local function fixed(review) return #review.result.findings > 0 and review.result or review.previous end

-- What each answer to "What next?" and its like leads to.
local choices = {
  ["Explain the issues"] = function(_, review)
    work(review, "explaining", { text = reviews.explain_prompt(review.result) })
  end,
  ["Fix the findings"] = function(_, review)
    add_fixes(review)
    work(review, "fixing", { text = reviews.fix_prompt(review.result), mode = "code" })
  end,
  ["Review again"] = function(workspace, review)
    start_round(workspace, origin_session(review), review, review.round + 1, fixed(review))
  end,
  ["Commit and push"] = function(_, review)
    work(review, "committing", { text = reviews.commit_prompt({ findings = review.fixes }) })
  end,
  ["Leave it"] = function(_, review) finish(review) end,
}

local function offered(step, result, answer)
  return vim.iter(reviews.question(step, result).options):any(function(option) return option.label == answer end)
end

local function answered(step, session, answer, data)
  local workspace = host.state().workspaces[data.workspace]
  local review = workspace and workspace.review
  if not review or review.reviewer ~= data.reviewer or review.stage ~= "asking" then
    return host.notice(session.id, "This review is already over. Pick the pull request again to start over.")
  end
  if step == "post" or step == "choose" then
    if step == "post" and answer == "Post all" then return post(workspace, review) end
    if step == "post" and answer == "Choose which" then return ask(workspace, review, "choose") end
    local only = step == "choose" and reviews.chosen(answer or "", review.result) or {}
    if #only > 0 then return post(workspace, review, only) end
    -- "Post none", or anything that is not clearly a choice of what to post.
    show(review, "none")
    return ask_next(workspace, review)
  end
  if offered(step, review.result, answer) then return choices[answer](workspace, review) end
  -- Words of the user's own are a message to the agent, which ends the review
  -- as any other message does while a question waits.
  finish(review)
  if vim.trim(answer or "") ~= "" then host.enqueue(session, { text = answer }) end
end

-- A turn ended, and no message took it over.
function M.turn_done(session, status)
  local workspace = host.state().workspaces[session.workspace]
  local review = workspace and workspace.review
  if not review then return end
  local stage = review.stage
  if session.id == review.reviewer and stage == "reviewing" then
    if status ~= "done" then
      stop(review)
    elseif #session.queue == 0 then -- else the user has more to say to the reviewer
      reviewed(workspace, review, session)
    end
  elseif session.id == review.origin then
    if stage == "asking" and review.pending then
      ask(workspace, review, review.pending)
    elseif stage == "explaining" or stage == "fixing" or stage == "committing" then
      if status ~= "done" then
        stop(review)
      elseif stage == "fixing" then
        ask(workspace, review, "after_fix")
      elseif stage == "explaining" and can_fix(workspace, review) then
        ask(workspace, review, "after_explain")
      else
        finish(review)
      end
    end
  end
end

-- Whether a turn that starts in this session now must leave its work
-- uncommitted: from the start of a fix until the review is over, save for the
-- turn that is to commit it.
function M.holds_commits(session)
  local review = (host.state().workspaces[session.workspace] or {}).review
  if not review or session.id ~= review.origin then return false end
  local stage = review.stage
  if stage == "over" or stage == "committing" then return false end
  -- A turn that starts while a question waits is a message instead of an answer, which ends the review.
  if stage == "asking" and not review.pending then return false end
  -- Only a fix leads to another round.
  return review.round > 1 or stage == "fixing" or review.pending == "after_fix"
end

-- Messages were taken out of a queue in this workspace.
function M.queue_changed(workspace)
  if workspace.review and stalled(workspace.review) then stop(workspace.review) end
end

function M.preparation_failed(workspace)
  if workspace.review and workspace.review.stage ~= "over" then stop(workspace.review) end
end

-- A chat was deleted.
function M.session_gone(session)
  local review = host.state().workspaces[session.workspace].review
  if not review or review.stage == "over" then return end
  if session.id == review.origin then
    finish(review)
  elseif session.id == review.reviewer and review.stage == "reviewing" then
    stop(review)
  end
end

function M.archived(workspace)
  if workspace.review then finish(workspace.review) end
end

-- The background process started again. Turns ended with the one before, while
-- questions that were asked still wait.
function M.load()
  for _, workspace in pairs(host.state().workspaces) do
    local review = workspace.review
    if review and review.pending then
      ask(workspace, review, review.pending)
    elseif review and review.stage ~= "asking" and review.stage ~= "over" then
      if review.stage == "posting" then
        show(review, "failed")
        tell(review, "avi restarted while this review was being posted, so it may already be on GitHub. "
          .. "Check the pull request before you review it again.", "error")
      end
      stop(review)
    end
  end
end

-- Starting a review --------------------------------------------------------------------

-- A start runs in a coroutine, and other calls run whenever it waits for gh or
-- git. So whatever it found before a wait is looked at again after it, and its
-- last step, which makes the workspace, the sessions and the review, runs in
-- here: outside the coroutine, where git blocks (it only reads the repository
-- on disk then) and nothing else runs until that step is done.
local function at_once(step)
  local co = coroutine.running()
  local ok, result
  vim.schedule(function()
    ok, result = pcall(step)
    util.resume(co)
  end)
  coroutine.yield()
  if not ok then error(result, 0) end
  return result
end

local function working(workspace)
  for _, session in ipairs(host.sessions_of(workspace.id)) do
    if session.kind == "chat" and session.agent == "active" then return true end
  end
  return false
end

-- Fail if the workspace that was found has gone away since. `archived`: it was
-- in the archive when it was found.
local function check_kept(workspace, archived)
  local happened = host.state().workspaces[workspace.id] ~= workspace and "deleted"
    or not archived and workspace.archived_at and "archived"
  if happened then fail("The workspace of this pull request was " .. happened .. " while the review was starting.") end
end

-- The user's own checkout has to be on the pull request's branch.
local function check_branch(workspace, pr)
  if not workspace.repository or workspace.managed then return end
  local branch = git.current_branch(workspace.dir)
  if branch ~= pr.branch then
    fail("Your checkout is on " .. (branch or "no branch") .. ". Switch it to " .. pr.branch .. " first.",
      { wrong_branch = true })
  end
end

-- Fail unless a review can start in this workspace as it is now.
local function check_usable(workspace, pr, params)
  check_branch(workspace, pr) -- first, for it may wait
  check_kept(workspace)
  if workspace.status == "failed" then
    fail("The workspace of this pull request could not be prepared: " .. (workspace.error or "") .. "\nRetry it from the sidebar.")
  end
  if working(workspace) and not params.anyway then
    fail("A session in this workspace is still working.", { busy = true })
  end
end

-- The user's own pull request, made without avi: its branch, so that a fix can be pushed.
local function own_checkout(directory, pr)
  if worktree.find_branch(directory, pr.branch) == "local" then
    -- Brings a local branch that is merely behind up to what is on GitHub. git
    -- refuses when it has commits of its own or is checked out somewhere.
    local ref = "refs/heads/" .. pr.branch
    local _, problem, unfinished = git.fetch(directory, ref .. ":" .. ref)
    if unfinished then fail(problem) end
  end
  return { checkout = { branch = pr.branch } }
end

-- Anyone else's, or a branch that is not in the project's repository: detached
-- at the pull request's commit, in a workspace that runs none of its code.
local function untrusted_checkout(directory, pr)
  local sha, problem = git.fetch_pull_request(directory, pr.number)
  if not sha then fail(problem) end
  pr.head_sha = sha
  local configured = config.load(directory).provider
  local able = vim.tbl_contains(untrusted_agents, configured) and installed(configured)
  return vim.tbl_extend("force", agent(directory, able and configured or installed_agent(true)), {
    checkout = { detach = sha }, untrusted = true, review_pr = { repo = pr.repo, number = pr.number },
  })
end

-- Fail unless this workspace can be brought to another commit as it is now.
local function check_movable(workspace)
  check_kept(workspace)
  if workspace.status ~= "ready" then fail("The workspace is still being prepared.") end
  if working(workspace) then
    fail("A session in this workspace is still working, so avi cannot move it to the pull request's newest commit yet.")
  end
end

-- Bring the workspace of an earlier review to the pull request's newest commit.
local function move(workspace, pr)
  if workspace.status ~= "ready" then fail("The workspace is still being prepared.") end
  local sha, problem = git.fetch_pull_request(workspace.repository, pr.number)
  if not sha then fail(problem) end
  check_kept(workspace)
  -- The reviewer compares with the base branch, which may have moved too.
  local _, fetch_problem, unfinished = git.fetch(workspace.repository)
  if unfinished then fail(fetch_problem) end
  check_kept(workspace)
  pr.head_sha = sha
  local head = git.head(workspace.dir)
  if head == sha then return end
  check_movable(workspace)
  local dirty = git.is_dirty(workspace.dir)
  check_movable(workspace)
  if head ~= workspace.checkout.detach or dirty then
    fail("The workspace " .. workspace.name .. " has changes of its own, so avi cannot move it to the pull request's "
      .. "newest commit. Archive it and pick the pull request again.")
  end
  local moved = git.run(workspace.dir, { "checkout", "--quiet", "--detach", sha })
  check_kept(workspace)
  if not moved.ok then fail(git.error(moved)) end
  workspace.checkout.detach = sha
  host.touch()
end

-- Make the workspace found for a pull request ready for a review, or say why it is not.
local function use(workspace, pr, params)
  if workspace.archived_at and not params.unarchive then
    local name = (origin_of(workspace) or workspace).name
    fail("This pull request's session \"" .. name .. "\" is archived.", { archived = true, name = name })
  end
  if workspace.archived_at then
    check_branch(workspace, pr)
    check_kept(workspace, true)
    host.unarchive({ workspace = workspace.id })
  end
  check_usable(workspace, pr, params)
  if workspace.review_pr then move(workspace, pr) end
end

local function begin(params)
  local pr, problem = git.pull_request_details(params.repo, params.number, github_timeout)
  if not pr then fail(problem) end
  local login, login_problem = git.github_login(github_timeout)
  if not login then fail(login_problem) end
  pr.mine = pr.author == login
  local repos = repositories()
  -- Nothing is awaited from here until the workspace is made ready.
  local projects = projects_for(pr, pr.mine, repos)
  if #projects == 0 then fail("avi has no project for " .. pr.repo .. ".", { no_project = true }) end
  local workspace = not params.fresh and workspace_for(pr, projects) or nil
  local untrusted = not (pr.mine and projects[1].has_branch)
  if workspace then untrusted = workspace.untrusted end
  if untrusted and not installed_agent(true) then
    fail("Only Claude and Codex can review someone else's code, and neither is installed.")
  end
  local project = host.state().projects[projects[1].id]
  local earlier, checkout = workspace and workspace.review, nil
  if workspace then
    use(workspace, pr, params)
  else
    checkout = (pr.mine and projects[1].has_branch and own_checkout or untrusted_checkout)(project.dir, pr)
  end
  return at_once(function()
    if current_for(pr.repo, pr.number) then fail("A review of this pull request began while this one was starting.") end
    if workspace then
      check_kept(workspace)
      if workspace.review ~= earlier and current(workspace) then
        fail("Another review began in this workspace while this one was starting.")
      end
      check_usable(workspace, pr, params)
    else
      -- Compared whole, for a new project can get the id of a deleted one.
      if host.state().projects[project.id] ~= project then
        fail("The project of this pull request was deleted while the review was starting.")
      end
      if not params.fresh and workspace_for(pr, projects) then
        fail("A workspace for this pull request appeared while the review was starting. Pick it again.")
      end
      checkout.project, checkout.name, checkout.base = project.id, "Review: " .. pr.title, pr.base
      workspace = host.state().workspaces[host.start(checkout).workspace]
    end
    local origin = origin_of(workspace) or host.new_session(workspace, { name = "Review: " .. pr.title })
    local reviewer = start_round(workspace, origin, pr, 1)
    return { session = reviewer.id, workspace = workspace.id }
  end)
end

local function start_key(params) return params.repo:lower() .. "#" .. params.number end

-- Start reviewing a pull request, or say where its review is. A start goes on
-- in the background, and M.outcome tells how it ended.
function M.start(params)
  local workspace, review = current_for(params.repo, params.number)
  if review then
    if review.pending then ask(workspace, review, review.pending) end
    local running = review.stage ~= "asking"
    return {
      workspace = workspace.id, session = review.stage == "reviewing" and review.reviewer or review.origin,
      running = running or nil, waiting = not running or nil,
    }
  end
  local key = start_key(params)
  if not (starts[key] and starts[key].running) then
    local this = { running = true }
    starts[key] = this
    util.async(function()
      this.ok, this.result = pcall(begin, params)
      this.running = nil
      host.touch()
    end)
  end
  return { starting = true }
end

-- How the start of a review ended, told once: the session to open, or the
-- failure. Nothing when none is known, as after a restart.
function M.outcome(params)
  local key = start_key(params)
  local start = starts[key]
  if not start then return {} end
  if start.running then return { starting = true } end
  starts[key] = nil
  if not start.ok then error(start.result, 0) end
  return start.result
end

function M.is_starting()
  return vim.iter(vim.tbl_values(starts)):any(function(start) return start.running == true end)
end

function M.setup(given)
  host, starts = given, {}
  -- `known` holds the details of pull requests that the searches leave out.
  list = { groups = { mine = {}, review = {}, team = {} }, repositories = {}, known = {}, loading = false }
  for _, step in ipairs({ "next_mine", "post", "choose", "next_theirs", "after_explain", "after_fix" }) do
    host.on_answer(step, function(...) answered(step, ...) end)
  end
end

-- The list ---------------------------------------------------------------------------

-- A search does not say which branch a pull request comes from. It is asked for
-- where it matters: the user's own that no workspace is known to have made.
local function add_branches(into, mine)
  for _, pr in ipairs(mine) do
    local ours = false
    for _, repo in pairs(into.repositories) do
      ours = ours or same(repo, pr.repo) or same(repo:match("^[^/]+"), pr.author)
    end
    if ours and not workspace_for(pr, projects_for(pr, true, into.repositories)) then
      into.known[pr.url] = into.known[pr.url] or git.pull_request_details(pr.repo, pr.number)
      local details = into.known[pr.url] or {}
      pr.branch, pr.head_repo = details.branch, details.head_repo
    end
  end
end

local function fetch(into)
  into.loading = true
  util.async(function()
    local ok, err = pcall(function()
      local groups, problem = git.review_list()
      into.problem = problem
      if not groups then return end
      into.repositories = repositories()
      into.groups = groups
      host.touch()
      add_branches(into, groups.mine)
    end)
    if not ok then into.problem = tostring(err) end
    -- Set after a failure too, or a list that is open would ask again and again.
    into.loading, into.fetched_at = false, os.time()
    host.touch()
  end)
end

local function described(pr, mine)
  local entry = vim.deepcopy(pr)
  local projects = projects_for(pr, mine, list.repositories)
  local workspace = workspace_for(pr, projects)
  entry.project = projects[1] and projects[1].id
  if workspace then
    entry.workspace, entry.archived = workspace.id, workspace.archived_at ~= nil
    entry.status = require("avi.ui.sidebar").workspace_status(workspace, host.sessions_of(workspace.id))
    entry.checks = workspace.pr and workspace.pr.checks
  end
  local place, review = current_for(pr.repo, pr.number)
  if review then
    entry.workspace, entry.stage = place.id, review.stage
    entry.session = review.stage == "reviewing" and review.reviewer or review.origin
  end
  return entry
end

-- Answers at once with what is known, and fetches in the background when that
-- is old.
function M.list(params)
  if not list.loading and (params.refresh or os.time() - (list.fetched_at or 0) >= list_seconds) then fetch(list) end
  local groups = {}
  for name, found in pairs(list.groups) do
    groups[name] = vim.tbl_map(function(pr) return described(pr, name == "mine") end, found)
  end
  return { loading = list.loading, fetched_at = list.fetched_at, problem = list.problem, groups = groups }
end

return M
