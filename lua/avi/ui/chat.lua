-- The chat view: a transcript buffer above an editable composer buffer.
local agents = require("avi.agents")
local attachments = require("avi.attachments")
local client = require("avi.client")
local models = require("avi.ui.models")
local motion = require("avi.ui.motion")
local picker = require("avi.ui.picker")
local remote = require("avi.remote")
local render = require("avi.ui.render")
local slash = require("avi.ui.slash")

local M = {}
local views = {} -- key (session id, or "draft") -> view
local active     -- the view on screen
local returned = {} -- place of a draft -> what could not be sent from it: { draft, text, files }
local transcript_window, composer_window
local namespace = vim.api.nvim_create_namespace("avi-transcript")
local answer_namespace = vim.api.nvim_create_namespace("avi-answer")
local fade_namespace = vim.api.nvim_create_namespace("avi-fade")
local placeholder_namespace = vim.api.nvim_create_namespace("avi-placeholder")
local actions = {}
local clock

local modes = { "code", "plan", "ask" }
local permissions = { "ask", "edits", "auto" }
local permission_labels = { ask = "ask first", edits = "auto-edit", auto = "full auto" }
local permission_groups = { ask = "AviOk", edits = "AviWarn", auto = "AviError" }
local mode_groups = { NORMAL = "AviInfo", INSERT = "AviOk", REPLACE = "AviError" }
local session_mode_groups = { code = "AviBold", plan = "AviPlan", ask = "AviInfo" }

local pin_window, pin_buffer, update_pin, update_toolbar
local fade

function M.setup(options)
  actions = options
  vim.api.nvim_create_autocmd({ "BufWinEnter", "WinResized", "VimResized", "WinClosed" }, {
    callback = function() vim.schedule(function() update_pin() end) end,
  })
  vim.api.nvim_create_autocmd("WinResized", {
    callback = function() if active then update_toolbar(active) end end,
  })
  vim.api.nvim_create_autocmd("WinScrolled", { callback = function() if active then fade(active) end end })
end

local function session_of(view)
  if view.draft then return view.draft end
  return client.state.sessions[view.id]
end

local function workspace_of(view)
  local session = session_of(view)
  return session and client.state.workspaces[session.workspace]
end

-- The session's folder or, when that is on a cloud machine, one on this computer.
local function folder_here(view)
  local workspace = workspace_of(view)
  local directory = workspace and workspace.cwd or (view.draft and view.draft.directory)
  return directory and not remote.split(directory) and directory or vim.fn.getcwd()
end

local function valid(window)
  return window and vim.api.nvim_win_is_valid(window)
end

-- Rendering --------------------------------------------------------------------

-- The prompt that started the session.
local function first_prompt(view)
  if view.agent then return end
  local data = client.transcripts[view.id]
  for _, item in ipairs(data and data.items or {}) do
    if item.type == "user" and not item.parent and vim.trim(item.text or "") ~= "" then return item end
  end
end

local function delegate(view)
  local data = view.agent and client.transcripts[view.id]
  return data and data.items[data.index[view.agent]]
end

local function context(view)
  local workspace = workspace_of(view)
  local width = valid(transcript_window) and vim.api.nvim_win_get_width(transcript_window) or 100
  local pinned = view.id and first_prompt(view)
  return {
    cwd = workspace and select(2, remote.split(workspace.cwd)), width = width, expanded = view.expanded, children = view.children,
    pinned = pinned and pinned.id, pin_height = view.pin_height, agent = view.agent, delegate = delegate(view),
  }
end

local function set_lines(view, first, last, lines)
  vim.bo[view.transcript].modifiable = true
  vim.api.nvim_buf_set_lines(view.transcript, first, last, false, lines)
  vim.bo[view.transcript].modifiable = false
end

local function set_marks(view, first, rendered)
  for _, mark in ipairs(rendered.marks) do
    local line = first + mark.line
    local text = rendered.lines[mark.line + 1] or ""
    local prompt = mark.line_group == "AviUserLine" or mark.group == "AviUserBar"
    local options = { priority = prompt and 160 or 120 }
    if mark.line_group then options.line_hl_group = mark.line_group end
    if mark.group then
      options.hl_group = mark.group
      options.end_col = (mark.col_end and mark.col_end >= 0) and math.min(mark.col_end, #text) or #text
    end
    pcall(vim.api.nvim_buf_set_extmark, view.transcript, namespace, line, math.min(mark.col_start or 0, #text), options)
  end
end

local function on_screen(view)
  return valid(transcript_window) and vim.api.nvim_win_get_buf(transcript_window) == view.transcript
end

-- Fade what led to the latest answer, unless the cursor is up there to read it.
fade = function(view)
  vim.api.nvim_buf_clear_namespace(view.transcript, fade_namespace, 0, -1)
  if not view.answer or not on_screen(view) or vim.api.nvim_win_get_cursor(transcript_window)[1] <= view.answer then return end
  -- Above agent activity (120), below prompts (160) and animations (200).
  vim.api.nvim_buf_set_extmark(view.transcript, fade_namespace, 0, 0, {
    end_row = view.answer, end_col = 0, hl_group = "AviFaded", priority = 150,
  })
end

-- Put a divider above the answer of every finished turn: what the agent wrote
-- after its last step. view.answer is the line the latest turn's answer starts
-- on and view.answer_id its item; both are nil while the agent works.
local function mark_answers(view)
  vim.api.nvim_buf_clear_namespace(view.transcript, answer_namespace, 0, -1)
  view.answer, view.answer_id = nil, nil
  if view.agent then return fade(view) end
  local answer -- block
  local function mark()
    if not answer then return end
    vim.api.nvim_buf_set_extmark(view.transcript, answer_namespace, answer.start, 0, {
      -- Longer than any window; Neovim cuts it off at the edge.
      virt_lines = { { { "━━ ✦ Answer " .. string.rep("━", 500), "AviAnswer" } } }, virt_lines_above = true,
    })
  end
  for _, block in ipairs(view.blocks) do
    if block.type == "user" then
      mark()
      answer = nil
    elseif block.type == "assistant" then
      if block.count > 0 then answer = answer or block end
    elseif block.type ~= "notice" then
      answer = nil
    end
  end
  if session_of(view).agent ~= "active" then
    mark()
    if answer then view.answer, view.answer_id = answer.start, answer.id end
  end
  fade(view)
end

local function at_bottom(view)
  if not on_screen(view) then return false end
  return vim.api.nvim_win_get_cursor(transcript_window)[1] >= vim.api.nvim_buf_line_count(view.transcript) - 1
end

local function scroll_to_bottom(view)
  if on_screen(view) then
    vim.api.nvim_win_set_cursor(transcript_window, { vim.api.nvim_buf_line_count(view.transcript), 0 })
    fade(view)
  end
end

-- Show an answer that is taller than the window from its start, with the
-- divider right under the pinned prompt.
local function show_answer(view)
  if not view.answer or not on_screen(view) then return end
  local above = (view.pin_height or 1) + 1 -- the pinned prompt and the divider
  local room = vim.fn.getwininfo(transcript_window)[1].height - above
  if vim.api.nvim_win_text_height(transcript_window, { start_row = view.answer, start_vcol = 0 }).all <= room then return end
  vim.api.nvim_win_set_cursor(transcript_window, { view.answer + 1, 0 })
  vim.api.nvim_win_call(transcript_window, function()
    vim.cmd("normal! zt")
    local missing = above + 1 - vim.fn.winline()
    if missing > 0 then vim.cmd("normal! " .. missing .. "\25") end
  end)
  fade(view)
end

local function todos_of(view)
  local data = client.transcripts[view.id]
  local key = view.agent and (view.agent .. ":todos") or "todos"
  local item = data and data.items[data.index[key]]
  return item and item.todos
end

-- Animate what is under way: running tool calls and the working indicator.
-- While the agent waits for you nothing is under way, so nothing moves.
local function animate(view)
  if view.moving then vim.api.nvim_buf_clear_namespace(view.transcript, motion.namespace, 0, -1) end
  view.moving = false
  local session = session_of(view)
  if not motion.enabled or not session or (session.requests and #session.requests > 0) then return end
  if session.agent == "active" then
    for _, block in ipairs(view.blocks) do
      for _, icon in ipairs(block.running or {}) do
        motion.icon(view.transcript, block.start + icon.line, icon.column, "AviInfo", motion.spinner, 90)
        view.moving = true
      end
    end
  end
  if view.sweep then
    motion.sweep(view.transcript, view.footer_start + view.sweep.line, view.sweep)
    view.moving = true
  end
end

function M.tick()
  if active and vim.api.nvim_buf_is_valid(active.transcript) then animate(active) end
end

local function render_footer(view)
  local session = session_of(view)
  if not session then return end
  local rendered = render.footer(vim.tbl_extend("force", context(view), {
    session = session, workspace = workspace_of(view), todos = todos_of(view), now = os.time(),
  }))
  if #view.blocks == 0 and #rendered.lines == 0 then
    local hint = "Write a prompt below. Enter sends it; Cmd-Enter or Ctrl-G Enter adds a line."
    if view.id and session.cloud and not client.transcripts[view.id] then
      hint = remote.status(session.cloud) == "off" and "The cloud machine could not be reached. Open the session again to retry."
        or "Loading the conversation…"
    end
    rendered.lines = { "", "  " .. hint }
    rendered.marks = { { line = 1, group = "AviDim" } }
  end
  table.insert(rendered.lines, "")
  vim.api.nvim_buf_clear_namespace(view.transcript, namespace, view.footer_start, -1)
  set_lines(view, view.footer_start, -1, rendered.lines)
  set_marks(view, view.footer_start, rendered)
  view.sweep = rendered.sweep
  mark_answers(view)
  animate(view)
end

local function root_of(data, item, agent)
  local seen = 0
  while item.parent and item.parent ~= agent and item.id ~= agent and data.index[item.parent] and seen < 20 do
    item = data.items[data.index[item.parent]]
    seen = seen + 1
  end
  return item
end

local function add_child(view, item)
  if not item.parent or view.child_seen[item.id] then return end
  view.child_seen[item.id] = true
  view.children[item.parent] = view.children[item.parent] or {}
  table.insert(view.children[item.parent], item)
end

local function refresh_children(view, data)
  -- Items are replaced on update, so child lists hold stale tables: rebuild.
  view.children, view.child_seen = {}, {}
  for _, item in ipairs(data.items) do add_child(view, item) end
end

local function render_all(view)
  local data = client.transcripts[view.id] or { items = {}, index = {} }
  local follow = at_bottom(view) or #view.blocks == 0
  refresh_children(view, data)
  view.blocks, view.position = {}, {}
  local lines, pending_marks = {}, {}
  local ctx = context(view)
  for _, item in ipairs(data.items) do
    if (item.parent == view.agent or item.id == view.agent) and item.type ~= "todos" then
      local rendered = render.item(item, ctx)
      view.blocks[#view.blocks + 1] = { id = item.id, start = #lines, count = #rendered.lines, type = item.type, running = rendered.running }
      view.position[item.id] = #view.blocks
      pending_marks[#pending_marks + 1] = { #lines, rendered }
      vim.list_extend(lines, rendered.lines)
    end
  end
  vim.api.nvim_buf_clear_namespace(view.transcript, namespace, 0, -1)
  set_lines(view, 0, -1, lines)
  for _, entry in ipairs(pending_marks) do set_marks(view, entry[1], entry[2]) end
  view.footer_start = #lines
  render_footer(view)
  if follow then scroll_to_bottom(view) end
end

local function render_block(view, item)
  local rendered = render.item(item, context(view))
  local index = view.position[item.id]
  if not index then
    view.blocks[#view.blocks + 1] = { id = item.id, start = view.footer_start, count = 0, type = item.type }
    index = #view.blocks
    view.position[item.id] = index
  end
  local block = view.blocks[index]
  vim.api.nvim_buf_clear_namespace(view.transcript, namespace, block.start, block.start + block.count)
  set_lines(view, block.start, block.start + block.count, rendered.lines)
  set_marks(view, block.start, rendered)
  local shift = #rendered.lines - block.count
  block.count, block.running = #rendered.lines, rendered.running
  if shift ~= 0 then
    for later = index + 1, #view.blocks do view.blocks[later].start = view.blocks[later].start + shift end
    view.footer_start = view.footer_start + shift
  end
end

local function update(view, changed)
  local data = client.transcripts[view.id]
  if not data then return end
  local follow = at_bottom(view)
  refresh_children(view, data)
  local done = {}
  for _, id in ipairs(changed) do
    local item = data.index[id] and data.items[data.index[id]]
    if item and item.type ~= "todos" then
      local root = root_of(data, item, view.agent)
      if not done[root.id] and (root.parent == view.agent or root.id == view.agent) then
        done[root.id] = true
        render_block(view, root)
      end
    end
  end
  render_footer(view)
  if follow then scroll_to_bottom(view) end
end

local function percent(session)
  if not session.context_tokens or not session.context_window or session.context_window == 0 then return nil end
  return math.floor(session.context_tokens / session.context_window * 100 + 0.5)
end

local function escape(text)
  return (text:gsub("%%", "%%%%"))
end

-- The prompt that started the session is shown once, in a float that stays at
-- the top of the transcript window however far the conversation has scrolled.
update_pin = function()
  local view = active
  local item = view and view.id and valid(transcript_window)
    and vim.api.nvim_win_get_buf(transcript_window) == view.transcript and first_prompt(view)
  if not item then
    if valid(pin_window) then vim.api.nvim_win_close(pin_window, true) end
    pin_window = nil
    return
  end
  local text = "📌 " .. vim.trim(item.text):gsub("%s*\n%s*", " ⏎ ")
  if not (pin_buffer and vim.api.nvim_buf_is_valid(pin_buffer)) then pin_buffer = vim.api.nvim_create_buf(false, true) end
  vim.api.nvim_buf_set_lines(pin_buffer, 0, -1, false, { text })
  local corner = vim.fn.win_screenpos(transcript_window)
  local config = {
    relative = "editor", row = corner[1] - 1, col = corner[2] - 1,
    width = vim.api.nvim_win_get_width(transcript_window), height = valid(pin_window) and vim.api.nvim_win_get_height(pin_window) or 1,
  }
  if valid(pin_window) then
    vim.api.nvim_win_set_config(pin_window, config)
  else
    config.focusable, config.style, config.zindex, config.noautocmd = false, "minimal", 10, true
    pin_window = vim.api.nvim_open_win(pin_buffer, false, config)
    vim.wo[pin_window].winhighlight = "Normal:AviPin,NormalFloat:AviPin"
    vim.wo[pin_window].winblend = 0
    vim.wo[pin_window].wrap, vim.wo[pin_window].linebreak = true, true
  end
  -- A long prompt wraps, up to three lines; the transcript leaves that much room for it.
  local height = math.min(3, vim.api.nvim_win_text_height(pin_window, {}).all)
  vim.api.nvim_win_set_height(pin_window, height)
  if view.pin_height ~= height then
    view.pin_height = height
    render_all(view)
  end
end

local function paint(group, text) return "%#" .. group .. "#" .. escape(text) .. "%*" end

local function clip(text, width)
  if vim.fn.strdisplaywidth(text) <= width then return text end
  local length = math.min(vim.fn.strchars(text), width)
  local clipped = vim.fn.strcharpart(text, 0, length - 1) .. "…"
  while vim.fn.strdisplaywidth(clipped) > width do
    length = length - 1
    clipped = vim.fn.strcharpart(text, 0, length - 1) .. "…"
  end
  return clipped
end

local function composer_status(session, workspace)
  local request = session.requests and session.requests[1]
  if request then
    return paint("AviWarn", (request.kind == "approval" and "Approval needed" or request.kind == "plan" and "Plan review"
      or "Question") .. " (<Leader>a)")
  elseif session.agent == "active" then
    return paint("AviInfo", "Working")
  elseif workspace and workspace.status == "preparing" then
    return paint("AviInfo", "Preparing")
  end
end

local function composer_toolbar(view, session, workspace)
  local width = vim.api.nvim_win_get_width(composer_window)
  local parts, labels = {}, {}
  local separator = paint("AviDim", " · ")
  local function label(text, group, prefix, suffix)
    prefix, suffix = prefix or "", suffix or ""
    labels[#labels + 1] = {
      text = text, group = group, index = #parts + 1, width = vim.fn.strdisplaywidth(text), prefix = prefix, suffix = suffix,
    }
    parts[#parts + 1] = prefix .. suffix
  end
  local place, colour = remote.mark(session)
  local cloud = place ~= "" and paint(colour, place .. " cloud") or ""
  local child = delegate(view)
  local status = composer_status(session, workspace)
  if child then
    local data = client.transcripts[view.id]
    local owner = child.parent and data.items[data.index[child.parent]]
    local parent = owner and agents.label(owner) or session.name or ""
    local prefix = width >= 56 and escape(clip(parent, math.floor(width / 4))) .. " › " or "↳ "
    label(agents.label(child), "AviAccent", prefix, cloud)
    parts[#parts + 1] = escape((agents.status[child.status] or "unknown") .. " · q parent")
    parts[#parts + 1] = paint("AviWarn", "Reply to main")
    if status then parts[#parts + 1] = status end
  else
    label(session.name or "", "AviTitle", nil, cloud)
    -- An unset model uses the CLI's default.
    parts[#parts + 1] = paint("AviAccent", session.provider)
      .. paint("AviBold", " " .. (session.model ~= "" and session.model or "default model"))
      .. paint("AviDim", session.effort ~= "" and (" " .. session.effort) or "")
    if status then parts[#parts + 1] = status end
    local used = percent(session)
    if used then
      local filled, empty = render.meter(used / 100, 5)
      parts[#parts + 1] = "ctx " .. paint(used >= 90 and "AviError" or used >= 70 and "AviWarn" or "AviOk", filled)
        .. paint("AviDim", empty) .. escape(" " .. used .. "%")
    end
    if workspace and workspace.branch then
      local git = workspace.git or {}
      local stats = (git.files or 0) > 0 and (" +" .. git.added .. " −" .. git.deleted) or ""
      label(workspace.branch, "AviDim", nil, escape(stats))
    elseif view.draft and not view.draft.chat then
      local checkout = view.draft.worktree and ("new worktree from " .. (view.draft.base or "the default branch")) or "this checkout"
      label(checkout, "AviDim")
    end
    if session.delegates and #session.delegates > 0 then
      local summary = agents.summary(session.delegates, math.floor(width / 6))
      parts[#parts + 1] = paint("AviDim", summary .. " (gA)")
    end
    local mode = vim.api.nvim_get_current_win() == composer_window and vim.fn.mode() or "n"
    local names = { i = "INSERT", R = "REPLACE", v = "VISUAL", V = "VISUAL LINE", ["\22"] = "VISUAL BLOCK" }
    local mode_name = names[mode] or "NORMAL"
    local function level(value) return paint(permission_groups[value] or "AviDim", permission_labels[value] or value) end
    local permission = level(session.permission)
    if session.next_permission then
      permission = permission .. paint("AviDim", " → ") .. level(session.next_permission) .. paint("AviDim", " after this turn")
    end
    parts[#parts + 1] = paint(mode_groups[mode_name] or "AviAccent", mode_name) .. " "
      .. paint(session_mode_groups[session.mode] or "AviBold", session.mode) .. " " .. permission
    if session.cost and session.cost > 0 then parts[#parts + 1] = escape(string.format("$%.2f", session.cost)) end
  end
  if #view.attachments > 0 then parts[#parts + 1] = paint("AviAccent", #view.attachments .. " attached") end
  if session.queue and #session.queue > 0 then parts[#parts + 1] = paint("AviAccent", #session.queue .. " queued") end

  -- Give the shorter labels their space first, then share the remaining room.
  local fixed = vim.api.nvim_eval_statusline("  " .. table.concat(parts, separator), { use_winbar = true, maxwidth = width })
  local room = width - fixed.width
  table.sort(labels, function(a, b) return a.width < b.width end)
  for index, item in ipairs(labels) do
    local limit = math.max(8, math.floor(room / (#labels - index + 1)))
    local text = clip(item.text, limit)
    parts[item.index] = item.prefix .. paint(item.group, text) .. item.suffix
    room = room - vim.fn.strdisplaywidth(text)
  end
  local send_hint = "Enter sends"
  if not status and room >= vim.fn.strdisplaywidth(" · " .. send_hint) then
    parts[#parts + 1] = paint("AviDim", send_hint)
  end
  return "  " .. table.concat(parts, separator) .. "%<"
end

-- The agent's guess at the next prompt, while nothing is typed.
local function suggestion(view)
  local session = session_of(view)
  local lines = vim.api.nvim_buf_get_lines(view.composer, 0, 2, false)
  return #lines == 1 and lines[1] == "" and session and session.suggestion or nil
end

local function update_placeholder(view)
  vim.api.nvim_buf_clear_namespace(view.composer, placeholder_namespace, 0, -1)
  local text = suggestion(view)
  if text then
    vim.api.nvim_buf_set_extmark(view.composer, placeholder_namespace, 0, 0, {
      virt_text = { { text, "AviDim" } }, virt_text_pos = "overlay",
    })
  end
end

update_toolbar = function(view)
  local session = session_of(view)
  if not session or not valid(composer_window) or vim.api.nvim_win_get_buf(composer_window) ~= view.composer then return end
  update_placeholder(view)
  vim.wo[composer_window].winbar = composer_toolbar(view, session, workspace_of(view))
end

-- Switch the transcript scope without reopening the chat, dropping the
-- draft, or starting another watch. Keep each reader's place independently.
function M.jump(id)
  local view = active
  if not view or not view.id then return end
  local data = client.transcripts[view.id]
  if id and not agents.is_agent(data and data.items[data.index[id]]) then
    return vim.notify("This agent is no longer available.")
  end
  vim.cmd.stopinsert()
  vim.api.nvim_set_current_win(transcript_window)
  if vim.api.nvim_get_current_buf() ~= view.transcript then
    vim.api.nvim_win_set_buf(transcript_window, view.transcript)
  end
  view.places[view.agent or false] = not at_bottom(view) and vim.fn.winsaveview() or nil
  view.agent = id
  render_all(view)
  update_toolbar(view)
  update_pin()
  local place = view.places[id or false]
  if place then vim.fn.winrestview(place) else scroll_to_bottom(view) end
  actions.select_agent(id)
end

local function cycle_agent(view, direction)
  local list = session_of(view).delegates or {}
  if #list == 0 then return vim.notify("No delegated work in this session.") end
  local current = direction == 1 and 0 or 1
  for index, agent in ipairs(list) do
    if agent.id == view.agent then current = index break end
  end
  M.jump(list[(current + direction - 1) % #list + 1].id)
end

-- Actions --------------------------------------------------------------------------

local function notify_error(err)
  if err then vim.notify(tostring(err), vim.log.levels.ERROR) end
end

local function report(_, err) notify_error(err) end

local function update_session(view, fields)
  if view.draft then
    for key, value in pairs(fields) do view.draft[key] = value end
    update_toolbar(view)
    return true
  end
  local ok = true -- as far as is known, when it is for a cloud machine
  client.act("session_update", { session = view.id, fields = fields }, function(result, err)
    ok = result
    notify_error(err)
  end)
  return ok
end

local function composer_text(view)
  return table.concat(vim.api.nvim_buf_get_lines(view.composer, 0, -1, false), "\n")
end

local function set_composer(view, text)
  vim.api.nvim_buf_set_lines(view.composer, 0, -1, false, vim.split(text, "\n", { plain = true }))
end

-- /model: another model, of any agent, at its default effort.
local function pick_model(view)
  local session = session_of(view)
  local directory = folder_here(view)
  models.choose_model(models.available(session.provider), directory, function(provider, model)
    if session_of(view) then update_session(view, { provider = provider, model = model, effort = "" }) end
  end)
end

-- /effort: another effort for the same agent and model.
local function pick_effort(view)
  models.choose_effort(session_of(view).provider, nil, function(effort)
    if session_of(view) then update_session(view, { effort = effort }) end
  end)
end

-- `/model opus`, `/effort high`: the same without a list. "default" is the CLI's own.
local function set_directly(view, command, value)
  if value == "default" then
    value = ""
  elseif command == "effort" and not models.is_effort(session_of(view).provider, value) then
    return notify_error("Unknown effort: " .. value .. ". Send /effort to choose from a list.")
  end
  local fields = command == "model" and { model = value, effort = "" } or { effort = value }
  if update_session(view, fields) then set_composer(view, "") end
end

local commands = {
  { name = "/model", description = "Pick another model, of any agent", run = pick_model },
  { name = "/effort", description = "Pick another effort", run = pick_effort },
  { name = "/login", description = "Sign in to this session's agent, where it runs",
    run = function(view) actions.sign_in(session_of(view).provider, session_of(view).cloud) end },
  { name = "/clear", description = "Start a fresh session in this workspace",
    run = function(view) actions.new_tab(session_of(view).workspace) end },
}

-- A draft has no session to clear yet.
local function commands_for(view)
  return vim.tbl_filter(function(command) return not (view.draft and command.name == "/clear") end, commands)
end

local function update_menu(view)
  slash.update(vim.api.nvim_get_current_win(), composer_text(view), commands_for(view))
end

-- The command highlighted in the menu. Keys typed in a burst arrive before
-- TextChangedI, so the menu is brought up to date first.
local function highlighted_command(view)
  if vim.fn.mode() == "i" then update_menu(view) end
  return slash.selected()
end

-- Put a message that was not sent back in the composer, above what was typed since.
local function give_back(view, text, files)
  if not vim.api.nvim_buf_is_valid(view.composer) then return end
  if composer_text(view) == "" then
    set_composer(view, text)
  else
    vim.api.nvim_buf_set_lines(view.composer, 0, 0, false, vim.split(text, "\n", { plain = true }))
  end
  view.attachments = vim.list_extend(vim.list_slice(files), view.attachments)
  if view.history[#view.history] == text then table.remove(view.history) end
  if view == active then update_toolbar(view) end
end

local function draft_place(draft) return draft.directory .. "|" .. (draft.project or "") end

-- The machine did not start the draft's session. Its prompt, and what was
-- written to the stand-in `id` since, go back to the draft: now if the user is
-- still there, else when they come back to it.
local function return_draft(draft, id, text, files)
  local place, stand_in = draft_place(draft), views[id]
  local back = returned[place] or { draft = draft, text = {}, files = {} }
  if text ~= "" then table.insert(back.text, text) end
  vim.list_extend(back.files, files)
  if stand_in then
    if composer_text(stand_in) ~= "" then table.insert(back.text, composer_text(stand_in)) end
    vim.list_extend(back.files, stand_in.attachments)
  end
  returned[place] = back
  if not active or active ~= stand_in then return end
  local window = vim.api.nvim_get_current_win()
  local elsewhere = window ~= transcript_window and window ~= composer_window
  M.open_draft(draft, transcript_window)
  if elsewhere then
    vim.cmd.stopinsert()
    vim.api.nvim_set_current_win(window)
  end
end

-- The machine has started the session that `id` stood in for.
local function became(id, session)
  local view = views[id]
  if not view then return end
  views[id], views[session], view.id = nil, view, session
  if view ~= active then return end
  client.unwatch(id)
  client.watch(session)
end

-- Send to a cloud machine: the message is in the conversation from now on, and
-- comes back if it does not arrive.
local function send_away(view, message, files, steer)
  local text = message.text
  local function prepare(params)
    local parts, why = attachments.inputs(files, function(path)
      local data = require("avi.util").read_file(path)
      if not data then return nil, "it cannot be read." end
      if #data > 25 * 1024 * 1024 then return nil, "it is larger than 25 MB." end
      return remote.write(remote.path(remote.of(params), "~/.avi-attachments/" .. vim.fn.sha256(data):sub(1, 12) .. "/" .. vim.fs.basename(path)), data)
    end)
    params.parts = parts and #parts > 0 and parts or nil
    return parts ~= nil, why
  end
  vim.cmd.stopinsert()
  if view.draft then
    local draft = view.draft
    view.sent = true
    local id
    id = actions.start_away(draft, message, function(result, err)
      notify_error(err)
      if result then became(id, result.session) else return_draft(draft, id, text, files) end
    end, prepare)
    return
  end
  table.insert(view.history, text)
  view.recall = nil
  set_composer(view, "")
  view.attachments = {}
  message.session, message.steer = view.id, steer or nil
  client.act("send", message, function(result, err)
    notify_error(err)
    if result == nil then give_back(view, text, files) end
  end, prepare)
  scroll_to_bottom(view)
end

local function send(view, steer)
  local session = session_of(view)
  if not session then return end
  local text = composer_text(view)
  if vim.trim(text) == "" and #view.attachments == 0 then
    if view.draft and session.cloud then
      send_away(view, { text = "" }, {})
    elseif view.draft then
      local ok, err = actions.start_draft(view.draft, { text = "" })
      view.sent = ok and true or nil
      notify_error(not ok and err or nil)
    end
    return
  end
  local name, value = vim.trim(text):match("^/(%l+)%s+(%S+)$")
  if name == "model" or name == "effort" then return set_directly(view, name, value) end
  for _, command in ipairs(commands_for(view)) do
    if vim.trim(text) == command.name then
      set_composer(view, "")
      return command.run(view)
    end
  end
  local files = vim.list_extend({}, view.attachments)
  local labels = vim.tbl_map(function(file) return file.label end, files)
  if session.cloud then return send_away(view, { text = text, labels = #labels > 0 and labels or nil }, files, steer) end
  local parts, input_error = attachments.inputs(files)
  if not parts then return notify_error(input_error) end
  local message = { text = text, parts = #parts > 0 and parts or nil, labels = #labels > 0 and labels or nil }
  local ok, err
  if view.draft then
    ok, err = actions.start_draft(view.draft, message)
    view.sent = ok and true or nil
  else
    message.session, message.steer = view.id, steer or nil
    ok, err = client.call("send", message)
  end
  if not ok then return notify_error(err) end
  vim.cmd.stopinsert()
  table.insert(view.history, text)
  view.recall = nil
  set_composer(view, "")
  view.attachments = {}
  if not view.draft then
    client.poll()
    scroll_to_bottom(view)
  end
end

local function interrupt(view)
  if view.draft then return end
  client.act("interrupt", { session = view.id }, report)
end

local function respond(view, request, response)
  client.act("respond", { session = view.id, request = request.id, response = response }, report)
end

local function ask_questions(view, request)
  local answers = {}
  local questions = request.questions or {}
  local function ask(index)
    local question = questions[index]
    if not question then return respond(view, request, { answers = answers }) end
    local options = vim.tbl_map(function(option) return option.label end, question.options or {})
    local chosen = {}
    local function finish(answer)
      answers[question.question] = answer
      ask(index + 1)
    end
    local function show()
      local items = {}
      for _, label in ipairs(options) do
        items[#items + 1] = question.multiSelect and ((chosen[label] and "[x] " or "[ ] ") .. label) or label
      end
      items[#items + 1] = "Other…"
      if question.multiSelect then items[#items + 1] = "Done" end
      picker.open({
        title = (question.header and (question.header .. ": ") or "") .. question.question,
        items = items, filter = false,
        on_choice = function(choice)
          if choice == "Other…" then
            picker.input({ prompt = "Answer: " }, finish)
          elseif choice == "Done" then
            local picked = vim.tbl_filter(function(label) return chosen[label] end, options)
            finish(table.concat(picked, ", "))
          elseif question.multiSelect then
            local label = choice:sub(5)
            chosen[label] = not chosen[label] or nil
            show()
          else
            finish(choice)
          end
        end,
      })
    end
    show()
  end
  ask(1)
end

-- Review the oldest pending approval, question or plan.
local function answer(view)
  local session = session_of(view)
  local request = session and session.requests and session.requests[1]
  if not request then return vim.notify("Nothing is waiting for you in this session.") end
  if request.kind == "question" then
    return ask_questions(view, request)
  elseif request.kind == "plan" then
    local choices = {
      { "Approve and implement", function() respond(view, request, { decision = "approve" }) end },
      { "Approve in a new session (fresh context)", function()
        client.later("plan_new_session", { session = view.id, request = request.id }, function(result, err)
          notify_error(err)
          client.poll()
          if result and active == view then actions.open(result.session) end
        end)
      end },
      { "Revise: write what to change in the composer and send", function() M.focus_composer(true) end },
    }
    return picker.open({
      title = "Plan", items = choices, filter = false, format = function(choice) return choice[1] end,
      on_choice = function(choice) choice[2]() end,
    })
  end
  local detail = type(request.detail) == "table" and request.detail or {}
  local subject = detail.command or detail.file_path or request.title or "this action"
  local choices = {
    { "Allow once", { decision = "allow" }, "y" },
    { "Allow for this session", { decision = "allow_session" }, "a" },
    { "Deny", { decision = "deny" }, "n" },
  }
  local keys = {}
  for _, choice in ipairs(choices) do
    keys[choice[3]] = function() respond(view, request, choice[2]) end
  end
  picker.open({
    title = (request.tool or "Allow") .. ": " .. tostring(subject):gsub("\n.*", " …"):sub(1, 60),
    items = choices, filter = false, keys = keys,
    format = function(choice) return choice[3] .. "  " .. choice[1] end,
    footer = "or type a reply in the composer to decline with guidance",
    on_choice = function(choice) respond(view, request, choice[2]) end,
  })
end

local function cycle(view, field, values)
  local session = session_of(view)
  if not session then return end
  local index = vim.fn.index(values, field == "permission" and session.next_permission or session[field])
  update_session(view, { [field] = values[(index + 1) % #values + 1] })
end

local function cycle_permission(view)
  local session = session_of(view)
  local workspace = session and client.state.workspaces[session.workspace]
  -- The background process refuses full auto on someone else's code.
  local capped = workspace and (workspace.untrusted or session.never_auto)
  cycle(view, "permission", capped and { "ask", "edits" } or permissions)
end

local function choose_model(view)
  local session = session_of(view)
  local directory = folder_here(view)
  models.choose_provider(directory, function(provider, model, effort)
    if not session_of(view) then return end
    update_session(view, { provider = provider, model = model, effort = effort })
  end)
  return session
end

local function edit_queue(view)
  local session = session_of(view)
  if view.draft or not session or #session.queue == 0 then return vim.notify("No queued messages.") end
  local function save(queue)
    client.act("queue_set", { session = view.id, queue = queue }, report)
  end
  local items = {}
  for index, message in ipairs(session.queue) do items[index] = { index = index, message = message } end
  -- The queue may have moved on while the picker was open: act on what is
  -- queued now, and find the chosen message in it again.
  local function current(entry)
    client.poll()
    local fresh = session_of(view)
    local queue = vim.deepcopy(fresh and fresh.queue or {})
    if not entry then return queue end
    local candidate = queue[entry.index]
    if candidate and candidate.text == entry.message.text then return queue, entry.index end
    for index, message in ipairs(queue) do
      if message.text == entry.message.text then return queue, index end
    end
    vim.notify("That message has already been sent.")
    return nil
  end
  local function without(entry)
    local queue, index = current(entry)
    if not queue then return nil end
    table.remove(queue, index)
    return queue
  end
  picker.open({
    title = "Queued messages", items = items, filter = false,
    footer = "Enter edit · s send now · d remove · K move up · C clear",
    format = function(entry) return entry.index .. ". " .. (entry.message.text:match("^[^\n]*") or "") end,
    keys = {
      d = function(entry)
        local queue = without(entry)
        if queue then save(queue) end
      end,
      C = function() save({}) end,
      K = function(entry)
        local queue, index = current(entry)
        if not queue or index == 1 then return end
        queue[index - 1], queue[index] = queue[index], queue[index - 1]
        save(queue)
      end,
      s = function(entry)
        local queue, index = current(entry)
        if not queue then return end
        client.act("queue_steer", { session = view.id, index = index }, report)
      end,
    },
    on_choice = function(entry)
      -- Editing pulls the message back into the composer.
      if vim.trim(composer_text(view)) ~= "" then
        return vim.notify("Clear the composer before editing a queued message.", vim.log.levels.WARN)
      end
      if entry.message.parts then
        return vim.notify("This message has attachments. Remove it (d) and send it again to change it.", vim.log.levels.WARN)
      end
      local queue = without(entry)
      if not queue then return end
      save(queue)
      set_composer(view, entry.message.text)
      M.focus_composer()
    end,
  })
end

local function add_attachment(view, path, label)
  local directory = folder_here(view)
  local ok, err = attachments.add(view.attachments, path, directory, label)
  if not ok then vim.notify(err, vim.log.levels.WARN) end
  update_toolbar(view)
end

local function attach_file(view)
  local directory = folder_here(view)
  picker.input({ prompt = "Attach file: ", default = directory .. "/", completion = "file" }, function(path)
    if path ~= "" then add_attachment(view, path) end
  end)
end

local function remove_attachment(view)
  if #view.attachments == 0 then return vim.notify("No files attached.") end
  picker.open({
    title = "Remove attachment", items = vim.list_extend({}, view.attachments), filter = false,
    format = function(file) return file.label .. "  " .. file.path end,
    on_choice = function(choice)
      view.attachments = vim.tbl_filter(function(file) return file ~= choice end, view.attachments)
      update_toolbar(view)
    end,
  })
end

local function paste(view)
  attachments.clipboard(function(payload, err)
    if not payload then
      vim.notify(err, vim.log.levels.WARN)
    elseif payload.paths then
      for _, path in ipairs(payload.paths) do
        add_attachment(view, path, payload.screenshot and "Clipboard image" or nil)
      end
    elseif payload.text and payload.text ~= "" then
      if vim.api.nvim_get_current_buf() == view.composer then
        vim.api.nvim_paste(payload.text, true, -1)
      else
        vim.notify("Focus the composer before pasting text.", vim.log.levels.WARN)
      end
    else
      vim.notify("The clipboard has no text, files, or images.")
    end
  end)
end

local function mention_file(view)
  local workspace = workspace_of(view)
  local directory = workspace and workspace.cwd or (view.draft and view.draft.directory)
  if not directory then return end
  local files = require("avi.git").files(directory)
  if #files == 0 then return vim.notify("No files found.") end
  picker.open({
    title = "Mention file", items = files, filter = true,
    on_cancel = function() M.focus_composer(true) end,
    on_choice = function(path)
      M.focus_composer()
      vim.api.nvim_put({ "@" .. path .. " " }, "c", true, true)
      vim.cmd.startinsert({ bang = vim.fn.col(".") >= vim.fn.col("$") - 1 })
    end,
  })
end

-- The conversation's prompts, oldest first, then any sent from this view
-- that are not in it yet (still queued).
local function earlier_prompts(view)
  local prompts, seen = {}, {}
  local data = client.transcripts[view.id]
  for _, item in ipairs(data and data.items or {}) do
    if item.type == "user" and not item.parent and vim.trim(item.text or "") ~= "" then
      prompts[#prompts + 1], seen[item.text] = item.text, true
    end
  end
  for _, text in ipairs(view.history) do
    if not seen[text] then prompts[#prompts + 1], seen[text] = text, true end
  end
  return prompts
end

-- Up on the first line and Down on the last walk through earlier prompts,
-- as in a shell; what was being typed comes back after the newest one.
-- Anywhere else the arrow moves the cursor as usual.
local function recall(view, direction)
  local line, column = unpack(vim.api.nvim_win_get_cursor(0))
  local edge = direction < 0 and 1 or vim.api.nvim_buf_line_count(view.composer)
  if line ~= edge then return vim.api.nvim_win_set_cursor(0, { line + direction, column }) end
  local prompts = earlier_prompts(view)
  local position = view.recall or (#prompts + 1)
  local target = position + direction
  if target < 1 or target > #prompts + 1 then return end
  if not view.recall then view.unsent = composer_text(view) end
  view.recall = target <= #prompts and target or nil
  set_composer(view, prompts[target] or view.unsent or "")
  local last = vim.api.nvim_buf_line_count(view.composer)
  vim.api.nvim_win_set_cursor(0, { last, #vim.api.nvim_buf_get_lines(view.composer, last - 1, last, false)[1] })
end

local function prompt_history(view)
  local prompts = earlier_prompts(view)
  if #prompts == 0 then return vim.notify("No earlier prompts.") end
  local reversed = {}
  for index = #prompts, 1, -1 do reversed[#reversed + 1] = prompts[index] end
  picker.open({
    title = "Earlier prompts", items = reversed,
    format = function(text) return (text:gsub("\n", " ⏎ ")) end,
    on_choice = function(text)
      set_composer(view, text)
      M.focus_composer()
    end,
  })
end

local function block_at_cursor(view)
  local line = vim.api.nvim_win_get_cursor(0)[1] - 1
  for _, block in ipairs(view.blocks) do
    if line >= block.start and line < block.start + block.count then return block end
  end
end

local function item_at_cursor(view)
  local block = block_at_cursor(view)
  local data = client.transcripts[view.id]
  return block and data and data.items[data.index[block.id]], block
end

local function toggle(view)
  if vim.api.nvim_win_get_cursor(0)[1] > view.footer_start then return answer(view) end
  local item = item_at_cursor(view)
  if not item or item.id == view.agent then return end
  if item.type == "tool" or item.type == "thinking" then
    view.expanded[item.id] = not view.expanded[item.id] or nil
    render_block(view, item)
  elseif (item.type == "plan" or item.type == "question") and item.status == "running" then
    answer(view)
  end
end

local function jump_prompt(view, direction)
  local line = vim.api.nvim_win_get_cursor(0)[1] - 1
  local target
  for _, block in ipairs(view.blocks) do
    if block.type == "user" and block.count > 0 then
      if direction > 0 and block.start > line then
        target = block.start
        break
      elseif direction < 0 and block.start < line then
        target = block.start
      end
    end
  end
  if target then vim.api.nvim_win_set_cursor(0, { target + 1, 0 }) end
end

-- Quote the visual selection of any buffer into the composer.
function M.quote(lines, origin)
  if not active or not valid(composer_window) then return end
  local quoted = {}
  if origin then quoted[1] = origin end
  for _, line in ipairs(lines) do quoted[#quoted + 1] = "> " .. line end
  quoted[#quoted + 1] = ""
  local existing = vim.api.nvim_buf_get_lines(active.composer, 0, -1, false)
  if #existing == 1 and existing[1] == "" then existing = {} end
  vim.list_extend(existing, quoted)
  vim.api.nvim_buf_set_lines(active.composer, 0, -1, false, existing)
  M.focus_composer(true)
  vim.api.nvim_win_set_cursor(composer_window, { #existing, 0 })
end

local function selection()
  vim.cmd.normal({ args = { vim.api.nvim_replace_termcodes("<Esc>", true, false, true) }, bang = true })
  local first, last = vim.fn.line("'<"), vim.fn.line("'>")
  return vim.api.nvim_buf_get_lines(0, first - 1, last, false), first, last
end
M.selection = selection

local function fork(view)
  if view.agent then return vim.notify("Return to the main session to fork it.") end
  local item = item_at_cursor(view)
  if view.draft then return end
  picker.confirm("Fork into a new workspace from here?", function()
    client.later("fork", { session = view.id, item = item and item.id or nil }, function(result, err)
      if not result then return notify_error(err) end
      client.poll()
      if active == view then actions.open(result.session) end
    end)
  end)
end

local function yank(view)
  local item = item_at_cursor(view)
  local text = item and (item.text or item.output or (item.input and item.input.command))
  if type(text) ~= "string" then return end
  vim.fn.setreg('"', text)
  pcall(vim.fn.setreg, "+", text)
  vim.notify("Copied " .. #vim.split(text, "\n") .. " lines")
end

local function resize_composer(view)
  if not valid(composer_window) or not valid(transcript_window) then return end
  local total = vim.api.nvim_win_get_height(transcript_window) + vim.api.nvim_win_get_height(composer_window)
  local wanted = math.max(6, math.min(vim.api.nvim_buf_line_count(view.composer) + 1, math.floor(total / 2), 14))
  if vim.api.nvim_win_get_height(composer_window) ~= wanted then
    pcall(vim.api.nvim_win_set_height, composer_window, wanted)
  end
end

local function create(key, draft)
  local view = {
    id = not draft and key or nil, draft = draft,
    transcript = vim.api.nvim_create_buf(false, true), composer = vim.api.nvim_create_buf(false, true),
    blocks = {}, position = {}, expanded = {}, children = {}, child_seen = {}, footer_start = 0,
    attachments = {}, history = {}, places = {},
  }
  views[key] = view
  for _, buffer in ipairs({ view.transcript, view.composer }) do
    vim.bo[buffer].bufhidden = "hide"
    vim.bo[buffer].swapfile = false
    vim.b[buffer].avi_cloud = (session_of(view) or {}).cloud
  end
  vim.bo[view.transcript].modifiable = false
  vim.bo[view.transcript].filetype = "markdown"
  vim.bo[view.composer].filetype = "markdown"
  pcall(vim.api.nvim_buf_set_name, view.transcript, "avi://" .. key .. "/transcript")
  pcall(vim.api.nvim_buf_set_name, view.composer, "avi://" .. key .. "/composer")
  vim.bo[view.composer].buftype = "nofile"

  local function tmap(modes, key_, action, description)
    vim.keymap.set(modes, key_, action, { buffer = view.transcript, nowait = true, desc = description })
  end
  tmap("n", "<CR>", function() toggle(view) end, "Expand, or answer a request")
  tmap("n", "o", function() toggle(view) end)
  tmap("n", "go", function()
    local item = item_at_cursor(view)
    if agents.is_agent(item) and item.id ~= view.agent then M.jump(item.id) else actions.pick_agent() end
  end, "Open delegated agent")
  tmap("n", "gA", actions.pick_agent, "Delegated work")
  tmap("n", "]a", function() cycle_agent(view, 1) end, "Next agent")
  tmap("n", "[a", function() cycle_agent(view, -1) end, "Previous agent")
  tmap("n", "ga", function() answer(view) end, "Answer the pending request")
  tmap("n", "gI", function() interrupt(view) end, "Interrupt")
  tmap("n", "<C-c>", function() interrupt(view) end)
  tmap("n", "]]", function() jump_prompt(view, 1) end, "Next prompt")
  tmap("n", "[[", function() jump_prompt(view, -1) end, "Previous prompt")
  tmap("n", "gF", function() fork(view) end, "Fork from this message")
  tmap("n", "gy", function() yank(view) end, "Copy this message")
  tmap("n", "i", function() M.focus_composer(true) end)
  tmap("n", "a", function() M.focus_composer(true) end)
  tmap("x", "gq", function() M.quote((selection())) end, "Quote into the composer")
  tmap("n", "<C-]>", function() actions.focus_sidebar() end)
  tmap("n", "q", function()
    local child = delegate(view)
    if child then M.jump(child.parent) else actions.focus_sidebar() end
  end, "Parent agent or sidebar")
  tmap("n", "gd", function() actions.changes() end, "Changes")
  tmap("n", "gs", function() actions.dev() end, "Dev server")
  tmap("n", "gS", function() actions.spotlight() end, "Spotlight (toggle)")

  local function cmap(modes, key_, action, description)
    vim.keymap.set(modes, key_, action, { buffer = view.composer, desc = description })
  end
  cmap({ "n", "i" }, "<CR>", function()
    local command = highlighted_command(view)
    slash.close()
    if command then set_composer(view, command) end
    send(view)
  end, "Send (queues while the agent works), or run the highlighted slash command")
  cmap({ "n", "i" }, "<Tab>", function()
    local text = highlighted_command(view) or suggestion(view)
    if not text then return vim.api.nvim_feedkeys("\t", "ni", false) end
    set_composer(view, text)
    vim.api.nvim_win_set_cursor(0, { 1, #text })
  end, "Complete the highlighted slash command, or accept the suggested prompt")
  cmap({ "n", "i" }, "<C-s>", function() send(view) end, "Send")
  cmap("n", "<leader><CR>", function() send(view, true) end, "Send now, steering the running turn")
  cmap("i", "<D-CR>", "<CR>")
  cmap("i", "<C-g><CR>", "<CR>")
  cmap("n", "<D-CR>", "o")
  cmap({ "n", "i" }, "<S-Tab>", function() cycle(view, "mode", modes) end, "Cycle code, plan, ask")
  cmap("n", "<leader>a", function() answer(view) end, "Answer the pending request")
  cmap("n", "ga", function() answer(view) end)
  cmap("n", "gA", actions.pick_agent, "Delegated work")
  cmap("i", "<C-g>a", actions.pick_agent, "Delegated work")
  cmap("i", "<C-g>;", actions.ide, "IDE")
  cmap("n", "]a", function() cycle_agent(view, 1) end, "Next agent")
  cmap("n", "[a", function() cycle_agent(view, -1) end, "Previous agent")
  cmap("n", "<leader>i", function() interrupt(view) end, "Interrupt")
  cmap("n", "<leader>m", function() choose_model(view) end, "Agent, model and effort")
  cmap("i", "<C-g>m", function() choose_model(view) end)
  cmap("n", "<leader>P", function() cycle_permission(view) end, "Cycle permissions")
  cmap("n", "<leader>q", function() edit_queue(view) end, "Queued messages")
  cmap("n", "<leader>h", function() prompt_history(view) end, "Earlier prompts")
  cmap("n", "<leader>r", function() if view.id then actions.rename() end end, "Rename the session")
  cmap("n", "<leader>f", function() attach_file(view) end, "Attach a file")
  cmap("n", "<leader>F", function() remove_attachment(view) end, "Remove an attachment")
  cmap("n", "<leader>p", function() paste(view) end, "Paste files or images")
  cmap("i", "<C-g>p", function() paste(view) end)
  -- The terminal's own paste carries text only; this one reads images and files too.
  cmap("i", "<C-v>", function() paste(view) end, "Paste text, files or images")
  cmap({ "n", "i" }, "<Up>", function()
    if slash.selected() then slash.move(-1) else recall(view, -1) end
  end, "Earlier prompt")
  cmap({ "n", "i" }, "<Down>", function()
    if slash.selected() then slash.move(1) else recall(view, 1) end
  end, "Later prompt")
  cmap({ "n" }, "<leader>@", function() mention_file(view) end, "Mention a file")
  cmap("i", "<C-g>f", function() mention_file(view) end)
  cmap("n", "<leader>s", function() actions.focus_sidebar() end, "Sidebar")
  cmap("n", "<leader>S", function() actions.spotlight() end, "Spotlight (toggle)")
  cmap("n", "<leader>d", function() actions.changes() end, "Changes")
  cmap({ "n", "i" }, "<C-]>", function() actions.focus_sidebar() end)
  cmap("i", "<C-p>", function()
    vim.cmd.stopinsert()
    actions.palette()
  end)
  cmap("i", "<C-f>", function()
    vim.cmd.stopinsert()
    actions.explore()
  end)
  if draft then
    cmap("n", "<leader>w", function()
      draft.worktree = not draft.worktree
      update_toolbar(view)
    end, "Toggle worktree")
    cmap("n", "<leader>b", function() actions.choose_base(draft, function() update_toolbar(view) end) end, "Base branch")
  end
  vim.api.nvim_buf_create_user_command(view.composer, "AviAttach", function(args)
    if args.args == "" then attach_file(view) else add_attachment(view, args.args) end
  end, { nargs = "?", complete = "file" })
  vim.api.nvim_buf_create_user_command(view.composer, "AviPaste", function() paste(view) end, {})
  vim.api.nvim_create_autocmd("CursorMoved", { buffer = view.transcript, callback = function() fade(view) end })
  vim.api.nvim_create_autocmd({ "ModeChanged", "WinEnter", "BufEnter", "BufLeave" }, {
    buffer = view.composer,
    callback = function() vim.schedule(function() if active == view then update_toolbar(view) end end) end,
  })
  vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
    buffer = view.composer,
    callback = function()
      update_placeholder(view)
      if active == view then resize_composer(view) end
    end,
  })
  vim.api.nvim_create_autocmd("TextChangedI", {
    buffer = view.composer,
    callback = function()
      update_menu(view)
      local session = session_of(view)
      if session and session.cloud then remote.wake(session.cloud) end
    end,
  })
  vim.api.nvim_create_autocmd({ "InsertLeave", "BufLeave" }, { buffer = view.composer, callback = slash.close })
  return view
end

-- Public -----------------------------------------------------------------------

function M.focus_composer(insert)
  if not active or not valid(composer_window) then return end
  vim.api.nvim_set_current_win(composer_window)
  if insert then vim.cmd.startinsert({ bang = true }) end
end

function M.active()
  return active
end

function M.windows()
  return transcript_window, composer_window
end

-- Close the composer; the transcript window stays for whatever comes next.
function M.close()
  if active and active.id then client.unwatch(active.id) end
  active = nil
  if valid(composer_window) then vim.api.nvim_win_close(composer_window, true) end
  composer_window = nil
  update_pin()
end

local function show(view, window)
  if active and active ~= view and active.id then client.unwatch(active.id) end
  active, transcript_window = view, window
  local session = session_of(view)
  local unread = session and session.unread -- opening it marks it read
  vim.api.nvim_set_current_win(window)
  vim.api.nvim_win_set_buf(window, view.transcript)
  vim.wo[window].winbar = ""
  vim.wo[window].wrap, vim.wo[window].linebreak, vim.wo[window].breakindent = true, true, true
  vim.wo[window].number, vim.wo[window].signcolumn = false, "no"
  vim.wo[window].conceallevel = 0
  if not valid(composer_window) then
    vim.cmd("belowright 6split")
    composer_window = vim.api.nvim_get_current_win()
    vim.wo[composer_window].winfixheight = true
  end
  vim.api.nvim_win_set_buf(composer_window, view.composer)
  vim.wo[composer_window].wrap, vim.wo[composer_window].linebreak = true, true
  vim.wo[composer_window].number, vim.wo[composer_window].signcolumn = false, "no"
  if view.id then
    client.transcripts[view.id] = nil
    client.watch(view.id)
    client.poll()
  end
  render_all(view)
  scroll_to_bottom(view)
  update_toolbar(view)
  resize_composer(view)
  update_pin()
  if unread then show_answer(view) end
  view.seen_answer = view.answer_id
  if not clock then
    clock = vim.uv.new_timer()
    clock:start(1000, 1000, vim.schedule_wrap(function()
      local session = active and session_of(active)
      if session and not active.agent and session.agent == "active" and vim.api.nvim_buf_is_valid(active.transcript) then
        local follow = at_bottom(active)
        render_footer(active)
        if follow then scroll_to_bottom(active) end
      end
    end))
  end
end

function M.open(id, window)
  local view = views[id] or create(id)
  view.agent = nil
  show(view, window)
  vim.api.nvim_set_current_win(composer_window)
end

function M.jump_to_item(id)
  local index = active and active.position[id]
  if not index or not valid(transcript_window) then return end
  vim.cmd.stopinsert()
  vim.api.nvim_set_current_win(transcript_window)
  vim.api.nvim_win_set_cursor(transcript_window, { active.blocks[index].start + 1, 0 })
  vim.cmd("normal! zz")
end

-- A session that does not exist yet: sending the first prompt creates it.
function M.open_draft(draft, window)
  local old = views.draft
  local back = returned[draft_place(draft)] -- a prompt that could not be sent
  returned[draft_place(draft)] = nil
  local function put_back(view)
    if back then give_back(view, table.concat(back.text, "\n"), back.files) end
  end
  -- Coming back to an unsent draft for the same place keeps what was typed.
  if old and not old.sent and old.draft.directory == draft.directory and old.draft.project == draft.project
      and (not draft.chat or old.draft.provider == draft.provider) and vim.api.nvim_buf_is_valid(old.composer) then
    show(old, window)
    put_back(old)
    return M.focus_composer(true)
  end
  views.draft = nil
  if back then draft = back.draft end -- with its choices
  draft.requests, draft.queue, draft.agent = {}, {}, "not_started"
  local view = create("draft", draft)
  show(view, window)
  if old then
    for _, buffer in ipairs({ old.transcript, old.composer }) do pcall(vim.api.nvim_buf_delete, buffer, { force = true }) end
  end
  put_back(view)
  M.focus_composer(true)
end

-- Show the transcript again after another buffer borrowed its window.
function M.restore()
  if active and valid(transcript_window) then
    vim.api.nvim_win_set_buf(transcript_window, active.transcript)
    vim.wo[transcript_window].winbar = ""
    update_toolbar(active)
    scroll_to_bottom(active)
  end
end

function M.on_transcript(id, changed)
  local view = views[id]
  if not view or view ~= active then return end
  if changed then update(view, changed) else render_all(view) end
  if view.agent then update_toolbar(view) end
  update_pin()
end

function M.on_state()
  if not active then return end
  if active.id and not client.state.sessions[active.id] then
    -- The session was deleted elsewhere.
    local gone = active
    M.close()
    actions.session_gone()
    return M.forget(gone.id)
  end
  local view = active
  local follow = at_bottom(view)
  render_footer(view)
  if follow then scroll_to_bottom(view) end
  update_toolbar(view)
  -- A turn has ended when there is a new answer. Its text can still be on its
  -- way in this same poll, so look once that is done.
  vim.schedule(function()
    if active ~= view or not view.answer_id or view.answer_id == view.seen_answer then return end
    view.seen_answer = view.answer_id
    if follow then show_answer(view) end
  end)
  -- Drop views of sessions that no longer exist.
  for key, view in pairs(views) do
    if view ~= active and view.id and not client.state.sessions[view.id] then M.forget(key) end
  end
end

function M.forget(id)
  local view = views[id]
  if not view or view == active then return end
  views[id] = nil
  for _, buffer in ipairs({ view.transcript, view.composer }) do pcall(vim.api.nvim_buf_delete, buffer, { force = true }) end
end

M._views = views
M._send = send
M._pin = function() return valid(pin_window) and vim.api.nvim_buf_get_lines(pin_buffer, 0, -1, false)[1] or nil end
M._pin_window = function() return pin_window end
M._answer = answer

return M
