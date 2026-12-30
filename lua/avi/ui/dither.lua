-- The transition between two Neovims: the aVi logo put through a retro
-- computer's dither until the screen is a solid mosaic, then played back on the
-- other side. Each "pixel" is one dot of a braille character, and each cell of
-- two characters has one ink. Another Neovim loads this file with dofile, so it
-- must not require anything of avi's.
local M = {}

M.enabled = true
M.duration = 450 -- milliseconds for the whole switch, half on each side
M.zoom = 0.06    -- how much the logo grows during each half
M.size = 0.72    -- the logo's height as a share of the screen's
M.palette = {
  red = "#c81e1e", green = "#2db42d", yellow = "#c8b428",
  blue = "#1428c8", magenta = "#c832c8", white = "#d7d7d7",
}
M.now = vim.uv.now

local function group(color) return "AviDither" .. color:sub(1, 1):upper() .. color:sub(2) end

-- The logo's parts, from the characters it is drawn with: 1 the diamond, 2 the
-- V, 3 the letters. Found from this file's path, as dofile gives no other clue.
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h:h:h")
local art = vim.fn.readfile(root .. "/assets/logo.txt")
while art[#art] and art[#art]:match("^%s*$") do art[#art] = nil end
local art_width, art_height = 0, #art
for _, line in ipairs(art) do art_width = math.max(art_width, #line) end
local parts = {} -- parts[y * art_width + x], counting from 0
for y, line in ipairs(art) do
  for x = 1, #line do
    local character = line:sub(x, x)
    parts[(y - 1) * art_width + x - 1] = character:match("[.:']") and 1
      or character:match("[#|/]") and 2 or character == "@" and 3 or nil
  end
end
local inks = { group("green"), group("white"), group("yellow") } -- by part
local patches = vim.tbl_map(group, { "red", "blue", "magenta", "blue", "red", "magenta" })

local bayer = { { 0, 8, 2, 10 }, { 12, 4, 14, 6 }, { 3, 11, 1, 9 }, { 15, 7, 13, 5 } }
-- A character's pixels in braille's bit order, by row then column.
local dots = { { 0x01, 0x08 }, { 0x02, 0x10 }, { 0x04, 0x20 }, { 0x40, 0x80 } }
local braille = {}
for bits = 1, 255 do braille[bits] = vim.fn.nr2char(0x2800 + bits) end

-- A flat cell's character. Where the block is two cells wide
-- (ambiwidth=double), all eight dots stand in.
local function block() return vim.fn.strwidth("█") == 1 and "█" or braille[255] end

-- (a * b) mod 2^32 without losing the low bits to a double's rounding.
local function multiply(a, b)
  return (a * (b % 0x10000) + (a * math.floor(b / 0x10000)) % 0x10000 * 0x10000) % 0x100000000
end

-- A number in [0, 1) that is the same in every Neovim, so that both sides of a
-- switch draw the same mosaic. math.random would not be.
local function hash(a, b)
  local h = (multiply(a, 374761393) + multiply(b, 668265263)) % 0x100000000
  h = multiply(bit.bxor(h, bit.rshift(h, 13)) % 0x100000000, 1274126177)
  return bit.band(bit.bxor(h, bit.rshift(h, 16)), 0xffff) / 0x10000
end

-- Smooth value noise: the hash at whole numbers, eased between them.
local function noise(x, y)
  local x0, y0 = math.floor(x), math.floor(y)
  local fx, fy = x - x0, y - y0
  fx, fy = fx * fx * (3 - 2 * fx), fy * fy * (3 - 2 * fy)
  local a, b = hash(x0, y0), hash(x0 + 1, y0)
  local c, d = hash(x0, y0 + 1), hash(x0 + 1, y0 + 1)
  return (a + (b - a) * fx) * (1 - fy) + (c + (d - c) * fx) * fy
end

-- How near the logo every part of the screen is, on a grid of logo characters
-- from (left, top) that covers it: 1 on the logo, 0 at the farthest point. Two
-- chamfer passes each way; a logo character is half as wide as it is tall.
local function nearness(left, top, width, height)
  local d = {}
  for y = 0, height - 1 do
    for x = 0, width - 1 do
      local ax, ay = x + left, y + top
      local on = ax >= 0 and ax < art_width and ay >= 0 and ay < art_height and parts[ay * art_width + ax]
      d[y * width + x] = on and 0 or math.huge
    end
  end
  local function pass(first, last, step)
    for y = first.y, last.y, step do
      for x = first.x, last.x, step do
        local at = y * width + x
        local v = d[at]
        local px, py = x - step, y - step -- the neighbours already visited
        local across, down = px >= 0 and px < width, py >= 0 and py < height
        if across then v = math.min(v, d[at - step] + 0.5) end
        if down then
          local above = at - step * width
          v = math.min(v, d[above] + 1)
          if across then v = math.min(v, d[above - step] + 1.12) end
          if x + step >= 0 and x + step < width then v = math.min(v, d[above + step] + 1.12) end
        end
        d[at] = v
      end
    end
  end
  local near, far = { x = 0, y = 0 }, { x = width - 1, y = height - 1 }
  for _ = 1, 2 do
    pass(near, far, 1)
    pass(far, near, -1)
  end
  local most = 0
  for at = 0, width * height - 1 do most = math.max(most, d[at]) end
  for at = 0, width * height - 1 do d[at] = 1 - d[at] / most end
  return d
end

-- Add bytes first to last of a row to the runs, joining them to the run they
-- follow if that has the same ink.
local function extend(runs, row, first, last, ink)
  local run = runs[#runs]
  if run and run[1] == row and run[3] == first and run[4] == ink then
    run[3] = last
  else
    runs[#runs + 1] = { row, first, last, ink }
  end
end

-- `lines` strings of `columns` characters showing the dither at `progress` (0 is
-- nothing, 1 is the solid mosaic) with the zoom where it is at `time`, and the
-- ink of each run as { row, start_byte, end_byte, group }. Last come the runs
-- of flat cells alone, which the characters do not tell apart where a block is
-- two cells wide.
function M.frame(columns, lines, progress, time)
  time = time or progress
  local bias = -1 + 2 * progress * progress * (3 - 2 * progress) -- Threshold Bias
  local flat = math.max(0, math.min(1, (progress - 0.45) / 0.5)) -- Flat Areas

  -- Screen rows per logo row (and columns per logo column), the logo centred.
  local s = M.size * lines / art_height * (1 + M.zoom * time)
  local ox, oy = (columns - art_width * s) / 2, (lines - art_height * s) / 2
  local left, top = math.floor(-ox / s) - 1, math.floor(-oy / s) - 1
  local width, height = math.ceil(columns / s) + 3, math.ceil(lines / s) + 3
  local value = nearness(left, top, width, height)

  -- Where each column and row of pixels falls, in logo characters.
  local xs, ys = {}, {}
  for px = 0, 2 * columns - 1 do xs[px] = math.floor(((px + 0.5) / 2 - ox) / s) end
  for py = 0, 4 * lines - 1 do ys[py] = math.floor(((py + 0.5) / 4 - oy) / s) end

  local full = block()
  local text, marks, flats = {}, {}, {}
  for line = 0, lines - 1 do
    local row, byte = {}, 0
    for cell = 0, columns - 1, 2 do
      local last = math.min(cell + 1, columns - 1)
      local masks, under, met, on = {}, { 0, 0, 0 }, {}, 0
      for column = cell, last do
        local mask = 0
        for dy = 0, 3 do
          local py = 4 * line + dy
          local iy = ys[py]
          for dx = 0, 1 do
            local px = 2 * column + dx
            local ix = xs[px]
            local part = ix >= 0 and ix < art_width and iy >= 0 and iy < art_height and parts[iy * art_width + ix]
            if part then
              if under[part] == 0 then met[#met + 1] = part end
              under[part] = under[part] + 1
            end
            local at = (iy - top) * width + ix - left
            if value[at] + bias > (bayer[py % 4 + 1][px % 4 + 1] + 0.5) / 16 then
              mask = mask + dots[dy + 1][dx + 1]
              on = on + 1
            end
          end
        end
        masks[#masks + 1] = mask
      end
      local solid = flat > 0 and on >= #masks * 8 * (1 - 0.7 * flat)

      -- The part under most of the cell's pixels, if at least a third of them.
      -- Of two that are even, the one met first.
      local most = met[1]
      for _, part in ipairs(met) do
        if under[part] > under[most] then most = part end
      end
      local ink = most and under[most] * 3 >= #masks * 8 and inks[most]
        or patches[1 + math.floor(noise(cell / 2 / 7, line / 7) * 5.999)]

      for _, mask in ipairs(masks) do
        local character = solid and full or braille[mask] or " "
        row[#row + 1] = character
        if character ~= " " then extend(marks, line, byte, byte + #character, ink) end
        if solid then extend(flats, line, byte, byte + #character, ink) end
        byte = byte + #character
      end
    end
    text[line + 1] = table.concat(row)
  end
  return text, marks, flats
end

local namespace = vim.api.nvim_create_namespace("avi_dither")
local window, buffer, timer, watch
local pending -- what to call at the end of the running animation
local shown -- { progress, time } of the frame on screen
local show

local function up()
  return window ~= nil and vim.api.nvim_win_is_valid(window)
end

-- Draw one frame, opening the float if it is not there.
local function draw(progress, time)
  shown = { progress, time }
  local place = { relative = "editor", row = 0, col = 0, width = vim.o.columns, height = vim.o.lines,
    border = "none" } -- not the user's 'winborder'
  -- A float belongs to one tab page: follow the one being looked at.
  if up() and vim.api.nvim_win_get_tabpage(window) ~= vim.api.nvim_get_current_tabpage() then
    vim.api.nvim_win_close(window, true)
  end
  -- Every frame, since a colorscheme clears them. Blending would mix an ink with
  -- the colour of the text under it, so what is drawn is opaque, on the editor's
  -- own background. A flat cell has its ink behind it too, to leave no gaps.
  vim.api.nvim_set_hl(0, "AviDither", { bg = vim.api.nvim_get_hl(0, { name = "Normal", link = false }).bg })
  for color, value in pairs(M.palette) do
    vim.api.nvim_set_hl(0, group(color), { fg = value, blend = 0 })
    vim.api.nvim_set_hl(0, group(color) .. "Solid", { fg = value, bg = value, blend = 0 })
  end
  if up() then
    vim.api.nvim_win_set_config(window, place)
  else
    buffer = vim.api.nvim_create_buf(false, true)
    vim.bo[buffer].bufhidden = "wipe"
    window = vim.api.nvim_open_win(buffer, false, vim.tbl_extend("error", place,
      { style = "minimal", focusable = false, zindex = 250, noautocmd = true }))
    vim.wo[window][0].winhighlight = "NormalFloat:AviDither"
    vim.wo[window][0].winblend = 100 -- spaces show the screen beneath
    -- A screen held solid has no timer to redraw it.
    watch = watch or vim.api.nvim_create_autocmd({ "VimResized", "TabEnter", "ColorScheme" }, {
      -- In a group, or a bare "autocmd!" in a user's configuration would delete it.
      group = vim.api.nvim_create_augroup("AviDither", {}),
      callback = function()
        if up() and not show(shown[1], shown[2]) then M.close() end
      end,
    })
  end
  local text, marks, flats = M.frame(vim.o.columns, vim.o.lines, progress, time)
  vim.api.nvim_buf_clear_namespace(buffer, namespace, 0, -1)
  vim.api.nvim_buf_set_lines(buffer, 0, -1, false, text)
  local function ink(runs, suffix, priority)
    for _, run in ipairs(runs) do
      vim.api.nvim_buf_set_extmark(buffer, namespace, run[1], run[2],
        { end_col = run[3], hl_group = run[4] .. suffix, priority = priority })
    end
  end
  ink(marks, "", 100)
  ink(flats, "Solid", 101) -- on top
end

-- Draw, or say why not and return false. Later, as a plugin's vim.notify can fail too.
function show(progress, time)
  local ok, err = pcall(draw, progress, time)
  if not ok then
    vim.schedule(function() vim.notify("The transition failed: " .. err, vim.log.levels.ERROR) end)
  end
  return ok
end

-- What waits for the end of an animation is called also when something else takes its
-- place: with true, and only once that has started.
local function stop()
  if timer then
    timer:stop()
    timer:close()
    timer = nil
  end
  local done = pending
  pending = nil
  if done then vim.schedule(function() done(true) end) end
end

function M.covered() return up() end

function M.close()
  stop()
  if up() then vim.api.nvim_win_close(window, true) end
  window = nil
  if watch then
    vim.api.nvim_del_autocmd(watch)
    watch = nil
  end
end

-- Returns whether the screen is solid now.
function M.solid()
  if not M.enabled then return false end
  stop()
  if show(1, 1) then return true end
  pcall(M.close)
  return false
end

-- Move from one progress to another over half of M.duration, by the clock so
-- that a late frame skips ahead, then call finish() and done(). After an error the
-- overlay goes and done() is called all the same.
local function animate(from, to, time, finish, done)
  local started = M.now()
  local mine = assert(vim.uv.new_timer())
  timer, pending = mine, done
  mine:start(0, 16, vim.schedule_wrap(function()
    if timer ~= mine then return end -- a frame queued before this one was stopped
    local part = math.min(1, (M.now() - started) / (M.duration / 2))
    local ok = show(from + (to - from) * part, time + part)
    if ok and part < 1 then return end
    pending = nil
    stop()
    pcall(ok and finish or M.close)
    if done then done() end
  end))
end

-- Dither in until the screen is solid, leave it so, then call done(). Whatever happens
-- to the transition, done is called once: with true when it was interrupted.
function M.cover(done)
  if not M.enabled then return done and done() end
  stop()
  if not show(0, 0) then
    pcall(M.close)
    return done and done()
  end
  animate(0, 1, 0, vim.cmd.redraw, done) -- the solid frame must be on screen before anything else happens
end

-- Dither a solid screen away, then call done() if given, as M.cover does.
function M.uncover(done)
  if not M.solid() then return done and done() end
  animate(1, 0, 1, M.close, done)
end

function M.demo()
  M.cover(function(interrupted)
    if not interrupted then M.uncover() end
  end)
end

return M
