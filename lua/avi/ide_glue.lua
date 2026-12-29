-- avi's part inside an IDE: the user's own Neovim, which loads this file with
-- --cmd before its configuration. avi is not on its runtimepath, so nothing
-- here may require avi's modules. avi calls these functions over the IDE's
-- socket (see ide.lua); each takes one JSON string and returns a string.
AviIde = {}

local function decode(json)
  return vim.json.decode(json, { luanil = { object = true, array = true } })
end

-- What avi said when it last showed this IDE. :restart repeats the arguments the
-- IDE was first started with, so what arrived later is in the environment.
AviIde.state = decode(vim.env.AVI_IDE_STATE or vim.g.avi_ide)

local here = vim.fs.dirname(debug.getinfo(1, "S").source:sub(2))
local dither = dofile(here .. "/ui/dither.lua")
AviIde.dither = dither
dither.enabled = AviIde.state.animations
dither.solid() -- where avi's side of the transition ended
local unseen = dofile(here .. "/ui/unseen.lua")
unseen.setup()

local leaving = false
-- A file is to be opened once the screen is here. Not after :restart, which restores
-- the files that were open.
local arriving = AviIde.state.file ~= nil and vim.v.startreason == "normal"
-- What opens a dashboard or the last session looks here whether Neovim got a file.
-- Not as one string, in which a line break in the name would begin another command. An
-- error must not stop the rest of this file, and comes again when the file is opened.
if arriving then pcall(function() vim.cmd.argadd({ args = { vim.fn.fnameescape(AviIde.state.file) } }) end) end
local escaped = false -- since avi last showed this IDE

-- avi's terminal is gone, and with it the only way to reach this IDE until avi
-- runs again. Unsaved edits are kept for that; otherwise there is nothing to keep.
-- Asked again every 2 s, as a plugin may save them later.
local function screen_lost()
  if AviIde.unsaved() == "[]" then return vim.cmd("qa!") end
  if escaped then return end
  escaped = true
  unseen.escape() -- a question or a mapping that waits for a key would block the next arrival
end
unseen.watch(AviIde.state.tui, screen_lost)

-- Buffers with unsaved edits whose files changed on disk, which the user does not
-- know yet. Neovim would ask what to do: while hidden it gets no answer and the
-- warning is lost, and on arrival it would wait for one. So avi keeps the edits, and
-- gives the warning once it can be seen.
local conflicts = {}

local function warn()
  for buffer in pairs(conflicts) do
    if vim.api.nvim_buf_is_valid(buffer) and vim.bo[buffer].modified then
      local name = vim.fn.fnamemodify(vim.api.nvim_buf_get_name(buffer), ":~:.")
      -- Not vim.notify, which plugins replace: this is to be in :messages.
      vim.api.nvim_echo({ { ('W12: Warning: File "%s" has changed and the buffer was changed in Vim as well')
        :format(name), "WarningMsg" } }, true, {})
    end
  end
  conflicts = {}
end

-- Whether an autocommand is for this buffer, by Neovim's rules for patterns.
local function applies(autocommand, buffer)
  if autocommand.buflocal then return autocommand.buffer == buffer end
  local path = vim.api.nvim_buf_get_name(buffer)
  local names = { vim.fs.basename(path) }
  if autocommand.pattern:find("/", 1, true) then names = { path, vim.fn.fnamemodify(path, ":.") } end
  local pattern = (vim.o.fileignorecase and "\\c" or "\\C") .. vim.fn.glob2regpat(autocommand.pattern)
  return vim.iter(names):any(function(name) return vim.fn.match(name, pattern) >= 0 end)
end

-- pcall for what can make Neovim look whether files changed on disk: it notes a
-- conflict instead of asking.
local function note_conflicts(run)
  local users = vim.api.nvim_get_autocmds({ event = "FileChangedShell" })
  local answer = vim.api.nvim_create_autocmd("FileChangedShell", { callback = function(args)
    -- The user's own autocommand for this file decides instead.
    if vim.iter(users):any(function(one) return applies(one, args.buf) end) then return end
    if vim.v.fcs_reason == "conflict" then conflicts[args.buf] = true else vim.v.fcs_choice = "ask" end
  end })
  local ok, err = pcall(run)
  vim.api.nvim_del_autocmd(answer)
  return ok, err
end

-- Read files again that changed on disk: a buffer's, or those in all windows.
local function check(buffer)
  note_conflicts(function() vim.cmd("silent! checktime " .. (buffer or "")) end)
end

local function uncover()
  -- Uncovering starts from the solid mosaic, so without a cover it would flash.
  if not dither.covered() then return end
  dither.uncover(function(interrupted)
    -- Covered again, it would be gone before it was seen.
    if not (interrupted and dither.covered()) then warn() end
  end)
end

-- What needs the user in avi, which they cannot see now ------------------------------

local badge, badge_buffer -- the window that says so, and what is in it

local function draw_badge()
  local waiting = AviIde.state.attention or {}
  -- One in which a plugin has put something else is not avi's any more.
  local up = badge and vim.api.nvim_win_is_valid(badge) and vim.api.nvim_win_get_buf(badge) == badge_buffer
  -- A float belongs to one tab page: follow the one being looked at.
  if up and (#waiting == 0 or vim.api.nvim_win_get_tabpage(badge) ~= vim.api.nvim_get_current_tabpage()) then
    vim.api.nvim_win_close(badge, true)
    up = false
  end
  if #waiting == 0 then return end

  local projects = vim.tbl_map(function(one) return one.name .. " " .. one.count end, waiting)
  local text, most = " avi  " .. table.concat(projects, " · ") .. " ", math.floor(vim.o.columns / 2)
  if vim.fn.strdisplaywidth(text) > most then
    text = vim.fn.strcharpart(text, 0, most, true) -- no more can fit, and the rest is slow
    repeat text = vim.fn.strcharpart(text, 0, vim.fn.strcharlen(text) - 1, true)
    until vim.fn.strdisplaywidth(text .. "…") <= most
    text = text .. "…"
  end
  local width = vim.fn.strdisplaywidth(text)
  local place = { relative = "editor", row = 0, col = vim.o.columns - width, width = width, height = 1 }
  if up then
    vim.api.nvim_win_set_config(badge, place)
  else
    badge_buffer = vim.api.nvim_create_buf(false, true)
    vim.bo[badge_buffer].bufhidden = "wipe"
    badge = vim.api.nvim_open_win(badge_buffer, false, vim.tbl_extend("error", place, {
      style = "minimal", focusable = false, zindex = 200, noautocmd = true, -- under the transition
      border = "none", -- not the user's 'winborder'
    }))
    vim.wo[badge][0].winhighlight = "NormalFloat:AviIdeBadge"
    -- As a default, the user's own definition wins, and a colorscheme does not clear it.
    vim.api.nvim_set_hl(0, "AviIdeBadge", { link = "DiagnosticWarn", default = true })
  end
  vim.api.nvim_buf_set_lines(badge_buffer, 0, -1, false, { text })
end

-- avi says that this changed: a list of { name, count }, for each project.
function AviIde.attention(json)
  AviIde.state.attention = decode(json)
  vim.env.AVI_IDE_STATE = vim.json.encode(AviIde.state) -- for :restart
  draw_badge()
  return "ok"
end

-- A window to show a buffer in: the current one or else another of this tab page.
-- Not one that floats or is fixed to its buffer, nor one whose unsaved edits would
-- be lost with its buffer. One that shows no file, as a file tree, only when there
-- is no other: a start screen makes way for the file.
local function file_window(buffer)
  local windows = vim.tbl_filter(function(window)
    return vim.api.nvim_win_get_config(window).relative == "" and not vim.wo[window].winfixbuf
  end, vim.api.nvim_tabpage_list_wins(0))
  local single = #windows == 1
  local current = vim.api.nvim_get_current_win()
  if vim.list_contains(windows, current) then table.insert(windows, 1, current) end
  for _, window in ipairs(windows) do
    local shown = vim.api.nvim_win_get_buf(window)
    local options = vim.bo[shown]
    local stays = shown == buffer or not options.modified or options.bufhidden == "" or options.bufhidden == "hide"
    if (single or options.buftype == "") and stays then return window end
  end
end

local function open_file(path, line)
  local buffer = vim.fn.bufadd(path)
  vim.bo[buffer].buflisted = true
  local split
  -- Neovim looks at the file when a window shows it again.
  local ok, err = note_conflicts(function()
    local window = file_window(buffer)
    if window then
      vim.api.nvim_set_current_win(window)
    else
      -- Not :sbuffer, which can go to a floating window under 'switchbuf'; nor the
      -- file at once, as Neovim would fail instead of asking about a swap file.
      local empty = vim.api.nvim_create_buf(false, true)
      vim.bo[empty].bufhidden = "wipe"
      split = vim.api.nvim_open_win(empty, true, { split = "right", win = -1 })
    end
    -- Not :edit, which refuses a file that is already open with unsaved edits;
    -- and :hide, as the file being left may have some too.
    vim.cmd("hide buffer " .. buffer)
  end)
  -- After an error the file is usually open all the same: a plugin failed, or
  -- there is a swap file from a crash.
  if vim.api.nvim_get_current_buf() == buffer then
    check(buffer) -- or the line may not be there yet
    vim.api.nvim_win_set_cursor(0, { math.min(line or 1, vim.api.nvim_buf_line_count(0)), 0 })
  elseif split and vim.api.nvim_win_is_valid(split) then
    -- The user answered Quit or Abort: Neovim put a new empty buffer there.
    local left = vim.api.nvim_win_get_buf(split)
    if vim.api.nvim_buf_get_name(left) == "" and not vim.bo[left].modified then
      vim.bo[left].bufhidden = "wipe"
      vim.api.nvim_win_close(split, true)
    end
  end
  if ok then return end
  vim.schedule(function() vim.notify(err:match("E%d+: [^\n]*") or err, vim.log.levels.ERROR) end)
end

-- avi is about to show this IDE again. Returns "ok", or "shown" when it is on
-- another avi's screen: it has one way back, which the new one would take over.
function AviIde.arrive(json)
  if #vim.api.nvim_list_uis() > 0 then return "shown" end
  AviIde.state = decode(json)
  vim.env.AVI_IDE_STATE = json
  leaving, escaped = false, false
  unseen.watch(AviIde.state.tui, screen_lost)
  dither.enabled = AviIde.state.animations
  -- Not now: avi waits for the answer, and opening a file can take long or fail.
  arriving = AviIde.state.file ~= nil
  -- Without animations nothing would remove the cover it was left with.
  if dither.enabled then dither.solid() else dither.close() end
  return "ok"
end

-- Switch the screen back to avi.
function AviIde.leave()
  if leaving then return end
  local avi = AviIde.state.ui
  if not vim.uv.fs_stat(avi) then
    return vim.notify("avi is no longer running. Quit with :qa.", vim.log.levels.WARN)
  end
  leaving = true
  unseen.hold()
  dither.cover(function()
    if not leaving then return end -- another screen came meanwhile
    local ok, err = pcall(function()
      vim.cmd("silent detach!") -- or connecting would stop this Neovim
      vim.cmd.connect(avi)
    end)
    if ok then return end
    leaving = false
    unseen.release()
    dither.uncover()
    vim.notify(err:match("E%d+: .*") or err, vim.log.levels.ERROR) -- without the place in this file
  end)
end

-- Whether an autocommand is running, also when it waits and this is called meanwhile.
-- Neovim has no function for that, but <amatch> stands for something only then.
local function in_event()
  local ok, err = pcall(vim.fn.expandcmd, "<amatch>", { errmsg = true })
  return ok or not err:find("E497", 1, true)
end

local first -- the empty buffer that a new IDE begins with

-- As if Neovim had been started with the file: without that buffer, unless it is
-- still in use.
local function drop_first()
  if first and vim.api.nvim_buf_is_valid(first) and vim.api.nvim_buf_get_name(first) == "" and vim.bo[first].buftype == ""
    and not vim.bo[first].modified and vim.deep_equal(vim.api.nvim_buf_get_lines(first, 0, -1, false), { "" })
    and #vim.fn.win_findbuf(first) == 0 then
    pcall(vim.api.nvim_buf_delete, first, {})
  end
  first = nil
end

-- The screen is here.
local function arrived()
  -- Before the file is open if that is late: a question about it is under the cover,
  -- and so is a message that an autocommand of the user's waits with.
  local slow = arriving and vim.defer_fn(uncover, 500)
  local function go()
    if arriving then
      -- During an event Neovim would run no autocommands for the file, and plugins
      -- would not notice it.
      if in_event() then return vim.defer_fn(go, 10) end
      arriving = false
      open_file(AviIde.state.file, AviIde.state.line)
      drop_first()
    end
    if slow and not slow:is_closing() then slow:close() end
    uncover()
    check() -- the agent may have changed files meanwhile
    if not dither.covered() then warn() end
  end
  vim.schedule(go)
end

-- A bare "autocmd!" in the user's configuration would delete those in no group.
local group = vim.api.nvim_create_augroup("AviIde", {})

-- Before VimEnter only if that is late: a first run installs plugins on screen.
local late = vim.defer_fn(uncover, 1500)

vim.api.nvim_create_autocmd("VimEnter", { group = group, callback = function()
  -- Not earlier: the user's configuration has set mapleader only now.
  vim.keymap.set("n", "<Leader>;", AviIde.leave, { desc = "avi: agent view" })
  if not late:is_closing() then late:close() end
  if not arriving then return uncover() end
  first = vim.api.nvim_get_current_buf()
  arrived()
end })

vim.api.nvim_create_autocmd("UIEnter", { group = group, callback = function()
  leaving = false
  vim.schedule(draw_badge) -- by itself, so that nothing in it can keep the cover up
  arrived()
end })

vim.api.nvim_create_autocmd({ "VimResized", "TabEnter" }, { group = group, callback = draw_badge })

-- :only closes it too.
vim.api.nvim_create_autocmd("WinClosed", { group = group, callback = function(args)
  if tonumber(args.match) == badge then vim.schedule(draw_badge) end
end })

-- Neovim's own watcher noticed a change while no screen was attached. Not on
-- FileChangedShell: an autocommand for that takes the decision from the user's.
vim.api.nvim_create_autocmd("FileChangedShellPost", { group = group, callback = function(args)
  if #vim.api.nvim_list_uis() == 0 and vim.v.fcs_reason == "conflict" and vim.bo[args.buf].modified then
    conflicts[args.buf] = true
  end
end })

-- Quitting returns the screen to avi. Not on ExitPre: Neovim can still refuse
-- to quit then, or ask about unsaved files.
vim.api.nvim_create_autocmd("VimLeavePre", { group = group, callback = function()
  -- :restart quits as well, but takes the screen to the new Neovim itself.
  if #vim.api.nvim_list_uis() == 0 or vim.v.exitreason:find("restart", 1, true) then return end
  if not vim.uv.fs_stat(AviIde.state.ui) then return end
  local function screens() return vim.tbl_map(function(ui) return ui.chan end, vim.api.nvim_list_uis()) end
  local before = screens()
  pcall(vim.cmd.connect, AviIde.state.ui)
  -- The screen is told to go only after all that is still to be drawn, and Neovim
  -- exits without sending the rest. Its channel closes once it has got everything.
  local after = screens()
  local left = vim.tbl_filter(function(chan) return not vim.list_contains(after, chan) end, before)
  vim.wait(10000, function()
    return vim.iter(left):all(function(chan) return next(vim.api.nvim_get_chan_info(chan)) == nil end)
  end, 5)
end })

-- Another one after each edit, with another name, and in each process.
local function version(buffer)
  local name = vim.fn.sha256(vim.api.nvim_buf_get_name(buffer))
  return table.concat({ vim.fn.getpid(), buffer, vim.api.nvim_buf_get_changedtick(buffer), name }, ":")
end

-- Another one after each change of the buffer's file on disk. Not by the time of the
-- last change, which can be set to anything; ctime cannot.
local function disk(buffer)
  local stat = vim.uv.fs_stat(vim.api.nvim_buf_get_name(buffer))
  return stat and table.concat({ stat.ino, stat.ctime.sec, stat.ctime.nsec, stat.size }, ":") or ""
end

-- A plugin writes "acwrite" buffers itself. Other types are plugins' windows,
-- prompts and terminals. So is a buffer with neither a name nor a place in the buffer
-- list, such as a file picker's preview.
local function is_unsaved(buffer)
  local kind = vim.bo[buffer].buftype
  return vim.bo[buffer].modified and (kind == "" or kind == "acwrite")
    and (vim.bo[buffer].buflisted or vim.api.nvim_buf_get_name(buffer) ~= "")
end

function AviIde.unsaved()
  local files = {}
  for _, buffer in ipairs(vim.api.nvim_list_bufs()) do
    if is_unsaved(buffer) then
      local path = vim.api.nvim_buf_get_name(buffer)
      files[#files + 1] = {
        path = path,
        name = path == "" and "[No Name]" or vim.fn.fnamemodify(path, ":."),
        lines = vim.api.nvim_buf_get_lines(buffer, 0, -1, false),
        version = version(buffer),
        disk = disk(buffer),
      }
    end
  end
  -- An empty table would encode as an object.
  return #files == 0 and "[]" or vim.json.encode(files)
end

-- Who has a use for this IDE: "shown" while it is on a screen, "other" while an avi
-- other than the one at the socket `avi` showed it last and still runs. Without `avi`
-- that does not count.
local function user(avi)
  if #vim.api.nvim_list_uis() > 0 then return "shown" end
  local last = AviIde.state
  if avi and last.ui ~= avi and last.tui and vim.uv.kill(last.tui, 0) == 0 then return "other" end
end

function AviIde.user(json) return user(decode(json).avi) or "free" end

-- Write every unsaved file. Given { seen, avi }, only when nobody else uses this IDE,
-- and of what the user has seen, version -> disk (see AviIde.unsaved), not a file that
-- was edited or changed on disk since: that gives "changed".
function AviIde.save(json)
  local limits, changed = decode(json), false
  local seen = type(limits) == "table" and limits.seen
  local taken = seen and user(limits.avi)
  if taken then return taken end
  for _, buffer in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(buffer) and is_unsaved(buffer) and not vim.bo[buffer].readonly then
      -- Asked for each, as writing one can take long and can change others.
      if seen and seen[version(buffer)] ~= disk(buffer) then
        changed = true
      else
        -- Not :wall: for a file that changed on disk it asks whether to write over
        -- that, and a hidden IDE would wait for ever.
        local write = vim.bo[buffer].buftype == "" and "silent! write!" or "silent! write"
        -- An error in one leaves the others to be written.
        pcall(vim.api.nvim_buf_call, buffer, function() vim.cmd(write) end)
      end
    end
  end
  -- silent! also hides why a file could not be written.
  return AviIde.unsaved() == "[]" and "ok" or changed and "changed" or "unsaved"
end

-- Quit, dropping unsaved edits. Given { seen, avi } as AviIde.save, only when nobody
-- else uses this IDE and nothing else is unsaved: checked here, as avi could not ask
-- and stop it in one step.
function AviIde.stop(json)
  local limits = decode(json)
  if type(limits) == "table" then
    local taken = user(limits.avi)
    if taken then return taken end
    for _, buffer in ipairs(vim.api.nvim_list_bufs()) do
      if is_unsaved(buffer) and not limits.seen[version(buffer)] then return "unsaved" end
    end
  end
  -- Later, so this reply gets out first.
  vim.schedule(function() vim.cmd("qa!") end)
  return "ok"
end
