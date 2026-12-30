-- Non-interactive commands. Run with `nvim -l`.
vim.opt.runtimepath:prepend(assert(vim.env.AVI_ROOT, "AVI_ROOT is not set"))
local client = require("avi.client")
local sidebar = require("avi.ui.sidebar")

-- print() goes to stderr under `nvim -l`; output must be pipeable.
local function say(line)
  io.stdout:write(line, "\n")
end

local function die(message)
  io.stderr:write("avi: " .. tostring(message) .. "\n")
  os.exit(1)
end

local usage = [[
Usage:
  avi                         Open the UI in the current directory
  avi new [options] <prompt>  Start a session in the background
      --codex | --claude | --gemini
                              Agent (default: from config)
      --model <id>            Model
      --plan | --ask          Start in plan or ask mode
      --no-worktree           Work in this checkout instead of a new worktree
      --base <branch>         Base branch for the worktree
  avi ls                      List sessions
  avi stop                    Stop the background process and its dev servers
  avi browser <workspace> [url]
                              Open the workspace's shared browser
  avi cloud                   Set up this project's cloud machine (see the README)
      login [codex|claude|gemini|github]
                              Sign in on the machine
      ls                      List machines, their limits and spending
      limit <dollars>         Change this machine's monthly spending limit
      rm                      Delete this project's machine
]]

local command = arg[1]
if command == "help" or command == "--help" or command == "-h" then
  io.stdout:write(usage)
  os.exit(0)
end
if command == "cloud" then
  require("avi.cloud_cli").run(vim.list_slice(arg, 2), say, die)
  os.exit(0)
end
-- Agents run `browser`, possibly in a sandbox: it never starts the process.
local connect = command == "browser" and client.attach or client.connect
local ok, err = connect()
if not ok then die(err) end

if command == "bridge" then -- on a cloud machine, for the UI
  require("avi.bridge").run()
  os.exit(0)
end

if command == "new" then
  local params = { directory = vim.env.AVI_WORKSPACE or vim.fn.getcwd() }
  local words, index = {}, 2
  while arg[index] do
    local word = arg[index]
    if word == "--codex" or word == "--claude" or word == "--gemini" then
      params.provider = word:sub(3)
    elseif word == "--plan" or word == "--ask" then
      params.mode = word:sub(3)
    elseif word == "--no-worktree" then
      params.worktree = false
    elseif word == "--model" or word == "--base" then
      index = index + 1
      params[word:sub(3)] = arg[index] or die(word .. " needs a value")
    else
      words[#words + 1] = word
    end
    index = index + 1
  end
  params.text = table.concat(words, " ")
  if vim.trim(params.text) == "" then die("Give a prompt, e.g. avi new \"fix the login redirect\"") end
  local result, start_error = client.call("start", params)
  if not result then die(start_error) end
  say(result.session .. "  started; run `avi` to follow along")
elseif command == "ls" then
  client.poll()
  local workspaces = vim.tbl_values(client.state.workspaces)
  table.sort(workspaces, function(a, b) return (a.created_at or 0) > (b.created_at or 0) end)
  for _, workspace in ipairs(workspaces) do
    if not workspace.archived_at then
      local sessions = client.sessions_of(workspace.id)
      local status = sidebar.workspace_status(workspace, sessions)
      local extra = {}
      if workspace.branch then extra[#extra + 1] = workspace.branch end
      if workspace.dev and workspace.dev.url then extra[#extra + 1] = workspace.dev.url end
      if workspace.pr then extra[#extra + 1] = workspace.pr.url end
      say(string.format("%-12s %-11s %s  %s", workspace.id, status, workspace.name or "", table.concat(extra, "  ")))
    end
  end
elseif command == "stop" then
  client.call("shutdown")
  say("Stopped the avi background process.")
elseif command == "browser" then
  local workspace = arg[2] or die("Give a workspace ID, e.g. avi browser finch")
  local result, open_error = client.call("browser_open", { workspace = workspace, url = arg[3] })
  if not result then die(open_error) end
  if not result.opened then die(result.message) end
else
  io.stderr:write(usage)
  os.exit(64)
end
os.exit(0)
