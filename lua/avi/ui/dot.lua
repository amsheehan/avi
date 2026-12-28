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

-- Whether Dot was reached in this Codex. Kept in tmux, which outlives avi.
local function opened()
  return tmux.run({ "show-options", "-v", "-t", "=" .. M.id .. ":", "@avi_dot" }).stdout:find("open", 1, true) ~= nil
end

-- Type /dot into a Codex that has not opened Dot yet. Returns what went wrong.
-- An unknown command would go to the model as a message, so Enter waits for
-- Codex's menu to offer it. (Codex sends a /dot given on its command line to
-- the model too.)
local function enter_dot()
  local ready = wait_for(M.ready_ms, at_prompt)
  if ready == false then
    return "Codex is asking something first, such as to sign in. Answer it, then press Enter on Dot again."
  end
  for _ = 1, ready and 2 or 0 do -- again, in case the first keys came too early
    press("C-u")
    press("-l", "/dot")
    ready = wait_for(menu_ms, in_menu)
    if ready then
      press("Enter")
      tmux.run({ "set-option", "-t", "=" .. M.id .. ":", "@avi_dot", "open" })
      return
    end
    if ready == nil then break end
  end
  if ready == nil then return "Codex closed before Dot opened. Run `codex update`, then try again." end
  tmux.kill(M.id) -- so that the next try starts the updated Codex
  return "This Codex offers no Dot screen. It needs a ChatGPT sign-in (`codex login`) and a recent version (`codex update`)."
end

local starting = false

-- Make sure Codex runs, on its way to Dot. Returns "open" when Dot is there
-- already, "starting" when `on_ready` will be called once Codex can be typed
-- into (never, if it ends first), or nil and why not.
function M.start(on_ready)
  if not tmux.available() then return nil, "Dot needs tmux, which is not installed." end
  if starting then return "starting" end
  if not tmux.sessions()[M.id] then
    local codex = vim.fn.exepath(vim.env.AVI_CODEX or "codex")
    if codex == "" then return nil, "Dot needs Codex, which is not installed (`codex` not found)." end
    -- Codex's shared server would have to restart for this setting, interrupting
    -- whatever else it runs, and would keep it; --no-daemon leaves it alone.
    local created, why = tmux.create(M.id, util.chats_dir(), { codex, "--no-daemon", "--enable", "tui_dots" })
    if not created then return nil, why end
  elseif opened() then
    return "open"
  end
  starting = true
  util.async(function()
    local ok, problem = pcall(enter_dot)
    starting = false
    if problem then vim.notify(ok and problem or "avi: " .. tostring(problem), vim.log.levels.WARN) end
    -- A terminal that is closing would swallow the next key.
    if tmux.sessions()[M.id] then on_ready() end
  end)
  return "starting"
end

return M
