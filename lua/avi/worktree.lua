-- Managed worktrees: one per workspace, on its own branch. Functions block on
-- the main thread and yield inside util.async.
local git = require("avi.git")
local names = require("avi.names")
local util = require("avi.util")
local M = {}

local function base_dir()
  return vim.env.AVI_WORKTREES_DIR or (util.state_dir() .. "/worktrees")
end

function M.root(repository)
  return base_dir() .. "/" .. vim.fn.sha256(util.realpath(repository)):sub(1, 12)
end

-- Every managed worktree on disk, of all repositories, as { path, slug,
-- repository }. The repository is nil when git no longer knows the worktree.
function M.list()
  local list = {}
  for root in vim.fs.dir(base_dir()) do
    for slug, kind in vim.fs.dir(base_dir() .. "/" .. root) do
      if kind == "directory" and slug ~= ".trash" then
        local path = base_dir() .. "/" .. root .. "/" .. slug
        list[#list + 1] = { path = path, slug = slug, repository = git.main_repository(path) }
      end
    end
  end
  return list
end

function M.is_managed(repository, path)
  return vim.startswith(util.realpath(path), util.realpath(util.mkdir(M.root(repository))) .. "/")
end

-- Whether `path` is still a whole worktree of this repository, on `branch` or,
-- without one, detached at the commit `detach`.
function M.is_intact(repository, path, branch, detach)
  local toplevel = git.repository(path)
  if not toplevel or util.realpath(toplevel) ~= util.realpath(path) then return false end
  if git.common_dir(path) ~= git.common_dir(repository) then return false end
  if git.current_branch(path) ~= branch then return false end
  return branch ~= nil or git.head(path) == detach
end

-- Slugs already taken by a directory or an avi/* branch.
function M.used_slugs(repository)
  local used = {}
  for name in vim.fs.dir(M.root(repository)) do used[name] = true end
  local branches = git.run(repository, { "for-each-ref", "--format=%(refname:short)", "refs/heads/avi/" })
  for _, branch in ipairs(vim.split(branches.stdout, "\n", { trimempty = true })) do
    used[(branch:gsub("^avi/", ""):gsub("%-.*$", ""))] = true
    used[(branch:gsub("^avi/", ""))] = true
  end
  return used
end

function M.new_slug(repository, also_used)
  local used = M.used_slugs(repository)
  for name in pairs(also_used or {}) do used[name] = true end
  return names.pick(used)
end

-- Copy git-ignored files such as .env into a fresh worktree, which otherwise
-- starts without them. Patterns are git pathspecs.
function M.copy_ignored(repository, path, patterns)
  if not patterns or #patterns == 0 then return {} end
  local args = { "ls-files", "--others", "--ignored", "--exclude-standard", "-z", "--" }
  for _, pattern in ipairs(patterns) do
    table.insert(args, pattern)
    table.insert(args, "**/" .. pattern)
  end
  local matchers = {}
  for _, pattern in ipairs(patterns) do
    matchers[#matchers + 1] = { whole = pattern:find("/", 1, true) ~= nil, glob = vim.glob.to_lpeg(pattern) }
  end
  -- git's pathspecs also match everything under a directory called ".env";
  -- only copy files whose own name (or path, for patterns with a slash) matches.
  local function wanted(file)
    local name = vim.fs.basename(file)
    for _, matcher in ipairs(matchers) do
      if matcher.glob:match(matcher.whole and file or name) then return true end
    end
    return false
  end
  local copied = {}
  for _, file in ipairs(vim.split(git.run(repository, args).stdout, "\0", { trimempty = true })) do
    local source, target = repository .. "/" .. file, path .. "/" .. file
    local stat = vim.uv.fs_lstat(source)
    if stat and stat.type == "file" and wanted(file) and not file:find("node_modules/", 1, true)
        and not vim.uv.fs_stat(target) then
      util.mkdir(vim.fs.dirname(target))
      if vim.uv.fs_copyfile(source, target) then copied[#copied + 1] = file end
    end
  end
  return copied
end

-- Where an existing branch can be checked out from: "local", "origin" or nil.
function M.find_branch(repository, branch)
  if git.ref_exists(repository, "refs/heads/" .. branch) then return "local" end
  if git.ref_exists(repository, "refs/remotes/origin/" .. branch) then return "origin" end
end

-- Clear what a removal that was cut short, or a directory deleted by hand, left
-- behind: git still counts the path and the branch as taken.
local function forget_leftovers(repository, slug)
  local trash = M.root(repository) .. "/.trash"
  for name in vim.fs.dir(trash) do
    -- The number can read like 1.2e+14. Without the check, "crow" would match "crow-2-<number>".
    if vim.startswith(name, slug .. "-") and name:sub(#slug + 2):match("^[%d.e+]+$") then
      util.exec({ "rm", "-rf", trash .. "/" .. name })
    end
  end
  git.run(repository, { "worktree", "prune" })
end

-- Create a worktree for `slug` on branch avi/<slug>, started from the newest
-- version of the base branch; or on the existing `branch`, or detached at the
-- commit `detach`. `hooks = false` skips git hooks, now and in every later git
-- command of avi's there: the user's own post-checkout hook may well run
-- something from the code being checked out, as an install does.
-- Returns { path, branch, base, base_ref, warning, copied }.
function M.create(options)
  local repository = options.repository
  local warning
  if options.fetch ~= false and git.has_remote(repository) then
    local ok, err = git.fetch(repository)
    if not ok then warning = "Could not fetch origin, so the worktree starts from local refs. " .. err end
  end
  local base_ref, base = git.resolve_base(repository, options.base)
  local path = util.mkdir(M.root(repository)) .. "/" .. options.slug
  local branch = options.branch or (not options.detach and "avi/" .. options.slug) or nil
  if vim.uv.fs_stat(path) then return nil, "Worktree directory already exists: " .. path end
  local existing = options.branch or options.detach
  if not existing and git.run(repository, { "rev-parse", "--verify", "--quiet", "refs/heads/avi" }).ok then
    return nil, "This repository has a branch named `avi`, which blocks avi's own avi/<name> branches. Rename it first."
  end
  local args = options.hooks == false and { "-c", "core.hooksPath=/dev/null" } or {}
  vim.list_extend(args, { "worktree", "add" })
  if options.detach then
    vim.list_extend(args, { "--detach", path, options.detach })
  elseif options.branch then
    local place = M.find_branch(repository, branch)
    if not place then return nil, "The branch " .. branch .. " no longer exists." end
    vim.list_extend(args, place == "local" and { path, branch } or { "-b", branch, path, "origin/" .. branch })
  elseif not base_ref then
    vim.list_extend(args, { "--orphan", "-b", branch, path })
  else
    vim.list_extend(args, { "--no-track", "-b", branch, path, base_ref })
  end
  forget_leftovers(repository, options.slug)
  if options.hooks == false then
    local marked, why = git.distrust(path)
    if not marked then return nil, "Could not turn git hooks off for the worktree: " .. tostring(why) end
  else
    git.trust(path)
  end
  local result = git.run(repository, args, { timeout = 600000 })
  if not result.ok then return nil, git.error(result) end
  local copied = M.copy_ignored(repository, path, options.copy)
  return { path = path, branch = branch, base = base, base_ref = base_ref, warning = warning, copied = copied }
end

-- Rename the branch of a worktree, unless it has been pushed or the name is taken.
function M.rename_branch(directory, new_name)
  local current = git.current_branch(directory)
  if not current or current == new_name then return current end
  if not vim.startswith(current, "avi/") then return current end -- not a branch avi made
  if git.ref_exists(directory, "origin/" .. current) or git.ref_exists(directory, new_name) then return current end
  local result = git.run(directory, { "branch", "-m", current, new_name })
  return result.ok and new_name or current
end

-- Remove a managed worktree. The directory is moved aside first so the slow
-- delete never blocks, and the branch is deleted only when nothing unique is on it.
function M.remove(repository, path, options)
  options = options or {}
  if not M.is_managed(repository, path) then return false, "Not an avi-managed worktree: " .. path end
  if not vim.uv.fs_stat(path) then
    git.run(repository, { "worktree", "prune" })
    git.trust(path)
    return true
  end
  if not options.force and git.is_dirty(path) then
    return false, "The worktree has uncommitted changes."
  end
  local slug = vim.fs.basename(path)
  local branch = options.branch or git.current_branch(path)
  -- Only a branch avi created for this workspace is ever deleted.
  if branch and not (branch == "avi/" .. slug or vim.startswith(branch, "avi/" .. slug .. "-")) then branch = nil end
  if not git.current_branch(path) then
    -- Detached HEAD: keep any commits that no branch or tag holds.
    local head = git.head(path)
    if head and vim.trim(git.run(repository, { "for-each-ref", "--contains", head, "--count=1" }).stdout) == "" then
      git.run(repository, { "branch", "avi/" .. slug .. "-rescued-" .. head:sub(1, 7), head })
    end
  end
  local trash = util.mkdir(M.root(repository) .. "/.trash") .. "/" .. vim.fs.basename(path) .. "-" .. vim.uv.hrtime()
  local moved = git.run(repository, { "worktree", "move", "--force", path, trash })
  if not moved.ok then
    local removed = git.run(repository, { "worktree", "remove", "--force", path })
    if not removed.ok then return false, git.error(removed) end
  else
    local removed = git.run(repository, { "worktree", "remove", "--force", trash })
    if not removed.ok then util.exec({ "rm", "-rf", trash }, {}, function() end) end
  end
  git.run(repository, { "worktree", "prune" })
  if branch then
    -- Not `branch -d`: it only compares with the main checkout, which may be behind origin.
    local unique = git.run(repository, { "rev-list", "--count", "refs/heads/" .. branch, "--not", "HEAD", "--remotes" })
    if unique.ok and vim.trim(unique.stdout) == "0" then git.run(repository, { "branch", "-D", branch }) end
  end
  git.trust(path)
  return true
end

return M
