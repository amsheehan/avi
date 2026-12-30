-- macOS notifications, sent by a small aVi.app so they carry its icon and name.
local util = require("avi.util")
local M = {}

function M.send(text)
  local directory = util.mkdir(util.state_dir())
  -- lockf: two notifications at once must not both make the app.
  pcall(vim.system, {
    "lockf", "-k", directory .. "/notifier.lock",
    "sh", vim.env.AVI_ROOT .. "/scripts/notify.sh", directory .. "/aVi.app", text,
  }, {}, function(result)
    if result.code == 0 then return end
    local script = "display notification " .. vim.json.encode(text) .. ' with title "aVi"'
    pcall(vim.system, { "osascript", "-e", script }, {}, function() end)
  end)
end

return M
