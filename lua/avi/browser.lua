-- The shared browser: one kittybrowser (`kb`) per workspace, which the user
-- sees in a Ghostty window of its own and the agent drives with `kb ctl`.
local util = require("avi.util")
local M = {}
local launching = {}

local function kb() return vim.env.AVI_KB or "kb" end

function M.available() return vim.fn.executable(kb()) == 1 end

-- kb takes a lowercase letter, then up to 31 of a-z, 0-9, - and _.
function M.name(workspace_id)
  return ("avi-" .. workspace_id:lower():gsub("[^a-z0-9_-]", "-")):sub(1, 32)
end

-- Opens a Ghostty window that runs the browser. kb is given by its full path:
-- the window does not have Homebrew on its PATH.
function M.window_command(name, url)
  local command = { vim.env.AVI_OPEN or "open", "-na", "Ghostty", "--args", "-e", vim.fn.exepath(kb()), "--name", name }
  if url and url:match("^https?://") then command[#command + 1] = url end
  return command
end

local function running(name)
  return util.exec({ kb(), "ctl", "-i", name, "status" }).ok
end

-- Returns true, or false and what to tell the user.
function M.open(name, url)
  if not M.available() then
    return false, "The shared browser needs kittybrowser. Install it with: brew install graiz/tap/kittybrowser"
  end
  if url and not url:match("^https?://") then
    return false, "The address must start with http:// or https://, not: " .. url
  end
  if running(name) then
    launching[name] = nil
    return false, "The shared browser is already open."
  end
  if launching[name] then return false, "The shared browser is opening." end
  local launch = {}
  launching[name] = launch
  local function clear()
    if launching[name] == launch then launching[name] = nil end
  end
  local result = util.exec(M.window_command(name, url))
  if not result.ok then
    clear()
    return false, "Could not open a Ghostty window: " .. vim.trim(result.stderr)
  end
  -- macOS open returns before kb can answer status.
  vim.defer_fn(clear, 3000)
  return true
end

-- What a session is told, as part of its standing instructions.
function M.instructions(workspace_id)
  if vim.uv.os_uname().sysname ~= "Darwin" or not M.available() then return nil end
  local name = M.name(workspace_id)
  local command = vim.fn.shellescape(vim.env.AVI_ROOT .. "/avi") .. " browser " .. vim.fn.shellescape(workspace_id)
  return ("A shared browser: you and the user can look at the same web page. It is kittybrowser, and this workspace's is named %s. "
    .. "The user sees it in a window of its own; you drive it from the shell with `kb ctl -i %s <command>`: `open <url>`, `text`, "
    .. "`find <text>`, `click <selector>`, `type <selector> <text>`, `screenshot --out <file>`, `console`. `kb ctl --help` lists the rest. "
    .. "If it is not running, open its window with: `%s <url>`. "
    .. "Use it when the user refers to a page you should both see, or to show them one; it is not for reading the web in general.")
    :format(name, name, command)
end

-- A workspace is gone for good: stop its browser and remove its logins, so
-- that a later workspace with the same name starts signed out.
function M.forget(name)
  local profile = (vim.env.AVI_KB_DIR or (vim.env.HOME .. "/.kittybrowser")) .. "/profiles/" .. name
  if not vim.uv.fs_stat(profile) then return end
  -- Chrome outlives kb's answer by a moment and writes its profile on the way
  -- out, so the folder is removed only once no process uses it (or after 10 s).
  local tries = 0
  local function remove()
    util.exec({ "pgrep", "-f", "--", "--user-data-dir=" .. profile .. "( |$)" }, {}, vim.schedule_wrap(function(found)
      tries = tries + 1
      if found.ok and tries < 40 then return vim.defer_fn(remove, 250) end
      vim.fn.delete(profile, "rf")
    end))
  end
  if not M.available() then return remove() end
  util.exec({ kb(), "ctl", "-i", name, "quit" }, {}, vim.schedule_wrap(remove))
end

return M
