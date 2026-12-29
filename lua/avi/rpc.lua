local common = require("avi.provider.common")
local M = {}

-- Start a server that speaks JSON-RPC over stdio: { name, argv, jsonrpc },
-- by default Codex's, which leaves the protocol version out.
function M.start(directory, on_event, on_exit, server)
  server = server or { name = "codex app-server", argv = { common.command("codex"), "app-server", "--listen", "stdio://" } }
  local client = { pending = {}, next_id = 0 }
  local partial = ""
  local stderr = {}

  function client:send(message)
    message.jsonrpc = server.jsonrpc
    return vim.fn.chansend(self.job, vim.json.encode(message) .. "\n") > 0
  end

  function client:request(method, params, callback)
    self.next_id = self.next_id + 1
    local id = self.next_id
    self.pending[id] = callback
    if not self:send({ id = id, method = method, params = params }) then
      self.pending[id] = nil
      callback(nil, { message = "The connection to " .. server.name .. " closed" })
    end
  end

  local function receive(line)
    local ok, message = pcall(vim.json.decode, line)
    if not ok or type(message) ~= "table" then
      return
    end
    if message.method then
      on_event(client, message)
    elseif client.pending[message.id] then
      local callback = client.pending[message.id]
      client.pending[message.id] = nil
      callback(message.result, message.error)
    end
  end

  local spawned, job = pcall(vim.fn.jobstart, server.argv, {
    cwd = directory,
    on_stdout = function(_, data)
      data[1] = partial .. data[1]
      partial = table.remove(data) or ""
      for _, line in ipairs(data) do
        receive(line)
      end
    end,
    on_stderr = function(_, data)
      for _, line in ipairs(data) do
        if line ~= "" then
          stderr[#stderr + 1] = line
          if #stderr > 5 then table.remove(stderr, 1) end
        end
      end
    end,
    on_exit = function(_, code)
      on_exit(code, table.concat(stderr, "\n"))
    end,
  })
  if not spawned or job <= 0 then
    if vim.fn.isdirectory(directory or "") ~= 1 then
      return nil, "The session's directory no longer exists: " .. tostring(directory)
    end
    return nil, "Unable to launch " .. server.name
  end
  client.job = job
  return client
end

function M.list_models(directory, callback)
  local finished = false
  local client
  local function finish(models)
    if finished then return end
    finished = true
    if client then vim.fn.jobstop(client.job) end
    callback(models)
  end

  client = M.start(directory, function() end, function() finish() end)
  if not client then return finish() end
  vim.defer_fn(finish, 5000)
  client:request("initialize", { clientInfo = { name = "avi", version = "0.1.0" } }, function(_, err)
    if finished then return end
    if err then return finish() end
    client:send({ method = "initialized" })
    local models = {}
    local function page(cursor)
      client:request("model/list", { cursor = cursor, includeHidden = false }, function(result, list_error)
        if finished then return end
        if list_error then return finish(models) end
        vim.list_extend(models, result.data)
        if type(result.nextCursor) == "string" and result.nextCursor ~= "" then
          page(result.nextCursor)
        else
          finish(models)
        end
      end)
    end
    page()
  end)
end

return M
