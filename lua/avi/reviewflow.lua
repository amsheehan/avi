-- A code review from start to end: the list to pick from, the reviewer's chat,
-- what is posted to GitHub, and the questions the originating session gets.
-- Where a review stands is kept on its workspace, as `workspace.review`.
-- daemon.lua owns the sessions and calls in here when a turn ends or a session
-- goes away; what this file needs of it is `host`.
local git = require("avi.git")
local util = require("avi.util")
local M = {}

local list_seconds = 60

local host
local list -- what GitHub said last

function M.setup(given)
  host = given
  -- `known` holds the details of pull requests that the searches leave out.
  list = { groups = { mine = {}, review = {}, team = {} }, repositories = {}, known = {}, loading = false }
end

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
