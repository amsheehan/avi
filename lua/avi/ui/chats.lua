-- The floating list of one agent's chats: the conversations that belong to no
-- project.
local client = require("avi.client")
local picker = require("avi.ui.picker")
local remote = require("avi.remote")
local sidebar = require("avi.ui.sidebar")
local M = {}

local name_limit = 60

function M.search(provider, open)
  local title = "Search " .. sidebar.agent_names[provider] .. " chats"
  picker.input({ prompt = title .. ": " }, function(query)
    if vim.trim(query) == "" then return end
    local matches, err = client.call("chat_search", { provider = provider, query = query })
    if not matches then return vim.notify(err, vim.log.levels.WARN) end
    picker.open({
      title = title, items = matches, filter = false,
      format = function(hit)
        local name = sidebar.truncate(hit.name or hit.session, 24)
        return hit.item and (name .. "  ·  " .. hit.preview) or hit.preview
      end,
      on_choice = function(hit) open(hit.session, hit.item) end,
    })
  end)
end

local function label(session, width)
  local icon = sidebar.icon(sidebar.session_status(session))
  local cloud = remote.mark(session)
  local name = sidebar.truncate(session.name or session.id, name_limit - vim.fn.strdisplaywidth(cloud)) .. cloud
  local padding = string.rep(" ", width - vim.fn.strdisplaywidth(name))
  return icon .. " " .. name .. padding .. (session.unread and "  ●  " or "     ") .. sidebar.ago(client.latest(session))
end

-- actions: open(session), new(provider), rename(session), delete(session), search().
function M.open(provider, actions)
  local width = 20
  local items = { {} } -- the first one has no session: it starts a new chat
  for _, session in ipairs(client.chats(provider)) do
    items[#items + 1] = { session = session }
    width = math.max(width, math.min(name_limit, vim.fn.strdisplaywidth((session.name or session.id) .. remote.mark(session))))
  end
  local function on_chat(action)
    return function(item) if item.session then action(item.session) else M.open(provider, actions) end end
  end
  local function new() actions.new(provider) end
  picker.open({
    title = sidebar.agent_names[provider] .. " chats", items = items, filter = false,
    footer = "Enter open · / search · n new · R rename · D delete",
    format = function(item) return item.session and label(item.session, width) or "+ New chat" end,
    on_choice = function(item) if item.session then actions.open(item.session) else new() end end,
    keys = { ["/"] = actions.search, n = new, R = on_chat(actions.rename), D = on_chat(actions.delete) },
  })
end

return M
