-- The session list: Dot, each agent's chats and Code Review, pinned sessions,
-- then projects, their workspaces, and each workspace's sessions, with live
-- status, git, dev server and pull request details.
local agents = require("avi.agents")
local client = require("avi.client")
local dot_chat = require("avi.ui.dot")
local floats = require("avi.floats")
local motion = require("avi.ui.motion")
local remote = require("avi.remote")
local M = {}

local namespace = vim.api.nvim_create_namespace("avi-sidebar")
local number_namespace = vim.api.nvim_create_namespace("avi-sidebar-numbers")
local rows = {}
local bars = {} -- row -> true where the open session's bar is
local usual_cursor -- 'guicursor' while the cursor is hidden
local edges = {} -- row -> width of the time or project at its right edge
local numbers_shown = false
local before = {} -- workspace id -> { status, dev } when last drawn
M.show_archived = false
M.selected = nil -- session id shown in the main pane
local selected_agent
local expanded = {}

local ranks = { needs_input = 1, failed = 2, active = 3, preparing = 3, review = 4, done = 5, stopped = 5, idle = 5, merged = 6, archived = 7 }
local looks = {
  needs_input = { "?", "AviWarn" }, failed = { "✗", "AviError" }, active = { nil, "AviInfo" },
  preparing = { nil, "AviInfo" }, review = { "◆", "AviAccent" }, merged = { "◆", "AviOk" },
  done = { "✓", "AviOk" }, stopped = { "■", "AviDim" }, idle = { "○", "AviDim" }, archived = { "▫", "AviDim" },
}

M.agent_names = { codex = "ChatGPT", claude = "Claude", gemini = "Gemini" }

-- A status's mark and its colour.
function M.icon(status)
  local look = looks[status] or looks.idle
  return look[1] or (motion.enabled and motion.frame(motion.spinner, 120) or "◌"), look[2]
end

-- Where work can end up; the workspace's row glows in this colour when it does.
local outcomes = { needs_input = "AviWarn", failed = "AviError", done = "AviOk", review = "AviOk" }

-- Work ends, and dev servers come up, while you look elsewhere, and the row may
-- move when it does: make it glow for a moment.
local function notice(workspace, status)
  local last = before[workspace.id]
  local dev = workspace.dev and workspace.dev.status
  before[workspace.id] = { status = status, dev = dev }
  if not last then return end
  if (last.status == "active" or last.status == "preparing") and outcomes[status] then
    motion.flash(workspace.id, outcomes[status])
  end
  if last.dev == "starting" and dev == "running" then motion.flash("dev:" .. workspace.id, "AviOk") end
end

local function session_status(session)
  if session.kind == "terminal" then return "idle" end
  if session.requests and #session.requests > 0 then return "needs_input" end
  if session.agent == "active" then return "active" end
  if session.agent == "failed" then return "failed" end
  if session.agent == "stopped" then return "stopped" end
  if session.agent == "done" then return "done" end
  return "idle"
end
M.session_status = session_status

-- Overall state of a workspace: archived > merged > needs input > failed >
-- active > preparing > in review > the most recent session's own state.
function M.workspace_status(workspace, sessions)
  if workspace.archived_at then return "archived" end
  if workspace.pr and workspace.pr.state == "merged" then return "merged" end
  local found = {}
  for _, session in ipairs(sessions) do found[session_status(session)] = true end
  if found.needs_input then return "needs_input" end
  if workspace.status == "failed" or found.failed then return "failed" end
  if found.active then return "active" end
  if workspace.status == "preparing" or (workspace.setup and workspace.setup.status == "running") then return "preparing" end
  if workspace.pr then return "review" end
  if found.done then return "done" end
  if found.stopped then return "stopped" end
  return "idle"
end

local function has_unread(sessions)
  return vim.iter(sessions):any(function(session) return session.unread == true end)
end

local function sorted_projects()
  local order = vim.tbl_values(client.state.projects)
  table.sort(order, function(a, b)
    if a.name:lower() ~= b.name:lower() then return a.name:lower() < b.name:lower() end
    return a.id < b.id
  end)
  return order
end

-- What the list would show with "?", "✗" or "●", for where it cannot be seen:
-- { name, count } for each agent with chats, and then each project with workspaces,
-- that need the user.
function M.attention()
  local list, counts = {}, {}
  for _, name in ipairs({ "codex", "claude", "gemini" }) do
    -- As in chats_status, a failure that was seen does not count.
    local waiting = vim.tbl_filter(function(session)
      return session.unread == true or session_status(session) == "needs_input"
    end, client.chats(name))
    if #waiting > 0 then list[#list + 1] = { name = M.agent_names[name], count = #waiting } end
  end
  for _, workspace in pairs(client.state.workspaces) do
    -- Without a project it is a chat, or on the cloud machine of a deleted project.
    if workspace.project and not workspace.archived_at then
      local sessions = client.sessions_of(workspace.id)
      local status = M.workspace_status(workspace, sessions)
      if status == "needs_input" or status == "failed" or has_unread(sessions) then
        counts[workspace.project] = (counts[workspace.project] or 0) + 1
      end
    end
  end
  for _, project in ipairs(sorted_projects()) do
    if counts[project.id] then list[#list + 1] = { name = project.name, count = counts[project.id] } end
  end
  return list
end

local function ago(time)
  if not time then return "" end
  local seconds = math.max(0, os.time() - time)
  if seconds < 60 then return "now" end
  if seconds < 3600 then return math.floor(seconds / 60) .. "m" end
  if seconds < 86400 then return math.floor(seconds / 3600) .. "h" end
  return math.floor(seconds / 86400) .. "d"
end

M.ago = ago

local function recency(workspace, sessions)
  local latest = workspace.created_at or 0
  for _, session in ipairs(sessions) do
    latest = math.max(latest, session.last_message_at or 0, session.last_user_message_at or 0)
  end
  return latest
end

local function truncate(text, width)
  if vim.fn.strdisplaywidth(text) <= width then return text end
  return vim.fn.strcharpart(text, 0, math.max(1, width - 1)) .. "…"
end

M.truncate = truncate

-- What needs you most among an agent's chats. Old failures that were already
-- seen do not count, or one would mark the row for good.
local function chats_status(sessions)
  local status = "idle"
  for _, session in ipairs(sessions) do
    local own = session_status(session)
    if (own == "needs_input" or own == "active" or own == "failed" and session.unread)
        and ranks[own] < ranks[status] then
      status = own
    end
  end
  return status
end

local function detail_segments(workspace)
  local segments = {}
  local function add(text, group) segments[#segments + 1] = { text, group or "AviDim" } end
  if workspace.status == "preparing" then
    add(workspace.setup and workspace.setup.status == "running" and "running setup…" or "preparing worktree…", "AviInfo")
    return segments
  elseif workspace.status == "failed" then
    add("worktree failed · r retry", "AviError")
    return segments
  end
  if workspace.setup and workspace.setup.status == "running" then add("setup…", "AviInfo") end
  if workspace.setup and workspace.setup.status == "failed" then add("setup failed", "AviError") end
  local git = workspace.git
  -- A managed branch is avi/<slug>-<title>; the title is already on the line above.
  if workspace.managed then add(workspace.slug) elseif workspace.branch then add(workspace.branch) end
  if git and (git.files or 0) > 0 then
    add("+" .. git.added, "AviAdd")
    add("−" .. git.deleted, "AviDel")
  end
  if git and git.unpushed and git.unpushed > 0 then add("↑" .. git.unpushed) end
  local dev = workspace.dev
  if dev then
    if dev.status == "running" then
      add(dev.port and dev.url and ("▶ :" .. dev.port) or "▶ dev", "AviOk")
      segments[#segments][3] = motion.glow("dev:" .. workspace.id)
    elseif dev.status == "starting" then
      add("◌ dev", "AviInfo")
    elseif dev.status == "failed" then
      add("✗ dev", "AviError")
    end
  end
  local spotlighted = workspace.repository and (client.state.spotlights or {})[workspace.repository]
  if spotlighted and spotlighted.workspace == workspace.id then
    add(spotlighted.paused and "◉ paused" or "◉ spotlight", spotlighted.paused and "AviWarn" or "AviAccent")
  end
  local pr = workspace.pr
  if pr then
    local checks = pr.checks == "passing" and "✓" or pr.checks == "failing" and "✗" or pr.checks == "pending" and "…" or ""
    local group = pr.checks == "failing" and "AviError" or pr.state == "merged" and "AviOk" or "AviAccent"
    add("#" .. tostring(pr.number) .. checks .. (pr.review == "approved" and " approved" or ""), group)
  end
  if workspace.pr_error then add("gh sign-in", "AviWarn") end
  return segments
end

-- What runs in a project's floating terminals: { text, highlight } for each.
-- To fit `room`, commands are cut, the longest first, and at last left out.
local function terminal_segments(running, room)
  local widest = 0
  for _, entry in ipairs(running) do widest = math.max(widest, vim.fn.strdisplaywidth(entry.command)) end
  for limit = math.min(widest, room), 2, -1 do
    local segments, total = {}, 0
    for index, entry in ipairs(running) do
      local text = (index > 1 and "  " or "") .. "▶ " .. entry.number .. " " .. truncate(entry.command, limit)
      segments[index] = { text, floats.highlight(entry.number) }
      total = total + vim.fn.strdisplaywidth(text)
    end
    if total <= room then return segments end
  end
  local segments = {}
  for index, entry in ipairs(running) do
    segments[index] = { (index > 1 and " " or "▶ ") .. entry.number, floats.highlight(entry.number) }
  end
  return segments
end

-- The block cursor would cover a piece of the open session's bar. Hide it on
-- those rows, where the line's background shows the cursor well enough. With
-- an empty 'guicursor' Neovim would not bring it back, so leave it then.
local function update_cursor()
  local hide = vim.api.nvim_get_current_win() == M.window and bars[vim.api.nvim_win_get_cursor(M.window)[1]]
  if hide and not usual_cursor and vim.o.guicursor ~= "" then
    usual_cursor = vim.o.guicursor
    vim.o.guicursor = usual_cursor .. ",n-v:block-AviNoCursor"
  elseif usual_cursor and not hide then
    vim.o.guicursor, usual_cursor = usual_cursor, nil
  end
end

function M.setup(buffer, window)
  M.buffer, M.window = buffer, window
  local group = vim.api.nvim_create_augroup("avi-sidebar-cursor", {})
  vim.api.nvim_create_autocmd("CursorMoved", { group = group, buffer = buffer, callback = update_cursor })
  vim.api.nvim_create_autocmd("WinEnter", { group = group, callback = update_cursor })
end

local function width()
  return vim.api.nvim_win_is_valid(M.window) and vim.api.nvim_win_get_width(M.window) or 36
end

function M.current()
  if not vim.api.nvim_win_is_valid(M.window) then return nil end
  return rows[vim.api.nvim_win_get_cursor(M.window)[1]]
end

function M.rows()
  return rows
end

local function same(a, b)
  return a and b and a.workspace == b.workspace and a.session == b.session and a.project == b.project
    and a.agent == b.agent and a.directory == b.directory and a.pinned == b.pinned
    and a.chats == b.chats and a.reviews == b.reviews
end

-- The rows of the first nine sessions and agents on screen: the one at index 3
-- is number 3. A session listed twice, or on two lines, counts once.
function M.numbered()
  local found, seen = {}, {}
  for row = vim.fn.line("w0", M.window), vim.fn.line("w$", M.window) do
    local entry = rows[row]
    if entry and entry.session and not entry.directory then
      local key = entry.session .. "/" .. (entry.agent or "")
      if not seen[key] then found[#found + 1] = row end
      seen[key] = true
      if #found == 9 then break end
    end
  end
  return found
end

local function draw_numbers()
  if not vim.api.nvim_buf_is_valid(M.buffer) then return end
  vim.api.nvim_buf_clear_namespace(M.buffer, number_namespace, 0, -1)
  if not numbers_shown or not vim.api.nvim_win_is_valid(M.window) then return end
  for number, row in ipairs(M.numbered()) do
    -- Cover what is at the right edge, and the space before it.
    local text = string.rep(" ", math.max(1, edges[row] or 0)) .. number
    vim.api.nvim_buf_set_extmark(M.buffer, number_namespace, row - 1, 0, {
      virt_text = { { text, "AviAccent" } }, virt_text_win_col = width() - 1 - #text, hl_mode = "combine",
    })
  end
end

-- Show or hide the numbers that jump to sessions.
function M.show_numbers(on)
  numbers_shown = on
  draw_numbers()
end

-- The list scrolled, so other sessions are on screen.
function M.on_scroll()
  if numbers_shown then draw_numbers() end
end

function M.select_agent(id)
  selected_agent = id
  if id then expanded[M.selected] = true end
  M.draw(M.selected)
end

function M.toggle_agents(row)
  expanded[row.session] = not row.open
  M.draw()
end

-- Pinned sessions of every project, in the order they were pinned.
local function pinned_sessions()
  local list = {}
  for _, session in pairs(client.state.sessions) do
    local workspace = client.state.workspaces[session.workspace]
    if session.pinned_at and workspace and (M.show_archived or not workspace.archived_at) then list[#list + 1] = session end
  end
  table.sort(list, function(a, b)
    if a.pinned_at ~= b.pinned_at then return a.pinned_at < b.pinned_at end
    return a.id < b.id
  end)
  return list
end

-- Redraw; `prefer` is a session, workspace or project id to put the cursor on.
function M.draw(prefer)
  if not M.buffer or not vim.api.nvim_buf_is_valid(M.buffer) then return end
  local state = client.state
  local previous_view = vim.api.nvim_win_is_valid(M.window) and vim.api.nvim_win_call(M.window, vim.fn.winsaveview)
  local previous_row = previous_view and previous_view.lnum
  local previous = rows[previous_row]
  local was_drawn = next(rows) ~= nil
  -- A session opened from the pinned list keeps the cursor there.
  if previous and previous.pinned and previous.session == prefer and not selected_agent then prefer = nil end
  -- Every project is listed, with or without workspaces.
  local groups, order = {}, sorted_projects()
  for _, project in ipairs(order) do groups[project.id] = {} end
  for _, workspace in pairs(state.workspaces) do
    if groups[workspace.project] and (M.show_archived or not workspace.archived_at) then
      local sessions = client.sessions_of(workspace.id)
      table.insert(groups[workspace.project], {
        workspace = workspace, sessions = sessions, status = M.workspace_status(workspace, sessions),
        recency = recency(workspace, sessions),
      })
      notice(workspace, groups[workspace.project][#groups[workspace.project]].status)
    end
  end
  local lines, marks = {}, {}
  rows, edges = {}, {}
  local cursor_row, selected_row, selected_pin
  local glowing = {} -- row -> highlight
  local names = {} -- row -> where the name on it starts and ends
  local columns = width()
  local function mark(line, col_start, col_end, group)
    marks[#marks + 1] = { line, col_start, col_end, group }
  end
  local icon_for = M.icon
  local function agent_rows(session, indent)
    local list = session.delegates
    if not list or #list == 0 then return end
    local open = expanded[session.id] == true
    local owner = rows[#lines]
    local title = indent .. (open and "▾ " or "▸ ") .. agents.summary(list, columns - #indent - 3)
    lines[#lines + 1] = truncate(title, columns - 1)
    mark(#lines, #indent, -1, "AviAccent")
    rows[#lines] = vim.tbl_extend("force", owner, { directory = true, open = open })
    if not open then return end
    local statuses = { running = "active", error = "failed" }
    local stems = { [0] = indent .. "  " }
    for _, agent in ipairs(list) do
      local icon, group = icon_for(statuses[agent.status] or agent.status)
      local stem = stems[agent.depth]
      local prefix = stem .. (agent.last and "└ " or "├ ")
      stems[agent.depth + 1] = stem .. (agent.last and "  " or "│ ")
      lines[#lines + 1] = truncate(prefix .. icon .. " " .. agent.label, columns - 1)
      rows[#lines] = vim.tbl_extend("force", owner, { agent = agent.id })
      mark(#lines, 0, #prefix, "AviDim")
      mark(#lines, #prefix, #prefix + #icon, group)
      names[#lines] = { #prefix + #icon + 1, #lines[#lines] }
      if session.id == M.selected and agent.id == selected_agent then
        selected_row = #lines
        if prefer == session.id then cursor_row = #lines end
      end
    end
  end
  -- The cloud after the name of what runs on a cloud machine.
  local function mark_cloud(row, start, place, colour)
    if place ~= "" then mark(row, start, start + #place, colour) end
  end
  -- One line: a mark, the name, whether it is in the cloud, whether something
  -- is unread, and the time at the right edge. Returns its row.
  local function titled_row(icon, group, name, unread, time, workspace)
    local place, colour = remote.mark(workspace or {})
    local dot = place .. (unread and " ●" or "")
    local name_width = columns - 4 - vim.fn.strdisplaywidth(time) - vim.fn.strdisplaywidth(dot) - 2
    name = truncate(name, math.max(6, name_width))
    local text = " " .. icon .. " " .. name .. dot
    local padding = math.max(1, columns - 1 - vim.fn.strdisplaywidth(text) - vim.fn.strdisplaywidth(time))
    lines[#lines + 1] = text .. string.rep(" ", padding) .. time
    local row = #lines
    mark(row, 1, 1 + #icon, group)
    names[row] = { 2 + #icon, 2 + #icon + #name }
    if unread then
      mark(row, 2 + #icon, 2 + #icon + #name, "AviBold")
      mark(row, 2 + #icon + #name, 2 + #icon + #name + #dot, "AviUnread")
    end
    mark_cloud(row, 2 + #icon + #name, place, colour)
    mark(row, #text, -1, "AviDim")
    edges[row] = vim.fn.strdisplaywidth(time)
    return row
  end
  local open_session = state.sessions[M.selected or ""]
  local open_chat = open_session and (state.workspaces[open_session.workspace] or {}).chat and open_session.provider
  for _, name in ipairs({ "dot", "codex", "claude", "gemini" }) do
    local row
    if name == "dot" then
      row = titled_row("◇", "AviAccent", dot_chat.name, false, "")
    else
      local sessions = client.chats(name)
      local unread = false
      for _, session in ipairs(sessions) do unread = unread or session.unread == true end
      local icon, group = icon_for(chats_status(sessions))
      row = titled_row(icon, group, M.agent_names[name], unread, sessions[1] and ago(client.latest(sessions[1])) or "")
    end
    rows[row] = { chats = name }
    if name == M.selected or name == open_chat then
      selected_row = row
      if prefer and prefer == M.selected then cursor_row = row end
    end
  end
  rows[titled_row("◆", "AviAccent", "Code Review", false, "")] = { reviews = true }
  local pins = pinned_sessions()
  if #pins > 0 then
    vim.list_extend(lines, { "", "Pinned" })
    mark(#lines, 0, -1, "AviTitle")
  end
  for _, session in ipairs(pins) do
    local workspace = state.workspaces[session.workspace]
    local project = state.projects[workspace.project or ""] or {} -- a chat has none
    local icon, group = icon_for(workspace.archived_at and "archived" or session_status(session))
    if session.kind == "terminal" then icon, group = "$", "AviDim" end
    local cloud, colour = remote.mark(session)
    local dot = cloud .. (session.unread and " ●" or "")
    local place = truncate(project.name or M.agent_names[session.provider], math.floor(columns / 3))
    local taken = 5 + vim.fn.strdisplaywidth(dot) + vim.fn.strdisplaywidth(place)
    local text = " " .. icon .. " " .. truncate(session.name or session.id, math.max(6, columns - taken)) .. dot
    local padding = math.max(1, columns - 1 - vim.fn.strdisplaywidth(text) - vim.fn.strdisplaywidth(place))
    lines[#lines + 1] = text .. string.rep(" ", padding) .. place
    rows[#lines] = {
      workspace = workspace.id, session = session.id, repository = project.dir, project = project.id, pinned = true,
    }
    mark(#lines, 1, 1 + #icon, group)
    names[#lines] = { 2 + #icon, #text - #dot }
    if session.unread then
      mark(#lines, 2 + #icon, #text - #dot, "AviBold")
      mark(#lines, #text - #dot, #text, "AviUnread")
    end
    mark_cloud(#lines, #text - #dot, cloud, colour)
    mark(#lines, #text, -1, "AviDim")
    edges[#lines] = vim.fn.strdisplaywidth(place)
    if session.id == M.selected then selected_pin = #lines end
  end
  for _, project in ipairs(order) do
    local key = project.dir
    if #lines > 0 then lines[#lines + 1] = "" end
    lines[#lines + 1] = truncate(project.name .. "  " .. vim.fn.fnamemodify(key, ":~"), columns - 1)
    mark(#lines, 0, #project.name, "AviTitle")
    mark(#lines, #project.name, -1, "AviDim")
    rows[#lines] = { project = project.id, repository = key }
    if prefer == project.id then cursor_row = #lines end
    local running = client.terminals[project.id]
    if running then
      local text, spans = "   ", {}
      for index, segment in ipairs(terminal_segments(running, columns - 4)) do
        spans[index] = { #text, #text + #segment[1], segment[2] }
        text = text .. segment[1]
      end
      lines[#lines + 1] = text
      rows[#lines] = rows[#lines - 1]
      for _, span in ipairs(spans) do mark(#lines, span[1], span[2], span[3]) end
    end
    local entries = groups[project.id]
    table.sort(entries, function(a, b)
      if ranks[a.status] ~= ranks[b.status] then return ranks[a.status] < ranks[b.status] end
      if a.recency ~= b.recency then return a.recency > b.recency end
      return a.workspace.id < b.workspace.id
    end)
    for _, entry in ipairs(entries) do
      local workspace, sessions = entry.workspace, entry.sessions
      local unread = has_unread(sessions)
      local icon, group = icon_for(entry.status)
      local time = ago(entry.recency)
      local row = titled_row(icon, group, workspace.name or workspace.id, unread, time, workspace)
      local first = sessions[1]
      rows[row] = {
        workspace = workspace.id, session = #sessions == 1 and first.id or nil, repository = key, project = project.id,
      }
      local glow = motion.glow(workspace.id)
      glowing[row] = glow
      local is_selected = false
      for _, session in ipairs(sessions) do is_selected = is_selected or session.id == M.selected end
      if is_selected and #sessions == 1 then selected_row = row end
      if prefer and (prefer == workspace.id or (#sessions == 1 and first.id == prefer)) then cursor_row = row end

      local segments = detail_segments(workspace)
      if #segments > 0 then
        local detail, spans = "   ", {}
        for index, segment in ipairs(segments) do
          local piece = segment[1]
          if index == 1 then piece = truncate(piece, math.max(8, columns - 18)) end
          if vim.fn.strdisplaywidth(detail .. piece) > columns - 1 then break end
          spans[#spans + 1] = { #detail, #detail + #piece, segment[2] }
          if segment[3] then spans[#spans + 1] = { #detail, #detail + #piece, segment[3] } end
          detail = detail .. piece .. " "
        end
        lines[#lines + 1] = detail
        rows[#lines] = rows[row]
        glowing[#lines] = glow
        for _, span in ipairs(spans) do mark(#lines, span[1], span[2], span[3]) end
      end
      if #sessions > 1 then
        for _, session in ipairs(sessions) do
          local status = session_status(session)
          local session_icon, session_group = icon_for(status)
          if session.kind == "terminal" then session_icon, session_group = "$", "AviDim" end
          local cloud, colour = remote.mark(session)
          local session_dot = cloud .. (session.unread and " ●" or "")
          local label = "   └ " .. session_icon .. " " .. truncate(session.name or session.id, math.max(6, columns - 10 - vim.fn.strdisplaywidth(cloud))) .. session_dot
          lines[#lines + 1] = label
          rows[#lines] = { workspace = workspace.id, session = session.id, repository = key, project = project.id }
          local offset = #"   └ "
          mark(#lines, offset, offset + #session_icon, session_group)
          names[#lines] = { offset + #session_icon + 1, #label - #session_dot }
          if session.unread then mark(#lines, #label - #session_dot, #label, "AviUnread") end
          mark_cloud(#lines, #label - #session_dot, cloud, colour)
          if session.id == M.selected then selected_row = #lines end
          if prefer == session.id then cursor_row = #lines end
          agent_rows(session, "     ")
        end
      elseif first then
        agent_rows(first, "   ")
      end
    end
  end
  if #order == 0 then
    for _, line in ipairs({ "", "  No sessions yet", "", "  n   New session", "  N   New project", "  ?   Help" }) do
      lines[#lines + 1] = line
      mark(#lines, 0, -1, "AviDim")
    end
  end
  -- What is open has a bar down its left edge and its name in the same colour.
  bars = {}
  for _, row in pairs({ selected_row or false, selected_pin or false }) do
    if row then
      mark(row, names[row][1], names[row][2], "AviOpen")
      bars[row] = true
      if rows[row + 1] == rows[row] then bars[row + 1] = true end -- the details under it
    end
  end
  vim.bo[M.buffer].modifiable = true
  vim.api.nvim_buf_set_lines(M.buffer, 0, -1, false, lines)
  vim.bo[M.buffer].modifiable = false
  vim.api.nvim_buf_clear_namespace(M.buffer, namespace, 0, -1)
  for _, entry in ipairs(marks) do
    local text = lines[entry[1]] or ""
    pcall(vim.api.nvim_buf_set_extmark, M.buffer, namespace, entry[1] - 1, math.min(entry[2], #text), {
      end_col = entry[3] >= 0 and math.min(entry[3], #text) or #text, hl_group = entry[4],
    })
  end
  for row in pairs(bars) do
    pcall(vim.api.nvim_buf_set_extmark, M.buffer, namespace, row - 1, 0, {
      virt_text = { { "▌", "AviOpen" } }, virt_text_pos = "overlay", hl_mode = "combine",
    })
  end
  for row, group in pairs(glowing) do
    pcall(vim.api.nvim_buf_set_extmark, M.buffer, namespace, row - 1, 0, { line_hl_group = group, priority = 5000 })
  end
  if not vim.api.nvim_win_is_valid(M.window) then return end
  local target = cursor_row
  if not target and was_drawn and previous_row and previous_row <= #lines
      and (same(rows[previous_row], previous) or (not rows[previous_row] and not previous)) then
    target = previous_row
  elseif not target and previous then
    for row = 1, #lines do
      if same(rows[row], previous) then
        target = row
        break
      end
      -- Without its pin, the session is still under its workspace.
      if previous.pinned and rows[row] and rows[row].session == previous.session then target = target or row end
    end
  end
  if not target then
    target = selected_row
    for row = 1, #lines do
      if target then break end
      if rows[row] and rows[row].workspace then target = row end
    end
  end
  if target and target == previous_row and not cursor_row then
    vim.api.nvim_win_call(M.window, function() vim.fn.winrestview(previous_view) end)
  elseif target then
    vim.api.nvim_win_set_cursor(M.window, { target, 0 })
  end
  update_cursor()
  draw_numbers()
end

-- Move the cursor to the next or previous project heading, workspace or session.
function M.move(direction, count)
  local row = vim.api.nvim_win_get_cursor(M.window)[1]
  local total = vim.api.nvim_buf_line_count(M.buffer)
  for _ = 1, count or 1 do
    local candidate = row + direction
    while candidate >= 1 and candidate <= total do
      local target = rows[candidate]
      if target and not same(target, rows[row]) then
        -- Land on the first line of a two-line entry.
        while candidate > 1 and same(rows[candidate - 1], target) do candidate = candidate - 1 end
        row = candidate
        break
      end
      candidate = candidate + direction
    end
  end
  vim.api.nvim_win_set_cursor(M.window, { row, 0 })
end

function M.any_active()
  for _, workspace in pairs(client.state.workspaces) do
    if not workspace.archived_at then
      local status = M.workspace_status(workspace, client.sessions_of(workspace.id))
      if status == "active" or status == "preparing" then return true end
    end
  end
  return false
end

function M.tick()
  if motion.enabled and (motion.glowing() or M.any_active()) then M.draw() end
end

return M
