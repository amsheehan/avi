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

return T
