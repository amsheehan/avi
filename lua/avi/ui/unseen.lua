-- While no screen is attached: no prompts, and an end to it once the terminal is
-- gone for good. Neovim (0.13) crashes when a message waits at "Press ENTER" as
-- a screen attaches, and one that waits at "-- More --" answers nobody until a
-- key is pressed. Messages still go to :messages. Another Neovim loads this file
-- with dofile, so it must not require anything of avi's.
local M = {}

local kept -- the user's own options, while they are replaced

-- From before a switch: a prompt that starts during it would still be waiting
-- once the screen is gone.
function M.hold()
  if kept then return end
  kept = { messagesopt = vim.o.messagesopt, more = vim.o.more }
  vim.o.messagesopt = kept.messagesopt:gsub("hit%-enter", "wait:0"):gsub("wait:%d+", "wait:0")
  vim.o.more = false
end

function M.release()
  if not kept then return end
  vim.o.messagesopt, vim.o.more = kept.messagesopt, kept.more
  kept = nil
end

function M.setup()
  local group = vim.api.nvim_create_augroup("AviUnseen", {})
  vim.api.nvim_create_autocmd("UILeave", { group = group, callback = function()
    if #vim.api.nvim_list_uis() > 0 then return end
    M.hold()
    -- The terminal was closed on a prompt.
    if vim.api.nvim_get_mode().mode == "r" then vim.api.nvim_input("<CR>") end
  end })
  vim.api.nvim_create_autocmd("UIEnter", { group = group, callback = M.release })
end

-- End whatever waits for a key, without running the user's mapping of Escape.
function M.escape()
  vim.api.nvim_feedkeys("\27", "n", false)
end

local timer = vim.uv.new_timer()

-- Call `lost` when no screen is attached and the terminal is gone too: its
-- client, the process `client`, has ended. Neovim itself keeps running then,
-- once it has switched. Called again every 2 s until M.unwatch().
function M.watch(client, lost)
  local waiting = false
  timer:start(2000, 2000, function()
    if vim.uv.kill(client, 0) == 0 then return end
    -- What was scheduled last time has not run: Neovim is busy, or waits at
    -- "-- More --" for a key that nobody is left to press.
    if waiting then
      if vim.api.nvim_get_mode().mode == "rm" then vim.api.nvim_input("<Esc>") end
      return
    end
    waiting = true
    vim.schedule(function()
      -- Neovim refuses to quit while a mapping waits for a key.
      if #vim.api.nvim_list_uis() == 0 and not pcall(lost) then M.escape() end
      waiting = false
    end)
  end)
end

function M.unwatch() timer:stop() end

return M
