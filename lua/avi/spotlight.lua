-- Spotlight: show a workspace's committed work in the repository's main
-- checkout, so the dev server you already run there picks it up. The main
-- checkout is detached at the workspace's commit and follows new commits; it
-- is never touched while it has local edits, unless the user says what to do
-- with them (`resolve`: "stash", "carry" or "discard"), and stopping restores it.
local git = require("avi.git")
local M = {}

local busy_markers = { "rebase-merge", "rebase-apply", "MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "BISECT_LOG" }

-- Why the checkout cannot be switched now; also true when the reason is local
-- edits, which `resolve` takes care of.
local function blocked(repository, resolve)
  local git_dir = git.run(repository, { "rev-parse", "--absolute-git-dir" })
  if not git_dir.ok then return "Not a git repository." end
  for _, marker in ipairs(busy_markers) do
    if vim.uv.fs_stat(vim.trim(git_dir.stdout) .. "/" .. marker) then
      return "The main checkout is in the middle of a rebase, merge or bisect."
    end
  end
  local status = git.run(repository, { "status", "--porcelain", "--untracked-files=no" })
  if not status.ok or (status.stdout ~= "" and not resolve) then
    return "The main checkout has uncommitted changes to tracked files. Commit or stash them first.", status.ok
  end
end

-- git treats ignored files as expendable when switching; the user's are not.
local function switch_to(repository, target, discard)
  local args = { "switch", "--no-overwrite-ignore" }
  if discard then args[#args + 1] = "--discard-changes" end
  local result = git.run(repository, vim.list_extend(args, target), { timeout = 600000 })
  if not result.ok then return false, git.error(result) end
  return true
end

-- Switch the checkout, doing with its local edits what the user chose.
-- Returns true and perhaps a note for the user, or false and the error.
local function move(repository, target, resolve)
  local status = git.run(repository, { "status", "--porcelain", "--untracked-files=no" })
  if not resolve or status.stdout == "" then return switch_to(repository, target) end
  if resolve == "discard" then return switch_to(repository, target, true) end
  local stashed = git.run(repository, { "stash", "push", "--message", "avi spotlight" })
  if not stashed.ok then return false, git.error(stashed) end
  local ok, err = switch_to(repository, target)
  if not ok then
    git.run(repository, { "stash", "pop", "--index" })
    return false, err
  end
  if resolve == "carry" and not git.run(repository, { "stash", "pop" }).ok then
    -- A failed pop keeps the stash; clear away what it half applied.
    git.run(repository, { "reset", "--hard" })
    return true, "Your changes did not apply on top of this commit, so they stay in the stash (git stash list)."
  end
  return true
end

local function detach(repository, commit, resolve)
  return move(repository, { "--detach", commit }, resolve)
end

-- Point the main checkout at the worktree's commit. `record` carries the
-- place to return to when another workspace is already spotlighted. Returns
-- the record and perhaps a note; or nil, why, and whether local edits are why.
function M.start(repository, worktree, record, resolve)
  local reason, dirty = blocked(repository, resolve)
  if reason then return nil, reason, dirty end
  local target = git.head(worktree)
  if not target then return nil, "The workspace has no commits yet." end
  if not git.head(repository) then return nil, "The main checkout has no commits to return to." end
  record = record or { original_branch = git.current_branch(repository), original_commit = git.head(repository) }
  local ok, note = detach(repository, target, resolve)
  if not ok then return nil, note end
  record.synced_commit = target
  return record, note
end

-- Follow new commits. Returns "synced" or "unchanged", or nil and why
-- following had to stop.
function M.sync(repository, worktree, record)
  if git.current_branch(repository) or git.head(repository) ~= record.synced_commit then
    return nil, "You moved the main checkout, so Spotlight stopped following."
  end
  local target = git.head(worktree)
  if not target or target == record.synced_commit then return "unchanged" end
  local reason = blocked(repository)
  if reason then return nil, reason end
  local ok, err = detach(repository, target)
  if not ok then return nil, err end
  record.synced_commit = target
  return "synced"
end

-- Put the main checkout back where it was. Returns true and perhaps a note;
-- or false, why, and whether local edits are why.
function M.stop(repository, record, resolve)
  local head = git.head(repository)
  if not head then return false, "Could not read the state of the main checkout." end
  if git.current_branch(repository) then
    return true -- the user already switched to a branch: nothing of ours left to undo
  end
  if head ~= record.synced_commit then
    return false, "The main checkout is detached at a commit Spotlight did not put there. If you committed on it, "
      .. "save the work with `git switch -c <branch>`, then turn Spotlight off again."
  end
  local reason, dirty = blocked(repository, resolve)
  if reason then return false, reason, dirty end
  local branch = record.original_branch
  if branch and git.run(repository, { "rev-parse", "--verify", "--quiet", "refs/heads/" .. branch }).ok
      and vim.trim(git.run(repository, { "rev-parse", "refs/heads/" .. branch }).stdout) == record.original_commit then
    return move(repository, { branch }, resolve)
  end
  return detach(repository, record.original_commit, resolve)
end

return M
