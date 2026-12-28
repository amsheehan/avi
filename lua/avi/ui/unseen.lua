-- No prompts while no screen is attached. Neovim (0.13) crashes when a message
-- waits at "Press ENTER" as a screen attaches, and one that waits at
-- "-- More --" answers nobody until a key is pressed. Messages still go to
-- :messages. Another Neovim loads this file with dofile, so it must not require
-- anything of avi's.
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

return M
