-- The welcome screen: the logo and the keys to get going.
local motion = require("avi.ui.motion")
local M = {}

local namespace = vim.api.nvim_create_namespace("avi-welcome")
local shown -- { buffer, pad }: where the logo was last drawn, if it fitted
local art = {
  [[                          .::.]],
  [[                        .::::::.]],
  [[                        ::::::::]],
  [[                ###############  ::  ###############]],
  [[               ###############  ::  ###############]],
  [[                   |#######|  :::::  /#######/]],
  [[              .::  |#######|  ::::  /#######/]],
  [[            .::::  |#######|  :::  /#######/]],
  [[          .::::::  |#######|  ::  /#######/]],
  [[        .::::::::  |#######|     /#######/  :::.]],
  [[      .::::::::::  |#######|    /#######/  ::::::.]],
  [[    .::::::::::::  |#######|   /#######/  :::::::::.]],
  [[  .::::::::::::::  |#######|  /#######/   .@@.  :::::.]],
  [[  '::::::::::::::  |#######| /#######/   @@@@@@  ::::']],
  [[    '::::::::::::  |################/     '@@'  :::']],
  [[      '::::::::::  |###############/  :::::::::::']],
  [[      .@@@@@@@@.   |##############/    @@@@@@@]],
  [[      '@@@@@@@@@   |#############/     '@@@@@']],
  [[           @@@@'   |############/  ::::  @@@@]],
  [[    .@@@@@@@@@@    |###########/  ::::  @@@@']],
  [[    @@@@'  @@@@    |##########/  :::::  @@@@]],
  [[   @@@@.  @@@@'    |#########/  :::::  @@@@']],
  [[   '@@@@@@@@@@@    |########/  ::::'  @@@@@@@@]],
  [[                      '::::::::::']],
  [[                        '::::::']],
  [[                          '::']],
}

-- Each run of characters in the art belongs to one part of the logo.
local function art_group(run)
  if run:find("@", 1, true) then return "AviLogoLetters" end
  if run:find("#", 1, true) then return "AviLogoV" end
  return "AviLogoDiamond"
end

-- Draw into `buffer` for a window of the given size. `entries` are
-- { key, label } pairs. The art is left out when it does not fit.
function M.draw(buffer, width, height, entries)
  local lines, marks = {}, {}
  local function add(text, group, from)
    lines[#lines + 1] = text
    if group then marks[#marks + 1] = { #lines - 1, from or 0, group } end
  end
  local art_width = 0
  for _, line in ipairs(art) do art_width = math.max(art_width, vim.fn.strdisplaywidth(line)) end
  local spaced = height >= #art + 2 * #entries + 4
  local with_art = width >= art_width + 2 and height >= #art + #entries + 4
  add("")
  shown = nil
  if with_art then
    local pad = string.rep(" ", math.floor((width - art_width) / 2))
    shown = { buffer = buffer, pad = #pad }
    for _, line in ipairs(art) do
      add(pad .. line)
      for from, run in lines[#lines]:gmatch("()(%S+)") do
        marks[#marks + 1] = { #lines - 1, from - 1, art_group(run), from - 1 + #run }
      end
    end
    add("")
  else
    add(string.rep(" ", math.max(2, math.floor((width - 3) / 2))) .. "avi", "AviTitle")
    add("")
  end
  local menu_width = math.min(44, math.max(24, width - 4))
  local pad = string.rep(" ", math.max(2, math.floor((width - menu_width) / 2)))
  for _, entry in ipairs(entries) do
    local key, label = entry[1], entry[2]
    local text = pad .. label .. string.rep(" ", math.max(2, menu_width - vim.fn.strdisplaywidth(label) - #key))
    add(text .. key, "AviAccent", #text)
    if spaced then add("") end
  end
  vim.bo[buffer].modifiable = true
  vim.api.nvim_buf_set_lines(buffer, 0, -1, false, lines)
  vim.bo[buffer].modifiable = false
  vim.api.nvim_buf_clear_namespace(buffer, namespace, 0, -1)
  for _, mark in ipairs(marks) do
    vim.api.nvim_buf_set_extmark(buffer, namespace, mark[1], mark[2], { end_col = mark[4] or #lines[mark[1] + 1], hl_group = mark[3] })
  end
end

-- Light up the logo in `buffer`, once: a bright edge crosses it from the top
-- left, and what it has not reached yet is dim. The keys work meanwhile.
function M.light_up(buffer)
  if not motion.enabled then return end
  local duration, edge, slant = 1100, 14, 1.6
  local reach = 0
  for row, line in ipairs(art) do reach = math.max(reach, #line + row * slant) end
  local started = motion.now()
  local timer = vim.uv.new_timer()
  local function paint()
    if timer:is_closing() then return end
    local valid = vim.api.nvim_buf_is_valid(buffer)
    if valid then vim.api.nvim_buf_clear_namespace(buffer, motion.namespace, 0, -1) end
    local progress = (motion.now() - started) / duration
    if not valid or progress >= 1 or not shown or shown.buffer ~= buffer then return timer:close() end
    local head = progress * (reach + 2 * edge) - edge
    for row, line in ipairs(art) do
      for from, run in line:gmatch("()(%S+)") do
        local group = art_group(run)
        for column = from, from + #run - 1 do
          local ahead = (column + row * slant - head) / edge
          local tint = ahead > 0 and motion.tint(group, "dim", 0.8 * math.min(1, ahead))
            or motion.tint(group, "bright", 0.8 * math.max(0, 1 + ahead))
          if tint ~= group then
            -- Row 1 of the art is on the second line of the buffer.
            pcall(vim.api.nvim_buf_set_extmark, buffer, motion.namespace, row, shown.pad + column - 1, {
              end_col = shown.pad + column, hl_group = tint, priority = 5000,
            })
          end
        end
      end
    end
  end
  paint()
  if not timer:is_closing() then timer:start(40, 40, vim.schedule_wrap(paint)) end
end

return M
