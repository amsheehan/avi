-- avi: a Neovim cockpit for AI coding sessions. This module lays out the
-- windows and wires the sidebar, chat, changes and dev-server views to the
-- background daemon.
local M = {}
local agents = require("avi.agents")
local changes = require("avi.ui.changes")
local chat = require("avi.ui.chat")
local client = require("avi.client")
local config = require("avi.config")
local dither = require("avi.ui.dither")
local explore = require("avi.ui.explore")
local git = require("avi.git")
local ide = require("avi.ide")
local models = require("avi.ui.models")
local motion = require("avi.ui.motion")
local picker = require("avi.ui.picker")
local render = require("avi.ui.render")
local sidebar = require("avi.ui.sidebar")
local sidebyside = require("avi.ui.sidebyside")
local terminal = require("avi.ui.terminal")
local tmux = require("avi.tmux")
local unsaved = require("avi.ui.unsaved")
local unseen = require("avi.ui.unseen")
local util = require("avi.util")
local welcome = require("avi.ui.welcome")

local function launch_directory()
  return vim.env.AVI_WORKSPACE or vim.fn.getcwd()
end
local dashboard, home, sidebar_window, main
local welcome_entries = {} -- { key, label, action } shown on the welcome screen
local terminals, dev_logs = {}, {}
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

local function focus_sidebar()
  if valid(sidebar_window) then
    vim.cmd.stopinsert()
    vim.api.nvim_set_current_win(sidebar_window)
    sidebar.draw()
  end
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

local function attach(session)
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
    local job = vim.fn.termopen(tmux.command({ "attach-session", "-t", "=" .. id }), {
      env = { TMUX = "" },
      on_exit = function()
        if terminals[id] == buffer then terminals[id] = nil end
        vim.schedule(function()
          if valid(main) and vim.api.nvim_win_get_buf(main) == buffer then show_home() end
          if vim.api.nvim_buf_is_valid(buffer) then vim.api.nvim_buf_delete(buffer, { force = true }) end
        end)
      end,
    })
    if job <= 0 then
      terminals[id] = nil
      show_home()
      vim.api.nvim_buf_delete(buffer, { force = true })
      return report("Could not attach to " .. id)
    end
    vim.keymap.set("t", "<C-]>", function() focus_sidebar() end, { buffer = buffer })
    vim.keymap.set("n", "<C-]>", focus_sidebar, { buffer = buffer })
    vim.keymap.set("t", "<C-z>", [[<C-\><C-n><Cmd>suspend<CR>]], { buffer = buffer })
    vim.keymap.set("n", "i", vim.cmd.startinsert, { buffer = buffer })
  end
  vim.wo[main].winbar = "  " .. (session.name or session.id):gsub("%%", "%%%%") .. "  ·  terminal  ·  Ctrl-] sidebar"
  vim.cmd.startinsert()
end

-- Show or hide a floating shell of the workspace the user is pointing at or,
-- with none, of the main checkout. Without a number, the one used last.
function M.terminal(number)
  if terminal.is_open() then return terminal.hide() end
  if vim.api.nvim_win_get_config(0).relative ~= "" then return end -- another popup
  if not tmux.available() then return report("The terminal needs tmux, which is not installed.") end
  local workspace = current_workspace()
  if workspace then
    if workspace.archived_at then return report("This workspace is archived; its worktree is gone.") end
    if workspace.status ~= "ready" then return report("The workspace's worktree is not ready yet.") end
    return terminal.show({
      name = "float-" .. workspace.id, number = number, directory = workspace.cwd, title = workspace.name or workspace.id,
      focus_sidebar = focus_sidebar,
    })
  end
  local directory = current_repository()
  directory = git.repository(directory) and git.main_repository(directory) or directory
  terminal.show({
    name = "float-" .. vim.fn.sha256(directory):sub(1, 12), number = number, directory = directory,
    title = vim.fn.fnamemodify(directory, ":t"), focus_sidebar = focus_sidebar,
  })
end

-- The IDE -------------------------------------------------------------------------

function M._hidden() return hidden end

-- The directory whose IDE belongs to what the user is pointing at, or nil and why.
local function ide_directory()
  local workspace = current_workspace()
  if workspace then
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
function M.ide(options)
  options = options or {}
  if hidden or vim.api.nvim_win_get_config(0).relative ~= "" then return end -- another popup
  if setting_up then return vim.notify("LazyVim is still being set up.") end
  local directory, err = options.directory, nil
  if not directory then directory, err = ide_directory() end
  if not directory then return report(err) end
  -- An IDE that is there has loaded its configuration, and can hold unsaved work, also
  -- when it is too busy to answer.
  local address = ide.address(directory)
  if ide.configured() or (address and ide.alive(address)) then return switch(directory, options) end
  picker.confirm("No Neovim configuration found. Set up LazyVim in "
    .. vim.fn.fnamemodify(vim.fn.stdpath("config"), ":~") .. "?", function()
    set_up_lazyvim(function() switch(directory, options) end)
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
  client.call("open", { workspace = session.workspace, session = id })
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

local function open_row()
  local row = sidebar.current()
  if not row then return end
  if row.directory then return sidebar.toggle_agents(row) end
  if row.session then return M.open(row.session, row.agent) end
  if row.workspace then return open_workspace(row.workspace) end
  if row.project then return M.new_session() end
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

local function start_draft(draft, message)
  local result, err = client.call("start", {
    directory = draft.directory, text = message.text, parts = message.parts, labels = message.labels,
    provider = draft.provider, model = draft.model, effort = draft.effort, mode = draft.mode,
    permission = draft.permission, worktree = draft.worktree, base = draft.base, project = draft.project,
  })
  if not result then return nil, err end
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
  local function create(params)
    params.workspace = workspace.id
    local result = call("session_create", params)
    if result then M.open(result.session) end
  end
  local items = {
    { "New chat in this workspace", function()
      models.choose_provider(workspace.cwd, function(provider, model, effort)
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
  picker.open({
    title = "Base branch", items = git.branches(draft.repository),
    on_choice = function(branch)
      draft.base, draft.worktree = branch, true
      done()
    end,
  })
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
  local result, err = client.call("send", { session = session.id, text = text })
  client.poll()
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
  -- Archived workspaces are usually hidden, so say that they go too.
  local archived = 0
  for _, workspace in pairs(client.state.workspaces) do
    if workspace.project == project.id and workspace.archived_at then archived = archived + 1 end
  end
  local explain = archived > 0
    and (" and its " .. archived .. (archived == 1 and " archived workspace?" or " archived workspaces?")) or "?"
  picker.confirm("Delete the project " .. project.name .. explain, function()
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
  if not workspace.dir or not git.repository(workspace.dir) then return vim.notify("Not a git repository.") end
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
    vim.bo[entry].bufhidden = "hide"
    vim.api.nvim_win_set_buf(main, entry)
    vim.api.nvim_win_call(main, function()
      vim.fn.termopen({ "tail", "-n", "+1", "-F", dev.log })
    end)
    local id = workspace.id
    local function map(key, action) vim.keymap.set("n", key, action, { buffer = entry, nowait = true }) end
    map("R", function() call("dev", { workspace = id, action = "restart" }) end)
    map("S", function() call("dev", { workspace = id, action = "stop" }) end)
    map("o", function() M.preview(id) end)
    map("q", function() chat.restore() end)
    map("gs", function() chat.restore() end)
    map("<C-]>", focus_sidebar)
  else
    vim.api.nvim_win_set_buf(main, entry)
  end
  vim.wo[main].winbar = "  Dev server  ·  " .. (dev.url or dev.status) .. "  ·  o open · R restart · S stop · q back"
  vim.api.nvim_set_current_win(main)
  vim.cmd.stopinsert()
  vim.cmd.normal({ args = { "G" }, bang = true })
end

function M.dev()
  local workspace = current_workspace()
  if not workspace then return vim.notify("Select a workspace first.") end
  if not (workspace.dev and (workspace.dev.status == "running" or workspace.dev.status == "starting")) then
    if not call("dev", { workspace = workspace.id, action = "start" }) then return end
    workspace = client.state.workspaces[workspace.id]
  end
  dev_view(workspace)
end

function M.preview(workspace_id)
  local workspace = workspace_id and client.state.workspaces[workspace_id] or current_workspace()
  local url = workspace and workspace.dev and workspace.dev.url
  if not url then return vim.notify("The dev server has no URL yet. Press s to see its log.") end
  vim.ui.open(url)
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
  local method = (delete or workspace.archived_at) and "delete" or "archive"
  local verb = method == "delete" and "Delete" or "Archive"
  local name = workspace.name or workspace.id
  local explain = method == "delete" and " and its conversation?" or (workspace.managed and " and remove its worktree?" or "?")
  -- The conversation closes only once the workspace really is archived.
  local function finished(result)
    if result == nil then return end
    local viewing = sidebar.selected and client.state.sessions[sidebar.selected]
    if (viewing and viewing.workspace == workspace.id) or (sidebar.selected and not viewing) then show_home() end
    client.poll()
    focus_sidebar()
  end
  local directories = {}
  -- The main checkout's IDE is not the workspace's, and an archived one has none.
  if workspace.managed and workspace.dir and not workspace.archived_at then
    directories[workspace.dir] = ide.address(workspace.dir)
  end
  picker.confirm(verb .. " " .. name .. explain, function()
    review(directories, verb .. " " .. name, false, function(unanswered)
      local params = { workspace = workspace.id, abandon_ide = unanswered }
      local result, err, details = client.call(method, params)
      if result == nil and details and details.dirty then
        return picker.confirm("The worktree has uncommitted changes. Discard them?", function()
          params.force = true
          finished(call(method, params))
        end)
      end
      report(result == nil and err or nil)
      finished(result)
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
    if session then call("session_update", { session = session.id, fields = { name = name } }) end
    if alone or not session then call("workspace_update", { workspace = workspace.id, fields = { name = name } }) end
  end)
end

local function toggle_unread()
  local workspace = current_workspace()
  if not workspace then return end
  local sessions = client.sessions_of(workspace.id)
  local row = sidebar.current()
  local target = row and row.session and client.state.sessions[row.session] or sessions[#sessions]
  if target then call("session_update", { session = target.id, fields = { unread = not target.unread } }) end
end

local function retry()
  local workspace = current_workspace()
  if not workspace then return end
  if workspace.status == "failed" or (workspace.setup and workspace.setup.status == "failed") then
    call("retry", { workspace = workspace.id })
  else
    call("refresh", { workspace = workspace.id })
  end
end

local function close_session()
  local row = sidebar.current()
  local session = row and row.session and client.state.sessions[row.session]
  if not session then return end
  if #client.sessions_of(session.workspace) <= 1 then return archive() end
  picker.confirm("Close " .. (session.name or session.id) .. "?", function()
    if sidebar.selected == session.id then show_home() end
    call("session_delete", { session = session.id })
    chat.forget(session.id)
    focus_sidebar()
  end)
end

-- Help and the command palette --------------------------------------------------

-- One key per line: the key, then what it does.
local help_lines = {
  "Sidebar",
  "  j  k        move",
  "  Enter       open; on a project heading, start a session in it",
  "  Enter       on an agent count, fold or unfold delegated work",
  "  gA          jump to a delegated agent",
  "  n           new session",
  "  a           add a chat or terminal to the workspace",
  "  N           new project",
  "  b           the project's base branch",
  "  d           changes: diff, commit, push",
  "  p           pull request",
  "  s           dev server log",
  "  o           open the preview URL",
  "  S           spotlight: show the workspace's commits in your main checkout",
  "  A           archive",
  "  D           delete; on a project heading, the project (once it is empty)",
  "  R           rename; on a project heading, the project",
  "  u           toggle unread",
  "  x           close a session",
  "  r           retry a failed setup, or refresh",
  "  f           find a file",
  "  /           find text",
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
  "  Ctrl-\\      show or hide a terminal in the workspace; it keeps running",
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
    format = function(session) return session.name or session.id end,
    on_choice = function(session) M.open(session.id) end,
  })
end

local function palette()
  local items = {
    { "New session", function() M.new_session() end },
    { "New session in another directory…", function()
      picker.input({ prompt = "Directory: ", default = launch_directory() .. "/", completion = "dir" }, function(directory)
        M.new_session((vim.fn.fnamemodify(vim.fn.expand(directory), ":p"):gsub("/$", "")))
      end)
    end },
    { "Add a chat or terminal to this workspace", function() M.new_tab() end },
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
    { "Spotlight: show this workspace in the main checkout (toggle)", function() spotlight() end },
    { "Find a file in this workspace", function() M.explore("files") end },
    { "Find text in this workspace", function() M.explore("text") end },
    { "Terminal: show or hide", function() M.terminal() end },
    { "IDE: switch to the editor for this workspace", function() M.ide() end },
    { "Rename session", rename },
    { "Archive workspace", function() archive() end },
    { "Delete workspace", function() archive(true) end },
    { "Show or hide archived workspaces", function()
      sidebar.show_archived = not sidebar.show_archived
      sidebar.draw()
    end },
    { "Focus sidebar", focus_sidebar },
    { "Help", help },
    { "Quit avi (work keeps running)", quit },
  }
  for _, session in ipairs(recent_sessions()) do
    local status = sidebar.session_status(session)
    local note = status == "needs_input" and "  (needs input)" or status == "active" and "  (working)" or ""
    items[#items + 1] = { "→ " .. (session.name or session.id) .. note, function() M.open(session.id) end }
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

-- Open a file in the IDE of a directory.
function M.edit(path, line, directory)
  -- Ctrl-F can be used over another popup, such as Changes. Leaving that closes
  -- it, and M.ide does nothing in one.
  if valid(main) and vim.api.nvim_win_get_config(0).relative ~= "" then vim.api.nvim_set_current_win(main) end
  -- The path can be relative ($AVI_CONFIG), and the IDE runs in another directory.
  M.ide({ directory = directory, file = vim.fs.abspath(path), line = line })
end

-- State changes -----------------------------------------------------------------

-- Whether the user is looking at avi. With the IDE on screen they are not, although
-- the terminal still has the focus.
local function looking() return focused and not hidden end

local function os_notify(title, text)
  if looking() or vim.fn.has("mac") ~= 1 or (#vim.api.nvim_list_uis() == 0 and not hidden) then return end
  local script = "display notification " .. vim.json.encode(text) .. " with title " .. vim.json.encode(title)
  pcall(vim.system, { "osascript", "-e", script }, {}, function() end)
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
          vim.notify((session.name or id) .. " " .. message)
          os_notify("avi", (session.name or id) .. " " .. message)
        end
        if needs_you and settings.sound then play_sound(settings.sound) end
      end
    end
    previous[id] = { agent = session.agent, requests = requests }
    -- Reading happens in the conversation; from the sidebar `u` can mark it unread.
    if id == viewing and session.unread and looking() and vim.api.nvim_get_current_win() ~= sidebar_window then
      client.call("session_update", { session = id, fields = { unread = false } })
    end
  end
  for id in pairs(previous) do
    if not client.state.sessions[id] then previous[id] = nil end
  end
  if sidebar.selected and not client.state.sessions[sidebar.selected] then sidebar.selected = nil end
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
  tell_ide()
end

-- Setup ---------------------------------------------------------------------------

local function scratch(name)
  local buffer = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(buffer, "avi://" .. name)
  vim.bo[buffer].bufhidden = "hide"
  return buffer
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
    start_draft = start_draft, choose_base = choose_base, session_gone = show_home, palette = palette, rename = rename,
    explore = function() M.explore("files") end, spotlight = function() spotlight() end,
    ide = function() M.ide() end,
  })
  changes.setup({
    prompt = prompt_agent, edit = M.edit, quote = chat.quote,
  })

  local commands = {
    AviAgents = pick_agent,
    AviSessions = focus_sidebar, AviNew = function() M.new_session() end, AviAdd = function() M.new_tab() end,
    AviChanges = M.changes, AviDev = M.dev, AviPreview = function() M.preview() end, AviCommands = palette,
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
      if row and (row.agent or row.directory) and key:match("^[ADRxu]$") then
        return vim.notify("Select the parent session to change it.")
      end
      action()
    end, { buffer = dashboard, nowait = true })
  end
  map("n", function() M.new_session() end)
  map("gn", function() M.new_session() end)
  map("a", function() M.new_tab() end)
  map("j", function() sidebar.move(1, vim.v.count1) end)
  map("k", function() sidebar.move(-1, vim.v.count1) end)
  map("<Down>", function() sidebar.move(1, vim.v.count1) end)
  map("<Up>", function() sidebar.move(-1, vim.v.count1) end)
  map("<CR>", open_row)
  map("l", open_row)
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
  map("S", function() spotlight() end)
  map("f", function() M.explore("files") end)
  map("/", function() M.explore("text") end)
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
  map("R", rename)
  map("u", toggle_unread)
  map("r", retry)
  map("x", close_session)
  map("za", function()
    sidebar.show_archived = not sidebar.show_archived
    sidebar.draw()
  end)
  map("?", help)
  map("q", quit)
  vim.keymap.set("n", "gn", function() M.new_session() end, { buffer = home, nowait = true })

  vim.api.nvim_create_autocmd("FocusGained", { callback = function()
    focused = true
    on_state()
  end })
  vim.api.nvim_create_autocmd("FocusLost", { callback = function() focused = false end })
  unseen.setup()
  vim.api.nvim_create_autocmd("UIEnter", { callback = function()
    -- Not always the parent process: after :restart that is another one.
    local screen = vim.api.nvim_get_chan_info(vim.v.event.chan)
    tui = vim.tbl_get(screen, "client", "attributes", "pid") or vim.uv.os_getppid()
    unseen.watch(tui, M._screen_lost)
    if not hidden then return end -- avi's own start
    hidden, shown = false, nil
    dither.uncover()
    on_state()
  end })
  vim.api.nvim_create_autocmd("VimResized", { callback = function()
    sidebar.draw()
    draw_home()
  end })

  local ok, err = client.connect()
  if not ok then
    sidebar.draw()
    return report(err)
  end
  client.on_state = on_state
  client.on_transcript = chat.on_transcript
  client.start_polling()
  sidebar.draw()
  if client.stale then
    vim.notify("avi was updated. The background process keeps the old version until its current work finishes; restart avi then.")
  end
  local spinner = vim.uv.new_timer()
  local beat = 0
  spinner:start(60, 60, vim.schedule_wrap(function()
    beat = beat + 1
    pcall(chat.tick)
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

return M
