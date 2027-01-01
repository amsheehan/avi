-- The background process. It owns every workspace and session: agent turns,
-- message queues, worktree preparation, dev servers and pull request tracking
-- all keep going while no UI is attached. UIs talk to it through M.call.
local agents = require("avi.agents")
local browser = require("avi.browser")
local cloud = require("avi.cloud")
local common = require("avi.provider.common")
local config = require("avi.config")
local devserver = require("avi.devserver")
local floats = require("avi.floats")
local git = require("avi.git")
local ide = require("avi.ide")
local names = require("avi.names")
local reviewflow = require("avi.reviewflow")
local search = require("avi.search")
local spotlight = require("avi.spotlight")
local tmux = require("avi.tmux")
local util = require("avi.util")
local worktree = require("avi.worktree")

local M = {}
local api = {}
local providers = { claude = require("avi.provider.claude"), codex = require("avi.provider.codex"),
  gemini = require("avi.provider.gemini") }

local state = { workspaces = {}, sessions = {}, projects = {} }
local rev = 1
local runtimes = {}    -- session id -> provider adapter
local transcripts = {} -- session id -> { items, index, ops, first }
local requests = {}    -- session id -> { request id -> full request }
local replays = {}     -- session id -> input to resend if resuming fails
local removing = {}    -- workspace id -> true while its archived worktree is being removed
local floating = {}    -- project id -> its floating terminals that run something; never saved
local run = vim.fn.getpid() .. "-" .. vim.uv.hrtime() -- transcript cursors mean nothing to another process
local idle_ticks = 0 -- seconds of running time since a UI last polled
local save_scheduled, loaded = false, false
local op_limit = 4000

M.idle_exit_ms = 5 * 60 * 1000
M.idle_exit_with_dev_ms = 30 * 60 * 1000

local function state_path() return util.state_dir() .. "/state.json" end
local function transcript_path(id) return util.state_dir() .. "/transcripts/" .. id .. ".jsonl" end

local function save_now()
  save_scheduled = false
  util.write_json(state_path(), state)
end

local function touch()
  rev = rev + 1
  if save_scheduled then return end
  save_scheduled = true
  vim.defer_fn(function() if save_scheduled then save_now() end end, 200)
end

-- Transcripts --------------------------------------------------------------

local function read_transcript(id)
  local data = { items = {}, index = {}, ops = {}, first = 0, counter = 0 }
  local file = io.open(transcript_path(id), "r")
  if file then
    for line in file:lines() do
      local ok, item = pcall(vim.json.decode, line, { luanil = { object = true, array = true } })
      if ok and type(item) == "table" and item.id then
        if not data.index[item.id] then
          data.items[#data.items + 1] = item
          data.index[item.id] = #data.items
        else
          data.items[data.index[item.id]] = item
        end
      end
    end
    file:close()
  end
  return data, file ~= nil
end

local function transcript(id)
  local data = transcripts[id]
  if data then return data end
  local from_disk
  data, from_disk = read_transcript(id)
  -- Index older conversations lazily, without opening every log at startup.
  local session = state.sessions[id]
  if from_disk and session and not session.delegates then
    session.delegates = agents.directory(data.items)
    touch()
  end
  transcripts[id] = data
  return data
end

local function push_op(data, op)
  data.ops[#data.ops + 1] = op
  if #data.ops > op_limit then
    local keep = {}
    local drop = #data.ops - op_limit / 2
    for index = drop + 1, #data.ops do keep[#keep + 1] = data.ops[index] end
    data.ops, data.first = keep, data.first + drop
  end
end

-- Upsert a transcript item and persist it.
local function emit(id, item)
  local data = transcript(id)
  if not item.id then
    data.counter = data.counter + 1
    item.id = "avi-" .. os.time() .. "-" .. data.counter .. "-" .. #data.items
  end
  local position = data.index[item.id]
  if position then
    -- Keep what the user decided when the provider reports the item again.
    local previous = data.items[position]
    item.time = previous.time
    for _, key in ipairs({ "answers", "answer_text", "decision" }) do
      if item[key] == nil then item[key] = previous[key] end
    end
    data.items[position] = item
  else
    item.time = os.time()
    data.items[#data.items + 1] = item
    data.index[item.id] = #data.items
  end
  item.streaming = nil
  util.append_line(transcript_path(id), vim.json.encode(item))
  push_op(data, { item = item })
  if agents.is_agent(item) then
    state.sessions[id].delegates = agents.directory(data.items)
    touch()
  end
  return item
end

local function emit_delta(id, item_id, kind, text, parent)
  local data = transcript(id)
  local position = data.index[item_id]
  if not position then
    local item = { id = item_id, type = kind, text = "", parent = parent, time = os.time(), streaming = true }
    data.items[#data.items + 1] = item
    position = #data.items
    data.index[item_id] = position
    push_op(data, { item = vim.deepcopy(item) })
  end
  local item = data.items[position]
  item.text = (item.text or "") .. text
  push_op(data, { delta = { id = item_id, text = text } })
end

-- Persist items that were still streaming when a turn stopped.
local function settle_streaming(id)
  local data = transcript(id)
  for _, item in ipairs(data.items) do
    if item.streaming then emit(id, item) end
  end
end

local function stop_delegates(session)
  for _, agent in ipairs(session.delegates or {}) do
    if agent.status == "running" then
      local data = transcript(session.id)
      local item = data.items[data.index[agent.id]]
      if item then emit(session.id, vim.tbl_extend("force", item, { status = "stopped" })) end
    end
  end
end

local function notice(id, text, level)
  return emit(id, { type = "notice", text = text, level = level })
end

-- Helpers --------------------------------------------------------------------

local function sessions_of(workspace_id)
  local list = {}
  for _, session in pairs(state.sessions) do
    if session.workspace == workspace_id then list[#list + 1] = session end
  end
  table.sort(list, function(a, b) return a.created_at < b.created_at or (a.created_at == b.created_at and a.id < b.id) end)
  return list
end

local function settings(workspace)
  return config.load(workspace.repository or workspace.dir, workspace.cwd)
end

local function fail(message) error({ avi = message }, 0) end

local function get_session(id)
  return state.sessions[id] or fail("Unknown session: " .. tostring(id))
end

local function get_workspace(id)
  return state.workspaces[id] or fail("Unknown workspace: " .. tostring(id))
end

-- Projects -------------------------------------------------------------------

-- A project is a named place to start sessions: one directory (a repository's
-- main checkout, or a plain directory), an optional base branch, and the
-- permission level last chosen in it. Several projects may share a
-- directory; every workspace belongs to one project, except the chats: those
-- belong to no project, and share one folder of their own.

local function get_project(id)
  return state.projects[id] or fail("Unknown project: " .. tostring(id))
end

local function project_number(project)
  return tonumber(project.id:match("%d+$")) or 0
end

local function new_project(dir, name, base)
  local number = 1
  for _, project in pairs(state.projects) do number = math.max(number, project_number(project) + 1) end
  local project = {
    id = "project-" .. number, name = name or vim.fs.basename(dir), dir = dir, base = base, created_at = os.time(),
  }
  state.projects[project.id] = project
  return project
end

-- The oldest project for a directory.
local function project_for(dir)
  local found
  for _, project in pairs(state.projects) do
    if project.dir == dir and (not found or project_number(project) < project_number(found)) then found = project end
  end
  return found
end

local function project_dir(directory)
  return git.repository(directory) and git.main_repository(directory) or directory
end

local function resolve_directory(directory)
  directory = util.realpath(vim.fn.fnamemodify(vim.fn.expand(directory), ":p"):gsub("/$", ""))
  if vim.fn.isdirectory(directory) ~= 1 then fail("Directory does not exist: " .. directory) end
  return directory
end

local function public_request(request)
  return {
    id = request.id, kind = request.kind, title = request.title, tool = request.tool, item = request.item,
    detail = common.trim(request.detail), questions = common.trim(request.questions), plan = request.plan,
    can_allow_session = request.kind == "approval", own = request.own, data = request.data,
  }
end

-- Questions avi asks itself, with no agent waiting for the answer. A question
-- names the step that follows it, rather than holding a function, so that it
-- is saved with its session and still works after a restart.

local answer_handlers = {} -- step -> function(session, answer, data)

function M.on_answer(step, handler) answer_handlers[step] = handler end

function M.ask(session, step, question, data)
  if session.agent == "active" then fail("The agent is still working in this session.") end
  -- Counted on the session: an id must not come back after a restart, when a
  -- UI may still show the question that had it.
  session.own_count = (session.own_count or 0) + 1
  local request = public_request({
    id = "own-" .. session.own_count, kind = "question", own = step, questions = { question }, data = data,
  })
  request.item = emit(session.id, { type = "question", questions = request.questions }).id
  table.insert(session.requests, request)
  session.unread = true
  touch()
  return request.id
end

local function withdraw_own_questions(session)
  local data = transcript(session.id)
  session.requests = vim.tbl_filter(function(request)
    if not request.own then return true end
    local item = vim.deepcopy(data.items[data.index[request.item]])
    if item then
      item.answer_text = "(not answered)"
      emit(session.id, item)
    end
    return false
  end, session.requests)
end

-- Git and pull requests ----------------------------------------------------------

local refreshing = {}

local function refresh_git(workspace, with_pr)
  if not workspace.repository or workspace.archived_at or workspace.status ~= "ready" then return end
  if refreshing[workspace.id] then
    -- State changed while a refresh was reading it: run once more afterwards.
    refreshing[workspace.id] = with_pr and "again with pr" or "again"
    return
  end
  refreshing[workspace.id] = "running"
  util.async(function()
    local ok, err = pcall(function()
      if not vim.uv.fs_stat(workspace.dir) then return end
      -- What was read while the workspace was archived or deleted says nothing
      -- about it: its directory may have gone under the commands.
      local function left() return workspace.archived_at ~= nil or state.workspaces[workspace.id] ~= workspace end
      local summary = git.summary(workspace.dir, workspace.base_ref)
      if left() then return end
      if summary.branch then workspace.branch = summary.branch end
      if not vim.deep_equal(summary, workspace.git) then
        workspace.git = summary
        touch()
      end
      local review_pr = workspace.review_pr
      if with_pr and (summary.pushed or workspace.pr or workspace.pr_error or review_pr) then
        local pr, problem = git.pull_request(workspace.dir, review_pr and review_pr.number)
        if left() then return end
        if problem then pr = workspace.pr end -- unknown for now, not gone
        if problem ~= workspace.pr_error then
          workspace.pr_error = problem
          touch()
        end
        if pr and not review_pr and pr.branch and pr.branch ~= workspace.branch then pr = nil end
        if pr and pr.state == "closed" then pr = nil end
        if not vim.deep_equal(pr, workspace.pr) then
          -- Only a pull request that avi watched go from open to merged counts:
          -- one that was merged before the session began says nothing about it.
          if pr and pr.state == "merged" and workspace.pr and workspace.pr.state == "open" then
            workspace.archive_when_idle = true
          end
          if pr and not workspace.pr then reviewflow.pull_request_appeared(workspace, pr) end
          workspace.pr = pr
          touch()
        end
      end
      if workspace.archive_when_idle and workspace.managed and settings(workspace).auto_archive_merged then
        local idle = not ide.busy(workspace.dir)
        for _, session in ipairs(sessions_of(workspace.id)) do
          if session.agent == "active" or #session.queue > 0 then idle = false end
        end
        if idle then
          -- Kept on failure (uncommitted work, say), so it is tried again later.
          local archived = pcall(api.archive, { workspace = workspace.id })
          if archived then workspace.archive_when_idle = nil end
        end
      end
    end)
    local again = refreshing[workspace.id]
    refreshing[workspace.id] = nil
    if again ~= "running" and state.workspaces[workspace.id] == workspace then
      refresh_git(workspace, again == "again with pr")
    end
    if not ok then vim.notify("avi: git refresh failed: " .. tostring(type(err) == "table" and err.avi or err)) end
  end)
end

-- Spotlight ---------------------------------------------------------------------

local syncing = {}

-- Bring spotlighted main checkouts up to the commits of their workspaces.
local function spotlight_sync(only)
  for repository, record in pairs(state.spotlights or {}) do
    local workspace = state.workspaces[record.workspace]
    if workspace and not record.paused and not syncing[repository] and (not only or only == workspace.id) then
      syncing[repository] = true
      util.async(function()
        local ok, result, why = pcall(spotlight.sync, repository, workspace.dir, record)
        syncing[repository] = nil
        if state.spotlights[repository] ~= record then return end
        if not ok or not result then
          record.paused, record.error = true, ok and why or tostring(result)
          touch()
        elseif result == "synced" then
          touch()
        end
      end)
    end
  end
end

-- Returns false and a reason when the main checkout could not be restored.
-- `resolve` says what to do with local edits in the main checkout; the
-- third result tells that they are the reason.
local function spotlight_stop(repository, resolve)
  local record = state.spotlights and state.spotlights[repository]
  if not record then return true end
  if syncing[repository] then return false, "Spotlight is updating your main checkout. Try again in a moment." end
  local ok, note, dirty = spotlight.stop(repository, record, resolve)
  if not ok then return false, note, dirty end
  state.spotlights[repository] = nil
  touch()
  return true, note
end

-- Dev servers ------------------------------------------------------------------

devserver.on_change = function(key)
  local workspace = state.workspaces[key]
  if not workspace or workspace.archived_at then return end
  workspace.dev = devserver.get(key)
  touch()
end

local function dev_start(workspace)
  if workspace.untrusted then return false, "This workspace holds someone else's code, so avi does not run it." end
  local command = settings(workspace).dev
  if not command then return false, "No dev command. Set \"dev\" in .avi.json or ~/.config/avi/config.json." end
  if workspace.status ~= "ready" then return false, "The workspace is still being prepared." end
  workspace.dev_stopped = nil
  -- Keep the number of running servers bounded: stop the least recently opened.
  local limit = tonumber(settings(workspace).max_dev_servers) or 3
  local live = {}
  for id, other in pairs(state.workspaces) do
    if id ~= workspace.id and devserver.is_live(id) then live[#live + 1] = other end
  end
  table.sort(live, function(a, b) return (a.opened_at or 0) < (b.opened_at or 0) end)
  for index = 1, #live - limit + 1 do devserver.stop(live[index].id) end
  devserver.start(workspace.id, { command = command, cwd = workspace.cwd })
  return true
end

local function dev_autostart(workspace)
  if workspace.status ~= "ready" or workspace.archived_at or not workspace.managed then return end
  -- A server that was stopped to make room comes back; one that crashed or
  -- that the user stopped does not.
  local existing = devserver.get(workspace.id)
  if workspace.dev_stopped or devserver.is_live(workspace.id) or (existing and existing.status == "failed") then return end
  local loaded_settings = settings(workspace)
  if loaded_settings.dev and loaded_settings.dev_autostart then dev_start(workspace) end
end

-- Turns --------------------------------------------------------------------------

local drain

local function runtime_for(session)
  local runtime = runtimes[session.id]
  if runtime then return runtime end
  local provider = providers[session.provider] or fail("Unknown provider: " .. tostring(session.provider))
  local id = session.id
  local hooks = {}
  -- A process that outlives its deleted session must not write anything back.
  local function alive() return state.sessions[id] == session end
  function hooks.item(item) if alive() then emit(id, item) end end
  function hooks.delta(item_id, kind, text, parent)
    if alive() then emit_delta(id, item_id, kind, text, parent) end
  end
  function hooks.request(request)
    if not alive() then return end
    requests[id] = requests[id] or {}
    requests[id][request.id] = request
    table.insert(session.requests, public_request(request))
    session.unread = true
    touch()
  end
  function hooks.resolved(request_id)
    if requests[id] then requests[id][request_id] = nil end
    session.requests = vim.tbl_filter(function(request) return request.id ~= request_id end, session.requests)
    touch()
  end
  function hooks.session(patch)
    if patch.tool_session_id ~= nil then session.tool_session_id = patch.tool_session_id or nil end
    if patch.codex_instructions ~= nil then session.codex_instructions = patch.codex_instructions or nil end
    if patch.mode then session.mode = patch.mode end
    if patch.usage then session.usage = patch.usage end
    if patch.usage_delta then
      session.usage = session.usage or { input = 0, output = 0, cache_read = 0, cache_write = 0 }
      for key, value in pairs(patch.usage_delta) do session.usage[key] = (session.usage[key] or 0) + value end
    end
    if patch.cost_delta then session.cost = (session.cost or 0) + patch.cost_delta end
    if patch.context_tokens then session.context_tokens = patch.context_tokens end
    if patch.context_window then session.context_window = patch.context_window end
    if patch.title then M.set_title(session, patch.title) end
    touch()
  end
  function hooks.done(result) M.turn_done(session, result) end
  function hooks.suggestion(text)
    if not alive() or session.agent == "active" then return end
    session.suggestion = vim.trim((text:gsub("%s+", " ")))
    touch()
  end
  runtime = provider.new(session, hooks)
  runtimes[id] = runtime
  return runtime
end

-- A title from the agent names the session, its workspace and its branch,
-- unless the user already chose a name.
function M.set_title(session, title)
  title = vim.trim(title:gsub("%s+", " ")):sub(1, 80)
  if title == "" then return end
  if not session.renamed then session.name = title end
  local workspace = state.workspaces[session.workspace]
  if not workspace or workspace.renamed or session.review_role then return end
  if workspace.titled_by and workspace.titled_by ~= session.id then return end
  workspace.titled_by, workspace.name = session.id, title
  if workspace.managed and not workspace.branch_named and workspace.status == "ready" then
    workspace.branch_named = true
    local slug = names.slugify(title)
    if slug ~= "" then
      util.async(function()
        workspace.branch = worktree.rename_branch(workspace.dir, "avi/" .. workspace.slug .. "-" .. slug)
          or workspace.branch
        touch()
        refresh_git(workspace) -- one that is running may have read the old name
      end)
    end
  end
end

-- The providers that can be told to leave out a checkout's own configuration,
-- which can name programs to run. No other provider runs on someone else's code.
local leaves_out_configuration = { claude = true, codex = true }

-- Tell the session where it runs and whose code is there. Returns why its
-- provider must not run there, if so.
local function place(session, workspace)
  session.cwd = workspace.cwd
  session.untrusted, session.untrusted_dir = workspace.untrusted, workspace.untrusted and workspace.dir or nil
  if session.untrusted and not leaves_out_configuration[session.provider] then
    return "avi cannot stop " .. session.provider:gsub("^%l", string.upper)
      .. " from loading this code's own configuration. Use Claude or Codex here."
  end
end

-- A message may carry a `mode` for its session.
local function start_turn(session, message, is_retry)
  local workspace = state.workspaces[session.workspace]
  local mode, unsaved = message.mode or session.mode, reviewflow.holds_commits(session) or nil
  if mode ~= session.mode or unsaved ~= session.unsaved then
    session.mode, session.unsaved = mode, unsaved
    if runtimes[session.id] then
      -- A process that is already running may have been told these when it started.
      runtimes[session.id]:close()
      runtimes[session.id] = nil
    end
  end
  local runtime = runtime_for(session)
  withdraw_own_questions(session)
  local input = { text = message.text or "", parts = message.parts }
  if is_retry then
    -- The message being retried is already in the transcript: leave it out.
    local earlier = vim.list_extend({}, transcript(session.id).items)
    for index = #earlier, 1, -1 do
      if earlier[index].type == "user" then
        table.remove(earlier, index)
        break
      end
    end
    input.history = common.history(earlier)
  elseif not session.tool_session_id then
    input.history = common.history(transcript(session.id).items)
  end
  if not is_retry then
    emit(session.id, { type = "user", text = message.text or "", attachments = message.labels })
    session.last_user_message_at = os.time()
    if not session.name_set then
      session.name_set = true
      local first = vim.trim((message.text or ""):match("^[^\n]*") or "")
      if first ~= "" and not session.renamed then
        session.name = first:sub(1, 80)
        if workspace and not workspace.renamed and not workspace.titled_by then workspace.name = session.name end
      end
    end
  end
  local refusal = place(session, workspace)
  local loaded_settings = settings(workspace)
  session.suggestions = loaded_settings.suggestions
  if workspace.managed then
    session.autosave = session.mode ~= "ask" and not session.unsaved and not workspace.untrusted
      and loaded_settings.autosave or nil
    -- Codex may write there, and so plant a hook. avi makes no commits in someone else's code.
    session.git_dir = not workspace.untrusted and workspace.git_dir or nil
  end
  local told = session.instructions
  session.instructions = common.instructions({
    autosave = workspace.managed and session.autosave or nil, base = workspace.managed and workspace.base or nil,
    browser = browser.instructions(workspace.id),
  })
  if told and told ~= session.instructions then
    -- Reopen to set the thread's instructions for future context rebuilds.
    runtime:close()
    runtimes[session.id] = nil
    runtime = runtime_for(session)
  end
  session.agent, session.started_at, session.error = "active", os.time(), nil
  session.interrupting, session.suggestion = nil, nil
  replays[session.id] = not is_retry and message or nil
  touch()
  -- A turn that cannot start must still end, or the session stays "active".
  local called, ok, err
  if refusal then
    called, ok, err = true, false, refusal
  else
    called, ok, err = pcall(runtime.send, runtime, input)
  end
  if not called then ok, err = false, tostring(ok) end
  if not ok then M.turn_done(session, { status = "failed", error = err }) end
end

-- A permission level chosen during a turn applies from the end of it.
local function apply_next_permission(session)
  if not session.next_permission then return end
  session.permission, session.next_permission = session.next_permission, nil
  if runtimes[session.id] then
    -- The next turn starts the provider again with the new setting.
    runtimes[session.id]:close()
    runtimes[session.id] = nil
  end
end

function M.turn_done(session, result)
  if not state.sessions[session.id] then return end
  settle_streaming(session.id)
  stop_delegates(session)
  local replay = replays[session.id]
  replays[session.id] = nil
  if result.resume_failed and replay then
    -- The CLI lost its conversation: run the same message again with the
    -- transcript replayed as context.
    notice(session.id, "The previous " .. session.provider .. " conversation could not be resumed. Replaying the transcript as context.")
    return start_turn(session, replay, true)
  end
  session.requests, requests[session.id] = {}, nil
  session.started_at, session.last_message_at = nil, os.time()
  session.idle_since = vim.uv.now()
  -- The message that was to take this turn over may have been removed since.
  local steering = session.steering and #session.queue > 0
  session.steering = nil
  if result.status == "done" then
    session.agent = "done"
  elseif result.status == "interrupted" then
    session.agent = "stopped"
    if not steering then notice(session.id, "Interrupted") end
  else
    session.agent, session.error = "failed", result.error
    notice(session.id, result.error or "The turn failed.", "error")
  end
  session.unread = true
  apply_next_permission(session)
  local data = transcript(session.id)
  for index = #data.items, 1, -1 do
    local item = data.items[index]
    if item.type == "assistant" and not item.parent then
      session.preview = vim.trim(item.text):match("^[^\n]*"):sub(1, 200)
      break
    end
  end
  touch()
  local workspace = state.workspaces[session.workspace]
  if workspace then
    refresh_git(workspace, true)
    spotlight_sync(workspace.id)
  end
  -- Before the queue, so that a message waiting there does not hide what ended.
  if not steering then reviewflow.turn_done(session, result.status) end
  if result.status == "done" or steering then drain(session) end
end

-- Send the next queued message, if the session is free to take one.
drain = function(session)
  if state.sessions[session.id] ~= session then return end -- deleted meanwhile
  local workspace = state.workspaces[session.workspace]
  if not workspace or workspace.status ~= "ready" or workspace.archived_at then return end
  if session.kind ~= "chat" or session.agent == "active" or #session.queue == 0 then return end
  local message = table.remove(session.queue, 1)
  touch()
  start_turn(session, message)
end

-- Workspaces ------------------------------------------------------------------

local function run_setup(workspace)
  if workspace.untrusted then return end
  local command = settings(workspace).setup
  if not command or not workspace.managed then return end
  workspace.setup = { status = "running", command = command }
  touch()
  local log = util.state_dir() .. "/logs/" .. workspace.id .. "/setup.log"
  util.mkdir(vim.fs.dirname(log))
  local result = util.exec({ "/bin/sh", "-c", "exec > " .. vim.fn.shellescape(log) .. " 2>&1; " .. command },
    { cwd = workspace.cwd, timeout = 10 * 60 * 1000 })
  if result.ok then
    workspace.setup = { status = "completed", command = command, log = log }
  else
    workspace.setup = {
      status = "failed", command = command, log = log,
      error = "Setup exited with status " .. tostring(result.code) .. ". See " .. log,
    }
    for _, session in ipairs(sessions_of(workspace.id)) do
      if session.kind == "chat" then notice(session.id, "Setup failed: " .. command .. "\nLog: " .. log, "error") end
    end
  end
  touch()
end

local function prepare(workspace, options)
  options = options or {}
  local ok, err = pcall(function()
    local loaded_settings = settings(workspace)
    if workspace.managed and not (workspace.dir and vim.uv.fs_stat(workspace.dir)) then
      local checkout = workspace.checkout or {}
      local tree, create_error = worktree.create({
        repository = workspace.repository, slug = workspace.slug,
        base = options.ref or workspace.base or loaded_settings.base,
        branch = checkout.branch, detach = checkout.detach,
        copy = not workspace.untrusted and loaded_settings.copy, hooks = not workspace.untrusted,
        fetch = options.ref == nil,
      })
      if not tree then fail(create_error) end
      workspace.dir, workspace.branch = tree.path, tree.branch
      workspace.git_dir = git.common_dir(tree.path)
      workspace.cwd = workspace.relative and (tree.path .. "/" .. workspace.relative) or tree.path
      -- The subdirectory avi was started in may not exist on the base branch.
      if vim.fn.isdirectory(workspace.cwd) ~= 1 then workspace.cwd = tree.path end
      if not options.ref then workspace.base, workspace.base_ref = tree.base, tree.base_ref end
      workspace.warning = tree.warning
      for _, session in ipairs(tree.warning and sessions_of(workspace.id) or {}) do
        if session.kind == "chat" then notice(session.id, tree.warning) end
      end
    elseif workspace.repository and not workspace.base_ref then
      workspace.branch = git.current_branch(workspace.dir)
      workspace.base_ref, workspace.base = git.resolve_base(workspace.repository, workspace.base or loaded_settings.base)
    end
    touch()
    run_setup(workspace)
  end)
  if not state.workspaces[workspace.id] then return end
  if ok then
    workspace.status, workspace.error = "ready", nil
  else
    workspace.status = "failed"
    workspace.error = type(err) == "table" and err.avi or tostring(err)
    for _, session in ipairs(sessions_of(workspace.id)) do
      if session.kind == "chat" then notice(session.id, "Could not prepare the workspace: " .. workspace.error, "error") end
    end
  end
  touch()
  if not ok then return reviewflow.preparation_failed(workspace) end
  refresh_git(workspace, true)
  dev_autostart(workspace)
  for _, session in ipairs(sessions_of(workspace.id)) do drain(session) end
end

local function new_session(workspace, params)
  local loaded_settings = settings(workspace)
  local number = (workspace.session_count or 0) + 1
  workspace.session_count = number
  local kind = params.kind or "chat"
  local provider = params.provider or loaded_settings.provider
  local configured = provider == loaded_settings.provider -- the model is that agent's, and means nothing to another
  local session = {
    id = workspace.id .. "-s" .. number, workspace = workspace.id, kind = kind,
    provider = provider,
    model = params.model or configured and loaded_settings.model or "",
    effort = params.effort or configured and loaded_settings.effort or "",
    mode = params.mode or "code",
    permission = params.permission or (state.projects[workspace.project] or {}).permission or loaded_settings.permission,
    name = params.name or (kind == "terminal" and "Terminal" or "New session"), renamed = params.name ~= nil or nil,
    agent = "not_started", requests = {}, queue = {}, created_at = os.time(), cwd = workspace.cwd,
  }
  if kind == "chat" and not providers[session.provider] then fail("Unknown provider: " .. tostring(session.provider)) end
  if workspace.untrusted and session.permission == "auto" then session.permission = "edits" end
  state.sessions[session.id] = session
  return session
end

local function terminal_argv(session, command)
  if providers[session.provider] then
    local workspace = state.workspaces[session.workspace]
    -- An agent's own screen follows the user's configuration, which may allow
    -- everything, and avi cannot restrict it reliably.
    if workspace.untrusted then
      fail("This workspace holds someone else's code, so avi does not start an agent's own terminal in it. "
        .. "Use a chat instead.")
    end
    place(session, workspace)
    local argv = { vim.fn.exepath(common.command(session.provider)) }
    if argv[1] == "" then fail("Executable is unavailable: " .. common.command(session.provider)) end
    if session.model ~= "" then vim.list_extend(argv, { "--model", session.model }) end
    if session.effort ~= "" then
      if session.provider ~= "codex" then
        vim.list_extend(argv, { "--effort", session.effort })
      elseif session.effort:match("^[%w_]+$") then
        vim.list_extend(argv, { "-c", 'model_reasoning_effort="' .. session.effort .. '"' })
      end
    end
    return argv
  elseif command and vim.trim(command) ~= "" then
    return { "/bin/sh", "-c", command }
  end
  return { vim.env.SHELL or "/bin/sh", "-l" }
end

local function stop_session(session)
  local runtime = runtimes[session.id]
  if runtime then
    runtime:close()
    runtimes[session.id] = nil
  end
  if session.kind == "terminal" then tmux.kill(session.id) end
  if session.agent == "active" then session.agent = "stopped" end
  stop_delegates(session)
  withdraw_own_questions(session)
  session.requests, requests[session.id], replays[session.id] = {}, nil, nil
end

local function forget_session(session)
  stop_session(session)
  state.sessions[session.id] = nil
  transcripts[session.id] = nil
  os.remove(transcript_path(session.id))
end

-- API ----------------------------------------------------------------------------

local running_version

function api.chat_search(params)
  local match = search.matcher(params.query)
  local sessions, results = {}, {}
  for _, session in pairs(state.sessions) do
    local workspace = state.workspaces[session.workspace]
    if session.kind == "chat" and session.provider == params.provider and workspace and workspace.chat then
      sessions[#sessions + 1] = session
    end
  end
  local function latest(session)
    return math.max(session.created_at or 0, session.last_message_at or 0, session.last_user_message_at or 0)
  end
  table.sort(sessions, function(a, b)
    if latest(a) ~= latest(b) then return latest(a) > latest(b) end
    return a.id < b.id
  end)
  local function add(session, item, preview)
    if not preview then return end
    results[#results + 1] = { session = session.id, name = session.name, item = item, preview = preview }
  end
  for _, session in ipairs(sessions) do
    if #results >= 200 then break end
    add(session, nil, match(session.name))
    local items = (transcripts[session.id] or read_transcript(session.id)).items
    for index = #items, 1, -1 do
      if #results >= 200 then break end
      local item = items[index]
      if not item.parent and (item.type == "user" or item.type == "assistant") then
        add(session, item.id, match(item.text))
      end
    end
  end
  return results
end

function api.hello()
  return { version = running_version or M.version(), pid = vim.fn.getpid() }
end

-- Changed state and new transcript operations since the client's cursors.
function api.poll(params)
  idle_ticks = 0
  local result = { rev = rev, run = run }
  if params.rev ~= rev then
    result.terminals = next(floating) and floating or nil
    result.state = state
    if not next(state.workspaces) then
      result.state = { workspaces = vim.empty_dict(), sessions = vim.empty_dict(), projects = state.projects }
    end
  end
  for id, cursor in pairs(params.cursors or {}) do
    if state.sessions[id] then
      local data = transcript(id)
      local last = data.first + #data.ops
      if cursor == vim.NIL or type(cursor) ~= "number" or cursor < data.first or cursor > last then
        result.transcripts = result.transcripts or {}
        result.transcripts[id] = { reset = true, items = data.items, cursor = last }
      elseif cursor < last then
        local ops = {}
        for index = cursor - data.first + 1, #data.ops do ops[#ops + 1] = data.ops[index] end
        result.transcripts = result.transcripts or {}
        result.transcripts[id] = { ops = ops, cursor = last }
      end
    end
  end
  return result
end

local function is_untrusted_directory(directory)
  for _, workspace in pairs(state.workspaces) do
    if workspace.untrusted and workspace.dir and util.realpath(workspace.dir) == util.realpath(directory) then
      return true
    end
  end
  return false
end

-- Create a workspace with its first session, optionally with a first prompt.
-- `checkout` ({ branch } or { detach }) puts its worktree on existing code
-- instead of a new branch. `untrusted` marks code someone else wrote: avi
-- copies nothing into that worktree and runs none of its commands.
function api.start(params)
  local project = params.project and get_project(params.project)
  local directory = params.chat and util.chats_dir()
    or resolve_directory(params.directory or (project and project.dir) or ".")
  local toplevel = not params.chat and git.repository(directory) or nil
  local repository = toplevel and git.main_repository(directory) or nil
  if project and project.dir ~= (repository or directory) then
    fail(directory .. " is not in the project " .. project.name .. ".")
  end
  if not params.chat then
    project = project or project_for(repository or directory) or new_project(repository or directory)
  end
  local loaded_settings = config.load(repository or directory)
  -- A permission level chosen for a new session becomes the project's.
  if project and params.permission and not params.forked_from
      and params.permission ~= (project.permission or loaded_settings.permission) then
    project.permission = params.permission
  end
  local managed = repository ~= nil
    and (params.checkout ~= nil or params.worktree == nil and loaded_settings.worktree or params.worktree == true)
  local used = {}
  for id in pairs(state.workspaces) do used[id] = true end
  local slug = repository and worktree.new_slug(repository, used) or names.pick(used)
  local workspace = {
    id = slug, slug = slug, name = params.name or slug, renamed = params.name ~= nil or nil,
    project = project and project.id, chat = params.chat and true or nil, repository = repository, managed = managed or nil,
    base = params.base or (project and project.base), base_ref = params.base_ref,
    forked_from = params.forked_from, status = "preparing", created_at = os.time(), opened_at = os.time(),
    checkout = params.checkout, untrusted = params.untrusted, review_pr = params.review_pr,
    branch_named = params.checkout and true or nil, -- a title must not rename a branch that was already there
  }
  if managed then
    if toplevel ~= directory and vim.startswith(directory, toplevel .. "/") then
      workspace.relative = directory:sub(#toplevel + 2)
    end
  else
    workspace.dir, workspace.cwd = toplevel or directory, directory
    workspace.untrusted = workspace.untrusted or is_untrusted_directory(workspace.dir) or nil
  end
  state.workspaces[slug] = workspace
  local session = new_session(workspace, params)
  if params.kind == "terminal" then session.command = params.command end
  if params.text and vim.trim(params.text) ~= "" or (params.parts and #params.parts > 0) then
    table.insert(session.queue, { text = params.text or "", parts = params.parts, labels = params.labels })
    -- Named after the prompt right away, rather than only once the turn starts.
    local first = vim.trim((params.text or ""):match("^[^\n]*") or "")
    if first ~= "" and not params.name and session.kind == "chat" then
      session.name, session.name_set, workspace.name = first:sub(1, 80), true, first:sub(1, 80)
    end
  end
  touch()
  util.async(function()
    prepare(workspace, { ref = params.ref })
    if session.kind == "terminal" and workspace.status == "ready" and state.sessions[session.id] then
      local ok, err = pcall(function()
        local created, why = tmux.create(session.id, workspace.cwd, terminal_argv(session, session.command))
        if not created then fail(why) end
      end)
      if not ok then
        vim.notify("avi: " .. (type(err) == "table" and err.avi or tostring(err)))
        pcall(api.delete, { workspace = workspace.id, force = true })
      else
        session.agent = "active"
      end
      touch()
    end
  end)
  return { workspace = workspace.id, session = session.id }
end

-- Add a session to an existing workspace.
function api.session_create(params)
  local workspace = get_workspace(params.workspace)
  if workspace.archived_at then fail("The workspace is archived.") end
  local session = new_session(workspace, params)
  if session.kind == "terminal" then
    if workspace.status ~= "ready" then
      state.sessions[session.id] = nil
      fail("The workspace is still being prepared.")
    end
    local ok, err = pcall(function()
      local created, why = tmux.create(session.id, workspace.cwd, terminal_argv(session, params.command))
      if not created then fail(why) end
    end)
    if not ok then
      state.sessions[session.id] = nil
      error(err, 0)
    end
    session.agent, session.command = "active", params.command
  else
    local source = params.source and state.sessions[params.source]
    if source then
      -- Carry the conversation over as context for the new session.
      for _, item in ipairs(transcript(source.id).items) do
        if item.type == "user" or item.type == "assistant" then emit(session.id, vim.deepcopy(item)) end
      end
    end
    if params.text and vim.trim(params.text) ~= "" then
      table.insert(session.queue, { text = params.text, parts = params.parts, labels = params.labels })
    end
  end
  touch()
  drain(session)
  return { session = session.id }
end

function api.send(params)
  local session = get_session(params.session)
  if session.kind ~= "chat" then fail("Not a chat session.") end
  local workspace = get_workspace(session.workspace)
  if workspace.archived_at then fail("The workspace is archived.") end
  local message = { text = params.text or "", parts = params.parts, labels = params.labels }
  local runtime = runtimes[session.id]
  if session.agent == "active" and session.interrupting and (params.steer or not session.steering) then
    -- The turn is already being stopped: run this message as soon as it has.
    table.insert(session.queue, 1, message)
    session.steering = true
    touch()
    return { steered = true }
  end
  local pending = session.requests[1]
  if pending and runtime and session.agent == "active" then
    -- A message while the agent waits on a request answers it in words.
    emit(session.id, { type = "user", text = message.text, attachments = message.labels })
    api.respond({ session = session.id, request = pending.id, response = { message = message.text } })
    return { answered = pending.id }
  end
  if session.agent == "active" and params.steer and runtime then
    runtime:steer(message, function(ok)
      if state.sessions[session.id] ~= session then return end
      if ok then
        emit(session.id, { type = "user", text = message.text, attachments = message.labels })
      elseif session.agent ~= "active" then
        -- The turn ended before the steer landed: just run the message.
        table.insert(session.queue, 1, message)
        touch()
        drain(session)
      else
        -- No native steering: stop the turn and run this message next.
        table.insert(session.queue, 1, message)
        session.steering = true
        touch()
        runtime:interrupt()
      end
    end)
    return { steered = true }
  end
  -- A queue held by an interrupt or a failure does not hold back a new message.
  -- Before the first turn it holds the opening prompt, which does go first.
  local opening = session.agent == "not_started" and #session.queue > 0
  if session.agent == "active" or workspace.status ~= "ready" or opening then
    table.insert(session.queue, message)
    touch()
    if session.agent ~= "active" then drain(session) end
    return { queued = #session.queue }
  end
  start_turn(session, message)
  return { started = true }
end

function api.queue_set(params)
  local session = get_session(params.session)
  local queue = {}
  for _, message in ipairs(params.queue or {}) do
    if type(message.text) == "string" then
      queue[#queue + 1] = { text = message.text, parts = message.parts, labels = message.labels }
    end
  end
  session.queue = queue
  touch()
  local workspace = state.workspaces[session.workspace]
  if workspace then reviewflow.queue_changed(workspace) end
  return true
end

-- Send one queued message right now, interrupting the running turn.
function api.queue_steer(params)
  local session = get_session(params.session)
  local message = table.remove(session.queue, params.index or 1)
  if not message then fail("No such queued message.") end
  touch()
  if session.agent ~= "active" then
    table.insert(session.queue, 1, message)
    drain(session)
    return true
  end
  return api.send({ session = session.id, text = message.text, parts = message.parts, labels = message.labels, steer = true })
end

function api.interrupt(params)
  local session = get_session(params.session)
  local runtime = runtimes[session.id]
  if runtime and session.agent == "active" then
    session.interrupting = true
    runtime:interrupt()
  end
  return true
end

function api.respond(params)
  local session = get_session(params.session)
  local own = vim.tbl_filter(function(pending) return pending.own and pending.id == params.request end, session.requests)[1]
  local request = own or requests[session.id] and requests[session.id][params.request]
  local runtime = runtimes[session.id]
  if not request or not (own or runtime) then fail("That request is no longer pending.") end
  local response = params.response or {}
  local handler = own and (answer_handlers[own.own]
    or fail("avi no longer knows what follows this question. Send a message to continue without it."))
  if not own then
    if not runtime:respond(request, response) then fail("Could not deliver the response.") end
    requests[session.id][request.id] = nil
  end
  session.requests = vim.tbl_filter(function(pending) return pending.id ~= request.id end, session.requests)
  local data = transcript(session.id)
  local item = request.item and data.index[request.item] and vim.deepcopy(data.items[data.index[request.item]])
  if request.kind == "question" then
    if item then
      item.answers, item.answer_text = response.answers, response.message
      emit(session.id, item)
    end
  elseif request.kind == "plan" then
    if item then
      item.decision = response.decision == "approve" and "approved" or "revise"
      emit(session.id, item)
    end
  elseif response.decision ~= "allow" and response.decision ~= "allow_session" then
    local what = request.detail and (request.detail.command or request.detail.file_path) or request.title
    notice(session.id, "Declined: " .. tostring(what or "request"))
  end
  touch()
  if own then
    handler(session, response.answers and response.answers[own.questions[1].question] or response.message, own.data)
  end
  return true
end

-- Approve a plan by implementing it in a fresh session of the same workspace.
function api.plan_new_session(params)
  local session = get_session(params.session)
  local request = requests[session.id] and requests[session.id][params.request]
  if not request or request.kind ~= "plan" then fail("That plan is no longer pending.") end
  local plan = request.plan or ""
  local runtime = runtimes[session.id]
  if runtime then runtime:interrupt() end
  -- Each chat has a workspace of its own, so that it can be deleted alone.
  local chat = get_workspace(session.workspace).chat
  return (chat and api.start or api.session_create)({
    chat = chat, workspace = session.workspace, provider = session.provider, model = session.model, effort = session.effort,
    permission = session.permission, mode = "code", text = "Implement the following plan:\n\n" .. plan,
  })
end

function api.session_update(params)
  local session = get_session(params.session)
  local fields = params.fields or {}
  if fields.permission == "auto" and (state.workspaces[session.workspace] or {}).untrusted then
    fail("Full auto is off in a workspace that holds someone else's code.")
  end
  if fields.permission == "auto" and session.never_auto then
    fail("Full auto is off for the reviewer of someone else's pull request.")
  end
  if fields.name then
    session.name, session.renamed = vim.trim(fields.name), true
  end
  local changed = false
  local waiting = session.agent == "active" and fields.permission ~= nil
  if fields.permission ~= nil and (waiting or fields.permission ~= session.permission) then
    -- The project remembers it for its next sessions.
    local project = state.projects[(state.workspaces[session.workspace] or {}).project or ""]
    if project then project.permission = fields.permission end
  end
  if waiting then
    -- Mid-turn: the running turn keeps its level, the next one gets this.
    session.next_permission = fields.permission ~= session.permission and fields.permission or nil
  end
  for _, key in ipairs({ "provider", "model", "effort", "mode", "permission" }) do
    if fields[key] ~= nil and fields[key] ~= session[key] and not (waiting and key == "permission") then
      if session.agent == "active" then fail("Wait for the current turn to finish.") end
      if key == "provider" then
        if not providers[fields.provider] then fail("Unknown provider: " .. tostring(fields.provider)) end
        session.tool_session_id = nil
      end
      session[key] = fields[key]
      changed = true
    end
  end
  if changed and runtimes[session.id] then
    -- The next turn starts the provider again with the new settings.
    runtimes[session.id]:close()
    runtimes[session.id] = nil
  end
  if fields.unread ~= nil then session.unread = fields.unread or nil end
  if fields.pinned ~= nil then session.pinned_at = fields.pinned and (session.pinned_at or os.time()) or nil end
  touch()
  return true
end

-- The user signed in to an agent. Its running processes still know the old
-- sign-in, so the next message starts them again.
function api.signed_in(params)
  for id, session in pairs(state.sessions) do
    if runtimes[id] and session.provider == params.provider and session.agent ~= "active" then
      runtimes[id]:close()
      runtimes[id] = nil
    end
  end
  return true
end

function api.workspace_update(params)
  local workspace = get_workspace(params.workspace)
  local fields = params.fields or {}
  if fields.name then workspace.name, workspace.renamed = vim.trim(fields.name), true end
  touch()
  return true
end

function api.project_create(params)
  local directory = resolve_directory(params.directory or ".")
  local name = vim.trim(params.name or "")
  local base = vim.trim(params.base or "")
  local project = new_project(project_dir(directory), name ~= "" and name or nil, base ~= "" and base or nil)
  touch()
  return { project = project.id }
end

-- The project a new session in this directory would join, if there is one yet.
function api.project_for(params)
  local project = project_for(project_dir(resolve_directory(params.directory or ".")))
  return { project = project and project.id }
end

function api.project_update(params)
  local project = get_project(params.project)
  local fields = params.fields or {}
  if fields.name and vim.trim(fields.name) ~= "" then project.name = vim.trim(fields.name) end
  -- An empty base goes back to the repository's own default.
  if fields.base then project.base = vim.trim(fields.base) ~= "" and vim.trim(fields.base) or nil end
  touch()
  return true
end

-- A project with active workspaces cannot be deleted. Archived ones are only
-- deleted with it when the caller says so with `archived`.
function api.project_delete(params)
  local project = get_project(params.project)
  local active, archived = 0, {}
  for _, workspace in pairs(state.workspaces) do
    if workspace.project == project.id then
      if workspace.archived_at then archived[#archived + 1] = workspace.id else active = active + 1 end
    end
  end
  if active > 0 then
    fail(project.name .. " still has " .. active .. (active == 1 and " active workspace" or " active workspaces")
      .. ". Archive or delete them first.")
  end
  if #archived > 0 and not params.archived then
    fail(project.name .. " still has " .. #archived .. (#archived == 1 and " archived workspace" or " archived workspaces")
      .. ". Delete them first.")
  end
  for _, id in ipairs(archived) do api.delete({ workspace = id }) end
  state.projects[project.id] = nil
  -- Another project may have the same folder, and so the same terminals.
  if tmux.available() and not project_for(project.dir) then floats.kill(floats.name(project.dir)) end
  touch()
  return true
end

-- The UI is showing this workspace: mark it used and make sure its dev server runs.
function api.open(params)
  local workspace = get_workspace(params.workspace)
  workspace.opened_at = os.time()
  if params.session and state.sessions[params.session] then state.sessions[params.session].unread = nil end
  touch()
  dev_autostart(workspace)
  refresh_git(workspace, true)
  return true
end

function api.refresh(params)
  refresh_git(get_workspace(params.workspace), true)
  return true
end

function api.dev(params)
  local workspace = get_workspace(params.workspace)
  if params.action == "stop" then
    workspace.dev_stopped = true
    devserver.stop(workspace.id)
  else
    local ok, err = dev_start(workspace)
    if not ok then fail(err) end
  end
  touch()
  return true
end

function api.browser_open(params)
  local workspace = get_workspace(params.workspace)
  local ok, message = browser.open(browser.name(workspace.id), params.url or (workspace.dev and workspace.dev.url))
  return { opened = ok, message = message }
end

-- Show this workspace's commits in the repository's main checkout, or stop
-- doing so if it is already the one shown.
function api.spotlight(params)
  local workspace = get_workspace(params.workspace)
  if not workspace.managed or workspace.status ~= "ready" or workspace.archived_at then
    fail("Spotlight needs a workspace with its own worktree.")
  end
  -- The dev server the user runs there, and avi's own settings, would come from it.
  if workspace.untrusted then
    fail("This workspace holds someone else's code, so avi does not show it in your main checkout.")
  end
  local resolve = params.resolve
  if resolve ~= nil and not vim.tbl_contains({ "stash", "carry", "discard" }, resolve) then
    fail("Unknown way to resolve changes: " .. tostring(resolve))
  end
  -- The UI offers the choices when local edits in the main checkout are in the way.
  local function refuse(why, dirty) error({ avi = why, main_dirty = dirty or nil }, 0) end
  state.spotlights = state.spotlights or {}
  local repository = workspace.repository
  if syncing[repository] then fail("Spotlight is updating your main checkout. Try again in a moment.") end
  local record = state.spotlights[repository]
  if record and record.workspace == workspace.id and not record.paused then
    local ok, note, dirty = spotlight_stop(repository, resolve)
    if not ok then refuse(note, dirty) end
    return { spotlight = false, note = note }
  end
  -- Reuse the way home only if the checkout is still where Spotlight left it.
  -- (On a branch the user chose, that branch becomes the new way home.)
  if record and git.current_branch(repository) then record = nil end
  local started, note, dirty = spotlight.start(repository, workspace.dir, record, resolve)
  if not started then refuse(note, dirty) end
  started.workspace, started.paused, started.error = workspace.id, nil, nil
  state.spotlights[repository] = started
  touch()
  return { spotlight = true, note = note }
end

-- Run preparation again after a failure, or just the setup command.
function api.retry(params)
  local workspace = get_workspace(params.workspace)
  if workspace.status == "preparing" or (workspace.setup and workspace.setup.status == "running") then
    fail("The workspace is already being prepared.")
  end
  if workspace.status == "failed" then
    workspace.status, workspace.error = "preparing", nil
    touch()
    util.async(function() prepare(workspace) end)
  else
    util.async(function()
      run_setup(workspace)
      dev_autostart(workspace)
    end)
  end
  return true
end

local function has_conversation(workspace)
  for _, session in ipairs(sessions_of(workspace.id)) do
    if session.kind == "terminal" or #transcript(session.id).items > 0 or #session.queue > 0 then return true end
  end
  return false
end

-- `params` are those of api.archive: `force` discards uncommitted changes, `abandon_ide`
-- leaves an IDE behind that does not answer.
local function teardown(workspace, params)
  local function refuse_changes()
    if workspace.managed and workspace.dir and vim.uv.fs_stat(workspace.dir) and not params.force and git.is_dirty(workspace.dir) then
      error({ avi = "The worktree has uncommitted changes.", dirty = true }, 0)
    end
  end
  refuse_changes()
  -- While the directory exists, as the address comes from its real path. The UI has
  -- asked about unsaved files by now; what turned up since then is not dropped.
  -- Without a worktree of its own, the IDE there is the main checkout's.
  local address = workspace.managed and workspace.dir and ide.address(workspace.dir)
  if address and vim.uv.fs_stat(address) then
    local gone, stays = ide.stop(address, {})
    if stays == "shown" then fail("The workspace's IDE is on another screen.") end
    if stays == "unsaved" then fail("The workspace's IDE has unsaved files.") end
    if not gone and not params.abandon_ide then
      fail(stays and "The workspace's IDE is not answering." or "The workspace's IDE is still stopping.")
    end
    refuse_changes() -- it can write files as it quits
  end
  local spotlighted = workspace.repository and state.spotlights and state.spotlights[workspace.repository]
  if spotlighted and spotlighted.workspace == workspace.id then
    -- Forcing discards the worktree's changes; it never waives putting the
    -- main checkout back, or the user would be left detached with no way home.
    local restored, why = spotlight_stop(workspace.repository)
    if not restored then fail("Spotlight could not restore your main checkout: " .. why) end
  end
  floats.kill("float-" .. workspace.id) -- from before terminals belonged to projects
  for _, session in ipairs(sessions_of(workspace.id)) do
    -- A terminal has nothing to keep once its process is gone.
    if session.kind == "terminal" then forget_session(session) else stop_session(session) end
  end
  devserver.forget(workspace.id)
  workspace.dev = nil
  if workspace.managed and workspace.dir then
    if workspace.checkout and workspace.checkout.detach then
      -- Un-archiving returns to where the worktree is now, not to where it began.
      local head = git.head(workspace.dir)
      if head then
        workspace.checkout.detach, workspace.branch = head, git.current_branch(workspace.dir)
      end
    end
    local repository, directory, branch = workspace.repository, workspace.dir, workspace.branch
    workspace.worktree_deleted = true
    removing[workspace.id] = true
    util.async(function()
      -- Give the agent and dev server a moment to let go of the directory.
      util.sleep(300)
      cloud.clear(directory)
      local ok, removed, why = pcall(worktree.remove, repository, directory, { force = true, branch = branch })
      removing[workspace.id] = nil
      if not ok then removed, why = false, removed end
      if not removed then
        workspace.worktree_deleted = nil
        workspace.cleanup_error = "Could not remove the worktree at " .. directory .. ": " .. tostring(why)
        vim.notify("avi: " .. workspace.cleanup_error)
        touch()
      end
    end)
  end
end

local function delete_workspace(workspace)
  for _, session in ipairs(sessions_of(workspace.id)) do forget_session(session) end
  state.workspaces[workspace.id] = nil
  browser.forget(browser.name(workspace.id)) -- the id will be used again
end

-- Stop everything in a workspace and remove its worktree. The conversation is kept.
function api.archive(params)
  local workspace = get_workspace(params.workspace)
  if workspace.archived_at then return true end
  if workspace.status == "preparing" then fail("The workspace is still being prepared.") end
  local keep = has_conversation(workspace)
  teardown(workspace, params)
  if keep then
    workspace.archived_at = os.time()
    reviewflow.archived(workspace)
  else
    delete_workspace(workspace)
  end
  touch()
  return true
end

-- Bring an archived workspace back: its worktree at the old path, on the
-- branch (or commit) it was on. Its conversation was never gone.
function api.unarchive(params)
  local workspace = get_workspace(params.workspace)
  if not workspace.archived_at then return true end
  -- Inside a coroutine other calls run while git does, so what they may have
  -- changed is looked at again before anything is done.
  local function already_back()
    if state.workspaces[workspace.id] ~= workspace then fail("The workspace was deleted meanwhile.") end
    if removing[workspace.id] then fail("The old worktree is still being removed. Try again in a moment.") end
    return not workspace.archived_at
  end
  local repository = workspace.repository
  if not workspace.managed then
    local current = repository and git.current_branch(workspace.dir)
    if already_back() then return true end
    if repository and workspace.branch and current ~= workspace.branch then
      error({
        avi = "Your checkout is on " .. (current or "no branch") .. ". Switch it to " .. workspace.branch .. " first.",
        wrong_branch = true,
      }, 0)
    end
    workspace.archived_at = nil
    touch()
    refresh_git(workspace, true)
    return true
  end
  -- Until it ends, the branch may still be deleted although the directory is gone.
  if already_back() then return true end
  local checkout = workspace.branch and { branch = workspace.branch } or workspace.checkout or {}
  local gone
  if workspace.dir and vim.uv.fs_stat(workspace.dir) then
    -- Its removal failed or was cut short. `prepare` uses a directory that is there.
    if not worktree.is_intact(repository, workspace.dir, checkout.branch, checkout.detach) then
      fail("The directory " .. workspace.dir .. " still exists but is not a usable worktree "
        .. (checkout.branch and "on the branch " .. checkout.branch or "at the commit " .. checkout.detach:sub(1, 7))
        .. ", so it must be removed first.")
    end
  elseif checkout.branch and worktree.find_branch(repository, checkout.branch) ~= "local" then
    -- Only origin can have it, and what is known of origin may be out of date.
    if git.has_remote(repository) then
      local _, problem, unfinished = git.fetch(repository)
      if unfinished then fail(problem) end
    end
    gone = not worktree.find_branch(repository, checkout.branch) and "branch " .. checkout.branch
  elseif checkout.detach then
    gone = not git.ref_exists(repository, checkout.detach) and "commit " .. checkout.detach:sub(1, 7)
  end
  if already_back() then return true end
  if gone then
    error({ avi = "The " .. gone .. " no longer exists, so this workspace cannot be un-archived.", branch_gone = true }, 0)
  end
  -- Kept on the workspace, so that a retry after a failure uses it as well.
  workspace.checkout = next(checkout) and checkout or nil
  workspace.archived_at, workspace.worktree_deleted, workspace.cleanup_error = nil, nil, nil
  -- Forgotten, or a merge that happened while it was archived would look like
  -- one avi watched, and archive it again.
  workspace.archive_when_idle, workspace.pr = nil, nil
  workspace.status, workspace.error = "preparing", nil
  touch()
  util.async(function() prepare(workspace) end)
  return true
end

function api.delete(params)
  local workspace = get_workspace(params.workspace)
  if workspace.status == "preparing" then fail("The workspace is still being prepared.") end
  if not workspace.archived_at then teardown(workspace, params) end
  delete_workspace(workspace)
  touch()
  return true
end

function api.session_delete(params)
  local session = get_session(params.session)
  if #sessions_of(session.workspace) <= 1 then
    fail("This is the workspace's only session. Archive or delete the workspace instead.")
  end
  forget_session(session)
  reviewflow.session_gone(session)
  touch()
  return true
end

-- A new workspace that continues a conversation from one of its messages,
-- on a branch started from the source workspace's current commit.
function api.fork(params)
  local source = get_session(params.session)
  local workspace = get_workspace(source.workspace)
  local data = transcript(source.id)
  local last = params.item and data.index[params.item] or #data.items
  local result = api.start({
    directory = workspace.cwd or workspace.repository, provider = source.provider, model = source.model,
    effort = source.effort, permission = source.permission, worktree = workspace.repository ~= nil,
    project = workspace.project, chat = workspace.chat, name = params.name, forked_from = workspace.id,
    base = workspace.base, base_ref = workspace.base_ref,
    ref = workspace.repository and git.head(workspace.dir) or nil, untrusted = workspace.untrusted,
  })
  if workspace.chat then
    -- Nothing else tells it apart in the list until its first message.
    state.sessions[result.session].name, state.workspaces[result.workspace].name = source.name, source.name
  end
  for index = 1, last do
    local item = data.items[index]
    if item.type == "user" or item.type == "assistant" then emit(result.session, vim.deepcopy(item)) end
  end
  return result
end

-- Code reviews, which reviewflow.lua drives.

local review_host = {
  state = function() return state end,
  sessions_of = sessions_of, new_session = new_session, transcript = transcript,
  enqueue = function(session, message)
    table.insert(session.queue, message)
    touch()
    drain(session)
  end,
  emit = emit, notice = notice, touch = touch,
  start = api.start, unarchive = api.unarchive, ask = M.ask, on_answer = M.on_answer,
}
reviewflow.setup(review_host)

function api.reviews(params) return reviewflow.list(params) end
function api.review_start(params) return reviewflow.start(params) end
function api.review_outcome(params) return reviewflow.outcome(params) end

local busy

function api.busy()
  return busy()
end

function api.shutdown()
  vim.defer_fn(function() vim.cmd.qall({ bang = true }) end, 20)
  return true
end

-- Entry points -----------------------------------------------------------------

function M.version()
  local newest = 0
  for _, path in ipairs(vim.fn.globpath(vim.env.AVI_ROOT or "", "lua/avi/**/*.lua", false, true)) do
    local stat = vim.uv.fs_stat(path)
    if stat then newest = math.max(newest, stat.mtime.sec) end
  end
  return tostring(newest)
end

function M.load()
  if loaded then return end
  loaded = true
  local saved = util.read_json(state_path())
  if saved and type(saved.workspaces) == "table" and type(saved.sessions) == "table" then state = saved end
  local live = tmux.available() and tmux.sessions() or {}
  for id, session in pairs(state.sessions) do
    -- An agent's requests ended with its process; avi's own questions still work.
    session.requests = vim.tbl_filter(function(request) return request.own end, session.requests or {})
    session.queue = session.queue or {}
    if session.kind == "terminal" then
      if not live[id] then state.sessions[id] = nil end
    elseif session.agent == "active" then
      session.agent = "stopped"
      session.permission, session.next_permission = session.next_permission or session.permission, nil
      notice(id, "avi's background process restarted during this turn. Send a message to continue.")
      stop_delegates(session)
    end
  end
  state.projects = type(state.projects) == "table" and state.projects or {}
  for _, workspace in pairs(state.workspaces) do
    -- Workspaces from before projects existed join one for their directory.
    if not workspace.chat and not state.projects[workspace.project or ""] then
      local dir = workspace.repository or workspace.dir or "?"
      workspace.project = (project_for(dir) or new_project(dir)).id
    end
    workspace.dev = nil
    if workspace.status == "preparing" then
      workspace.status, workspace.error = "failed", "Preparation was interrupted. Retry from the sidebar."
    end
    if workspace.setup and workspace.setup.status == "running" then workspace.setup.status = "failed" end
  end
  reviewflow.load()
  rev = rev + 1
end

function M.call(method, params)
  M.load()
  local handler = api[method]
  if not handler then return { error = "Unknown method: " .. tostring(method) } end
  if params == vim.NIL then params = nil end
  local ok, result = pcall(handler, params or {})
  if ok then return { result = result } end
  if type(result) == "table" and result.avi then
    return {
      error = result.avi, dirty = result.dirty, main_dirty = result.main_dirty,
      branch_gone = result.branch_gone, wrong_branch = result.wrong_branch,
      archived = result.archived, busy = result.busy, no_project = result.no_project, name = result.name,
    }
  end
  return { error = tostring(result) }
end

busy = function()
  for _, session in pairs(state.sessions) do
    if session.kind == "chat" and session.agent == "active" then return true end
  end
  for _, workspace in pairs(state.workspaces) do
    if workspace.status == "preparing" then return true end
  end
  return reviewflow.is_starting()
end

local function refresh_floating()
  util.async(function()
    local running, found = floats.running(), {}
    for id, project in pairs(state.projects) do found[id] = running[floats.name(project.dir)] end
    if vim.deep_equal(found, floating) then return end
    floating = found
    rev = rev + 1
  end)
end

local ticks = 0
function M.tick()
  ticks = ticks + 1
  local now = vim.uv.now()
  for id, session in pairs(state.sessions) do
    local workspace = state.workspaces[session.workspace]
    if session.kind == "chat" and session.agent == "active" and workspace and ticks % 10 == 0 then
      refresh_git(workspace)
    end
    -- Idle Codex and Gemini servers are closed; the conversation resumes on the next message.
    local runtime = runtimes[id]
    if runtime and not runtime:busy() and session.agent ~= "active"
        and now - (session.idle_since or now) > 5 * 60 * 1000 then
      runtime:close()
      runtimes[id] = nil
    end
  end
  if ticks % 5 == 0 and tmux.available() then
    refresh_floating()
    local terminals = false
    for _, session in pairs(state.sessions) do terminals = terminals or session.kind == "terminal" end
    if terminals then
      util.async(function()
        local live = tmux.sessions()
        for id, session in pairs(state.sessions) do
          if session.kind == "terminal" and session.agent == "active" and not live[id]
              and os.time() - session.created_at > 3 then
            state.sessions[id] = nil
            touch()
          end
        end
      end)
    end
  end
  if ticks % 60 == 0 then
    for _, workspace in pairs(state.workspaces) do refresh_git(workspace, true) end
  end
  if ticks % 5 == 0 then spotlight_sync() end
  if ticks % 10 == 0 and cloud.working(state) then cloud.keep_awake() end
  local any_dev = false
  for key in pairs(devserver.all()) do any_dev = any_dev or devserver.is_live(key) end
  -- Counted in ticks, so time the machine spent asleep is not idle time.
  idle_ticks = idle_ticks + 1
  local limit = any_dev and M.idle_exit_with_dev_ms or M.idle_exit_ms
  if not busy() and idle_ticks * 1000 > limit then
    if M._quit then return M._quit() end
    M.shutdown()
    vim.cmd.qall({ bang = true })
  end
end

function M.shutdown()
  for id, runtime in pairs(runtimes) do
    runtime:close()
    runtimes[id] = nil
  end
  devserver.stop_all()
  if save_scheduled then save_now() end
end

-- Run as the background process (headless Neovim started by avi.client).
function M.run()
  -- The code this process loaded; a UI started from newer files replaces it.
  running_version = M.version()
  local socket = vim.v.servername
  util.write_file(socket .. ".pid", tostring(vim.fn.getpid()))
  M.load()
  idle_ticks = 0
  local timer = vim.uv.new_timer()
  timer:start(1000, 1000, vim.schedule_wrap(function()
    local ok, err = pcall(M.tick)
    if not ok then vim.notify("avi tick: " .. tostring(err)) end
    if not vim.uv.fs_stat(socket) then
      -- Deleted from outside: without it no UI finds this process.
      pcall(vim.fn.serverstop, socket)
      pcall(vim.fn.serverstart, socket)
    end
  end))
  vim.api.nvim_create_autocmd("VimLeavePre", { callback = M.shutdown })
end

-- Test hooks.
function M._reset()
  M.shutdown()
  state, rev, loaded, idle_ticks = { workspaces = {}, sessions = {}, projects = {} }, 1, false, 0
  runtimes, transcripts, requests, replays, refreshing, syncing = {}, {}, {}, {}, {}, {}
  floating, removing = {}, {}
  reviewflow.setup(review_host)
end
M._state = function() return state end
M._spotlight_sync = spotlight_sync
M._transcript = transcript
M._providers = providers

return M
