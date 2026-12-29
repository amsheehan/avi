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
  return code >= 0x2801 and code <= 0x28ff
end

-- A frame's characters and the ink of each, as two grids.
local function grids(columns, lines, progress, time)
  local text, marks = dither.frame(columns, lines, progress, time)
  local grid, ink = vim.tbl_map(characters, text), {}
  for row, line in ipairs(grid) do
    ink[row] = {}
    local byte = 0
    for column, character in ipairs(line) do
      for _, mark in ipairs(marks) do
        if mark[1] == row - 1 and byte >= mark[2] and byte < mark[3] then ink[row][column] = mark[4] end
      end
      byte = byte + #character
    end
  end
  return grid, ink
end

-- How many characters of the grid pass the test, between two columns.
local function count(grid, from, to, test)
  local total = 0
  for _, line in ipairs(grid) do
    for column = from, to do
      if test(line[column]) then total = total + 1 end
    end
  end
  return total
end

local function drawn(character) return character ~= " " end
local function flat(character) return character == "█" end

function T.a_frame_goes_from_empty_to_a_solid_mosaic()
  t.eq({ "    ", "    " }, (dither.frame(4, 2, 0)))
  local lines, marks = dither.frame(120, 36, 1)
  t.eq(36, #lines)
  for _, line in ipairs(lines) do t.eq(string.rep("█", 120), line) end
  local reached, used = {}, {}
  for _, mark in ipairs(marks) do
    local row, first, last, group = unpack(mark)
    t.eq(reached[row] or 0, first, "no gap or overlap in row " .. row)
    reached[row], used[group] = last, true
  end
  for row = 0, 35 do t.eq(120 * #"█", reached[row], "row " .. row) end
  t.ok(used.AviDitherWhite and used.AviDitherGreen and used.AviDitherYellow, "the logo's three inks")
  local around = (used.AviDitherRed and 1 or 0) + (used.AviDitherBlue and 1 or 0) + (used.AviDitherMagenta and 1 or 0)
  t.ok(around >= 2, "patches around it")
end

function T.the_logo_is_the_basis()
  local _, ink = grids(120, 36, 1)
  local seen = {}
  for row = 1, 36 do
    for column = 1, 120 do
      local group = ink[row][column]
      if group == "AviDitherWhite" or group == "AviDitherGreen" or group == "AviDitherYellow" then
        seen[group] = true
        t.ok(column >= 30 and column <= 90, group .. " at column " .. column)
      end
    end
  end
  t.eq(3, vim.tbl_count(seen))
  local grid = grids(120, 36, 0.25)
  t.ok(count(grid, 41, 80, drawn) > count(grid, 1, 40, drawn) + count(grid, 81, 120, drawn),
    "it appears in the middle")
end

function T.a_cell_shared_evenly_by_two_parts_takes_the_one_met_first()
  -- Checked against the prototype: these cells have as many samples of the
  -- diamond as of a letter or the V, and the other part is higher up or further left.
  local _, ink = grids(120, 36, 0.7)
  t.eq("AviDitherYellow", ink[23][73])
  t.eq("AviDitherWhite", ink[29][57])
end

function T.threshold_bias_only_adds_pixels()
  local before = {}
  local total = 0
  for step = 1, 10 do
    local sum = 0
    for row, line in ipairs(vim.tbl_map(characters, (dither.frame(120, 36, step / 10, 0)))) do
      for column, character in ipairs(line) do
        local bits = character == " " and 0 or character == "█" and 0xff or vim.fn.char2nr(character) - 0x2800
        local key = (row - 1) * 120 + column
        t.eq(before[key] or 0, bit.band(before[key] or 0, bits), "a pixel once on stays on")
        before[key] = bits
        for dot = 0, 7 do sum = sum + bit.band(bit.rshift(bits, dot), 1) end
      end
    end
    t.ok(sum >= total, "never fewer pixels")
    total = sum
  end
  t.eq(120 * 36 * 8, total)
end

function T.flat_areas_grow_from_none_to_all()
  local early = vim.tbl_map(characters, (dither.frame(120, 36, 0.4)))
  t.ok(count(early, 1, 120, braille) > 0)
  t.eq(0, count(early, 1, 120, flat))
  local middle = vim.tbl_map(characters, (dither.frame(120, 36, 0.7)))
  t.ok(count(middle, 1, 120, braille) > 0)
  t.ok(count(middle, 1, 120, flat) > 0)
  local last = vim.tbl_map(characters, (dither.frame(120, 36, 1)))
  t.eq(120 * 36, count(last, 1, 120, flat))
end

function T.columns_zoom_slightly()
  local first = vim.tbl_map(characters, (dither.frame(120, 36, 0.5, 0)))
  local second = vim.tbl_map(characters, (dither.frame(120, 36, 0.5, 1)))
  local same = 0
  for row = 1, 36 do
    for column = 1, 120 do
      if first[row][column] == second[row][column] then same = same + 1 end
    end
  end
  t.ok(same < 120 * 36, "it moves")
  t.ok(same >= 0.8 * 120 * 36, "but only slightly: " .. same)
  set(dither, "zoom", 0)
  t.eq({ dither.frame(120, 36, 0.5, 0) }, { dither.frame(120, 36, 0.5, 1) })
end

function T.pixels_are_an_eighth_of_a_cell_and_cells_are_two_wide()
  local grid, ink = grids(120, 36, 0.5)
  t.ok(count(grid, 1, 120, braille) > 0, "some characters are partly filled")
  for row = 1, 36 do
    t.eq(120, #grid[row])
    for column = 1, 120, 2 do
      local left, right = grid[row][column], grid[row][column + 1]
      for _, character in ipairs({ left, right }) do
        t.ok(character == " " or character == "█" or braille(character), "unexpected " .. character)
      end
      if ink[row][column] and ink[row][column + 1] then t.eq(ink[row][column], ink[row][column + 1]) end
      t.eq(left == "█", right == "█", "a cell is flat as a whole")
    end
  end
  for _, line in ipairs((dither.frame(121, 36, 1))) do t.eq(string.rep("█", 121), line) end
end

function T.a_frame_is_the_same_every_time_it_is_asked_for()
  t.eq({ dither.frame(120, 36, 0.37, 0.9) }, { dither.frame(120, 36, 0.37, 0.9) })
end

function T.a_frame_is_fast_enough_for_a_big_terminal()
  local started = vim.uv.hrtime()
  for _ = 1, 5 do dither.frame(240, 70, 0.5, 0.5) end
  local each = (vim.uv.hrtime() - started) / 5e6
  t.ok(each < 50, each .. " ms")
end

function T.it_finds_the_logo_when_loaded_by_path()
  local other = dofile(vim.env.AVI_ROOT .. "/lua/avi/ui/dither.lua")
  t.eq({ dither.frame(120, 36, 0.5) }, { other.frame(120, 36, 0.5) })
end

function T.each_half_takes_half_the_duration()
  screen()
  t.eq(450, dither.duration)
  for _, half in ipairs({ dither.cover, dither.uncover }) do
    local done = false
    clock = 1000
    half(function() done = true end)
    clock = 1000 + 224
    vim.wait(50)
    t.ok(not done, "not at 224 ms")
    clock = 1000 + 225
    t.wait(function() return done end, 1000, "finished at 225 ms")
  end
end

local function rgb(name) return tonumber(dither.palette[name]:sub(2), 16) end

-- The overlay's highlighted runs, as they are in its buffer.
local function extmarks()
  local float = vim.tbl_filter(function(window)
    return vim.api.nvim_win_get_config(window).relative ~= ""
  end, vim.api.nvim_list_wins())[1]
  return vim.api.nvim_buf_get_extmarks(vim.api.nvim_win_get_buf(float), -1, 0, -1, { details = true })
end

function T.a_new_frame_clears_the_marks_of_the_last()
  screen()
  dither.solid()
  local first = #extmarks()
  t.ok(first > 0)
  dither.solid()
  t.eq(first, #extmarks())
end

function T.cover_ends_solid_and_uncover_clears_and_both_call_back()
  screen()
  local windows = #vim.api.nvim_list_wins()
  local calls = 0
  dither.cover(function() calls = calls + 1 end)
  clock = 1000 + dither.duration / 4
  vim.wait(50)
  t.eq(0, calls, "not before it is solid")
  clock = 1000 + dither.duration / 2
  t.wait(function() return calls == 1 end, 1000, "cover calls back")
  t.ok(all("█"), "solid")
  t.ok(dither.covered())

  clock = 2000
  local uncovered = 0
  dither.uncover(function() uncovered = uncovered + 1 end)
  t.ok(all("█"), "uncovering starts solid")
  clock = 2000 + dither.duration / 2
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
    local result = vim.system({ "env", "-u", "VIMRUNTIME", "-u", "NVIM", "-u", "NVIM_LOG_FILE",
      "tmux", "-S", dir .. "/tmux", "-f", "/dev/null", ... }, { text = true }):wait()
    t.eq(0, result.code, result.stderr)
    return result.stdout
  end
  -- Nor may it load the plugins of whoever runs the tests.
  local env = "env -u VIMRUNTIME -u NVIM -u NVIM_LOG_FILE -u NVIM_APPNAME "
  for _, name in ipairs({ "XDG_CONFIG_HOME", "XDG_CONFIG_DIRS", "XDG_DATA_HOME", "XDG_DATA_DIRS", "XDG_STATE_HOME",
    "XDG_CACHE_HOME" }) do
    env = env .. name .. "=" .. vim.fn.shellescape(t.tmp()) .. " "
  end
  tmux("new-session", "-d", "-x", "80", "-y", "24", env
    .. vim.fn.shellescape(vim.v.progpath) .. " -i NONE -u " .. vim.fn.shellescape(dir .. "/init.lua") .. " --listen " .. vim.fn.shellescape(dir .. "/nvim"))
  t.defer(function() tmux("kill-server") end)
  local channel = t.wait(function()
    local ok, id = pcall(vim.fn.sockconnect, "pipe", dir .. "/nvim", { rpc = true })
    return ok and id > 0 and id
  end, 5000, "the other Neovim did not start")
  local ui = {
    lua = function(code) return vim.rpcrequest(channel, "nvim_exec_lua", code, {}) end,
    screen = function(...) return (tmux("capture-pane", "-p", ...):gsub("\n$", "")) end,
    tmux = tmux,
  }
  -- The screen's cells as rows of { character, fg, bg }, colours as "r;g;b".
  function ui.cells()
    local rows, fg, bg = {}, nil, nil
    for line in (ui.screen("-e") .. "\n"):gmatch("(.-)\n") do
      local row, at = {}, 1
      while at <= #line do
        local params, after = line:match("^\27%[([%d;]*)m()", at)
        if params then
          local codes = vim.split(params, ";")
          local i = 1
          while i <= #codes do
            local code = tonumber(codes[i]) or 0
            if code == 38 or code == 48 then
              local color = table.concat(codes, ";", i + 2, i + 4)
              if code == 38 then fg = color else bg = color end
              i = i + 4
            elseif code == 0 then fg, bg = nil, nil
            elseif code == 39 then fg = nil
            elseif code == 49 then bg = nil
            end
            i = i + 1
          end
          at = after
        else
          local character = line:match("^[%z\1-\127\194-\244][\128-\191]*", at)
          row[#row + 1] = { character, fg, bg }
          at = at + #character
        end
      end
      rows[#rows + 1] = row
    end
    return rows
  end
  return ui
end

-- A palette colour as a terminal is told it.
local function sgr(name)
  local r, g, b = dither.palette[name]:match("#(%x%x)(%x%x)(%x%x)")
  return ("%d;%d;%d"):format(tonumber(r, 16), tonumber(g, 16), tonumber(b, 16))
end

function T.the_terminals_tmux_server_inherits_nothing_of_the_callers_neovim()
  if vim.fn.executable("tmux") ~= 1 then return end
  local names = { "VIMRUNTIME", "NVIM", "NVIM_LOG_FILE" }
  for _, name in ipairs(names) do set(vim.env, name, "/nonexistent") end
  local environment = "\n" .. terminal().tmux("show-environment", "-g")
  for _, name in ipairs(names) do
    t.ok(not environment:find("\n" .. name .. "=", 1, true), name .. " reached the server")
  end
end

function T.the_terminals_neovim_loads_nothing_of_whoever_runs_the_tests()
  if vim.fn.executable("tmux") ~= 1 then return end
  for name, place in pairs({ XDG_CONFIG_HOME = "/nvim", XDG_CONFIG_DIRS = "/nvim", XDG_DATA_HOME = "/nvim/site",
    XDG_DATA_DIRS = "/nvim/site" }) do
    local home = t.tmp()
    set(vim.env, name, home)
    t.write(home .. place .. "/plugin/mine.lua", "vim.g.loaded_mine = " .. vim.inspect(name))
  end
  local ui = terminal()
  t.wait(function() return ui.lua("return vim.v.vim_did_enter") == 1 end)
  t.eq(vim.NIL, ui.lua("return vim.g.loaded_mine"))
end

function T.on_a_terminal_the_screen_shows_through_until_the_mosaic_is_solid()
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
    clock = 1000 + dither.duration / 8
  ]])
  t.wait(function()
    local screen = ui.screen()
    return screen:find("x", 1, true) and screen ~= text
  end, 5000, "half way, the screen shows through in places")
  -- Every ink is its own colour, not a mix with the text buried under it.
  local inks = {}
  for name in pairs(dither.palette) do inks[sgr(name)] = true end
  local function strangers(allowed)
    local found = {}
    for color in ui.screen("-e"):gmatch("38;2;(%d+;%d+;%d+)") do
      if not inks[color] and color ~= allowed then found[color] = true end
    end
    return vim.tbl_keys(found)
  end
  t.eq({}, strangers("255;0;0"), "half way") -- 255;0;0 is the text's own colour
  ui.lua("clock = 1000 + dither.duration / 2")
  t.wait(function() return ui.screen() == solid end, 5000, "solid")
  t.eq({}, strangers(), "solid")
  ui.lua("clock = 2000; dither.uncover(); clock = 2000 + dither.duration / 2")
  t.wait(function() return ui.screen() == text end, 5000, "the screen is back")
end

function T.on_a_terminal_the_ink_is_drawn_in_colour()
  if vim.fn.executable("tmux") ~= 1 then return end
  local ui = terminal()
  t.wait(function() return ui.screen():find("x", 1, true) end, 5000, "the text is drawn")
  ui.lua('require("avi.ui.dither").solid()')
  -- A cell of the V, found in the frame the terminal is showing.
  local _, marks = dither.frame(80, 24, 1, 1)
  local v
  for _, mark in ipairs(marks) do
    if mark[4] == "AviDitherWhite" then v = v or { mark[1] + 1, mark[2] / #"█" + 1 } end
  end
  local function white()
    local rows = ui.cells()
    local shown = rows[v[1]] and rows[v[1]][v[2]]
    return shown and shown[1] == "█" and shown[2] == sgr("white") and rows
  end
  local rows = t.wait(white, 5000, "the V is white")
  t.eq(sgr("white"), rows[v[1]][v[2]][3], "no gap where a font leaves one around the block")
  t.ok(rows[1][1][2] ~= sgr("white"), "a corner is one of the patches")
  ui.lua('vim.cmd.colorscheme("default")')
  vim.wait(200)
  t.ok(white(), "still white after a colorscheme change")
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

function T.a_bare_autocmd_does_not_stop_the_overlay_from_following_or_closing()
  screen()
  set(vim.o, "columns", vim.o.columns)
  dither.solid()
  vim.cmd("autocmd!") -- as a user's configuration may
  vim.o.columns = 60
  t.ok(all("█"), "solid after a resize")
  dither.close()
  t.eq(false, dither.covered())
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
  -- Every character is under a highlight that puts its ink behind it too.
  local covered = 0
  for _, mark in ipairs(extmarks()) do
    if mark[4].hl_group:find("Solid$") then covered = covered + mark[4].end_col - mark[3] end
  end
  t.eq(81 * vim.o.lines * #"⣿", covered, "and no gaps between the dots")
end

function T.where_a_block_is_two_cells_wide_all_dots_alone_do_not_make_a_cell_flat()
  screen()
  set(vim.o, "columns", 120)
  set(vim.o, "lines", 36)
  set(vim.o, "ambiwidth", "double")
  -- At progress 0.47 no cell is flat yet, but some characters have every dot
  -- on, which is the same glyph as a flat one.
  dither.cover(function() end)
  clock = 1000 + 0.47 * dither.duration / 2
  local function drawn_now()
    local buffer = vim.api.nvim_win_get_buf(vim.tbl_filter(function(window)
      return vim.api.nvim_win_get_config(window).relative ~= ""
    end, vim.api.nvim_list_wins())[1])
    return table.concat(vim.api.nvim_buf_get_lines(buffer, 0, -1, false))
  end
  t.wait(function() return drawn_now():find("⣿", 1, true) end, 1000, "some characters are full of dots")
  for _, mark in ipairs(extmarks()) do
    t.ok(not mark[4].hl_group:find("Solid$"), "row " .. mark[2] .. " has a solid run")
  end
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

-- Whoever started a transition waits for its end to move the screen.
function T.an_error_while_drawing_gives_the_screen_back_and_still_calls_back()
  screen()
  local said, frame = {}, dither.frame
  set(vim, "notify", function(message) said[#said + 1] = message end)
  for name, half in pairs({ cover = dither.cover, uncover = dither.uncover }) do
    for _, good in ipairs({ 0, 1, 2 }) do -- frames before the one that fails
      local frames, calls = 0, 0
      set(dither, "frame", function(...)
        frames = frames + 1
        if frames > good then error("broken") end
        return frame(...)
      end)
      said, clock = {}, 1000
      half(function() calls = calls + 1 end)
      local where = name .. " after " .. good
      t.wait(function() return calls == 1 end, 1000, where .. ": never called back")
      vim.wait(50)
      t.eq({ 1, good + 1, false }, { calls, frames, dither.covered() }, where)
      t.eq(1, #said, where)
      t.match("broken", said[1])
    end
  end
  -- And so when the screen changes under a solid one.
  dither.frame = frame
  dither.solid()
  dither.frame = function() error("broken") end
  vim.cmd("doautocmd <nomodeline> VimResized")
  t.eq(false, dither.covered())
end

function T.a_transition_that_is_interrupted_calls_back_too()
  screen()
  for name, half in pairs({ cover = dither.cover, uncover = dither.uncover }) do
    for _, interruption in ipairs({ "solid", "close", "cover", "uncover" }) do
      local where = name .. " interrupted by " .. interruption
      local calls = {}
      clock = 1000
      half(function(interrupted) calls[#calls + 1] = interrupted or false end)
      vim.wait(30)
      dither[interruption]()
      t.wait(function() return #calls > 0 end, 1000, where .. ": never called back")
      clock = 1000 + dither.duration
      vim.wait(50)
      t.eq({ true }, calls, where)
      dither.close()
    end
  end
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
