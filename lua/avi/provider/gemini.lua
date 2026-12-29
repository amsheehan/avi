-- Gemini adapter, through Google's Antigravity CLI. One `agy acp` process per
-- session speaks the Agent Client Protocol; it is started on the first send
-- and closed by the daemon when idle.
local common = require("avi.provider.common")
local rpc = require("avi.rpc")
local util = require("avi.util")
local M = {}
M.__index = M

M.cancel_ms = 5000 -- how long a cancelled turn may take to end

function M.new(session, hooks)
  return setmetatable({
    session = session, hooks = hooks, requests = {}, filters = {}, begun = {}, tools = {}, allowed = {}, turn = 0, created = os.time(),
  }, M)
end

-- agy's own folder, with its settings, conversations and plans.
local function root() return vim.env.AVI_GEMINI_DIR or (vim.env.HOME .. "/.gemini/antigravity-cli") end

-- `agy acp` takes its permissions from settings.json only, where the user may
-- have allowed everything. So it reads a copy of the user's settings with this
-- session's permission level in it. Returns the copy's folder, as agy wants
-- it: relative to its own.
function M.write_settings(session)
  local settings = util.read_json(root() .. "/settings.json") or {}
  local function add(list, rule)
    settings.permissions = settings.permissions or {}
    settings.permissions[list] = vim.list_extend(settings.permissions[list] or {}, { rule })
  end
  local level = session.mode == "ask" and "read" or session.permission
  settings.toolPermission = level == "auto" and "always-proceed" or "request-review"
  if level == "read" then add("deny", "write_file(*)") end
  if level == "ask" then add("ask", "write_file(*)") end
  if session.autosave == "commit" or session.autosave == "push" then
    -- Saving work must not raise an approval prompt on every turn.
    for _, command in ipairs({ "add", "commit", "status" }) do add("allow", "command(git " .. command .. ")") end
    if session.autosave == "push" then add("allow", "command(git push)") end
  end
  local directory = "avi/" .. level .. "-" .. (session.autosave or "off")
  local ok, err = util.write_json(root() .. "/" .. directory .. "/settings.json", settings)
  return ok and directory, err
end

local statuses = { completed = "done", failed = "error", stopped = "stopped" }
local steps = { done = "completed", completed = "completed", in_progress = "in_progress" }

local function content_text(content)
  local parts = {}
  for _, part in ipairs(type(content) == "table" and content or {}) do
    if part.type == "content" and part.content.type == "text" then parts[#parts + 1] = part.content.text end
  end
  return table.concat(parts, "\n")
end

-- Plans and other notes are files in agy's own folder: writing them is not a
-- change to the work.
local function is_note(input)
  local path = type(input) == "table" and input.Path
  return type(path) == "string" and vim.startswith(path, root() .. "/brain/") and not path:find("..", 1, true)
end

local function is_plan(input)
  local about = type(input.ArtifactMetadata) == "table" and input.ArtifactMetadata or {}
  return is_note(input) and type(input.Content) == "string"
    and (about.RequestFeedback == true or vim.fs.basename(input.Path):find("plan", 1, true) ~= nil)
end

-- What a tool call is about, in the names the transcript knows.
local function describe(call)
  local input = type(call.rawInput) == "table" and call.rawInput or {}
  local name = call.name or call.title or "Tool"
  if call.kind == "execute" then return "Bash", { command = input.CommandLine or call.title } end
  if name == "read_file" then return "Read", { file_path = input.Path } end
  if name == "write_file" then return "Write", { file_path = input.Path, content = input.Content } end
  if call.kind == "edit" then
    if input.Target then
      return "Edit", { file_path = input.Path, old_string = input.Target, new_string = input.Replacement }
    end
    return "Edit", { files = vim.tbl_map(function(location) return location.path end, call.locations or {}) }
  end
  if name == "search_web" then return "WebSearch", { query = input.query } end
  if name == "invoke_subagent" then
    return "Agent", { name = input.Role, prompt = input.Prompt, subagent_type = input.TypeName }
  end
  return name, input
end

function M:tool(update)
  -- An update may carry only what changed.
  local call = vim.tbl_extend("force", self.tools[update.toolCallId] or {}, update)
  self.tools[call.toolCallId] = call
  local input = type(call.rawInput) == "table" and call.rawInput or {}
  local status = statuses[call.status] or "running"
  if call.name == "update_steps" then
    local todos = {}
    for _, step in ipairs(input.steps or {}) do
      todos[#todos + 1] = { text = step.title, status = steps[step.status] or "pending" }
    end
    return self.hooks.item({ id = "todos", type = "todos", todos = todos })
  elseif call.name == "ask_question" then
    local questions = {}
    for _, question in ipairs(input.questions or {}) do
      questions[#questions + 1] = {
        question = question.question,
        options = vim.tbl_map(function(option) return { label = option } end, question.options or {}),
      }
    end
    return self.hooks.item({ id = call.toolCallId, type = "question", questions = questions, status = status })
  elseif is_plan(input) then
    return self.hooks.item({ id = call.toolCallId, type = "plan", text = input.Content, status = "done" })
  end
  local name, shown = describe(call)
  local output = content_text(call.content):gsub("\r\n", "\n")
  local exit_code
  if name == "Bash" then
    output = output:gsub("^Command exited with code %-?%d+%.\n\n", ""):gsub("^Command output:\n", "")
    exit_code = type(call.rawOutput) == "table" and tonumber(call.rawOutput.exit_code) or nil
  end
  self.hooks.item({
    id = call.toolCallId, type = "tool", name = name, input = common.trim(shown), status = status,
    output = output ~= "" and common.trim(output) or nil, exit_code = exit_code,
  })
  if self.guidance and self.guidance.item == call.toolCallId and status ~= "running" and not self.interrupted then
    self:guide()
  end
end

-- Send what the user wrote when declining a request. agy takes it only once
-- the declined call has ended.
function M:guide()
  local text = self.guidance.text
  self.guidance = nil
  self:prompt({ text = text })
end

function M:text(kind, update)
  local text = type(update.content) == "table" and update.content.text
  if type(text) ~= "string" then return end
  -- Steps are numbered per conversation, and a session can go through several.
  local id = table.concat({ self.session.tool_session_id, update.messageId or (self.created .. "-" .. self.turn), kind }, ":")
  if kind == "assistant" then
    self.filters[id] = self.filters[id] or common.title_filter()
    local title
    text, title = self.filters[id](text)
    if title then self.hooks.session({ title = title }) end
    if not self.begun[id] then text = text:gsub("^%s+", "") end -- messages start with blank lines
    self.begun[id] = self.begun[id] or text ~= ""
  end
  if text ~= "" then self.hooks.delta(id, kind, text) end
end

function M:notification(message)
  local params = message.params or {}
  if message.method ~= "session/update" or params.sessionId ~= self.session.tool_session_id then return end
  local update = params.update
  local kind = update.sessionUpdate
  if kind == "agent_message_chunk" then
    self:text("assistant", update)
  elseif kind == "agent_thought_chunk" then
    self:text("thinking", update)
  elseif kind == "tool_call" or kind == "tool_call_update" then
    self:tool(update)
  elseif kind == "usage_update" then
    self.hooks.session({ context_tokens = update.used, context_window = update.size })
  end
end

-- The choices of a form's field: { const, title } each.
local function choices(field)
  return field.oneOf or (type(field.items) == "table" and (field.items.anyOf or field.items.oneOf)) or {}
end

local function permission(params, id)
  local call = params.toolCall
  local tool, input = describe(call)
  return {
    kind = "approval", title = tool, tool = tool, item = call.toolCallId, options = params.options,
    detail = common.trim(input), subject = tool .. ":" .. (input.command or ""), rpc_id = id,
  }
end

local function form(params, id)
  local fields = params.requestedSchema.properties
  local keys = vim.tbl_filter(function(key) return not key:match("_other$") end, vim.tbl_keys(fields))
  table.sort(keys)
  local questions = {}
  for _, key in ipairs(keys) do
    questions[#questions + 1] = {
      id = key, question = fields[key].title or key, multiSelect = fields[key].type == "array" or nil,
      options = vim.tbl_map(function(choice) return { label = choice.title } end, choices(fields[key])),
    }
  end
  return { kind = "question", title = "Question", questions = questions, fields = fields, item = params.toolCallId, rpc_id = id }
end

function M:reply(request, result)
  self.requests[request.id] = nil
  return self.client:send({ id = request.rpc_id, result = result })
end

function M:allow(request)
  for _, option in ipairs(request.options) do
    if option.kind == "allow_once" then
      return self:reply(request, { outcome = { outcome = "selected", optionId = option.optionId } })
    end
  end
end

function M:server_request(message)
  local params, request = message.params or {}, nil
  if message.method == "session/request_permission" then
    request = permission(params, message.id)
  elseif message.method == "elicitation/create" and params.mode == "form" then
    request = form(params, message.id)
  else
    self.client:send({ id = message.id, error = { code = -32601, message = "Unsupported avi request: " .. message.method } })
    return
  end
  request.id = "gemini-" .. self.turn .. "-" .. tostring(message.id)
  self.requests[request.id] = request
  if request.kind == "approval" and (self.allowed[request.subject] or is_note(params.toolCall.rawInput)) then
    return self:allow(request)
  end
  self.hooks.request(request)
end

-- The form's values for the answers, which are the labels the user picked or
-- a text of their own.
local function form_values(request, response)
  local values = vim.empty_dict()
  for _, question in ipairs(request.questions) do
    local answer = response.answers and response.answers[question.question] or response.message or ""
    local picked = {}
    for _, choice in ipairs(choices(request.fields[question.id])) do
      local found = answer == choice.title
        or question.multiSelect and vim.tbl_contains(vim.split(answer, ", ", { plain = true }), choice.title)
      if found then picked[#picked + 1] = choice.const end
    end
    if #picked > 0 then
      values[question.id] = question.multiSelect and picked or picked[1]
    else
      values[request.fields[question.id .. "_other"] and question.id .. "_other" or question.id] = answer
    end
  end
  return values
end

function M:respond(request, response)
  if not self.requests[request.id] or not self.client then return false end
  if request.kind == "question" then
    return self:reply(request, { action = "accept", content = form_values(request, response) })
  end
  if response.decision == "allow" or response.decision == "allow_session" then
    -- agy offers no "for this session" of its own.
    if response.decision == "allow_session" then self.allowed[request.subject] = true end
    return self:allow(request)
  end
  local sent
  for _, option in ipairs(request.options) do
    if option.kind == "reject_once" then
      sent = self:reply(request, { outcome = { outcome = "selected", optionId = option.optionId } })
    end
  end
  -- There is no "decline with a reason", so follow up with the feedback.
  if sent and response.message then self.guidance = { item = request.item, text = response.message } end
  return sent
end

function M:finish(result)
  if not self.running then return end
  self.running, self.guidance = false, nil
  for id in pairs(self.requests) do self.hooks.resolved(id) end
  self.requests = {}
  for _, call in pairs(self.tools) do
    if not statuses[call.status] then
      self:tool({ toolCallId = call.toolCallId, status = self.interrupted and "stopped" or "failed" })
    end
  end
  self.tools = {}
  self.hooks.done(self.interrupted and { status = "interrupted" } or result)
end

-- Start the process and open the conversation, then call back.
function M:ensure(callback)
  if self.open then return callback() end
  local session = self.session
  local directory, write_error = M.write_settings(session)
  if not directory then return callback({ message = "Could not write Gemini's settings: " .. tostring(write_error) }) end
  local client, start_error
  client, start_error = rpc.start(session.cwd, function(_, message)
    if self.client ~= client then return end
    local ok, err = xpcall(function()
      if message.id ~= nil then self:server_request(message) else self:notification(message) end
    end, debug.traceback)
    if not ok then self.hooks.item({ type = "notice", level = "error", text = "avi: " .. err }) end
  end, function(code, stderr)
    if self.client ~= client then return end
    self.client, self.open = nil, false
    self:finish({ status = "failed", error = "The Antigravity CLI exited (" .. code .. "). " .. stderr })
  end, { name = "agy acp", argv = { common.command("gemini"), "acp", "--cli_dir_name", directory }, jsonrpc = "2.0" })
  if not client then return callback({ message = start_error }) end
  self.client = client

  local function settle(err)
    if err then self:close() end
    self.open = not err
    callback(err)
  end
  local options = {
    { "model", session.model }, { "thought_level", session.effort },
    { "mode", session.mode == "plan" and "plan" or session.permission == "edits" and "accept-edits" or "default" },
  }
  local function configure(index)
    local option = options[index]
    if not option then return settle() end
    if (option[2] or "") == "" then return configure(index + 1) end
    client:request("session/set_config_option", {
      sessionId = session.tool_session_id, configId = option[1], value = option[2],
    }, function(_, err)
      if err then return settle(err) end
      configure(index + 1)
    end)
  end
  client:request("initialize", {
    protocolVersion = 1, clientInfo = { name = "avi", version = "0.2.0" },
    clientCapabilities = { elicitation = { form = vim.empty_dict() } },
  }, function(_, init_error)
    if init_error then return settle(init_error) end
    local saved = session.tool_session_id
    client:request(saved and "session/resume" or "session/new", {
      sessionId = saved, cwd = session.cwd, mcpServers = {},
      _meta = { antigravity = { systemPrompt = { append = session.instructions or common.title_instruction } } },
    }, function(result, err)
      if err and err.code == -32000 then
        err.message = "The Antigravity CLI is not signed in. Run `agy login` in a terminal, then send again."
      elseif err and saved then
        -- The saved conversation is gone: let the daemon replay it in a new one.
        self.hooks.session({ tool_session_id = false })
        err.resume_failed = true
      end
      if err then return settle(err) end
      session.tool_session_id = saved or result.sessionId
      self.hooks.session({ tool_session_id = session.tool_session_id })
      configure(1)
    end)
  end)
end

-- The prompt's content blocks. An image agy cannot be given is named instead.
local image_types = { png = "image/png", jpg = "image/jpeg", jpeg = "image/jpeg", gif = "image/gif", webp = "image/webp" }
local function content(input)
  local blocks = {}
  for _, part in ipairs(input.parts or {}) do
    if part.type == "localImage" then
      local data = util.read_file(part.path)
      local media = image_types[vim.fn.fnamemodify(part.path, ":e"):lower()]
      blocks[#blocks + 1] = data and media and { type = "image", mimeType = media, data = vim.base64.encode(data) }
        or { type = "text", text = "[Attached image: " .. part.path .. "]" }
    elseif part.type == "text" then
      blocks[#blocks + 1] = { type = "text", text = part.text }
    end
  end
  if input.text ~= "" then blocks[#blocks + 1] = { type = "text", text = input.text } end
  return blocks
end

-- A prompt sent during a turn takes that turn over: the earlier prompt is
-- answered at once, and the turn ends with the answer to the last one.
function M:prompt(input)
  self.turn = self.turn + 1
  local turn = self.turn
  self.client:request("session/prompt", { sessionId = self.session.tool_session_id, prompt = content(input) }, function(result, err)
    local usage = result and result.usage
    if type(usage) == "table" then
      self.hooks.session({ usage_delta = {
        input = usage.inputTokens or 0, output = usage.outputTokens or 0,
        cache_read = usage.cachedReadTokens or 0, cache_write = usage.cachedWriteTokens or 0,
      } })
    end
    if turn ~= self.turn then return end
    if self.guidance and not err and not self.interrupted then return self:guide() end
    self:finish(err and { status = "failed", error = err.message } or { status = "done" })
  end)
end

function M:send(input)
  if self.running then return false, "A turn is already running" end
  if vim.fn.executable(common.command("gemini")) ~= 1 then
    return false, "The Antigravity CLI is not installed (`agy` not found)."
  end
  self.running, self.interrupted = true, false
  self:ensure(function(err)
    if not self.running then return end
    if err or self.interrupted then
      return self:finish({ status = "failed", error = err and err.message, resume_failed = err and err.resume_failed })
    end
    local text = input.text or ""
    if self.session.mode == "ask" and not text:match("^/") then text = common.mode_prefix.ask .. text end
    self:prompt({ parts = input.parts, text = (input.history or "") .. text })
  end)
  return true
end

function M:steer(input, callback)
  -- agy takes nothing more while it waits for an answer.
  if not self.running or not self.open or next(self.requests) then return callback(false) end
  self:prompt({ parts = input.parts, text = input.text or "" })
  callback(true)
end

function M:interrupt()
  if not self.client or not self.running then return end
  self.interrupted = true
  for id, request in pairs(self.requests) do
    self:reply(request, request.kind == "question" and { action = "cancel" } or { outcome = { outcome = "cancelled" } })
    self.hooks.resolved(id)
  end
  if self.open then
    self.client:send({ method = "session/cancel", params = { sessionId = self.session.tool_session_id } })
  end
  local turn = self.turn
  vim.defer_fn(function()
    if not self.running or turn ~= self.turn then return end
    self:close()
    self:finish()
  end, M.cancel_ms)
end

function M:busy()
  return self.running == true
end

function M:close()
  if self.client then
    local client = self.client
    self.client, self.open = nil, false
    vim.fn.jobstop(client.job)
  end
end

return M
