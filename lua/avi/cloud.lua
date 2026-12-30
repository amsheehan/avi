-- Cloud machines: one remote Linux machine per project that runs all of avi, so
-- its sessions keep going while this computer is off. A machine is a Fly.io
-- Sprite in the user's own organization, or any server reached over SSH.
-- Nothing here reads or stores an agent's sign-in: the user signs in to the
-- unmodified `codex`, `claude` and `gh` on the machine itself.
local config = require("avi.config")
local git = require("avi.git")
local util = require("avi.util")
local M = {}

M.agents = { "codex", "claude" }
local neovim = { version = "v0.10.4", sha256 = "95aaa8e89473f5421114f2787c13ae0ec6e11ebbd1a13a1bd6fcf63420f8073f" }
M.kittybrowser = { version = "v0.4.0", sha256 = "ff835032ae1d1f4383036c7df8251b5200525b19c46458298be0abf0aa2c76f3" }
local storage_reserve = 1 -- dollars a month per machine: sleeping disks are outside Fly's limit
-- API keys would be billed by use, and win over a subscription.
local api_keys = {
  "OPENAI_API_KEY", "CODEX_API_KEY", "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN",
  "CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_USE_VERTEX", "CLAUDE_CODE_USE_FOUNDRY",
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

-- The command that runs `script` on the machine, with a terminal if asked.
function M.ssh(machine, script, tty)
  local argv = { vim.env.AVI_SSH or "ssh", "-o", "ConnectTimeout=30", "-o", "ServerAliveInterval=15" }
  if tty then argv[#argv + 1] = "-t" end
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
end

-- The shared browser for a Sprite: Chrome, of which Google publishes only the
-- current version, and a fixed kittybrowser. Failing to install them leaves
-- the machine usable; `O` there then says that kittybrowser is missing.
function M.browser_needs()
  local kb = M.kittybrowser
  return [[
set +e # a subshell on the left of || would ignore its own -e
(
  set -e
  if ! command -v google-chrome >/dev/null; then
    curl -fsSL -o /tmp/avi-chrome.deb https://dl.google.com/linux/direct/google-chrome-stable_current_amd64.deb
    sudo apt-get update -qq >/dev/null
    sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq /tmp/avi-chrome.deb >/dev/null
    rm -f /tmp/avi-chrome.deb
  fi
  if [ "$(~/.avi-tools/bin/kb --version 2>/dev/null)" != "kb ]] .. kb.version:sub(2) .. [[" ]; then
    curl -fsSL -o /tmp/avi-kb.tgz https://github.com/graiz/kittybrowser/releases/download/]] .. kb.version .. [[/kb-x86_64-unknown-linux-gnu.tar.gz
    echo "]] .. kb.sha256 .. [[  /tmp/avi-kb.tgz" | sha256sum -c --quiet -
    tar -xzf /tmp/avi-kb.tgz -C /tmp
    mkdir -p ~/.avi-tools/bin
    install -m 755 /tmp/kb-x86_64-unknown-linux-gnu/kb ~/.avi-tools/bin/kb
    rm -rf /tmp/avi-kb.tgz /tmp/kb-x86_64-unknown-linux-gnu
  fi
)
[ $? -eq 0 ] || echo "avi: could not install the shared browser (Chrome and kittybrowser) on this machine" >&2
set -e
]]
end

-- Copy this avi to the machine: the repository is private, and both ends then
-- run the same version. Files keep their times, which are avi's version. It has
-- its own folder, because a server may have an avi of its own in ~/.avi.
function M.install(machine, version)
  local root = vim.env.AVI_ROOT
  local archive = vim.fn.tempname()
  local packed = util.exec({ "tar", "-czf", archive, "-C", root, "avi", "init.lua", "lua", "scripts" }, { env = { COPYFILE_DISABLE = "1" } })
  if not packed.ok then return false, problem(packed) end
  local data = util.read_file(archive)
  os.remove(archive)
  -- Ubuntu's own Neovim, 0.11.6, crashes in avi's tests.
  local needs = machine.org and ([[
mkdir -p ~/.avi-tools
if [ ! -x ~/.avi-tools/bin/nvim ]; then
  curl -fsSL -o /tmp/avi-nvim.tgz https://github.com/neovim/neovim/releases/download/]] .. neovim.version .. [[/nvim-linux-x86_64.tar.gz
  echo "]] .. neovim.sha256 .. [[  /tmp/avi-nvim.tgz" | sha256sum -c --quiet -
  tar -xzf /tmp/avi-nvim.tgz -C ~/.avi-tools --strip-components=1
  rm /tmp/avi-nvim.tgz
fi
]] .. M.browser_needs() .. [[
command -v bwrap >/dev/null || { sudo apt-get update -qq && sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq bubblewrap; } >/dev/null 2>&1 # for Codex's sandbox
npm install --silent --no-fund --no-audit -g --prefix ~/.avi-tools @openai/codex@latest >&2 &
codex=$!
claude install >/dev/null
wait $codex]]) or ""
  local result = M.run(machine, environment(machine) .. [[

set -e
rm -rf ~/.avi-cloud.new && mkdir ~/.avi-cloud.new && tar -xzf - -C ~/.avi-cloud.new
]] .. needs .. [[

missing=
for tool in nvim git tmux gh; do command -v $tool >/dev/null || missing="$missing $tool"; done
command -v codex >/dev/null || command -v claude >/dev/null || missing="$missing codex-or-claude"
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
  local ok, claude = pcall(vim.json.decode, output:match("@claude\n(.-)@github") or "")
  if ok and type(claude) == "table" and claude.loggedIn == true then
    local plan = claude.authMethod == "claude.ai" and claude.apiProvider == "firstParty"
    status.claude = plan and "plan" or "key"
  end
  if output:find("@github\nyes", 1, true) then status.github = "plan" end
  status.version = output:match("@version\n(%d+)")
  status.cloned = output:find("@cloned\nyes", 1, true) ~= nil
  return status
end

function M.status(machine)
  local result = M.run(machine, environment(machine) .. "echo @codex; codex login status 2>&1; echo @claude; claude auth status --json 2>/dev/null; "
    .. "echo @github; gh auth status >/dev/null 2>&1 && echo yes; echo @version; cat ~/.avi-cloud/version 2>/dev/null; echo @cloned; [ -d " .. M.quote(machine.dir) .. "/.git ] && echo yes; true",
    { timeout = 120000 })
  if not result.ok then return nil, "Could not reach the machine: " .. problem(result) end
  return M.parse_status(result.stdout)
end

-- The sign-in each tool offers for a machine without a browser. They run in the
-- user's terminal, and only the tool itself sees the answer.
M.logins = {
  codex = "codex login --device-auth",
  claude = "claude auth login --claudeai",
  github = "gh auth login --hostname github.com --git-protocol https && gh auth setup-git",
}

function M.login_command(machine, name)
  return M.ssh(machine, environment(machine) .. M.logins[name], true)
end

function M.clone(machine, name, email)
  local result = M.run(machine, "set -e; gh auth setup-git; mkdir -p " .. M.quote(vim.fs.dirname(machine.dir))
    .. "; git clone -q " .. M.quote("https://github.com/" .. machine.slug .. ".git") .. " " .. M.quote(machine.dir)
    .. "; cd " .. M.quote(machine.dir)
    .. (name ~= "" and "; git config user.name " .. M.quote(name) or "")
    .. (email ~= "" and "; git config user.email " .. M.quote(email) or ""), { timeout = 900000 })
  return result.ok, not result.ok and problem(result) or nil
end

-- avi's own screen, running on the machine. SSH_TTY lets Neovim copy to this
-- computer's clipboard; AVI_CLOUD makes the UI quit when it is left alone.
-- AVI_CLOUD_TAB says that an avi on this computer shows it, and listens for
-- the requests it writes to its terminal.
function M.open_command(machine)
  return M.ssh(machine, environment(machine) .. "cd " .. M.quote(machine.dir)
    .. " && export AVI_CLOUD=1 " .. (vim.env.AVI_CLOUD_TAB and "AVI_CLOUD_TAB=1 " or "")
    .. 'COLORTERM=truecolor SSH_TTY="${SSH_TTY:-$(tty)}" && exec ~/.avi-cloud/avi', true)
end

-- A workspace's browser, drawn in this terminal by kittybrowser on the machine.
-- A hidden one (the agent's) is stopped first and its page opened again, since
-- nothing can attach to a running browser. The window is a connection, which
-- keeps a Sprite awake, so it ends after 30 minutes without a key or the mouse.
function M.browser_command(machine, name, url, scale)
  return M.ssh(machine, environment(machine) .. "name=" .. M.quote(name) .. "; given=" .. M.quote(url or "")
    .. "; scale=" .. M.quote(tostring(scale)) .. [[

kb=${AVI_KB:-kb}
url=$("$kb" list 2>/dev/null | awk -F'\t' -v n="$name" '$1 == n { print $2 }')
if [ -n "$url" ]; then
  "$kb" ctl -i "$name" quit >/dev/null 2>&1
  # Chrome writes its profile for a moment after kb answers.
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    pgrep -f -- "--user-data-dir=$HOME/.kittybrowser/profiles/$name( |\$)" >/dev/null || break
    sleep 0.5
  done
fi
terminal=$(tty)
( while sleep 60; do
    "$kb" ctl -i "$name" status >/dev/null 2>&1 || exit 0
    [ $(( $(date +%s) - $(stat -c %X "$terminal") )) -lt 1800 ] || "$kb" ctl -i "$name" quit >/dev/null 2>&1
  done ) </dev/null >/dev/null 2>&1 &
set -- --scale "$scale" --name "$name"
[ -z "${url:-$given}" ] || set -- "$@" "${url:-$given}"
exec "$kb" "$@"]], true)
end

-- Work on the machine that is not on GitHub, one line each.
function M.unsaved(machine)
  local result = M.run(machine, "[ -d " .. M.quote(machine.dir) .. "/.git ] || exit 0; cd " .. M.quote(machine.dir) .. [[ || exit 1
git log --branches --not --remotes --format='commit %h %s' | head -20
git worktree list --porcelain | sed -n 's/^worktree //p' | while IFS= read -r tree; do
  [ -z "$(git -C "$tree" status --porcelain 2>/dev/null)" ] || echo "uncommitted changes in $tree"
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

return M
