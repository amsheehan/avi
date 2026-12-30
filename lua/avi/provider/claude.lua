-- Claude Code adapter. Each turn is one `claude -p` process speaking
-- stream-json in both directions; stdin stays open so permission prompts,
-- questions and plan reviews can be answered mid-turn.
local agents = require("avi.agents")
local common = require("avi.provider.common")
local M = {}
M.__index = M

M.suggestion_ms = 15000 -- how long to wait for a suggested prompt after a turn

local permission_modes = { ask = "default", edits = "acceptEdits", auto = "bypassPermissions" }
local image_types = { png = "image/png", jpg = "image/jpeg", jpeg = "image/jpeg", gif = "image/gif", webp = "image/webp" }

function M.new(session, hooks)
  return setmetatable({ session = session, hooks = hooks, tools = {}, requests = {}, counts = {}, filters = {} }, M)
end

function M.argv(session)
  local argv = {
    vim.env.AVI_CLAUDE or "claude", "-p", "--input-format", "stream-json", "--output-format", "stream-json",
    "--verbose", "--include-partial-messages", "--permission-prompt-tool", "stdio",
    "--permission-mode", session.mode == "plan" and "plan" or permission_modes[session.permission] or "acceptEdits",
    "--append-system-prompt", session.instructions or common.title_instruction,
  }
  -- Someone else's checkout: its hooks, permissions and MCP servers stay out.
  if session.untrusted then vim.list_extend(argv, { "--setting-sources", "user" }) end
  if session.suggestions then vim.list_extend(argv, { "--prompt-suggestions", "true" }) end
  if session.autosave == "commit" or session.autosave == "push" then
    -- Saving work must not raise an approval prompt on every turn.
    vim.list_extend(argv, { "--allowed-tools", "Bash(git add:*)", "Bash(git commit:*)", "Bash(git status:*)" })
    if session.autosave == "push" then table.insert(argv, "Bash(git push:*)") end
  end
  if session.mode == "ask" then
    vim.list_extend(argv, { "--disallowed-tools", "Edit", "Write", "NotebookEdit" })
  end
  if session.model and session.model ~= "" then vim.list_extend(argv, { "--model", session.model }) end
  if session.effort and session.effort ~= "" then vim.list_extend(argv, { "--effort", session.effort }) end
  if session.tool_session_id then vim.list_extend(argv, { "--resume", session.tool_session_id }) end
  return argv
end

-- Message content blocks for a prompt and its attachments.
function M.content(input)
  local content = {}
  for _, part in ipairs(input.parts or {}) do
    if part.type == "localImage" then
      local file = io.open(part.path, "rb")
      local data = file and file:read("*a")
      if file then file:close() end
      local media = image_types[vim.fn.fnamemodify(part.path, ":e"):lower()]
      if data and media and #data <= 5 * 1024 * 1024 then
        content[#content + 1] = {
          type = "image", source = { type = "base64", media_type = media, data = vim.base64.encode(data) },
        }
      else
        content[#content + 1] = { type = "text", text = "[Attached image: " .. part.path .. "]" }
      end
    elseif part.type == "text" then
      content[#content + 1] = { type = "text", text = part.text }
    end
  end
  if input.text and input.text ~= "" then
    content[#content + 1] = { type = "text", text = input.text }
  end
  return content
end

function M:write(message)
  if not self.job then return false end
  local ok, sent = pcall(vim.fn.chansend, self.job, vim.json.encode(message) .. "\n")
  return ok and sent > 0
end

-- JSON null decodes to vim.NIL, which is truthy: never do arithmetic on it.
local function number(value)
  return type(value) == "number" and value or 0
end

local function result_text(content)
  if type(content) == "string" then return content end
  local parts = {}
  for _, block in ipairs(type(content) == "table" and content or {}) do
    if block.type == "text" then
      parts[#parts + 1] = block.text
    elseif block.type == "image" then
      parts[#parts + 1] = "[image]"
    end
  end
  return table.concat(parts, "\n")
end

function M:text_delta(id, kind, text, parent)
  if kind == "assistant" then
    self.filters[id] = self.filters[id] or common.title_filter()
    local title
    text, title = self.filters[id](text)
    if title and not parent then self.hooks.session({ title = title }) end
  end
  if text ~= "" then self.hooks.delta(id, kind, text, parent) end
end

function M:stream_event(event, parent)
  local key = parent or "main"
  if event.type == "message_start" then
    self.streams = self.streams or {}
    self.streams[key] = { id = event.message.id }
  elseif event.type == "content_block_delta" and self.streams and self.streams[key] then
    local id = self.streams[key].id .. ":" .. event.index
    if event.delta.type == "text_delta" then
      self:text_delta(id, "assistant", event.delta.text, parent)
    elseif event.delta.type == "thinking_delta" and event.delta.thinking ~= "" then
      self.hooks.delta(id, "thinking", event.delta.thinking, parent)
    end
  end
end

function M:tool_use(block, parent)
  local input = common.trim(block.input) or {}
  if block.name == "TodoWrite" and type(input.todos) == "table" then
    local todos = {}
    for _, todo in ipairs(input.todos) do
      todos[#todos + 1] = { text = todo.content or todo.subject or "", status = todo.status or "pending" }
    end
    self.hooks.item({ id = parent and (parent .. ":todos") or "todos", type = "todos", parent = parent, todos = todos })
    return
  end
  local item = { id = block.id, type = "tool", name = block.name, input = input, status = "running", parent = parent }
  if block.name == "AskUserQuestion" then
    item.type, item.questions = "question", input.questions
  elseif block.name == "ExitPlanMode" then
    item.type, item.text = "plan", input.plan or ""
  end
  self.tools[block.id] = item
  self.hooks.item(item)
end

function M:assistant(message)
  local parent = message.parent_tool_use_id
  if parent == vim.NIL then parent = nil end
  local body = message.message or {}
  local id = body.id or tostring(vim.uv.hrtime())
  for _, block in ipairs(body.content or {}) do
    -- Blocks of one message arrive in order, one event each, so counting
    -- them recovers the index that the streamed deltas used.
    local index = self.counts[id] or 0
    self.counts[id] = index + 1
    local item_id = id .. ":" .. index
    if block.type == "text" then
      local text, title = common.strip_title(block.text or "")
      if title and not parent then self.hooks.session({ title = title }) end
      if vim.trim(text) ~= "" then
        self.hooks.item({ id = item_id, type = "assistant", text = text, parent = parent })
      end
    elseif block.type == "thinking" then
      if (block.thinking or "") ~= "" then
        self.hooks.item({ id = item_id, type = "thinking", text = block.thinking, parent = parent })
      end
    elseif block.type == "tool_use" then
      self:tool_use(block, parent)
    end
  end
  local usage = body.usage
  if type(usage) == "table" and not parent then
    self.hooks.session({
      context_tokens = number(usage.input_tokens) + number(usage.cache_read_input_tokens)
        + number(usage.cache_creation_input_tokens),
    })
  end
end

function M:tool_results(message)
  local content = message.message and message.message.content
  if type(content) ~= "table" then return end
  for _, block in ipairs(content) do
    local item = block.type == "tool_result" and self.tools[block.tool_use_id]
    -- Background agents return a launch receipt before their task finishes.
    if item and not (agents.is_agent(item) and item.input.run_in_background == true and block.is_error ~= true) then
      item.status = block.is_error == true and "error" or "done"
      if item.type == "tool" then item.output = common.trim(result_text(block.content)) end
      self.hooks.item(item)
    end
  end
end

function M:control_request(message)
  local request = message.request or {}
  if request.subtype ~= "can_use_tool" then
    self:write({
      type = "control_response",
      response = { subtype = "error", request_id = message.request_id, error = "Unsupported by avi" },
    })
    return
  end
  local kind = request.tool_name == "AskUserQuestion" and "question"
    or request.tool_name == "ExitPlanMode" and "plan" or "approval"
  local input = request.input or {}
  local pending = {
    id = message.request_id, kind = kind, tool = request.tool_name, input = input,
    item = request.tool_use_id, suggestions = request.permission_suggestions,
    title = request.tool_name, detail = common.trim(input),
    questions = kind == "question" and input.questions or nil,
    plan = kind == "plan" and (input.plan or "") or nil,
  }
  self.requests[pending.id] = pending
  self.hooks.request(pending)
end

function M:respond(request, response)
  if not self.requests[request.id] then return false end
  local reply
  if response.decision == "allow" or response.decision == "allow_session" or response.decision == "approve" then
    reply = { behavior = "allow", updatedInput = request.input }
    if request.kind == "plan" then
      local mode = permission_modes[self.session.permission] or "acceptEdits"
      reply.updatedPermissions = { { type = "setMode", mode = mode, destination = "session" } }
      self.hooks.session({ mode = "code" })
    elseif response.decision == "allow_session" and type(request.suggestions) == "table" then
      reply.updatedPermissions = request.suggestions
    end
  elseif request.kind == "question" and response.answers then
    local input = vim.deepcopy(request.input)
    input.answers = response.answers
    reply = { behavior = "allow", updatedInput = input }
  else
    local message = response.message
    if request.kind == "plan" and message then message = "Please revise the plan: " .. message end
    reply = { behavior = "deny", message = message or "The user declined this request." }
  end
  self.requests[request.id] = nil
  return self:write({
    type = "control_response",
    response = { subtype = "success", request_id = request.id, response = reply },
  })
end

function M:handle(message)
  local kind = message.type
  if kind == "system" then
    if message.subtype == "init" and message.session_id then
      self.hooks.session({ tool_session_id = message.session_id })
    elseif message.subtype == "task_notification" then
      local item = self.tools[message.tool_use_id]
      if agents.is_agent(item) then
        item.status = ({ completed = "done", failed = "error", stopped = "stopped" })[message.status] or "error"
        if type(message.summary) == "string" then item.output = common.trim(message.summary) end
        self.hooks.item(item)
      end
    elseif message.subtype == "background_tasks_changed" then
      self.background = #(message.tasks or {}) > 0
    end
  elseif kind == "stream_event" then
    local parent = message.parent_tool_use_id
    self:stream_event(message.event or {}, parent ~= vim.NIL and parent or nil)
  elseif kind == "assistant" then
    self:assistant(message)
  elseif kind == "user" then
    self:tool_results(message)
  elseif kind == "control_request" then
    self:control_request(message)
  elseif kind == "control_cancel_request" then
    if self.requests[message.request_id] then
      self.requests[message.request_id] = nil
      self.hooks.resolved(message.request_id)
    end
  elseif kind == "result" then
    local patch = {}
    if type(message.usage) == "table" then
      patch.usage_delta = {
        input = number(message.usage.input_tokens), output = number(message.usage.output_tokens),
        cache_read = number(message.usage.cache_read_input_tokens),
        cache_write = number(message.usage.cache_creation_input_tokens),
      }
    end
    patch.cost_delta = tonumber(message.total_cost_usd)
    for _, model in pairs(type(message.modelUsage) == "table" and message.modelUsage or {}) do
      if type(model) == "table" and type(model.contextWindow) == "number" then
        patch.context_window = model.contextWindow
      end
    end
    -- Whatever happens while recording usage, the turn must end.
    pcall(self.hooks.session, patch)
    if self.interrupted then
      self.result = { status = "interrupted" }
    elseif message.is_error == true then
      local text = type(message.result) == "string" and message.result or tostring(message.subtype)
      self.result = { status = "failed", error = text }
      if text:find("No conversation found") and self.session.tool_session_id then
        self.hooks.session({ tool_session_id = false })
        self.result.resume_failed = true
      end
    else
      self.result = { status = "done" }
    end
    if self.session.suggestions and self.result.status == "done" and not self.background then return self:linger() end
    -- Closing stdin lets the process exit; on_exit reports the turn. With
    -- background tasks that is after they end and the agent has reacted.
    pcall(vim.fn.chanclose, self.job, "stdin")
  end
end

-- The turn is over, but a suggested prompt comes only after its result and
-- only while stdin is open; when there is none, nothing says so. The process
-- is kept for it a little longer, no longer counting as the running turn.
function M:linger()
  local job = self.job
  self.lingering = job
  vim.defer_fn(function() self:release(job) end, M.suggestion_ms)
  self:finish(self.result)
end

-- Let a lingering process exit.
function M:release(job)
  if not job or self.lingering ~= job then return end
  self.lingering = nil
  pcall(vim.fn.chanclose, job, "stdin")
end

function M:finish(result)
  self.job = nil
  for id in pairs(self.requests) do self.hooks.resolved(id) end
  self.requests = {}
  for _, item in pairs(self.tools) do
    if item.status == "running" then
      item.status = self.interrupted and "stopped" or "error"
      self.hooks.item(item)
    end
  end
  self.tools = {}
  self.hooks.done(result)
end

function M:send(input)
  if self.job then return false, "A turn is already running" end
  local session = self.session
  local argv = M.argv(session)
  if vim.fn.executable(argv[1]) ~= 1 then return false, "Claude Code is not installed (`claude` not found)." end
  self:release(self.lingering)
  self.result, self.interrupted, self.counts, self.filters, self.streams = nil, false, {}, {}, nil
  self.background = false
  local stderr = {}
  if vim.fn.isdirectory(session.cwd or "") ~= 1 then
    return false, "The session's directory no longer exists: " .. tostring(session.cwd)
  end
  local spawned, job
  spawned, job = pcall(vim.fn.jobstart, argv, {
    cwd = session.cwd,
    on_stdout = common.line_reader(function(line)
      local ok, message = pcall(vim.json.decode, line)
      if ok and type(message) == "table" then
        if job ~= self.job then
          -- This process's turn is over: all it has left to say is a suggestion.
          if job == self.lingering and message.type == "prompt_suggestion" then
            self:release(job)
            self.hooks.suggestion(message.suggestion)
          end
          return
        end
        local handled, err = xpcall(function() self:handle(message) end, debug.traceback)
        if not handled then self.hooks.item({ type = "notice", level = "error", text = "avi: " .. err }) end
      end
    end),
    on_stderr = function(_, data)
      for _, line in ipairs(data) do
        if line ~= "" then
          stderr[#stderr + 1] = line
          if #stderr > 20 then table.remove(stderr, 1) end
        end
      end
    end,
    on_exit = function(_, code)
      if job ~= self.job then return end
      local result = self.result
      if not result then
        local text = table.concat(stderr, "\n")
        if self.interrupted then
          result = { status = "interrupted" }
        else
          result = { status = "failed", error = text ~= "" and text or ("claude exited with status " .. code) }
          if text:find("No conversation found") then
            self.hooks.session({ tool_session_id = false })
            result.resume_failed = true
          end
        end
      end
      self:finish(result)
    end,
  })
  if not spawned or job <= 0 then return false, "Could not start Claude Code." end
  self.job = job
  local prefix = input.history or ""
  if session.mode == "ask" and not (input.text or ""):match("^/") then prefix = prefix .. common.mode_prefix.ask end
  local message = vim.tbl_extend("force", input, { text = prefix .. (input.text or "") })
  self:write({ type = "user", message = { role = "user", content = M.content(message) } })
  return true
end

function M:interrupt()
  if not self.job then return end
  self.interrupted = true
  self:write({ type = "control_request", request_id = "avi-" .. vim.uv.hrtime(), request = { subtype = "interrupt" } })
  local job = self.job
  vim.defer_fn(function()
    if self.job == job then vim.fn.jobstop(job) end
  end, 3000)
end

function M:steer(_, callback)
  callback(false)
end

function M:busy()
  return self.job ~= nil
end

function M:close()
  if self.lingering then
    vim.fn.jobstop(self.lingering)
    self.lingering = nil
  end
  if self.job then
    self.interrupted = true
    vim.fn.jobstop(self.job)
  end
end

return M
