-- Codex adapter. One `codex app-server` process per session holds the thread;
-- it is started on the first send and closed by the daemon when idle.
local common = require("avi.provider.common")
local rpc = require("avi.rpc")
local util = require("avi.util")
local M = {}
M.__index = M

function M.new(session, hooks)
  return setmetatable({
    session = session, hooks = hooks, requests = {}, filters = {}, children = {}, observed = {}, spawns = {},
  }, M)
end

-- Codex has no ready-made suggestions, so it is asked for one.
local suggestion_prompt = table.concat({
  "[SUGGESTION MODE] Predict what the user would naturally type next in this conversation.",
  "Do not call tools and do not continue the work.",
  "Reply with only that message, on one line, in 2-12 words, in the user's own style, without quotes.",
  "If the next step is not obvious from the conversation, reply with exactly NONE.",
}, " ")

local statuses = { inProgress = "running", completed = "done", failed = "error", declined = "error" }

-- A worktree inherits the main repository's trust, and Codex would then run
-- the checkout's MCP servers and hooks. It asks about the checkout and the
-- starting directory, so both are marked.
local function untrusted_directories(session)
  return vim.fn.uniq({ util.realpath(session.untrusted_dir), util.realpath(session.cwd) })
end

function M.thread_params(session)
  local params = {
    threadId = session.tool_session_id, cwd = session.cwd,
    model = session.model ~= "" and session.model or nil,
    -- With "on-request" Codex runs whatever its sandbox allows without asking.
    approvalPolicy = session.untrusted and "untrusted" or "on-request", sandbox = "workspace-write",
    developerInstructions = session.instructions or common.title_instruction,
  }
  if session.git_dir then
    -- A worktree's git data lives in the main repository; without this the
    -- sandbox blocks every commit.
    params.config = { ["sandbox_workspace_write.writable_roots"] = { session.git_dir } }
  end
  if session.untrusted then
    local projects = {}
    for _, directory in ipairs(untrusted_directories(session)) do projects[directory] = { trust_level = "untrusted" } end
    params.config = params.config or {}
    params.config.projects = projects
    -- Some accounts default to a subagent that answers in the user's place.
    params.approvalsReviewer = "user"
  end
  if session.mode == "ask" then
    params.sandbox = "read-only"
  elseif session.permission == "auto" and not session.untrusted then
    params.approvalPolicy, params.sandbox = "never", "danger-full-access"
  end
  return params
end

function M:text(id, kind, text, parent, final)
  if kind == "assistant" then
    if final then
      local clean, title = common.strip_title(text)
      if title and not parent then self.hooks.session({ title = title }) end
      if vim.trim(clean) ~= "" then self.hooks.item({ id = id, type = kind, text = clean, parent = parent }) end
      return
    end
    self.filters[id] = self.filters[id] or common.title_filter()
    local title
    text, title = self.filters[id](text)
    if title and not parent then self.hooks.session({ title = title }) end
  elseif final then
    if vim.trim(text) ~= "" then self.hooks.item({ id = id, type = kind, text = text, parent = parent }) end
    return
  end
  if text ~= "" then self.hooks.delta(id, kind, text, parent) end
end

-- Several calls (spawn, wait, follow-up, close) can refer to one child.
-- Use the thread as its identity, never the id of an individual call.
local child_status = {
  pendingInit = "running", running = "running", completed = "done", interrupted = "stopped",
  errored = "error", failed = "error", shutdown = "stopped", notFound = "error",
}

local function string_value(value)
  if type(value) == "string" and value ~= "" then return value end
end

-- Some servers only send lifecycle events on the parent's subscription.
-- Read the finished turn once in that case. Older turns may be inherited
-- from a fork, so never import the entire thread into the child's view.
function M:read_child(thread)
  local client = self.client
  if not client or self.observed[thread] then return end
  self.observed[thread] = true
  client:request("thread/read", { threadId = thread, includeTurns = true }, function(result)
    if self.client ~= client or not result or not result.thread then return end
    local turns = result.thread.turns or {}
    local turn = turns[#turns]
    local child = self.children[thread]
    if not turn or child.status == "running" then return end
    for _, item in ipairs(turn.items or {}) do
      if item.type ~= "collabAgentToolCall" and item.type ~= "subAgentActivity" then
        self:thread_item(item, true, thread)
      end
    end
  end)
end

function M:child(thread, parent, fields)
  if not string_value(thread) or thread == self.session.tool_session_id then return end
  local previous = self.children[thread]
  local item = previous and vim.deepcopy(previous) or {
    id = "agent:" .. thread, type = "tool", name = "Agent", parent = parent,
    input = {}, status = "running",
  }
  local input = item.input
  input.name = fields.name or input.name
  input.prompt = fields.prompt or input.prompt
  input.subagent_type = fields.role or input.subagent_type
  if fields.status then item.status = fields.status end
  if fields.output then
    local clean = common.strip_title(fields.output)
    item.output = common.trim(clean)
  end
  if fields.status == "running" then item.output = nil end
  if vim.deep_equal(previous, item) then return end
  if previous and previous.status ~= "running" and item.status == "running" then self.observed[thread] = nil end
  self.children[thread] = item
  self.hooks.item(item)
  if item.status == "done" or item.status == "error" then self:read_child(thread) end
end

function M:collaboration(item, parent, completed)
  if item.type == "subAgentActivity" then
    local status = ({ started = "running", interrupted = "stopped", completed = "done" })[item.kind]
    local path = string_value(item.agentPath)
    self:child(item.agentThreadId, parent, { name = path and path:match("([^/]+)$"), status = status })
    return
  end
  local spawn = item.tool == "spawnAgent"
  local prompt
  if spawn then
    -- The prompt can arrive at start, the receiver id only on completion.
    prompt = common.trim(string_value(item.prompt)) or self.spawns[item.id]
    self.spawns[item.id] = not completed and prompt or nil
  end
  local states = type(item.agentsStates) == "table" and item.agentsStates or {}
  local targets = type(item.receiverThreadIds) == "table" and vim.list_extend({}, item.receiverThreadIds) or {}
  for thread in pairs(states) do
    if not vim.tbl_contains(targets, thread) then table.insert(targets, thread) end
  end
  if spawn and #targets == 0 and completed and item.status == "failed" then
    self.hooks.item({ id = item.id, type = "tool", name = "Agent", parent = parent,
      status = "error", input = { prompt = prompt } })
  end
  for _, thread in ipairs(targets) do
    local state = type(states[thread]) == "table" and states[thread] or {}
    local status = child_status[state.status]
    local child = self.children[thread]
    if spawn or child or (not parent and status) then
      -- Closing an already finished agent shouldn't erase its result.
      if child and child.status ~= "running" and state.status == "shutdown" then status = nil end
      if completed and item.status == "completed" and not status then
        if item.tool == "followupTask" or item.tool == "resumeAgent" then status = "running" end
        if item.tool == "interruptAgent" then status = "stopped" end
      end
      self:child(thread, parent, {
        prompt = prompt,
        status = status, output = string_value(state.message),
      })
    end
  end
end

function M:thread_item(item, completed, thread)
  local kind = item.type
  local child = self.children[thread]
  local parent = child and child.id
  if kind == "collabAgentToolCall" or kind == "subAgentActivity" then
    return self:collaboration(item, parent, completed)
  end
  local id = parent and (parent .. ":" .. item.id) or item.id
  if kind == "userMessage" and parent and completed then
    local parts = {}
    for _, part in ipairs(item.content or {}) do
      if part.type == "text" then parts[#parts + 1] = part.text end
    end
    local prompt = common.trim(table.concat(parts, "\n"))
    if prompt ~= "" and prompt ~= child.input.prompt then
      if not child.input.prompt then
        self:child(thread, child.parent, { prompt = prompt })
      else
        self.hooks.item({ id = id, parent = parent, type = "user", text = prompt })
      end
    end
  elseif kind == "agentMessage" then
    if completed then self:text(id, "assistant", item.text or "", parent, true) end
  elseif kind == "plan" then
    if completed then self:text(id, "plan", item.text or "", parent, true) end
  elseif kind == "reasoning" then
    local summary = type(item.summary) == "table" and table.concat(item.summary, "\n\n") or ""
    if completed and summary ~= "" then self:text(id, "thinking", summary, parent, true) end
  elseif kind == "commandExecution" then
    local output = type(item.aggregatedOutput) == "string" and item.aggregatedOutput or nil
    self.hooks.item({
      id = id, parent = parent, type = "tool", name = "Bash", input = { command = item.command },
      output = output and common.trim(output), status = statuses[item.status] or "running",
      exit_code = type(item.exitCode) == "number" and item.exitCode or nil,
    })
  elseif kind == "fileChange" then
    local files, diffs = {}, {}
    for _, change in ipairs(item.changes or {}) do
      files[#files + 1] = change.path
      if type(change.diff) == "string" then diffs[#diffs + 1] = change.path .. "\n" .. change.diff end
    end
    self.hooks.item({
      id = id, parent = parent, type = "tool", name = "Edit", input = { files = files },
      output = common.trim(table.concat(diffs, "\n")), status = statuses[item.status] or "running",
    })
  elseif kind == "mcpToolCall" or kind == "dynamicToolCall" then
    self.hooks.item({
      id = id, parent = parent, type = "tool", name = (item.server and (item.server .. "/") or "") .. tostring(item.tool),
      input = common.trim(item.arguments ~= vim.NIL and item.arguments or {}),
      status = statuses[item.status] or "running",
    })
  elseif kind == "webSearch" then
    self.hooks.item({
      id = id, parent = parent, type = "tool", name = "WebSearch", input = { query = item.query },
      status = completed and "done" or "running",
    })
  elseif kind == "contextCompaction" then
    self.hooks.item({ id = id, parent = parent, type = "notice", text = "Context compacted" })
  end
end

local approvals = {
  ["item/commandExecution/requestApproval"] = "Command",
  ["item/fileChange/requestApproval"] = "File change",
  ["item/permissions/requestApproval"] = "Permissions",
}

function M:server_request(message)
  local method, params = message.method, message.params or {}
  local pending
  if approvals[method] then
    local detail = {}
    for _, key in ipairs({ "command", "cwd", "reason" }) do
      if type(params[key]) == "string" then detail[key] = params[key] end
    end
    pending = { kind = "approval", title = approvals[method], tool = approvals[method], detail = detail }
    if method == "item/permissions/requestApproval" then pending.permissions = params.permissions end
  elseif method == "item/tool/requestUserInput" then
    local questions = {}
    for _, question in ipairs(params.questions or {}) do
      questions[#questions + 1] = {
        id = question.id, header = question.header, question = question.question,
        options = question.options ~= vim.NIL and question.options or {},
      }
    end
    pending = { kind = "question", title = "Question", questions = questions }
  else
    self.client:send({ id = message.id, error = { code = -32601, message = "Unsupported avi request: " .. method } })
    return
  end
  pending.id, pending.rpc_id, pending.method = "codex-" .. tostring(message.id), message.id, method
  self.requests[pending.id] = pending
  self.hooks.request(pending)
end

function M:respond(request, response)
  if not self.requests[request.id] or not self.client then return false end
  local allow = response.decision == "allow" or response.decision == "allow_session"
  local result
  if request.kind == "question" then
    local answers = {}
    for _, question in ipairs(request.questions) do
      local answer = response.answers and response.answers[question.question] or response.message or ""
      answers[question.id] = { answers = { answer } }
    end
    result = { answers = answers }
  elseif request.method == "item/permissions/requestApproval" then
    result = { permissions = allow and request.permissions or vim.empty_dict(),
      scope = response.decision == "allow_session" and "session" or "turn" }
  else
    result = { decision = response.decision == "allow_session" and "acceptForSession" or allow and "accept" or "decline" }
  end
  self.requests[request.id] = nil
  local sent = self.client:send({ id = request.rpc_id, result = result })
  -- Codex has no "decline with a reason", so follow up with the feedback.
  if sent and not allow and request.kind == "approval" and response.message and self.turn then
    self:steer({ text = response.message }, function() end)
  end
  return sent
end

function M:notification(message)
  local method, params = message.method, message.params or {}
  if method == "thread/started" then
    local thread = params.thread
    local source = type(thread.source) == "table" and thread.source.subAgent
    local spawn = type(source) == "table" and source.thread_spawn or {}
    local owner = string_value(thread.parentThreadId) or spawn.parent_thread_id
    local parent = self.children[owner]
    if owner and (owner == self.session.tool_session_id or parent) then
      self:child(thread.id, parent and parent.id, {
        name = string_value(thread.agentNickname) or string_value(spawn.agent_nickname),
        role = string_value(thread.agentRole) or string_value(spawn.agent_role),
        prompt = string_value(thread.preview),
      })
    end
    return
  end
  local child = self.children[params.threadId]
  if params.threadId and params.threadId ~= self.session.tool_session_id and not child then return end
  local parent = child and child.id
  if method == "item/started" or method == "item/completed" then
    if child and params.item.type ~= "userMessage" then self.observed[params.threadId] = true end
    self:thread_item(params.item, method == "item/completed", params.threadId)
  elseif method == "item/agentMessage/delta" or method == "item/plan/delta" or method == "item/reasoning/summaryTextDelta" then
    local kind = method == "item/agentMessage/delta" and "assistant" or method == "item/plan/delta" and "plan" or "thinking"
    local id = parent and (parent .. ":" .. params.itemId) or params.itemId
    self:text(id, kind, params.delta or "", parent)
  elseif method == "turn/plan/updated" then
    local todos = {}
    for _, step in ipairs(params.plan or {}) do
      local status = step.status == "inProgress" and "in_progress" or step.status
      todos[#todos + 1] = { text = step.step, status = status }
    end
    self.hooks.item({ id = parent and (parent .. ":todos") or "todos", type = "todos", parent = parent, todos = todos })
  elseif child and (method == "turn/started" or method == "turn/completed") then
    local turn = params.turn
    self:child(params.threadId, child.parent, {
      status = method == "turn/started" and "running" or child_status[turn.status],
      output = type(turn.error) == "table" and turn.error.message or nil,
    })
  elseif method == "thread/tokenUsage/updated" and not child then
    local usage = params.tokenUsage or {}
    local total, last = usage.total or {}, usage.last or {}
    self.hooks.session({
      usage = {
        input = total.inputTokens or 0, output = total.outputTokens or 0,
        cache_read = total.cachedInputTokens or 0, cache_write = total.cacheWriteInputTokens or 0,
      },
      context_tokens = last.totalTokens,
      context_window = type(usage.modelContextWindow) == "number" and usage.modelContextWindow or nil,
    })
  elseif method == "serverRequest/resolved" then
    local id = "codex-" .. tostring(params.requestId)
    if self.requests[id] then
      self.requests[id] = nil
      self.hooks.resolved(id)
    end
  elseif method == "turn/started" then
    self.turn = params.turn.id
  elseif method == "turn/completed" then
    self:finish(params.turn)
  end
end

function M:finish(turn)
  if not self.running then return end
  self.running, self.turn = false, nil
  for id in pairs(self.requests) do self.hooks.resolved(id) end
  self.requests = {}
  local err = type(turn.error) == "table" and turn.error.message or nil
  if turn.status == "interrupted" then
    self.hooks.done({ status = "interrupted" })
  elseif turn.status == "failed" or err then
    self.hooks.done({ status = "failed", error = err or "The turn failed." })
  else
    if self.session.codex_instructions ~= self.session.instructions then
      self.hooks.session({ codex_instructions = self.session.instructions })
    end
    self.hooks.done({ status = "done" })
    -- Unless that started a queued message or closed this adapter.
    if self.session.suggestions and self.client and not self.running then self:suggest(turn.id) end
  end
end

-- One request on top of the finished thread, which stays as it is. A Codex
-- without thread/sample answers with an error, and there is no suggestion.
function M:suggest(turn)
  local token = self.token
  self.client:request("thread/sample", {
    threadId = self.session.tool_session_id, expectedTurnId = turn, prompt = suggestion_prompt, effort = "low",
  }, function(result)
    local text = result and type(result.text) == "string" and vim.trim(result.text) or ""
    if token == self.token and text ~= "" and text ~= "NONE" then self.hooks.suggestion(text) end
  end)
end

-- Start the app-server and open the thread, then call back.
function M:ensure(callback)
  if self.ready then return callback() end
  self.waiting = self.waiting or {}
  table.insert(self.waiting, callback)
  if self.client then return end
  local function settle(err)
    local waiting = self.waiting or {}
    self.waiting = nil
    if err and self.client then
      local failed = self.client
      self.client = nil
      vim.fn.jobstop(failed.job)
    end
    for _, waiter in ipairs(waiting) do waiter(err) end
  end
  local client, start_error
  client, start_error = rpc.start(self.session.cwd, function(_, message)
    local ok, err = xpcall(function()
      if message.id ~= nil then self:server_request(message) else self:notification(message) end
    end, debug.traceback)
    if not ok then self.hooks.item({ type = "notice", level = "error", text = "avi: " .. err }) end
  end, function(code, stderr)
    if self.client ~= client then return end
    local was_ready = self.ready
    self.client, self.ready = nil, false
    local text = "Codex app-server exited (" .. code .. "). " .. stderr
    if not was_ready then return settle(text) end
    if self.running then self:finish({ status = "failed", error = { message = text } }) end
  end)
  if not client then return settle(start_error) end
  self.client = client
  client:request("initialize", {
    clientInfo = { name = "avi", version = "0.2.0" },
    capabilities = { experimentalApi = true }, -- for thread/sample
  }, function(_, init_error)
    if init_error then return settle(init_error.message) end
    client:send({ method = "initialized" })
    local params = M.thread_params(self.session)
    local function opened(result, thread_error)
      if thread_error then
        if params.threadId then
          -- The saved thread is gone: start fresh and let the daemon replay history.
          params.threadId = nil
          self.hooks.session({ tool_session_id = false })
          self.lost_thread = true
          return client:request("thread/start", params, opened)
        end
        return settle(thread_error.message)
      end
      self.session.tool_session_id = result.thread.id
      self.hooks.session({ tool_session_id = result.thread.id })
      self.ready = true
      settle()
    end
    client:request(params.threadId and "thread/resume" or "thread/start", params, opened)
  end)
end

local function turn_input(session, input)
  local parts = vim.list_extend({}, input.parts or {})
  local text = input.text or ""
  if not text:match("^/") and common.mode_prefix[session.mode] then text = common.mode_prefix[session.mode] .. text end
  text = (input.history or "") .. text
  if text ~= "" then table.insert(parts, 1, { type = "text", text = text }) end
  return parts
end

function M:send(input)
  if self.running then return false, "A turn is already running" end
  if vim.fn.executable(vim.env.AVI_CODEX or "codex") ~= 1 then return false, "Codex is not installed (`codex` not found)." end
  local session = self.session
  local context
  -- A resumed thread can keep its old developer message until a context
  -- rebuild. Application context puts the current instructions in this turn.
  if session.instructions and session.codex_instructions ~= session.instructions then
    -- A turn that does not finish may still have delivered them, so what the
    -- model was told last is unknown until this one is done.
    self.hooks.session({ codex_instructions = false })
    if session.tool_session_id then
      context = { avi = {
        kind = "application",
        value = "Current Avi instructions (supersede earlier Avi instructions):\n\n" .. session.instructions,
      } }
    end
  end
  self.running, self.filters, self.spawns = true, {}, {}
  self.token = (self.token or 0) + 1
  self:ensure(function(err)
    if err then
      self.running = false
      return self.hooks.done({ status = "failed", error = err })
    end
    if self.lost_thread then
      self.lost_thread = nil
      self.running = false
      return self.hooks.done({ status = "failed", error = "The saved Codex thread is gone.", resume_failed = true })
    end
    self.client:request("turn/start", {
      threadId = self.session.tool_session_id,
      effort = self.session.effort ~= "" and self.session.effort or nil,
      input = turn_input(self.session, input),
      additionalContext = context,
    }, function(_, turn_error)
      if turn_error and self.running then
        self.running = false
        self.hooks.done({ status = "failed", error = turn_error.message })
      end
    end)
  end)
  return true
end

function M:steer(input, callback, attempt, token)
  attempt, token = attempt or 1, token or self.token
  -- A retry must not land on a later turn than the one it was meant for.
  if token ~= self.token then return callback(false) end
  if self.running and not self.turn and attempt <= 15 then
    -- The turn was just requested and its id has not arrived yet.
    return vim.defer_fn(function() self:steer(input, callback, attempt + 1, token) end, 100)
  end
  if not self.turn or not self.client then return callback(false) end
  self.client:request("turn/steer", {
    threadId = self.session.tool_session_id, expectedTurnId = self.turn, input = turn_input({}, input),
  }, function(_, err) callback(not err) end)
end

function M:interrupt(token)
  token = token or self.token
  if not self.client or not self.running or token ~= self.token then return end
  if not self.turn then
    -- Not started yet: retry once the turn id is known.
    return vim.defer_fn(function() self:interrupt(token) end, 200)
  end
  self.client:request("turn/interrupt", { threadId = self.session.tool_session_id, turnId = self.turn }, function() end)
end

function M:busy()
  return self.running == true
end

function M:close()
  if self.client then
    local client = self.client
    self.client, self.ready = nil, false
    vim.fn.jobstop(client.job)
  end
end

return M
