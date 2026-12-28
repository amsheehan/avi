local t = require("helpers")
local dither = require("avi.ui.dither")
local T = {}

-- Change a module value or option for one test only.
local function set(owner, name, value)
  local before = owner[name]
  t.defer(function() owner[name] = before end)
  owner[name] = value
end

local clock
-- A screen full of "x" and a clock the test moves by hand.
local function screen()
  set(dither, "now", function() return clock end)
  clock = 1000
  t.defer(dither.close)
  local buffer = vim.api.nvim_create_buf(false, true)
  local lines = {}
  for row = 1, vim.o.lines do lines[row] = string.rep("x", vim.o.columns) end
  vim.api.nvim_buf_set_lines(buffer, 0, -1, false, lines)
  vim.api.nvim_win_set_buf(0, buffer)
  vim.o.laststatus, vim.o.cmdheight = 0, 0
  t.defer(function() vim.o.laststatus, vim.o.cmdheight = 2, 1 end)
end

-- How many screen cells show `character`, out of all of them.
local function cells(character)
  vim.cmd("redraw")
  vim.cmd("redraw") -- headless, the first can leave the command line's row behind
  local count = 0
  for row = 1, vim.o.lines do
    for column = 1, vim.o.columns do
      if vim.fn.screenstring(row, column) == character then count = count + 1 end
    end
  end
  return count, vim.o.lines * vim.o.columns
end

local function all(character)
  local count, total = cells(character)
  return count == total
end

local function characters(line) return vim.fn.split(line, "\\zs") end

local function braille(character)
  local code = vim.fn.char2nr(character)
  return code >= 0x2801 and code <= 0x28fe
end

function T.a_frame_goes_from_empty_to_solid()
  t.eq({ "    ", "    " }, dither.frame(4, 2, 0))
  t.eq({ "████", "████" }, dither.frame(4, 2, 1))
  local half = table.concat(dither.frame(40, 8, 0.5))
  t.ok(half:find("█", 1, true) and half:find(" ", 1, true), "half way is a mix")
end

function T.pixels_are_an_eighth_of_a_cell()
  local found = false
  local frame = dither.frame(40, 8, 0.3)
  t.eq(8, #frame)
  for _, line in ipairs(frame) do
    t.eq(40, vim.fn.strchars(line))
    for _, character in ipairs(characters(line)) do
      if braille(character) then
        found = true
      else
        t.ok(character == " " or character == "█", "unexpected " .. character)
      end
    end
  end
  t.ok(found, "some cells are partly filled")
end

function T.the_drift_rises_from_the_bottom_and_only_grows()
  set(dither, "density", 0) -- flakes move, so only the drift can only grow
  local full = {}
  for step = 1, 10 do
    local frame = vim.tbl_map(characters, dither.frame(40, 8, step / 10))
    local top, bottom = 0, 0
    for column = 1, 40 do
      if frame[1][column] == "█" then top = top + 1 end
      if frame[8][column] == "█" then bottom = bottom + 1 end
    end
    t.ok(bottom >= top, "the drift rises from the bottom")
    for row = 1, 8 do
      for column = 1, 40 do
        local key = row .. ":" .. column
        if full[key] then t.eq("█", frame[row][column], "cell " .. key .. " stays full") end
        full[key] = frame[row][column] == "█" or nil
      end
    end
  end
end

local function top_rows(frame) return frame[1] .. frame[2] end

function T.flakes_fall_above_the_drift()
  local flakes, spaces = 0, 0
  for _, character in ipairs(characters(top_rows(dither.frame(40, 8, 0.2)))) do
    if braille(character) then flakes = flakes + 1 end
    if character == " " then spaces = spaces + 1 end
  end
  t.ok(flakes > 0, "some flakes")
  t.ok(spaces > 40, "mostly air")
  t.ok(top_rows(dither.frame(40, 8, 0.2, 0.2)) ~= top_rows(dither.frame(40, 8, 0.2, 0.25)), "they move")
  set(dither, "density", 0)
  t.eq(string.rep(" ", 80), top_rows(dither.frame(40, 8, 0.2)))
end

function T.a_frame_is_the_same_every_time_it_is_asked_for()
  t.eq(dither.frame(40, 8, 0.37, 0.9), dither.frame(40, 8, 0.37, 0.9))
end

function T.cover_ends_solid_and_uncover_clears_and_both_call_back()
  screen()
  local windows = #vim.api.nvim_list_wins()
  local calls = 0
  dither.cover(function() calls = calls + 1 end)
  clock = 1000 + dither.duration / 2
  vim.wait(50)
  t.eq(0, calls, "not before it is solid")
  clock = 1000 + dither.duration
  t.wait(function() return calls == 1 end, 1000, "cover calls back")
  t.ok(all("█"), "solid")
  t.ok(dither.covered())

  clock = 2000
  local uncovered = 0
  dither.uncover(function() uncovered = uncovered + 1 end)
  t.ok(all("█"), "uncovering starts solid")
  clock = 2000 + dither.duration
  t.wait(function() return uncovered == 1 end, 1000, "uncover calls back")
  t.ok(all("x"), "the screen is back")
  t.ok(not dither.covered())
  t.eq(windows, #vim.api.nvim_list_wins())
  vim.wait(50)
  t.eq({ 1, 1 }, { calls, uncovered }, "each callback ran once")
end

-- A Neovim on a real terminal, a tmux server of the test's own. Only there is
-- the float blended with the screen: headless, screenstring reads the float's
-- cells alone.
local function terminal()
  local dir = t.tmp()
  t.write(dir .. "/init.lua", ([[
    vim.opt.runtimepath:prepend(%q)
    vim.o.termguicolors, vim.o.laststatus, vim.o.cmdheight = true, 0, 0
    vim.api.nvim_set_hl(0, "Normal", { fg = "#ff0000", bg = "#000000" })
    local lines = {}
    for row = 1, 24 do lines[row] = string.rep("x", 80) end
    vim.api.nvim_buf_set_lines(0, 0, -1, false, lines)
  ]]):format(vim.env.AVI_ROOT))
  local function tmux(...)
    local result = vim.system({ "tmux", "-S", dir .. "/tmux", "-f", "/dev/null", ... }, { text = true }):wait()
    t.eq(0, result.code, result.stderr)
    return result.stdout
  end
  tmux("new-session", "-d", "-x", "80", "-y", "24", "env -u VIMRUNTIME -u NVIM -u NVIM_LOG_FILE "
    .. vim.fn.shellescape(vim.v.progpath) .. " -i NONE -u " .. vim.fn.shellescape(dir .. "/init.lua") .. " --listen " .. vim.fn.shellescape(dir .. "/nvim"))
  t.defer(function() tmux("kill-server") end)
  local channel = t.wait(function()
    local ok, id = pcall(vim.fn.sockconnect, "pipe", dir .. "/nvim", { rpc = true })
    return ok and id > 0 and id
  end, 5000, "the other Neovim did not start")
  return {
    lua = function(code) return vim.rpcrequest(channel, "nvim_exec_lua", code, {}) end,
    screen = function(...) return (tmux("capture-pane", "-p", ...):gsub("\n$", "")) end,
  }
end

function T.on_a_terminal_the_screen_shows_through_until_the_snow_is_solid()
  if vim.fn.executable("tmux") ~= 1 then return end
  set(vim.env, "VIMRUNTIME", "/nonexistent") -- as inside an avi session, only worse
  local ui = terminal()
  local text = (string.rep("x", 80) .. "\n"):rep(24):sub(1, -2)
  local solid = (string.rep("█", 80) .. "\n"):rep(24):sub(1, -2)
  t.wait(function() return ui.screen() == text end, 5000, "the text is drawn")
  ui.lua([[
    dither = require("avi.ui.dither")
    clock = 1000
    dither.now = function() return clock end
    dither.cover(function() end)
    clock = 1000 + dither.duration / 2
  ]])
  t.wait(function()
    local screen = ui.screen()
    return screen:find("x", 1, true) and screen ~= text
  end, 5000, "half way, the screen shows through in places")
  ui.lua("clock = 1000 + dither.duration")
  t.wait(function() return ui.screen() == solid end, 5000, "solid")
  -- Solid snow is one colour, whatever text is buried under it.
  local colors = {}
  for color in ui.screen("-e"):gmatch("38;2;(%d+;%d+;%d+)") do colors[color] = true end
  t.eq({ "230;237;243" }, vim.tbl_keys(colors))
  ui.lua("clock = 2000; dither.uncover(); clock = 2000 + dither.duration")
  t.wait(function() return ui.screen() == text end, 5000, "the screen is back")
end

function T.the_overlay_follows_a_resize()
  screen()
  set(vim.o, "columns", vim.o.columns)
  set(vim.o, "lines", vim.o.lines)
  vim.o.laststatus, vim.o.cmdheight = 3, 1 -- as in avi: those rows are covered too
  dither.solid()
  t.ok(dither.covered())
  t.ok(all("█"), "solid")
  for _, size in ipairs({ { 40, 12 }, { 120, 36 } }) do
    vim.o.columns, vim.o.lines = size[1], size[2]
    t.ok(all("█"), "solid at " .. size[1] .. "x" .. size[2])
  end
end

function T.the_users_window_border_does_not_frame_the_overlay()
  screen()
  set(vim.o, "winborder", "rounded")
  dither.solid()
  t.ok(all("█"))
end

function T.the_screen_is_solid_where_a_block_is_two_cells_wide()
  screen()
  set(vim.o, "columns", 81)
  set(vim.o, "ambiwidth", "double")
  dither.solid()
  t.ok(all("⣿"), "every dot of every cell")
  t.ok(vim.iter(vim.fn.getmatches(vim.api.nvim_list_wins()[2])):any(function(match)
    return match.group == "AviDitherSolid" and match.pattern:find("⣿", 1, true)
  end), "and opaque")
end

function T.the_overlay_stays_on_the_tab_being_looked_at()
  screen()
  t.defer(function() vim.cmd("silent! tabonly!") end)
  local done = false
  dither.cover(function() done = true end)
  vim.cmd("tabnew")
  clock = 1000 + dither.duration
  t.wait(function() return done end, 1000)
  t.ok(all("█"), "covering followed to the new tab")
  vim.cmd("tabprevious")
  t.ok(all("█"), "held solid, it follows too")
end

function T.the_snow_stays_opaque_through_a_colorscheme_change()
  screen()
  dither.solid()
  vim.cmd.colorscheme("default")
  t.eq(0, vim.api.nvim_get_hl(0, { name = "AviDitherSolid" }).blend)
  t.eq(0xe6edf3, vim.api.nvim_get_hl(0, { name = "AviDither" }).fg)
end

function T.nothing_is_drawn_when_turned_off()
  screen()
  set(dither, "enabled", false)
  local windows = vim.api.nvim_list_wins()
  local calls = 0
  local function done() calls = calls + 1 end
  dither.cover(done)
  t.eq(1, calls)
  dither.solid()
  dither.uncover(done)
  t.eq(2, calls)
  t.eq(windows, vim.api.nvim_list_wins())
  t.ok(not dither.covered())
end

function T.the_overlay_never_takes_focus_or_keys()
  screen()
  local before = vim.api.nvim_get_current_win()
  dither.solid()
  t.eq(before, vim.api.nvim_get_current_win())
  local floats = vim.tbl_filter(function(window)
    return vim.api.nvim_win_get_config(window).relative ~= ""
  end, vim.api.nvim_list_wins())
  t.eq(1, #floats)
  t.eq(false, vim.api.nvim_win_get_config(floats[1]).focusable)
end

return T
