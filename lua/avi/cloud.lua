-- Cloud machines: one remote Linux machine per project where sessions keep going
-- while this computer is off. A machine is a Fly.io
-- Sprite in the user's own organization, or any server reached over SSH.
-- Nothing here reads or stores an agent's sign-in: the user signs in to the
-- unmodified `codex`, `claude` and `gh` on the machine itself.
local config = require("avi.config")
local git = require("avi.git")
local util = require("avi.util")
local M = {}

M.agents = { "codex", "claude", "gemini" }
local neovim = { version = "v0.13.0", sha256 = "c5729f72f4e1928b5a986237f6b9e0751471724734389c3d6110dab857a805a0" }
local storage_reserve = 1 -- dollars a month per machine: sleeping disks are outside Fly's limit
-- API keys would be billed by use, and win over a subscription.
local api_keys = {
  "OPENAI_API_KEY", "CODEX_API_KEY", "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN",
  "CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_USE_VERTEX", "CLAUDE_CODE_USE_FOUNDRY",
  "GEMINI_API_KEY", "GOOGLE_API_KEY", "AGY_ADC_AUTH",
}

local function fly() return vim.env.AVI_FLY or "fly" end

function M.quote(text) return "'" .. text:gsub("'", "'\\''") .. "'" end

-- The cloud settings, from the user's own file only: a repository must not be
-- able to choose where code and sign-ins go. Returns nil and why without any.
function M.settings(repository)
  local user = util.read_json(config.user_path()) or {}
  local repos = type(user.repos) == "table" and user.repos or {}
  local own = repository and (repos[repository] or repos[vim.fn.fnamemodify(repository, ":~")])
  local cloud = own and own.cloud or user.cloud
  if type(cloud) ~= "table" or not (cloud.fly_org or cloud.ssh) then
    return nil, 'Cloud sessions are not set up. Add "cloud": { "fly_org": "<your Fly organization>" } or '
      .. '"cloud": { "ssh": "you@server" } to ' .. config.user_path()
  end
  cloud = vim.tbl_extend("keep", cloud, { monthly_cap = 50, machine_cap = 10 })
  for _, key in ipairs({ "monthly_cap", "machine_cap" }) do
    if type(cloud[key]) ~= "number" or cloud[key] <= 0 then return nil, '"' .. key .. '" must be a number of dollars.' end
  end
  return cloud
end

-- owner/name of a GitHub remote.
function M.github(url)
  local path = (url or ""):match("github%.com[:/]+(.+)$")
  path = path and vim.trim(path):gsub("/$", ""):gsub("%.git$", "")
  return path and path:match("^[%w._-]+/[%w._-]+$")
end

-- What a repository's machine is called, and where the project lives on it.
function M.machine(repository, cloud)
  local slug = M.github(vim.trim(git.run(repository, { "remote", "get-url", "origin" }).stdout))
  if not slug then return nil, "Cloud sessions need a repository with a GitHub `origin`; the machine clones from there." end
  local short = slug:match("[^/]+$"):lower():gsub("[^%w]+", "-"):gsub("^%-+", ""):gsub("%-+$", ""):sub(1, 30)
  return {
    slug = slug, org = cloud.fly_org, host = not cloud.fly_org and cloud.ssh or nil,
    name = "avi-" .. short .. "-" .. vim.fn.sha256(slug:lower()):sub(1, 6),
    dir = "avi-projects/" .. slug,
  }
end

-- The command that runs `script` on the machine; `options` are for ssh.
function M.ssh(machine, script, options)
  local argv = { vim.env.AVI_SSH or "ssh", "-o", "ConnectTimeout=30", "-o", "ServerAliveInterval=15" }
  vim.list_extend(argv, options or {})
  if machine.org then
    vim.list_extend(argv, {
      "-o", "ProxyCommand=" .. fly() .. " sprites proxy --ssh -o " .. M.quote(machine.org) .. " -s " .. M.quote(machine.name),
      "-o", "StrictHostKeyChecking=accept-new",
      "-o", "UserKnownHostsFile=" .. util.mkdir(util.state_dir()) .. "/cloud_known_hosts",
      "sprite@" .. machine.name,
    })
  else
    vim.list_extend(argv, { "--", machine.host })
  end
  argv[#argv + 1] = "bash -lc " .. M.quote(script)
  return argv
end

function M.run(machine, script, options)
  return util.exec(M.ssh(machine, script), options)
end

local function sprites(args)
  local argv = { fly(), "sprites" }
  vim.list_extend(argv, args)
  return util.exec(argv, { timeout = 120000 })
end

local function decode(result)
  local ok, value = pcall(vim.json.decode, result.stdout, { luanil = { object = true, array = true } })
  return result.ok and ok and value or nil
end

local function problem(result)
  local text = vim.trim(result.stderr ~= "" and result.stderr or result.stdout)
  return text ~= "" and text or "exit status " .. result.code
end

-- Spending ----------------------------------------------------------------------

local function ledger_path() return util.state_dir() .. "/cloud_spend.json" end

-- Dollars this month went to machines that have been deleted since.
local function deleted_spend(org)
  local ledger = util.read_json(ledger_path()) or {}
  return (ledger[os.date("!%Y-%m")] or {})[org] or 0
end

local function record_deleted(org, dollars)
  local month = os.date("!%Y-%m")
  local ledger = util.read_json(ledger_path()) or {}
  ledger = { [month] = ledger[month] or {} }
  ledger[month][org] = (ledger[month][org] or 0) + dollars
  return util.write_json(ledger_path(), ledger)
end

-- Every Sprite in the organization, with its limit and spending in dollars
-- (only for the one called `only`, when given: each takes a request).
function M.machines(org, only)
  local result = sprites({ "list", "-o", org, "--json" })
  local listing = decode(result)
  if not listing or type(listing.sprites) ~= "table" then return nil, "Could not list the Sprites in " .. org .. ": " .. problem(result) end
  if only then listing.sprites = vim.tbl_filter(function(sprite) return sprite.name == only end, listing.sprites) end
  for _, sprite in ipairs(listing.sprites) do
    local shown = sprites({ "spend-limit", "-o", org, "-s", sprite.name, "--json" })
    local answer = decode(shown)
    if not answer then return nil, "Could not read the spending limit of " .. sprite.name .. ": " .. problem(shown) end
    local limit = answer.spend_limit or {}
    sprite.limit = limit.amount_cents and limit.amount_cents / 100
    sprite.spent = (limit.month_spend_cents or 0) / 100
    sprite.reached = limit.reached
  end
  return listing.sprites
end

-- How much of the monthly cap no machine has claimed yet. Fly has no limit for
-- an organization, so avi keeps the sum of its machines' limits under the cap.
function M.unclaimed(org, cap, machines)
  local left = cap - deleted_spend(org)
  for _, sprite in ipairs(machines) do
    if not sprite.limit then
      return nil, "The Sprite " .. sprite.name .. " has no spending limit, so avi can't keep " .. org .. " under $" .. cap
        .. " a month. Set one with: fly sprites spend-limit set -o " .. org .. " " .. sprite.name .. " 5"
    end
    left = left - math.max(sprite.limit, sprite.spent) - storage_reserve
  end
  return left
end

-- Set a machine's limit. The answer is checked, since the cap depends on it.
local function set_limit(machine, dollars)
  local result = sprites({ "spend-limit", "set", "-o", machine.org, "-s", machine.name, tostring(dollars), "--json" })
  local answer = decode(result)
  if answer and answer.spend_limit and answer.spend_limit.amount_cents == dollars * 100 then return true end
  return false, problem(result)
end

-- Change the limit of an existing machine, within what the others leave.
function M.change_limit(machine, dollars, cap, machines)
  local others = vim.tbl_filter(function(sprite) return sprite.name ~= machine.name end, machines)
  local left, why = M.unclaimed(machine.org, cap, others)
  if not left then return false, why end
  if dollars > left - storage_reserve then
    return false, ("That would go over the $%s monthly cap; this machine can have at most $%d."):format(cap, math.max(0, math.floor(left - storage_reserve)))
  end
  return set_limit(machine, dollars)
end

-- Create the machine's Sprite. It gets its spending limit before it first
-- runs, and is deleted again if that fails.
function M.create(machine, cloud, machines)
  local left, why = M.unclaimed(machine.org, cloud.monthly_cap, machines)
  if not left then return nil, why end
  local limit = math.floor(math.min(cloud.machine_cap, left - storage_reserve))
  if limit < 1 then
    return nil, ("The $%s monthly cap is fully claimed by other machines. Delete one with `avi cloud rm` in its project, lower a limit, or raise \"monthly_cap\"."):format(cloud.monthly_cap)
  end
  local created = sprites({ "create", "-o", machine.org, machine.name, "--no-start", "--skip-console",
    "--max-cpus", "2", "--max-ram-gb", "4", "--max-disk-gb", "20", "--label", "avi:cloud", "--json" })
  if not created.ok then return nil, "Could not create the Sprite: " .. problem(created) end
  local limited, limit_error = set_limit(machine, limit)
  if not limited then
    local removed = sprites({ "destroy", "-o", machine.org, "-s", machine.name, "--yes" })
    return nil, "Could not set a spending limit, so the Sprite was " .. (removed.ok and "deleted again" or "left stopped; delete it in Fly's dashboard")
      .. ": " .. limit_error
  end
  return limit
end

function M.destroy(machine, spent)
  -- First, so that a crash in between can only make avi too careful.
  if not record_deleted(machine.org, spent) then return false, "Could not record what the machine has spent." end
  local result = sprites({ "destroy", "-o", machine.org, "-s", machine.name, "--yes", "--wait" })
  if not result.ok then
    record_deleted(machine.org, -spent)
    return false, problem(result)
  end
  return true
end

-- Setting a machine up -----------------------------------------------------------

-- Goes before everything that uses the agents. The ones on a Sprite's own image
-- are old, so M.install adds current ones, and Neovim, in the user's home.
local function environment(machine)
  return "unset " .. table.concat(api_keys, " ") .. "; "
    .. (machine.org and 'export PATH="$HOME/.avi-tools/bin:$HOME/.local/bin:$PATH"; ' or "")
    .. 'export PATH="$HOME/.avi-cloud/cloud-bin:$PATH" AVI_CLOUD=1 COLORTERM=truecolor; '
end

function M.command(machine, script, options)
  return M.ssh(machine, environment(machine) .. script, options)
end

-- Copy this avi to the machine: the repository is private, and both ends then
-- run the same version. Files keep their times, which are avi's version. It has
-- its own folder, because a server may have an avi of its own in ~/.avi. With
-- `only_avi` the tools stay as they are.
function M.install(machine, version, only_avi)
  local root = vim.env.AVI_ROOT
  local archive = vim.fn.tempname()
  local packed = util.exec({ "tar", "-czf", archive, "-C", root, "avi", "init.lua", "lua", "scripts", "cloud-bin" }, { env = { COPYFILE_DISABLE = "1" } })
  if not packed.ok then return false, problem(packed) end
  local data = util.read_file(archive)
  os.remove(archive)
  -- Ubuntu's own Neovim, 0.11.6, crashes in avi's tests.
  local needs = machine.org and not only_avi and ([[
mkdir -p ~/.avi-tools/bin
nvim=~/.avi-tools/nvim-]] .. neovim.version .. [[

if [ ! -x $nvim/bin/nvim ]; then
  curl -fsSL -o /tmp/avi-nvim.tgz https://github.com/neovim/neovim/releases/download/]] .. neovim.version .. [[/nvim-linux-x86_64.tar.gz
  echo "]] .. neovim.sha256 .. [[  /tmp/avi-nvim.tgz" | sha256sum -c --quiet -
  mkdir -p $nvim && tar -xzf /tmp/avi-nvim.tgz -C $nvim --strip-components=1
  rm /tmp/avi-nvim.tgz
fi
ln -sfn $nvim/bin/nvim ~/.avi-tools/bin/nvim
command -v bwrap >/dev/null || { sudo apt-get update -qq && sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq bubblewrap; } >/dev/null 2>&1 # for Codex's sandbox
npm install --silent --no-fund --no-audit -g --prefix ~/.avi-tools @openai/codex@latest >&2 &
codex=$!
{ [ -x ~/.avi-tools/bin/agy ] || curl -fsSL https://antigravity.google/cli/install.sh | bash -s -- --dir ~/.avi-tools/bin >/dev/null; } & # it updates itself
agy=$!
claude install >/dev/null
wait $agy || true
wait $codex]]) or ""
  local result = M.run(machine, environment(machine) .. [[

set -e
rm -rf ~/.avi-cloud.new && mkdir ~/.avi-cloud.new && tar -xzf - -C ~/.avi-cloud.new
]] .. needs .. [[

missing=
for tool in nvim git tmux gh; do command -v $tool >/dev/null || missing="$missing $tool"; done
command -v codex >/dev/null || command -v claude >/dev/null || command -v agy >/dev/null || missing="$missing codex-claude-or-agy"
[ -z "$missing" ] || { echo "The machine is missing:$missing" >&2; exit 1; }
rm -rf ~/.avi-cloud && mv ~/.avi-cloud.new ~/.avi-cloud
echo ]] .. M.quote(version) .. [[ > ~/.avi-cloud/version
]], { stdin = data, timeout = 600000 })
  return result.ok, not result.ok and problem(result) or nil
end

-- What the machine's own tools say about their sign-ins: "plan" for a
-- subscription, "key" for anything billed by use, or nil when signed out.
function M.parse_status(output)
  local status = {}
  local codex = output:match("@codex\n(.-)@claude") or ""
  if codex:find("Logged in using ChatGPT", 1, true) then status.codex = "plan"
  elseif codex:find("Logged in", 1, true) then status.codex = "key" end
  local ok, claude = pcall(vim.json.decode, output:match("@claude\n(.-)@gemini") or "")
  if ok and type(claude) == "table" and claude.loggedIn == true then
    local plan = claude.authMethod == "claude.ai" and claude.apiProvider == "firstParty"
    status.claude = plan and "plan" or "key"
  end
  local gemini = output:match("@gemini\n(.-)@github") or ""
  if gemini:find("Signed in", 1, true) then status.gemini = gemini:find("(Google OAuth)", 1, true) and "plan" or "key" end
  if output:find("@github\nyes", 1, true) then status.github = "plan" end
  status.version = output:match("@version\n(%d+)")
  status.cloned = output:find("@cloned\nyes", 1, true) ~= nil
  status.tools = output:find("@tools\nyes", 1, true) ~= nil
  return status
end

function M.status(machine)
  local result = M.run(machine, environment(machine) .. "echo @codex; codex login status 2>&1; echo @claude; claude auth status --json 2>/dev/null; "
    .. "echo @gemini; timeout 20 agy login --status </dev/null 2>&1; echo @github; gh auth status >/dev/null 2>&1 && echo yes; echo @version; cat ~/.avi-cloud/version 2>/dev/null; echo @cloned; [ -d " .. M.quote(machine.dir) .. "/.git ] && echo yes; echo @tools; [ -x ~/.avi-tools/bin/agy ] && echo yes; true",
    { timeout = 120000 })
  if not result.ok then return nil, "Could not reach the machine: " .. problem(result) end
  return M.parse_status(result.stdout)
end

-- The sign-in each tool offers for a machine without a browser. They run in the
-- user's terminal, and only the tool itself sees the answer.
M.logins = {
  codex = "codex login --device-auth",
  claude = "claude auth login --claudeai",
  gemini = "agy login --no-browser",
  github = "gh auth login --hostname github.com --git-protocol https --clipboard && gh auth setup-git",
}

function M.login_command(machine, name)
  return M.command(machine, M.logins[name], { "-t" })
end

function M.clone(machine, name, email)
  local result = M.run(machine, "set -e; gh auth setup-git; mkdir -p " .. M.quote(vim.fs.dirname(machine.dir))
    .. "; git clone -q " .. M.quote("https://github.com/" .. machine.slug .. ".git") .. " " .. M.quote(machine.dir)
    .. "; cd " .. M.quote(machine.dir)
    .. (name ~= "" and "; git config user.name " .. M.quote(name) or "")
    .. (email ~= "" and "; git config user.email " .. M.quote(email) or ""), { timeout = 900000 })
  return result.ok, not result.ok and problem(result) or nil
end

-- avi's end of the connection from the UI (bridge.lua). It exits with
-- M.outdated when the avi over there is not this one.
M.outdated = 97
function M.bridge_command(machine, version)
  return M.command(machine, '[ "$(cat ~/.avi-cloud/version 2>/dev/null)" = ' .. M.quote(version) .. " ] || exit " .. M.outdated
    .. "; exec ~/.avi-cloud/avi bridge")
end

-- Work on the machine that is not on GitHub, one line each.
function M.unsaved(machine)
  local result = M.run(machine, "[ -d " .. M.quote(machine.dir) .. "/.git ] || exit 0; cd " .. M.quote(machine.dir) .. [[ || exit 1
git log --branches --not --remotes --format='commit %h %s' | head -20
git worktree list --porcelain | sed -n 's/^worktree //p' | while IFS= read -r tree; do
  [ -z "$(git -C "$tree" -c core.hooksPath=/dev/null status --porcelain 2>/dev/null)" ] || echo "uncommitted changes in $tree"
done]], { timeout = 120000 })
  if not result.ok then return nil, problem(result) end
  return vim.split(result.stdout, "\n", { trimempty = true })
end

-- On the machine ------------------------------------------------------------------

local sprite_env = "/.sprite/bin/sprite-env"

-- Whether anything is going on that does not wait for the user.
function M.working(state)
  for _, session in pairs(state.sessions) do
    if session.kind == "chat" and session.agent == "active" and #(session.requests or {}) == 0 then return true end
  end
  for _, workspace in pairs(state.workspaces) do
    if workspace.status == "preparing" then return true end
  end
  return false
end

-- A Sprite sleeps 30 seconds after the last connection closes, even in the
-- middle of a turn. The lease is short, so that it also ends soon after one.
function M.keep_awake()
  local tool = vim.env.AVI_SPRITE_ENV or sprite_env
  if vim.fn.executable(tool) == 1 then util.exec({ tool, "keep-awake", "--for", "2m" }, {}, function() end) end
end

-- Clearing a worktree -----------------------------------------------------------
-- Agents start servers in ways that outlive them, and that would restart forever
-- once the worktree is gone: as Sprite services, systemd units, or on their own.

M.stop_timeout = 5000

local function sysroot() return vim.env.AVI_SYSROOT or "" end -- set by tests

-- Matches `directory` and what is in it, but not a neighbour such as owl-2.
local function inside(directory) return vim.pesc(directory) .. "%f[^%w_.-]" end

local function delete_services(directory)
  local tool = vim.env.AVI_SPRITE_ENV or sprite_env
  if vim.fn.executable(tool) ~= 1 then return end
  local list = decode(util.exec({ tool, "services", "list" }, { timeout = 30000 })) or {}
  for name, service in pairs(list.services or {}) do
    local process = service.process or {}
    local text = table.concat(process.argv or {}, "\n") .. "\n" .. (process.cwd or "")
    if text:find(inside(directory)) then util.exec({ tool, "services", "delete", name }, { timeout = 30000 }) end
  end
end

-- Whether a unit's directory or commands, rather than say its environment, are
-- in `directory`.
local function runs_in(unit, directory)
  for line in unit:gsub("\\\n", " "):gmatch("[^\n]+") do
    local key, value = line:match("^(%w+)%s*=(.*)")
    if key and (key == "WorkingDirectory" or key:find("^Exec")) and value:find(inside(directory)) then return true end
  end
  return false
end

local function delete_units(directory)
  local as_root = vim.uv.getuid() == 0 and {} or { "sudo", "-n" }
  for _, place in ipairs({
    { path = sysroot() .. "/etc/systemd/system", prefix = as_root, systemctl = "systemctl" },
    { path = sysroot() .. "/run/systemd/transient", prefix = as_root, systemctl = "systemctl" },
    { path = vim.env.HOME .. "/.config/systemd/user", prefix = {}, systemctl = "systemctl --user" },
  }) do
    for name in vim.fs.dir(place.path) do
      local path = place.path .. "/" .. name
      local file = name:find("%.service$") and io.open(path)
      local unit = file and file:read("*a") or ""
      if file then file:close() end
      if runs_in(unit, directory) then
        local argv = vim.list_extend({}, place.prefix)
        util.exec(vim.list_extend(argv, { "sh", "-c", ([[
          S stop "$1"; S disable "$1"; rm -f "$2"; S daemon-reload; S reset-failed "$1"]]):gsub("S ", place.systemctl .. " "),
          "sh", name, path }), { timeout = 30000 })
      end
    end
  end
end

-- Processes in `directory` without a terminal. One with a terminal is a shell or
-- an editor that the user opened there.
local function processes(directory)
  local found = {}
  for name in vim.fs.dir(sysroot() .. "/proc") do
    local proc = sysroot() .. "/proc/" .. name
    local cwd = name:find("^%d+$") and vim.uv.fs_readlink(proc .. "/cwd")
    if cwd and vim.startswith(cwd .. "/", directory .. "/") then
      local file = io.open(proc .. "/stat")
      local terminal = file and file:read("*a"):match("^.*%) %S+ %-?%d+ %-?%d+ %-?%d+ (%-?%d+)")
      if file then file:close() end
      if terminal == "0" then found[#found + 1] = tonumber(name) end
    end
  end
  return found
end

local function stop_processes(directory)
  directory = util.realpath(directory)
  local function signal(name)
    for _, pid in ipairs(processes(directory)) do vim.uv.kill(pid, name) end
  end
  signal("sigterm")
  local deadline = vim.uv.now() + M.stop_timeout
  while #processes(directory) > 0 do
    if vim.uv.now() > deadline then return signal("sigkill") end
    util.sleep(100)
  end
end

-- Stop everything that runs from `directory` on this cloud machine, and keep it
-- from starting again. Needs util.async.
function M.clear(directory)
  if not vim.env.AVI_CLOUD then return end
  delete_services(directory)
  delete_units(directory)
  stop_processes(directory)
end

return M
