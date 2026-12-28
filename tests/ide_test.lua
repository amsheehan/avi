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
  helpers.isolate()
  local address = helpers.start(t.repo())
  -- A client that inherits this cannot load its own modules, so gets no answer.
  helpers.setenv("VIMRUNTIME", "/nonexistent")
  t.eq("1", ide.call(address, "1"))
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
  local address, err = ide.start(t.tmp() .. "/missing", { ui = "", animations = false })
  t.eq(nil, address)
  t.eq("The IDE did not start.", err)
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
  local pid = helpers.pid(address)
  t.eq(true, ide.stop(address))
  t.eq(false, ide.running(address))
  t.eq(false, server.alive())
  t.wait(function() return vim.uv.kill(pid, 0) ~= 0 end, 2000, "the process is still there")
  t.eq(false, ide.busy(directory))
end

function T.an_ide_no_screen_ever_showed_can_be_stopped()
  helpers.isolate()
  local address = helpers.start(t.repo())
  t.eq(true, ide.stop(address))
  t.eq(false, ide.running(address))
end

function T.an_ide_that_does_not_answer_costs_only_the_timeout()
  local address, _, directory = open()
  local pid = helpers.pid(address)
  vim.uv.kill(pid, "sigstop")
  t.defer(function() vim.uv.kill(pid, "sigcont") end)
  local before = vim.uv.hrtime()
  t.eq(nil, ide.call(address, "1", 300))
  t.ok(vim.uv.hrtime() - before < 1e9, "it took longer than a second")
  t.eq(nil, ide.unsaved(address))
  t.eq(true, ide.busy(directory))
  -- Its unsaved work would be out of reach behind a second IDE.
  local started, err = ide.start(directory, { ui = "", animations = false })
  t.eq(nil, started)
  t.eq("The IDE is not answering.", err)
  t.eq(false, ide.stop(address), "it is still there")
  vim.uv.kill(pid, "sigcont")
  t.wait(function() return ide.running(address) end)
  vim.wait(300)
  t.eq(true, ide.running(address), "it does not quit later, when it answers again")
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
