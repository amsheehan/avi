-- Git helpers. Every function blocks on the main thread and yields inside
-- util.async, so the daemon can call them without stalling.
local util = require("avi.util")
local M = {}

local empty_tree = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"
local env = { GIT_TERMINAL_PROMPT = "0", GIT_ASKPASS = "echo", SSH_ASKPASS = "echo", GIT_OPTIONAL_LOCKS = "0" }
M.env = env -- for git commands run elsewhere: they must not ask anything on avi's screen

function M.run(directory, args, options)
  local argv = { "git", "-C", directory }
  vim.list_extend(argv, args)
  options = options or {}
  return util.exec(argv, { env = env, timeout = options.timeout or 60000, stdin = options.stdin })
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

function M.fetch(repository)
  local result = M.run(repository, { "fetch", "--prune", "origin" }, { timeout = 120000 })
  if not result.ok then return false, M.error(result) end
  return true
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

-- The pull request for the checked-out branch, or nil and any sign-in problem.
function M.pull_request(directory)
  if vim.fn.executable("gh") ~= 1 then return nil end
  local result = util.exec({
    "gh", "pr", "view", "--json", "url,state,number,title,reviewDecision,statusCheckRollup,headRefName",
  }, { cwd = directory, env = { GH_PROMPT_DISABLED = "1", GIT_TERMINAL_PROMPT = "0" }, timeout = 15000 })
  if not result.ok then return nil, sign_in_problem(result) end
  local ok, pr = pcall(vim.json.decode, result.stdout, { luanil = { object = true, array = true } })
  if not ok or type(pr) ~= "table" or not pr.url then return nil end
  return {
    url = pr.url, number = pr.number, title = pr.title, branch = pr.headRefName,
    state = (pr.state or "OPEN"):lower(),
    review = pr.reviewDecision and pr.reviewDecision ~= "" and pr.reviewDecision:lower() or nil,
    checks = checks(pr.statusCheckRollup),
  }
end

-- In a folder on a cloud machine, the same function runs over there.
for name, run in pairs(M) do
  if type(run) == "function" and name ~= "error" then
    M[name] = function(directory, ...)
      if vim.startswith(directory or "", "cloud://") then return require("avi.remote").git(name, directory, ...) end
      return run(directory, ...)
    end
  end
end

return M
