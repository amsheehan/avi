local M = {}

function M.state_dir()
  return vim.env.AVI_STATE_DIR or (vim.fn.stdpath("state") .. "/avi")
end

-- The private directory for avi's sockets. /tmp keeps the paths short enough.
function M.socket_dir()
  local uid = vim.uv.os_get_passwd().uid
  local directory = "/tmp/avi-" .. uid
  vim.uv.fs_mkdir(directory, 448)
  local stat = vim.uv.fs_lstat(directory)
  if not stat or stat.type ~= "directory" or stat.uid ~= uid or bit.band(stat.mode, 63) ~= 0 then
    return nil, "avi needs a private socket directory at " .. directory
  end
  return directory
end

-- Where the chats that belong to no project run.
function M.chats_dir()
  return M.mkdir(M.state_dir() .. "/pinned-chats")
end

function M.mkdir(path)
  vim.fn.mkdir(path, "p", 448)
  return path
end

function M.read_file(path)
  local file = io.open(path, "rb")
  if not file then return nil end
  local data = file:read("*a")
  file:close()
  return data
end

-- Atomic: readers never see a half-written file.
function M.write_file(path, data)
  M.mkdir(vim.fs.dirname(path))
  local temporary = path .. "." .. vim.fn.getpid() .. ".tmp"
  local file, err = io.open(temporary, "wb")
  if not file then return false, err end
  local ok, write_error = file:write(data)
  file:close()
  if not ok then
    os.remove(temporary)
    return false, write_error
  end
  local renamed, rename_error = vim.uv.fs_rename(temporary, path)
  if not renamed then
    os.remove(temporary)
    return false, rename_error
  end
  return true
end

function M.read_json(path)
  local data = M.read_file(path)
  if not data or data == "" then return nil end
  local ok, value = pcall(vim.json.decode, data, { luanil = { object = true, array = true } })
  if ok and type(value) == "table" then return value end
end

function M.write_json(path, value)
  return M.write_file(path, vim.json.encode(value))
end

function M.append_line(path, line)
  local file = io.open(path, "ab")
  if not file then
    M.mkdir(vim.fs.dirname(path))
    file = io.open(path, "ab")
  end
  if not file then return false end
  file:write(line, "\n")
  file:close()
  return true
end

local function step(co, ...)
  local ok, err = coroutine.resume(co, ...)
  if not ok then
    local trace = debug.traceback(co, tostring(err))
    vim.schedule(function() vim.notify("avi: " .. trace, vim.log.levels.ERROR) end)
  end
end

M.resume = step

-- Run a function as a coroutine. Inside it, M.exec without a callback yields
-- instead of blocking, so long git and shell work never stalls the event loop.
function M.async(fn, ...)
  step(coroutine.create(fn), ...)
end

-- How long after its timeout a command may still end by itself, in ms: more than
-- the 2 seconds Neovim gives it to clean up after SIGTERM.
local grace = 2500

-- Run a command and return { code, stdout, stderr, ok }. With a callback it is
-- asynchronous, and returns the process. Without one it blocks, or yields when
-- called inside M.async.
-- options.env adds to the environment, or replaces it with options.clear_env.
function M.exec(argv, options, callback)
  options = options or {}
  local co, is_main = coroutine.running()
  if callback or is_main then co = nil end -- some builds of Neovim return the main thread too
  local waiting, deadline = true, nil
  if co then
    callback = function(result)
      if not waiting then return end
      waiting = false
      if deadline and not deadline:is_closing() then deadline:close() end
      step(co, result)
    end
  end
  local settings = {
    text = true, cwd = options.cwd, env = options.env, clear_env = options.clear_env,
    timeout = options.timeout, stdin = options.stdin,
  }
  local function finish(result)
    result.stdout, result.stderr = result.stdout or "", result.stderr or ""
    result.ok = result.code == 0
    return result
  end
  local ok, handle = pcall(vim.system, argv, settings, callback and vim.schedule_wrap(function(result)
    callback(finish(result))
  end) or nil)
  if not ok then
    local result = { code = 127, stdout = "", stderr = tostring(handle), ok = false }
    if not callback then return result end
    vim.schedule(function() callback(result) end)
  elseif not callback then
    return finish(handle:wait())
  end
  if co then
    -- vim.system calls back only when nothing holds the output any more, and a
    -- child that the command left behind can do that long after the timeout.
    if ok and options.timeout then
      deadline = vim.defer_fn(function()
        if not handle:is_closing() then handle:kill("sigkill") end
        callback(finish({ code = 124 }))
      end, options.timeout + grace)
    end
    return coroutine.yield()
  end
  return ok and handle or nil
end

-- Pause a coroutine started with M.async.
function M.sleep(ms)
  local co = assert(coroutine.running(), "sleep needs M.async")
  vim.defer_fn(function() step(co) end, ms)
  coroutine.yield()
end

function M.trim_text(text, limit)
  if #text <= limit then return text end
  return text:sub(1, limit) .. "\n… (" .. (#text - limit) .. " more bytes)"
end

-- vim.json decodes null as vim.NIL, which is truthy.
function M.present(value)
  return value ~= nil and value ~= vim.NIL
end

function M.realpath(path)
  return vim.uv.fs_realpath(path) or path
end

return M
