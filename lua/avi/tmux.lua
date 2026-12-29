-- Native terminal sessions live in a private tmux server so they survive the UI.
local util = require("avi.util")
local M = {}

function M.socket()
  return vim.env.AVI_SOCKET or ("avi-" .. vim.uv.os_get_passwd().uid)
end

function M.command(args)
  local command = { "tmux", "-L", M.socket(), "-f", "/dev/null" }
  vim.list_extend(command, args)
  return command
end

function M.run(args)
  return util.exec(M.command(args))
end

function M.available()
  return vim.fn.executable("tmux") == 1
end

function M.sessions()
  local result = M.run({ "list-sessions", "-F", "#{session_name}" })
  local names = {}
  for _, name in ipairs(vim.split(result.stdout, "\n", { trimempty = true })) do names[name] = true end
  return names
end

-- Start `argv` in a detached tmux session.
function M.create(name, directory, argv)
  -- tmux uses the client's working directory when -c is omitted.
  local args = { "new-session", "-d", "-s", name, "--", "/usr/bin/env", "--" }
  vim.list_extend(args, argv)
  -- tmux parses a trailing semicolon as a command separator, even in argv.
  for index, value in ipairs(args) do args[index] = value:gsub(";$", "\\;") end
  -- The UI already names the session; tmux's own status line is noise.
  vim.list_extend(args, { ";", "set-option", "-t", name, "status", "off" })
  local result = util.exec(M.command(args), { cwd = directory })
  if not result.ok then return false, vim.trim(result.stderr) end
  return true
end

function M.kill(name)
  M.run({ "kill-session", "-t", "=" .. name })
end

return M
