-- The menu of slash commands above the composer, shown while one is being
-- typed. The composer keeps the focus; its keys drive the menu.
local M = {}
local menu -- { window, commands, text }

function M.close()
  if menu and vim.api.nvim_win_is_valid(menu.window) then vim.api.nvim_win_close(menu.window, true) end
  menu = nil
end

-- Show the commands ({ name, description }) that start with `text`, if any.
function M.update(composer_window, text, commands)
  if menu and menu.text == text then return end
  M.close()
  if text:sub(1, 1) ~= "/" then return end
  local matches = vim.tbl_filter(function(command) return vim.startswith(command.name, text) end, commands)
  if #matches == 0 then return end
  local lines, width = {}, 0
  for index, command in ipairs(matches) do
    lines[index] = string.format("  %-9s %s  ", command.name, command.description)
    width = math.max(width, vim.fn.strdisplaywidth(lines[index]))
  end
  local buffer = vim.api.nvim_create_buf(false, true)
  vim.bo[buffer].bufhidden = "wipe"
  vim.api.nvim_buf_set_lines(buffer, 0, -1, false, lines)
  local window = vim.api.nvim_open_win(buffer, false, {
    relative = "win", win = composer_window, anchor = "SW", row = -1, -- above the winbar
    col = 0, width = width, height = #lines,
    style = "minimal", border = "rounded", focusable = false,
    footer = " Tab complete · Enter run ",
  })
  vim.wo[window].cursorline = true
  menu = { window = window, commands = matches, text = text }
end

-- The highlighted command's name, or nil when the menu is closed.
function M.selected()
  return menu and menu.commands[vim.api.nvim_win_get_cursor(menu.window)[1]].name
end

function M.move(delta)
  local line = vim.api.nvim_win_get_cursor(menu.window)[1] + delta
  vim.api.nvim_win_set_cursor(menu.window, { (line - 1) % #menu.commands + 1, 0 })
end

return M
