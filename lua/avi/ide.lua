-- The IDE of a directory: the user's own Neovim, running as a separate process
-- that avi starts, asks questions and stops over its socket. Used by both the
-- UI and the background process.
local ffi = require("ffi")
local git = require("avi.git")
local util = require("avi.util")
local M = {}

ffi.cdef("int flock(int fd, int operation);")
local EXCLUSIVE_NOW = 2 + 4 -- LOCK_EX and LOCK_NB, the same on macOS and Linux

-- One address for each directory, and for each avi state directory, so a
-- second avi (or a test) never meets another one's IDEs.
function M.address(directory)
  local sockets, err = util.socket_dir()
  if not sockets then return nil, err end
  local key = vim.fn.sha256(util.state_dir() .. "\n" .. util.realpath(directory)):sub(1, 24)
  return sockets .. "/ide-" .. key .. ".sock"
end

-- avi's own Neovim sets these for its children. Another Neovim that inherits
-- them loads the wrong runtime and writes to the wrong log.
function M.env()
  local env = vim.fn.environ()
  env.VIMRUNTIME, env.NVIM, env.NVIM_LOG_FILE = nil, nil, nil
  env.AVI_IDE_STATE = nil -- another IDE's, when avi runs in a terminal inside it
  return env
end

-- Ask through a client process, not a channel: an IDE that hangs then costs
-- only the timeout, and inside util.async nothing waits for it.
function M.call(address, expression, timeout)
  local result = util.exec({ vim.v.progpath, "--server", address, "--remote-expr", expression },
    { env = M.env(), clear_env = true, timeout = timeout or 2000 })
  return result.ok and vim.trim(result.stdout) or nil
end

-- JSON inside a Vimscript single-quoted string, where only ' needs doubling.
local function quoted(value)
  return "'" .. vim.json.encode(value):gsub("'", "''") .. "'"
end

local function ask(address, expression, timeout)
  local reply = M.call(address, expression, timeout)
  if not reply then return nil end
  local ok, decoded = pcall(vim.json.decode, reply, { luanil = { object = true, array = true } })
  if ok then return decoded end
  return reply
end

-- Call a function of the IDE's glue (ide_glue.lua).
function M.send(address, name, value, timeout)
  return ask(address, "v:lua.AviIde." .. name .. "(" .. quoted(value) .. ")", timeout)
end

function M.running(address)
  return M.call(address, "1") == "1"
end

-- Whether the IDE's process exists, even one that hangs. The process list says
-- so reliably; its socket does not, because each question to an IDE that hangs
-- waits in a queue, and a full queue refuses connections as a dead socket does.
function M.alive(address)
  local result = util.exec({ "ps", "-axww", "-o", "command=" })
  -- Without an answer, assume the worst of a socket file that is there.
  if not result.ok then return vim.uv.fs_stat(address) ~= nil end
  return result.stdout:find("--embed --listen " .. address, 1, true) ~= nil
end

local function wait(timeout, done)
  local co, is_main = coroutine.running() -- as in util.exec
  local deadline = vim.uv.hrtime() + timeout * 1e6
  while not done() do
    if vim.uv.hrtime() > deadline then return false end
    if co and not is_main then util.sleep(50) else vim.wait(50) end
  end
  return true
end

-- Needs the address's lock.
local function launch(address, directory, args)
  local function answers() return M.running(address) end
  if answers() then return address, nil, true end
  -- A second IDE behind one that hangs would put its unsaved work out of reach.
  if M.alive(address) then return nil, "The IDE is not answering." end
  os.remove(address)
  local env = {}
  for name, value in pairs(M.env()) do env[#env + 1] = name .. "=" .. value end
  local null = vim.uv.fs_open("/dev/null", "r+", 0)
  local handle = vim.uv.spawn(vim.v.progpath, {
    args = args, cwd = directory, env = env, detached = true, stdio = { null, null, null },
  }, function() end)
  vim.uv.fs_close(null)
  if handle then handle:unref() end
  if handle and wait(5000, answers) then return address end
  -- Left behind, it would block every later start. No screen has shown it, so
  -- there is no work to lose.
  if handle then handle:kill("sigkill") end
  return nil, "The IDE did not start."
end

-- Whether the user has a Neovim configuration: anything at all in their own directory
-- for it, or something that Neovim loads at startup from another place (see :help
-- initialization). Not sysinit.vim, which some systems install along with Neovim.
function M.configured()
  if vim.env.VIMINIT or vim.env.EXINIT then return true end
  if vim.fs.dir(vim.fn.stdpath("config"))() then return true end
  for _, directory in ipairs(vim.fn.stdpath("config_dirs")) do
    for _, name in ipairs({ "init.lua", "init.vim", "plugin", "after", "pack" }) do
      if vim.uv.fs_stat(directory .. "/" .. name) then return true end
    end
  end
  return false
end

-- Make LazyVim's starter the user's configuration, unless something is there already.
-- Calls callback(true), or callback(false, why).
function M.install_starter(callback)
  local config = vim.fn.stdpath("config")
  local target = vim.uv.fs_realpath(config) or config -- it can be a link to an empty directory
  if vim.fs.dir(target)() then return callback(false, vim.fn.fnamemodify(config, ":~") .. " is not empty.") end
  -- Fetched beside its place and then moved there in one step, which the system refuses
  -- when anything has appeared in it. So a fetch that fails leaves nothing half-written,
  -- and what gets deleted is only ever avi's own.
  pcall(util.mkdir, vim.fs.dirname(target)) -- when it cannot, the next line says why
  local temporary, err = vim.uv.fs_mkdtemp(target .. ".avi-XXXXXX")
  if not temporary then return callback(false, err) end
  local function clean() vim.fn.delete(temporary, "rf") end
  local fetching
  local quitting = vim.api.nvim_create_autocmd("VimLeavePre", { callback = function()
    -- Git would go on without avi, and make the directory again.
    if fetching then
      fetching:kill("sigterm")
      fetching:wait(1000)
    end
    clean()
  end })
  local starter = temporary .. "/starter"
  local address = vim.env.AVI_IDE_STARTER or "https://github.com/LazyVim/starter"
  fetching = util.exec({ "git", "clone", "--depth", "1", address, starter }, { env = git.env, timeout = 120000 }, function(result)
    local moved
    if (result.signal or 0) ~= 0 then -- killed, also after the timeout; the exit code can be 0 then
      err = "Git did not finish."
    elseif result.ok then
      vim.fn.delete(starter .. "/.git", "rf")
      local there = vim.uv.fs_stat(target)
      if there then vim.uv.fs_chmod(starter, bit.band(there.mode, 511)) end -- it can be private
      moved, err = vim.uv.fs_rename(starter, target)
    else
      err = git.error(result)
    end
    clean()
    vim.api.nvim_del_autocmd(quitting)
    if moved then callback(true) else callback(false, err) end
  end)
end

-- Start the IDE for a directory, or find the one it has. `arrival` becomes
-- AviIde.state there. Its startup finishes once a screen attaches. Returns its
-- address and, third, whether it was already running, and so was told nothing;
-- or nil and why.
function M.start(directory, arrival)
  local address, err = M.address(directory)
  if not address then return nil, err end
  local args = {
    "--embed", "--listen", address,
    "--cmd", "let g:avi_ide = " .. quoted(arrival),
    "--cmd", "luafile " .. vim.fn.fnameescape(vim.env.AVI_ROOT .. "/lua/avi/ide_glue.lua"),
    -- Not arrival.file, which the glue opens: when Neovim asks about a swap file for
    -- an argument, the answer Abort ends it with no chance to return the screen.
  }
  -- Two starts at once would launch two IDEs, one of them out of reach. The
  -- system drops this lock by itself if avi dies.
  local lock = vim.uv.fs_open(address .. ".lock", "a", 384)
  if not lock then return nil, "The IDE did not start." end
  local started, found
  if wait(10000, function() return ffi.C.flock(lock, EXCLUSIVE_NOW) == 0 end) then
    started, err, found = launch(address, directory, args)
  else
    err = "The IDE did not start."
  end
  vim.uv.fs_close(lock)
  return started, err, found
end

-- The files with unsaved edits, { path, name, lines, version, disk }, or nil when the
-- IDE does not answer. `version` and `disk` tell save and stop what has been seen.
function M.unsaved(address)
  -- Until a screen has attached the glue is not loaded, and nothing is edited.
  local files = ask(address, [[luaeval('AviIde and AviIde.unsaved() or "[]"')]])
  return type(files) == "table" and files or nil
end

-- What save and stop may touch: `files`, as `unsaved` returned them, and not when the
-- IDE is on a screen, or another avi than the one at the socket `avi`, if given, uses it.
local function limits(files, avi)
  if not files then return nil end
  local seen = vim.empty_dict()
  for _, file in ipairs(files) do seen[file.version] = file.disk end
  return { seen = seen, avi = avi }
end

-- Whether somebody else uses the IDE: "shown" when it is on a screen, "other" when
-- it is hidden but another avi than the one at the socket `avi`, if given, returns to it.
function M.user(address, avi)
  local user = M.send(address, "user", { avi = avi })
  return (user == "shown" or user == "other") and user or nil
end

-- Write every file with unsaved edits, or see `limits`: only those that are still as
-- they were, here and on disk. Returns whether nothing is left unsaved, so false also for
-- an untitled buffer, and second "changed" when a file was not as it was, or who uses
-- the IDE (see `user`). Formatting on save can be slow.
function M.save(address, files, avi)
  local reply = M.send(address, "save", limits(files, avi), 10000)
  return reply == "ok", (reply == "changed" or reply == "shown" or reply == "other") and reply or nil
end

-- Stop the IDE, dropping unsaved edits, or see `limits`: it stays when anything else is
-- unsaved. Returns whether it is gone and, second, why it stays: "unsaved", who uses it
-- (see `user`), or "silent" when it does not answer. Without a reason it has agreed to
-- stop, and only takes long.
function M.stop(address, files, avi)
  -- One that hangs would obey later, when nobody expects it any more.
  if not M.running(address) then
    local there = M.alive(address)
    return not there, there and "silent" or nil
  end
  local reply = M.send(address, "stop", limits(files, avi))
  if reply == "unsaved" or reply == "shown" or reply == "other" then return false, reply end
  -- Until a screen has attached the glue is not loaded; then quit directly.
  if reply ~= "ok" then M.call(address, [[luaeval('AviIde and 1 or vim.cmd("qa!")')]]) end
  local gone = wait(3000, function() return not M.alive(address) end)
  return gone, not gone and reply ~= "ok" and "silent" or nil
end

-- Whether stopping the directory's IDE could lose work: it has unsaved edits,
-- or it is there and does not say.
function M.busy(directory)
  local address = M.address(directory)
  if not address or not vim.uv.fs_stat(address) or not M.alive(address) then return false end
  local files = M.unsaved(address)
  return not files or #files > 0
end

return M
