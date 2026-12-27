-- Background dev servers, one per workspace. Each gets its own free port in
-- $PORT, a log file, and a URL once something is listening.
local util = require("avi.util")
local M = {}
local servers = {}

M.on_change = function() end
M.ready_timeout = 120000
M.kill_timeout = 5000

function M.free_port()
  local server = vim.uv.new_tcp()
  server:bind("127.0.0.1", 0)
  local port = server:getsockname().port
  server:close()
  return port
end

local function listening(port, callback)
  local pending, found = 2, false
  for _, host in ipairs({ "127.0.0.1", "::1" }) do
    local socket = vim.uv.new_tcp()
    local function done(ok)
      if not socket:is_closing() then socket:close() end
      found = found or ok
      pending = pending - 1
      if pending == 0 then callback(found) end
    end
    local ok = pcall(socket.connect, socket, host, port, function(err) done(not err) end)
    if not ok then done(false) end
  end
end

function M.log_path(key)
  return util.state_dir() .. "/logs/" .. key .. "/dev.log"
end

-- The first local URL a server prints, e.g. "Local: http://localhost:5173/".
function M.find_url(text)
  text = text:gsub("\27%[[%d;?]*[%a]", "")
  -- The character after the port must have arrived, or the port may be cut short.
  for _, pattern in ipairs({ "(https?)://([%w%.%-]+):(%d+)%D", "(https?)://(%[[%x:]*%]):(%d+)%D" }) do
    for scheme, host, port in text:gmatch(pattern) do
      if host == "localhost" or host == "127.0.0.1" or host == "0.0.0.0" or host == "[::1]" or host == "[::]" then
        return scheme .. "://localhost:" .. port, tonumber(port)
      end
    end
  end
end

function M.get(key)
  local server = servers[key]
  if not server then return nil end
  return {
    status = server.status, port = server.port, url = server.url, command = server.command,
    exit_code = server.exit_code, log = server.log, started_at = server.started_at, cwd = server.cwd,
    error = server.error,
  }
end

function M.all()
  local result = {}
  for key in pairs(servers) do result[key] = M.get(key) end
  return result
end

function M.is_live(key)
  local server = servers[key]
  return server ~= nil and server.job ~= nil
end

-- Ask a server to exit. Until its first output the child is still a copy of this
-- process: a signal would be lost, or be taken for one sent to avi itself. So an
-- early stop waits, and on_stdout sends the signal.
local function terminate(server)
  server.stopping = true
  -- The job leads its own process group, so this reaches child processes too.
  if server.ready then vim.uv.kill(-server.pid, "sigterm") end
end

local function watch(key, server)
  local started = vim.uv.now()
  local function poll()
    if servers[key] ~= server or not server.job or server.status ~= "starting" then return end
    -- The port avi handed out wins; a printed URL is for servers that ignore $PORT.
    local candidates = { server.port }
    if server.detected_port and server.detected_port ~= server.port then candidates[2] = server.detected_port end
    local remaining, found = #candidates, nil
    local function settled()
      if servers[key] ~= server or not server.job or server.status ~= "starting" then return end
      local ok = found ~= nil
      if ok then
        server.status = "running"
        if found == server.port then
          local scheme = server.detected_url and server.detected_url:match("^https") and "https" or "http"
          server.url = scheme .. "://localhost:" .. found
        else
          server.port, server.url = found, server.detected_url
        end
        M.on_change(key)
      elseif vim.uv.now() - started > M.ready_timeout then
        -- Still alive but nothing is listening: a watcher, not a web server.
        server.status = "running"
        M.on_change(key)
      else
        vim.defer_fn(poll, 250)
      end
    end
    for _, port in ipairs(candidates) do
      listening(port, vim.schedule_wrap(function(ok)
        if ok and (found == nil or port == server.port) then found = port end
        remaining = remaining - 1
        if remaining == 0 then settled() end
      end))
    end
  end
  poll()
end

-- Start (or restart) the server for `key`.
function M.start(key, options)
  if M.is_live(key) then
    -- Restart: the exit handler starts the new one, unless the key is forgotten first.
    M.stop(key)
    servers[key].restart = options
    return true
  end
  local log = M.log_path(key)
  util.mkdir(vim.fs.dirname(log))
  local file = assert(io.open(log, "wb"))
  local port = M.free_port()
  local server = {
    status = "starting", port = port, command = options.command, cwd = options.cwd,
    log = log, started_at = os.time(), tail = "",
  }
  file:write("$ " .. options.command .. "   (PORT=" .. port .. ")\r\n")
  file:flush()
  local env = vim.tbl_extend("force", { PORT = tostring(port), FORCE_COLOR = "1", BROWSER = "none" }, options.env or {})
  local started, job = pcall(vim.fn.jobstart, { "/bin/sh", "-c", "printf '\\r'\n" .. options.command }, {
    cwd = options.cwd, env = env, pty = true, width = 120, height = 40,
    on_stdout = function(_, data)
      local chunk = table.concat(data, "\n")
      file:write(chunk)
      file:flush()
      if not server.ready then
        server.ready = true
        if server.stopping then terminate(server) end
      end
      if not server.detected_url then
        server.tail = (server.tail .. chunk):sub(-4096)
        local url, detected = M.find_url(server.tail)
        if url then server.detected_url, server.detected_port = url, detected end
      end
    end,
    on_exit = function(_, code)
      file:write("\r\n[exited with status " .. code .. "]\r\n")
      file:close()
      server.job, server.pid = nil, nil
      server.exit_code = code
      server.status = (server.stopping or code == 0) and "stopped" or "failed"
      server.url = nil
      local waiting = server.waiting or {}
      server.waiting = nil
      if servers[key] == server then M.on_change(key) end
      for _, callback in ipairs(waiting) do callback() end
      if servers[key] == server and server.restart then M.start(key, server.restart) end
    end,
  })
  if not started or job <= 0 then
    file:close()
    server.status = "failed"
    server.error = vim.fn.isdirectory(options.cwd) ~= 1 and ("Directory does not exist: " .. tostring(options.cwd))
      or "Could not run the dev command."
    servers[key] = server
    M.on_change(key)
    return false
  end
  server.job, server.pid = job, vim.fn.jobpid(job)
  servers[key] = server
  M.on_change(key)
  watch(key, server)
  return true
end

function M.stop(key, callback)
  local server = servers[key]
  if not server or not server.job then
    if callback then callback() end
    return
  end
  server.restart = nil -- a stop always wins over a restart that was waiting
  server.waiting = server.waiting or {}
  if callback then table.insert(server.waiting, callback) end
  if server.stopping then return end
  terminate(server)
  -- The shell may exit while a child that ignores SIGTERM lives on, so the
  -- group is killed by pid whether or not the job is still known.
  local pid = server.pid
  vim.defer_fn(function() vim.uv.kill(-pid, "sigkill") end, M.kill_timeout)
end

function M.forget(key)
  local server = servers[key]
  if not server then return end
  server.restart = nil
  M.stop(key, function()
    if servers[key] == server then servers[key] = nil end
  end)
end

-- Synchronous, for daemon shutdown.
function M.stop_all()
  for _, server in pairs(servers) do
    if server.job then terminate(server) end
  end
  vim.wait(3000, function()
    for _, server in pairs(servers) do
      if server.job then return false end
    end
    return true
  end, 20)
  for _, server in pairs(servers) do
    if server.job then vim.uv.kill(-server.pid, "sigkill") end
  end
end

return M
