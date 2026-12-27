-- avi: a Neovim cockpit for AI coding sessions. This module lays out the
-- windows and wires the sidebar, chat, changes and dev-server views to the
-- background daemon.
local M = {}
local changes = require("avi.ui.changes")
local chat = require("avi.ui.chat")
local client = require("avi.client")
local config = require("avi.config")
local explore = require("avi.ui.explore")
local git = require("avi.git")
local models = require("avi.ui.models")
local picker = require("avi.ui.picker")
local render = require("avi.ui.render")
local sidebar = require("avi.ui.sidebar")
local tmux = require("avi.tmux")
local util = require("avi.util")

local function launch_directory()
  return vim.env.AVI_WORKSPACE or vim.fn.getcwd()
end
local dashboard, home, sidebar_window, main
local terminals, dev_logs = {}, {}
local previous = {}
local focused = true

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

local function last_session_path()
  return util.state_dir() .. "/last-session"
end

local function focus_sidebar()
  if valid(sidebar_window) then
    vim.cmd.stopinsert()
    vim.api.nvim_set_current_win(sidebar_window)
    sidebar.draw()
  end
end

local function show_home()
  sidebar.selected = nil
  chat.close()
  if valid(main) then
    vim.api.nvim_win_set_buf(main, home)
    vim.wo[main].winbar = "  avi"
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

-- Sessions ------------------------------------------------------------------------

function M.open(id)
  local session = id and client.state.sessions[id]
  if not session then return focus_sidebar() end
  sidebar.selected = id
  util.write_file(last_session_path(), id)
  client.call("open", { workspace = session.workspace, session = id })
  if session.kind == "terminal" then
    attach(session)
  else
    chat.open(id, main)
  end
  client.poll()
  sidebar.draw(id)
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
  if row.session then return M.open(row.session) end
  if row.workspace then return open_workspace(row.workspace) end
  if row.repository then return M.new_session(row.repository) end
end

-- Open a draft: the session and its worktree are created by the first prompt.
function M.new_session(directory)
  directory = directory or current_repository()
  if vim.fn.isdirectory(directory) ~= 1 then return report("Directory does not exist: " .. directory) end
  local repository = git.repository(directory) and git.main_repository(directory) or nil
  local settings = config.load(repository or directory)
  sidebar.selected = nil
  sidebar.draw()
  chat.open_draft({
    directory = directory, repository = repository, provider = settings.provider, model = settings.model or "",
    effort = settings.effort or "", permission = settings.permission, mode = "code",
    worktree = repository ~= nil and settings.worktree ~= false, base = settings.base,
    name = "New session",
  }, main)
end

local function start_draft(draft, message)
  local result, err = client.call("start", {
    directory = draft.directory, text = message.text, parts = message.parts, labels = message.labels,
    provider = draft.provider, model = draft.model, effort = draft.effort, mode = draft.mode,
    permission = draft.permission, worktree = draft.worktree, base = draft.base,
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
  changes.open(workspace.id, main)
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

-- Toggle Spotlight for the current workspace.
local function spotlight()
  local workspace = current_workspace()
  if not workspace then return vim.notify("Select a workspace first.") end
  local record = (client.state.spotlights or {})[workspace.repository or ""]
  if record and record.workspace == workspace.id and record.paused then
    vim.notify("Spotlight was paused: " .. tostring(record.error) .. " Starting again.")
  end
  local result = call("spotlight", { workspace = workspace.id })
  if not result then return end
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
  picker.confirm(verb .. " " .. name .. explain, function()
    local result, err, details = client.call(method, { workspace = workspace.id })
    if result == nil and details and details.dirty then
      return picker.confirm("The worktree has uncommitted changes. Discard them?", function()
        finished(call(method, { workspace = workspace.id, force = true }))
      end)
    end
    report(result == nil and err or nil)
    finished(result)
  end)
end

-- From the sidebar the row under the cursor is renamed; anywhere else the open
-- session. A session alone in its workspace shares its name with it.
local function rename()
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

local help_lines = {
  "Sidebar",
  "  j k        move                    Enter   open",
  "  n          new session             a       add a chat or terminal to the workspace",
  "  d          changes (diff, commit)  p       pull request",
  "  s          dev server log          o       open the preview URL",
  "  S          spotlight: show the workspace's commits in your main checkout",
  "  A          archive                 D       delete",
  "  R          rename                  u       toggle unread",
  "  r          retry setup / refresh   x       close a session",
  "  f          find a file             /       find text",
  "  za         show archived           q       quit (work keeps running)",
  "",
  "Composer",
  "  Enter      send (queues while the agent works); Ctrl-S sends from Insert mode",
  "  Space Enter  send now, steering the running turn",
  "  Shift-Tab    cycle code → plan → ask",
  "  Space m      agent, model, effort",
  "  /model /effort   the same, typed: /model opus, /effort high (alone: choose from a list)",
  "  Space P      permissions: ask first → auto-edit → full auto",
  "  Space a      answer an approval, question or plan    Space i  interrupt",
  "  Space q      queued messages       Space h  earlier prompts",
  "  Space f      attach a file         Space F  detach      Space p  paste files or images",
  "  Space @      mention a file (Ctrl-G f in Insert mode)",
  "  Space r      rename the session",
  "  Space d      changes               Space s  sidebar",
  "",
  "Transcript",
  "  Enter      expand a tool call, or answer the pending request",
  "  ]] [[      next / previous prompt  gy   copy the message",
  "  gq         (visual) quote into the composer",
  "  gF         fork a new workspace from this message",
  "  gd  gs     changes, dev server     ga   answer   gI  interrupt",
  "",
  "Everywhere",
  "  Ctrl-P     commands and sessions   Ctrl-]  sidebar   Ctrl-Z  suspend",
  "  Ctrl-F     look around: find a file, Tab switches to text search",
}

local function help()
  local buffer = vim.api.nvim_create_buf(false, true)
  vim.bo[buffer].bufhidden = "wipe"
  vim.api.nvim_buf_set_lines(buffer, 0, -1, false, help_lines)
  vim.bo[buffer].modifiable = false
  local width, height = math.min(92, vim.o.columns - 4), math.min(#help_lines, vim.o.lines - 6)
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
  vim.cmd.qall({ bang = true })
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
    { "Spotlight: show this workspace in the main checkout (toggle)", spotlight },
    { "Find a file in this workspace", function() M.explore("files") end },
    { "Find text in this workspace", function() M.explore("text") end },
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
  local sessions = {}
  for _, session in pairs(client.state.sessions) do
    local workspace = client.state.workspaces[session.workspace]
    if workspace and not workspace.archived_at then sessions[#sessions + 1] = session end
  end
  table.sort(sessions, function(a, b) return (a.last_message_at or a.created_at) > (b.last_message_at or b.created_at) end)
  for _, session in ipairs(sessions) do
    local status = sidebar.session_status(session)
    local note = status == "needs_input" and "  (needs input)" or status == "active" and "  (working)" or ""
    items[#items + 1] = { "→ " .. (session.name or session.id) .. note, function() M.open(session.id) end }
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
    mode = mode, on_open = M.edit,
  })
end

-- Edit a workspace file in the main window. Ctrl-] returns to the sidebar.
function M.edit(path, line)
  if not valid(main) then return end
  vim.api.nvim_set_current_win(main)
  vim.cmd.edit(vim.fn.fnameescape(path))
  pcall(vim.api.nvim_win_set_cursor, main, { line or 1, 0 })
  vim.wo[main].winbar = "  " .. vim.fn.fnamemodify(path, ":~"):gsub("%%", "%%%%") .. "  ·  Ctrl-] sidebar"
  vim.wo[main].number = true
end

-- State changes -----------------------------------------------------------------

local function os_notify(title, text)
  if focused or vim.fn.has("mac") ~= 1 or #vim.api.nvim_list_uis() == 0 then return end
  local script = "display notification " .. vim.json.encode(text) .. " with title " .. vim.json.encode(title)
  pcall(vim.system, { "osascript", "-e", script }, {}, function() end)
end

local function on_state()
  local viewing = chat.active() and chat.active().id
  for id, session in pairs(client.state.sessions) do
    local before = previous[id]
    local requests = #(session.requests or {})
    if before and session.kind == "chat" then
      local message
      if requests > 0 and before.requests == 0 then
        local kind = session.requests[1].kind
        message = (kind == "plan" and "has a plan to review" or kind == "question" and "has a question" or "needs approval")
      elseif before.agent == "active" and session.agent == "done" then
        message = "finished"
      elseif before.agent == "active" and session.agent == "failed" then
        message = "failed"
      end
      local workspace = client.state.workspaces[session.workspace]
      if message and (id ~= viewing or not focused)
          and config.load(workspace and (workspace.repository or workspace.dir)).notify then
        vim.notify((session.name or id) .. " " .. message)
        os_notify("avi", (session.name or id) .. " " .. message)
      end
    end
    previous[id] = { agent = session.agent, requests = requests }
    -- Reading happens in the conversation; from the sidebar `u` can mark it unread.
    if id == viewing and session.unread and focused and vim.api.nvim_get_current_win() ~= sidebar_window then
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

  main = vim.api.nvim_get_current_win()
  vim.bo[home].modifiable = true
  vim.api.nvim_buf_set_lines(home, 0, -1, false, {
    "", "  avi", "",
    "  n        Start a new session: describe the task and press Enter.",
    "           avi creates a git worktree, installs dependencies, starts the",
    "           dev server and runs the agent, all in the background.",
    "  Enter    Open the selected session",
    "  ?        Keys",
    "  Ctrl-P   Commands",
  })
  vim.bo[home].modifiable = false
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
    focus_sidebar = focus_sidebar, changes = M.changes, dev = M.dev, open = M.open, new_tab = M.new_tab,
    start_draft = start_draft, choose_base = choose_base, session_gone = show_home, palette = palette, rename = rename,
    explore = function() M.explore("files") end,
  })
  changes.setup({
    prompt = prompt_agent, back = chat.restore, focus_sidebar = focus_sidebar, edit = M.edit, quote = chat.quote,
  })

  local commands = {
    AviSessions = focus_sidebar, AviNew = function() M.new_session() end, AviAdd = function() M.new_tab() end,
    AviChanges = M.changes, AviDev = M.dev, AviPreview = function() M.preview() end, AviCommands = palette,
    AviHelp = help, AviFiles = function() M.explore("files") end, AviGrep = function() M.explore("text") end,
    AviStopDev = function()
      local workspace = current_workspace()
      if workspace then call("dev", { workspace = workspace.id, action = "stop" }) end
    end,
  }
  for name, action in pairs(commands) do vim.api.nvim_create_user_command(name, action, {}) end
  vim.keymap.set("n", "<C-p>", palette)
  vim.keymap.set("n", "<C-f>", function() M.explore("files") end)
  vim.keymap.set("n", "<C-]>", focus_sidebar)
  vim.keymap.set({ "n", "i" }, "<C-z>", "<Cmd>suspend<CR>")

  local function map(key, action)
    vim.keymap.set("n", key, action, { buffer = dashboard, nowait = true })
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
  map("d", M.changes)
  map("s", M.dev)
  map("gs", M.dev)
  map("o", function() M.preview() end)
  map("S", spotlight)
  map("f", function() M.explore("files") end)
  map("/", function() M.explore("text") end)
  map("p", function()
    local workspace = current_workspace()
    if workspace then changes.pull_request(workspace.id) end
  end)
  map("A", function() archive() end)
  map("D", function() archive(true) end)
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
  for _, key in ipairs({ "n", "gn" }) do
    vim.keymap.set("n", key, function() M.new_session() end, { buffer = home, nowait = true })
  end
  vim.keymap.set("n", "?", help, { buffer = home })
  vim.keymap.set("n", "q", quit, { buffer = home })

  vim.api.nvim_create_autocmd("FocusGained", { callback = function()
    focused = true
    on_state()
  end })
  vim.api.nvim_create_autocmd("FocusLost", { callback = function() focused = false end })
  vim.api.nvim_create_autocmd("VimResized", { callback = function() sidebar.draw() end })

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
  spinner:start(120, 120, vim.schedule_wrap(function() pcall(sidebar.tick) end))
  M._spinner = spinner

  local last = util.read_file(last_session_path())
  last = last and vim.trim(last)
  vim.schedule(function()
    local session = last and client.state.sessions[last]
    local workspace = session and client.state.workspaces[session.workspace]
    if session and workspace and not workspace.archived_at and not sidebar.selected then
      M.open(last)
    else
      focus_sidebar()
    end
  end)
end

M._on_state = on_state
M._palette = palette

return M
