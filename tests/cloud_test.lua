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
  local function status(codex, claude)
    return cloud.parse_status("@codex\n" .. codex .. "\n@claude\n" .. claude .. "\n@github\nyes\n@version\n12\n@cloned\n")
  end
  local plan = status("Logged in using ChatGPT", '{ "loggedIn": true, "authMethod": "claude.ai", "apiProvider": "firstParty" }')
  t.eq({ codex = "plan", claude = "plan", github = "plan", version = "12", cloned = false }, plan)
  local key = status("Logged in using an API key - sk-***", '{ "loggedIn": true, "authMethod": "api_key", "apiProvider": "firstParty" }')
  t.eq("key", key.codex)
  t.eq("key", key.claude)
  local out = status("Not logged in", '{ "loggedIn": false }')
  t.eq(nil, out.codex)
  t.eq(nil, out.claude)
end

function T.nothing_on_the_machine_sees_an_api_key()
  for _, argv in ipairs({ cloud.open_command(machine("one")), cloud.login_command(machine("one"), "codex") }) do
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

-- Run the script that installs the browser, with stand-ins that log what they are asked.
local function browser_needs(extra)
  local bin, home = t.tmp(), t.tmp()
  for _, tool in ipairs(vim.list_extend({ "curl", "sudo", "sha256sum", "tar", "install" }, extra or {})) do
    t.write(bin .. "/" .. tool, '#!/bin/sh\necho "' .. tool .. ' $*" >> "$HOME/log"\n')
    vim.fn.setfperm(bin .. "/" .. tool, "rwxr-xr-x")
  end
  return home, function()
    local result = vim.system({ "/bin/sh", "-c", "set -e\n" .. cloud.browser_needs() },
      { env = { HOME = home, PATH = bin .. ":/usr/bin:/bin" }, text = true, stdin = "" }):wait()
    t.eq(0, result.code, result.stderr)
    return t.read(home .. "/log") or "", result.stderr
  end, bin
end

function T.a_sprite_gets_chrome_and_a_pinned_kittybrowser()
  local _, run = browser_needs()
  local log = run()
  t.match("curl [^\n]*https://dl%.google%.com/linux/direct/google%-chrome%-stable_current_amd64%.deb", log)
  t.match("sudo [^\n]*apt%-get install [^\n]*/tmp/avi%-chrome%.deb", log)
  t.match("curl [^\n]*releases/download/v0%.4%.0/kb%-x86_64%-unknown%-linux%-gnu%.tar%.gz", log)
  t.match('echo "ff835032ae1d1f4383036c7df8251b5200525b19c46458298be0abf0aa2c76f3  /tmp/avi%-kb%.tgz" | sha256sum %-c',
    cloud.browser_needs())
  t.match("install %-m 755 /tmp/kb%-x86_64%-unknown%-linux%-gnu/kb ", log)
end

function T.the_package_lists_are_fresh_before_chrome_is_installed()
  local _, run = browser_needs()
  local log = run()
  local update, install = log:find("sudo apt%-get update"), log:find("apt%-get install")
  t.ok(update and install and update < install, log)
end

function T.a_browser_that_cannot_be_installed_does_not_block_the_machine()
  local home, run, bin = browser_needs()
  t.write(bin .. "/curl", "#!/bin/sh\nexit 7\n") -- as without a network
  local log, stderr = run()
  t.ok(not log:find("install", 1, true), "nothing is installed from a download that failed")
  t.match("shared browser", stderr)
  t.eq(nil, vim.uv.fs_stat(home .. "/.avi-tools/bin/kb"))
end

function T.a_sprite_that_has_them_downloads_nothing()
  local home, run = browser_needs({ "google-chrome" })
  t.write(home .. "/.avi-tools/bin/kb", '#!/bin/sh\necho "kb 0.4.0"\n')
  vim.fn.setfperm(home .. "/.avi-tools/bin/kb", "rwxr-xr-x")
  t.eq("", run())
end

-- Run the command that shows a browser, on "the machine" (here), against the kb stand-in.
local function show_browser(list, url)
  setup()
  local dir = t.tmp()
  vim.env.AVI_KB, vim.env.FAKE_KB_DIR = vim.env.AVI_ROOT .. "/tests/bin/kb", dir
  if list then t.write(dir .. "/list", list) end
  local argv = cloud.browser_command(machine("avi-app-1"), "avi-finch", url, 2)
  local result = vim.system(argv, { text = true, stdin = "" }):wait()
  t.eq(0, result.code, result.stderr)
  return vim.split(vim.trim(t.read(dir .. "/kb.log")), "\n"), argv
end

function T.the_browser_command_swaps_a_hidden_browser_for_a_shown_one()
  local log, argv = show_browser("avi-finch-2\thttps://other/\t\tavi-finch-2\n"
    .. "avi-finch\thttps://example.com/docs\tnone (headless; it quits after 10 minutes without a command)\tavi-finch\n", "http://localhost:3000")
  t.eq({ "list", "ctl -i avi-finch quit", "--scale 2 --name avi-finch https://example.com/docs" }, log)
  t.ok(vim.tbl_contains(argv, "-t"), "it needs a terminal")
end

function T.the_browser_command_opens_the_given_url_when_nothing_runs()
  t.eq({ "list", "--scale 2 --name avi-finch http://localhost:3000" }, (show_browser(nil, "http://localhost:3000")))
  t.eq({ "list", "--scale 2 --name avi-finch" }, (show_browser(nil, nil)))
end

function T.avi_cloud_browser_refuses_bad_names_and_missing_machines()
  local dir = setup()
  local repo = t.repo()
  t.sh(repo, "git remote add origin git@github.com:me/app.git")
  t.write(vim.env.AVI_CONFIG, '{ "cloud": { "fly_org": "acme" } }')
  local workspace = vim.env.AVI_WORKSPACE
  vim.env.AVI_WORKSPACE = repo
  t.defer(function() vim.env.AVI_WORKSPACE = workspace end)
  local function refused(args)
    local ok, why = pcall(require("avi.cloud_cli").run, args, function() end, function(message) error(message, 0) end)
    t.ok(not ok, "it went through")
    return why
  end
  t.match("browser's name", refused({ "browser", "avi-a;b" }))
  t.match("browser's name", refused({ "browser" }))
  t.match("browser's name", refused({ "browser", "avi-finch", "file:///etc/passwd" }))
  t.match("no cloud machine", refused({ "browser", "avi-finch" }))
  t.ok(not (t.read(dir .. "/fly.log") or ""):find("create", 1, true), "it must not create a machine")
end

function T.the_machine_is_told_when_avi_is_listening()
  setup()
  local argv = cloud.open_command(machine("a"))
  t.ok(not argv[#argv]:find("AVI_CLOUD_TAB", 1, true))
  vim.env.AVI_CLOUD_TAB = "1"
  t.defer(function() vim.env.AVI_CLOUD_TAB = nil end)
  argv = cloud.open_command(machine("a"))
  t.match("export AVI_CLOUD=1 AVI_CLOUD_TAB=1 ", argv[#argv])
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

function T.the_machine_stays_awake_only_while_an_agent_works()
  local function state(agent, requests) return { workspaces = {}, sessions = { a = { kind = "chat", agent = agent, requests = requests } } } end
  t.eq(true, cloud.working(state("active", {})))
  t.eq(false, cloud.working(state("active", { {} })), "an agent waiting for an answer can sleep")
  t.eq(false, cloud.working(state("done", {})))
  t.eq(true, cloud.working({ sessions = {}, workspaces = { w = { status = "preparing" } } }))
end

return T
