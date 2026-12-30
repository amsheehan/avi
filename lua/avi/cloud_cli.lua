-- `avi cloud`: set up a project's cloud machine step by step, and open avi on it.
local cloud = require("avi.cloud")
local git = require("avi.git")
local M = {}

local names = { codex = "ChatGPT", claude = "Claude", github = "GitHub" }

local function ask(question)
  io.stdout:write(question .. " ")
  io.stdout:flush()
  local answer = vim.trim(io.read("*l") or ""):lower()
  return answer == "y" or answer == "yes"
end

-- Run a command in the user's terminal and return its exit status.
local function interactive(argv)
  local code
  local handle, why = vim.uv.spawn(argv[1], { args = vim.list_slice(argv, 2), stdio = { 0, 1, 2 } }, function(status) code = status end)
  if not handle then return 127, why end
  while code == nil do vim.wait(1000, function() return code ~= nil end, 20) end
  handle:close()
  return code
end

function M.run(args, say, die)
  if vim.env.AVI_CLOUD then die("This is already the cloud machine.") end
  local directory = vim.env.AVI_WORKSPACE or vim.fn.getcwd()
  local repository = git.repository(directory) and git.main_repository(directory) or nil
  local settings, unset = cloud.settings(repository)
  if not settings then die(unset) end
  local action = args[1] or "open"

  if action == "ls" then
    if not settings.fly_org then return say(settings.ssh .. "  (your own server; avi sets no spending limit)") end
    local machines, why = cloud.machines(settings.fly_org)
    if not machines then die(why) end
    for _, sprite in ipairs(machines) do
      say(("%-42s %-10s $%.2f spent this month, limit %s%s"):format(sprite.name, sprite.status or "?", sprite.spent,
        sprite.limit and ("$%.2f"):format(sprite.limit) or "none", sprite.reached and "  (reached: stopped)" or ""))
    end
    local left, problem = cloud.unclaimed(settings.fly_org, settings.monthly_cap, machines)
    return say(left and ("$%.2f of the $%s monthly cap is unclaimed."):format(math.max(0, left), settings.monthly_cap) or problem)
  end

  if not repository then die("Run this in a project's Git repository.") end
  local machine, no_machine = cloud.machine(repository, settings)
  if not machine then die(no_machine) end
  local label = machine.org and machine.name or machine.host

  local sprite
  if machine.org then
    local found, why = cloud.machines(machine.org, machine.name)
    if not found then die(why) end
    sprite = found[1]
  end

  if action == "browser" then
    local name, url = args[2], args[3]
    if not require("avi.browser").valid(name, url) then die("Give a browser's name, such as avi-finch, and optionally a web address.") end
    if machine.org and not sprite then die("This project has no cloud machine.") end
    local code, why = interactive(cloud.browser_command(machine, name, url, vim.uv.os_uname().sysname == "Darwin" and 2 or 1))
    if code == 255 then die("The connection to " .. label .. " closed.") end
    if code ~= 0 then die(why or ("The browser on " .. label .. " exited with status " .. code)) end
    return
  end

  if action == "rm" then
    if not machine.org then die("This is your own server; avi does not delete it.") end
    if not sprite then die("This project has no cloud machine.") end
    local unsaved, why = cloud.unsaved(machine)
    if not unsaved then
      say("Could not check the machine for unsaved work: " .. why)
    elseif #unsaved > 0 then
      say("Not on GitHub, and lost with the machine:\n  " .. table.concat(unsaved, "\n  "))
    end
    if not ask("Delete " .. label .. " with its conversations and sign-ins? This cannot be undone. [y/N]") then return end
    local ok, failed = cloud.destroy(machine, sprite.spent)
    if not ok then die(failed) end
    return say("Deleted " .. label .. ".")
  elseif action == "limit" then
    if not sprite then die("This project has no cloud machine with a limit.") end
    local dollars = tonumber(args[2])
    if not dollars or dollars < 1 or dollars % 1 ~= 0 then die("Give a whole number of dollars, e.g. avi cloud limit 20") end
    local all, why = cloud.machines(machine.org)
    if not all then die(why) end
    local ok, failed = cloud.change_limit(machine, dollars, settings.monthly_cap, all)
    if not ok then die(failed) end
    return say(("%s now stops at $%d a month."):format(label, dollars))
  elseif action ~= "open" and action ~= "login" then
    die("Unknown command: avi cloud " .. action)
  end

  if machine.org and not sprite then
    local all, why = cloud.machines(machine.org)
    if not all then die(why) end
    if not ask(("Create the machine %s in your Fly organization %s? Fly bills you for it: about $0.17 an hour while busy, at most $%s a month. [y/N]")
        :format(label, machine.org, settings.machine_cap)) then return end
    local limit, failed = cloud.create(machine, settings, all)
    if not limit then die(failed) end
    say(("Created %s. It stops at $%d a month."):format(label, limit))
  elseif sprite and not sprite.limit then
    die(label .. " has no spending limit. Set one with: avi cloud limit <dollars>")
  elseif sprite and sprite.reached then
    die(("%s reached its limit of $%.2f and is stopped until next month. Raise it with: avi cloud limit <dollars>"):format(label, sprite.limit))
  end

  say("Connecting to " .. label .. "…")
  local status, unreachable = cloud.status(machine)
  if not status then die(unreachable) end
  local version = require("avi.daemon").version()
  if status.version ~= version then
    say("Installing avi there…")
    local ok, why = cloud.install(machine, version)
    if not ok then die(why) end
    status = cloud.status(machine) or status
  end

  local function login(name)
    say("\nSigning in to " .. names[name] .. " on " .. label .. ":")
    interactive(cloud.login_command(machine, name))
    status = cloud.status(machine) or status
    if status[name] == "plan" then say("Signed in to " .. names[name] .. ".") end
  end
  local function refuse_keys()
    for _, name in ipairs(cloud.agents) do
      if status[name] == "key" then
        die(names[name] .. " is signed in with an API key there, which is billed by use. Sign in with your subscription: avi cloud login " .. name)
      end
    end
  end

  if action == "login" then
    local name = args[2]
    if name and not names[name] then die("Choose codex, claude or github.") end
    for _, each in ipairs(name and { name } or { "github", "codex", "claude" }) do
      if name or status[each] ~= "plan" then login(each) end
    end
    return refuse_keys()
  end

  if not status.github then login("github") end
  if not status.github then die("The machine needs GitHub to clone " .. machine.slug .. ". Try again with: avi cloud login github") end
  for _, name in ipairs(cloud.agents) do
    local none = not status.codex and not status.claude
    if not status[name] and (none or not status.cloned) and ask("Sign in to " .. names[name] .. " with your subscription? [y/N]") then login(name) end
  end
  refuse_keys()
  if not status.codex and not status.claude then die("Sign in to at least one agent: avi cloud login codex, or avi cloud login claude") end
  if not status.cloned then
    say("Cloning " .. machine.slug .. "…")
    local function identity(key) return vim.trim(git.run(repository, { "config", key }).stdout) end
    local ok, why = cloud.clone(machine, identity("user.name"), identity("user.email"))
    if not ok then die(why) end
  end
  local code, why = interactive(cloud.open_command(machine))
  if code == 255 then die("The connection to " .. label .. " closed. Work there continues; run `avi cloud` to return.") end
  if code ~= 0 then die(why or ("avi on " .. label .. " exited with status " .. code)) end
  say("Closed. Agents on " .. label .. " keep working; run `avi cloud` to return.")
end

return M
