-- The user's ChatGPT Dot: Codex's own Dot screen, running in avi's private tmux
-- server so that it stays connected while something else is shown.
local tmux = require("avi.tmux")
local util = require("avi.util")
local M = {}

M.id = "dot" -- also the tmux session's name
M.ready_ms = 20000 -- how long Codex may take to show its prompt
local menu_ms = 3000 -- and then its menu of commands

local function screen()
  return tmux.run({ "capture-pane", "-p", "-t", "=" .. M.id .. ":" })
end

local function press(...)
  tmux.run({ "send-keys", "-t", "=" .. M.id .. ":", ... })
end

-- Wait until test(text of the screen); false when it takes too long, nil when
-- Codex has ended.
local function wait_for(ms, test)
  local deadline = vim.uv.now() + ms
  while vim.uv.now() < deadline do
    local shown = screen()
    if not shown.ok then return nil end
    if test(shown.stdout) then return true end
    util.sleep(100)
  end
  return false
end

-- Codex's prompt is a line that starts with ›; so is the chosen answer of a
-- question it asks, but that one is numbered.
local function at_prompt(text)
  for line in text:gmatch("[^\n]+") do
    if vim.startswith(line, "› ") and not line:match("^› %d+%.") then return true end
  end
  return false
end

local function in_menu(text) return text:find("open your Dot conversation", 1, true) ~= nil end

-- Type /dot into a Codex that just started. An unknown command would go to the
-- model as a message, so Enter waits for Codex's menu to offer it. (Codex sends
-- a /dot given on its command line to the model too.)
local function enter_dot()
  local ready = wait_for(M.ready_ms, at_prompt)
  if ready == false then return "Codex is asking something first. Answer it, then type /dot." end
  for _ = 1, ready and 2 or 0 do -- again, in case the first keys came too early
    press("-l", "/dot")
    ready = wait_for(menu_ms, in_menu)
    if ready then return press("Enter") end
    if ready == nil then break end
    press("C-u")
  end
  if ready == nil then return "Codex closed before Dot opened. Run `codex update`, then try again." end
  return "This Codex has no Dot screen. Run `codex update`, then try again."
end

-- Make sure Codex runs, on its way to Dot. Returns true, or nil and why not.
function M.start()
  if not tmux.available() then return nil, "Dot needs tmux, which is not installed." end
  if tmux.sessions()[M.id] then return true end
  local codex = vim.fn.exepath(vim.env.AVI_CODEX or "codex")
  if codex == "" then return nil, "Dot needs Codex, which is not installed (`codex` not found)." end
  -- Codex's shared server would have to restart for this setting, interrupting
  -- whatever else it runs, and would keep it; --no-daemon leaves it alone.
  local created, why = tmux.create(M.id, util.mkdir(util.state_dir() .. "/pinned-chats"),
    { codex, "--no-daemon", "--enable", "tui_dots" })
  if not created then return nil, why end
  util.async(function()
    local problem = enter_dot()
    if problem then vim.schedule(function() vim.notify(problem, vim.log.levels.WARN) end) end
  end)
  return true
end

return M
