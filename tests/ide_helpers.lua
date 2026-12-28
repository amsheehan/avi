-- Real IDE processes for tests: a private configuration, a screen in a tmux
-- server of their own, and cleanup by process id.
local t = require("helpers")
local ide = require("avi.ide")
local M = {}
local tmux_socket = "avi-ide-test-" .. vim.fn.getpid()

local function setenv(name, value)
  local before = vim.env[name]
  vim.env[name] = value
  t.defer(function() vim.env[name] = before end)
end
M.setenv = setenv

-- A temporary XDG_CONFIG_HOME whose Neovim configuration is `init_lua`.
function M.config(init_lua)
  local home = t.tmp()
  t.write(home .. "/nvim/init.lua", init_lua or 'vim.g.mapleader = " "')
  return home
end

-- An IDE inherits these from the test, so it never sees the real
-- configuration, plugins or state of whoever runs the tests.
function M.isolate(init_lua)
  setenv("XDG_CONFIG_HOME", M.config(init_lua))
  for _, name in ipairs({ "XDG_DATA_HOME", "XDG_STATE_HOME", "XDG_CACHE_HOME" }) do setenv(name, t.tmp()) end
  -- These would make it load something else instead.
  for _, name in ipairs({ "NVIM_APPNAME", "VIMINIT", "EXINIT" }) do setenv(name, nil) end
end

-- The processes started as the IDE at an address, also when suspended.
function M.pids(address)
  local result = vim.system({ "ps", "-axww", "-o", "pid=,command=" }, { text = true }):wait()
  local pids = {}
  for line in vim.gsplit(result.stdout, "\n") do
    if line:find("--listen " .. address, 1, true) then pids[#pids + 1] = tonumber(line:match("%d+")) end
  end
  return pids
end

function M.kill(address)
  for _, pid in ipairs(M.pids(address)) do vim.uv.kill(pid, "sigkill") end
  t.wait(function() return #M.pids(address) == 0 end, 2000, "the IDE survived SIGKILL")
end

-- ide.start, with the process killed when the test ends, however it ends.
function M.start(directory, arrival)
  local address = ide.address(directory)
  t.defer(function()
    M.kill(address)
    os.remove(address)
    os.remove(address .. ".lock")
  end)
  local started, err = ide.start(directory, arrival or { ui = "", animations = false })
  t.eq(address, started, err)
  return address
end

function M.server(address)
  local channel = vim.fn.sockconnect("pipe", address, { rpc = true })
  t.defer(function() vim.fn.chanclose(channel) end)
  local server = {}
  function server.lua(code, ...) return vim.rpcrequest(channel, "nvim_exec_lua", code, { ... }) end
  function server.alive() return (pcall(vim.rpcrequest, channel, "nvim_get_mode")) end
  return server
end

local function tmux(...)
  -- A clean environment: the panes must not inherit avi's own Neovim.
  return vim.system({ "tmux", "-L", tmux_socket, "-f", "/dev/null", ... },
    { env = ide.env(), clear_env = true, text = true }):wait()
end

-- Show an IDE on a screen, as a terminal would. Its startup finishes only then.
function M.attach(address)
  t.defer(function() tmux("kill-server") end)
  local result = tmux("new-session", "-d", "-x", "120", "-y", "40", "--",
    vim.v.progpath, "--server", address, "--remote-ui")
  t.eq(0, result.code, result.stderr)
  local server = M.server(address)
  t.wait(function() return server.lua("return AviIde ~= nil and vim.v.vim_did_enter == 1") end, 5000,
    "the IDE did not finish starting")
end

return M
