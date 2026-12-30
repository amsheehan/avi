-- avi: a Neovim cockpit for AI coding sessions. This module lays out the
-- windows and wires the sidebar, chat, changes and dev-server views to the
-- background daemon.
local M = {}
local agents = require("avi.agents")
local changes = require("avi.ui.changes")
local chat = require("avi.ui.chat")
local chats = require("avi.ui.chats")
local client = require("avi.client")
local command_key = require("avi.command_key")
local common = require("avi.provider.common")
local config = require("avi.config")
local dither = require("avi.ui.dither")
local dot = require("avi.ui.dot")
local explore = require("avi.ui.explore")
local git = require("avi.git")
local ide = require("avi.ide")
local models = require("avi.ui.models")
local motion = require("avi.ui.motion")
local notifier = require("avi.notifier")
local picker = require("avi.ui.picker")
local remote = require("avi.remote")
local render = require("avi.ui.render")
local reviews = require("avi.ui.reviews")
local sidebar = require("avi.ui.sidebar")
local sidebyside = require("avi.ui.sidebyside")
local terminal = require("avi.ui.terminal")
local tmux = require("avi.tmux")
local unsaved = require("avi.ui.unsaved")
local unseen = require("avi.ui.unseen")
local util = require("avi.util")
local welcome = require("avi.ui.welcome")
local worktrees = require("avi.ui.worktrees")

local function launch_directory()
  return vim.env.AVI_WORKSPACE or vim.fn.getcwd()
end
local dashboard, home, sidebar_window, main
local welcome_entries = {} -- { key, label, action } shown on the welcome screen
local terminals, dev_logs = {}, {}
local agreed = {} -- directories of someone else's code whose files the user agreed to open
local previous = {}
local focused = true
local hidden = false -- the screen is on an IDE
local shown -- the address of that IDE
local ides = {} -- directory -> address of every IDE this run has switched to
local tui -- the process id of the terminal's client
local starting = false -- an IDE is, and is not in `ides` yet
local setting_up = false -- LazyVim is being fetched

local function valid(window)
  return window and vim.api.nvim_win_is_valid(window)
end

local function report(err)
  if err then vim.notify(tostring(err), vim.log.levels.ERROR) end
end

local function call(method, params)
  local result, err, details = client.call(method, params)
  if result == nil then report(err) end
  client.poll()
  return result, err, details
end

-- The same without waiting for a cloud machine. `note` says what is going on
-- meanwhile, and done(result) follows if it worked.
local function later(note, method, params, done)
  local cloud = remote.of(params)
  if cloud then vim.api.nvim_echo({ { note, "Comment" } }, false, {}) end
  client.later(method, params, function(result, err)
    if cloud then vim.api.nvim_echo({}, false, {}) end
    if result == nil then report(err) end
    client.poll()
    if result ~= nil and done then done(result) end
  end)
end

-- A change that shows at once.
local function act(method, params)
  client.act(method, params, function(_, err) report(err) end)
end

local function focus_sidebar()
  if valid(sidebar_window) then
    vim.cmd.stopinsert()
    vim.api.nvim_set_current_win(sidebar_window)
    sidebar.draw()
  end
end

-- Number the sessions while Cmd is held, with the cursor in the sidebar.
local function watch_command_key()
  if focused and vim.api.nvim_get_current_win() == sidebar_window and #vim.api.nvim_list_uis() > 0 then
    return command_key.start(sidebar.show_numbers)
  end
  command_key.stop()
  sidebar.show_numbers(false)
end

local function draw_home()
  if valid(main) and vim.api.nvim_win_get_buf(main) == home then
    welcome.draw(home, vim.api.nvim_win_get_width(main), vim.api.nvim_win_get_height(main), welcome_entries)
  end
end

local function show_home()
  sidebar.selected = nil
  chat.close()
  if valid(main) then
    vim.api.nvim_win_set_buf(main, home)
    vim.wo[main].winbar = "  avi"
    draw_home()
  end
end

-- The workspace the user is pointing at: the sidebar row when the sidebar
-- has focus, otherwise the open session's workspace.
local function current_workspace()
  if vim.api.nvim_get_current_win() == sidebar_window then
    -- In the sidebar the cursor decides; a heading or blank line is nothing.
    local row = sidebar.current()
    return row and row.workspace and client.state.workspaces[row.workspace] or nil
  end
  local session = sidebar.selected and client.state.sessions[sidebar.selected]
  if session then return client.state.workspaces[session.workspace] end
  local row = sidebar.current()
  return row and row.workspace and client.state.workspaces[row.workspace] or nil
end

local function current_repository()
  if vim.api.nvim_get_current_win() == sidebar_window then
    local row = sidebar.current()
    local workspace = row and row.workspace and client.state.workspaces[row.workspace]
    if workspace then return workspace.repository or workspace.cwd end
    if row and row.repository then return row.repository end
  end
  return launch_directory()
end

-- The project the user is pointing at: the sidebar row's (a heading counts),
-- otherwise the open session's.
local function current_project()
  local row = vim.api.nvim_get_current_win() == sidebar_window and sidebar.current()
  if row and row.project then return client.state.projects[row.project] end
  local workspace = current_workspace()
  return workspace and client.state.projects[workspace.project]
end

-- The project whose heading the sidebar cursor is on.
local function heading_project()
  local row = vim.api.nvim_get_current_win() == sidebar_window and sidebar.current()
  return row and not row.workspace and row.project and client.state.projects[row.project] or nil
end

-- Terminals -----------------------------------------------------------------------

-- With `waiting`, what is typed does not go to the terminal yet.
local function attach(session, waiting)
  chat.close()
  vim.api.nvim_set_current_win(main)
  local buffer = terminals[session.id]
  if buffer and vim.api.nvim_buf_is_valid(buffer) then
    vim.api.nvim_win_set_buf(main, buffer)
  else
    buffer = vim.api.nvim_create_buf(false, true)
    terminals[session.id] = buffer
    vim.bo[buffer].bufhidden = "hide"
    vim.api.nvim_win_set_buf(main, buffer)
    local id = session.id
    local function run(command)
      return vim.fn.termopen(command, {
        env = { TMUX = "" },
        on_exit = function()
          if terminals[id] == buffer then terminals[id] = nil end
          vim.schedule(function()
            if valid(main) and vim.api.nvim_win_get_buf(main) == buffer then show_home() end
            if vim.api.nvim_buf_is_valid(buffer) then vim.api.nvim_buf_delete(buffer, { force = true }) end
          end)
        end,
      })
    end
    local function failed(why)
      terminals[id] = nil
      if vim.api.nvim_win_get_buf(main) == buffer then show_home() end
      vim.api.nvim_buf_delete(buffer, { force = true })
      return report("Could not attach to " .. id .. (why and (": " .. why) or ""))
    end
    if session.cloud then
      vim.b[buffer].avi_cloud = session.cloud
      vim.api.nvim_buf_set_lines(buffer, 0, -1, false, { "", "  Opening…" })
      vim.bo[buffer].modified = false
      waiting = true
      remote.background(function()
        local command, why = remote.attach_command(id)
        vim.schedule(function()
          if not vim.api.nvim_buf_is_valid(buffer) then return end
          if not command then return failed(why) end
          vim.api.nvim_buf_call(buffer, function() remote.track(session.cloud, run(command)) end)
          if vim.api.nvim_get_current_buf() == buffer then vim.cmd.startinsert() end
        end)
      end)
    -- Unless told that Neovim can hold back a half-drawn frame, tmux passes them on and the cursor flickers.
    elseif run(tmux.command({ "-T", "sync", "attach-session", "-t", "=" .. id })) <= 0 then
      return failed()
    end
    vim.keymap.set("t", "<C-]>", function() focus_sidebar() end, { buffer = buffer })
    vim.keymap.set("n", "<C-]>", focus_sidebar, { buffer = buffer })
    vim.keymap.set("t", "<C-z>", [[<C-\><C-n><Cmd>suspend<CR>]], { buffer = buffer })
    vim.keymap.set("n", "i", vim.cmd.startinsert, { buffer = buffer })
  end
  vim.wo[main].winbar = "  " .. (session.name or session.id):gsub("%%", "%%%%") .. remote.mark(session) .. "  ·  terminal  ·  Ctrl-] sidebar"
  if waiting then vim.cmd.stopinsert() else vim.cmd.startinsert() end
end

-- The project whose terminals Ctrl-\ means: the draft's or the open session's
-- or, with neither or in the sidebar, that of the row under the cursor there.
local function terminal_project()
  if vim.api.nvim_get_current_win() ~= sidebar_window then
    local view = chat.active()
    if view and view.draft then return client.state.projects[view.draft.project or ""] end
    if sidebar.selected then
      local session = client.state.sessions[sidebar.selected] -- none for Dot
      local workspace = session and client.state.workspaces[session.workspace]
      return workspace and client.state.projects[workspace.project or ""]
    end
  end
  local row = sidebar.current()
  return row and client.state.projects[row.project or ""]
end

-- Show or hide a floating shell of the project the user is in. Without a
-- number, the one used last.
function M.terminal(number)
  if terminal.is_open() then return terminal.hide() end
  if vim.api.nvim_win_get_config(0).relative ~= "" then return end -- another popup
  if not tmux.available() then return report("The terminal needs tmux, which is not installed.") end
  local project = terminal_project()
  if not project then return vim.notify("Terminals belong to a project. Go to a project or one of its sessions first.") end
  -- In a cloud session, the project's terminal over there.
  local view = chat.active()
  local place = vim.api.nvim_get_current_win() ~= sidebar_window and view and view.draft or current_workspace() or {}
  terminal.show({
    directory = project.dir, number = number, title = project.name .. remote.mark(place), focus_sidebar = focus_sidebar,
    cloud = place.cloud,
  })
end

-- The IDE -------------------------------------------------------------------------

function M._hidden() return hidden end

-- The directory whose IDE belongs to what the user is pointing at, or nil and why.
local function ide_directory()
  local workspace = current_workspace()
  if workspace then
    if workspace.cloud then return nil, "This workspace is on a cloud machine; the IDE opens only what is on this computer." end
    if workspace.archived_at then return nil, "This workspace is archived; its worktree is gone." end
    if workspace.status ~= "ready" then return nil, "The workspace's worktree is not ready yet." end
    return workspace.dir
  end
  local directory = current_repository()
  return git.repository(directory) and git.main_repository(directory) or directory
end

-- The socket an IDE returns to. Neovim has none of its own when its directory for
-- sockets cannot be used, or when it was told to listen on a port.
local own_socket
local function own_address()
  if vim.uv.fs_stat(vim.v.servername) then return vim.v.servername end
  local sockets, err = util.socket_dir()
  if not sockets then return nil, err end
  own_socket = own_socket or vim.fn.serverstart(sockets .. "/ui-" .. vim.fn.getpid() .. ".sock")
  return own_socket
end

-- Whether an IDE still waits for its first screen, and so has not loaded its glue.
local function never_shown(address)
  return ide.call(address, "luaeval('AviIde and 1 or 0')") == "0"
end

-- Start the directory's IDE, or tell the one it has what it needs to know to be
-- shown again. Returns its address, or nil and why.
local function prepare_ide(directory, arrival)
  local address, err = ide.address(directory)
  if not address then return nil, err end
  -- One that no screen ever showed still waits to start up, and would do so
  -- with what it was told then. A screen can take it before it is stopped.
  if never_shown(address) then ide.stop(address, {}, arrival.ui) end
  local running
  address, err, running = ide.start(directory, arrival)
  if not address then return nil, err end
  if not running then return address end
  local answer = ide.send(address, "arrive", arrival)
  if answer == "ok" then return address end
  return nil, "The IDE for " .. vim.fs.basename(directory)
    .. (answer == "shown" and " is on another screen." or " is not answering.")
end

local told -- what the IDE on screen was last told needs the user; nil when that is not certain
local telling = false

-- Keep the badge of the IDE on screen up to date. One message at a time, as the IDE
-- can be slow; what changes meanwhile goes into the next one.
local function tell_ide()
  if telling then return end
  telling = true
  util.async(function()
    while shown and not vim.deep_equal(told, sidebar.attention()) do
      local before, attention = told, sidebar.attention()
      local ok = ide.send(shown, "attention", attention) == "ok"
      -- Another switch, even to the same IDE, has told something else meanwhile.
      told = ok and told == before and attention or nil
      -- It hangs, or has not loaded its glue yet. It may still act on this message later.
      if not ok then util.sleep(1000) end
    end
    telling = false
  end)
end

local function switch(directory, options)
  local own, err = own_address()
  if not own then return report(err) end
  -- Connecting would stop this Neovim otherwise. Before the IDE starts, as from
  -- then on a closed terminal must leave this Neovim running to stop it.
  vim.cmd("silent detach!")
  local attention = sidebar.attention()
  starting = true
  local prepared, address, why = pcall(prepare_ide, directory, {
    ui = own, tui = tui, animations = dither.enabled, attention = attention, file = options.file, line = options.line,
  })
  starting = false -- also after an error, or this Neovim would outlive its terminal
  if not prepared then return report(address) end
  if not address then return report(why) end
  hidden, shown, ides[directory] = true, address, address
  told = attention
  tell_ide() -- if that changed while the IDE started
  unseen.hold()
  dither.cover(function()
    if not hidden then return end -- another screen came meanwhile
    local ok, connect_err = pcall(vim.cmd.connect, address)
    if ok then return end
    hidden, shown = false, nil
    unseen.release()
    dither.uncover()
    report(connect_err:match("E%d+: .*") or connect_err) -- without the place in this file
  end)
end

-- Give the user LazyVim, and then `proceed`.
local function set_up_lazyvim(proceed)
  if setting_up then return end -- the question can be open twice when keys come fast
  setting_up = true
  vim.notify("Setting up LazyVim…")
  ide.install_starter(function(ok, err)
    local function finish()
      -- A message that came meanwhile waits for Enter. Neovim crashes when it still
      -- does as the screen comes back (see unseen.lua), so let it be read first.
      if vim.api.nvim_get_mode().mode:find("^r") then return vim.defer_fn(finish, 100) end
      setting_up = false
      if ok then proceed() else report("LazyVim was not set up: " .. err) end
    end
    finish()
  end)
end

-- Switch the screen to the user's own Neovim in the directory they are pointing
-- at, or in options.directory, and there to options.file at options.line. Without a
-- Neovim configuration, offer LazyVim first.
-- The directory of the workspace with someone else's code that a file or directory is in, if it is in one.
local function untrusted_directory(path)
  for _, workspace in pairs(client.state.workspaces) do
    local directory = workspace.untrusted and workspace.dir
    if directory and (vim.startswith(path .. "/", directory .. "/")
        or vim.startswith(util.realpath(path) .. "/", util.realpath(directory) .. "/")) then
      return directory
    end
  end
end

-- Ask before the user's own editor sees someone else's code, once for each such workspace.
local function with_agreement(path, go)
  local directory = untrusted_directory(path)
  if not directory or agreed[directory] then return go() end
  picker.confirm("This file is from someone else's pull request. Your editor's language tools may run code from it. Open it?",
    function()
      agreed[directory] = true
      go()
    end)
end

function M.ide(options)
  options = options or {}
  if hidden or vim.api.nvim_win_get_config(0).relative ~= "" then return end -- another popup
  if setting_up then return vim.notify("LazyVim is still being set up.") end
  local directory, err = options.directory, nil
  if not directory then directory, err = ide_directory() end
  if not directory then return report(err) end
  with_agreement(directory, function()
    -- An IDE that is there has loaded its configuration, and can hold unsaved work, also
    -- when it is too busy to answer.
    local address = ide.address(directory)
    if ide.configured() or (address and ide.alive(address)) then return switch(directory, options) end
    picker.confirm("No Neovim configuration found. Set up LazyVim in "
      .. vim.fn.fnamemodify(vim.fn.stdpath("config"), ":~") .. "?", function()
      set_up_lazyvim(function() switch(directory, options) end)
    end)
  end)
end

local lost = 0 -- how often M._screen_lost has tried to stop the IDEs

-- The terminal is gone, so nobody can come back to this avi. Its IDEs notice that
-- too, but one that no screen ever showed cannot yet. So stop them all: one that is
-- on a screen, has unsaved edits or belongs to another avi refuses.
function M._screen_lost()
  if starting then return end -- called again in 2 s, when it can be stopped too
  lost = lost + 1
  for directory, address in pairs(ides) do
    local _, why = ide.stop(address, {}, own_address())
    -- Not again: by then another avi can have started a new one there.
    if why ~= "silent" then ides[directory] = nil end
  end
  if next(ides) and lost < 5 then return end -- it can be busy, or hang for good
  vim.cmd.qall({ bang = true })
end

-- Stop IDEs and then `proceed`; first show what is unsaved in them, and let the user
-- decide. `directories` maps each directory to its IDE's address. When `quitting`, an
-- IDE that another avi uses is left to that one. `proceed` is told whether the user went
-- on although an IDE did not answer; that one still runs.
local function review(directories, title, quitting, proceed)
  local avi = quitting and own_address() or nil

  -- The running IDEs, without `files` where one does not answer; or nil and why not.
  local function gather()
    local groups, seen = {}, {}
    for directory, address in vim.spairs(directories) do
      if not seen[address] and vim.uv.fs_stat(address) then
        seen[address] = true -- one directory can have two names
        local name, files = vim.fs.basename(directory), ide.unsaved(address)
        if files and ide.user(address, avi) then
          if not quitting then return nil, "The IDE for " .. name .. " is on another screen." end
        elseif files or ide.alive(address) then
          groups[#groups + 1] = { name = name, address = address, files = files }
        end
      end
    end
    return groups
  end

  local groups, opened, go
  local function finish()
    local stays, stopping, unanswered = false, nil, false
    for _, group in ipairs(groups) do
      if not group.files then
        unanswered = true
      else
        local gone, why = ide.stop(group.address, group.files, avi)
        if why then stays = true elseif not gone then stopping = group.name end
      end
    end
    if stays then return go("These changed meanwhile.") end
    unsaved.close()
    -- It can still write files, and its directory is about to go. Quitting removes none.
    if stopping and not quitting then
      return report("The IDE for " .. stopping .. " is still stopping. Try again in a moment.")
    end
    proceed(unanswered)
  end
  local function save()
    local changed
    for _, group in ipairs(groups) do
      if group.files and #group.files > 0 then
        changed = select(2, ide.save(group.address, group.files, avi)) or changed
      end
    end
    go(changed and "These changed meanwhile." or "These could not be saved.")
  end
  -- Ask the IDEs again, and show what is unsaved or go on.
  go = function(note)
    local err
    groups, err = gather()
    if not groups then
      unsaved.close()
      return report(err)
    end
    local undecided = vim.tbl_filter(function(group) return not group.files or #group.files > 0 end, groups)
    if #undecided == 0 then return finish() end
    if not opened then
      unsaved.open({ title = title, quitting = quitting, groups = undecided, on_save = save, on_discard = finish })
    end
    opened = true
    if note then unsaved.set(undecided, note) end
  end
  go()
end

-- Sessions ------------------------------------------------------------------------

function M.open(id, agent)
  local session = id and client.state.sessions[id]
  if not session then return focus_sidebar() end
  if chat.active() and chat.active().id == id and (agent or chat.active().agent) then
    return chat.jump(agent)
  end
  sidebar.selected = id
  if not session.stand_in then client.tell("open", { workspace = session.workspace, session = id }) end
  if session.kind == "terminal" then
    attach(session)
  else
    chat.open(id, main)
  end
  client.poll()
  if agent then chat.jump(agent) else sidebar.select_agent(nil) end
end

local function open_workspace(workspace_id)
  local sessions = client.sessions_of(workspace_id)
  if #sessions == 0 then return M.new_tab(workspace_id) end
  local best = sessions[1]
  for _, session in ipairs(sessions) do
    local function score(candidate)
      return math.max(candidate.last_message_at or 0, candidate.last_user_message_at or 0, candidate.created_at or 0)
    end
    if #(session.requests or {}) > 0 or score(session) > score(best) then best = session end
  end
  M.open(best.id)
end

local open_chats, show_reviews

local function open_row()
  local row = sidebar.current()
  if not row then return end
  if row.chats then return open_chats(row.chats) end
  if row.reviews then return show_reviews() end
  if row.directory then return sidebar.toggle_agents(row) end
  if row.session then return M.open(row.session, row.agent) end
  if row.workspace then return open_workspace(row.workspace) end
  if row.project then return M.new_session() end
end

local function open_number(number)
  local row = sidebar.numbered()[number]
  if not row then return end
  vim.api.nvim_win_set_cursor(sidebar_window, { row, 0 })
  open_row()
end

local function pick_agent()
  local row = vim.api.nvim_get_current_win() == sidebar_window and sidebar.current()
  local id = row and row.session or (not row and sidebar.selected)
  local session = client.state.sessions[id]
  local list = session and session.delegates
  if not list or #list == 0 then return vim.notify("No delegated work in this session.") end
  local items = {}
  for index, agent in ipairs(list) do
    local prefix = #list < 12 and (index <= 9 and (index .. "  ") or "   ") or ""
    items[index] = {
      id = agent.id, label = prefix .. string.rep("  ", agent.depth) .. agent.label
        .. "  · " .. (agents.status[agent.status] or "unknown"),
    }
  end
  items[#items + 1] = { label = "↑  Main session  · " .. session.name }
  picker.open({
    title = "Delegated work", items = items, format = function(item) return item.label end,
    on_choice = function(item) M.open(id, item.id) end,
  })
end

-- Open a draft: the session and its worktree are created by the first prompt.
-- With neither a directory nor a project it goes to the project under the
-- sidebar cursor, or the directory avi was started in.
function M.new_session(directory, project)
  if not directory and not project then
    local row = vim.api.nvim_get_current_win() == sidebar_window and sidebar.current()
    project = row and row.project and client.state.projects[row.project]
  end
  directory = directory or (project and project.dir) or launch_directory()
  if vim.fn.isdirectory(directory) ~= 1 then return report("Directory does not exist: " .. directory) end
  if not project then
    -- The directory's project, if it has one; otherwise the first prompt creates it.
    local found = client.call("project_for", { directory = directory })
    project = type(found) == "table" and client.state.projects[found.project or ""] or nil
  end
  local repository = git.repository(directory) and git.main_repository(directory) or nil
  local settings = config.load(repository or directory)
  sidebar.selected = nil
  sidebar.draw()
  chat.open_draft({
    directory = directory, repository = repository, provider = settings.provider, model = settings.model or "",
    effort = settings.effort or "", permission = project and project.permission or settings.permission, mode = "code",
    worktree = repository ~= nil and settings.worktree ~= false, base = project and project.base or settings.base,
    project = project and project.id, name = project and ("New session in " .. project.name) or "New session",
  }, main)
end

-- Open a draft for a chat that belongs to no project.
function M.new_chat(provider)
  local settings = config.load()
  local configured = settings.provider == provider -- the model is that agent's, and means nothing to another
  sidebar.selected = nil
  sidebar.draw()
  chat.open_draft({
    chat = true, directory = util.chats_dir(), provider = provider,
    model = configured and settings.model or "", effort = configured and settings.effort or "",
    permission = settings.permission, mode = "code", worktree = false,
    name = "New chat",
  }, main)
end

local function start_params(draft, message)
  return {
    directory = draft.directory, text = message.text, parts = message.parts, labels = message.labels,
    provider = draft.provider, model = draft.model, effort = draft.effort, mode = draft.mode,
    permission = draft.permission, worktree = draft.worktree, base = draft.base, chat = draft.chat,
    cloud = draft.cloud, project = not draft.cloud and draft.project or nil, -- the machine has its own projects
  }
end

-- Start a draft's session on its cloud machine and open what stands in for it
-- until the machine has answered. Returns the id of that.
local function start_away(draft, message, done, prepare)
  local id
  id = client.act("start", start_params(draft, message), function(result, err)
    if result and sidebar.selected == id then sidebar.selected = result.session end
    done(result, err)
  end, prepare)
  M.open(id)
  return id
end

local function start_draft(draft, message)
  local result, err = client.call("start", start_params(draft, message))
  if not result then
    if client.stale then err = err:gsub("%.?$", ".", 1) .. " The background process is an older avi, until no agent is working. Try again then." end
    return nil, err
  end
  client.poll()
  vim.schedule(function() M.open(result.session) end)
  return true
end

function M.new_tab(workspace_id)
  local workspace = workspace_id and client.state.workspaces[workspace_id] or current_workspace()
  if not workspace then return M.new_session() end
  if workspace.archived_at then return report("This workspace is archived.") end
  local current = sidebar.selected and client.state.sessions[sidebar.selected]
  if current and current.workspace ~= workspace.id then current = nil end
  if workspace.chat then return M.new_chat((current or client.sessions_of(workspace.id)[1]).provider) end
  local function create(params)
    params.workspace = workspace.id
    local selected = sidebar.selected
    later("Starting it…", "session_create", params, function(result)
      if sidebar.selected == selected then M.open(result.session) end -- else the user went elsewhere
    end)
  end
  local items = {
    { "New chat in this workspace", function()
      models.choose_provider(workspace.cloud and launch_directory() or workspace.cwd, function(provider, model, effort)
        create({ provider = provider, model = model, effort = effort })
      end)
    end },
  }
  if current and current.kind == "chat" then
    table.insert(items, 1, { "New chat like this one (fresh context)", function()
      create({ provider = current.provider, model = current.model, effort = current.effort, permission = current.permission })
    end })
    table.insert(items, 2, { "New chat that continues this conversation", function()
      create({ provider = current.provider, model = current.model, effort = current.effort,
        permission = current.permission, source = current.id })
    end })
  end
  if tmux.available() then
    vim.list_extend(items, {
      { "Shell", function() create({ kind = "terminal", provider = "shell", name = "Shell" }) end },
      { "Claude Code terminal", function() create({ kind = "terminal", provider = "claude", name = "Claude Code" }) end },
      { "Codex terminal", function() create({ kind = "terminal", provider = "codex", name = "Codex" }) end },
      { "Gemini terminal", function() create({ kind = "terminal", provider = "gemini", name = "Gemini" }) end },
      { "Custom command…", function()
        picker.input({ prompt = "Shell command: " }, function(command)
          if vim.trim(command) ~= "" then
            create({ kind = "terminal", provider = "custom", command = command, name = command:sub(1, 40) })
          end
        end)
      end },
    })
  end
  picker.open({
    title = "Add to " .. (workspace.name or workspace.id), items = items, filter = false,
    format = function(item) return item[1] end, on_choice = function(item) item[2]() end,
  })
end

local function choose_base(draft, done)
  if not draft.repository then return vim.notify("Not a git repository.") end
  local function choose()
    picker.open({
      title = "Base branch", items = git.branches(draft.repository),
      on_choice = function(branch)
        draft.base, draft.worktree = branch, true
        done()
      end,
    })
  end
  if draft.cloud then remote.background(choose) else choose() end
end

-- Send a prompt to the workspace's agent (queued if it is busy).
local function prompt_agent(text)
  local workspace = current_workspace()
  local session = sidebar.selected and client.state.sessions[sidebar.selected]
  if not session or session.kind ~= "chat" or (workspace and session.workspace ~= workspace.id) then
    session = nil
    for _, candidate in ipairs(workspace and client.sessions_of(workspace.id) or {}) do
      if candidate.kind == "chat" then session = candidate end
    end
  end
  if not session then return nil, "Open a chat session first." end
  -- For a cloud machine this is what is expected; a failure is reported later.
  local result, err = { queued = session.agent == "active" or nil }, nil
  client.act("send", { session = session.id, text = text }, function(answer, why)
    if session.cloud then report(why) else result, err = answer, why end
  end)
  if result then
    vim.notify(result.queued and "Queued for the agent." or "Sent to the agent.")
    chat.restore()
  end
  return result, err
end

-- Projects -----------------------------------------------------------------------

local function new_project()
  picker.input({ prompt = "Project directory: ", default = launch_directory() .. "/", completion = "dir" }, function(directory)
    if vim.trim(directory) == "" then return end
    directory = (vim.fn.fnamemodify(vim.fn.expand(vim.trim(directory)), ":p"):gsub("/$", ""))
    picker.input({ prompt = "Project name: ", default = vim.fs.basename(directory) }, function(name)
      local result = call("project_create", { directory = directory, name = name })
      if result then
        focus_sidebar()
        sidebar.draw(result.project)
      end
    end)
  end)
end

local function rename_project(project)
  project = project or current_project()
  if not project then return vim.notify("Select a project first.") end
  picker.input({ prompt = "Project name: ", default = project.name }, function(name)
    if vim.trim(name) ~= "" then call("project_update", { project = project.id, fields = { name = name } }) end
  end)
end

-- The branch new sessions in the project start from.
local function project_base()
  local project = current_project()
  if not project then return vim.notify("Select a project first.") end
  if not git.repository(project.dir) then return vim.notify("Not a git repository.") end
  local default = "Repository default"
  local items = git.branches(project.dir)
  table.insert(items, 1, default)
  picker.open({
    title = "Base branch for " .. project.name .. (project.base and (" (now " .. project.base .. ")") or ""), items = items,
    on_choice = function(branch)
      call("project_update", { project = project.id, fields = { base = branch == default and "" or branch } })
    end,
  })
end

-- Pick a project and start a session in it.
local function choose_project()
  local projects = vim.tbl_values(client.state.projects)
  if #projects == 0 then return vim.notify("No projects yet. N creates one.") end
  table.sort(projects, function(a, b) return a.name:lower() < b.name:lower() end)
  picker.open({
    title = "New session in", items = projects,
    format = function(project) return project.name .. "  " .. vim.fn.fnamemodify(project.dir, ":~") end,
    on_choice = function(project) M.new_session(nil, project) end,
  })
end

local function delete_project(project)
  project = project or current_project()
  if not project then return vim.notify("Select a project first.") end
  -- Gone from the list, they would still be on the machine, and it on the bill.
  for _, workspace in pairs(client.state.workspaces) do
    if workspace.project == project.id and workspace.cloud then
      return report(project.name .. " has sessions on its cloud machine. Delete them first (za shows archived ones), or the machine with `avi cloud rm`.")
    end
  end
  -- Archived workspaces are usually hidden, so say that they go too.
  local archived = 0
  for _, workspace in pairs(client.state.workspaces) do
    if workspace.project == project.id and workspace.archived_at then archived = archived + 1 end
  end
  local extras = {}
  local function add(count, what)
    if count > 0 then extras[#extras + 1] = count .. " " .. what .. (count == 1 and "" or "s") end
  end
  add(archived, "archived workspace")
  add(#(client.terminals[project.id] or {}), "running terminal")
  local explain = #extras == 0 and "" or (#extras == 1 and " and its " or ", its ") .. table.concat(extras, " and ")
  picker.confirm("Delete the project " .. project.name .. explain .. "?", function()
    call("project_delete", { project = project.id, archived = archived > 0 })
    focus_sidebar()
  end)
end

-- Workspace actions ---------------------------------------------------------------

local function ensure_chat(workspace)
  local active = chat.active()
  local session = active and active.id and client.state.sessions[active.id]
  if session and session.workspace == workspace.id then return true end
  for _, candidate in ipairs(client.sessions_of(workspace.id)) do
    if candidate.kind == "chat" then
      M.open(candidate.id)
      return true
    end
  end
  return false
end

function M.changes()
  local workspace = current_workspace()
  if not workspace then return vim.notify("Select a workspace first.") end
  if workspace.chat then return vim.notify("Chats have no changes to show.") end
  local repository = workspace.cloud and workspace.repository or not workspace.cloud and git.repository(workspace.dir)
  if not workspace.dir or not repository then return vim.notify("Not a git repository.") end
  if workspace.archived_at then return vim.notify("This workspace is archived; its worktree is gone.") end
  if not ensure_chat(workspace) then return vim.notify("Open a chat session first.") end
  changes.open(workspace.id)
end

local function dev_view(workspace)
  local dev = workspace.dev
  if not dev or not dev.log then return end
  ensure_chat(workspace)
  local entry = dev_logs[workspace.id]
  if not entry or not vim.api.nvim_buf_is_valid(entry) then
    entry = vim.api.nvim_create_buf(false, true)
    dev_logs[workspace.id] = entry
    vim.bo[entry].bufhidden = workspace.cloud and "wipe" or "hide" -- unseen, it would keep the machine awake
    vim.b[entry].avi_cloud = workspace.cloud
    vim.api.nvim_win_set_buf(main, entry)
    vim.api.nvim_win_call(main, function()
      local command = { "tail", "-n", "+1", "-F", dev.log }
      if not workspace.cloud then return vim.fn.termopen(command) end
      remote.track(workspace.cloud, vim.fn.termopen(remote.argv(workspace.cloud, command)))
    end)
    local id = workspace.id
    local function map(key, action) vim.keymap.set("n", key, action, { buffer = entry, nowait = true }) end
    map("R", function() later("Restarting the dev server…", "dev", { workspace = id, action = "restart" }) end)
    map("S", function() later("Stopping the dev server…", "dev", { workspace = id, action = "stop" }) end)
    map("o", function() M.preview(id) end)
    map("O", function() M.browser(id) end)
    map("q", function() chat.restore() end)
    map("gs", function() chat.restore() end)
    map("<C-]>", focus_sidebar)
  else
    vim.api.nvim_win_set_buf(main, entry)
  end
  vim.wo[main].winbar = "  Dev server" .. remote.mark(workspace) .. "  ·  " .. (dev.url or dev.status):gsub("%%", "%%%%") .. "  ·  o open · R restart · S stop · q back"
  vim.api.nvim_set_current_win(main)
  vim.cmd.stopinsert()
  vim.cmd.normal({ args = { "G" }, bang = true })
end

function M.dev()
  local workspace = current_workspace()
  if not workspace then return vim.notify("Select a workspace first.") end
  if workspace.chat then return vim.notify("Chats have no dev server.") end
  if not (workspace.dev and (workspace.dev.status == "running" or workspace.dev.status == "starting")) then
    return later("Starting the dev server…", "dev", { workspace = workspace.id, action = "start" }, function()
      local now = current_workspace()
      if now and now.id == workspace.id then dev_view(now) end
    end)
  end
  dev_view(workspace)
end

function M.preview(workspace_id)
  local workspace = workspace_id and client.state.workspaces[workspace_id] or current_workspace()
  local url = workspace and workspace.dev and workspace.dev.url
  if not url then return vim.notify("The dev server has no URL yet. Press s to see its log.") end
  if not workspace.cloud then return vim.ui.open(url) end
  -- The server only listens on the machine, so bring its port here.
  local scheme, port, path = url:match("^(https?)://[^/:]+:(%d+)(.*)$")
  if not port then return report("This URL is not one of a server on the cloud machine: " .. url) end
  remote.background(function()
    local here, why = remote.forward(workspace.cloud, tonumber(port))
    if not here then return report(why) end
    vim.ui.open(scheme .. "://localhost:" .. here .. path)
  end)
end

-- The workspace's shared browser, in a Ghostty window: the page the agent
-- sees too. It starts on the dev server's URL when there is one.
function M.browser(workspace_id)
  local workspace = workspace_id and client.state.workspaces[workspace_id] or current_workspace()
  if not workspace then return vim.notify("Select a workspace first.") end
  if workspace.cloud then return vim.notify("The shared browser works only for sessions on this computer.") end
  local result = call("browser_open", { workspace = workspace.id })
  if result and result.message then vim.notify(result.message) end
end

local spotlight

-- The main checkout has uncommitted changes in Spotlight's way: show them,
-- with the ways to go on.
local function resolve_changes(workspace)
  local repository = workspace.repository
  local status = git.run(repository, { "status", "--porcelain", "--untracked-files=no" }).stdout
  local diff = vim.split(git.run(repository, { "diff", "HEAD" }).stdout, "\n", { trimempty = true })
  local lines = {
    "", "  Your main checkout has uncommitted changes",
    "  " .. vim.fn.fnamemodify(repository, ":~") .. "  ·  " .. (git.current_branch(repository) or "detached"), "",
    "  Spotlight switches this checkout to another commit, so these changes",
    "  need somewhere to go first.", "",
    "  s   Stash them and continue. They stay in `git stash list`.",
    "  r   Reapply them after the switch, still uncommitted.",
    "  x   Discard them and continue.",
    "  q   Cancel", "",
  }
  for _, line in ipairs(vim.split(status, "\n", { trimempty = true })) do lines[#lines + 1] = "  " .. line end
  lines[#lines + 1] = ""
  local limit = 3000
  local more = #diff - limit
  if more > 0 then diff = vim.list_slice(diff, 1, limit) end
  ensure_chat(workspace)
  -- Old on the left, new on the right, as wide as the window allows.
  local offset = #lines
  local rows, marks = sidebyside.render(diff, vim.api.nvim_win_get_width(main))
  vim.list_extend(lines, rows)
  if more > 0 then lines[#lines + 1] = "… " .. more .. " more lines of diff not shown" end
  local buffer = vim.api.nvim_create_buf(false, true)
  vim.bo[buffer].bufhidden = "wipe"
  vim.api.nvim_buf_set_lines(buffer, 0, -1, false, lines)
  vim.bo[buffer].modifiable = false
  vim.api.nvim_buf_add_highlight(buffer, -1, "AviWarn", 1, 0, -1)
  vim.api.nvim_buf_add_highlight(buffer, -1, "AviDim", 2, 0, -1)
  local namespace = vim.api.nvim_create_namespace("avi-resolve")
  for _, mark in ipairs(marks) do
    local text = lines[offset + mark[1] + 1]
    vim.api.nvim_buf_set_extmark(buffer, namespace, offset + mark[1], mark[2], {
      end_col = mark[3] >= 0 and math.min(mark[3], #text) or #text, hl_group = mark[4],
    })
  end
  vim.api.nvim_win_set_buf(main, buffer)
  vim.api.nvim_set_current_win(main)
  vim.wo[main].wrap = false
  vim.cmd.stopinsert()
  vim.wo[main].winbar = "  Spotlight  ·  uncommitted changes in the main checkout  ·  s stash · r reapply · x discard · q cancel"
  local function map(key, action) vim.keymap.set("n", key, action, { buffer = buffer, nowait = true }) end
  local function go(resolve)
    chat.restore()
    spotlight(resolve, workspace.id)
  end
  map("s", function() go("stash") end)
  map("r", function() go("carry") end)
  map("x", function()
    picker.confirm("Discard the uncommitted changes in " .. vim.fn.fnamemodify(repository, ":~") .. "?", function() go("discard") end)
  end)
  map("q", function() chat.restore() end)
  map("<C-]>", focus_sidebar)
end

-- Toggle Spotlight for the current workspace. `resolve` says what to do with
-- uncommitted changes in the main checkout.
spotlight = function(resolve, workspace_id)
  local workspace = workspace_id and client.state.workspaces[workspace_id] or current_workspace()
  if not workspace then return vim.notify("Select a workspace first.") end
  if workspace.cloud then return vim.notify("Spotlight shows sessions of this computer. Push this one's branch and check it out instead.") end
  local record = (client.state.spotlights or {})[workspace.repository or ""]
  if record and record.workspace == workspace.id and record.paused and not resolve then
    vim.notify("Spotlight was paused: " .. tostring(record.error) .. " Starting again.")
  end
  local result, err, details = client.call("spotlight", { workspace = workspace.id, resolve = resolve })
  client.poll()
  if result == nil then
    if details and details.main_dirty then return resolve_changes(workspace) end
    return report(err)
  end
  if result.note then vim.notify(result.note, vim.log.levels.WARN) end
  vim.notify(result.spotlight
    and ("Spotlight: your main checkout now shows " .. (workspace.name or workspace.id) .. " and follows its commits.")
    or "Spotlight off: your main checkout is back where it was.")
end

local function archive(delete)
  local workspace = current_workspace()
  if not workspace then return end
  -- A chat is only ever deleted: archived, it would be in no list.
  local method = (delete or workspace.archived_at or workspace.chat) and "delete" or "archive"
  local verb = method == "delete" and "Delete" or "Archive"
  local name = workspace.name or workspace.id
  local explain = method == "delete" and " and its conversation?" or (workspace.managed and " and remove its worktree?" or "?")
  -- The conversation closes only once the workspace really is archived.
  local function finished(result)
    if result == nil then return end
    local viewing = sidebar.selected and client.state.sessions[sidebar.selected]
    if (viewing and viewing.workspace == workspace.id) or (sidebar.selected and sidebar.selected ~= dot.id and not viewing) then
      show_home()
    end
    client.poll()
    focus_sidebar()
  end
  local directories = {}
  -- The main checkout's IDE is not the workspace's; an archived or a cloud one has none.
  if workspace.managed and workspace.dir and not workspace.archived_at and not workspace.cloud then
    directories[workspace.dir] = ide.address(workspace.dir)
  end
  picker.confirm(verb .. " " .. name .. explain, function()
    review(directories, verb .. " " .. name, false, function(unanswered)
      local params = { workspace = workspace.id, abandon_ide = unanswered or nil }
      local note = (method == "delete" and "Deleting " or "Archiving ") .. name .. "…"
      if workspace.cloud then vim.api.nvim_echo({ { note, "Comment" } }, false, {}) end
      client.later(method, params, function(result, err, details)
        if workspace.cloud then vim.api.nvim_echo({}, false, {}) end
        if result == nil and details and details.dirty then
          return picker.confirm("The worktree of " .. name .. " has uncommitted changes. Discard them?", function()
            params.force = true
            later(note, method, params, finished)
          end)
        end
        report(result == nil and err or nil)
        finished(result)
      end)
    end)
  end)
end

-- From the sidebar the row under the cursor is renamed; anywhere else the open
-- session. A session alone in its workspace shares its name with it.
local function rename()
  if heading_project() then return rename_project(heading_project()) end
  local in_sidebar = vim.api.nvim_get_current_win() == sidebar_window
  local row = in_sidebar and sidebar.current()
  local workspace = current_workspace()
  if not workspace then return end
  local sessions = client.sessions_of(workspace.id)
  local alone = #sessions == 1
  local session = client.state.sessions[in_sidebar and (row.session or false) or sidebar.selected or false]
  if alone then session = sessions[1] end
  local default = (in_sidebar and alone) and workspace.name or session and session.name or workspace.name
  picker.input({ prompt = "Name: ", default = default }, function(name)
    if vim.trim(name) == "" then return end
    if session then act("session_update", { session = session.id, fields = { name = name } }) end
    if alone or not session then act("workspace_update", { workspace = workspace.id, fields = { name = name } }) end
  end)
end

local function toggle_unread()
  local workspace = current_workspace()
  if not workspace then return end
  local sessions = client.sessions_of(workspace.id)
  local row = sidebar.current()
  local target = row and row.session and client.state.sessions[row.session] or sessions[#sessions]
  if target then act("session_update", { session = target.id, fields = { unread = not target.unread } }) end
end

-- Pin the session under the sidebar cursor, elsewhere the open one, or unpin it.
local function toggle_pin()
  local id = sidebar.selected
  if vim.api.nvim_get_current_win() == sidebar_window then
    local row = sidebar.current()
    if not row or not row.workspace then return end
    id = row.session
  end
  local session = id and client.state.sessions[id]
  if not session then return vim.notify("Select a session to pin.") end
  act("session_update", { session = session.id, fields = { pinned = not session.pinned_at } })
end

local function retry()
  local workspace = current_workspace()
  if not workspace then return end
  if workspace.status == "failed" or (workspace.setup and workspace.setup.status == "failed") then
    later("Trying again…", "retry", { workspace = workspace.id })
  else
    later("Refreshing…", "refresh", { workspace = workspace.id })
  end
end

local function close_session()
  local row = sidebar.current()
  local session = row and row.session and client.state.sessions[row.session]
  if not session then return end
  if #client.sessions_of(session.workspace) <= 1 then return archive() end
  picker.confirm("Close " .. (session.name or session.id) .. "?", function()
    if sidebar.selected == session.id then show_home() end
    later("Closing it…", "session_delete", { session = session.id }, function() chat.forget(session.id) end)
    focus_sidebar()
  end)
end

-- Chats outside projects ------------------------------------------------------------------

local function search_chats(provider)
  chats.search(provider, function(id, item)
    M.open(id)
    if item and chat.active() and chat.active().id == id then chat.jump_to_item(item) end
  end)
end

local function show_chats(provider)
  local function again()
    if vim.api.nvim_win_get_config(0).relative == "" then show_chats(provider) end
  end
  chats.open(provider, {
    open = function(session) M.open(session.id) end,
    search = function() search_chats(provider) end,
    new = M.new_chat,
    rename = function(session)
      picker.input({ prompt = "Name: ", default = session.name }, function(name)
        if vim.trim(name) ~= "" then
          call("session_update", { session = session.id, fields = { name = name } })
          call("workspace_update", { workspace = session.workspace, fields = { name = name } })
        end
        again()
      end)
    end,
    delete = function(session)
      picker.confirm("Delete " .. (session.name or session.id) .. " and its conversation?", function()
        call("delete", { workspace = session.workspace })
        again()
      end)
    end,
  })
end

local function refresh_dot_name()
  dot.refresh_name()
  if sidebar.selected == dot.id and valid(main) and vim.api.nvim_win_get_buf(main) == terminals[dot.id] then
    vim.wo[main].winbar = "  " .. dot.name:gsub("%%", "%%%%") .. "  ·  Ctrl-F search  ·  Ctrl-] sidebar"
  end
  sidebar.draw()
end

function M.open_dot(search_history)
  local progress, why = dot.start(function()
    refresh_dot_name()
    -- Unless the user went elsewhere meanwhile.
    if terminals[dot.id] and vim.api.nvim_get_current_buf() == terminals[dot.id] then
      vim.cmd.startinsert()
      if search_history then dot.search() end
    end
  end)
  if not progress then return report(why) end
  sidebar.selected = dot.id
  local old = terminals[dot.id]
  if progress == "starting" then terminals[dot.id] = nil end -- it may belong to a Codex that is just ending
  attach({ id = dot.id, name = dot.name }, progress == "starting")
  if old and old ~= terminals[dot.id] then pcall(vim.api.nvim_buf_delete, old, { force = true }) end
  if terminals[dot.id] then
    -- Codex would close Dot and leave its coding prompt here.
    vim.keymap.set({ "n", "t" }, "<C-c>", focus_sidebar, { buffer = terminals[dot.id] })
    -- Dot is a conversation, so it is left like a composer rather than a shell.
    vim.keymap.set("t", "<Esc>", [[<C-\><C-n>]], { buffer = terminals[dot.id] })
    vim.keymap.set("t", "<C-w>", [[<C-\><C-n><C-w>]], { buffer = terminals[dot.id] })
    vim.keymap.set("t", "<C-g><Esc>", "<Esc>", { buffer = terminals[dot.id] })
    vim.keymap.set({ "n", "t" }, "<C-f>", function()
      if vim.fn.mode() ~= "t" then vim.cmd.startinsert() end
      dot.search()
    end, { buffer = terminals[dot.id] })
  end
  sidebar.draw(dot.id)
  if progress == "open" then
    refresh_dot_name()
    if search_history then dot.search() end
  end
end

open_chats = function(name)
  if name == dot.id then M.open_dot() else show_chats(name) end
end

show_reviews = function()
  if client.stale then return report("Code reviews need avi's updated background process. Restart avi once its current work is done.") end
  reviews.open({
    open = function(id)
      client.poll() -- it may be new
      M.open(id)
    end,
  })
end

-- Help and the command palette --------------------------------------------------

-- One key per line: the key, then what it does.
local help_lines = {
  "Sidebar",
  "  j  k        move",
  "  Enter       open; on a project heading, start a session in it",
  "  Enter       on ChatGPT, Claude or Gemini, list its chats; on Dot, open it",
  "  Enter       on Code Review, list the pull requests to review",
  "  Enter       on an agent count, fold or unfold delegated work",
  "  Cmd         hold to number the sessions; with a number, open that one",
  "  gA          jump to a delegated agent",
  "  n           new session; on ChatGPT, Claude or Gemini, a new chat",
  "  a           add a chat or terminal to the workspace",
  "  N           new project",
  "  b           the project's base branch",
  "  C           new session on the project's cloud machine",
  "  d           changes: diff, commit, push",
  "  p           pull request",
  "  s           dev server log",
  "  o           open the preview URL",
  "  O           open the shared browser, which the agent sees too",
  "  S           spotlight: show the workspace's commits in your main checkout",
  "  A           archive",
  "  D           delete; on a project heading, the project (once it is empty)",
  "  R           rename; on a project heading, the project",
  "  u           toggle unread",
  "  P           pin the session to the top of the sidebar, or unpin it",
  "  x           close a session",
  "  r           retry a failed setup, or refresh",
  "  f           find a file",
  "  /           search on a chat row; elsewhere, find workspace text",
  "  za          show archived workspaces",
  "  Ctrl-W l    go to the composer",
  "  q           quit (work keeps running)",
  "",
  "Composer",
  "  Enter       send (queues while the agent works)",
  "  Cmd-Enter   add a line; also Ctrl-G Enter",
  "  Space Enter send now, steering the running turn",
  "  Up  Down    earlier and later prompts",
  "  Space h     list of earlier prompts",
  "  Shift-Tab   cycle code → plan → ask",
  "  Space m     agent, model and effort; Ctrl-G m in Insert mode",
  "  /           list the slash commands; Tab completes, Enter runs",
  "  /model      pick any agent's model; or directly, same agent: /model opus",
  "  /login      sign in to the session's agent",
  "  /effort     change the effort only; or directly: /effort high",
  "  Space P     permissions: ask first → auto-edit → full auto",
  "  Space a     answer an approval, question or plan",
  "  Space i     interrupt",
  "  Space q     queued messages",
  "  Space r     rename the session",
  "  Space f     attach a file",
  "  Space F     remove an attachment",
  "  Space p     paste text, files or images; Ctrl-V in Insert mode",
  "  Space @     mention a file; Ctrl-G f in Insert mode",
  "  Space d     changes",
  "  Space s     sidebar",
  "  gA          delegated work (Ctrl-G a in Insert mode)",
  "  Space S     spotlight: show this workspace in your main checkout",
  "  /clear      fresh session in the same workspace",
  "",
  "Transcript",
  "  Enter       expand a tool call, or answer the pending request",
  "  go          open the agent under the cursor",
  "  gA          delegated work",
  "  ]a  [a      next and previous agent",
  "  q           return to the parent from an agent",
  "  ]]  [[      next and previous prompt",
  "  gy          copy the message",
  "  gq          quote the selection into the composer (Visual mode)",
  "  gF          fork a new workspace from this message",
  "  ga          answer the pending request",
  "  gI          interrupt",
  "  gd          changes",
  "  gs          dev server",
  "  gS          spotlight: show this workspace in your main checkout",
  "",
  "Everywhere",
  "  Ctrl-P      commands and sessions",
  "  Ctrl-F      look around: find a file; Tab switches to text search",
  "  Ctrl-\\      show or hide a terminal of the project; it keeps running",
  "  2 Ctrl-\\    terminal 2, and so on (Normal mode)",
  "  Space ;     the IDE for this workspace, and back",
  "  Ctrl-G ;    the same, from the composer's Insert mode",
  "  Ctrl-]      sidebar",
  "  Ctrl-Z      suspend",
}

local function help()
  local buffer = vim.api.nvim_create_buf(false, true)
  vim.bo[buffer].bufhidden = "wipe"
  vim.api.nvim_buf_set_lines(buffer, 0, -1, false, help_lines)
  vim.bo[buffer].modifiable = false
  local width, height = math.min(76, vim.o.columns - 4), math.min(#help_lines, vim.o.lines - 6)
  local window = vim.api.nvim_open_win(buffer, true, {
    relative = "editor", width = width, height = height, style = "minimal", border = "rounded",
    row = math.max(0, math.floor((vim.o.lines - height) / 3)), col = math.max(0, math.floor((vim.o.columns - width) / 2)),
    title = " avi ",
  })
  for index, line in ipairs(help_lines) do
    if not line:match("^ ") and line ~= "" then vim.api.nvim_buf_add_highlight(buffer, -1, "AviTitle", index - 1, 0, -1) end
  end
  for _, key in ipairs({ "q", "<Esc>", "?" }) do
    vim.keymap.set("n", key, function() vim.api.nvim_win_close(window, true) end, { buffer = buffer, nowait = true })
  end
end

local function quit()
  review(ides, "Quit avi", true, function() vim.cmd.qall({ bang = true }) end)
end

-- Cloud ------------------------------------------------------------------------

-- Open a draft for a session on the project's cloud machine.
local function new_cloud_session(project)
  local name = remote.for_repository(project.dir)
  if not name then return end
  remote.wake(name) -- it is ready by the time the prompt is written
  local settings = config.load(project.dir)
  sidebar.selected = nil
  sidebar.draw()
  chat.open_draft({
    cloud = name, directory = remote.directory(name), repository = remote.directory(name), provider = settings.provider,
    model = settings.model or "", effort = settings.effort or "", permission = project.permission or settings.permission,
    mode = "code", worktree = true, base = project.base or settings.base, project = project.id,
    name = "New session in " .. project.name,
  }, main)
end

-- Run something that talks to the user in a floating pane. `done` follows if it
-- succeeds; a failure stays on the screen, to be read.
local function run_in_pane(title, command, directory, done)
  local buffer = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_open_win(buffer, true, vim.tbl_extend("force", terminal.layout(), {
    style = "minimal", border = "rounded", title = " " .. title .. " ", footer = " Ctrl-C cancel ",
  }))
  vim.bo[buffer].bufhidden = "wipe"
  vim.fn.termopen(command, {
    cwd = directory, env = { AVI_WORKSPACE = directory },
    on_exit = vim.schedule_wrap(function(_, code)
      if code ~= 0 or not vim.api.nvim_buf_is_valid(buffer) then return end
      vim.api.nvim_buf_delete(buffer, { force = true })
      done()
    end),
  })
  vim.keymap.set("n", "q", "<Cmd>bdelete!<CR>", { buffer = buffer })
  vim.cmd.startinsert()
end

-- Set up the project's cloud machine, or finish what was skipped.
function M.set_up_cloud(project, done)
  run_in_pane("Cloud · " .. project.name, { vim.env.AVI_ROOT .. "/avi", "cloud" }, project.dir, function()
    remote.sync()
    if done then done() end
  end)
end

local logins = { claude = { "auth", "login" }, codex = { "login" }, gemini = { "login" } }

-- Sign in to an agent, or GitHub, with its own program: on a cloud machine or
-- on this computer.
function M.sign_in(name, machine)
  local label = sidebar.agent_names[name] or "GitHub"
  local command, directory
  if machine then
    command, directory = { vim.env.AVI_ROOT .. "/avi", "cloud", "login", name }, remote.repository(machine)
  else
    command, directory = vim.list_extend({ common.command(name) }, logins[name]), launch_directory()
  end
  if vim.fn.executable(command[1]) ~= 1 then return report("`" .. command[1] .. "` is not installed.") end
  run_in_pane("Sign in to " .. label .. (machine and " on the cloud machine" or ""), command, directory, function()
    if logins[name] then client.tell("signed_in", { provider = name, cloud = machine }) end
    vim.notify("Signed in to " .. label .. (machine and " on the cloud machine." or "."))
  end)
end

local function choose_sign_in()
  local workspace, project = current_workspace(), current_project()
  local machine = workspace and workspace.cloud or project and remote.for_repository(project.dir)
  local items = {}
  for _, place in ipairs(machine and { machine, false } or { false }) do
    for _, name in ipairs({ "claude", "codex", "gemini", place and "github" or nil }) do
      items[#items + 1] = { name = name, machine = place or nil }
    end
  end
  picker.open({
    title = "Sign in", items = items, filter = false,
    format = function(item)
      return (sidebar.agent_names[item.name] or "GitHub")
        .. (item.machine and " on " .. (project and project.name .. "'s" or "the") .. " cloud machine " .. remote.icon or machine and " on this computer" or "")
    end,
    on_choice = function(item) M.sign_in(item.name, item.machine) end,
  })
end

-- A new session on the project's cloud machine, which is set up the first time.
function M.cloud()
  local project = current_project()
  if not project then return vim.notify("Cloud sessions belong to a project. Go to one first; N creates one.") end
  if remote.for_repository(project.dir) then return new_cloud_session(project) end
  M.set_up_cloud(project, function() new_cloud_session(project) end)
end

-- Sessions of workspaces that are not archived, most recent first.
local function recent_sessions()
  local sessions = {}
  for _, session in pairs(client.state.sessions) do
    local workspace = client.state.workspaces[session.workspace]
    if workspace and not workspace.archived_at then sessions[#sessions + 1] = session end
  end
  table.sort(sessions, function(a, b) return (a.last_message_at or a.created_at) > (b.last_message_at or b.created_at) end)
  return sessions
end

local function choose_session()
  local sessions = recent_sessions()
  if #sessions == 0 then return vim.notify("No sessions yet. n starts one.") end
  picker.open({
    title = "Recent sessions", items = sessions,
    format = function(session) return (session.name or session.id) .. remote.mark(session) end,
    on_choice = function(session) M.open(session.id) end,
  })
end

M.worktrees = worktrees.open

local function palette()
  local items = {
    { "New session", function() M.new_session() end },
    { "New session in another directory…", function()
      picker.input({ prompt = "Directory: ", default = launch_directory() .. "/", completion = "dir" }, function(directory)
        M.new_session((vim.fn.fnamemodify(vim.fn.expand(directory), ":p"):gsub("/$", "")))
      end)
    end },
    { "Add a chat or terminal to this workspace", function() M.new_tab() end },
    { "New session on the project's cloud machine", function() M.cloud() end },
    { "Sign in to an agent…", choose_sign_in },
    { "Cloud: set up the project's machine, or finish setting it up", function()
      local project = current_project()
      if project then M.set_up_cloud(project) else vim.notify("Select a project first.") end
    end },
    { dot.name == "Dot" and "Dot" or ("Dot · " .. dot.name), M.open_dot },
    { "ChatGPT chats", function() show_chats("codex") end },
    { "Claude chats", function() show_chats("claude") end },
    { "Gemini chats", function() show_chats("gemini") end },
    { "Code review", show_reviews },
    { "Delegated work: jump to agent", pick_agent },
    { "New project…", new_project },
    { "Rename project", function() rename_project() end },
    { "Project base branch", project_base },
    { "Delete project", function() delete_project() end },
    { "Changes: diff, commit, push", M.changes },
    { "Pull request", function()
      local workspace = current_workspace()
      if workspace then changes.pull_request(workspace.id) end
    end },
    { "Dev server: start or show log", M.dev },
    { "Dev server: stop", function()
      local workspace = current_workspace()
      if workspace then call("dev", { workspace = workspace.id, action = "stop" }) end
    end },
    { "Open preview in the browser", function() M.preview() end },
    { "Open the shared browser", function() M.browser() end },
    { "Spotlight: show this workspace in the main checkout (toggle)", function() spotlight() end },
    { "Find a file in this workspace", function() M.explore("files") end },
    { "Find text in this workspace", function() M.explore("text") end },
    { "Terminal: show or hide", function() M.terminal() end },
    { "IDE: switch to the editor for this workspace", function() M.ide() end },
    { "Rename session", rename },
    { "Pin or unpin session", toggle_pin },
    { "Archive workspace", function() archive() end },
    { "Delete workspace", function() archive(true) end },
    { "Show or hide archived workspaces", function()
      sidebar.show_archived = not sidebar.show_archived
      sidebar.draw()
    end },
    { "Worktrees: list all, delete leftovers", M.worktrees },
    { "Focus sidebar", focus_sidebar },
    { "Help", help },
    { "Quit avi (work keeps running)", quit },
  }
  for _, session in ipairs(recent_sessions()) do
    local status = sidebar.session_status(session)
    local note = status == "needs_input" and "  (needs input)" or status == "active" and "  (working)" or ""
    items[#items + 1] = { "→ " .. (session.name or session.id) .. remote.mark(session) .. note, function() M.open(session.id) end }
    for _, agent in ipairs(session.delegates or {}) do
      items[#items + 1] = { "  ↳ " .. agent.label .. "  · " .. session.name, function() M.open(session.id, agent.id) end }
    end
  end
  picker.open({
    title = "Commands", items = items, filter = true, format = function(item) return item[1] end,
    on_choice = function(item) item[2]() end,
  })
end

-- Look around the workspace under the cursor or, with none, the repository.
function M.explore(mode)
  local workspace = current_workspace()
  local directory = workspace and workspace.dir or current_repository()
  return explore.open({
    dir = directory, name = workspace and (workspace.name or workspace.id) or vim.fn.fnamemodify(directory, ":t"),
    mode = mode, on_open = function(path, line)
      -- Not the main checkout, as for the switch key: the file is in this one.
      M.edit(path, line, workspace and workspace.dir or git.repository(directory) or directory)
    end,
  })
end

-- Open a file in the IDE of a directory. One on a cloud machine, where no IDE can
-- reach it, opens in the main window instead; Ctrl-] returns to the sidebar.
function M.edit(path, line, directory)
  with_agreement(path, function()
    if remote.split(path) then
      if not valid(main) then return end
      vim.api.nvim_set_current_win(main)
      vim.cmd.edit(vim.fn.fnameescape(path))
      vim.b.avi_line = line -- for when it is there
      pcall(vim.api.nvim_win_set_cursor, main, { line or 1, 0 })
      vim.wo[main].winbar = "  " .. vim.fn.fnamemodify(path, ":~"):gsub("%%", "%%%%") .. "  ·  Ctrl-] sidebar"
      vim.wo[main].number = true
      return
    end
    -- Ctrl-F can be used over another popup, such as Changes. Leaving that closes
    -- it, and M.ide does nothing in one.
    if valid(main) and vim.api.nvim_win_get_config(0).relative ~= "" then vim.api.nvim_set_current_win(main) end
    -- The path can be relative ($AVI_CONFIG), and the IDE runs in another directory.
    M.ide({ directory = directory, file = vim.fs.abspath(path), line = line })
  end)
end

-- State changes -----------------------------------------------------------------

-- Whether the user is looking at avi. With the IDE on screen they are not, although
-- the terminal still has the focus.
local function looking() return focused and not hidden end

local function os_notify(text)
  if looking() or vim.fn.has("mac") ~= 1 or (#vim.api.nvim_list_uis() == 0 and not hidden) then return end
  notifier.send(text)
end

local function play_sound(name)
  pcall(vim.system, { "afplay", "/System/Library/Sounds/" .. name .. ".aiff" }, {}, function() end)
end

local function on_state()
  local viewing = chat.active() and chat.active().id
  for id, session in pairs(client.state.sessions) do
    local before = previous[id]
    local requests = #(session.requests or {})
    if before and session.kind == "chat" then
      local message
      local needs_you = requests > 0 and before.requests == 0
      local own = needs_you and session.requests[1].own
      if needs_you then
        local kind = session.requests[1].kind
        message = (kind == "plan" and "has a plan to review" or kind == "question" and "has a question" or "needs approval")
      elseif before.agent == "active" and session.agent == "done" then
        message = "finished"
      elseif before.agent == "active" and session.agent == "failed" then
        message = "failed"
      end
      local workspace = client.state.workspaces[session.workspace]
      if message and (id ~= viewing or not looking()) then
        local settings = config.load(workspace and (workspace.repository or workspace.dir))
        if settings.notify then
          local text = own and ("avi has a question about " .. (session.name or id))
            or (session.name or id) .. " " .. message
          vim.notify(text)
          os_notify(text)
        end
        if needs_you and settings.sound then play_sound(settings.sound) end
      end
    end
    -- A message that is still on its way may come back; that is no turn that ended.
    previous[id] = { agent = session.sending and before and before.agent or session.agent, requests = requests }
    -- Reading happens in the conversation; from the sidebar `u` can mark it unread.
    if id == viewing and session.unread and looking() and vim.api.nvim_get_current_win() ~= sidebar_window then
      if not session.cloud or remote.status(session.cloud) == "on" then
        client.tell("session_update", { session = id, fields = { unread = false } })
      end
    end
  end
  for id in pairs(previous) do
    if not client.state.sessions[id] then previous[id] = nil end
  end
  if sidebar.selected and sidebar.selected ~= dot.id and not client.state.sessions[sidebar.selected] then
    sidebar.selected = nil
  end
  for id, buffer in pairs(dev_logs) do
    local workspace = client.state.workspaces[id]
    if not workspace or workspace.archived_at then
      -- Deleting the buffer also ends its `tail -F`.
      pcall(vim.api.nvim_buf_delete, buffer, { force = true })
      dev_logs[id] = nil
    end
  end
  sidebar.draw()
  chat.on_state()
  changes.on_state()
  reviews.on_state()
  tell_ide()
end

-- Setup ---------------------------------------------------------------------------

local function scratch(name)
  local buffer = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(buffer, "avi://" .. name)
  vim.bo[buffer].bufhidden = "hide"
  return buffer
end

local function search_from_sidebar()
  local row = sidebar.current()
  local provider = row and row.chats
  if provider == dot.id then return M.open_dot(true) end
  if sidebar.agent_names[provider] then return search_chats(provider) end
  M.explore("text")
end

local function start_dot()
  local dot_name = config.load().dot_name
  dot.name = type(dot_name) == "string" and vim.trim(dot_name):gsub("%s+", " ") or ""
  if dot.name == "" then dot.name = "Dot" end
  sidebar.draw()
  if dot.start(refresh_dot_name, true) == "open" then refresh_dot_name() end
end

local function setup_autocmds()
  vim.api.nvim_create_autocmd("FocusGained", { callback = function()
    focused = true
    watch_command_key()
    on_state()
  end })
  vim.api.nvim_create_autocmd("FocusLost", { callback = function()
    focused = false
    watch_command_key()
  end })
  vim.api.nvim_create_autocmd({ "WinEnter", "VimResume" }, { callback = watch_command_key })
  vim.api.nvim_create_autocmd({ "VimSuspend", "VimLeavePre" }, { callback = command_key.stop })
  vim.api.nvim_create_autocmd("VimLeavePre", { callback = client.keep })
  vim.api.nvim_create_autocmd("WinScrolled", { pattern = tostring(sidebar_window), callback = sidebar.on_scroll })
  -- Unlike 'clipboard', this leaves the clipboard alone when text is deleted.
  vim.api.nvim_create_autocmd("TextYankPost", { callback = function()
    local event = vim.v.event
    if event.operator == "y" and event.regname == "" then
      pcall(vim.fn.setreg, "+", event.regcontents, event.regtype)
    end
  end })
  -- A Neovim that is on no screen has nothing to number.
  vim.api.nvim_create_autocmd("UILeave", { callback = watch_command_key })
  unseen.setup()
  vim.api.nvim_create_autocmd("UIEnter", { callback = function()
    -- Not always the parent process: after :restart that is another one.
    local screen = vim.api.nvim_get_chan_info(vim.v.event.chan)
    tui = vim.tbl_get(screen, "client", "attributes", "pid") or vim.uv.os_getppid()
    unseen.watch(tui, M._screen_lost)
    if not hidden then return end -- avi's own start
    hidden, shown = false, nil
    dither.uncover()
    watch_command_key()
    on_state()
  end })
  vim.api.nvim_create_autocmd("VimResized", { callback = function()
    sidebar.draw()
    draw_home()
  end })
end

function M.setup()
  dashboard, home = scratch("sessions"), scratch("workspace")
  vim.opt.showmode = false
  vim.opt.shortmess:append("I")
  vim.opt.fillchars:append({ vert = "│", eob = " " })
  vim.opt.laststatus = 3
  vim.opt.swapfile = false
  vim.opt.termguicolors = true
  vim.o.statusline = "  n New   a Add   d Changes   s Dev   ? Help %= Ctrl-P Commands   Ctrl-] Sidebar  "
  render.setup_highlights()
  sidebyside.setup_highlights()
  motion.setup(config.load().animations ~= false)
  dither.enabled = motion.enabled

  main = vim.api.nvim_get_current_win()
  welcome_entries = {
    { "n", "New session", function() M.new_session() end },
    { "N", "New project", new_project },
    { "p", "Projects", choose_project },
    { "r", "Recent sessions", choose_session },
    { "f", "Find file", function() M.explore("files") end },
    { "t", "Find text", function() M.explore("text") end },
    { "c", "Configuration", function()
      vim.fn.mkdir(vim.fs.dirname(config.user_path()), "p")
      -- Whatever the sidebar cursor is on: the file belongs to no workspace.
      local directory = launch_directory()
      M.edit(config.user_path(), nil, git.repository(directory) and git.main_repository(directory) or directory)
    end },
    { "?", "Keys", help },
    { "q", "Quit", quit },
  }
  for _, entry in ipairs(welcome_entries) do
    vim.keymap.set("n", entry[1], entry[3], { buffer = home, nowait = true })
  end
  show_home()
  vim.cmd("topleft " .. math.max(24, math.min(40, math.floor(vim.o.columns * 0.3))) .. "vsplit")
  sidebar_window = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(sidebar_window, dashboard)
  vim.wo[sidebar_window].winbar = "  avi  ·  Sessions"
  vim.wo[sidebar_window].winfixwidth = true
  vim.wo[sidebar_window].cursorline = true
  vim.wo[sidebar_window].wrap = false
  vim.wo[sidebar_window].number = false
  sidebar.setup(dashboard, sidebar_window)

  vim.g.mapleader = " " -- read when a mapping is made, so set it before any
  chat.setup({
    pick_agent = pick_agent, select_agent = sidebar.select_agent,
    focus_sidebar = focus_sidebar, changes = M.changes, dev = M.dev, open = M.open, new_tab = M.new_tab,
    start_draft = start_draft, start_away = start_away, choose_base = choose_base, session_gone = show_home, palette = palette, rename = rename,
    explore = function() M.explore("files") end, spotlight = function() spotlight() end, sign_in = function(...) M.sign_in(...) end,
    ide = function() M.ide() end,
  })
  changes.setup({
    prompt = prompt_agent, edit = M.edit, quote = chat.quote,
  })

  local commands = {
    AviAgents = pick_agent,
    AviSessions = focus_sidebar, AviNew = function() M.new_session() end, AviAdd = function() M.new_tab() end,
    AviChanges = M.changes, AviDev = M.dev, AviPreview = function() M.preview() end, AviBrowser = function() M.browser() end, AviCommands = palette,
    AviHelp = help, AviFiles = function() M.explore("files") end, AviGrep = function() M.explore("text") end,
    AviTerminal = function() M.terminal() end, AviIde = function() M.ide() end,
    -- During a switch the demo would replace the transition, and the switch with it.
    AviDither = function() if not hidden then dither.demo() end end,
    AviStopDev = function()
      local workspace = current_workspace()
      if workspace then call("dev", { workspace = workspace.id, action = "stop" }) end
    end,
  }
  for name, action in pairs(commands) do vim.api.nvim_create_user_command(name, action, {}) end
  vim.keymap.set("n", "<C-p>", palette)
  vim.keymap.set("n", "<Leader>;", function() M.ide() end)
  vim.keymap.set("n", "<C-f>", function() M.explore("files") end)
  vim.keymap.set("n", "<C-]>", focus_sidebar)
  vim.keymap.set("n", "<C-\\>", function() M.terminal(vim.v.count > 0 and vim.v.count or nil) end)
  vim.keymap.set({ "i", "t" }, "<C-\\>", function() M.terminal() end)
  vim.keymap.set({ "n", "i" }, "<C-z>", "<Cmd>suspend<CR>")

  local function map(key, action)
    vim.keymap.set("n", key, function()
      local row = sidebar.current()
      if row and (row.agent or row.directory) and key:match("^[ADPRxu]$") then
        return vim.notify("Select the parent session to change it.")
      end
      if row and row.chats and key:match("^[ar]$") then return vim.notify("Chats have no workspace.") end
      if row and row.reviews and (key:match("^[adsSopADRuPxr]$") or key == "gs") then
        return vim.notify("Code Review has no workspace.")
      end
      action()
    end, { buffer = dashboard, nowait = true })
  end
  -- On an agent's row, new means a new chat with it.
  local function new()
    local row = sidebar.current()
    if row and sidebar.agent_names[row.chats] then M.new_chat(row.chats) else M.new_session() end
  end
  map("n", new)
  map("gn", new)
  map("a", function() M.new_tab() end)
  map("j", function() sidebar.move(1, vim.v.count1) end)
  map("k", function() sidebar.move(-1, vim.v.count1) end)
  map("<Down>", function() sidebar.move(1, vim.v.count1) end)
  map("<Up>", function() sidebar.move(-1, vim.v.count1) end)
  map("<CR>", open_row)
  map("l", open_row)
  -- Terminals keep Cmd-1 for their tabs; one set up for avi sends Alt-1 for it.
  -- Elsewhere Alt-1 would leave Insert mode and start a count.
  for number = 1, 9 do
    for _, key in ipairs({ "<M-" .. number .. ">", "<D-" .. number .. ">" }) do
      map(key, function() open_number(number) end)
      vim.keymap.set({ "n", "x", "i" }, key, "<Nop>")
    end
  end
  map("gA", pick_agent)
  -- Moving right from the sidebar lands in the composer, not the transcript above it.
  for _, key in ipairs({ "<C-w>l", "<C-w><C-l>", "<C-w>w", "<C-w><C-w>" }) do
    map(key, function()
      chat.focus_composer()
      if vim.api.nvim_get_current_win() == sidebar_window then vim.cmd.wincmd("l") end
    end)
  end
  map("d", M.changes)
  map("s", M.dev)
  map("gs", M.dev)
  map("o", function() M.preview() end)
  map("O", function() M.browser() end)
  map("S", function() spotlight() end)
  map("f", function() M.explore("files") end)
  map("/", search_from_sidebar)
  map("p", function()
    local workspace = current_workspace()
    if workspace then changes.pull_request(workspace.id) end
  end)
  map("A", function() archive() end)
  map("D", function()
    if heading_project() then return delete_project(heading_project()) end
    archive(true)
  end)
  map("N", new_project)
  map("b", project_base)
  map("C", function() M.cloud() end)
  map("R", rename)
  map("u", toggle_unread)
  map("P", toggle_pin)
  map("r", retry)
  map("x", close_session)
  map("za", function()
    sidebar.show_archived = not sidebar.show_archived
    sidebar.draw()
  end)
  map("?", help)
  map("q", quit)
  vim.keymap.set("n", "gn", function() M.new_session() end, { buffer = home, nowait = true })

  setup_autocmds()

  local ok, err = client.connect()
  if not ok then
    sidebar.draw()
    return report(err)
  end
  client.on_state = on_state
  client.on_transcript = chat.on_transcript
  remote.start()
  client.start_polling()
  start_dot()
  if client.stale then
    vim.notify("avi was updated. The background process follows once no agent is working.")
  end
  local spinner = vim.uv.new_timer()
  local beat = 0
  spinner:start(60, 60, vim.schedule_wrap(function()
    beat = beat + 1
    pcall(chat.tick)
    pcall(reviews.tick)
    if beat % 2 == 0 then pcall(sidebar.tick) end -- it redraws the whole list, so half as often
  end))
  M._spinner = spinner

  -- Start on the welcome screen, with its keys ready.
  vim.schedule(function()
    if not sidebar.selected and valid(main) then
      draw_home()
      welcome.light_up(home)
      vim.api.nvim_set_current_win(main)
    end
  end)
end

M._on_state = on_state
M._show_home = show_home
M._palette = palette
M._archive = archive

return M
