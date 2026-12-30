-- Cloud machines, against stand-ins for `fly` and `ssh`.
local t = require("helpers")
local cloud = require("avi.cloud")
local T = {}

local settings = { fly_org = "acme", monthly_cap = 50, machine_cap = 10 }

local function setup()
  local dir = t.tmp()
  vim.env.AVI_FLY = vim.env.AVI_ROOT .. "/tests/bin/fly"
  vim.env.AVI_SSH = vim.env.AVI_ROOT .. "/tests/bin/ssh"
  vim.env.FAKE_FLY_DIR, vim.env.FAKE_REMOTE_HOME, vim.env.FAKE_FLY_FAIL = dir, t.tmp(), nil
  t.defer(function() vim.env.FAKE_FLY_FAIL = nil end)
  return dir
end
local function sprites(dir) return vim.json.decode(t.read(dir .. "/sprites.json")) end
local function machine(name) return { org = "acme", name = name, slug = "me/app", dir = "avi-projects/me/app" } end
local function create(name) return cloud.create(machine(name), settings, assert(cloud.machines("acme"))) end

function T.settings_come_from_the_users_own_file_and_have_no_default_organization()
  local repo = t.repo({ [".avi.json"] = '{ "cloud": { "fly_org": "someone-else" } }' })
  local found, why = cloud.settings(repo)
  t.eq(nil, found)
  t.match("not set up", why)
  t.write(vim.env.AVI_CONFIG, '{ "cloud": { "fly_org": "acme" } }')
  t.eq(settings, cloud.settings(repo))
  t.write(vim.env.AVI_CONFIG, vim.json.encode({ cloud = { fly_org = "acme" }, repos = { [repo] = { cloud = { ssh = "me@box" } } } }))
  t.eq("me@box", cloud.settings(repo).ssh)
end

function T.a_machine_belongs_to_the_github_repository()
  t.eq("me/app.js", cloud.github("git@github.com:me/app.js.git"))
  t.eq("me/app", cloud.github("https://github.com/me/app/"))
  t.eq(nil, cloud.github("https://gitlab.com/me/app"))
  local repo = t.repo()
  t.eq(nil, (cloud.machine(repo, settings)))
  t.sh(repo, "git remote add origin git@github.com:Me/My_App.git")
  local first = cloud.machine(repo, settings)
  t.match("^avi%-my%-app%-%x+$", first.name)
  t.sh(repo, "git remote set-url origin https://github.com/me/my_app")
  t.eq(first.name, cloud.machine(repo, settings).name, "however the remote is written")
end

function T.a_sprite_gets_its_limit_before_it_runs()
  local dir = setup()
  t.eq(10, create("one"))
  t.eq(1000, sprites(dir).one.cents)
  local log = t.read(dir .. "/fly.log")
  t.match("create [^\n]*%-%-no%-start[^\n]*\nspend%-limit set", log)
end

function T.a_sprite_without_a_limit_is_deleted_again()
  local dir = setup()
  vim.env.FAKE_FLY_FAIL = "spend-limit set"
  local limit, why = create("one")
  t.eq(nil, limit)
  t.match("deleted again", why)
  t.eq({}, sprites(dir))
end

function T.all_limits_together_stay_under_the_monthly_cap()
  local dir = setup()
  local limits = {}
  for number = 1, 6 do limits[number] = create("m" .. number) or false end
  t.eq({ 10, 10, 10, 10, 5, false }, limits, "each machine also reserves a dollar for its disk")
  local total = 0
  for _, sprite in pairs(sprites(dir)) do total = total + sprite.cents / 100 + 1 end
  t.ok(total <= 50, "claimed $" .. total)
  t.eq(false, (cloud.change_limit(machine("m1"), 11, 50, cloud.machines("acme"))))
  t.ok(cloud.change_limit(machine("m1"), 5, 50, cloud.machines("acme")))
  t.ok(cloud.change_limit(machine("m2"), 15, 50, cloud.machines("acme")))
end

function T.deleted_machines_still_count_this_month()
  setup()
  create("one")
  t.ok(cloud.destroy(machine("one"), 7))
  t.eq(43, cloud.unclaimed("acme", 50, cloud.machines("acme")))
  t.eq(50, cloud.unclaimed("other", 50, {}), "per organization")
  create("two")
  vim.env.FAKE_FLY_FAIL = "destroy"
  t.eq(false, (cloud.destroy(machine("two"), 3)))
  t.eq(43, cloud.unclaimed("acme", 50, {}), "a failed deletion is not counted")
end

function T.a_sprite_with_no_limit_blocks_new_ones()
  local dir = setup()
  t.write(dir .. "/sprites.json", '{ "stray": { "cents": null, "spent": 0 } }')
  local limit, why = create("one")
  t.eq(nil, limit)
  t.match("stray has no spending limit", why)
end

function T.only_subscriptions_count_as_signed_in()
  local function status(codex, claude, gemini)
    return cloud.parse_status("@codex\n" .. codex .. "\n@claude\n" .. claude .. "\n@gemini\n" .. gemini
      .. "\n@github\nyes\n@version\n12\n@cloned\n@tools\nyes\n")
  end
  local plan = status("Logged in using ChatGPT", '{ "loggedIn": true, "authMethod": "claude.ai", "apiProvider": "firstParty" }',
    "Signed in as me@example.com (Google OAuth).")
  t.eq({ codex = "plan", claude = "plan", gemini = "plan", github = "plan", version = "12", cloned = false, tools = true }, plan)
  local key = status("Logged in using an API key - sk-***", '{ "loggedIn": true, "authMethod": "api_key", "apiProvider": "firstParty" }',
    "Signed in via Gemini API key (GEMINI_API_KEY).")
  t.eq("key", key.codex)
  t.eq("key", key.claude)
  t.eq("key", key.gemini)
  local out = status("Not logged in", '{ "loggedIn": false }', "Error: not signed in; run 'agy login' to sign in")
  t.eq(nil, out.codex)
  t.eq(nil, out.claude)
  t.eq(nil, out.gemini)
end

-- A server that is set up and cloned, with stand-ins for its programs: each is
-- signed in once `<name>.in` exists. Returns a function that runs `avi cloud`.
local function server()
  setup()
  local home = vim.env.FAKE_REMOTE_HOME
  local bin = home .. "/.avi-cloud/cloud-bin/"
  local function program(name, status, yes, login)
    t.write(bin .. name, ("#!/bin/sh\ncase \"$*\" in\n  %s) [ -e ~/%s.in ] && echo '%s' ;;\n  %s) [ -e ~/refuse ] || touch ~/%s.in ;;\nesac\n")
      :format(vim.inspect(status), name, yes, vim.inspect(login), name))
  end
  program("codex", "login status", "Logged in using ChatGPT", "login --device-auth")
  program("claude", "auth status --json", '{ "loggedIn": true, "authMethod": "claude.ai", "apiProvider": "firstParty" }', "auth login --claudeai")
  program("agy", "login --status", "Signed in as me@example.com (Google OAuth).", "login --no-browser")
  program("gh", "auth status", "yes", "none")
  t.write(bin .. "timeout", '#!/bin/sh\nshift\nexec "$@"\n')
  t.sh(home, "chmod +x .avi-cloud/cloud-bin/* && touch gh.in codex.in && mkdir -p avi-projects/me/app/.git")
  t.write(home .. "/.avi-cloud/version", require("avi.daemon").version() .. "\n")
  t.write(vim.env.AVI_CONFIG, '{ "cloud": { "ssh": "me@box" } }')
  local repo = t.repo()
  t.sh(repo, "git remote add origin git@github.com:me/app.git")
  return function(args, answers)
    return vim.system(vim.list_extend({ vim.env.AVI_ROOT .. "/avi", "cloud" }, args),
      { cwd = repo, env = { AVI_WORKSPACE = repo }, stdin = answers or "", text = true }):wait(30000)
  end, home
end

function T.setup_offers_the_agents_that_were_skipped_every_time()
  local run, home = server()
  local first = run({}, "n\ny\n")
  t.eq(0, first.code, first.stdout .. first.stderr)
  t.ok(not first.stdout:find("Sign in to ChatGPT", 1, true), "it is signed in")
  t.match("Sign in to Claude with.*Sign in to Gemini with.*Signed in to Gemini", first.stdout)
  t.eq({ nil, 1 }, { vim.uv.fs_stat(home .. "/claude.in") and 1, vim.uv.fs_stat(home .. "/agy.in") and 1 })
  local second = run({}, "y\n")
  t.eq(0, second.code, second.stdout .. second.stderr)
  t.match("Signed in to Claude", second.stdout)
  t.ok(not second.stdout:find("Sign in to Gemini", 1, true))
end

function T.a_failed_login_is_an_error()
  local run, home = server()
  t.write(home .. "/refuse", "")
  local result = run({ "login", "gemini" })
  t.eq(1, result.code)
  t.match("Not signed in to Gemini", result.stdout .. result.stderr)
  os.remove(home .. "/refuse")
  t.eq(0, run({ "login", "gemini" }).code)
end

function T.nothing_on_the_machine_sees_an_api_key()
  for _, argv in ipairs({ cloud.bridge_command(machine("one"), "1"), cloud.login_command(machine("one"), "codex") }) do
    t.match("unset OPENAI_API_KEY [^;]*ANTHROPIC_API_KEY", argv[#argv])
  end
end

function T.installing_keeps_a_servers_own_avi()
  setup()
  local home = vim.env.FAKE_REMOTE_HOME
  t.write(home .. "/.avi/mine", "keep")
  local server = { host = "me@box", name = "x", slug = "me/app", dir = "avi-projects/me/app" }
  local ok, why = cloud.install(server, "42")
  if not ok then t.match("missing:", why) return end -- this computer lacks one of the tools
  t.ok(vim.uv.fs_stat(home .. "/.avi-cloud/lua/avi/daemon.lua"))
  t.eq("42\n", t.read(home .. "/.avi-cloud/version"))
  t.eq("keep", t.read(home .. "/.avi/mine"))
  t.eq("42", cloud.status(server).version)
end

function T.unsaved_work_is_listed_before_deleting()
  setup()
  local home = vim.env.FAKE_REMOTE_HOME
  local repo = home .. "/avi-projects/me/app"
  vim.fn.mkdir(repo, "p")
  t.sh(repo, "git init -q -b main && git config user.email t@e.com && git config user.name T && git commit -q --allow-empty -m 'only here'")
  t.write(repo .. "/new.txt", "x")
  local unsaved = cloud.unsaved(machine("one"))
  t.eq(2, #unsaved)
  t.match("only here", unsaved[1])
  t.match("uncommitted changes in ", unsaved[2])
end

function T.looking_for_unsaved_work_runs_no_hooks()
  setup()
  local repo = vim.env.FAKE_REMOTE_HOME .. "/avi-projects/me/app"
  vim.fn.mkdir(vim.fs.dirname(repo), "p")
  assert(vim.uv.fs_rename(t.repo(), repo))
  local sha, marker = t.commit_with_hooks(repo)
  local tree = t.tmp() .. "/theirs"
  t.sh(repo, "git -c core.hooksPath=/dev/null worktree add -q --detach " .. tree .. " " .. sha)
  -- A new time without a new content has `git status` write the index.
  t.sh(tree, "touch -t 202001010101 README.md")
  t.ok(cloud.unsaved(machine("one")))
  t.eq(nil, t.read(marker))
  t.sh(tree, "touch -t 202001010102 README.md && git status")
  t.match("post%-index%-change", t.read(marker), "git runs the hook otherwise")
end

function T.the_machine_stays_awake_only_while_an_agent_works()
  local function state(agent, requests) return { workspaces = {}, sessions = { a = { kind = "chat", agent = agent, requests = requests } } } end
  t.eq(true, cloud.working(state("active", {})))
  t.eq(false, cloud.working(state("active", { {} })), "an agent waiting for an answer can sleep")
  t.eq(false, cloud.working(state("done", {})))
  t.eq(true, cloud.working({ sessions = {}, workspaces = { w = { status = "preparing" } } }))
end

function T.the_machines_xclip_asks_the_terminal_to_copy()
  local shown = ""
  local job = vim.fn.jobstart({ "sh", "-c", "printf 'one-time\\ncode' | " .. vim.env.AVI_ROOT .. "/cloud-bin/xclip -in -selection clipboard" }, {
    pty = true, on_stdout = function(_, data) shown = shown .. table.concat(data, "\n") end,
  })
  t.eq(0, vim.fn.jobwait({ job }, 5000)[1])
  t.wait(function() return shown:find("\27]52;c;" .. vim.base64.encode("one-time\ncode") .. "\7", 1, true) end, 1000, "got " .. vim.inspect(shown))
  t.eq(1, vim.system({ vim.env.AVI_ROOT .. "/cloud-bin/xclip", "-o" }):wait().code, "pasting is refused, not faked")
end

return T
