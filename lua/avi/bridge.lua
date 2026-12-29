-- The cloud machine's end of a UI's connection (`avi bridge`). It passes calls
-- on to the background process here and reports what changes, as one JSON
-- message per line on stdin and stdout. remote.lua is the other end.
local client = require("avi.client")
local git = require("avi.git")
local terminal = require("avi.ui.terminal")
local tmux = require("avi.tmux")
local util = require("avi.util")
local M = {}

M.silence_ms = 90 * 1000 -- the UI says something every 20 seconds, unless it is gone

local output
local rev
local run -- which background process the cursors count in
local watching = {} -- session id -> transcript cursor, vim.NIL before the first

local function send(message) output:write(vim.json.encode(message) .. "\n") end

local function expand(path) return (path:gsub("^~/", vim.env.HOME .. "/")) end

-- What the UI does itself for a session on its own computer.
local methods = {}

function methods.git(params)
  local args = params.args
  args[1] = expand(args[1])
  local function pack(...)
    local values = { ... }
    for index = 1, select("#", ...) do if values[index] == nil then values[index] = vim.NIL end end
    return { values = values, count = select("#", ...) }
  end
  return pack(git[params.name](unpack(args, 1, params.count)))
end

function methods.exec(params)
  local result = util.exec(params.argv)
  return { code = result.code, stdout = result.stdout, stderr = result.stderr }
end

function methods.read(params)
  local file, why = io.open(expand(params.path), "rb")
  local data = file and file:read(params.limit or "*a")
  if file then file:close() end
  if not data and params.limit and file then data = "" end -- an empty file
  if not data then error(why or "It is not a file.", 0) end
  return data
end

function methods.write(params)
  local path = expand(params.path)
  util.mkdir(vim.fs.dirname(path))
  local file = assert(io.open(path, "wb"))
  local ok, why = file:write(params.data)
  file:close()
  if not ok then error(why, 0) end
  return path
end

local function attach(session) return tmux.command({ "attach-session", "-t", "=" .. session }) end

function methods.attach(params) return { argv = attach(params.session) } end

function methods.terminal(params)
  local session, number = terminal.prepare(expand(params.directory), params.number)
  if not session then error(number, 0) end
  return { argv = attach(session), number = number }
end

local function answer(message)
  if methods[message.method] then
    local ok, result = pcall(methods[message.method], message.params)
    return ok and { result = result } or { error = tostring(result) }
  end
  local result, err, details = client.call(message.method, message.params)
  return err and (details or { error = err }) or { result = result }
end

-- Report what changed since the last time.
local function push()
  local result = client.call("poll", { rev = rev or 0, cursors = next(watching) and watching or nil })
  if not result then
    -- The background process ended. A new one counts from the start again.
    rev = nil
    for id in pairs(watching) do watching[id] = vim.NIL end
    client.connect()
    return
  end
  rev, run = result.rev, result.run
  for id, update in pairs(result.transcripts or {}) do watching[id] = update.cursor end
  if result.state or result.transcripts then send({ poll = result }) end
end

local function handle(line)
  local message = vim.json.decode(line, { luanil = { object = true, array = true } })
  if message.watch then
    -- The UI may have the conversation up to somewhere.
    watching[message.watch] = message.run and message.run == run and message.cursor or vim.NIL
    push()
  elseif message.unwatch then
    watching[message.unwatch] = nil
  elseif message.id then
    util.async(function()
      local reply = answer(message)
      push() -- first, so that the UI knows of a new session when it has its id
      send({ id = message.id, reply = reply })
    end)
  end
end

function M.run()
  local input, partial, over = vim.uv.new_pipe(), {}, false
  local heard = vim.uv.now()
  output = vim.uv.new_pipe()
  input:open(0)
  output:open(1)
  send({ hello = true })
  push()
  input:read_start(function(err, data)
    if err or not data then
      over = true
      return
    end
    heard = vim.uv.now()
    partial[#partial + 1] = data
    if not data:find("\n", 1, true) then return end
    local lines = vim.split(table.concat(partial), "\n", { plain = true })
    partial = { table.remove(lines) }
    vim.schedule(function() for _, line in ipairs(lines) do handle(line) end end)
  end)
  local timer = vim.uv.new_timer()
  timer:start(200, 200, vim.schedule_wrap(push))
  while not over and vim.uv.now() - heard < M.silence_ms do
    vim.wait(1000, function() return over end, 50)
  end
end

return M
