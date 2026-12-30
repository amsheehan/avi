local t = require("helpers")
local git = require("avi.git")
local worktree = require("avi.worktree")
local config = require("avi.config")
local names = require("avi.names")
local T = {}

function T.repository_and_main_repository()
  local repo = t.repo()
  t.sh(repo, "mkdir -p sub/dir")
  t.eq(repo, git.repository(repo .. "/sub/dir"))
  t.eq(nil, git.repository(t.tmp()))
  local tree = assert(worktree.create({ repository = repo, slug = "otter" }))
  t.eq(repo, git.main_repository(tree.path))
  t.eq(tree.path, git.repository(tree.path))
end

function T.changes_cover_committed_uncommitted_untracked_and_renames()
  local repo = t.repo({ ["a.txt"] = "one\ntwo\n", ["old.txt"] = "same\ncontent\nhere\n", ["gone.txt"] = "x\n" })
  local tree = assert(worktree.create({ repository = repo, slug = "fox" }))
  local dir = tree.path
  t.eq({}, git.changes(dir, "main"))
  t.write(dir .. "/a.txt", "one\ntwo\nthree\n")
  t.sh(dir, "git commit -qam more")
  t.write(dir .. "/a.txt", "one\ntwo\nthree\nfour\n")
  t.sh(dir, "git mv old.txt new.txt && git rm -q gone.txt")
  t.write(dir .. "/fresh file.txt", "1\n2\n3")
  local by = {}
  for _, file in ipairs(git.changes(dir, "main")) do by[file.path] = file end
  t.eq(2, by["a.txt"].added)
  t.eq("M", by["a.txt"].status)
  t.eq("R", by["new.txt"].status)
  t.eq("old.txt", by["new.txt"].from)
  t.eq("D", by["gone.txt"].status)
  t.eq(1, by["gone.txt"].deleted)
  t.eq(true, by["fresh file.txt"].untracked)
  t.eq(3, by["fresh file.txt"].added)
  -- Uncommitted only: the committed line is not counted.
  local uncommitted = {}
  for _, file in ipairs(git.changes(dir)) do uncommitted[file.path] = file end
  t.eq(1, uncommitted["a.txt"].added)
  local diff = git.diff(dir, "main")
  t.match("%+three", diff)
  t.match("%+four", diff)
  t.match("fresh file.txt", diff)
  local summary = git.summary(dir, "main")
  t.eq(4, summary.files)
  t.eq(true, summary.dirty)
  t.eq(1, summary.ahead)
  t.eq(0, summary.behind)
  t.eq("avi/fox", summary.branch)
end

function T.changes_in_a_repository_without_commits()
  local dir = t.tmp()
  t.sh(dir, "git init -q -b main")
  t.write(dir .. "/x.txt", "x\n")
  local files = git.changes(dir)
  t.eq(1, #files)
  t.eq("x.txt", files[1].path)
end

function T.commit_and_revert()
  local repo = t.repo({ ["a.txt"] = "one\n" })
  t.write(repo .. "/a.txt", "changed\n")
  t.write(repo .. "/new.txt", "new\n")
  t.ok(git.revert_file(repo, "a.txt", false))
  t.eq("one\n", t.read(repo .. "/a.txt"))
  t.ok(git.revert_file(repo, "new.txt", true))
  t.eq(nil, t.read(repo .. "/new.txt"))
  t.write(repo .. "/staged.txt", "s\n")
  t.sh(repo, "git add staged.txt")
  t.ok(git.revert_file(repo, "staged.txt", false))
  t.eq(nil, t.read(repo .. "/staged.txt"))
  t.eq(false, git.is_dirty(repo))
  t.write(repo .. "/b.txt", "b\n")
  t.ok(git.commit_all(repo, "add b"))
  t.eq("add b", t.sh(repo, "git log -1 --format=%s"))
  local ok, err = git.commit_all(repo, "nothing")
  t.eq(false, ok)
  t.ok(err ~= "")
end

function T.resolve_base_prefers_origin()
  local origin = t.repo()
  local clone = t.tmp() .. "/clone"
  t.sh(origin, "git clone -q . " .. clone)
  t.sh(clone, "git config user.email t@example.com && git config user.name T")
  t.eq("main", git.default_branch(clone))
  t.eq("origin/main", (git.resolve_base(clone)))
  t.sh(clone, "git branch feature")
  local ref, name = git.resolve_base(clone, "feature")
  t.eq("feature", ref)
  t.eq("feature", name)
  ref, name = git.resolve_base(clone, "missing")
  t.eq("origin/main", ref)
  t.eq("main", name)
end

function T.worktree_starts_from_fetched_base_and_copies_env()
  local origin = t.repo({ [".gitignore"] = ".env*\nnode_modules\n" })
  local clone = t.tmp() .. "/clone"
  t.sh(origin, "git clone -q . " .. clone)
  t.write(origin .. "/later.txt", "later\n")
  t.sh(origin, "git add -A && git commit -qm later")
  t.write(clone .. "/.env", "SECRET=1\n")
  t.write(clone .. "/apps/web/.env.local", "WEB=1\n")
  t.write(clone .. "/node_modules/pkg/.env", "no\n")
  local tree = assert(worktree.create({ repository = clone, slug = "lynx", copy = { ".env", ".env.*" } }))
  t.eq("avi/lynx", tree.branch)
  t.eq("main", tree.base)
  t.eq("later\n", t.read(tree.path .. "/later.txt"), "worktree should include the fetched commit")
  t.eq("SECRET=1\n", t.read(tree.path .. "/.env"))
  t.eq("WEB=1\n", t.read(tree.path .. "/apps/web/.env.local"))
  t.eq(nil, t.read(tree.path .. "/node_modules/pkg/.env"))
  t.ok(worktree.used_slugs(clone).lynx)
  -- No upstream is configured, so a bare `git push` can never hit the base branch.
  t.eq("", t.sh(tree.path, "git config --get branch.avi/lynx.merge || true"))
  local again, err = worktree.create({ repository = clone, slug = "lynx" })
  t.eq(nil, again)
  t.match("already exists", err)
end

function T.worktree_remove_deletes_a_branch_that_origin_has_although_local_main_is_behind()
  local origin = t.repo()
  local clone = t.tmp() .. "/clone"
  t.sh(origin, "git clone -q . " .. clone)
  t.sh(origin, "git commit -q --allow-empty -m later")
  local tree = assert(worktree.create({ repository = clone, slug = "robin" }))
  t.ok(worktree.remove(clone, tree.path, { branch = tree.branch }))
  t.eq("", t.sh(clone, "git branch --list 'avi/*'"))
  -- The same, but with a commit that only this branch has.
  local work = assert(worktree.create({ repository = clone, slug = "owl" }))
  t.sh(work.path, "git -c user.name=T -c user.email=t@example.com -c commit.gpgsign=false commit -q --allow-empty -m work")
  t.ok(worktree.remove(clone, work.path, { branch = work.branch }))
  t.match("avi/owl", t.sh(clone, "git branch --list 'avi/*'"), "unpushed work is kept")
end

function T.worktree_remove_keeps_dirty_work_and_unmerged_branches()
  local repo = t.repo()
  local tree = assert(worktree.create({ repository = repo, slug = "crow" }))
  t.write(tree.path .. "/wip.txt", "wip\n")
  local ok, err = worktree.remove(repo, tree.path)
  t.eq(false, ok)
  t.match("uncommitted", err)
  t.ok(vim.uv.fs_stat(tree.path))
  t.sh(tree.path, "git add -A && git commit -qm wip")
  t.ok(worktree.remove(repo, tree.path))
  t.eq(nil, vim.uv.fs_stat(tree.path))
  t.match("avi/crow", t.sh(repo, "git branch --list 'avi/*'"), "branch with unique commits is kept")
  t.eq("", t.sh(repo, "git worktree list --porcelain | grep crow || true"))

  local empty = assert(worktree.create({ repository = repo, slug = "wren" }))
  t.ok(worktree.remove(repo, empty.path))
  t.eq("", t.sh(repo, "git branch --list 'avi/wren'"), "branch without commits is deleted")

  local refused, why = worktree.remove(repo, repo)
  t.eq(false, refused)
  t.match("Not an avi%-managed", why)
  t.ok(vim.uv.fs_stat(repo .. "/README.md"))
end

function T.a_worktree_can_check_out_an_existing_local_branch()
  local repo = t.repo({ [".gitignore"] = ".env\n" })
  t.write(repo .. "/.env", "SECRET=1\n")
  t.sh(repo, "git switch -q -c feature && echo work > work.txt && git add -A && git commit -qm work && git switch -q main")
  local tree = assert(worktree.create({ repository = repo, slug = "crow", branch = "feature", copy = { ".env" } }))
  t.eq("feature", tree.branch)
  t.eq("feature", git.current_branch(tree.path))
  t.eq("work\n", t.read(tree.path .. "/work.txt"))
  t.eq("SECRET=1\n", t.read(tree.path .. "/.env"))
  t.eq("main", tree.base)
  t.eq("", t.sh(repo, "git branch --list 'avi/*'"))
  t.ok(worktree.remove(repo, tree.path))
  t.match("feature", t.sh(repo, "git branch --list feature"), "a branch avi did not make is kept")
end

function T.a_worktree_can_check_out_a_branch_that_only_origin_has()
  local origin = t.repo()
  local clone = t.tmp() .. "/clone"
  t.sh(origin, "git clone -q . " .. clone)
  t.sh(origin, "git switch -q -c feature && echo work > work.txt && git add -A && git commit -qm work && git switch -q main")
  local tree = assert(worktree.create({ repository = clone, slug = "crow", branch = "feature" }))
  t.eq("feature", tree.branch)
  t.eq("work\n", t.read(tree.path .. "/work.txt"))
  t.eq("origin/feature", t.sh(tree.path, "git rev-parse --abbrev-ref feature@{upstream}"))
  t.eq("", t.sh(clone, "git branch --list 'avi/*'"))
  local missing, err = worktree.create({ repository = clone, slug = "wren", branch = "nowhere" })
  t.eq(nil, missing)
  t.eq("The branch nowhere no longer exists.", err)
end

function T.a_worktree_whose_directory_was_deleted_by_hand_can_be_created_again()
  local repo = t.repo()
  local tree = assert(worktree.create({ repository = repo, slug = "crow" }))
  t.sh(repo, "rm -rf " .. tree.path)
  local again = assert(worktree.create({ repository = repo, slug = "crow", branch = tree.branch }))
  t.eq(tree.branch, git.current_branch(again.path))
end

function T.a_removal_cut_short_after_the_move_to_the_trash_does_not_block_the_branch()
  local repo = t.repo()
  local tree = assert(worktree.create({ repository = repo, slug = "crow" }))
  local trash = worktree.root(repo) .. "/.trash"
  vim.fn.mkdir(trash, "p")
  t.sh(repo, "git worktree move " .. tree.path .. " " .. trash .. "/crow-123")
  -- Another slug's trash, which starts the same way.
  vim.fn.mkdir(trash .. "/crow-2-123", "p")
  local again = assert(worktree.create({ repository = repo, slug = "crow", branch = tree.branch }))
  t.eq(tree.branch, git.current_branch(again.path))
  t.eq(nil, vim.uv.fs_stat(trash .. "/crow-123"))
  t.ok(vim.uv.fs_stat(trash .. "/crow-2-123"))
end

-- A repository with a pull request's commit that only refs/avi/pr/1 holds.
local function repo_with_pull_request(files)
  local repo = t.repo()
  t.sh(repo, "git switch -q --detach")
  for path, text in pairs(files or { ["theirs.txt"] = "theirs\n" }) do t.write(repo .. "/" .. path, text) end
  t.sh(repo, "git add -A && git commit -qm theirs && git update-ref refs/avi/pr/1 HEAD && git switch -q main")
  return repo, t.sh(repo, "git rev-parse refs/avi/pr/1")
end

function T.a_worktree_can_be_detached_at_a_commit_and_is_not_rescued_when_a_ref_holds_it()
  local repo, sha = repo_with_pull_request()
  local tree = assert(worktree.create({ repository = repo, slug = "crow", detach = sha, copy = false }))
  t.eq(nil, tree.branch)
  t.eq(nil, git.current_branch(tree.path))
  t.eq(sha, git.head(tree.path))
  t.eq({}, tree.copied)
  t.eq("", t.sh(repo, "git branch --list 'avi/*'"))
  t.ok(worktree.remove(repo, tree.path))
  t.eq(nil, vim.uv.fs_stat(tree.path))
  t.eq("", t.sh(repo, "git branch --list 'avi/*'"), "no -rescued- branch")
end

function T.a_worktree_made_without_hooks_does_not_run_the_checked_out_code_through_one()
  local marker = t.tmp() .. "/ran"
  local repo, sha = repo_with_pull_request({ ["install.sh"] = "echo ran > " .. marker .. "\n" })
  -- The user's own hook, as one that installs dependencies would do.
  t.write(repo .. "/.git/hooks/post-checkout", "#!/bin/sh\nsh ./install.sh\n")
  vim.fn.setfperm(repo .. "/.git/hooks/post-checkout", "rwxr-xr-x")
  assert(worktree.create({ repository = repo, slug = "crow", detach = sha, hooks = false }))
  t.eq(nil, t.read(marker))
  assert(worktree.create({ repository = repo, slug = "wren", detach = sha }))
  t.eq("ran\n", t.read(marker), "git runs the hook otherwise")
end

function T.worktree_list_finds_every_managed_worktree_on_disk()
  t.eq({}, worktree.list())
  local one, two = t.repo(), t.repo()
  local crow = assert(worktree.create({ repository = one, slug = "crow" }))
  local wren = assert(worktree.create({ repository = two, slug = "wren" }))
  t.sh(one, "git worktree add -q -b elsewhere " .. t.tmp() .. "/elsewhere")
  vim.fn.mkdir(worktree.root(one) .. "/.trash", "p")
  local found = {}
  for _, tree in ipairs(worktree.list()) do found[tree.slug] = { tree.path, tree.repository } end
  t.eq({ crow = { crow.path, one }, wren = { wren.path, two } }, found)
end

function T.worktree_force_remove_discards_changes()
  local repo = t.repo()
  local tree = assert(worktree.create({ repository = repo, slug = "ibis" }))
  t.write(tree.path .. "/wip.txt", "wip\n")
  t.ok(worktree.remove(repo, tree.path, { force = true }))
  t.eq(nil, vim.uv.fs_stat(tree.path))
end

function T.rename_branch_only_before_push()
  local repo = t.repo()
  local tree = assert(worktree.create({ repository = repo, slug = "puma" }))
  t.eq("avi/puma-fix-login", worktree.rename_branch(tree.path, "avi/puma-fix-login"))
  t.eq("avi/puma-fix-login", git.current_branch(tree.path))
  t.sh(repo, "git branch taken")
  t.eq("avi/puma-fix-login", worktree.rename_branch(tree.path, "taken"))
end

function T.git_functions_yield_inside_async()
  local repo = t.repo()
  local ticked = false
  vim.defer_fn(function() ticked = true end, 0)
  local branch = t.async(function() return git.current_branch(repo) end)
  t.eq("main", branch)
  t.ok(ticked)
end

-- A shell command that leaves a child behind, which holds its stderr for
-- `seconds` and is ended with the test.
local function leaves_a_child(seconds)
  local pid = t.tmp() .. "/pid"
  t.defer(function() vim.uv.kill(tonumber(t.read(pid)), "sigkill") end)
  return { "sh", "-c", "sleep " .. seconds .. " >&2 & echo $! > " .. pid .. "; exit 0" }
end

function T.a_child_that_holds_the_output_does_not_outlive_the_timeout_inside_async()
  local util = require("avi.util")
  local began = vim.uv.now()
  local result = t.async(function() return util.exec(leaves_a_child(5), { timeout = 500 }) end)
  t.ok(vim.uv.now() - began < 3500, "it took " .. vim.uv.now() - began .. " ms")
  t.eq({ code = 124, stdout = "", stderr = "", ok = false }, result)
end

function T.a_command_that_ends_after_its_timeout_does_not_answer_for_the_next_one()
  local util = require("avi.util")
  local first, second
  t.async(function()
    first = util.exec(leaves_a_child(3), { timeout = 100 })
    second = util.exec({ "sh", "-c", "sleep 1.5; echo second" })
  end)
  t.eq(124, first.code)
  t.eq("second\n", second.stdout)
end

function T.a_command_that_ignores_its_timeout_is_killed_inside_async()
  local util = require("avi.util")
  local file = t.tmp() .. "/pid"
  local began = vim.uv.now()
  local result = t.async(function()
    return util.exec({ "sh", "-c", "trap '' TERM; echo $$ > " .. file .. "; while :; do sleep 0.1; done" }, { timeout = 300 })
  end)
  t.ok(vim.uv.now() - began < 3300, "it took " .. vim.uv.now() - began .. " ms")
  t.eq(124, result.code)
  t.wait(function() return vim.uv.kill(tonumber(t.read(file)), 0) ~= 0 end, 1000, "it is still alive")
end

function T.slugs_and_names()
  t.eq("fix-the-login-redirect", names.slugify("Fix the login redirect!"))
  t.ok(#names.slugify(string.rep("word ", 30)) <= 40)
  local used = {}
  for _, animal in ipairs(names.animals) do used[animal] = true end
  t.match("%-2$", names.pick(used))
  used = {}
  local first = names.pick(used)
  t.ok(vim.tbl_contains(names.animals, first))
end

function T.config_layers_and_detection()
  local repo = t.repo({ ["package.json"] = '{"scripts":{"dev":"vite"}}', ["pnpm-lock.yaml"] = "" })
  local loaded = config.load(repo)
  t.eq("claude", loaded.provider)
  if vim.fn.executable("pnpm") == 1 then
    t.eq("pnpm install", loaded.setup)
    t.eq("pnpm run dev", loaded.dev)
  end
  t.write(vim.env.AVI_CONFIG, vim.json.encode({ provider = "codex", repos = { [repo] = { dev = "make dev" } } }))
  loaded = config.load(repo)
  t.eq("codex", loaded.provider)
  t.eq("make dev", loaded.dev)
  t.write(repo .. "/.avi.json", '{"dev": false, "setup": "make deps", "base": "develop"}')
  loaded = config.load(repo)
  t.eq(nil, loaded.dev)
  t.eq("make deps", loaded.setup)
  t.eq("develop", loaded.base)
end

-- Regression tests from review ---------------------------------------------------

function T.revert_treats_paths_literally()
  local repo = t.repo({ ["*"] = "star\n", ["a.txt"] = "one\n" })
  t.write(repo .. "/pages/[id].tsx", "x\n")
  t.write(repo .. "/pages/i.tsx", "keep\n")
  t.ok(git.revert_file(repo, "pages/[id].tsx", true))
  t.eq(nil, t.read(repo .. "/pages/[id].tsx"))
  t.eq("keep\n", t.read(repo .. "/pages/i.tsx"))
  t.write(repo .. "/*", "star changed\n")
  t.write(repo .. "/a.txt", "precious edit\n")
  t.ok(git.revert_file(repo, "*", false))
  t.eq("star\n", t.read(repo .. "/*"))
  t.eq("precious edit\n", t.read(repo .. "/a.txt"))
end

function T.diff_for_one_path_is_literal()
  local repo = t.repo({ ["[ab].txt"] = "x\n", ["a.txt"] = "one\n" })
  t.write(repo .. "/[ab].txt", "y\n")
  t.write(repo .. "/a.txt", "two\n")
  local diff = git.diff(repo, nil, "[ab].txt")
  t.match("%+y", diff)
  t.ok(not diff:find("a/a.txt", 1, true))
  t.write(repo .. "/new[1].txt", "n\n")
  t.match("%+n", git.diff(repo, nil, "new[1].txt"))
end

function T.revert_of_a_rename_restores_the_original()
  local repo = t.repo({ ["old.txt"] = "same\ncontent\nhere\n" })
  t.sh(repo, "git mv old.txt new.txt")
  local files = git.changes(repo)
  t.eq("new.txt", files[1].path)
  t.ok(git.revert_file(repo, "new.txt", false, files[1].from))
  t.eq("same\ncontent\nhere\n", t.read(repo .. "/old.txt"))
  t.eq(nil, t.read(repo .. "/new.txt"))
  t.eq(false, git.is_dirty(repo))
end

function T.remove_keeps_commits_made_on_a_detached_head()
  local repo = t.repo()
  local tree = assert(worktree.create({ repository = repo, slug = "crow" }))
  t.sh(tree.path, "git checkout -q --detach && echo w > w.txt && git add -A && git commit -qm work")
  local sha = t.sh(tree.path, "git rev-parse HEAD")
  t.ok(worktree.remove(repo, tree.path))
  t.match("avi/crow%-rescued", t.sh(repo, "git for-each-ref --contains " .. sha))
end

function T.remove_never_deletes_a_branch_avi_did_not_create()
  local repo = t.repo()
  t.sh(repo, "git branch release")
  local tree = assert(worktree.create({ repository = repo, slug = "crow" }))
  t.sh(tree.path, "git switch -q release")
  t.eq("release", worktree.rename_branch(tree.path, "avi/crow-title"), "only avi branches are renamed")
  t.ok(worktree.remove(repo, tree.path, { branch = tree.branch }))
  t.match("release", t.sh(repo, "git branch --list release"))
  t.eq("", t.sh(repo, "git branch --list avi/crow"), "the workspace's own empty branch is cleaned up")
end

function T.copy_ignored_does_not_copy_directories_named_like_env_files()
  local repo = t.repo({ [".gitignore"] = ".env\n.env.*\nconfig/secrets.yml\n" })
  t.write(repo .. "/.env/lib/python3/site-packages/big.py", "x\n")
  t.write(repo .. "/.env.d/huge/blob.bin", "x\n")
  t.write(repo .. "/config/secrets.yml", "s\n")
  local tree = assert(worktree.create({ repository = repo, slug = "crow", copy = { ".env", ".env.*", "config/secrets.yml" } }))
  t.eq({ "config/secrets.yml" }, tree.copied)
end

function T.worktree_includes_unpushed_commits_of_the_local_base()
  local origin = t.repo()
  local clone = t.tmp() .. "/clone"
  t.sh(origin, "git clone -q . " .. clone)
  t.sh(clone, "git config user.email t@example.com && git config user.name T && echo l > local.txt && git add -A && git commit -qm local")
  local tree = assert(worktree.create({ repository = clone, slug = "crow" }))
  t.eq("l\n", t.read(tree.path .. "/local.txt"))
  t.eq("main", tree.base)
end

function T.diff_format_ignores_user_diff_config()
  for _, setting in ipairs({ "diff.mnemonicPrefix true", "diff.noprefix true", "color.ui always", "diff.external 'echo EXT'" }) do
    local repo = t.repo({ ["a.txt"] = "one\n" })
    t.sh(repo, "git config " .. setting)
    t.write(repo .. "/a.txt", "two\n")
    t.write(repo .. "/new.txt", "n\n")
    local diff = git.diff(repo)
    t.match("^diff %-%-git a/a.txt b/a.txt\n", diff, setting)
    t.match("\ndiff %-%-git a/new.txt b/new.txt\n", diff, setting)
  end
  local repo = t.repo({ ["café.txt"] = "one\n" })
  t.write(repo .. "/café.txt", "two\n")
  t.match("diff %-%-git a/café.txt b/café.txt", git.diff(repo))
end

function T.package_manager_is_detected_from_the_repository_root()
  if vim.fn.executable("pnpm") ~= 1 then return end
  local repo = t.repo({ ["pnpm-lock.yaml"] = "", ["apps/web/package.json"] = '{"scripts":{"dev":"vite"}}' })
  local loaded = config.load(repo, repo .. "/apps/web")
  t.eq("pnpm run dev", loaded.dev)
  t.eq("pnpm install", loaded.setup)
end

function T.a_branch_named_avi_gets_a_clear_error()
  local repo = t.repo()
  t.sh(repo, "git branch avi")
  local tree, err = worktree.create({ repository = repo, slug = "crow" })
  t.eq(nil, tree)
  t.match("branch named `avi`", err)
end

function T.failed_checks_are_reported_as_failing()
  local bin = t.tmp()
  t.write(bin .. "/gh", "#!/bin/sh\ncat \"$FAKE_GH\"\n")
  t.sh(bin, "chmod +x gh")
  local path = vim.env.PATH
  vim.env.PATH = bin .. ":" .. path
  t.defer(function() vim.env.PATH = path end)
  vim.env.FAKE_GH = bin .. "/pr.json"
  local function pr(rollup)
    t.write(vim.env.FAKE_GH, vim.json.encode({ url = "https://x/pull/1", state = "OPEN", number = 1, statusCheckRollup = rollup }))
    return git.pull_request(bin)
  end
  t.eq("failing", pr({ { status = "COMPLETED", conclusion = "STARTUP_FAILURE" } }).checks)
  t.eq("failing", pr({ { status = "COMPLETED", conclusion = "ACTION_REQUIRED" } }).checks)
  t.eq("passing", pr({ { status = "COMPLETED", conclusion = "SUCCESS" }, { state = "SUCCESS" } }).checks)
  t.eq("pending", pr({ { status = "IN_PROGRESS", conclusion = "" } }).checks)
end

function T.a_github_sign_in_problem_is_told_apart_from_having_no_pull_request()
  local bin = t.tmp()
  t.write(bin .. "/gh", "#!/bin/sh\ncat \"$FAKE_GH\" >&2\nexit \"$FAKE_GH_CODE\"\n")
  t.sh(bin, "chmod +x gh")
  local path = vim.env.PATH
  vim.env.PATH = bin .. ":" .. path
  vim.env.FAKE_GH = bin .. "/stderr"
  t.defer(function() vim.env.PATH, vim.env.FAKE_GH, vim.env.FAKE_GH_CODE = path, nil, nil end)
  local function problem(code, stderr)
    t.write(vim.env.FAKE_GH, stderr)
    vim.env.FAKE_GH_CODE = tostring(code)
    local pr, err = git.pull_request(bin)
    t.eq(nil, pr)
    return err
  end
  t.eq("GitHub sign-in needed", problem(4, "To get started with GitHub CLI, please run:  gh auth login\n"))
  t.eq("GitHub sign-in needed", problem(1, "HTTP 401: Bad credentials (https://api.github.com/graphql)\n"))
  t.eq("GitHub SSO approval needed", problem(1, "GraphQL: Resource protected by organization SAML enforcement. "
    .. "You must grant your OAuth token access to this organization. (repository)\n"))
  t.eq(nil, problem(1, 'no pull requests found for branch "main"\n'))
  t.eq(nil, problem(1, "none of the git remotes configured for this repository point to a known GitHub host. "
    .. "To tell gh about a new GitHub host, please use `gh auth login`\n"), "a repository hosted elsewhere")
end

-- A `gh` that records how it was called, then runs `body`. Returns the
-- directory holding `args` (one line per call) and `stdin` (the last call's).
local function fake_gh(body)
  local bin = t.tmp()
  t.write(bin .. "/gh", table.concat({
    "#!/bin/sh",
    'dir=$(dirname "$0")',
    [[printf '%s\n' "$*" >> "$dir/args"]],
    'cat > "$dir/stdin"',
    body,
    "",
  }, "\n"))
  t.sh(bin, "chmod +x gh")
  local path = vim.env.PATH
  vim.env.PATH = bin .. ":" .. path
  t.defer(function() vim.env.PATH = path end)
  return bin
end

function T.the_github_repository_comes_from_the_origin_url()
  local repo = t.repo()
  t.eq(nil, git.github_repo(repo), "no origin")
  t.sh(repo, "git remote add origin https://github.com/o/n")
  local function of(url)
    t.sh(repo, "git remote set-url origin " .. url)
    return git.github_repo(repo)
  end
  for _, url in ipairs({ "https://github.com/o/n", "git@github.com:o/n", "ssh://git@github.com/o/n" }) do
    t.eq("o/n", of(url), url)
    t.eq("o/n", of(url .. ".git"), url .. ".git")
  end
  t.eq("some-org/my.site", of("git@github.com:some-org/my.site.git"))
  t.eq(nil, of("https://gitlab.com/o/n.git"))
  t.eq(nil, of("git@example.com:o/n.git"))
  t.eq(nil, of("/srv/git/n.git"))
end

function T.the_github_login_is_asked_for_once()
  local bin = fake_gh('[ -f "$dir/ok" ] || exit 4\necho octocat')
  local login, problem = git.github_login()
  t.eq(nil, login)
  t.eq("GitHub sign-in needed", problem)
  t.write(bin .. "/ok", "1")
  t.eq("octocat", git.github_login())
  t.eq("octocat", git.github_login())
  t.eq("api user --jq .login\napi user --jq .login\n", t.read(bin .. "/args"))
end

local function found(repo, number, extra)
  return vim.tbl_extend("force", {
    number = number, title = "Change " .. number, url = "https://github.com/" .. repo .. "/pull/" .. number,
    repository = { name = vim.fs.basename(repo), nameWithOwner = repo },
    author = { login = "maria" }, isDraft = false, updatedAt = "2026-07-15T12:00:00Z",
  }, extra or {})
end

function T.the_review_list_is_split_into_mine_requested_and_team()
  local bin = fake_gh([[case "$*" in
  *author:@me*) cat "$dir/mine" ;;
  *user-review-requested:@me*) cat "$dir/review" ;;
  *review-requested:@me*) cat "$dir/all" ;;
esac]])
  t.write(bin .. "/mine", vim.json.encode({ found("o/n", 1, { isDraft = true }) }))
  t.write(bin .. "/review", vim.json.encode({ found("o/n", 2) }))
  t.write(bin .. "/all", vim.json.encode({ found("o/n", 2), found("o/web", 3) }))
  local list = assert(git.review_list())
  t.eq({
    repo = "o/n", number = 1, title = "Change 1", url = "https://github.com/o/n/pull/1",
    author = "maria", draft = true, updated_at = 1784116800,
  }, list.mine[1])
  t.eq(1, #list.mine)
  t.eq(1, #list.review)
  t.eq(2, list.review[1].number)
  t.eq(false, list.review[1].draft)
  t.eq(1, #list.team, "a direct request is not repeated under the team")
  t.eq("o/web", list.team[1].repo)
  local flags = "search prs --state open --limit 50 --json number,title,url,repository,author,isDraft,updatedAt "
  t.eq(flags .. "author:@me\n" .. flags .. "user-review-requested:@me\n" .. flags .. "review-requested:@me\n",
    t.read(bin .. "/args"))
end

function T.update_times_are_read_as_utc_in_any_time_zone()
  local bin = fake_gh('cat "$dir/found"')
  t.write(bin .. "/found", vim.json.encode({
    found("o/n", 1, { updatedAt = "2026-12-28T10:15:00Z" }),
    found("o/n", 2, { updatedAt = "2028-03-01T23:59:59Z" }),
    found("o/n", 3, { updatedAt = "yesterday" }),
  }))
  local zone = vim.env.TZ
  vim.env.TZ = "Pacific/Kiritimati"
  local list = git.review_list()
  vim.env.TZ = zone
  assert(list)
  t.eq(1798452900, list.mine[1].updated_at)
  t.eq(1835567999, list.mine[2].updated_at)
  t.eq(nil, list.mine[3].updated_at)
end

function T.the_review_list_says_why_it_could_not_be_read()
  local bin = fake_gh("exit 4")
  local list, problem = git.review_list()
  t.eq(nil, list)
  t.eq("GitHub sign-in needed", problem)
  t.write(bin .. "/gh", "#!/bin/sh\necho 'error connecting to api.github.com' >&2\nexit 1\n")
  list, problem = git.review_list()
  t.eq(nil, list)
  t.eq("error connecting to api.github.com", problem)
  local path = vim.env.PATH
  vim.env.PATH = t.tmp()
  list, problem = git.review_list()
  vim.env.PATH = path
  t.eq(nil, list)
  t.eq("gh is not installed", problem)
end

function T.pull_request_details_come_from_gh()
  local bin = fake_gh('cat "$dir/pr"')
  local reply = {
    number = 7, title = "Cache the lookup", body = "Why.\n", url = "https://github.com/o/n/pull/7",
    author = { login = "maria" }, baseRefName = "main", headRefName = "cache",
    headRepository = { name = "n-fork" }, headRepositoryOwner = { login = "maria" },
    headRefOid = "abc123", isDraft = true,
  }
  t.write(bin .. "/pr", vim.json.encode(reply))
  t.eq({
    repo = "o/n", number = 7, title = "Cache the lookup", body = "Why.\n", url = "https://github.com/o/n/pull/7",
    author = "maria", base = "main", branch = "cache", head_repo = "maria/n-fork", head_sha = "abc123", draft = true,
  }, git.pull_request_details("o/n", 7))
  t.eq("pr view 7 --repo o/n --json number,title,body,url,author,baseRefName,headRefName,headRepository,"
    .. "headRepositoryOwner,headRefOid,isDraft\n", t.read(bin .. "/args"))
  -- The fork was deleted.
  reply.headRepository, reply.headRepositoryOwner = vim.NIL, vim.NIL
  t.write(bin .. "/pr", vim.json.encode(reply))
  t.eq(nil, git.pull_request_details("o/n", 7).head_repo)
end

function T.a_pull_request_is_fetched_into_a_private_ref()
  local origin = t.repo()
  t.sh(origin, "git switch -q -c feature && git commit -q --allow-empty -m first && git update-ref refs/pull/7/head HEAD")
  local clone = t.tmp() .. "/clone"
  t.sh(origin, "git switch -q main && git clone -q . " .. clone)
  local first = t.sh(origin, "git rev-parse refs/pull/7/head")
  t.eq(first, git.fetch_pull_request(clone, 7))
  t.eq(first, t.sh(clone, "git rev-parse refs/avi/pr/7"))
  -- A force push replaces the ref.
  t.sh(origin, "git update-ref refs/pull/7/head main")
  t.eq(t.sh(origin, "git rev-parse main"), git.fetch_pull_request(clone, 7))
  local sha, err = git.fetch_pull_request(clone, 8)
  t.eq(nil, sha)
  t.match("pull/8/head", err)
end

function T.a_review_is_posted_as_a_comment()
  local bin = fake_gh([[echo '{"html_url":"https://github.com/o/n/pull/7#pullrequestreview-1"}']])
  local review = { commit = "abc123", body = "Summary", comments = { { path = "a.lua", line = 3, body = "Broken." } } }
  t.eq("https://github.com/o/n/pull/7#pullrequestreview-1", git.post_review("o/n", 7, review))
  t.eq("api repos/o/n/pulls/7/reviews --method POST --input -\n", t.read(bin .. "/args"))
  t.eq({
    event = "COMMENT", commit_id = "abc123", body = "Summary",
    comments = { { path = "a.lua", line = 3, side = "RIGHT", body = "Broken." } },
  }, vim.json.decode(t.read(bin .. "/stdin")))
  git.post_review("o/n", 7, { commit = "abc123", body = "Summary", comments = {} })
  t.match('"comments":%[%]', t.read(bin .. "/stdin"), "an empty list, not an object")
end

function T.a_rejected_review_returns_the_message_from_gh()
  fake_gh([[echo '{"message":"Unprocessable Entity"}'
echo 'gh: Unprocessable Entity (HTTP 422)' >&2
exit 1]])
  local review = { commit = "abc123", body = "b", comments = {} }
  local url, err, unprocessable = git.post_review("o/n", 7, review)
  t.eq(nil, url)
  t.eq("gh: Unprocessable Entity (HTTP 422)", err)
  t.eq(true, unprocessable)
  fake_gh("echo 'gh: Resource not accessible (HTTP 403)' >&2\nexit 1")
  url, err, unprocessable = git.post_review("o/n", 7, review)
  t.eq({ nil, "gh: Resource not accessible (HTTP 403)", false }, { url, err, unprocessable })
end

function T.a_pull_request_is_asked_for_by_number_without_a_branch()
  local bin = fake_gh([[echo '{"url":"https://github.com/o/n/pull/7","number":7,"state":"OPEN"}']])
  local repo = t.repo()
  local fields = "url,state,number,title,reviewDecision,statusCheckRollup,headRefName\n"
  t.eq(7, git.pull_request(repo, 7).number)
  t.eq("pr view --json " .. fields, t.read(bin .. "/args"), "the branch says which one")
  t.sh(repo, "git switch -q --detach")
  t.eq(7, git.pull_request(repo, 7).number)
  t.eq("pr view --json " .. fields .. "pr view 7 --json " .. fields, t.read(bin .. "/args"))
end

function T.no_git_command_runs_hooks_in_a_worktree_made_without_them()
  local repo = t.repo({ ["sub/a.txt"] = "a\n" })
  local sha, marker = t.commit_with_hooks(repo)
  local tree = assert(worktree.create({ repository = repo, slug = "crow", detach = sha, hooks = false }))
  local link = t.tmp() .. "/link"
  assert(vim.uv.fs_symlink(tree.path, link))
  for index, directory in ipairs({ tree.path, tree.path .. "/sub", link, link .. "/sub" }) do
    t.ok(git.run(directory, { "branch", "one-" .. index }).ok)
    t.eq(nil, t.read(marker), directory)
  end
  t.write(tree.path .. "/sub/a.txt", "b\n")
  t.ok(git.revert_file(tree.path, "sub/a.txt"))
  t.eq("a\n", t.read(tree.path .. "/sub/a.txt"))
  -- gh runs git itself.
  fake_gh("git branch from-gh\necho '{\"url\":\"https://github.com/o/n/pull/7\"}'")
  t.ok(git.pull_request(tree.path))
  t.ok(git.ref_exists(repo, "from-gh"))
  t.eq(nil, t.read(marker))

  t.ok(worktree.remove(repo, tree.path, { force = true }))
  local again = assert(worktree.create({ repository = repo, slug = "crow", detach = sha }))
  os.remove(marker)
  t.ok(git.run(again.path, { "branch", "two" }).ok)
  t.match("reference%-transaction", t.read(marker), "an ordinary worktree of the same name keeps its hooks")
end

return T
