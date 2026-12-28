-- IDE processes: a second Neovim for each directory, asked things over its
-- socket.
local t = require("helpers")
local T = {}
if not require("avi.tmux").available() then return T end
local ide = require("avi.ide")
local helpers = require("ide_helpers")

-- An IDE on a screen, in a new repository unless one is given.
local function open(directory)
  helpers.isolate()
  directory = directory or t.repo()
  local address = helpers.start(directory)
  helpers.attach(address)
  return address, helpers.server(address), directory
end

local function edit(server)
  server.lua([[
    vim.cmd.edit("README.md")
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { "changed" })
  ]])
end

function T.an_ide_starts_in_its_directory_with_a_clean_environment()
  -- Whoever runs the tests may have these; they would replace the test's own
  -- configuration.
  helpers.setenv("NVIM_APPNAME", "other")
  helpers.setenv("VIMINIT", "let g:mapleader = 'x'")
  helpers.isolate()
  -- As inside an avi session.
  helpers.setenv("VIMRUNTIME", "/nonexistent")
  helpers.setenv("NVIM", "/nonexistent/socket")
  helpers.setenv("NVIM_LOG_FILE", "/nonexistent/log")
  local directory = t.repo()
  local address = helpers.start(directory)
  t.eq(ide.address(directory), address)
  helpers.attach(address) -- an --embed server finishes starting once a screen attaches
  local server = helpers.server(address)
  t.eq(vim.uv.fs_realpath(directory), server.lua("return vim.uv.cwd()"))
  t.ok(server.lua("return vim.env.VIMRUNTIME") ~= "/nonexistent")
  t.ok(server.lua("return vim.env.NVIM") ~= "/nonexistent/socket")
  t.ok(server.lua("return vim.env.NVIM_LOG_FILE") ~= "/nonexistent/log")
  t.ok(server.lua("return (pcall(require, 'vim.lsp'))"), "its own runtime loads")
  t.eq(" ", server.lua("return vim.g.mapleader"), "the user's configuration loads")
  t.eq(false, server.lua("return AviIde.state.animations"))
end

function T.questions_are_asked_without_avis_neovim_in_the_environment()
  local util = require("avi.util")
  local exec = util.exec
  t.defer(function() util.exec = exec end)
  -- Have the client process print the environment it was given.
  util.exec = function(_, options) return exec({ "env" }, options) end
  for _, name in ipairs({ "VIMRUNTIME", "NVIM", "NVIM_LOG_FILE" }) do helpers.setenv(name, "/nonexistent") end
  local seen = "\n" .. ide.call("unused", "1")
  t.match("\nPATH=", seen)
  for _, name in ipairs({ "VIMRUNTIME", "NVIM", "NVIM_LOG_FILE" }) do
    t.eq(nil, seen:match("\n" .. name .. "=[^\n]*"))
  end
end

function T.the_arrival_opens_its_file_at_its_line()
  helpers.isolate()
  local directory = t.repo({ ["it's here.txt"] = "one\ntwo\nthree\n" })
  local file = directory .. "/it's here.txt"
  local address = helpers.start(directory, { ui = "/tmp/it's", animations = true, file = file, line = 3 })
  helpers.attach(address)
  local server = helpers.server(address)
  t.eq(file, server.lua("return vim.api.nvim_buf_get_name(0)"))
  t.eq(3, server.lua("return vim.fn.line('.')"))
  t.eq({ ui = "/tmp/it's", animations = true, file = file, line = 3 }, server.lua("return AviIde.state"))
end

function T.one_ide_for_each_directory()
  helpers.isolate()
  local a, b = t.repo(), t.repo()
  local first = helpers.start(a)
  local pid = ide.call(first, "getpid()")
  t.eq(first, helpers.start(a))
  t.eq(pid, ide.call(first, "getpid()"), "the same process")
  local second = helpers.start(b)
  t.ok(second ~= first)
  t.ok(ide.call(second, "getpid()") ~= pid)
end

-- Two windows can ask for the same IDE at once, also after a crash. Neovim
-- alone does not settle it: one can unlink the socket the other just made.
function T.starting_at_the_same_time_launches_one_ide()
  helpers.isolate()
  local directory = t.repo()
  local address = helpers.start(directory)
  helpers.kill(address)
  local spawn, launched = vim.uv.spawn, 0
  t.defer(function() vim.uv.spawn = spawn end)
  vim.uv.spawn = function(path, options, ...)
    if options.args[1] == "--embed" then launched = launched + 1 end
    return spawn(path, options, ...)
  end
  local seen = {}
  for index = 1, 4 do
    require("avi.util").async(function()
      local started, err = ide.start(directory, { ui = "", animations = false })
      seen[index] = started or err
    end)
  end
  t.wait(function() return #vim.tbl_keys(seen) == 4 end, 10000)
  t.eq({ address, address, address, address }, seen)
  t.eq(1, launched)
end

function T.two_avis_starting_at_the_same_time_launch_one_ide()
  helpers.isolate()
  local directory = t.repo()
  local address = helpers.start(directory)
  helpers.kill(address)
  local script = t.tmp() .. "/start.lua"
  t.write(script, [[
    vim.opt.runtimepath:prepend(vim.env.AVI_ROOT)
    local spawn, launched = vim.uv.spawn, 0
    vim.uv.spawn = function(path, options, ...)
      if options.args[1] == "--embed" then launched = launched + 1 end
      return spawn(path, options, ...)
    end
    local address, err = require("avi.ide").start(arg[1], { ui = "", animations = false })
    io.write(address or err, " ", launched)
  ]])
  local avis = {}
  for index = 1, 4 do
    avis[index] = vim.system({ vim.v.progpath, "--headless", "-u", "NONE", "-l", script, directory },
      { env = ide.env(), clear_env = true, text = true })
  end
  local launched = 0
  for _, avi in ipairs(avis) do
    local result = avi:wait()
    local started, count = result.stdout:match("^(%S+) (%d)$")
    t.eq(address, started, result.stdout .. result.stderr)
    launched = launched + tonumber(count)
  end
  t.eq(1, launched)
end

function T.addresses_are_short_and_belong_to_one_avi()
  local directory = t.repo()
  local address = ide.address(directory)
  t.ok(#address < 100, address)
  t.sh(directory, "ln -s . link")
  t.eq(address, ide.address(directory .. "/link"), "however the directory is written")
  vim.env.AVI_STATE_DIR = t.tmp()
  t.ok(ide.address(directory) ~= address)
end

function T.a_socket_left_by_a_killed_ide_is_replaced()
  helpers.isolate()
  local directory = t.repo()
  local address = helpers.start(directory)
  helpers.kill(address)
  t.ok(vim.uv.fs_stat(address), "the socket file is still there")
  t.eq(false, ide.running(address))
  t.eq(false, ide.busy(directory), "nothing is there to lose")
  helpers.start(directory)
  t.eq(true, ide.running(address))
end

function T.an_ide_that_cannot_start_says_so()
  helpers.isolate()
  local missing = t.tmp() .. "/missing"
  t.defer(function() os.remove(ide.address(missing) .. ".lock") end)
  local address, err = ide.start(missing, { ui = "", animations = false })
  t.eq(nil, address)
  t.eq("The IDE did not start.", err)
end

-- Left behind, it would block every later start for its directory.
function T.a_failed_start_leaves_no_process_behind()
  helpers.isolate()
  local directory = t.repo()
  local address = helpers.start(directory)
  helpers.kill(address)
  local spawn = vim.uv.spawn
  t.defer(function() vim.uv.spawn = spawn end)
  vim.uv.spawn = function(path, options, ...)
    local handle, pid = spawn(path, options, ...)
    if options.args[1] == "--embed" then vim.uv.kill(pid, "sigstop") end
    return handle, pid
  end
  local started, err = ide.start(directory, { ui = "", animations = false })
  t.eq(nil, started)
  t.eq("The IDE did not start.", err)
  t.wait(function() return #helpers.pids(address) == 0 end, 2000, "its process is still there")
  vim.uv.spawn = spawn
  helpers.start(directory)
  t.eq(true, ide.running(address), "the next start is free to try again")
end

function T.unsaved_buffers_are_reported_with_their_text()
  local address, server, directory = open()
  t.eq({}, ide.unsaved(address))
  t.eq(false, ide.busy(directory))
  edit(server)
  server.lua([[
    vim.cmd.enew()
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { "scratch" })
    -- A plugin's own window is not the user's work.
    local panel = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(panel, 0, -1, false, { "panel" })
    vim.bo[panel].modified = true
  ]])
  t.eq({
    { path = directory .. "/README.md", name = "README.md", lines = { "changed" } },
    { path = "", name = "[No Name]", lines = { "scratch" } },
  }, ide.unsaved(address))
  t.ok(ide.busy(directory))
end

function T.save_writes_and_stop_ends_it()
  local address, server, directory = open()
  edit(server)
  t.eq(true, ide.save(address))
  t.eq("changed\n", t.read(directory .. "/README.md"))
  t.eq({}, ide.unsaved(address))
  local pid = helpers.pids(address)[1]
  t.eq(true, ide.stop(address))
  t.eq(false, ide.running(address))
  t.eq(false, server.alive())
  t.wait(function() return vim.uv.kill(pid, 0) ~= 0 end, 2000, "the process is still there")
  t.eq(false, ide.busy(directory))
end

-- Whoever is told that all is saved may stop the IDE next.
function T.save_says_when_a_file_could_not_be_written()
  local address, server, directory = open()
  local before = t.read(directory .. "/README.md")
  t.eq(true, vim.uv.fs_chmod(directory .. "/README.md", 292)) -- 0444
  edit(server)
  t.eq(false, ide.save(address))
  t.eq(before, t.read(directory .. "/README.md"))
  t.eq({ "changed" }, ide.unsaved(address)[1].lines)
end

function T.save_says_when_a_buffer_has_no_file()
  local address, server = open()
  server.lua('vim.api.nvim_buf_set_lines(0, 0, -1, false, { "scratch" })')
  t.eq(false, ide.save(address))
end

function T.save_waits_for_slow_formatting()
  local address, server, directory = open()
  edit(server)
  server.lua('vim.api.nvim_create_autocmd("BufWritePre", { command = "sleep 3" })')
  t.eq(true, ide.save(address))
  t.eq("changed\n", t.read(directory .. "/README.md"))
end

function T.an_ide_no_screen_ever_showed_can_be_stopped()
  helpers.isolate()
  local address = helpers.start(t.repo())
  t.eq(true, ide.stop(address))
  t.eq(false, ide.running(address))
end

function T.an_ide_no_screen_ever_showed_has_nothing_unsaved()
  helpers.isolate()
  local directory = t.repo()
  local address = helpers.start(directory)
  t.eq({}, ide.unsaved(address))
  t.eq(false, ide.busy(directory))
end

function T.an_ide_that_does_not_answer_costs_only_the_timeout()
  local address, _, directory = open()
  local pid = helpers.pids(address)[1]
  vim.uv.kill(pid, "sigstop")
  t.defer(function() vim.uv.kill(pid, "sigcont") end)
  local before = vim.uv.hrtime()
  t.eq(nil, ide.call(address, "1", 300))
  t.ok(vim.uv.hrtime() - before < 1e9, "it took longer than a second")
  t.eq(nil, ide.unsaved(address))
  t.eq(true, ide.busy(directory))
  -- Its unsaved work would be out of reach behind a second IDE.
  before = vim.uv.hrtime()
  local started, err = ide.start(directory, { ui = "", animations = false })
  t.ok(vim.uv.hrtime() - before < 3e9, "it took more than one timeout")
  t.eq(nil, started)
  t.eq("The IDE is not answering.", err)
  t.eq(false, ide.stop(address), "it is still there")
  vim.uv.kill(pid, "sigcont")
  t.wait(function() return ide.running(address) end)
  vim.wait(300)
  t.eq(true, ide.running(address), "it does not quit later, when it answers again")
end

-- Every question to an IDE that hangs waits in its queue of connections. A full
-- queue refuses the next one, exactly as the socket of a dead process does.
function T.an_ide_that_hangs_for_long_is_not_taken_for_a_dead_one()
  local address, server, directory = open()
  edit(server)
  local pid = helpers.pids(address)[1]
  vim.uv.kill(pid, "sigstop")
  t.wait(function() return not pcall(vim.fn.sockconnect, "pipe", address) end, 10000, "the queue never filled")
  t.eq(true, ide.busy(directory))
  local started, err = ide.start(directory, { ui = "", animations = false })
  t.eq(nil, started)
  t.eq("The IDE is not answering.", err)
  t.eq(false, ide.stop(address))
  vim.uv.kill(pid, "sigcont")
  t.wait(function() return ide.running(address) end)
  t.eq("changed", ide.unsaved(address)[1].lines[1], "its work is still within reach")
end

function T.values_with_quotes_survive_the_trip()
  local address, server = open()
  server.lua("AviIde.echo = function(json) return json end")
  local value = { text = "it's a 'test'\n\"two\" \\ lines | é" }
  t.eq(value, ide.send(address, "echo", value))
  server.lua("AviIde.echo = function() return 'plain words' end")
  t.eq("plain words", ide.send(address, "echo", value))
  t.eq(nil, ide.send(address, "missing", value))
end

-- avi's background process serves every window, so it must not stand still
-- while an IDE starts or stops.
function T.starting_and_stopping_inside_async_do_not_block()
  helpers.isolate()
  local directory = t.repo()
  local address = ide.address(directory)
  local function without_blocking(fn)
    local result
    require("avi.util").async(function() result = { fn() } end)
    t.eq(nil, result, "it was still going when async returned")
    return t.wait(function() return result end)
  end
  t.eq({ address }, without_blocking(function() return helpers.start(directory) end))
  t.eq({ true }, without_blocking(function() return ide.stop(address) end))
end

return T
