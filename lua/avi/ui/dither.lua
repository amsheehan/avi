-- The transition between two Neovims: snow buries the screen, then sinks away
-- on the other side. Each "pixel" is one dot of a braille character, an eighth
-- of a cell, and the drift's edge is an ordered dither. Another Neovim loads
-- this file with dofile, so it must not require anything of avi's.
local M = {}

M.enabled = true
M.duration = 400    -- milliseconds for each half
M.color = "#e6edf3" -- snow
M.now = vim.uv.now
M.drift = 0.5       -- how ragged the drift's surface is
M.density = 0.10    -- how much of the air is flakes
M.fall = 1.5        -- screen heights a flake falls during one half

local bayer = { { 0, 8, 2, 10 }, { 12, 4, 14, 6 }, { 3, 11, 1, 9 }, { 15, 7, 13, 5 } }
-- A cell's eight pixels in braille's bit order: { across, down, bit }.
local dots = {
  { 0, 0, 0x01 }, { 0, 1, 0x02 }, { 0, 2, 0x04 }, { 0, 3, 0x40 },
  { 1, 0, 0x08 }, { 1, 1, 0x10 }, { 1, 2, 0x20 }, { 1, 3, 0x80 },
}

-- A number in [0, 1) that is the same in every Neovim, so that both sides of a
-- switch draw the same snow. math.random would not be.
local function hash(a, b)
  local h = bit.tobit(a * 374761 + b * 668265 + 1013904)
  h = bit.bxor(h, bit.rshift(h, 15))
  h = bit.tobit(h * 92821) -- small enough for the product to stay exact
  h = bit.bxor(h, bit.rshift(h, 13))
  h = bit.tobit(h * 48271)
  h = bit.bxor(h, bit.rshift(h, 16))
  return (h % 0x100000000) / 0x100000000
end

-- `lines` strings of `columns` characters showing the snow at `progress` (0 is
-- none, 1 is buried) with the flakes where they are at `time`.
function M.frame(columns, lines, progress, time)
  time = time or progress
  local height = 4 * lines
  local density = progress > 0 and M.density * math.min(1, progress * 2) or 0
  local heaps, falls = {}, {}
  for x = 0, 2 * columns - 1 do
    heaps[x] = hash(math.floor(x / 3), 7) -- the drift piles up three pixels wide
    falls[x] = math.floor(time * height * M.fall * (0.6 + 0.8 * hash(x, 1)))
  end

  local function snow(x, y)
    local rise = progress * (1 + M.drift)
      - M.drift * (0.5 * heaps[x] + 0.5 * bayer[y % 4 + 1][x % 4 + 1] / 16)
    return y >= height * (1 - rise) or hash(x, y - falls[x]) < density
  end

  -- Where the block is two cells wide (ambiwidth=double), all eight dots stand in.
  local full = vim.fn.strwidth("█") == 1 and "█" or "⣿"
  local frame = {}
  for line = 0, lines - 1 do
    local row = {}
    for column = 0, columns - 1 do
      local bits = 0
      for _, dot in ipairs(dots) do
        if snow(2 * column + dot[1], 4 * line + dot[2]) then bits = bits + dot[3] end
      end
      row[column + 1] = bits == 0 and " " or bits == 0xff and full or vim.fn.nr2char(0x2800 + bits)
    end
    frame[line + 1] = table.concat(row)
  end
  return frame
end

local window, buffer, timer, watch
local shown -- { progress, time } of the frame on screen
local draw

local function up()
  return window ~= nil and vim.api.nvim_win_is_valid(window)
end

-- Draw one frame, opening the float if it is not there.
function draw(progress, time)
  shown = { progress, time }
  local place = { relative = "editor", row = 0, col = 0, width = vim.o.columns, height = vim.o.lines,
    border = "none" } -- not the user's 'winborder'
  -- A float belongs to one tab page: follow the one being looked at.
  if up() and vim.api.nvim_win_get_tabpage(window) ~= vim.api.nvim_get_current_tabpage() then
    vim.api.nvim_win_close(window, true)
  end
  -- Every frame, since a colorscheme clears them.
  vim.api.nvim_set_hl(0, "AviDither", { fg = M.color })
  -- Blending would also tint the snow with the colour of the text under it, so
  -- full cells are opaque: a buried screen shows nothing of what it covers.
  vim.api.nvim_set_hl(0, "AviDitherSolid", { fg = M.color, bg = M.color, blend = 0 })
  if up() then
    vim.api.nvim_win_set_config(window, place)
  else
    buffer = vim.api.nvim_create_buf(false, true)
    vim.bo[buffer].bufhidden = "wipe"
    window = vim.api.nvim_open_win(buffer, false, vim.tbl_extend("error", place,
      { style = "minimal", focusable = false, zindex = 250, noautocmd = true }))
    vim.wo[window][0].winhighlight = "NormalFloat:AviDither"
    vim.wo[window][0].winblend = 100 -- spaces show the screen beneath
    vim.fn.matchadd("AviDitherSolid", "[█⣿]", 10, -1, { window = window })
    -- A screen held solid has no timer to redraw it.
    watch = watch or vim.api.nvim_create_autocmd({ "VimResized", "TabEnter", "ColorScheme" }, {
      callback = function()
        if up() then draw(shown[1], shown[2]) end
      end,
    })
  end
  vim.api.nvim_buf_set_lines(buffer, 0, -1, false, M.frame(vim.o.columns, vim.o.lines, progress, time))
end

local function stop()
  if timer then
    timer:stop()
    timer:close()
    timer = nil
  end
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

function M.solid()
  if not M.enabled then return end
  stop()
  draw(1, 1)
end

-- Move from one progress to another over M.duration, by the clock so that a
-- late frame skips ahead.
local function animate(from, to, time, done)
  local started = M.now()
  local mine = assert(vim.uv.new_timer())
  timer = mine
  mine:start(0, 16, vim.schedule_wrap(function()
    if timer ~= mine then return end -- a frame queued before this one was stopped
    local part = math.min(1, (M.now() - started) / M.duration)
    draw(from + (to - from) * part, time + part)
    if part == 1 then
      stop()
      done()
    end
  end))
end

-- Snow in until the screen is solid, leave it so, then call done().
function M.cover(done)
  if not M.enabled then return done() end
  stop()
  draw(0, 0)
  animate(0, 1, 0, function()
    vim.cmd.redraw() -- the solid frame must be on screen before anything else happens
    done()
  end)
end

-- Let the snow sink away from a solid screen, then call done() if given.
function M.uncover(done)
  if not M.enabled then return done and done() end
  M.solid()
  animate(1, 0, 1, function()
    M.close()
    if done then done() end
  end)
end

function M.demo()
  M.cover(function() M.uncover() end)
end

return M
