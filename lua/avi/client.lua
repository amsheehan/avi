-- The UI's connection to the background daemon: starts it if needed, calls
-- its API, and polls for state and transcript changes.
local remote = require("avi.remote")
local util = require("avi.util")
local M = {}

M.state = { workspaces = {}, sessions = {}, projects = {} } -- with the cloud machines' sessions
M.terminals = {} -- project id -> its floating terminals that run something: { number, command }
M.transcripts = {} -- session id -> { items, index, cursor }
M.on_state = function() end
M.on_transcript = function() end -- (session id, changed item ids or nil for a reset)
M.quiet_ms = 5000 -- how long no agent works before an older background process is replaced

local channel, rev, timer, failed
local connecting = false
local quiet_since -- since when no agent works in an older background process
local own = M.state -- of this computer's background process alone
local watching = {}
local watching_there = {} -- the same for sessions on cloud machines
local lines = {} -- machine -> the actions on their way to it, in order
local real = {} -- id of a stand-in -> the id of what it stood for
local in_process = vim.env.AVI_INPROCESS == "1"

local function socket_path()
  local directory, err = util.socket_dir()
  if not directory then return nil, err end
  return directory .. "/" .. vim.fn.sha256(util.state_dir()):sub(1, 24) .. ".sock"
end

local function alive(pid) return pid ~= nil and vim.uv.kill(pid, 0) == 0 end

-- Only one client at a time may start or replace the background process. Two
-- of them would work on the same sessions, and the first to end would delete
-- the socket of the other.
local function lock(path)
  local mine
  vim.wait(20000, function()
    mine = vim.uv.fs_open(path .. ".lock", "wx", 384)
    if mine then return true end
    local holder = tonumber(util.read_file(path .. ".lock") or "")
    local stat = vim.uv.fs_stat(path .. ".lock")
    -- Left behind by a client that was killed.
    if holder and not alive(holder) or not holder and stat and os.time() - stat.mtime.sec > 5 then os.remove(path .. ".lock") end
    return false
  end, 20)
  if not mine then return false end
  vim.uv.fs_write(mine, tostring(vim.fn.getpid()))
  vim.uv.fs_close(mine)
  return true
end

local function launch(path)
  os.remove(path)
  local script = "vim.opt.runtimepath:prepend(vim.env.AVI_ROOT); require('avi.daemon').run()"
  local log = util.mkdir(util.state_dir()) .. "/daemon.log"
  local out = vim.uv.fs_open(log, "a", 384)
  local handle = vim.uv.spawn(vim.v.progpath, {
    args = { "--headless", "-u", "NONE", "-i", "NONE", "--listen", path, "-c", "lua " .. script },
    cwd = util.state_dir(), detached = true, stdio = { nil, out, out },
  }, function() end)
  if out then vim.uv.fs_close(out) end
  if handle then handle:unref() end
  return handle ~= nil
end

local function raw_call(method, params)
  if in_process then
    -- Match RPC ownership. Applying deltas to the daemon's own tables
    -- would duplicate child items on every transcript update.
    return vim.deepcopy(require("avi.daemon").call(method, params and vim.deepcopy(params)))
  end
  if not channel then return { error = "Not connected to the avi background process." } end
  local ok, reply = pcall(vim.rpcrequest, channel, "nvim_exec_lua",
    "return require('avi.daemon').call(...)", { method, params or vim.empty_dict() })
  if not ok then
    pcall(vim.fn.chanclose, channel)
    channel = nil
    return { error = "Lost the avi background process." }
  end
  return reply
end

local function unpack_reply(reply)
  if type(reply) ~= "table" then return nil, "Bad reply from the avi background process." end
  if reply.error then return nil, reply.error, reply end
  return reply.result == nil and true or reply.result
end

-- Call a daemon method, on the machine that `params` belong to. Returns result,
-- or nil plus an error (and details).
function M.call(method, params)
  local machine = remote.of(params)
  return unpack_reply(machine and remote.call(machine, method, params) or raw_call(method, params))
end

-- Call a method whose result does not matter, without waiting for a cloud machine.
function M.tell(method, params)
  local machine = remote.of(params)
  if machine then return remote.tell(machine, method, params) end
  M.call(method, params)
end

-- Call a method without waiting for a cloud machine. done(result, err, details)
-- follows, for this computer before this returns.
function M.later(method, params, done)
  local machine = remote.of(params)
  if not machine then return done(M.call(method, params)) end
  remote.later(machine, method, params, function(reply) done(unpack_reply(reply)) end)
end

-- Actions ----------------------------------------------------------------------

-- What a method will change in a cloud machine's state, to show it before the
-- machine has answered. Inner tables are the machine's own: replace them.
local expected = {}

function expected.send(state, action)
  local params = action.params
  local session = state.sessions[params.session]
  if not session then return end
  local message = { text = params.text, labels = params.labels }
  local ready = (state.workspaces[session.workspace] or {}).status == "ready"
  session.last_user_message_at = action.at
  if session.agent == "active" and #(session.requests or {}) > 0 then
    session.requests = vim.list_slice(session.requests, 2) -- it answers the request
  elseif not ready or session.agent == "active" and not params.steer then
    session.queue = vim.list_extend(vim.list_slice(session.queue or {}), { message })
    return
  end
  if session.agent ~= "active" then session.agent, session.started_at = "active", action.at end
  session.sending = vim.list_extend(vim.list_slice(session.sending or {}), { message })
end

function expected.start(state, action)
  local params = action.params
  local text = params.text or ""
  local first = vim.trim(text:match("^[^\n]*"))
  local name = first ~= "" and first:sub(1, 80) or "New session"
  state.workspaces[action.workspace] = {
    id = action.workspace, name = name, cloud = params.cloud, repository = params.directory, status = "preparing",
    managed = params.worktree or nil, base = params.base, created_at = action.at,
  }
  state.sessions[action.id] = {
    id = action.id, workspace = action.workspace, kind = "chat", name = name, cloud = params.cloud, stand_in = true,
    provider = params.provider, model = params.model, effort = params.effort, mode = params.mode, permission = params.permission,
    agent = "not_started", requests = {}, created_at = action.at,
    queue = (vim.trim(text) ~= "" or params.labels) and { { text = text, labels = params.labels } } or {},
  }
end

function expected.respond(state, action)
  local session = state.sessions[action.params.session]
  if not session then return end
  session.requests = vim.tbl_filter(function(request) return request.id ~= action.params.request end, session.requests or {})
end

function expected.queue_set(state, action)
  local session = state.sessions[action.params.session]
  if session then session.queue = action.params.queue end
end

function expected.session_update(state, action)
  local session = state.sessions[action.params.session]
  if not session then return end
  for key, value in pairs(action.params.fields) do
    if key == "pinned" then
      session.pinned_at = value and action.at or nil
    elseif key == "permission" and session.agent == "active" then
      session.next_permission = value ~= session.permission and value or nil
    else
      session[key] = value
    end
  end
end

function expected.workspace_update(state, action)
  local workspace = state.workspaces[action.params.workspace]
  if workspace then workspace.name = action.params.fields.name end
end

local function resolve(params)
  params.session = real[params.session] or params.session
  params.workspace = real[params.workspace] or params.workspace
end

local function run_next(machine)
  local line = lines[machine]
  local action = line[1]
  if not action then return end
  local function finish(result, err, details)
    if lines[machine] ~= line then return end -- avi was reset
    local over = { table.remove(line, 1) }
    if action.id and result then
      real[action.id], real[action.workspace] = result.session, result.workspace
      for _, other in ipairs(line) do resolve(other.params) end
    elseif result == nil then
      -- What came after it cannot arrive either, or not without it.
      local offline, rest = remote.status(machine) ~= "on", {}
      for _, other in ipairs(line) do
        table.insert((offline or action.id and other.params.session == action.id) and over or rest, other)
      end
      lines[machine] = rest
      line = rest
    end
    if #line > 0 then vim.schedule(function() if lines[machine] == line then run_next(machine) end end) end
    for _, each in ipairs(over) do each.undo() end
    -- The last one first, so that messages are given back in order. One error is enough.
    for index = #over, 2, -1 do over[index].done() end
    action.done(result, err, details)
    M.poll()
  end
  local function call() M.later(action.method, action.params, finish) end
  if not action.prepare then return call() end
  util.async(function()
    local ok, why = action.prepare(action.params)
    vim.schedule(function() if ok then call() else finish(nil, why) end end)
  end)
end

-- Do something of which the outcome is clear. For a cloud machine that shows at
-- once, and is taken back if it fails; a machine gets its actions in order.
-- `done` is as for M.later, before the new state is there. `prepare(params)`
-- can finish the parameters first and wait while it does, or return false and
-- an error. For "start" this returns the id of the session that stands in for
-- the new one until then.
function M.act(method, params, done, prepare)
  resolve(params)
  local machine = remote.of(params)
  if not machine then
    done(M.call(method, params))
    return M.poll()
  end
  local action = { method = method, params = params, done = done, prepare = prepare, at = os.time() }
  if method == "start" then
    M.stand_ins = (M.stand_ins or 0) + 1
    action.id, action.workspace = "new-" .. M.stand_ins .. "-s1@" .. machine, "new-" .. M.stand_ins .. "@" .. machine
  end
  local change = expected[method]
  action.undo = change and remote.assume(machine, function(state) change(state, action) end) or function() end
  lines[machine] = lines[machine] or {}
  table.insert(lines[machine], action)
  if #lines[machine] == 1 then run_next(machine) end
  M.poll()
  return action.id
end

local function connect_channel(path)
  local ok, id = pcall(vim.fn.sockconnect, "pipe", path, { rpc = true })
  if ok and id > 0 then
    channel = id
    return true
  end
  return false
end

local function connect(path)
  M.stale = nil
  local found = connect_channel(path)
  -- One that runs without its socket puts it back within a second.
  if not found and alive(tonumber(util.read_file(path .. ".pid") or "")) then
    found = vim.wait(3000, function() return connect_channel(path) end, 50)
  end
  if not found then
    if not launch(path) then return false, "Could not start the avi background process." end
    if not vim.wait(5000, function() return connect_channel(path) end, 50) then
      return false, "The avi background process did not start. See " .. util.state_dir() .. "/daemon.log"
    end
  end
  local hello = M.call("hello")
  if hello and hello.version ~= require("avi.daemon").version() then
    local busy = M.call("busy")
    if busy == false then
      M.call("shutdown")
      pcall(vim.fn.chanclose, channel)
      channel = nil
      -- Wait for the old process to be gone, so it cannot unlink the new socket.
      vim.wait(10000, function() return vim.uv.kill(hello.pid, 0) ~= 0 end, 50)
      if not launch(path) or not vim.wait(5000, function() return connect_channel(path) end, 50) then
        return false, "Could not restart the avi background process."
      end
    else
      M.stale = true
    end
  end
  return true
end

-- Connect, starting the daemon when none is running. A daemon left over from
-- older avi code is replaced as soon as it has no work in flight.
function M.connect()
  if in_process then return true end
  local path, err = socket_path()
  if not path then return false, err end
  connecting = true
  local locked = lock(path)
  local ok, connected, why = true, false, "Another avi is still starting the background process."
  if locked then
    ok, connected, why = pcall(connect, path)
    os.remove(path .. ".lock")
  end
  connecting = false
  if not ok then return false, tostring(connected) end
  return connected, why
end

-- Connect only to a process that is already running. An agent's sandbox can
-- refuse the connection while that process is fine, so a failure here must
-- not remove its socket or start another one.
function M.attach()
  if in_process then return true end
  local path, err = socket_path()
  if not path then return false, err end
  if connect_channel(path) then return true end
  return false, "The avi background process cannot be reached from here. Start avi, or run this outside the sandbox."
end

local function apply_transcript(id, update)
  local data = M.transcripts[id]
  if update.reset and data and update.run and vim.deep_equal(data.items, update.items) then
    data.run, data.cursor = update.run, update.cursor -- the copy that was here is still right
    return
  end
  if update.reset or not data then
    data = { items = update.items or {}, index = {}, cursor = update.cursor, run = update.run }
    for position, item in ipairs(data.items) do data.index[item.id] = position end
    M.transcripts[id] = data
    return M.on_transcript(id, nil)
  end
  local changed, seen = {}, {}
  -- After going away and back, some of it can come twice.
  local ops = update.ops or {}
  for index = math.max(0, data.cursor - (update.cursor - #ops)) + 1, #ops do
    local op = ops[index]
    local item_id
    if op.item then
      item_id = op.item.id
      local position = data.index[item_id]
      if position then
        data.items[position] = op.item
      else
        data.items[#data.items + 1] = op.item
        data.index[item_id] = #data.items
      end
    elseif op.delta then
      item_id = op.delta.id
      local item = data.items[data.index[item_id]]
      if item then item.text = (item.text or "") .. op.delta.text end
    end
    if item_id and not seen[item_id] then
      seen[item_id] = true
      changed[#changed + 1] = item_id
    end
  end
  data.cursor = math.max(data.cursor, update.cursor)
  M.on_transcript(id, changed)
end

-- Put the sessions of cloud machines among this computer's, under the project
-- with the same repository.
local function merge()
  local machines = remote.states()
  M.state = own
  if #machines == 0 then return end
  M.state = vim.tbl_extend("force", own, {
    workspaces = vim.tbl_extend("force", {}, own.workspaces), sessions = vim.tbl_extend("force", {}, own.sessions),
  })
  for _, machine in ipairs(machines) do
    local home
    for id, project in pairs(own.projects) do
      if project.dir == machine.repository and (not home or id < home) then home = id end
    end
    for id, workspace in pairs(machine.state.workspaces) do
      if not workspace.chat then workspace.project = home end
      M.state.workspaces[id] = workspace
    end
    for id, session in pairs(machine.state.sessions) do M.state.sessions[id] = session end
  end
end

function M.poll()
  if failed then return end
  local cursors = {}
  for id in pairs(watching) do
    local data = M.transcripts[id]
    cursors[id] = data and data.cursor or vim.NIL
  end
  local result, err = M.call("poll", { rev = rev or 0, cursors = next(cursors) and cursors or nil })
  if not result and not in_process and not channel then
    -- The background process exited (it does after a while with no UI, for
    -- example while avi is suspended). Start it again and reload everything.
    if M.connect() then
      rev = nil
      for id in pairs(watching) do
        M.transcripts[id] = nil
        cursors[id] = vim.NIL
      end
      result, err = M.call("poll", { rev = 0, cursors = next(cursors) and cursors or nil })
    end
  end
  if not result then
    failed = true
    vim.notify("avi: " .. tostring(err) .. " Restart avi to reconnect.", vim.log.levels.ERROR)
    return
  end
  rev = result.rev
  if result.state then
    own = result.state
    own.workspaces, own.sessions = own.workspaces or {}, own.sessions or {}
    own.projects = own.projects or {}
    M.terminals = result.terminals or {}
  end
  local news = remote.take()
  if result.state or news.state then
    merge()
    M.on_state()
  end
  for id, update in pairs(result.transcripts or {}) do apply_transcript(id, update) end
  for _, update in ipairs(news.transcripts) do
    if watching_there[update[1]] then apply_transcript(update[1], update[2]) end
  end
end

-- Keep the copy of a cloud session's conversation for the next time.
local function keep(id)
  if M.transcripts[id] and M.state.sessions[id] then remote.keep(id, M.transcripts[id]) end
end

-- Follow a conversation. One of a cloud machine is there at once if it was
-- open before.
function M.watch(id)
  if not remote.of({ session = id }) then
    watching[id] = true
    return
  end
  M.transcripts[id] = remote.saved(id)
  remote.watch(id, function() return M.transcripts[id] end)
  watching_there[id] = true
end

function M.unwatch(id)
  if remote.of({ session = id }) then
    remote.unwatch(id)
    keep(id)
    watching_there[id] = nil
  end
  watching[id] = nil
  M.transcripts[id] = nil
end

-- avi ends: keep what is open.
function M.keep() for id in pairs(watching_there) do keep(id) end end

-- Replace an older background process once its agents are done. Not at once:
-- the end of a turn still has things to do.
local function renew()
  if not M.stale or M.call("busy") ~= false then
    quiet_since = nil
    return
  end
  quiet_since = quiet_since or vim.uv.now()
  if vim.uv.now() - quiet_since < M.quiet_ms then return end
  quiet_since = nil
  local serving = {}
  for id, workspace in pairs(own.workspaces) do
    local status = workspace.dev and workspace.dev.status
    if status == "running" or status == "starting" then serving[#serving + 1] = id end
  end
  pcall(vim.fn.chanclose, channel)
  channel = nil
  M.poll() -- connects again, which replaces it
  if M.stale or not channel then return end
  -- Its dev servers ended with it.
  for _, id in ipairs(serving) do M.call("dev", { workspace = id, action = "start" }) end
end

function M.start_polling(interval)
  M.poll()
  timer = vim.uv.new_timer()
  timer:start(interval or 100, interval or 100, vim.schedule_wrap(function()
    if connecting or remote.waiting() then return end -- a call is running, and expects the state to stay put
    local ok, err = pcall(function()
      M.poll()
      renew()
    end)
    if not ok then vim.notify("avi: " .. tostring(err), vim.log.levels.ERROR) end
  end))
end

function M.stop()
  if timer then
    timer:stop()
    timer:close()
    timer = nil
  end
end

function M.sessions_of(workspace_id)
  local list = {}
  for _, session in pairs(M.state.sessions) do
    if session.workspace == workspace_id then list[#list + 1] = session end
  end
  table.sort(list, function(a, b)
    return a.created_at < b.created_at or (a.created_at == b.created_at and a.id < b.id)
  end)
  return list
end

-- When a session was last written in, by either side.
function M.latest(session)
  return math.max(session.created_at or 0, session.last_message_at or 0, session.last_user_message_at or 0)
end

-- The chats with `provider` that belong to no project, latest first.
function M.chats(provider)
  local list = {}
  for _, session in pairs(M.state.sessions) do
    local workspace = M.state.workspaces[session.workspace]
    if workspace and workspace.chat and session.kind == "chat" and session.provider == provider then
      list[#list + 1] = session
    end
  end
  table.sort(list, function(a, b)
    if M.latest(a) ~= M.latest(b) then return M.latest(a) > M.latest(b) end
    return a.id < b.id
  end)
  return list
end

function M._reset()
  M.stop()
  remote._reset()
  own = { workspaces = {}, sessions = {}, projects = {} }
  M.state, M.transcripts = own, {}
  M.terminals = {}
  rev, failed, watching, watching_there, lines, real = nil, nil, {}, {}, {}, {}
end

return M
