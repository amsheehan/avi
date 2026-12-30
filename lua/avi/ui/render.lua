-- Turns transcript items into buffer lines and highlights.
local agents = require("avi.agents")
local M = {}

M.highlights = {
  AviUserBar = "AviUser", AviUserLine = "CursorLine", AviDim = "Comment", AviTool = "Function",
  AviError = "DiagnosticError", AviWarn = "DiagnosticWarn", AviOk = "DiagnosticOk", AviAdd = "Added",
  AviDel = "Removed", AviTitle = "Title", AviAccent = "Special", AviInfo = "DiagnosticInfo",
  AviPlan = "Statement", AviUnread = "DiagnosticError", AviOpen = "AviAccent",
  AviFaded = "AviDim",
  AviLogoV = "Normal",
}

function M.setup_highlights()
  for name, link in pairs(M.highlights) do
    vim.api.nvim_set_hl(0, name, { link = link, default = true })
  end
  vim.api.nvim_set_hl(0, "AviBold", { bold = true, default = true })
  vim.api.nvim_set_hl(0, "AviNoCursor", { blend = 100, nocombine = true, default = true })
  -- Your own messages: bold, on a band of background, so they stand apart from the agent's.
  vim.api.nvim_set_hl(0, "AviUser", { fg = "#a6d5ff", bold = true, default = true })
  vim.api.nvim_set_hl(0, "AviPin", { fg = "#ff79c6", bold = true, default = true })
  local ok = vim.api.nvim_get_hl(0, { name = "DiagnosticOk", link = false })
  vim.api.nvim_set_hl(0, "AviAnswer", { fg = ok.fg, bold = true, default = true })
  -- Floating terminals 1 to 6. No red: that means a failure.
  for number, colour in ipairs({ "#3d9be9", "#2fae7a", "#c678dd", "#e08a2e", "#1fb5c4", "#a3a635" }) do
    vim.api.nvim_set_hl(0, "AviTerminal" .. number, { fg = colour, default = true })
  end
  vim.api.nvim_set_hl(0, "AviLogoLetters", { fg = "#e5a50a", default = true })
  vim.api.nvim_set_hl(0, "AviLogoDiamond", { fg = "#1f9a60", default = true })
end

local read_only = {
  cat = true, ls = true, find = true, grep = true, rg = true, sed = true, head = true, tail = true, wc = true,
  pwd = true, which = true, tree = true, fd = true, stat = true, file = true, awk = true, sort = true,
}
local read_only_git = { status = true, diff = true, log = true, show = true, branch = true, blame = true }

local function explored(command)
  local first, second = command:match("^%s*(%S+)%s*(%S*)")
  if first == "git" then return read_only_git[second] == true end
  return read_only[first] == true
end

local function short_path(path, cwd)
  if type(path) ~= "string" then return "" end
  if cwd and vim.startswith(path, cwd .. "/") then return path:sub(#cwd + 2) end
  return vim.fn.fnamemodify(path, ":~")
end

local function line_count(text)
  if type(text) ~= "string" or text == "" then return 0 end
  local _, count = text:gsub("\n", "")
  return count + (text:sub(-1) ~= "\n" and 1 or 0)
end

local function first_line(text)
  return (tostring(text or ""):match("^[^\n]*") or "")
end

-- One-line description of a tool call: verb, detail.
function M.tool_summary(item, cwd)
  local input = type(item.input) == "table" and item.input or {}
  local name = item.name or "Tool"
  if name == "Bash" then
    local command = tostring(input.command or "")
    return explored(command) and "Explored" or "Ran", first_line(command)
  elseif name == "Read" then
    return "Read", short_path(input.file_path, cwd)
  elseif name == "Write" then
    return "Write", short_path(input.file_path, cwd) .. "  +" .. line_count(input.content)
  elseif name == "Edit" or name == "MultiEdit" or name == "NotebookEdit" then
    if type(input.files) == "table" then
      return "Edit", table.concat(vim.tbl_map(function(path) return short_path(path, cwd) end, input.files), ", ")
    end
    local added, removed = line_count(input.new_string), line_count(input.old_string)
    for _, edit in ipairs(type(input.edits) == "table" and input.edits or {}) do
      added, removed = added + line_count(edit.new_string), removed + line_count(edit.old_string)
    end
    return "Edit", short_path(input.file_path or input.notebook_path, cwd) .. "  +" .. added .. " −" .. removed
  elseif name == "Glob" or name == "Grep" then
    return "Search", tostring(input.pattern or "") .. (input.path and ("  in " .. short_path(input.path, cwd)) or "")
  elseif name == "Task" or name == "Agent" then
    return "Agent", agents.label(item)
  elseif name == "WebFetch" then
    return "Fetch", tostring(input.url or "")
  elseif name == "WebSearch" then
    return "Search web", tostring(input.query or "")
  elseif name == "Skill" then
    return "Skill", tostring(input.skill or "")
  end
  local detail = ""
  if next(input) then
    local ok, encoded = pcall(vim.json.encode, input)
    detail = ok and encoded or ""
  end
  return name, detail
end

local function truncate(text, width)
  text = text:gsub("[\r\n\t]", " ")
  if vim.fn.strdisplaywidth(text) <= width then return text end
  return vim.fn.strcharpart(text, 0, math.max(1, width - 1)) .. "…"
end

local function split(text)
  local clean = tostring(text or ""):gsub("\r", "")
  return vim.split(clean, "\n", { plain = true })
end

local function push(out, text, group, line_group)
  -- A buffer line cannot contain a newline; callers split what should wrap.
  out.lines[#out.lines + 1] = (text:gsub("[\r\n]+", " "))
  if group or line_group then
    out.marks[#out.marks + 1] = { line = #out.lines - 1, group = group, line_group = line_group }
  end
end

local function push_mark(out, col_start, col_end, group)
  out.marks[#out.marks + 1] = { line = #out.lines - 1, col_start = col_start, col_end = col_end, group = group }
end

-- What the user wrote, and the names of the files that went with it.
local function push_prompt(out, text, labels)
  for _, line in ipairs(vim.split(text or "", "\n", { plain = true })) do
    push(out, "┃ " .. line, "AviUser", "AviUserLine")
    push_mark(out, 0, 3, "AviUserBar")
  end
  for _, label in ipairs(labels or {}) do push(out, "┃ ⌁ " .. label, "AviDim", "AviUserLine") end
  push(out, "")
end

-- A bar of `cells`, as its filled and empty parts. Anything above nothing
-- shows, and only the whole fills it.
function M.meter(fraction, cells)
  local filled = math.floor(fraction * cells + 0.5)
  if fraction > 0 then filled = math.max(1, filled) end
  if fraction < 1 then filled = math.min(cells - 1, filled) end
  filled = math.min(cells, filled)
  return string.rep("▰", filled), string.rep("▱", cells - filled)
end

local agent_names = { codex = "Codex", gemini = "Gemini" }
local status_icons = { running = "◌", done = "●", error = "✗", stopped = "■" }
local status_groups = { running = "AviInfo", done = "AviDim", error = "AviError", stopped = "AviDim" }

local function tool_details(out, item, indent)
  local input = type(item.input) == "table" and item.input or {}
  local pad = string.rep(" ", indent)
  local function block(text, group, limit)
    local lines = split(text)
    for index, line in ipairs(lines) do
      if index > (limit or 60) then
        push(out, pad .. "… " .. (#lines - index + 1) .. " more lines", "AviDim")
        break
      end
      push(out, pad .. line, group)
    end
  end
  if item.name == "Bash" then
    block("$ " .. tostring(input.command or ""), "AviTool")
  elseif item.name == "Edit" and input.old_string then
    for _, line in ipairs(split(input.old_string)) do push(out, pad .. "- " .. line, "AviDel") end
    for _, line in ipairs(split(input.new_string)) do push(out, pad .. "+ " .. line, "AviAdd") end
  elseif item.name == "MultiEdit" and type(input.edits) == "table" then
    for _, edit in ipairs(input.edits) do
      for _, line in ipairs(split(edit.old_string)) do push(out, pad .. "- " .. line, "AviDel") end
      for _, line in ipairs(split(edit.new_string)) do push(out, pad .. "+ " .. line, "AviAdd") end
    end
  elseif item.name == "Write" and input.content then
    for index, line in ipairs(split(input.content)) do
      if index > 40 then
        push(out, pad .. "… more", "AviDim")
        break
      end
      push(out, pad .. "+ " .. line, "AviAdd")
    end
  elseif next(input) and not input.files then
    local ok, encoded = pcall(vim.json.encode, input)
    if ok then block(encoded, "AviDim", 20) end
  end
  if type(item.output) == "string" and item.output ~= "" then
    for index, line in ipairs(split(item.output)) do
      if index > 60 then
        push(out, pad .. "… more output", "AviDim")
        break
      end
      local group = "AviDim"
      if line:match("^%+") then group = "AviAdd" elseif line:match("^%-") then group = "AviDel" end
      push(out, pad .. line, item.name == "Edit" and group or "AviDim")
    end
  end
  if item.exit_code and item.exit_code ~= 0 then push(out, pad .. "exit " .. item.exit_code, "AviError") end
end

local function tool_line(out, item, context, indent)
  local verb, detail = M.tool_summary(item, context.cwd)
  local children = context.children and context.children[item.id] or {}
  local steps = 0
  for _, child in ipairs(children) do
    if child.type == "tool" then steps = steps + 1 end
  end
  local count = steps > 0 and ("  · " .. steps .. (steps == 1 and " step" or " steps")) or ""
  local pad = string.rep(" ", indent)
  local icon = status_icons[item.status] or "●"
  local expanded = context.expanded and context.expanded[item.id]
  local prefix = pad .. icon .. " " .. verb .. "  "
  local hint = (context.width or 100) >= 52 and indent == 2 and agents.is_agent(item) and "  go ↗" or ""
  local width = (context.width or 100) - vim.fn.strdisplaywidth(prefix .. count .. hint) - 2
  local line = prefix .. truncate(detail, math.max(agents.is_agent(item) and 25 or 20, width)) .. count
  push(out, line .. hint)
  push_mark(out, #pad, #pad + #icon, status_groups[item.status] or "AviDim")
  if item.status == "running" then
    out.running = out.running or {}
    table.insert(out.running, { line = #out.lines - 1, column = #pad })
  end
  push_mark(out, #pad + #icon + 1, #pad + #icon + 1 + #verb, item.status == "error" and "AviError" or "AviTool")
  push_mark(out, #prefix, #line, "AviDim")
  if hint ~= "" then push_mark(out, #line, -1, "AviAccent") end
  if not expanded then return end
  tool_details(out, item, indent + 4)
  for _, child in ipairs(children) do
    if child.type == "tool" then
      tool_line(out, child, context, indent + 4)
    elseif child.type == "assistant" and vim.trim(child.text or "") ~= "" then
      for _, line in ipairs(split(child.text)) do push(out, pad .. "    " .. line, "AviDim") end
    end
  end
end

local function question_block(out, item)
  for _, question in ipairs(item.questions or {}) do
    for index, line in ipairs(split(question.question)) do
      push(out, (index == 1 and ("  ? " .. (question.header and (question.header .. ": ") or "")) or "    ") .. line, "AviWarn")
    end
    for index, option in ipairs(question.options or {}) do
      local description = option.description and option.description ~= "" and ("  — " .. option.description) or ""
      push(out, "      " .. index .. ". " .. tostring(option.label) .. description, "AviDim")
    end
    local answer = item.answers and item.answers[question.question] or item.answer_text
    if answer then push(out, "    → " .. tostring(answer), "AviOk") end
  end
end

local review_states = {
  posted = "posted to GitHub", held = "not posted yet", none = "not posted", failed = "could not be posted",
  session = "in this session only",
}
local severity_groups = { critical = "AviError", major = "AviWarn", minor = "AviDim" }

local function review_block(out, item)
  local round = item.round > 1 and (", round " .. item.round) or ""
  local state = review_states[item.posted]
  push(out, "╭─ Review of #" .. item.pr.number .. round .. (state and ("  · " .. state) or ""), "AviPlan")
  local function row(text, group)
    push(out, "│ " .. text)
    push_mark(out, 0, 3, "AviPlan")
    if group then push_mark(out, #"│ ", -1, group) end
  end
  local summary = vim.trim(item.summary or "")
  if summary ~= "" then
    for _, line in ipairs(split(summary)) do row(line) end
  end
  for index, finding in ipairs(item.findings) do
    if index > 1 or summary ~= "" then row("") end
    local place = finding.file and (finding.file .. (finding.line and (":" .. finding.line) or "") .. "  ") or ""
    row(finding.severity .. "  " .. place .. finding.title, severity_groups[finding.severity])
    local body = vim.trim(finding.body or "")
    if body ~= "" then
      for _, line in ipairs(split(body)) do row("  " .. line) end
    end
  end
  if #item.findings == 0 then
    if summary ~= "" then row("") end
    row("No findings.")
  end
  push(out, "╰─", "AviPlan")
end

-- Render one item. context: { cwd, width, expanded = { [id] = true },
-- children = { [parent id] = { items } }, pinned = id of the first prompt,
-- pin_height = lines to leave free for it }.
-- Returns { lines = {...}, marks = { { line, col_start, col_end, group, line_group } },
-- running = { { line, column } } or nil: the icons of tool calls in progress }.
function M.item(item, context)
  local out = { lines = {}, marks = {} }
  if item.id and item.id == context.agent then
    local input = item.input or {}
    push(out, "  Assignment", "AviTitle")
    for _, line in ipairs(split(input.prompt or agents.label(item))) do
      push(out, "┃ " .. line, "AviUser", "AviUserLine")
    end
    push(out, "")
    return out
  end
  if item.parent ~= context.agent then return out end
  local kind = item.type
  if kind == "user" and context.pinned == item.id then
    -- The pinned prompt floats over these lines; see update_pin in ui/chat.lua.
    for _ = 1, context.pin_height or 1 do push(out, "") end
    for _, label in ipairs(item.attachments or {}) do push(out, "┃ ⌁ " .. label, "AviDim", "AviUserLine") end
    push(out, "")
  elseif kind == "user" then
    push_prompt(out, item.text, item.attachments)
  elseif kind == "assistant" then
    if vim.trim(item.text or "") == "" then return out end
    for _, line in ipairs(split(vim.trim(item.text))) do push(out, line) end
    push(out, "")
  elseif kind == "thinking" then
    local lines = split(vim.trim(item.text or ""))
    if context.expanded and context.expanded[item.id] then
      push(out, "  ✻ Thinking", "AviDim")
      for _, line in ipairs(lines) do push(out, "    " .. line, "AviDim") end
    else
      push(out, "  ✻ Thinking  " .. truncate(lines[#lines] or "", math.max(20, (context.width or 100) - 20)), "AviDim")
    end
  elseif kind == "tool" then
    tool_line(out, item, context, 2)
  elseif kind == "plan" then
    local state = item.decision == "approved" and "approved" or item.decision == "revise" and "revision requested"
      or item.status == "running" and "awaiting review" or nil
    push(out, "╭─ Plan" .. (state and ("  · " .. state) or ""), "AviPlan")
    for _, line in ipairs(split(vim.trim(item.text or ""))) do
      push(out, "│ " .. line)
      push_mark(out, 0, 3, "AviPlan")
    end
    push(out, "╰─", "AviPlan")
    push(out, "")
  elseif kind == "question" then
    question_block(out, item)
    push(out, "")
  elseif kind == "review" then
    review_block(out, item)
    push(out, "")
  elseif kind == "notice" then
    local lines = split(item.text)
    for index, line in ipairs(lines) do
      push(out, (index == 1 and (item.level == "error" and "  ✗ " or "  · ") or "    ") .. line,
        item.level == "error" and "AviError" or "AviDim")
    end
    push(out, "")
  end
  return out
end

local todo_icons = { completed = "✓", in_progress = "▸", pending = "○" }

-- The live tail of a transcript: unfinished todos, a pending request and a
-- working indicator. context adds: session, workspace, todos, now. The result's
-- `sweep` says where the working indicator is, for motion.sweep.
function M.footer(context)
  local out = { lines = {}, marks = {} }
  local function working(icon, text, rest)
    push(out, "  " .. icon .. " " .. text .. rest, "AviInfo")
    out.sweep = { line = #out.lines - 1, icon = 2, from = #icon + 3, text = text, group = "AviInfo" }
  end
  local session = context.session
  local active = session.agent == "active"
  local agent = context.delegate
  if agent then
    local output = agent.output
    local children = context.children[agent.id] or {}
    local last = children[#children]
    if type(output) == "string" and vim.trim(output) ~= ""
        and not (last and last.type == "assistant" and vim.trim(last.text) == vim.trim(output)) then
      push(out, "  Result", agent.status == "error" and "AviError" or "AviTitle")
      for _, line in ipairs(split(output)) do push(out, line) end
      push(out, "")
    elseif not last then
      push(out, agent.status == "running" and "  Waiting for activity…" or "  No steps reported.", "AviDim")
    end
    active = agent.status == "running"
  end
  -- On their way to a cloud machine, which adds them to the transcript.
  for _, message in ipairs(not agent and session.sending or {}) do push_prompt(out, message.text, message.labels) end
  local todos = context.todos
  if todos and active then
    local completed = 0
    for _, todo in ipairs(todos) do completed = completed + (todo.status == "completed" and 1 or 0) end
    if completed < #todos then
      local filled, empty = M.meter(completed / #todos, 8)
      local title = "  Tasks  "
      push(out, title .. filled .. empty .. " " .. completed .. "/" .. #todos)
      push_mark(out, 0, #title, "AviTitle")
      push_mark(out, #title, #title + #filled, "AviOk")
      push_mark(out, #title + #filled, -1, "AviDim")
      for _, todo in ipairs(todos) do
        push(out, "    " .. (todo_icons[todo.status] or "○") .. " " .. tostring(todo.text),
          todo.status == "completed" and "AviDim" or todo.status == "in_progress" and "AviInfo" or nil)
      end
      push(out, "")
    end
  end
  local request = session.requests and session.requests[1]
  if agent then
    local keys = context.width and context.width < 58 and "  ·  [a ]a  ·  gA list" or "  ·  [a ]a switch  ·  gA list  ·  q parent"
    push(out, "  " .. (status_icons[agent.status] or "○") .. " Agent " .. (agents.status[agent.status] or "unknown")
      .. keys, status_groups[agent.status])
    if request then push(out, "  Parent session", "AviTitle") else return out end
  end
  if request then
    if request.kind == "approval" then
      push(out, "  ⚠ Approval needed: " .. tostring(request.title or request.tool), "AviWarn")
      local detail = type(request.detail) == "table" and request.detail or {}
      local shown = detail.command or detail.file_path or detail.reason
      if shown then
        for index, line in ipairs(split(shown)) do
          if index > 12 then break end
          push(out, "      " .. line)
        end
      elseif next(detail) then
        local ok, encoded = pcall(vim.json.encode, detail)
        if ok then push(out, "      " .. truncate(encoded, 200), "AviDim") end
      end
      push(out, "    ga  review   ·   or type a reply to decline with guidance", "AviDim")
    elseif request.own then
      -- A typed message would not answer it: it sets the question aside and runs as any other.
      push(out, "  ⚠ avi has a question", "AviWarn")
      push(out, "    ga  answer", "AviDim")
    elseif request.kind == "question" then
      push(out, "  ⚠ The agent has a question", "AviWarn")
      push(out, "    ga  answer   ·   or type a reply", "AviDim")
    elseif request.kind == "plan" then
      push(out, "  ⚠ Plan ready for review", "AviWarn")
      push(out, "    ga  approve or revise   ·   or type what to change", "AviDim")
    end
    push(out, "")
  elseif active then
    local elapsed = math.max(0, (context.now or os.time()) - (session.started_at or os.time()))
    local clock = elapsed >= 60 and (math.floor(elapsed / 60) .. "m " .. (elapsed % 60) .. "s") or (elapsed .. "s")
    working("◐", (agent_names[session.provider] or "Claude") .. " is working", "  · " .. clock)
  elseif context.workspace and context.workspace.status == "preparing" then
    local setup = context.workspace.setup
    working("◌", setup and setup.status == "running" and ("Running setup: " .. first_line(setup.command))
      or "Preparing the worktree…", "")
  end
  local queue = not agent and session.queue or {}
  if #queue > 0 then
    push(out, "  Queued (" .. #queue .. ")", "AviTitle")
    for index, message in ipairs(queue) do
      push(out, "    " .. index .. ". " .. truncate(first_line(message.text), math.max(20, (context.width or 100) - 10)), "AviDim")
    end
    push(out, "    <Leader>q  send one now, edit or remove", "AviDim")
  end
  return out
end

return M
