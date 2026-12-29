-- Whether the Command key is held. Terminals do not report a key held on its
-- own, least of all through tmux, so on macOS a helper asks the system.
local M = {}

M.command = vim.fn.has("mac") == 1 and vim.fn.executable("osascript") == 1
  and { "osascript", "-l", "JavaScript", vim.env.AVI_ROOT .. "/scripts/command-key.js" } or nil

local helper

-- Call on_change(held) when the key goes down or up, until stop().
function M.start(on_change)
  if helper or not M.command then return end
  local own = {}
  helper = own
  own.process = vim.system(M.command, {
    text = true,
    stdout = vim.schedule_wrap(function(_, data)
      local state = data and data:match("([01])\n$")
      if state and helper == own then on_change(state == "1") end
    end),
  })
end

function M.stop()
  if not helper then return end
  helper.process:kill("sigterm")
  helper = nil
end

return M
