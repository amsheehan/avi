-- The user's ChatGPT Dot: Codex's own Dot screen, running in avi's private tmux
-- server so that it stays connected while something else is shown.
local tmux = require("avi.tmux")
local util = require("avi.util")
local M = {}

M.id = "dot" -- also the tmux session's name
M.name = "Dot"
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
local function summoning(text) return text:find("Summoning your Dot", 1, true) ~= nil end
local function in_dot(text) return text:find("⌃c to close", 1, true) ~= nil end
local function at_coding_prompt(text) return text:find(">_ OpenAI Codex", 1, true) ~= nil end

function M.refresh_name()
  local captured = screen()
  local name = captured.ok and in_dot(captured.stdout)
    and captured.stdout:match("for shortcuts · ([^\n]-) · ")
  if name and name ~= "" and name ~= "Dot" then
    M.name = name
  end
end

-- Codex's transcript finder can load older Dot messages as it searches.
function M.search()
  local captured = screen()
  if captured.ok and in_dot(captured.stdout) then press("F3") end
end

-- Whether Dot was reached in this Codex. Kept in tmux, which outlives avi.
-- (Earlier versions of avi wrote "open" there without checking.)
local function opened()
  return tmux.run({ "show-options", "-v", "-t", "=" .. M.id .. ":", "@avi_dot" }).stdout:find("reached", 1, true) ~= nil
end

local function set_opened()
  tmux.run({ "set-option", "-t", "=" .. M.id .. ":", "@avi_dot", "reached" })
end

-- Type /dot into a Codex that has not opened Dot yet. Returns what went wrong.
-- An unknown command would go to the model as a message, so Enter waits for
-- Codex's menu to offer it. (Codex sends a /dot given on its command line to
-- the model too.) The menu offers it before Codex can open Dot, and Codex then
-- refuses, so ask until it does.
local function enter_dot()
  local ready = wait_for(M.ready_ms, at_prompt)
  if ready == false then
    return "Codex is asking something first, such as to sign in. Answer it, then press Enter on Dot again."
  end
  if ready and in_dot(screen().stdout) then return set_opened() end
  local deadline = vim.uv.now() + M.ready_ms
  local not_offered = 0
  while ready ~= nil and not_offered < 2 do -- twice, in case the first keys came too early
    press("C-u")
    press("-l", "/dot")
    ready = wait_for(menu_ms, in_menu)
    if ready then
      press("Enter")
      ready = wait_for(1000, function(text) return summoning(text) or in_dot(text) end)
      if ready then
        ready = wait_for(M.ready_ms, function(text) return not summoning(text) end)
        if ready and not at_coding_prompt(screen().stdout) then return set_opened() end
        if ready ~= nil then return "Codex could not reach Dot. Press Enter on Dot to try again." end
      elseif ready == false and vim.uv.now() > deadline then
        return "Codex is taking long to start. Press Enter on Dot to try again."
      end
    elseif ready == false then
      not_offered = not_offered + 1
    end
  end
  if ready == nil then return "Codex closed before Dot opened. Run `codex update`, then try again." end
  tmux.kill(M.id) -- so that the next try starts the updated Codex
  return "This Codex offers no Dot screen. It needs a ChatGPT sign-in (`codex login`) and a recent version (`codex update`)."
end

local starting = false
local when_ready -- the latest on_ready; nil while nobody waits for Dot

-- Make sure Codex runs, on its way to Dot. Returns "open" when Dot is there
-- already, "starting" when `on_ready` will be called once Codex can be typed
-- into (never, if it ends first), or nil and why not. Without `on_ready`, as
-- when avi starts, problems wait to be reported until Dot is asked for.
function M.start(on_ready, quiet)
  if not tmux.available() then return nil, "Dot needs tmux, which is not installed." end
  if starting then
    if on_ready then when_ready = { callback = on_ready, quiet = quiet } end
    return "starting"
  end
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
  starting, when_ready = true, on_ready and { callback = on_ready, quiet = quiet }
  util.async(function()
    local ok, problem = pcall(enter_dot)
    starting = false
    local ready = when_ready
    when_ready = nil
    if not ready then return end
    if problem and not ready.quiet then vim.notify(ok and problem or "avi: " .. tostring(problem), vim.log.levels.WARN) end
    -- A terminal that is closing would swallow the next key.
    if tmux.sessions()[M.id] and (not problem or not ready.quiet) then ready.callback() end
  end)
  return "starting"
end

return M
