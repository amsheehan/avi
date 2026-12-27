-- An agent is a tool call with its own transcript, stored alongside its
-- parent's items. Only this small directory travels with the session list.
local M = {}

function M.is_agent(item)
  return item and item.type == "tool" and (item.name == "Agent" or item.name == "Task")
end

function M.label(item)
  local input = type(item.input) == "table" and item.input or {}
  local name = input.name or input.subagent_type
  local task = input.description or input.prompt or ""
  task = vim.trim(tostring(task)):match("^[^\n]*")
  if type(name) == "string" and name ~= "" and name ~= task then
    task = name .. (task ~= "" and ": " .. task or "")
  end
  return ((task ~= "" and task or "Agent"):gsub("%s+", " "))
end

-- Keep siblings in launch order even when different branches interleave.
function M.directory(items)
  local children, known, result = {}, {}, {}
  for _, item in ipairs(items) do
    if M.is_agent(item) then known[item.id] = true end
  end
  for _, item in ipairs(items) do
    if M.is_agent(item) then
      local parent = known[item.parent] and item.parent or false
      children[parent] = children[parent] or {}
      table.insert(children[parent], item)
    end
  end
  local function visit(parent, depth)
    local siblings = children[parent] or {}
    for index, item in ipairs(siblings) do
      result[#result + 1] = {
        id = item.id, parent = parent or nil, depth = depth, last = index == #siblings, status = item.status,
        label = vim.fn.strcharpart(M.label(item), 0, 120),
      }
      visit(item.id, depth + 1)
    end
  end
  visit(false, 0)
  return result
end

function M.summary(list, width)
  local running, failed = 0, 0
  for _, agent in ipairs(list) do
    if agent.status == "running" then running = running + 1 end
    if agent.status == "error" then failed = failed + 1 end
  end
  local count = #list .. (#list == 1 and " agent" or " agents")
  local text = count
  if running > 0 then text = text .. " · " .. running .. " running" end
  if failed > 0 then text = text .. " · " .. failed .. " failed" end
  if width and vim.fn.strdisplaywidth(text) > width then
    text = count .. (running > 0 and "  ◌" .. running or "") .. (failed > 0 and "  ✗" .. failed or "")
  end
  return text
end

M.status = { running = "running", done = "done", error = "failed", stopped = "stopped" }

return M
