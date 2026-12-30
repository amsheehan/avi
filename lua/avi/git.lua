-- Git helpers. Every function blocks on the main thread and yields inside
-- util.async, so the daemon can call them without stalling.
local util = require("avi.util")
local M = {}

local empty_tree = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"
local env = { GIT_TERMINAL_PROMPT = "0", GIT_ASKPASS = "echo", SSH_ASKPASS = "echo", GIT_OPTIONAL_LOCKS = "0" }
M.env = env -- for git commands run elsewhere: they must not ask anything on avi's screen

-- A worktree that holds someone else's code has a file of its name plus this
-- beside it, out of reach of that code. It is a file because the background
-- process, the UI and a cloud machine's bridge each run git.
local untrusted_suffix = ".avi-untrusted"

-- From here on no git command of avi's runs a hook in this worktree.
function M.distrust(directory) return util.write_file(directory .. untrusted_suffix, "") end
function M.trust(directory) os.remove(directory .. untrusted_suffix) end

-- The environment for a program that runs git in `directory`. With a relative
-- core.hooksPath hooks come from the checkout, so in someone else's they are off.
local function environment(directory, variables)
  local path = directory and util.realpath(directory)
  while path and not vim.uv.fs_stat(path .. untrusted_suffix) do
    local parent = vim.fs.dirname(path)
    path = parent ~= path and parent or nil
  end
  if not path then return variables end
  local count = tonumber(vim.env.GIT_CONFIG_COUNT) or 0
  return vim.tbl_extend("force", variables, {
    GIT_CONFIG_COUNT = tostring(count + 1),
    ["GIT_CONFIG_KEY_" .. count] = "core.hooksPath", ["GIT_CONFIG_VALUE_" .. count] = "/dev/null",
  })
end

function M.run(directory, args, options)
  local argv = { "git", "-C", directory }
  vim.list_extend(argv, args)
  options = options or {}
  return util.exec(argv, { env = environment(directory, env), timeout = options.timeout or 60000, stdin = options.stdin })
end

local function out(directory, args)
  local result = M.run(directory, args)
  if result.ok then return vim.trim(result.stdout) end
end

-- Short, readable version of a git failure.
function M.error(result)
  local text = vim.trim(result.stderr ~= "" and result.stderr or result.stdout)
  if text:find("Authentication failed") or text:find("could not read Username") then
    return "Git authentication failed. Run `gh auth login` or check your credentials."
  elseif text:find("index.lock") then
    return "Another git process is running in this repository (index.lock)."
  end
  if text == "" then text = "git exited with status " .. tostring(result.code) end
  return #text > 800 and text:sub(-800) or text
end

function M.repository(directory)
  if vim.fn.executable("git") ~= 1 or vim.fn.isdirectory(directory) ~= 1 then return nil end
  return out(directory, { "rev-parse", "--show-toplevel" })
end

-- The main checkout that owns this directory, even from inside a worktree.
function M.main_repository(directory)
  local common = out(directory, { "rev-parse", "--path-format=absolute", "--git-common-dir" })
  if not common then return nil end
  if vim.fs.basename(common) == ".git" then return vim.fs.dirname(common) end
  return M.repository(directory)
end

function M.common_dir(directory)
  return out(directory, { "rev-parse", "--path-format=absolute", "--git-common-dir" })
end

function M.current_branch(directory)
  local branch = out(directory, { "branch", "--show-current" })
  if branch ~= "" then return branch end
end

function M.head(directory)
  return out(directory, { "rev-parse", "--verify", "--quiet", "HEAD" })
end

local function exists(directory, ref)
  return M.run(directory, { "rev-parse", "--verify", "--quiet", ref .. "^{commit}" }).ok
end
M.ref_exists = exists

function M.has_remote(directory)
  return M.run(directory, { "remote", "get-url", "origin" }).ok
end

-- "owner/name" when origin is a repository on github.com.
function M.github_repo(directory)
  local url = out(directory, { "remote", "get-url", "origin" })
  if not url then return nil end
  local path = url:match("^https://github%.com/(.+)$") or url:match("^git@github%.com:(.+)$")
    or url:match("^ssh://git@github%.com/(.+)$")
  return path and path:gsub("%.git$", ""):match("^[^/]+/[^/]+$")
end

function M.default_branch(repository)
  local head = out(repository, { "symbolic-ref", "--short", "refs/remotes/origin/HEAD" })
  if head and head ~= "" then return (head:gsub("^origin/", "")) end
  for _, name in ipairs({ "main", "master" }) do
    if exists(repository, name) then return name end
  end
  return M.current_branch(repository)
end

-- Newest version of a base branch: origin/X, X, origin/default, default, HEAD.
function M.resolve_base(repository, branch)
  local default = M.default_branch(repository)
  local candidates = {}
  for _, name in ipairs({ branch or false, default or false }) do
    if name then
      table.insert(candidates, { "origin/" .. name, name })
      table.insert(candidates, { name, name })
    end
  end
  for _, candidate in ipairs(candidates) do
    if exists(repository, candidate[1]) then
      local name = candidate[2]
      -- A local branch that already contains origin's commits is the newer one.
      if candidate[1] == "origin/" .. name and exists(repository, name)
          and out(repository, { "rev-parse", name }) ~= out(repository, { "rev-parse", candidate[1] })
          and M.run(repository, { "merge-base", "--is-ancestor", candidate[1], name }).ok then
        return name, name
      end
      return candidate[1], name
    end
  end
  if exists(repository, "HEAD") then return "HEAD", M.current_branch(repository) end
  return nil
end

function M.branches(repository)
  local result = out(repository, { "branch", "-a", "--format=%(refname:short)" }) or ""
  local seen, list = {}, {}
  for _, name in ipairs(vim.split(result, "\n", { trimempty = true })) do
    name = name:gsub("^origin/", "")
    if name ~= "HEAD" and name ~= "origin" and not seen[name] then
      seen[name] = true
      list[#list + 1] = name
    end
  end
  return list
end

function M.files(directory)
  local result = M.run(directory, { "ls-files", "--cached", "--others", "--exclude-standard", "-z" })
  return vim.split(result.stdout, "\0", { trimempty = true })
end

local function zsplit(text)
  return vim.split(text, "\0", { plain = true, trimempty = true })
end

function M.is_dirty(directory)
  local result = M.run(directory, { "status", "--porcelain", "--untracked-files=normal" })
  -- An unreadable status counts as dirty so nothing is ever discarded by mistake.
  return not result.ok or result.stdout ~= ""
end

-- The commit that a comparison against `base` starts from.
function M.compare_ref(directory, base)
  if base then
    local merge_base = out(directory, { "merge-base", "HEAD", base })
    if merge_base and merge_base ~= "" then return merge_base end
  end
  return M.head(directory) and "HEAD" or empty_tree
end

-- Files that differ between the working tree and `base` (nil: uncommitted
-- only). Each entry is { path, status, added, deleted, untracked, binary }.
function M.changes(directory, base)
  local ref = M.compare_ref(directory, base)
  local files, by_path = {}, {}
  local status = zsplit(M.run(directory, { "diff", "--name-status", "-z", "-M", ref }).stdout)
  local index = 1
  while index <= #status do
    local code = status[index]:sub(1, 1)
    local entry = { status = code, added = 0, deleted = 0 }
    if code == "R" or code == "C" then
      entry.from, entry.path = status[index + 1], status[index + 2]
      index = index + 3
    else
      entry.path = status[index + 1]
      index = index + 2
    end
    if entry.path then
      files[#files + 1] = entry
      by_path[entry.path] = entry
    end
  end
  local numstat = zsplit(M.run(directory, { "diff", "--numstat", "-z", "-M", ref }).stdout)
  index = 1
  while index <= #numstat do
    local added, deleted, path = numstat[index]:match("^(%S+)\t(%S+)\t(.*)$")
    if path == "" then
      path = numstat[index + 2]
      index = index + 2
    end
    index = index + 1
    local entry = path and by_path[path]
    if entry then
      entry.binary = added == "-"
      entry.added, entry.deleted = tonumber(added) or 0, tonumber(deleted) or 0
    end
  end
  for _, path in ipairs(zsplit(M.run(directory, { "ls-files", "--others", "--exclude-standard", "-z" }).stdout)) do
    local entry = { path = path, status = "A", untracked = true, added = 0, deleted = 0 }
    local stat = vim.uv.fs_stat(directory .. "/" .. path)
    if stat and stat.size < 1024 * 1024 then
      local data = util.read_file(directory .. "/" .. path) or ""
      if data:find("%z") then
        entry.binary = true
      else
        local _, count = data:gsub("\n", "")
        entry.added = count + ((data ~= "" and data:sub(-1) ~= "\n") and 1 or 0)
      end
    end
    files[#files + 1] = entry
  end
  table.sort(files, function(a, b) return a.path < b.path end)
  return files
end

-- Pathspec that matches exactly this path, even if it contains * ? or [.
local function literal(path)
  return ":(literal)" .. path
end

-- The user's git config must not change the format the changes view parses.
local diff_command = {
  "-c", "core.quotePath=false", "diff", "--no-color", "--no-ext-diff", "--src-prefix=a/", "--dst-prefix=b/",
}

-- Unified diff for the same comparison as M.changes, untracked files included.
-- `from` is the old name of a renamed `path`; without it the file looks new.
function M.diff(directory, base, path, from)
  local ref = M.compare_ref(directory, base)
  local args = vim.list_extend(vim.list_extend({}, diff_command), { "-M", ref })
  if path then vim.list_extend(args, { "--", literal(path), from and literal(from) }) end
  local parts = { M.run(directory, args).stdout }
  local untracked = M.run(directory, vim.list_extend({ "ls-files", "--others", "--exclude-standard", "-z" },
    path and { "--", literal(path) } or {}))
  for position, file in ipairs(zsplit(untracked.stdout)) do
    if position > 100 then break end
    local command = vim.list_extend(vim.list_extend({}, diff_command), { "--no-index", "--", "/dev/null", file })
    -- --no-index names the old side /dev/null; show the usual a/<file> instead.
    local text = M.run(directory, command).stdout:gsub("^diff %-%-git a/dev/null b/", "diff --git a/" .. file:gsub("%%", "%%%%") .. " b/")
    parts[#parts + 1] = text
  end
  return table.concat(parts)
end

local function counts(directory, range)
  local result = out(directory, { "rev-list", "--left-right", "--count", range })
  local left, right = (result or ""):match("^(%d+)%s+(%d+)$")
  if left then return tonumber(left), tonumber(right) end
end

-- One-glance state for the sidebar.
function M.summary(directory, base)
  local summary = { branch = M.current_branch(directory), files = 0, added = 0, deleted = 0 }
  for _, file in ipairs(M.changes(directory, base)) do
    summary.files = summary.files + 1
    summary.added = summary.added + file.added
    summary.deleted = summary.deleted + file.deleted
  end
  summary.dirty = M.is_dirty(directory)
  if base and exists(directory, base) then
    summary.ahead, summary.behind = counts(directory, "HEAD..." .. base)
  end
  local upstream = summary.branch and exists(directory, "origin/" .. summary.branch) and ("origin/" .. summary.branch)
  if upstream then
    summary.unpushed = counts(directory, "HEAD..." .. upstream)
    summary.pushed = true
  end
  return summary
end

function M.commit_all(directory, message)
  local added = M.run(directory, { "add", "-A" })
  if not added.ok then return false, M.error(added) end
  local result = M.run(directory, { "commit", "-m", message })
  if not result.ok then return false, M.error(result) end
  return true
end

-- Discard uncommitted changes to one file. `from` is the old name when the
-- change is a rename.
function M.revert_file(directory, path, untracked, from)
  local result
  if untracked then
    result = M.run(directory, { "clean", "-f", "--", literal(path) })
  elseif M.run(directory, { "cat-file", "-e", "HEAD:" .. path }).ok then
    result = M.run(directory, { "checkout", "HEAD", "--", literal(path) })
  else
    result = M.run(directory, { "rm", "-f", "--quiet", "--", literal(path) })
  end
  if not result.ok then return false, M.error(result) end
  if from then
    result = M.run(directory, { "checkout", "HEAD", "--", literal(from) })
    if not result.ok then return false, M.error(result) end
  end
  return true
end

function M.push(directory)
  local result = M.run(directory, { "push", "-u", "origin", "HEAD" }, { timeout = 600000 })
  if not result.ok then return false, M.error(result) end
  return true
end

-- util.exec reports a command that ran out of time with this code.
local function timed_out(result) return result.code == 124 end

local function fetch(repository, args)
  local result = M.run(repository, vim.list_extend({ "fetch" }, args), { timeout = 120000 })
  if timed_out(result) then return false, "Fetching from the remote did not finish in time. Try again.", true end
  if not result.ok then return false, M.error(result) end
  return true
end

-- Fetch all of origin, or only `refspec`. On failure returns false, why, and
-- whether that is because it did not finish in time.
function M.fetch(repository, refspec)
  return fetch(repository, refspec and { "origin", refspec } or { "--prune", "origin" })
end

local function checks(rollup)
  if type(rollup) ~= "table" or #rollup == 0 then return nil end
  local pending = false
  for _, check in ipairs(rollup) do
    local state = check.conclusion ~= "" and check.conclusion or check.state or check.status
    state = type(state) == "string" and state:upper() or ""
    if state == "FAILURE" or state == "ERROR" or state == "TIMED_OUT" or state == "CANCELLED"
        or state == "STARTUP_FAILURE" or state == "ACTION_REQUIRED" then
      return "failing"
    elseif state ~= "SUCCESS" and state ~= "NEUTRAL" and state ~= "SKIPPED" then
      pending = true
    end
  end
  return pending and "pending" or "passing"
end

-- Why gh was refused, when signing in again would help. Other failures, such
-- as having no pull request or a remote that is not on GitHub, are nil.
local function sign_in_problem(result)
  if result.stderr:find("SAML enforcement", 1, true) then return "GitHub SSO approval needed" end
  -- gh exits with 4 when it has no credentials at all.
  if result.code == 4 or result.stderr:find("HTTP 401", 1, true) then return "GitHub sign-in needed" end
end

local function gh(args, options)
  options = options or {}
  return util.exec(vim.list_extend({ "gh" }, args), {
    cwd = options.cwd, stdin = options.stdin, timeout = options.timeout or 30000,
    env = environment(options.cwd, { GH_PROMPT_DISABLED = "1", GIT_TERMINAL_PROMPT = "0" }),
  })
end

local function gh_message(result)
  local text = vim.trim(result.stderr ~= "" and result.stderr or result.stdout)
  if text == "" then text = "gh exited with status " .. tostring(result.code) end
  return #text > 800 and text:sub(-800) or text
end

local function decode(text)
  local ok, value = pcall(vim.json.decode, text, { luanil = { object = true, array = true } })
  if ok and type(value) == "table" then return value end
end

-- Why gh did not do what it only had to look up.
local function gh_problem(result)
  if timed_out(result) then return "GitHub did not answer. Try again." end
  return sign_in_problem(result) or gh_message(result)
end

-- The decoded reply of a gh command that prints JSON, or nil and why not.
local function gh_json(args, options)
  if vim.fn.executable("gh") ~= 1 then return nil, "gh is not installed" end
  local result = gh(args, options)
  if not result.ok then return nil, gh_problem(result) end
  local value = decode(result.stdout)
  if not value then return nil, "gh sent a reply that could not be read." end
  return value
end

-- The pull request for the checked-out branch, or nil and any sign-in problem.
-- A checkout with no branch cannot say which one it holds, so `number` does.
function M.pull_request(directory, number)
  if vim.fn.executable("gh") ~= 1 then return nil end
  local args = { "pr", "view", "--json", "url,state,number,title,reviewDecision,statusCheckRollup,headRefName" }
  if number and not M.current_branch(directory) then table.insert(args, 3, tostring(number)) end
  local result = gh(args, { cwd = directory, timeout = 15000 })
  if not result.ok then return nil, sign_in_problem(result) end
  local pr = decode(result.stdout)
  if not pr or not pr.url then return nil end
  return {
    url = pr.url, number = pr.number, title = pr.title, branch = pr.headRefName,
    state = (pr.state or "OPEN"):lower(),
    review = pr.reviewDecision and pr.reviewDecision ~= "" and pr.reviewDecision:lower() or nil,
    checks = checks(pr.statusCheckRollup),
  }
end

local login

function M.github_login(timeout)
  if login then return login end
  if vim.fn.executable("gh") ~= 1 then return nil, "gh is not installed" end
  local result = gh({ "api", "user", "--jq", ".login" }, { timeout = timeout })
  if not result.ok then return nil, gh_problem(result) end
  login = vim.trim(result.stdout)
  return login
end

-- Epoch seconds of GitHub's UTC timestamps. strptime() reads them as local
-- time on glibc, so they are counted from the fields, with years that start in
-- March so that the leap day comes last.
local function epoch(timestamp)
  local year, month, day, hour, minute, second = timestamp:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)T(%d%d):(%d%d):(%d%d)Z$")
  if not year then return nil end
  month = tonumber(month)
  if month <= 2 then year = year - 1 end
  local days = year * 365 + math.floor(year / 4) - math.floor(year / 100) + math.floor(year / 400)
    + math.floor((153 * ((month + 9) % 12) + 2) / 5) + day - 1 - 719468
  return days * 86400 + hour * 3600 + minute * 60 + second
end

local function search(qualifier)
  local found, problem = gh_json({
    "search", "prs", "--state", "open", "--limit", "50",
    "--json", "number,title,url,repository,author,isDraft,updatedAt", qualifier,
  })
  if not found then return nil, problem end
  return vim.tbl_map(function(pr)
    return {
      repo = pr.repository.nameWithOwner, number = pr.number, title = pr.title, url = pr.url,
      author = pr.author and pr.author.login, draft = pr.isDraft,
      updated_at = epoch(pr.updatedAt),
    }
  end, found)
end

-- Checked with gh 2.96.0 on 2026-12-28: these qualifiers are accepted. By
-- GitHub's search documentation review-requested:@me also matches requests to
-- the user's teams and user-review-requested:@me only direct ones, so the
-- difference is the team group. No open or past team request was there to
-- observe it on.
function M.review_list()
  local mine, problem = search("author:@me")
  if not mine then return nil, problem end
  local review, review_problem = search("user-review-requested:@me")
  if not review then return nil, review_problem end
  local requested, requested_problem = search("review-requested:@me")
  if not requested then return nil, requested_problem end
  local direct = {}
  for _, pr in ipairs(review) do direct[pr.url] = true end
  local team = vim.tbl_filter(function(pr) return not direct[pr.url] end, requested)
  return { mine = mine, review = review, team = team }
end

function M.pull_request_details(repo, number, timeout)
  local pr, problem = gh_json({
    "pr", "view", tostring(number), "--repo", repo, "--json",
    "number,title,body,url,author,baseRefName,headRefName,headRepository,headRepositoryOwner,headRefOid,isDraft",
  }, { timeout = timeout })
  if not pr then return nil, problem end
  -- Both are null when the fork was deleted.
  local owner, head = pr.headRepositoryOwner, pr.headRepository
  return {
    repo = repo, number = pr.number, title = pr.title, body = pr.body, url = pr.url,
    author = pr.author and pr.author.login, base = pr.baseRefName, branch = pr.headRefName,
    head_repo = owner and head and (owner.login .. "/" .. head.name) or nil,
    head_sha = pr.headRefOid, draft = pr.isDraft,
  }
end

-- A private ref, so that no branch is created for someone else's code.
function M.fetch_pull_request(repository, number)
  local ref = "refs/avi/pr/" .. number
  local ok, problem = fetch(repository, { "origin", "+pull/" .. number .. "/head:" .. ref })
  if not ok then return nil, problem end
  return out(repository, { "rev-parse", ref })
end

-- A COMMENT review removes the user's review request: "Requested reviewers are
-- no longer listed in the search results after they review a pull request"
-- (GitHub's search documentation; the REST page for creating a review does not
-- say). Seen on cli/cli on 2026-12-28: requested users who had only commented
-- were no longer requested.
-- On failure returns nil, why, and whether GitHub refused what the review says
-- (HTTP 422). After any other failure it may have taken the review all the same.
function M.post_review(repo, number, review)
  if vim.fn.executable("gh") ~= 1 then return nil, "gh is not installed" end
  local comments = vim.tbl_map(function(comment)
    return { path = comment.path, line = comment.line, side = "RIGHT", body = comment.body }
  end, review.comments)
  local result = gh({ "api", "repos/" .. repo .. "/pulls/" .. number .. "/reviews", "--method", "POST", "--input", "-" }, {
    stdin = vim.json.encode({ event = "COMMENT", commit_id = review.commit, body = review.body, comments = comments }),
  })
  if not result.ok then return nil, gh_message(result), result.stderr:find("(HTTP 422)", 1, true) ~= nil end
  local reply = decode(result.stdout)
  if not reply or not reply.html_url then return nil, "gh sent a reply that could not be read." end
  return reply.html_url
end

-- In a folder on a cloud machine, the same function runs over there.
for name, run in pairs(M) do
  if type(run) == "function" and name ~= "error" then
    M[name] = function(directory, ...)
      if type(directory) == "string" and vim.startswith(directory, "cloud://") then return require("avi.remote").git(name, directory, ...) end
      return run(directory, ...)
    end
  end
end

return M
