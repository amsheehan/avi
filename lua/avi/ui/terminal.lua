-- Floating shells, numbered from 1 in each project. They live in avi's private
-- tmux server, so what runs in them outlives both the window and avi; showing
-- one only attaches to it.
local M = {}
local floats = require("avi.floats")
local remote = require("avi.remote")
local tmux = require("avi.tmux")

local group = vim.api.nvim_create_augroup("avi-terminal", { clear = true })
local open -- { window, buffer, origin, insert, cursor } while one is on screen
local last = {} -- name -> number of the terminal shown last

function M.layout()
  local columns, lines = vim.o.columns, vim.o.lines
  local width = math.max(1, math.min(columns - 2, math.max(80, columns - 20)))
  local height = math.max(1, math.min(lines - vim.o.cmdheight - 2, math.max(20, lines - 10)))
  return {
    relative = "editor", width = width, height = height,
    row = math.max(0, math.floor((lines - height - 2) / 2)), col = math.max(0, math.floor((columns - width - 2) / 2)),
  }
end

-- Start typing in `window`. Leaving the current Insert or Terminal mode only
-- takes effect after this event, and until then `startinsert` is ignored.
local function type_in(window, cursor)
  vim.schedule(function()
    if vim.api.nvim_get_current_win() ~= window then return end
    if cursor then pcall(vim.api.nvim_win_set_cursor, window, cursor) end
    vim.cmd.startinsert({ bang = cursor ~= nil and cursor[2] >= #vim.api.nvim_get_current_line() })
  end)
end

-- The terminal to show when no number is given: the last one used or, if it has
-- ended, the first that is still running.
local function default_number(name, live)
  if last[name] and live[floats.session(name, last[name])] then return last[name] end
  local first
  for session in pairs(live) do
    local number = floats.number(name, session)
    if number and (not first or number < first) then first = number end
  end
  return first or 1
end

local function create(name, directory)
  -- tmux would quietly start in the home folder instead.
  if vim.fn.isdirectory(directory) ~= 1 then return false, directory .. " does not exist." end
  local created, why = tmux.create(name, directory, { vim.env.SHELL or "/bin/sh", "-l" })
  if not created then return false, why end
  -- Neovim cannot see tmux's history, so tmux handles the wheel and selections.
  tmux.run({ "set-option", "-t", name, "mouse", "on" })
  if vim.fn.executable("pbcopy") == 1 then
    tmux.run({ "set-option", "-s", "copy-command", "pbcopy" })
  elseif vim.env.AVI_CLOUD then
    tmux.run({ "set-option", "-s", "set-clipboard", "on" }) -- pass copies on to the terminal
  end
  return true
end

-- Put the window away; the shell keeps running. Unless focus has already gone
-- elsewhere, it returns to where the terminal was opened from.
function M.hide()
  local view = open
  if not view then return end
  open = nil
  vim.api.nvim_clear_autocmds({ group = group })
  local focused = vim.api.nvim_get_current_win() == view.window
  if focused then vim.cmd.stopinsert() end
  if vim.api.nvim_win_is_valid(view.window) then vim.api.nvim_win_close(view.window, true) end
  -- Deleting the buffer detaches from tmux.
  if vim.api.nvim_buf_is_valid(view.buffer) then vim.api.nvim_buf_delete(view.buffer, { force = true }) end
  if not focused or not vim.api.nvim_win_is_valid(view.origin) then return end
  vim.api.nvim_set_current_win(view.origin)
  if view.insert then type_in(view.origin, view.cursor) end
end

function M.is_open() return open ~= nil end

-- Start a terminal of the folder unless it runs. Returns its tmux session and
-- number, or nil and why not.
function M.prepare(directory, number)
  local live = tmux.sessions()
  local name = floats.name(directory)
  number = number or default_number(name, live)
  local session = floats.session(name, number)
  if not live[session] then
    local ok, why = create(session, directory)
    if not ok then return nil, why end
  end
  last[name] = number
  return session, number
end

-- options: directory, number (optional), title, focus_sidebar, cloud (the
-- machine whose terminal it is instead).
function M.show(options)
  local function failed(why) vim.notify("Could not open the terminal: " .. why, vim.log.levels.ERROR) end
  local session, number
  if not options.cloud then
    session, number = M.prepare(options.directory, options.number)
    if not session then return failed(number) end
  end
  local view = {
    origin = vim.api.nvim_get_current_win(), cursor = vim.api.nvim_win_get_cursor(0),
    insert = vim.fn.mode():match("^[it]") ~= nil,
  }
  vim.cmd.stopinsert()
  view.buffer = vim.api.nvim_create_buf(false, true)
  view.window = vim.api.nvim_open_win(view.buffer, true, vim.tbl_extend("force", M.layout(), {
    style = "minimal", border = "rounded", footer = " Ctrl-\\ hide ",
  }))
  open = view
  local function set_title()
    vim.api.nvim_win_set_config(view.window, { title = " Terminal " .. (number and number .. " " or "") .. "· " .. options.title .. " " })
    if not number then return end
    local colour = floats.highlight(number)
    vim.wo[view.window].winhighlight = "FloatBorder:" .. colour .. ",FloatTitle:" .. colour
  end
  local function run(command)
    return vim.fn.termopen(command, {
      env = { TMUX = "" },
      on_exit = vim.schedule_wrap(function() if open == view then M.hide() end end),
    })
  end
  set_title()
  if options.cloud then
    vim.b[view.buffer].avi_cloud = options.cloud
    vim.api.nvim_buf_set_lines(view.buffer, 0, -1, false, { "", "  Opening…" })
    vim.bo[view.buffer].modified = false
    remote.background(function()
      local command, found = remote.terminal(options.cloud, options.number)
      vim.schedule(function()
        if open ~= view then return end -- hidden meanwhile
        if not command then
          M.hide()
          return failed(found)
        end
        number = found
        set_title()
        vim.api.nvim_buf_call(view.buffer, function() remote.track(options.cloud, run(command)) end)
        type_in(view.window)
      end)
    end)
  else
    run(tmux.command({ "attach-session", "-t", "=" .. session }))
  end
  vim.keymap.set({ "n", "t" }, "<C-]>", function()
    M.hide()
    options.focus_sidebar()
  end, { buffer = view.buffer })
  vim.keymap.set("t", "<C-z>", [[<C-\><C-n><Cmd>suspend<CR>]], { buffer = view.buffer })
  vim.api.nvim_create_autocmd("WinLeave", {
    group = group, buffer = view.buffer, callback = vim.schedule_wrap(function()
      if open == view and vim.api.nvim_get_current_win() ~= view.window then M.hide() end
    end),
  })
  vim.api.nvim_create_autocmd("VimResized", {
    group = group, callback = function() vim.api.nvim_win_set_config(view.window, M.layout()) end,
  })
  if not options.cloud then type_in(view.window) end
end

return M
