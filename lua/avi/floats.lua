-- The floating terminals of a project: shells in avi's private tmux server,
-- named after the project's folder and numbered from 1.
local tmux = require("avi.tmux")
local util = require("avi.util")
local M = {}

function M.name(directory)
  return "float-" .. vim.fn.sha256(directory):sub(1, 12)
end

function M.session(name, number)
  return number == 1 and name or (name .. "_" .. number)
end

-- Each number has its own colour, wherever the terminal is shown.
function M.highlight(number)
  return "AviTerminal" .. ((number - 1) % 6 + 1)
end

-- The number of a tmux session among the terminals called `name`, or nil.
function M.number(name, session)
  if session == name then return 1 end
  return vim.startswith(session, name .. "_") and tonumber(session:sub(#name + 2)) or nil
end

function M.kill(name)
  for session in pairs(tmux.sessions()) do
    if M.number(name, session) then tmux.kill(session) end
  end
end

-- What each terminal's shell has started: name -> { { number, command }, ... },
-- by number. A shell at its prompt is left out. Of several commands, the one in
-- front counts.
function M.running()
  local shells = {} -- process id -> tmux session
  local panes = tmux.run({ "list-panes", "-a", "-F", "#{pane_pid} #{session_name}" })
  for pid, session in panes.stdout:gmatch("(%d+) (float%-[^\n]+)") do shells[pid] = session end
  if not next(shells) then return {} end
  local commands, front = {}, {}
  for line in util.exec({ "ps", "-A", "-ww", "-o", "ppid=,stat=,args=" }).stdout:gmatch("[^\n]+") do
    local parent, status, command = line:match("^%s*(%d+)%s+(%S+)%s+(.+)$")
    local session = shells[parent]
    if session and not status:find("Z") and (not commands[session] or status:find("+", 1, true) and not front[session]) then
      -- The folders of a program and its script only make it harder to recognise.
      command = command:gsub("^/%S*/(%S)", "%1"):gsub("^(%S+ )/%S*/(%S)", "%1%2")
      commands[session] = vim.fn.strcharpart(command, 0, 200)
      front[session] = status:find("+", 1, true) ~= nil
    end
  end
  local found = {}
  for session, command in pairs(commands) do
    local name, number = session:match("^(float%-%x+)_(%d+)$")
    name = name or session
    found[name] = found[name] or {}
    table.insert(found[name], { number = tonumber(number or 1), command = command })
  end
  for _, list in pairs(found) do table.sort(list, function(a, b) return a.number < b.number end) end
  return found
end

return M
