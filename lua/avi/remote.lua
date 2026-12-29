-- Sessions on cloud machines, for the UI. Each machine has one connection, to
-- `avi bridge` over SSH, with a JSON message per line. What comes back is only
-- ever data: the machine has no way to run anything here.
--
-- The ids of a machine's sessions and workspaces end in @<machine>, and its
-- folders are cloud://<machine>/<path>, so either says where it belongs.
local cloud = require("avi.cloud")
local util = require("avi.util")
local M = {}

M.icon = "󰅟" -- from Nerd Fonts, one cell wide; ☁ is tiny in most fonts
-- A connection keeps a Sprite awake, so it ends after this long without use.
M.idle_ms = 2 * 60 * 1000
M.idle_with_jobs_ms = 30 * 60 * 1000 -- with a terminal, log or preview open

local machines = {} -- name -> { machine, repository, status = "off" | "connecting" | "on", raw, state, … }
local news = { transcripts = {} } -- what arrived since M.take
local waits = 0
local timer, last_id = nil, 0

local function file(name) return util.state_dir() .. "/cloud/" .. name .. ".json" end
local function transcript_file(id) return util.state_dir() .. "/cloud/transcripts/" .. id .. ".json" end

-- Names -------------------------------------------------------------------------

function M.path(name, path) return "cloud://" .. name .. (path:sub(1, 1) == "/" and "" or "/") .. path end

-- The machine a folder or file is on, nil for this computer, and its path there.
function M.split(path)
  local name, rest = (path or ""):match("^cloud://([^/]+)(/.*)$")
  if not name then return nil, path end
  return name, (rest:gsub("^/~/", "~/"))
end

local id_fields = { "workspace", "session", "source" }

-- The machine that a call is for, or nil.
function M.of(params)
  if not params then return nil end
  if params.cloud then return params.cloud end
  for _, field in ipairs(id_fields) do
    local name = type(params[field]) == "string" and params[field]:match("@([^@]+)$")
    if name then return name end
  end
end

local function theirs(params)
  local sent = vim.tbl_extend("force", {}, params or {})
  sent.cloud = nil
  for _, field in ipairs(id_fields) do
    if sent[field] then sent[field] = sent[field]:gsub("@[^@]+$", "") end
  end
  if sent.directory then sent.directory = select(2, M.split(sent.directory)) end
  return next(sent) and sent or vim.empty_dict()
end

local function translate(name, raw)
  local state = { workspaces = {}, sessions = {} }
  for id, workspace in pairs(raw.workspaces or {}) do
    local copy = vim.tbl_extend("force", workspace, { id = id .. "@" .. name, cloud = name })
    for _, field in ipairs({ "dir", "cwd", "repository" }) do
      if copy[field] then copy[field] = M.path(name, copy[field]) end
    end
    state.workspaces[copy.id] = copy
  end
  for id, session in pairs(raw.sessions or {}) do
    local copy = vim.tbl_extend("force", session, { id = id .. "@" .. name, workspace = session.workspace .. "@" .. name, cloud = name })
    state.sessions[copy.id] = copy
  end
  return state
end

-- The machines avi knows ---------------------------------------------------------

function M.register(machine, repository)
  local saved = util.read_json(file(machine.name)) or {}
  return util.write_json(file(machine.name), { machine = machine, repository = repository, state = saved.state })
end

-- Delete the kept conversations of a machine, except those of `sessions`.
local function drop_transcripts(name, sessions)
  for _, path in ipairs(vim.fn.glob(transcript_file("*@" .. name), true, true)) do
    if not sessions[vim.fn.fnamemodify(path, ":t"):match("^(.*)@")] then os.remove(path) end
  end
end

function M.forget(name)
  os.remove(file(name))
  drop_transcripts(name, {})
end

-- The copy here of a conversation over there: { items, run, cursor }.
function M.saved(id)
  local data = util.read_json(transcript_file(id))
  if not data or type(data.items) ~= "table" then return nil end
  data.index = {}
  for position, item in ipairs(data.items) do data.index[item.id] = position end
  return data
end

function M.keep(id, data)
  util.write_json(transcript_file(id), { items = data.items, run = data.run, cursor = data.cursor })
end

local function save(entry)
  entry.dirty = nil
  if not vim.uv.fs_stat(file(entry.name)) then return end -- deleted meanwhile
  util.write_json(file(entry.name), { machine = entry.machine, repository = entry.repository, state = entry.raw })
  drop_transcripts(entry.name, entry.raw.sessions or {})
end

function M.for_repository(repository)
  for name, entry in pairs(machines) do
    if entry.repository == repository then return name end
  end
end

function M.repository(name) return machines[name] and machines[name].repository end

-- Where the project is on its machine.
function M.directory(name) return M.path(name, "~/" .. machines[name].machine.dir) end

function M.status(name) return machines[name] and machines[name].status or "off" end

-- What marks a session, workspace or draft as being on a machine: the text to
-- put after its name and its colour, dim while there is no connection. With
-- something on its way there, it looks connected.
function M.mark(object)
  if not object.cloud then return "" end
  local entry = machines[object.cloud]
  return " " .. M.icon, entry and (entry.status == "on" or #entry.assumed > 0) and "AviInfo" or "AviDim"
end

function M.states()
  local list = {}
  for _, entry in pairs(machines) do list[#list + 1] = { repository = entry.repository, state = entry.state } end
  return list
end

local function refresh(entry)
  entry.state = translate(entry.name, entry.raw)
  for _, change in ipairs(entry.assumed) do change(entry.state) end
  news.state = true
end

-- Show what a call is going to change before the machine has answered:
-- `change` gets its state, whose sessions and workspaces are copies but whose
-- inner tables are not. Returns a function that takes it back.
function M.assume(name, change)
  local entry = machines[name]
  if not entry then return function() end end
  table.insert(entry.assumed, change)
  refresh(entry)
  return function()
    entry.assumed = vim.tbl_filter(function(other) return other ~= change end, entry.assumed)
    refresh(entry)
  end
end

-- What arrived since the last call: { state = true if any changed, transcripts }.
function M.take()
  local taken = news
  news = { transcripts = {} }
  return taken
end

-- The connection ------------------------------------------------------------------

local function set_status(entry, status)
  entry.status, news.state = status, true
end

-- Fails when the connection has just ended; on_exit then deals with what waits.
local function send(entry, message) pcall(vim.fn.chansend, entry.job, vim.json.encode(message) .. "\n") end

local function fail(entry, why)
  set_status(entry, "off")
  entry.delay = math.min((entry.delay or 2500) * 2, 5 * 60 * 1000)
  entry.retry_at = vim.uv.now() + entry.delay
  local waiting, unsent = entry.waiting, {}
  for _, message in ipairs(entry.outbox) do unsent[message.id] = true end
  entry.waiting, entry.outbox = {}, {}
  for id, callback in pairs(waiting) do
    local text = unsent[id] and why or why .. " It may still have received this."
    vim.schedule(function() callback({ error = text }) end)
  end
end

local function send_watch(entry, session)
  local known = entry.watching[session]() or {}
  send(entry, { watch = session, run = known.run, cursor = known.cursor })
end

local function receive(entry, line)
  local ok, message = pcall(vim.json.decode, line, { luanil = { object = true, array = true } })
  if not ok or type(message) ~= "table" then return end -- a login script's greeting
  if message.hello then
    entry.updated, entry.delay = nil, nil
    entry.used = vim.uv.now()
    set_status(entry, "on")
    for id in pairs(entry.watching) do send_watch(entry, id) end
    for _, request in ipairs(entry.outbox) do send(entry, request) end
    entry.outbox = {}
  elseif message.id then
    local callback = entry.waiting[message.id]
    entry.waiting[message.id] = nil
    -- Later: until this returns, the answer to anything it asks could not arrive.
    if callback then vim.schedule(function() callback(message.reply or {}) end) end
  elseif message.poll then
    if message.poll.state then
      entry.raw, entry.dirty, entry.unseen = message.poll.state, true, nil
      refresh(entry)
    end
    for id, update in pairs(message.poll.transcripts or {}) do
      update.run = message.poll.run
      if entry.watching[id] then table.insert(news.transcripts, { id .. "@" .. entry.name, update }) end
    end
  end
end

local function connect(entry)
  if entry.status == "on" or entry.job then return end
  set_status(entry, "connecting")
  local version = require("avi.daemon").version()
  local partial, problem = {}, nil
  local job
  job = vim.fn.jobstart(cloud.bridge_command(entry.machine, version), {
    on_stdout = function(_, data)
      if entry.job ~= job then return end
      partial[#partial + 1] = data[1]
      for index = 2, #data do
        receive(entry, table.concat(partial))
        partial = { data[index] }
      end
    end,
    on_stderr = function(_, data)
      for _, line in ipairs(data) do if vim.trim(line) ~= "" then problem = vim.trim(line) end end
    end,
    on_exit = function(_, code)
      if entry.job ~= job then return end
      entry.job = nil
      if code ~= cloud.outdated or entry.updated then
        return fail(entry, "The connection to the cloud machine " .. (entry.status == "on" and "closed" or "failed") .. (problem and (": " .. problem) or "."))
      end
      entry.updated, entry.job = true, 0 -- no second connection meanwhile
      util.async(function()
        local ok, why = cloud.install(entry.machine, version, true)
        entry.job = nil
        if ok then connect(entry) else fail(entry, "Could not update avi on the cloud machine: " .. why) end
      end)
    end,
  })
  entry.job = job
end

local function disconnect(entry)
  local job = entry.job
  entry.job = nil -- so that its end is no surprise
  if job and job > 0 then vim.fn.jobstop(job) end
  for each in pairs(entry.jobs) do vim.fn.jobstop(each) end
  entry.jobs, entry.forwards = {}, {}
  fail(entry, "The connection to the cloud machine closed.")
  entry.delay, entry.retry_at = nil, nil -- nothing went wrong
end

-- Ask a machine for something, connecting to it if needed. The callback gets
-- { result } or { error }. Returns a function that gives up on the answer.
local function request(name, method, params, callback)
  local entry = machines[name]
  if not entry then
    vim.schedule(function() callback({ error = "avi no longer knows the cloud machine " .. name .. "." }) end)
    return function() end
  end
  last_id = last_id + 1
  local id = last_id
  local message = { id = id, method = method, params = params }
  entry.used, entry.waiting[id] = vim.uv.now(), callback
  if entry.status == "on" then
    send(entry, message)
  else
    table.insert(entry.outbox, message)
    connect(entry)
  end
  return function()
    entry.waiting[id] = nil
    local unsent = #entry.outbox
    entry.outbox = vim.tbl_filter(function(other) return other ~= message end, entry.outbox)
    return #entry.outbox < unsent
  end
end

-- The same, waiting for the answer; inside util.async without blocking.
local function ask(name, method, params, timeout)
  local co, is_main = coroutine.running()
  if co and not is_main then
    local early, reply
    request(name, method, params, function(answer)
      if early == nil then reply = answer else util.resume(co, answer) end
    end)
    early = false
    return reply or coroutine.yield()
  end
  local reply
  local give_up = request(name, method, params, function(answer) reply = answer end)
  local connecting = M.status(name) ~= "on"
  if connecting and not reply then
    vim.api.nvim_echo({ { "Connecting to the cloud machine…  (Ctrl-C cancels)", "Comment" } }, false, {})
    vim.cmd.redraw()
  end
  waits = waits + 1
  local ok, answered, why = pcall(vim.wait, timeout or 60000, function() return reply ~= nil end, 10)
  waits = waits - 1
  if connecting then vim.api.nvim_echo({}, false, {}) end
  if ok and answered then return reply end
  local unsent = give_up()
  return { error = (why == -2 and "Cancelled." or "The cloud machine did not answer.")
    .. (unsent and "" or " It may still have received this.") }
end

-- Whether a call is waiting for its answer, in which case what arrives stays put.
function M.waiting() return waits > 0 end

local function ours(name, reply)
  if type(reply.result) ~= "table" then return reply end
  for _, field in ipairs({ "workspace", "session" }) do
    if type(reply.result[field]) == "string" then reply.result[field] = reply.result[field] .. "@" .. name end
  end
  return reply
end

-- Call a method of the background process over there.
function M.call(name, method, params) return ours(name, ask(name, method, theirs(params))) end

-- The same without waiting: the callback gets { result } or { error }.
function M.later(name, method, params, callback)
  request(name, method, theirs(params), function(reply) callback(ours(name, reply)) end)
end

-- The same; only a failure is reported.
function M.tell(name, method, params)
  M.later(name, method, params, function(reply)
    if reply.error then vim.notify(reply.error, vim.log.levels.ERROR) end
  end)
end

-- Run something that asks a machine without holding up anything else.
function M.background(fn)
  util.async(function()
    local ok, why = pcall(fn)
    if not ok then vim.schedule(function() vim.notify(tostring(why), vim.log.levels.ERROR) end) end
  end)
end

-- Connect to a machine that is about to be used. Called at every key, so one
-- that could not be reached is left alone for a while.
function M.wake(name)
  local entry = machines[name]
  if not entry then return end
  entry.used = vim.uv.now()
  if entry.status == "off" and entry.used >= (entry.retry_at or 0) then connect(entry) end
end

-- Follow a conversation. `known` returns the copy that is here, if any, so that
-- only what is new has to come.
function M.watch(id, known)
  local session, name = id:match("^(.*)@([^@]+)$")
  local entry = machines[name]
  if not entry then return end
  entry.watching[session] = known
  if entry.status == "on" then send_watch(entry, session) else connect(entry) end
end

function M.unwatch(id)
  local session, name = id:match("^(.*)@([^@]+)$")
  local entry = machines[name]
  if not entry then return end
  entry.watching[session] = nil
  if entry.status == "on" then send(entry, { unwatch = session }) end
end

-- Files, Git and programs over there -------------------------------------------------

-- Run a function of git.lua there. Not reaching the machine is an error, since
-- no answer could be taken for "nothing changed".
function M.git(method, directory, ...)
  local name, path = M.split(directory)
  local args, count = { path, ... }, select("#", ...) + 1
  for index = 1, count do if args[index] == nil then args[index] = vim.NIL end end
  local reply = ask(name, "git", { name = method, args = args, count = count }, 120000)
  if not reply.result then error("avi: " .. tostring(reply.error), 0) end
  return unpack(reply.result.values, 1, reply.result.count)
end

-- Run a command there; callback({ code, stdout, stderr }).
function M.exec(name, argv, callback)
  request(name, "exec", { argv = argv }, function(reply)
    callback(reply.result or { code = 255, stdout = "", stderr = reply.error })
  end)
end

function M.read(path, limit)
  local name, there = M.split(path)
  local reply = ask(name, "read", { path = there, limit = limit })
  return reply.result, reply.error
end

-- Returns the full path there.
function M.write(path, data)
  local name, there = M.split(path)
  local reply = ask(name, "write", { path = there, data = data })
  return reply.result, reply.error
end

-- The program that shows the terminal session `id`.
function M.attach_command(id)
  local name = id:match("@([^@]+)$")
  local reply = ask(name, "attach", theirs({ session = id }))
  if not reply.result then return nil, reply.error end
  return M.argv(name, reply.result.argv, { "-t" })
end

-- A floating terminal of the project, started if needed: its program and number.
function M.terminal(name, number)
  local _, directory = M.split(M.directory(name))
  local reply = ask(name, "terminal", { directory = directory, number = number })
  if not reply.result then return nil, reply.error end
  return M.argv(name, reply.result.argv, { "-t" }), reply.result.number
end

-- The local command that runs `argv` there.
function M.argv(name, argv, options)
  return cloud.command(machines[name].machine, "exec " .. table.concat(vim.tbl_map(cloud.quote, argv), " "), options)
end

-- A job with a connection of its own. It counts as use for a while, and ends
-- when avi lets the machine sleep.
function M.track(name, job)
  local entry = machines[name]
  if entry and job > 0 then entry.jobs[job], entry.used = true, vim.uv.now() end
end

-- vim.wait, which inside util.async holds up nothing.
local function wait(timeout, test)
  local co, is_main = coroutine.running()
  if not co or is_main then return vim.wait(timeout, test, 20) end
  local over = vim.uv.now() + timeout
  while not test() and vim.uv.now() < over do util.sleep(20) end
end

local function alive(job) return vim.fn.jobwait({ job }, 0)[1] == -1 end

local function free_port(wanted)
  for _, port in ipairs({ wanted, 0 }) do
    local socket = vim.uv.new_tcp()
    local ok = socket:bind("127.0.0.1", port) and socket:listen(1, function() end)
    local found = ok and socket:getsockname().port
    socket:close()
    if found then return found end
  end
end

-- Make a port of the machine reachable here, and only from here. Returns the
-- port to use, the same one if it is free.
function M.forward(name, port)
  local entry = machines[name]
  local known = entry.forwards[port]
  if known and alive(known.job) then return known.port end
  local here = free_port(port)
  if not here then return nil, "No port is free on this computer." end
  local ready, problem = false, nil
  local job = vim.fn.jobstart(cloud.command(entry.machine, "echo ready; exec cat", {
    "-o", "ExitOnForwardFailure=yes", "-L", "127.0.0.1:" .. here .. ":localhost:" .. port,
  }), {
    on_stdout = function(_, data) ready = ready or vim.tbl_contains(data, "ready") end,
    on_stderr = function(_, data) problem = data[1] ~= "" and data[1] or problem end,
  })
  if job > 0 then wait(30000, function() return ready or not alive(job) end) end
  if not ready then
    if job > 0 then vim.fn.jobstop(job) end
    return nil, "Could not reach the port on the cloud machine" .. (problem and (": " .. problem) or ".")
  end
  M.track(name, job)
  entry.forwards[port] = { job = job, port = here }
  return here
end

-- Put a file's contents, or why there are none, in the buffer that waits for it.
local function fill(buffer, path, data, why)
  if data and data:find("\0", 1, true) then data, why = nil, "This is a binary file." end
  if not data then
    vim.api.nvim_buf_set_lines(buffer, 0, -1, false, {})
    vim.bo[buffer].modifiable, vim.bo[buffer].modified = false, false
    return vim.notify(tostring(why), vim.log.levels.ERROR)
  end
  local lines = vim.split(data, "\n", { plain = true })
  local ends = #lines > 1 and lines[#lines] == ""
  if ends then table.remove(lines) end
  local levels = vim.bo[buffer].undolevels
  vim.bo[buffer].buftype, vim.bo[buffer].undolevels = "acwrite", -1
  vim.api.nvim_buf_set_lines(buffer, 0, -1, false, lines)
  vim.bo[buffer].undolevels = levels
  vim.bo[buffer].endofline, vim.bo[buffer].fixendofline = ends, false
  vim.bo[buffer].modified = false
  vim.bo[buffer].filetype = vim.filetype.match({ filename = path, buf = buffer }) or ""
  for _, window in ipairs(vim.fn.win_findbuf(buffer)) do
    pcall(vim.api.nvim_win_set_cursor, window, { vim.b[buffer].avi_line or 1, 0 })
  end
  vim.b[buffer].avi_line = nil
end

local function open_file(event)
  local buffer = event.buf
  vim.b[buffer].avi_cloud = M.split(event.match)
  -- Until it is here, a buffer that could be saved would wipe the file.
  vim.bo[buffer].modifiable, vim.bo[buffer].buftype = true, "nofile"
  vim.api.nvim_buf_set_lines(buffer, 0, -1, false, { "Loading…" })
  vim.bo[buffer].modifiable, vim.bo[buffer].modified = false, false
  M.background(function()
    local data, why = M.read(event.match)
    vim.schedule(function()
      if not vim.api.nvim_buf_is_loaded(buffer) then return end
      vim.bo[buffer].modifiable = true
      fill(buffer, event.match, data, why)
    end)
  end)
end

local function save_file(event)
  local text = table.concat(vim.api.nvim_buf_get_lines(event.buf, 0, -1, false), "\n")
  local path, why = M.write(event.match, text .. (vim.bo[event.buf].endofline and "\n" or ""))
  if not path then return vim.notify("Not saved: " .. tostring(why), vim.log.levels.ERROR) end
  vim.bo[event.buf].modified = false
  vim.notify("Saved " .. path .. " on the cloud machine.")
end

-- Running ---------------------------------------------------------------------------

-- Take up machines set up since, and drop deleted ones.
function M.sync()
  local found = {}
  for _, path in ipairs(vim.fn.glob(util.state_dir() .. "/cloud/*.json", true, true)) do
    local name = vim.fn.fnamemodify(path, ":t:r")
    found[name] = true
    local saved = not machines[name] and util.read_json(path)
    if saved and saved.machine and saved.repository then
      local raw = saved.state or {}
      machines[name] = {
        name = name, machine = saved.machine, repository = saved.repository, status = "off", raw = raw, state = translate(name, raw),
        unseen = not saved.state, assumed = {}, waiting = {}, outbox = {}, watching = {}, jobs = {}, forwards = {}, used = vim.uv.now(),
      }
      news.state = true
    end
  end
  for name, entry in pairs(machines) do
    if not found[name] then
      disconnect(entry)
      machines[name] = nil
    end
  end
end

local beats = 0
function M.tick()
  beats = beats + 1
  if beats % 5 == 0 then M.sync() end
  for _, entry in pairs(machines) do
    local now, working = vim.uv.now(), cloud.working(entry.state)
    for job in pairs(entry.jobs) do if not alive(job) then entry.jobs[job] = nil end end
    if entry.status == "on" then
      if beats % 20 == 0 then send(entry, { ping = true }) end
      if working or next(entry.waiting) then entry.used = now end
      if now - entry.used > (next(entry.jobs) and M.idle_with_jobs_ms or M.idle_ms) then disconnect(entry) end
    elseif (working or entry.unseen) and now >= (entry.retry_at or 0) then
      connect(entry) -- what was going on there may have ended by now; or see what is there at all
    end
    if entry.dirty then save(entry) end
  end
end

function M.start()
  local settings = cloud.settings()
  if settings and type(settings.icon) == "string" then M.icon = settings.icon end
  M.sync()
  local group = vim.api.nvim_create_augroup("avi-remote", { clear = true })
  vim.api.nvim_create_autocmd("BufReadCmd", { group = group, pattern = "cloud://*", callback = open_file })
  vim.api.nvim_create_autocmd("BufWriteCmd", { group = group, pattern = "cloud://*", callback = save_file })
  vim.api.nvim_create_autocmd("VimLeavePre", { group = group, callback = function()
    for _, entry in pairs(machines) do if entry.dirty then save(entry) end end
  end })
  -- Typing in something of a machine's is using it.
  vim.on_key(function()
    local entry = machines[vim.b.avi_cloud or ""]
    if entry then entry.used = vim.uv.now() end
  end, vim.api.nvim_create_namespace("avi-remote"))
  timer = timer or vim.uv.new_timer()
  timer:start(1000, 1000, vim.schedule_wrap(function()
    local ok, err = pcall(M.tick)
    if not ok then vim.notify("avi: " .. tostring(err), vim.log.levels.ERROR) end
  end))
end

function M._reset()
  if timer then timer:stop() end
  for _, entry in pairs(machines) do disconnect(entry) end
  machines, news, waits = {}, { transcripts = {} }, 0
end

return M
