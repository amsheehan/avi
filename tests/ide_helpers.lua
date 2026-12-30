-- Real IDE and avi processes for tests: a private configuration, a screen in a
-- tmux server of their own, and cleanup by process id.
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

-- A temporary XDG_CONFIG_HOME, or the one given, whose Neovim configuration is
-- `init_lua`, or which has none when that is false.
function M.config(init_lua, home)
  home = home or t.tmp()
  vim.fn.mkdir(home, "p")
  if init_lua ~= false then t.write(home .. "/nvim/init.lua", init_lua or 'vim.g.mapleader = " "') end
  return home
end

-- An IDE inherits these from the test, so it never sees the real
-- configuration, plugins or state of whoever runs the tests.
function M.isolate(init_lua)
  setenv("XDG_CONFIG_HOME", M.config(init_lua))
  for _, name in ipairs({ "XDG_DATA_HOME", "XDG_STATE_HOME", "XDG_CACHE_HOME" }) do setenv(name, t.tmp()) end
  setenv("XDG_CONFIG_DIRS", t.tmp())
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
  local started, err = ide.start(directory, arrival or { ui = "", tui = vim.fn.getpid(), animations = false })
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

local function started(address)
  local server = M.server(address)
  t.wait(function() return server.lua("return AviIde ~= nil and vim.v.vim_did_enter == 1") end, 5000,
    "the IDE did not finish starting")
  return server
end

-- Show an IDE on a screen, as a terminal would. Its startup finishes only then.
function M.attach(address)
  t.defer(function() tmux("kill-server") end)
  local result = tmux("new-session", "-d", "-x", "120", "-y", "40", "--",
    vim.v.progpath, "--server", address, "--remote-ui")
  t.eq(0, result.code, result.stderr)
  started(address)
end

local function has_screen(address)
  local count = ide.call(address, "len(nvim_list_uis())")
  return count ~= nil and count ~= "0"
end

local avis = 0

-- A real avi on a real terminal, which :connect needs. Options: `repo`;
-- `settings`, avi's own configuration; `config`, the IDE's init.lua, or false
-- for none; `starter`, the address of what avi installs then; `headless`, to
-- start it without a screen and then attach one.
function M.avi(options)
  options = options or {}
  avis = avis + 1
  local name = "avi-" .. avis
  local address = t.tmp() .. "/ui.sock"
  local home = t.tmp()
  local config_home = M.config(options.config, home .. "/.config")
  local ui = { repo = options.repo or t.repo(), config = config_home .. "/nvim" }
  t.write(vim.env.AVI_CONFIG, vim.json.encode(vim.tbl_extend("force",
    { dev_autostart = false, notify = false }, options.settings or {})))

  local env = {
    AVI_INPROCESS = "1", AVI_WORKSPACE = ui.repo, AVI_ROOT = vim.env.AVI_ROOT,
    AVI_STATE_DIR = vim.env.AVI_STATE_DIR, AVI_CONFIG = vim.env.AVI_CONFIG,
    AVI_CLAUDE = vim.env.AVI_ROOT .. "/tests/bin/claude", AVI_CODEX = vim.env.AVI_ROOT .. "/tests/bin/codex",
    FAKE_CLAUDE_DIR = t.tmp(), AVI_SOCKET = tmux_socket .. "-avi", SHELL = "/bin/sh", HOME = home,
    XDG_CONFIG_HOME = config_home, XDG_CONFIG_DIRS = t.tmp(),
    AVI_IDE_STARTER = options.starter or t.tmp() .. "/none", -- never the real one, which is on the network
    XDG_DATA_HOME = t.tmp(), XDG_STATE_HOME = t.tmp(), XDG_CACHE_HOME = t.tmp(),
  }
  local command = { "/usr/bin/env" }
  for _, variable in ipairs({ "VIMRUNTIME", "NVIM", "NVIM_LOG_FILE", "NVIM_APPNAME", "VIMINIT", "EXINIT",
    "AVI_WORKTREES_DIR" }) do
    vim.list_extend(command, { "-u", variable })
  end
  for variable, value in pairs(env) do command[#command + 1] = variable .. "=" .. value end
  vim.list_extend(command, { vim.v.progpath, "-u", vim.env.AVI_ROOT .. "/init.lua", "-i", "NONE", "--listen", address })
  if options.headless then
    command = vim.list_extend({ "/bin/sh", "-c", [[
      nvim=$1; shift
      "$@" --headless &
      while [ ! -S "$0" ]; do sleep 0.1; done
      exec "$nvim" --server "$0" --remote-ui
    ]], address, vim.v.progpath }, command)
  end

  -- Every IDE this avi can have: its repository's and its worktrees'. Kept, as
  -- an address can only be worked out while the directory exists.
  local addresses = {}
  local function ides()
    addresses[ide.address(ui.repo)] = true
    local list = vim.system({ "git", "-C", ui.repo, "worktree", "list", "--porcelain" }, { text = true }):wait().stdout
    for directory in list:gmatch("worktree ([^\n]+)") do addresses[ide.address(directory)] = true end
    return vim.tbl_keys(addresses)
  end

  t.defer(function()
    tmux("kill-server")
    vim.system({ "tmux", "-L", env.AVI_SOCKET, "kill-server" }):wait()
    M.kill(address) -- first, so that it starts no more IDEs
    for _, one in ipairs(ides()) do
      M.kill(one)
      os.remove(one)
      os.remove(one .. ".lock")
    end
  end)
  local result = tmux("new-session", "-d", "-s", name, "-x", "120", "-y", "36", "--", unpack(command))
  t.eq(0, result.code, result.stderr)
  tmux("set-option", "-g", "status", "off") -- it would take one of the lines
  t.wait(function() return ide.call(address, "v:vim_did_enter") == "1" end, 5000, "avi did not start")

  ui.lua = M.server(address).lua
  -- Type into whatever is on the screen.
  function ui.keys(...)
    -- tmux reads a bare semicolon as the end of its command.
    local keys = vim.tbl_map(function(key) return key == ";" and "\\;" or key end, { ... })
    local sent = tmux("send-keys", "-t", name, unpack(keys))
    t.eq(0, sent.code, sent.stderr)
  end
  function ui.screen() return tmux("capture-pane", "-p", "-t", name).stdout end
  function ui.ide(directory)
    addresses[ide.address(directory)] = true
    return started(ide.address(directory))
  end
  function ui.on()
    if has_screen(address) then return "avi" end
    return vim.iter(ides()):any(has_screen) and "ide" or "none"
  end
  function ui.resize(columns, lines)
    tmux("resize-window", "-t", name, "-x", tostring(columns), "-y", tostring(lines))
  end
  -- Run `fn` while the terminal is too busy to read what the Neovims draw.
  function ui.stalled(fn)
    local terminal = tonumber(tmux("display-message", "-p", "#{pid}").stdout)
    t.defer(function() vim.uv.kill(terminal, "sigcont") end)
    vim.uv.kill(terminal, "sigstop")
    fn()
    vim.uv.kill(terminal, "sigcont")
  end
  -- As closing the terminal would.
  function ui.close() tmux("kill-session", "-t", name) end
  return ui
end

return M
