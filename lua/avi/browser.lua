-- The shared browser: one kittybrowser (`kb`) per workspace, which the user
-- sees in a Ghostty window of its own and the agent drives with `kb ctl`.
local util = require("avi.util")
local M = {}

local function kb() return vim.env.AVI_KB or "kb" end

function M.available() return vim.fn.executable(kb()) == 1 end

-- kb takes a lowercase letter, then up to 31 of a-z, 0-9, - and _.
function M.name(workspace_id)
  return ("avi-" .. workspace_id:lower():gsub("[^a-z0-9_-]", "-")):sub(1, 32)
end

-- Whether a name and a web address are safe to pass on. They come from a
-- cloud machine, through its terminal, or from the command line.
function M.valid(name, url)
  if type(name) ~= "string" or #name > 32 or not name:match("^avi%-[a-z0-9_-]+$") then return false end
  if url == nil or url == "" then return true end
  return url:match("^https?://") ~= nil and not url:find("[%s;%c]")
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

-- "hidden" for a browser without a terminal (the agent's, on a cloud machine),
-- "shown" for one in a terminal, nil when it is not running. kb lists one per
-- line: name, page, pane ("none (headless…)" for a hidden one), id.
function M.state(name)
  for _, line in ipairs(vim.split(util.exec({ kb(), "list" }).stdout, "\n", { trimempty = true })) do
    local fields = vim.split(line, "\t")
    if fields[1] == name then return vim.startswith(fields[3] or "", "none") and "hidden" or "shown" end
  end
end

-- What avi on a cloud machine writes to its terminal to ask avi on the user's
-- computer for the browser's window.
function M.request(name, url)
  return "\27]7770;avi-browser;" .. name .. ";" .. (url or "") .. "\27\\"
end

-- The name and web address in a request, or nil for anything else. The
-- terminal may have taken the terminator off.
function M.parse_request(sequence)
  local body = sequence:gsub("\27\\$", ""):gsub("\7$", "")
  local name, url = body:match("^\27%]7770;avi%-browser;([^;]*);([^;]*)$")
  if name and M.valid(name, url) then return name, url end
end

-- Opens a Ghostty window on this computer that shows a cloud machine's
-- browser. `avi cloud` finds the machine from the directory it runs in.
function M.cloud_window_command(directory, name, url)
  local command = { vim.env.AVI_OPEN or "open", "-na", "Ghostty", "--args", "--working-directory=" .. directory, "-e",
    vim.env.AVI_ROOT .. "/avi", "cloud", "browser", name }
  command[#command + 1] = url
  return command
end

-- Returns true, or false and what to tell the user.
function M.open(name, url)
  if not M.available() then
    return false, "The shared browser needs kittybrowser. Install it with: brew install graiz/tap/kittybrowser"
  end
  if running(name) then return false, "The shared browser is already open." end
  local result = util.exec(M.window_command(name, url))
  if not result.ok then return false, "Could not open a Ghostty window: " .. vim.trim(result.stderr) end
  return true
end

-- What a session is told, as part of its standing instructions. On a cloud
-- machine there is no window to open: the agent's browser is hidden until the
-- user asks to see it.
function M.instructions(name)
  local start = vim.env.AVI_CLOUD
    and ("If it is not running, start it hidden with: `kb --headless --name %s <url>`. "
      .. "The user sees the page when they press O in avi; until then only you do. "):format(name)
    or ("If it is not running, open its window with: `%s <url>`. "):format(table.concat(M.window_command(name), " "))
  return ("A shared browser: you and the user can look at the same web page. It is kittybrowser, and this workspace's is named %s. "
    .. "The user sees it in a window of its own; you drive it from the shell with `kb ctl -i %s <command>`: `open <url>`, `text`, "
    .. "`find <text>`, `click <selector>`, `type <selector> <text>`, `screenshot --out <file>`, `console`. `kb ctl --help` lists the rest. ")
    :format(name, name) .. start
    .. "Use it when the user refers to a page you should both see, or to show them one; it is not for reading the web in general."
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
