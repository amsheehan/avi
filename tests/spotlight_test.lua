local t = require("helpers")
local git = require("avi.git")
local spotlight = require("avi.spotlight")
local worktree = require("avi.worktree")
local T = {}

local function fixture()
  local repo = t.repo({ ["app.txt"] = "v1\n" })
  local tree = assert(worktree.create({ repository = repo, slug = "otter" }))
  t.write(tree.path .. "/app.txt", "v2\n")
  t.sh(tree.path, "git commit -qam v2")
  return repo, tree.path
end

function T.start_follow_and_restore()
  local repo, tree = fixture()
  local record = assert(spotlight.start(repo, tree))
  t.eq("v2\n", t.read(repo .. "/app.txt"))
  t.eq(nil, git.current_branch(repo))
  t.eq("main", record.original_branch)
  t.eq("unchanged", spotlight.sync(repo, tree, record))
  t.write(tree .. "/app.txt", "v3\n")
  t.eq("unchanged", spotlight.sync(repo, tree, record), "uncommitted work is not mirrored")
  t.sh(tree, "git commit -qam v3")
  t.eq("synced", spotlight.sync(repo, tree, record))
  t.eq("v3\n", t.read(repo .. "/app.txt"))
  t.ok(spotlight.stop(repo, record))
  t.eq("main", git.current_branch(repo))
  t.eq("v1\n", t.read(repo .. "/app.txt"))
end

function T.refuses_a_dirty_main_checkout_and_leaves_it_alone()
  local repo, tree = fixture()
  t.write(repo .. "/app.txt", "my edits\n")
  local record, err = spotlight.start(repo, tree)
  t.eq(nil, record)
  t.match("uncommitted changes", err)
  t.eq("my edits\n", t.read(repo .. "/app.txt"))
  t.eq("main", git.current_branch(repo))
end

function T.untracked_files_do_not_block_but_are_never_overwritten()
  local repo, tree = fixture()
  t.write(repo .. "/scratch.txt", "mine\n")
  local record = assert(spotlight.start(repo, tree))
  t.eq("mine\n", t.read(repo .. "/scratch.txt"))
  spotlight.stop(repo, record)
  -- The workspace adds a file with the same name: git refuses, nothing is lost.
  t.write(tree .. "/scratch.txt", "theirs\n")
  t.sh(tree, "git add -A && git commit -qm scratch")
  local again, err = spotlight.start(repo, tree)
  t.eq(nil, again)
  t.ok(err ~= "")
  t.eq("mine\n", t.read(repo .. "/scratch.txt"))
  t.eq("main", git.current_branch(repo))
end

function T.edits_made_while_spotlighted_pause_following_and_block_restore()
  local repo, tree = fixture()
  local record = assert(spotlight.start(repo, tree))
  t.write(repo .. "/app.txt", "tweak\n")
  t.write(tree .. "/app.txt", "v3\n")
  t.sh(tree, "git commit -qam v3")
  local result, err = spotlight.sync(repo, tree, record)
  t.eq(nil, result)
  t.match("uncommitted changes", err)
  local ok, why = spotlight.stop(repo, record)
  t.eq(false, ok)
  t.match("uncommitted changes", why)
  t.eq("tweak\n", t.read(repo .. "/app.txt"))
end

function T.moving_the_main_checkout_yourself_ends_the_spotlight()
  local repo, tree = fixture()
  local record = assert(spotlight.start(repo, tree))
  t.sh(repo, "git switch -q main")
  local result, err = spotlight.sync(repo, tree, record)
  t.eq(nil, result)
  t.match("moved the main checkout", err)
  t.ok(spotlight.stop(repo, record))
  t.eq("main", git.current_branch(repo), "stop does not move a checkout the user already moved")
end

function T.restore_detaches_when_the_original_branch_moved()
  local repo, tree = fixture()
  local record = assert(spotlight.start(repo, tree))
  local original = record.original_commit
  -- main advances elsewhere (for example a fetch + fast-forward in another worktree).
  t.sh(tree, "git branch -f main HEAD")
  t.ok(spotlight.stop(repo, record))
  t.eq(nil, git.current_branch(repo))
  t.eq(original, git.head(repo))
end

function T.switching_spotlight_between_workspaces_keeps_the_way_home()
  local repo, tree = fixture()
  local other = assert(worktree.create({ repository = repo, slug = "lynx" }))
  t.write(other.path .. "/app.txt", "lynx\n")
  t.sh(other.path, "git commit -qam lynx")
  local record = assert(spotlight.start(repo, tree))
  record = assert(spotlight.start(repo, other.path, record))
  t.eq("lynx\n", t.read(repo .. "/app.txt"))
  t.ok(spotlight.stop(repo, record))
  t.eq("main", git.current_branch(repo))
end

-- Regression tests from review ---------------------------------------------------

function T.ignored_files_in_the_main_checkout_are_never_overwritten()
  local repo = t.repo({ [".gitignore"] = "local.json\n" })
  t.write(repo .. "/local.json", "my secrets\n")
  local tree = assert(worktree.create({ repository = repo, slug = "otter" }))
  t.write(tree.path .. "/local.json", "agent default\n")
  t.sh(tree.path, "git add -f local.json && git commit -qm 'track local.json'")
  local record, err = spotlight.start(repo, tree.path)
  t.eq(nil, record)
  t.ok(err ~= "")
  t.eq("my secrets\n", t.read(repo .. "/local.json"))
  t.eq("main", git.current_branch(repo))
end

function T.a_commit_made_on_the_spotlighted_checkout_is_not_called_a_restore()
  local repo, tree = fixture()
  local record = assert(spotlight.start(repo, tree))
  t.write(repo .. "/app.txt", "fix\n")
  t.sh(repo, "git commit -qam 'fix made while spotlighted'")
  local ok, why = spotlight.stop(repo, record)
  t.eq(false, ok)
  t.match("detached", why)
  -- Once the user puts the commit on a branch, there is nothing left to undo.
  t.sh(repo, "git switch -q -c my-fix")
  t.ok(spotlight.stop(repo, record))
  t.eq("my-fix", git.current_branch(repo))
end

function T.spotlight_needs_a_main_checkout_with_commits()
  local repo = t.tmp()
  t.sh(repo, "git init -q -b main && git config user.email t@example.com && git config user.name T")
  local tree = assert(worktree.create({ repository = repo, slug = "otter" }))
  t.write(tree.path .. "/app.txt", "v1\n")
  t.sh(tree.path, "git add -A && git commit -qm v1")
  local record, err = spotlight.start(repo, tree.path)
  t.eq(nil, record)
  t.match("no commits", err)
  t.eq("main", git.current_branch(repo))
end

function T.local_edits_can_be_stashed_carried_or_discarded()
  local repo, tree = fixture()
  t.write(repo .. "/README.md", "my edits\n")
  local record, err, dirty = spotlight.start(repo, tree)
  t.eq(nil, record)
  t.eq(true, dirty, "the caller is told local edits are the reason")
  t.match("uncommitted", err)
  -- Carry: the edits come along, still uncommitted.
  record = assert(spotlight.start(repo, tree, nil, "carry"))
  t.eq("v2\n", t.read(repo .. "/app.txt"))
  t.eq("my edits\n", t.read(repo .. "/README.md"))
  t.eq("", t.sh(repo, "git stash list"))
  -- Stash: restored to main, the edits are in the stash.
  local ok, why, blocked = spotlight.stop(repo, record)
  t.eq(false, ok)
  t.eq(true, blocked)
  t.ok(spotlight.stop(repo, record, "stash"))
  t.eq("main", git.current_branch(repo))
  t.eq("hello\n", t.read(repo .. "/README.md"))
  t.match("avi spotlight", t.sh(repo, "git stash list"))
  -- Discard.
  t.write(repo .. "/README.md", "throwaway\n")
  record = assert(spotlight.start(repo, tree, nil, "discard"))
  t.eq("hello\n", t.read(repo .. "/README.md"))
  t.eq("v2\n", t.read(repo .. "/app.txt"))
  t.eq(1, #vim.split(t.sh(repo, "git stash list"), "\n"), "nothing more was stashed")
end

function T.carried_edits_that_conflict_stay_in_the_stash()
  local repo, tree = fixture()
  t.write(repo .. "/app.txt", "mine\n")
  local record, note = spotlight.start(repo, tree, nil, "carry")
  t.ok(record)
  t.match("stay in the stash", note)
  t.eq("v2\n", t.read(repo .. "/app.txt"), "the checkout is left clean at the workspace's commit")
  t.eq("", t.sh(repo, "git status --porcelain --untracked-files=no"))
  t.sh(repo, "git switch -q main && git stash pop -q")
  t.eq("mine\n", t.read(repo .. "/app.txt"), "the edits are intact in the stash")
end

function T.a_failed_switch_puts_stashed_edits_back()
  local repo, tree = fixture()
  t.write(tree .. "/scratch.txt", "theirs\n")
  t.sh(tree, "git add -A && git commit -qm scratch")
  t.write(repo .. "/scratch.txt", "mine\n")
  t.write(repo .. "/README.md", "my edits\n")
  local record = spotlight.start(repo, tree, nil, "stash")
  t.eq(nil, record)
  t.eq("my edits\n", t.read(repo .. "/README.md"))
  t.eq("", t.sh(repo, "git stash list"))
end

return T
