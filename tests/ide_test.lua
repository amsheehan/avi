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

-- As if it were on no screen. avi saves and stops only an IDE that is hidden.
local function hide(server) server.lua("vim.api.nvim_list_uis = function() return {} end") end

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
  helpers.setenv("AVI_IDE_STATE", '{"animations":true}') -- as inside another IDE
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
  local address = helpers.start(directory, { ui = "/tmp/it's", tui = vim.fn.getpid(), animations = true, file = file, line = 3 })
  helpers.attach(address)
  local server = helpers.server(address)
  t.eq(file, server.lua("return vim.api.nvim_buf_get_name(0)"))
  t.eq(3, server.lua("return vim.fn.line('.')"))
  t.eq({ ui = "/tmp/it's", tui = vim.fn.getpid(), animations = true, file = file, line = 3 }, server.lua("return AviIde.state"))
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
  local files = ide.unsaved(address)
  for _, file in ipairs(files) do file.version, file.disk = nil, nil end
  t.eq({
    { path = directory .. "/README.md", name = "README.md", lines = { "changed" } },
    { path = "", name = "[No Name]", lines = { "scratch" } },
  }, files)
  t.ok(ide.busy(directory))
end

-- A buffer as a picker's preview: unnamed, unlisted and filled by a plugin.
local preview = [[
  local preview = vim.api.nvim_create_buf(false, false)
  vim.api.nvim_buf_set_lines(preview, 0, -1, false, { "previewed" })
]]

function T.unnamed_buffers_are_unsaved_only_when_listed()
  local address, server, directory = open()
  server.lua(preview)
  t.eq({}, ide.unsaved(address))
  edit(server)
  server.lua([[
    vim.cmd.enew()
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { "typed" })
  ]])
  t.eq({ directory .. "/README.md", "" }, vim.tbl_map(function(file) return file.path end, ide.unsaved(address)))
end

-- Neovim refuses to quit with these too; a plugin writes them somewhere.
function T.unsaved_edits_that_a_plugin_writes_are_reported()
  local address, server = open()
  server.lua([[
    vim.cmd.enew()
    vim.bo.buftype = "acwrite"
    vim.api.nvim_buf_set_name(0, "plugin://it")
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { "changed" })
  ]])
  local files = ide.unsaved(address)
  t.eq(1, #files)
  t.eq({ "changed" }, files[1].lines)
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

-- Neovim would ask whether to write over the agent's change, and wait for ever
-- for an answer: a hidden IDE has no screen to ask on.
function T.save_writes_a_file_that_changed_on_disk_without_asking()
  local address, server, directory = open()
  edit(server)
  vim.wait(1100) -- the times of files are compared in seconds on some systems
  t.write(directory .. "/README.md", "agent was here\n")
  t.eq(true, ide.save(address))
  t.eq("changed\n", t.read(directory .. "/README.md"))
end

-- What nobody has seen is not dropped, nor what somebody is looking at.
function T.stop_can_be_limited_to_the_edits_that_were_seen()
  local address, server = open()
  edit(server)
  t.eq({ false, "shown" }, { ide.stop(address, ide.unsaved(address)) })
  hide(server)
  t.eq({ false, "unsaved" }, { ide.stop(address, {}) })
  local seen = ide.unsaved(address)
  server.lua("vim.api.nvim_buf_set_lines(0, 0, -1, false, { 'more' })")
  t.eq({ false, "unsaved" }, { ide.stop(address, seen) })
  t.ok(server.alive())
  t.eq(true, (ide.stop(address, ide.unsaved(address))))
end

-- Writing one file can take long, or change another.
function T.save_can_be_limited_to_what_was_seen()
  local address, server, directory = open(t.repo({ ["b.txt"] = "b\n", ["c.txt"] = "c\n" }))
  edit(server)
  local function change(file, text)
    server.lua("vim.cmd('hide edit ' .. ...); vim.api.nvim_buf_set_lines(0, 0, -1, false, { select(2, ...) })", file, text)
  end
  change("b.txt", "mine")
  change("c.txt", "mine")
  hide(server)
  server.lua([[
    vim.api.nvim_create_autocmd("BufWritePost", { pattern = "README.md", callback = function()
      vim.fn.writefile({ "written by a hook" }, "b.txt")
    end })
  ]])
  local seen = ide.unsaved(address)
  change("README.md", "seen")
  server.lua("vim.cmd('hide buffer c.txt'); vim.api.nvim_buf_set_lines(0, 0, -1, false, { 'not seen' })")
  t.eq({ false, "changed" }, { ide.save(address, seen) })
  t.eq("hello\n", t.read(directory .. "/README.md"), "edited since")
  t.eq("c\n", t.read(directory .. "/c.txt"), "edited since")
  t.eq("mine\n", t.read(directory .. "/b.txt"))

  change("b.txt", "mine again")
  t.eq({ false, "changed" }, { ide.save(address, ide.unsaved(address)) })
  t.eq("seen\n", t.read(directory .. "/README.md"))
  t.eq("not seen\n", t.read(directory .. "/c.txt"))
  t.eq("written by a hook\n", t.read(directory .. "/b.txt"), "changed on disk since")
  t.eq({ true }, { ide.save(address, ide.unsaved(address)) })
  t.eq("mine again\n", t.read(directory .. "/b.txt"))
end

function T.a_renamed_buffer_has_not_been_seen()
  local address, server, directory = open()
  server.lua("vim.cmd.edit('new.txt'); vim.api.nvim_buf_set_lines(0, 0, -1, false, { 'mine' })")
  hide(server)
  local seen = ide.unsaved(address)
  server.lua("vim.api.nvim_buf_set_name(0, 'other.txt')")
  t.eq({ false, "changed" }, { ide.save(address, seen) })
  t.eq(nil, t.read(directory .. "/other.txt"))
end

-- As when an archive is unpacked over it.
function T.a_replaced_file_has_not_been_seen_whatever_its_date()
  local address, server, directory = open()
  edit(server)
  hide(server)
  local seen = ide.unsaved(address)
  t.sh(directory, "echo agent > new && touch -r README.md new && mv new README.md") -- as long as "hello"
  t.eq({ false, "changed" }, { ide.save(address, seen) })
  t.eq("agent\n", t.read(directory .. "/README.md"))
end

-- It is that avi's to return to, from the moment it asks for it.
function T.an_ide_that_another_avi_took_over_is_neither_saved_nor_stopped()
  local address, server, directory = open()
  edit(server)
  hide(server)
  server.lua("AviIde.state.ui = '/theirs'")
  local seen = ide.unsaved(address)
  t.eq({ false, "other" }, { ide.save(address, seen, "/ours") })
  t.eq("hello\n", t.read(directory .. "/README.md"))
  t.eq({ false, "other" }, { ide.stop(address, seen, "/ours") })
  t.ok(server.alive())
  t.eq({ true }, { ide.save(address, seen, "/theirs") })
  t.eq({ true }, { ide.stop(address, {}, "/theirs") })
end

-- Buffers and their changes are counted from the start again in each process.
function T.edits_seen_in_an_ide_that_ended_say_nothing_about_the_next_one()
  local address, server, directory = open()
  edit(server)
  local seen = ide.unsaved(address)
  t.eq(true, ide.stop(address))
  helpers.start(directory)
  helpers.attach(address)
  server = helpers.server(address)
  edit(server)
  hide(server)
  t.eq({ false, "unsaved" }, { ide.stop(address, seen) })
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

-- Switching ---------------------------------------------------------------------

-- Wait until the IDE is on screen without its cover.
local function ide_shown(ui, directory)
  t.wait(function() return ui.on() == "ide" end, 5000, "the IDE never took the screen\n" .. ui.screen())
  local server = ui.ide(directory or ui.repo)
  t.wait(function() return not server.lua("return AviIde.dither.covered()") end, 3000, "the IDE stayed covered")
  return server
end

-- Press the key and wait until the other side is on screen without its cover.
local function to_ide(ui, directory)
  ui.keys("Space", ";")
  return ide_shown(ui, directory)
end

local function to_avi(ui)
  ui.keys("Space", ";")
  t.wait(function() return ui.on() == "avi" end, 5000, "avi never took the screen back\n" .. ui.screen())
  t.wait(function() return not ui.lua("return require('avi.ui.dither').covered()") end, 3000, "avi stayed covered")
end

-- The terminal can be a few frames behind the Neovim that draws on it.
local function clean(ui)
  t.wait(function() return not ui.screen():find("█", 1, true) end, 3000, "some of the cover is left\n" .. ui.screen())
end

-- Collect avi's messages, or an IDE's, instead of showing them.
local function listen(server)
  server.lua("_G.said = {}; vim.notify = function(message) table.insert(_G.said, message) end")
  return function() return table.concat(server.lua("return _G.said"), "\n") end
end

-- What was asked for has failed: avi is still on screen, with a message.
local function stays(ui, said, message)
  t.wait(function() return said():find(message, 1, true) end, 5000, "avi never said: " .. message)
  t.wait(function() return not ui.lua("return require('avi.ui.dither').covered()") end, 3000, "avi stayed covered")
  t.eq("avi", ui.on())
  t.eq(false, ui.lua("return require('avi')._hidden()"))
end

-- A key press that must leave avi on screen, with a message.
local function refused(ui, said, message)
  ui.keys("Space", ";")
  stays(ui, said, message)
end

-- A workspace of its own, with the sidebar cursor on it.
local function workspace(ui, params)
  local id = ui.lua([[
    local client = require("avi.client")
    return assert(client.call("start", vim.tbl_extend("force", { directory = ..., worktree = true }, select(2, ...)))).workspace
  ]], ui.repo, params or vim.empty_dict())
  local found = t.wait(function()
    local one = ui.lua("local client = require('avi.client'); client.poll(); return client.state.workspaces[...]", id)
    return one and one.status ~= "preparing" and one
  end, 10000, "the workspace is still being prepared")
  return found
end

local function point_at(ui, id)
  t.ok(ui.lua([[
    local sidebar = require("avi.ui.sidebar")
    vim.api.nvim_set_current_win(sidebar.window)
    sidebar.draw()
    for line = 1, vim.api.nvim_buf_line_count(sidebar.buffer) do
      vim.api.nvim_win_set_cursor(sidebar.window, { line, 0 })
      local row = sidebar.current()
      if row and row.workspace == ... then return true end
    end
  ]], id), "the workspace is not in the sidebar")
end

function T.the_key_switches_to_the_ide_and_back()
  local ui = helpers.avi()
  ui.keys("Space", ";")
  t.wait(function() return ui.on() == "ide" end, 5000, "the IDE takes the screen")
  local server = ui.ide(ui.repo)
  t.eq(vim.uv.fs_realpath(ui.repo), server.lua("return vim.uv.cwd()"))
  t.wait(function() return not server.lua("return AviIde.dither.covered()") end, 3000, "it uncovers")
  t.eq(true, ui.lua("return require('avi')._hidden()"))
  ui.keys("Space", ";")
  t.wait(function() return ui.on() == "avi" end, 5000, "avi takes it back")
  t.wait(function() return not ui.lua("return require('avi.ui.dither').covered()") end, 3000)
  t.eq(false, ui.lua("return require('avi')._hidden()"))
  clean(ui)
  t.match("Sessions", ui.screen())
  t.ok(server.alive(), "the IDE keeps running while hidden")
end

-- Each side makes itself one that keeps running without a screen, which Neovim announces.
function T.a_round_trip_leaves_no_messages()
  local ui = helpers.avi()
  local server = to_ide(ui)
  to_avi(ui)
  to_ide(ui)
  to_avi(ui)
  for name, side in pairs({ avi = ui, ["the IDE"] = server }) do
    t.eq("", side.lua("return vim.fn.execute('messages')"), name)
  end
end

function T.an_unsaved_edit_survives_a_round_trip()
  local ui = helpers.avi()
  local server = to_ide(ui)
  server.lua("vim.cmd.enew()")
  ui.keys("ihello", "Escape")
  t.wait(function()
    return server.lua("return vim.fn.mode() == 'n' and vim.fn.getline(1) == 'hello'")
  end, 3000, "the text never arrived")
  local buffer = server.lua("return vim.api.nvim_get_current_buf()")
  to_avi(ui)
  to_ide(ui)
  t.eq({ buffer, true, "hello" },
    server.lua("return { vim.api.nvim_get_current_buf(), vim.bo.modified, vim.fn.getline(1) }"))
  t.eq(1, #helpers.pids(ide.address(ui.repo)))
end

function T.each_workspace_has_its_own_ide()
  local ui = helpers.avi()
  local first = to_ide(ui)
  to_avi(ui)
  local one = workspace(ui)
  t.eq("ready", one.status)
  point_at(ui, one.id)
  local second = to_ide(ui, one.dir)
  t.eq(vim.uv.fs_realpath(one.dir), second.lua("return vim.uv.cwd()"))
  t.ok(first.lua("return vim.fn.getpid()") ~= second.lua("return vim.fn.getpid()"))
  t.eq(vim.uv.fs_realpath(ui.repo), first.lua("return vim.uv.cwd()"))
end

-- avi started inside a worktree or a subdirectory opens the main checkout's.
function T.without_a_workspace_the_main_checkout_is_opened()
  local repo = t.repo({ ["sub/file"] = "x\n" })
  local ui = helpers.avi({ repo = repo .. "/sub" })
  local server = to_ide(ui, repo)
  t.eq(repo, server.lua("return vim.uv.cwd()"))
end

function T.the_ide_is_told_where_avi_is_every_time()
  local ui = helpers.avi()
  local server = to_ide(ui)
  local before = server.lua("return AviIde.state.ui")
  t.eq(ui.lua("return vim.v.servername"), before)
  edit(server) -- or it would not outlive this terminal
  to_avi(ui)
  ui.close()
  local again = helpers.avi({ repo = ui.repo })
  t.eq(server.lua("return vim.fn.getpid()"), to_ide(again).lua("return vim.fn.getpid()"), "the same IDE")
  local state = server.lua("return AviIde.state")
  t.ok(state.ui ~= before)
  t.eq(again.lua("return vim.v.servername"), state.ui)
  t.eq(again.lua("return vim.uv.os_getppid()"), state.tui)
  to_avi(again)
end

function T.a_second_press_during_the_transition_does_nothing_more()
  local ui = helpers.avi({ settings = { animations = true } })
  local count = [[
    local dither = ...
    local cover = dither.cover
    _G.covers = 0
    dither.cover = function(done) _G.covers = _G.covers + 1; cover(done) end
  ]]
  ui.lua("(function(...) " .. count .. " end)(require('avi.ui.dither'))")
  ui.keys("Space", ";", "Space", ";")
  t.wait(function() return ui.on() == "ide" end, 5000)
  local server = ui.ide(ui.repo)
  t.wait(function() return not server.lua("return AviIde.dither.covered()") end, 3000)
  t.ok(not vim.wait(1000, function() return ui.on() ~= "ide" end), "it stays on the IDE")
  t.eq(true, ui.lua("return require('avi')._hidden()"))
  t.eq(1, ui.lua("return _G.covers"), "one transition")
  -- And the same on the way back.
  server.lua("(function(...) " .. count .. " end)(AviIde.dither)")
  ui.keys("Space", ";", "Space", ";")
  t.wait(function() return ui.on() == "avi" end, 5000)
  t.ok(not vim.wait(1000, function() return ui.on() ~= "avi" end), "it stays on avi")
  t.eq(false, ui.lua("return require('avi.ui.dither').covered()"))
  t.eq(1, server.lua("return _G.covers"), "one transition back")
end

function T.a_resize_while_away_leaves_no_cover_behind()
  local ui = helpers.avi()
  to_ide(ui)
  ui.resize(160, 48)
  to_avi(ui)
  t.wait(function() return ui.screen():find("Ctrl-P Commands   Ctrl-] Sidebar", 1, true) end, 3000,
    "avi's statusline is not on screen")
  clean(ui)
  local rows = vim.split(ui.screen(), "\n")
  t.match("Ctrl%-P Commands   Ctrl%-%] Sidebar *$", rows[47], "the statusline is above the command line")
  t.eq({ 160, 48 }, ui.lua("return { vim.o.columns, vim.o.lines }"))
end

function T.a_switch_that_cannot_connect_leaves_avi_on_screen()
  local ui = helpers.avi()
  local said = listen(ui)
  local nobody = t.tmp() .. "/nobody.sock"
  ui.lua("local address = ...; require('avi.ide').start = function() return address end", nobody)
  refused(ui, said, "Cannot connect")
  -- Without the place in avi's code, which would push it over the line's end.
  t.match("^E%d+: Cannot connect to " .. vim.pesc(nobody), said())
end

function T.an_ide_that_cannot_start_leaves_avi_on_screen()
  local ui = helpers.avi()
  local said = listen(ui)
  ui.lua("require('avi.ide').start = function() return nil, 'The IDE did not start.' end")
  refused(ui, said, "The IDE did not start.")
end

function T.an_ide_that_does_not_take_the_arrival_leaves_avi_on_screen()
  local ui = helpers.avi()
  local server = to_ide(ui)
  to_avi(ui)
  server.lua("AviIde.arrive = function() error('broken') end")
  refused(ui, listen(ui), "The IDE for " .. vim.fs.basename(ui.repo) .. " is not answering.")
end

-- It can be too busy for avi's first question and answer the next ones.
function T.an_ide_that_answers_late_is_still_told_where_avi_is()
  local ui = helpers.avi()
  local server = to_ide(ui)
  to_avi(ui)
  server.lua("AviIde.state.ui = '/nonexistent'")
  ui.lua([[
    local ide = require("avi.ide")
    local call = ide.call
    ide.call = function() ide.call = call end
  ]])
  to_ide(ui)
  t.eq(ui.lua("return vim.v.servername"), server.lua("return AviIde.state.ui"))
end

-- The demo would replace the transition, and with it what was to follow.
function T.the_dither_demo_does_not_cancel_a_switch()
  local ui = helpers.avi()
  ui.lua("vim.schedule(function() require('avi').ide(); vim.cmd.AviDither() end)")
  t.wait(function() return ui.on() == "ide" end, 5000, "the IDE never took the screen")
end

-- Neither side may end up covered, or taking no more keys.
function T.a_transition_that_goes_wrong_does_not_stop_a_switch()
  for what, change in pairs({
    ["an error"] = "local frame = dither.frame; local count = 0; dither.frame = function(...)"
      .. " count = count + 1; if count > 2 then dither.frame = frame; error('broken') end; return frame(...) end",
    ["an interruption"] = "local cover = dither.cover; dither.cover = function(done)"
      .. " dither.cover = cover; cover(done); vim.defer_fn(dither.solid, 50) end",
  }) do
    local ui = helpers.avi()
    local said = listen(ui)
    ui.lua("local dither = require('avi.ui.dither'); " .. change)
    ui.keys("Space", ";")
    t.wait(function() return ui.on() == "ide" end, 5000, what .. ": the IDE never took the screen")
    local server = ide_shown(ui)
    t.eq(what == "an error", said():find("broken", 1, true) ~= nil, what .. ": " .. said())
    server.lua("vim.notify = function() end; local dither = AviIde.dither; " .. change)
    to_avi(ui)
    to_ide(ui)
    to_avi(ui)
  end
end

-- A second terminal can come to a side while the first one is leaving it.
function T.a_transition_interrupted_by_another_screen_leaves_no_side_stuck()
  helpers.isolate()
  local ui = helpers.avi()
  local server = to_ide(ui)
  edit(server) -- or it would not outlive this terminal
  -- It never finishes covering for this terminal.
  server.lua("local first = AviIde.state.tui; AviIde.dither.now = function() return AviIde.state.tui == first and 0 or vim.uv.now() end")
  ui.keys("Space", ";")
  t.wait(function() return server.lua("return AviIde.dither.covered()") end, 3000, "it never started to leave")
  ui.close()
  local said = listen(server)
  local again = helpers.avi({ repo = ui.repo })
  to_ide(again)
  t.eq("", said())
  to_avi(again)
end

-- avi can end between starting an IDE and showing it.
function T.an_ide_that_was_started_but_never_shown_is_no_obstacle()
  helpers.isolate()
  local ui = helpers.avi()
  helpers.start(ui.repo, { ui = "/nonexistent", animations = false })
  local server = to_ide(ui)
  t.eq(ui.lua("return vim.v.servername"), server.lua("return AviIde.state.ui"))
  to_avi(ui)
end

function T.with_animations_off_nothing_is_drawn()
  local watch = [[
    local dither = ...
    _G.drawn = dither.covered()
    for _, name in ipairs({ "solid", "cover", "uncover" }) do
      local original = dither[name]
      dither[name] = function(...)
        original(...)
        _G.drawn = _G.drawn or dither.covered()
      end
    end
  ]]
  local ui = helpers.avi({
    settings = { animations = false },
    config = "vim.g.mapleader = ' '\n;(function(...)\n" .. watch .. "\nend)(AviIde.dither)",
  })
  ui.lua("(function(...) " .. watch .. " end)(require('avi.ui.dither'))")
  local server = to_ide(ui)
  to_avi(ui)
  to_ide(ui)
  t.eq(false, server.lua("return _G.drawn"))
  t.eq(false, ui.lua("return _G.drawn"))
end

-- The IDE keeps the cover it was left with, but avi can come back without one.
function T.turning_animations_off_also_removes_the_last_cover()
  local ui = helpers.avi()
  local server = to_ide(ui)
  to_avi(ui)
  t.eq(true, server.lua("return AviIde.dither.covered()"))
  edit(server) -- or it would not outlive this terminal
  ui.close()
  to_ide(helpers.avi({ repo = ui.repo, settings = { animations = false } }))
  t.eq(false, server.lua("return AviIde.dither.covered()"))
end

-- It has one way back, so a second screen would take the first one's.
function T.an_ide_on_one_screen_is_refused_to_another()
  local first = helpers.avi()
  local server = to_ide(first)
  local second = helpers.avi({ repo = first.repo })
  local said = listen(second)
  second.keys("Space", ";")
  t.wait(function() return said() ~= "" end, 5000, "nothing was said")
  t.eq("The IDE for " .. vim.fs.basename(first.repo) .. " is on another screen.", said())
  t.eq(false, second.lua("return require('avi')._hidden()"))
  t.eq(1, server.lua("return #vim.api.nvim_list_uis()"))
  to_avi(first)
  to_ide(second, first.repo)
end

function T.files_changed_on_disk_are_reloaded_on_arrival()
  local ui = helpers.avi()
  local server = to_ide(ui)
  server.lua("vim.cmd.edit('README.md')")
  to_avi(ui)
  -- Neovim watches the files itself, but not everywhere (a network drive). So
  -- turn its watcher off while the file changes.
  server.lua("vim.o.autoread = false")
  t.write(ui.repo .. "/README.md", "agent was here\n")
  vim.wait(300)
  server.lua("vim.o.autoread = true")
  t.eq("hello", server.lua("return vim.fn.getline(1)"))
  to_ide(ui)
  t.eq("agent was here", server.lua("return vim.fn.getline(1)"))
end

-- An agent changed a file that has unsaved edits in the IDE, which was hidden.
-- `watched`: whether Neovim's own watcher notices that before the switch back.
-- `config`: the IDE's; `more`: run in the IDE once it has the edits.
local function warns(watched, come_back, config, more)
  local ui = helpers.avi({ config = config })
  local server = to_ide(ui)
  server.lua("vim.cmd.edit('README.md'); vim.api.nvim_buf_set_lines(0, 0, -1, false, { 'mine' })")
  if more then server.lua(more) end
  to_avi(ui)
  if not watched then server.lua("vim.o.autoread = false") end
  for _, text in ipairs({ "agent was here\n", "agent was here again\n" }) do
    t.write(ui.repo .. "/README.md", text)
    vim.wait(500)
  end
  server.lua("vim.o.autoread = true")
  come_back(ui)
  local warning = 'W12: Warning: File "README.md" has changed and the buffer was changed in Vim as well'
  t.wait(function() return ui.screen():find(warning, 1, true) end, 3000, "no warning on screen\n" .. ui.screen())
  t.eq({ mode = "n", blocking = false }, server.lua("return vim.api.nvim_get_mode()"))
  t.eq(false, server.lua("return AviIde.dither.covered()"))
  clean(ui)
  local _, count = server.lua("return vim.fn.execute('messages')"):gsub("W12", "")
  t.eq(1, count, "warnings in :messages")
  t.eq({ "mine", true }, server.lua("return { vim.fn.getline(1), vim.bo.modified }"))
  ui.keys("A", "!", "Escape")
  t.wait(function() return server.lua("return vim.fn.mode() == 'n' and vim.fn.getline(1) == 'mine!'") end, 3000,
    "it takes no keys")
  -- Once is enough.
  server.lua("vim.cmd('messages clear')")
  to_avi(ui)
  to_ide(ui)
  vim.wait(300)
  t.ok(not server.lua("return vim.fn.execute('messages')"):find("W12", 1, true), "it warned again")
end

function T.a_conflict_noticed_while_hidden_is_shown_on_arrival() warns(true, to_ide) end
function T.a_conflict_noticed_on_arrival_is_shown() warns(false, to_ide) end
local function by_opening_it(ui)
  ui.lua("local file = ...; vim.schedule(function() require('avi').edit(file, 1, vim.fs.dirname(file)) end)",
    ui.repo .. "/README.md")
  ide_shown(ui)
end
function T.a_conflict_in_the_file_that_opens_is_shown() warns(false, by_opening_it) end
-- Neovim looks at the file as soon as a window shows it again.
function T.a_conflict_in_a_file_without_a_window_that_opens_is_shown()
  warns(false, by_opening_it, nil, "vim.cmd('hide enew')")
end
function T.a_conflict_is_shown_also_when_the_transition_fails()
  warns(false, function(ui)
    local server = ui.ide(ui.repo)
    server.lua([[
      vim.notify = function() end -- two messages at once would wait for Enter
      local dither = AviIde.dither
      local uncover = dither.uncover
      dither.uncover = function(done)
        dither.uncover = uncover
        uncover(done)
        vim.defer_fn(function()
          local frame = dither.frame
          dither.frame = function() error("broken") end
          vim.cmd("doautocmd <nomodeline> VimResized")
          dither.frame = frame
        end, 50)
      end
    ]])
    return to_ide(ui)
  end)
end

function T.an_autocommand_for_other_files_does_not_stop_the_warning()
  warns(false, to_ide, "vim.g.mapleader = ' '\nvim.cmd('au FileChangedShell *.foo let v:fcs_choice = \"reload\"')")
end

-- With an autocommand for it, that decides instead of avi.
function T.the_users_own_answer_to_a_conflict_counts()
  local ui = helpers.avi({ config = "vim.g.mapleader = ' '\nvim.cmd('au FileChangedShell * let v:fcs_choice = \"reload\"')" })
  local server = to_ide(ui)
  server.lua("vim.cmd.edit('README.md'); vim.api.nvim_buf_set_lines(0, 0, -1, false, { 'mine' })")
  to_avi(ui)
  server.lua("vim.o.autoread = false")
  t.write(ui.repo .. "/README.md", "agent was here\n")
  vim.wait(300)
  to_ide(ui)
  t.wait(function() return server.lua("return vim.fn.getline(1)") == "agent was here" end, 3000, "not reloaded")
  t.ok(not server.lua("return vim.fn.execute('messages')"):find("W12", 1, true))
end

-- One that sets no choice has decided too: to do nothing.
function T.the_users_own_silence_about_a_conflict_counts()
  local ui = helpers.avi()
  local server = to_ide(ui)
  for _, pattern in ipairs({ "*.md", "docs/*.md", ui.repo .. "/docs/*", "*.{txt,md}", "<buffer>" }) do
    t.write(ui.repo .. "/docs/a.md", "hello\n")
    server.lua([[
      vim.cmd("edit! docs/a.md")
      vim.api.nvim_buf_set_lines(0, 0, -1, false, { "mine" })
      _G.asked = 0
      vim.api.nvim_create_autocmd("FileChangedShell", { group = vim.api.nvim_create_augroup("User", {}),
        pattern = ..., callback = function() _G.asked = _G.asked + 1 end })
    ]], pattern)
    to_avi(ui)
    server.lua("vim.o.autoread = false")
    t.write(ui.repo .. "/docs/a.md", "agent was here\n")
    vim.wait(300)
    server.lua("vim.o.autoread = true")
    to_ide(ui)
    t.wait(function() return server.lua("return _G.asked") == 1 end, 3000, pattern .. ": it was not asked")
    vim.wait(100)
    t.ok(not server.lua("return vim.fn.execute('messages')"):find("W12", 1, true), pattern .. ": avi warned")
    t.eq({ "mine", "n" }, server.lua("return { vim.fn.getline(1), vim.api.nvim_get_mode().mode }"), pattern)
  end
end

function T.ctrl_g_semicolon_switches_from_the_composers_insert_mode()
  local ui = helpers.avi()
  ui.lua("require('avi').new_session(); require('avi.ui.chat').focus_composer(true)")
  t.wait(function() return ui.lua("return vim.fn.mode()") == "i" end)
  ui.keys("C-g", ";")
  t.wait(function() return ui.on() == "ide" end, 5000, "the IDE takes the screen")
end

local function failed_workspace(ui)
  ui.lua([[
    local worktree = require("avi.worktree")
    local create = worktree.create
    worktree.create = function()
      worktree.create = create
      return nil, "no"
    end
  ]])
  return workspace(ui)
end

local function archived_workspace(ui)
  -- One without a conversation would be deleted instead.
  local archived = workspace(ui, { text = "hello" })
  t.wait(function()
    return ui.lua([[
      local client = require("avi.client")
      client.call("archive", { workspace = ..., force = true })
      client.poll()
      local one = client.state.workspaces[...]
      return one and one.archived_at ~= nil
    ]], archived.id)
  end, 10000, "the workspace was not archived")
  ui.lua("require('avi.ui.sidebar').show_archived = true")
  return archived
end

function T.archived_and_unready_workspaces_are_refused()
  local ui = helpers.avi()
  local said = listen(ui)
  local unready = failed_workspace(ui)
  t.eq("failed", unready.status)
  point_at(ui, unready.id)
  refused(ui, said, "The workspace's worktree is not ready yet.")

  local archived = archived_workspace(ui)
  point_at(ui, archived.id)
  refused(ui, said, "This workspace is archived; its worktree is gone.")
end

function T.the_key_does_nothing_in_a_popup()
  local ui = helpers.avi()
  ui.lua([[vim.api.nvim_open_win(vim.api.nvim_create_buf(false, true), true,
    { relative = "editor", row = 1, col = 1, width = 10, height = 3 })]])
  ui.keys("Space", ";")
  t.ok(not vim.wait(1500, function() return ui.on() ~= "avi" end), "avi stays on screen")
  t.eq(false, ui.lua("return require('avi')._hidden()"))
end

function T.an_arrival_opens_its_file_at_its_line()
  local ui = helpers.avi({ repo = t.repo({ ["a b.txt"] = "one\ntwo\nthree\n" }) })
  local file = ui.repo .. "/a b.txt"
  local function go(line)
    ui.lua("local file, line = ...; vim.schedule(function() require('avi').ide({ file = file, line = line }) end)", file, line)
    return ide_shown(ui).lua("return { vim.api.nvim_buf_get_name(0), vim.fn.line('.') }")
  end
  t.eq({ file, 2 }, go(2), "when it starts")
  to_avi(ui)
  t.eq({ file, 3 }, go(3), "when it was running")
  to_avi(ui)
  t.eq({ file, 3 }, go(99), "no further than the last line")
  ui.ide(ui.repo).lua("vim.api.nvim_buf_set_lines(0, 0, 1, false, { 'mine' })")
  to_avi(ui)
  t.eq({ file, 2 }, go(2), "also with unsaved edits in it")
  local server = ui.ide(ui.repo)
  t.eq("mine", server.lua("return vim.fn.getline(1)"))
  to_avi(ui)
  server.lua("vim.o.hidden = false; vim.cmd('hide edit README.md')")
  server.lua("vim.api.nvim_buf_set_lines(0, 0, -1, false, { 'also mine' })")
  t.eq({ file, 2 }, go(2), "also from another file with unsaved edits")
  t.eq({ "also mine" }, server.lua("return vim.api.nvim_buf_get_lines(vim.fn.bufnr('README.md'), 0, -1, false)"))
  t.eq(false, server.lua("return vim.o.hidden"))
end

function T.the_ide_says_when_avi_is_gone()
  local ui = helpers.avi()
  local server = to_ide(ui)
  local said = listen(server)
  local nobody = t.tmp() .. "/nobody.sock"
  server.lua("AviIde.state.ui = ...", nobody)
  ui.keys("Space", ";")
  t.wait(function() return said() == "avi is no longer running. Quit with :qa." end, 3000, "it said nothing")
  -- A socket file whose process died.
  t.write(nobody, "")
  ui.keys("Space", ";")
  t.wait(function() return said():find("\nE%d+: Cannot connect to " .. vim.pesc(nobody)) end, 3000, "it did not say why")
  t.wait(function() return not server.lua("return AviIde.dither.covered()") end, 3000, "it stayed covered")
  t.eq("ide", ui.on())
  -- The key still works after that.
  server.lua("AviIde.state.ui = ...", ui.lua("return vim.v.servername"))
  to_avi(ui)
end

-- A first run can install plugins for minutes before VimEnter.
function T.a_slow_start_is_not_left_covered()
  local ui = helpers.avi({ config = [[
    vim.g.mapleader = " "
    _G.covered = AviIde.dither.covered()
    vim.wait(4000, function() return not AviIde.dither.covered() end)
    _G.uncovered = not AviIde.dither.covered()
    local solid = AviIde.dither.solid
    AviIde.dither.solid = function() _G.again = true; solid() end
  ]] })
  ui.keys("Space", ";")
  t.wait(function() return ui.on() == "ide" end, 5000)
  local server = ui.ide(ui.repo)
  t.eq(true, server.lua("return _G.covered"), "covered from the start")
  t.eq(true, server.lua("return _G.uncovered"), "uncovered before the end of the configuration")
  vim.wait(300)
  t.eq(vim.NIL, server.lua("return _G.again"), "and not covered again after it")
end

function T.the_cover_does_not_come_back_after_a_quick_start()
  local ui = helpers.avi()
  local server = to_ide(ui)
  t.ok(not vim.wait(1700, function() return server.lua("return AviIde.dither.covered()") end))
end

-- What avi listens on is not always a socket file that the IDE can find: Neovim
-- has no address when its own directory for sockets cannot be used, and it can
-- be told to listen on a port.
function T.the_ide_can_return_to_any_avi()
  for _, listening in ipairs({ "", "vim.fn.serverstart('127.0.0.1:0')" }) do
    local ui = helpers.avi()
    ui.lua("vim.fn.serverstop(vim.v.servername) " .. listening)
    t.eq(nil, ui.lua("return vim.v.servername"):match("^/"))
    -- It outlives the SIGKILL that ends this avi.
    local own = vim.fs.dirname(ide.address(ui.repo)) .. "/ui-" .. ui.lua("return vim.fn.getpid()") .. ".sock"
    t.defer(function() os.remove(own) end)
    for _ = 1, 2 do
      ui.keys("Space", ";")
      t.wait(function() return ui.lua("return #vim.api.nvim_list_uis()") == 0 end, 5000, "avi stays on screen")
      local server = ui.ide(ui.repo)
      t.eq(own, server.lua("return AviIde.state.ui"))
      t.wait(function() return not server.lua("return AviIde.dither.covered()") end, 3000)
      ui.keys("Space", ";")
      t.wait(function() return ui.lua("return #vim.api.nvim_list_uis()") == 1 end, 5000, "avi never came back")
      t.wait(function() return not ui.lua("return require('avi.ui.dither').covered()") end, 3000)
    end
  end
end

-- Messages while a side has no screen. Neovim crashes when one waits for a key
-- then, and a hidden Neovim that waits for a key answers nobody.
local several = "LSP: a\nb\nc"
local endless = ("line\n"):rep(150) .. "the end"

-- The IDE or avi, with something unsaved in it, on screen; and how to look at it.
local function with_work(side)
  local ui = helpers.avi()
  local server, work, leave, come_back = ui, nil, to_ide, to_avi
  if side == "ide" then
    server, leave, come_back = to_ide(ui), to_avi, to_ide
    edit(server)
    work = function() return server.lua("return vim.bo.modified and vim.fn.getline(1)") end
  else
    ui.lua("require('avi').new_session(); require('avi.ui.chat').focus_composer(true)")
    t.wait(function() return ui.lua("return vim.fn.mode()") == "i" end)
    ui.keys("changed", "Escape")
    work = function()
      return ui.lua("return vim.api.nvim_buf_get_lines(require('avi.ui.chat').active().composer, 0, 1, false)[1]")
    end
    t.wait(function() return ui.lua("return vim.fn.mode()") == "n" and work() == "changed" end)
  end
  -- Not the default, to see that exactly this comes back.
  server.lua("vim.o.messagesopt = 'wait:700,hit-enter,history:1234'")
  return ui, server, work, leave, come_back
end

local function survives(side, message, during_the_cover)
  local ui, server, work, leave, come_back = with_work(side)
  local pid = server.lua("return vim.fn.getpid()")
  if during_the_cover then
    server.lua("_G.message = ...; local dither = AviIde and AviIde.dither or require('avi.ui.dither')\n" .. [[
      local cover = dither.cover
      dither.cover = function(done)
        vim.defer_fn(function() vim.notify(_G.message, vim.log.levels.ERROR) end, 60)
        dither.cover = cover
        cover(done)
      end
    ]], message)
    leave(ui)
  else
    leave(ui)
    server.lua("local message = ...; vim.schedule(function() vim.notify(message, vim.log.levels.ERROR) end)", message)
  end
  vim.wait(300)
  ui.keys("Space", ";")
  local function alive() return vim.uv.kill(pid, 0) == 0 end
  vim.wait(3000, function() return not alive() or ui.on() == side end)
  t.ok(alive(), "the process of the " .. side .. " died")
  t.eq(side, ui.on(), "on screen")
  local covered = "return (AviIde and AviIde.dither or require('avi.ui.dither')).covered()"
  t.wait(function() return not server.lua(covered) end, 3000, "it stayed covered")
  clean(ui)
  t.eq("changed", work())
  t.eq("n", server.lua("return vim.api.nvim_get_mode().mode"))
  t.ok(server.lua("return vim.fn.execute('messages')"):find(message, 1, true), "the message is lost")
  t.eq({ "wait:700,hit-enter,history:1234", true }, server.lua("return { vim.o.messagesopt, vim.o.more }"))
  -- And it all works a second time.
  leave(ui)
  come_back(ui)
end

function T.a_message_of_several_lines_does_not_end_the_hidden_ide() survives("ide", several) end
function T.a_message_of_several_lines_does_not_end_the_hidden_avi() survives("avi", several) end
function T.a_message_longer_than_the_screen_does_not_block_the_hidden_ide() survives("ide", endless) end
function T.a_message_longer_than_the_screen_does_not_block_the_hidden_avi() survives("avi", endless) end
function T.a_message_during_the_cover_does_not_end_the_ide() survives("ide", several, true) end
function T.a_message_during_the_cover_does_not_end_avi() survives("avi", several, true) end
function T.a_long_message_during_the_cover_does_not_block_the_ide() survives("ide", endless, true) end
function T.a_long_message_during_the_cover_does_not_block_avi() survives("avi", endless, true) end

-- The terminal can be closed while the IDE waits for Enter.
function T.a_prompt_does_not_outlive_its_screen()
  local ui, server, work = with_work("ide")
  server.lua("local message = ...; vim.schedule(function() vim.notify(message, vim.log.levels.ERROR) end)", several)
  local function mode() return server.lua("return vim.api.nvim_get_mode().mode") end
  t.wait(function() return mode() == "r" end, 3000, "no prompt, which a screen still gets")
  ui.close()
  t.wait(function() return mode() == "n" end, 3000, "it still waits for Enter")
  local again = helpers.avi({ repo = ui.repo })
  to_ide(again)
  clean(again)
  t.eq("changed", work())
end

function T.a_switch_that_fails_leaves_the_prompts_as_they_were()
  local ui, server = with_work("ide")
  local options = "return { vim.o.messagesopt, vim.o.more }"
  local before = server.lua(options)
  local nobody = t.tmp() .. "/nobody.sock"
  t.write(nobody, "")
  server.lua("AviIde.state.ui = ...", nobody)
  local said = listen(server)
  ui.keys("Space", ";")
  t.wait(function() return said():find("Cannot connect", 1, true) end, 3000, "it did not say why")
  t.eq(before, server.lua(options))
  server.lua("AviIde.state.ui = ...", ui.lua("return vim.v.servername"))
  to_avi(ui)
  before = ui.lua(options)
  said = listen(ui)
  ui.lua("local address = ...; require('avi.ide').start = function() return address end", nobody)
  refused(ui, said, "Cannot connect")
  t.eq(before, ui.lua(options))
end

-- A common line at the top of a configuration, against loading it twice.
function T.a_bare_autocmd_in_the_configuration_does_not_remove_the_way_back()
  local ui = helpers.avi({ config = "vim.cmd('autocmd!')\nvim.g.mapleader = ' '" })
  local server = to_ide(ui)
  t.eq("avi: agent view", server.lua("return vim.fn.maparg('<Leader>;', 'n', false, true).desc"))
  to_avi(ui)
  to_ide(ui)
  clean(ui)
  t.ok(not server.lua("return vim.fn.execute('messages')"):find("Error", 1, true))
end

-- Opening files -------------------------------------------------------------------

local function app_repo() return t.repo({ ["src/app.lua"] = "one\ntwo\nthree\n" }) end

-- The file and line the IDE's cursor is in.
local function place(server) return server.lua("return { vim.api.nvim_buf_get_name(0), vim.fn.line('.') }") end

-- Open a file as avi's panes do.
local function edit_from_avi(ui, file, line)
  ui.lua("local file, line, directory = ...; vim.schedule(function() require('avi').edit(file, line, directory) end)",
    file, line, ui.repo)
  return ide_shown(ui)
end

local function opens_at(server, file, line)
  t.wait(function() return vim.deep_equal({ file, line }, place(server)) end, 5000, "the file did not open")
end

local function not_in_avi(ui, file)
  t.eq(-1, ui.lua("return vim.fn.bufnr(...)", "^" .. file .. "$"), "avi opened the file itself")
end

-- Type a query into the Ctrl-F pane and wait until it found one thing.
local function find(ui, query, found)
  ui.keys("C-f")
  t.wait(function() return ui.screen():find("Find a file", 1, true) end, 3000, "no pane\n" .. ui.screen())
  ui.keys(query)
  t.wait(function() return ui.screen():find(found, 1, true) end, 3000, "not found\n" .. ui.screen())
end

-- A workspace with a change on line 2 of src/app.lua, in its Changes pane.
local function open_changes(ui)
  local one = workspace(ui)
  t.write(one.dir .. "/src/app.lua", "one\nchanged\nthree\n")
  point_at(ui, one.id)
  ui.keys("d")
  t.wait(function() return ui.screen():find("changed", 1, true) end, 3000, "no diff\n" .. ui.screen())
  return one
end

function T.a_file_chosen_in_the_changes_pane_opens_in_the_ide_at_that_line()
  local ui = helpers.avi({ repo = app_repo() })
  local one = open_changes(ui)
  local file = one.dir .. "/src/app.lua"
  ui.keys("Tab")
  t.ok(ui.lua([[
    local view = require("avi.ui.changes")._views[...]
    vim.wait(1000, function() return vim.api.nvim_get_current_win() == view.diff_window end)
    for row = 1, vim.api.nvim_buf_line_count(view.diff_buffer) do
      local text = vim.api.nvim_buf_get_lines(view.diff_buffer, row - 1, row, false)[1]
      if text:find("changed", 1, true) then
        vim.api.nvim_win_set_cursor(view.diff_window, { row, 0 })
        return true
      end
    end
  ]], one.id), "the changed line is not in the diff")
  ui.keys("Enter")
  local server = ide_shown(ui, one.dir)
  t.eq({ file, 2 }, place(server))
  t.eq(one.dir, server.lua("return vim.uv.cwd()"))
  not_in_avi(ui, file)

  -- And with e, from the tree, at the first change.
  server.lua("vim.cmd.edit('README.md')")
  to_avi(ui)
  t.eq("", ui.lua("return vim.api.nvim_win_get_config(0).relative"), "the pane is closed")
  point_at(ui, one.id)
  ui.keys("d")
  t.wait(function() return ui.screen():find("changed", 1, true) end, 3000, "no diff\n" .. ui.screen())
  ui.keys("e")
  t.eq({ file, 2 }, place(ide_shown(ui, one.dir)))
end

function T.a_changed_file_that_is_gone_is_not_opened()
  local ui = helpers.avi({ repo = app_repo() })
  local one = open_changes(ui)
  local said = listen(ui)
  os.remove(one.dir .. "/src/app.lua")
  ui.keys("e")
  t.wait(function() return said() == "src/app.lua no longer exists." end, 3000, "it said nothing")
  t.ok(not vim.wait(1000, function() return ui.on() ~= "avi" end), "avi stays on screen")
end

function T.a_file_found_with_ctrl_f_opens_in_the_ide()
  local ui = helpers.avi({ repo = app_repo() })
  find(ui, "app", " 1 file ")
  ui.keys("Enter")
  local file = ui.repo .. "/src/app.lua"
  t.eq({ file, 1 }, place(ide_shown(ui)))
  not_in_avi(ui, file)
end

-- As when Neovim is started with the file.
function T.a_new_ide_has_only_the_file_it_was_opened_for()
  local ui = helpers.avi({ repo = app_repo() })
  local file = ui.repo .. "/src/app.lua"
  local server = edit_from_avi(ui, file, 2)
  opens_at(server, file, 2)
  t.wait(function()
    return vim.deep_equal({ file }, server.lua([[
      return vim.tbl_map(function(buffer) return buffer.name end, vim.fn.getbufinfo({ buflisted = 1 }))
    ]]))
  end, 1000, "there are other buffers")
end

-- What opens a dashboard or the last session when Neovim is started without a file.
function T.a_configuration_can_tell_that_a_new_ide_opens_a_file()
  for _, name in ipairs({ "src/app.lua", [["%" # $HOME `x` [a]* \n|.txt]] }) do
    local ui = helpers.avi({ repo = t.repo({ [name] = "one\ntwo\nthree\n" }), config = [[
      vim.g.mapleader = " "
      _G.early = vim.fn.argv()
      vim.api.nvim_create_autocmd("VimEnter", { callback = function()
        if vim.fn.argc() == 0 then vim.schedule(function() vim.cmd.edit("README.md") end) end
      end })
    ]] })
    local file = ui.repo .. "/" .. name
    local server = edit_from_avi(ui, file, 2)
    vim.wait(300)
    t.eq({ file, 2 }, place(server))
    t.eq({ file }, server.lua("return _G.early"))
  end
end

function T.a_configuration_that_ignores_the_screens_arrival_still_shows_the_file()
  local ui = helpers.avi({ repo = app_repo(), config = "vim.g.mapleader = ' '\nvim.opt.eventignore:append('UIEnter')" })
  local file = ui.repo .. "/src/app.lua"
  opens_at(edit_from_avi(ui, file, 2), file, 2)
end

-- Neovim runs no autocommands for a file that opens during another one, and runs what
-- is scheduled while that one waits. Plugins would miss the file.
local events_config = [[
  vim.g.mapleader = " "
  _G.events = {}
  vim.api.nvim_create_autocmd({ "BufReadPre", "BufReadPost", "FileType" }, { callback = function(args)
    if vim.api.nvim_buf_get_name(args.buf):find("app.lua", 1, true) then table.insert(_G.events, args.event) end
  end })
]]
local function busy_during(event, busy)
  return ("vim.api.nvim_create_autocmd('%s', { callback = function() %s end })"):format(event, busy)
end
local three_lines = [[vim.api.nvim_echo({ { "one\ntwo\nthree" } }, true, {})]]

-- Open a file from avi, and press Enter if there is a prompt to answer first.
local function opens_with_its_events(ui, where, prompt)
  local file = ui.repo .. "/src/app.lua"
  ui.lua("local file, directory = ...; vim.schedule(function() require('avi').edit(file, 2, directory) end)", file, ui.repo)
  if prompt then
    t.wait(function() return ui.screen():find("Press ENTER", 1, true) end, 5000, where .. ": no prompt\n" .. ui.screen())
    ui.keys("Enter")
  end
  local server = ide_shown(ui)
  opens_at(server, file, 2)
  t.eq({ "BufReadPre", "BufReadPost", "FileType" }, server.lua("return _G.events"), where)
end

local function a_new_ide_gives_the_events(busy, prompt)
  for _, event in ipairs({ "VimEnter", "UIEnter" }) do
    local ui = helpers.avi({ repo = app_repo(), config = events_config .. busy_during(event, busy) })
    opens_with_its_events(ui, event, prompt)
  end
end

function T.plugins_notice_the_first_file_after_a_message_of_several_lines() a_new_ide_gives_the_events(three_lines, true) end
function T.plugins_notice_the_first_file_after_a_wait() a_new_ide_gives_the_events("vim.wait(200)") end
function T.plugins_notice_the_first_file_after_a_sleep() a_new_ide_gives_the_events("vim.cmd('sleep 200m')") end

function T.plugins_notice_a_file_that_opens_in_a_running_ide_that_is_busy()
  for _, busy in ipairs({ three_lines, "vim.wait(200)", "vim.cmd('sleep 200m')" }) do
    local ui = helpers.avi({ repo = app_repo(), config = events_config })
    local server = to_ide(ui)
    to_avi(ui)
    server.lua(busy_during("UIEnter", busy))
    opens_with_its_events(ui, busy, busy == three_lines)
  end
end

function T.a_file_opens_in_an_ide_that_is_already_running()
  local ui = helpers.avi({ repo = app_repo() })
  local process = to_ide(ui).lua("return vim.fn.getpid()")
  to_avi(ui)
  find(ui, "three", "No matches")
  ui.keys("Tab")
  t.wait(function() return ui.screen():find("src/app.lua:3", 1, true) end, 3000, "not found\n" .. ui.screen())
  ui.keys("Enter")
  local server = ide_shown(ui)
  t.eq({ ui.repo .. "/src/app.lua", 3 }, place(server))
  t.eq(process, server.lua("return vim.fn.getpid()"), "the same IDE")
end

function T.a_file_found_in_a_workspace_opens_in_the_ide_of_that_workspace()
  local ui = helpers.avi({ repo = app_repo() })
  local one = workspace(ui)
  point_at(ui, one.id)
  find(ui, "app", " 1 file ")
  ui.keys("Enter")
  t.eq({ one.dir .. "/src/app.lua", 1 }, place(ide_shown(ui, one.dir)))
end

-- Unlike the key, which opens the main checkout's: the file is in the checkout
-- that was searched.
function T.a_file_found_in_a_linked_worktree_opens_in_the_ide_of_that_worktree()
  local linked = t.tmp() .. "/linked"
  local repo = app_repo()
  local result = vim.system({ "git", "-C", repo, "worktree", "add", "-q", "--detach", linked }, { text = true }):wait()
  t.eq(0, result.code, result.stderr)
  for _, directory in ipairs({ linked, linked .. "/src" }) do
    local ui = helpers.avi({ repo = directory })
    find(ui, "app", " 1 file ")
    ui.keys("Enter")
    local server = ide_shown(ui, linked)
    t.eq({ linked .. "/src/app.lua", 1 }, place(server))
    t.eq(linked, server.lua("return vim.uv.cwd()"))
    to_avi(ui)
  end
end

-- There is no switching from a popup, and Ctrl-F returns to the one it was opened over.
function T.a_file_found_from_the_changes_pane_opens_too()
  local ui = helpers.avi({ repo = app_repo() })
  local one = open_changes(ui)
  find(ui, "README", " 1 file ")
  ui.keys("Enter")
  t.eq({ one.dir .. "/README.md", 1 }, place(ide_shown(ui, one.dir)))
end

function T.the_configuration_opens_from_the_welcome_screen()
  local ui = helpers.avi()
  ui.keys("c")
  t.eq({ vim.env.AVI_CONFIG, 1 }, place(ide_shown(ui)))
  not_in_avi(ui, vim.env.AVI_CONFIG)
end

-- It belongs to no workspace, so it does not matter which one the cursor is on.
function T.the_configuration_opens_whatever_the_sidebar_cursor_is_on()
  local repo = app_repo()
  local ui = helpers.avi({ repo = repo .. "/src" })
  local said = listen(ui)
  for name, one in pairs({ failed = failed_workspace(ui), archived = archived_workspace(ui), ready = workspace(ui) }) do
    point_at(ui, one.id)
    ui.lua("vim.cmd.wincmd('l')")
    ui.keys("c")
    t.wait(function() return ui.on() == "ide" or said() ~= "" end, 5000, name .. ": nothing happened")
    t.eq("", said(), name)
    t.eq({ vim.env.AVI_CONFIG, 1 }, place(ide_shown(ui, repo)), name)
    to_avi(ui)
  end
end

function T.awkward_file_names_open_exactly()
  for _, name in ipairs({ "it's a #1 file%.txt", [["%" # $HOME `x` [a]* \n|.txt]] }) do
    local ui = helpers.avi({ repo = t.repo({ [name] = "one\ntwo\nthree\n" }) })
    local file = ui.repo .. "/" .. name
    local server = edit_from_avi(ui, file, 3)
    t.eq({ file, 3 }, place(server), "when it starts")
    t.eq("three", server.lua("return vim.fn.getline('.')"))
    server.lua("vim.cmd('edit README.md | bwipeout #')")
    to_avi(ui)
    edit_from_avi(ui, file, 3)
    t.eq({ file, 3 }, place(server), "when it was running")
    t.eq("three", server.lua("return vim.fn.getline('.')"))
  end
end

-- The IDE is uncovered, has its key and stops with its terminal.
local function works(ui, server)
  local process = server.lua("return vim.fn.getpid()")
  to_avi(ui)
  to_ide(ui)
  ui.close()
  t.wait(function() return vim.uv.kill(process, 0) ~= 0 end, 10000, "the IDE is still running")
end

-- The second line is no command either.
function T.a_file_with_a_line_break_in_its_name_opens()
  local name = "one\nlet g:ran = 1"
  local ui = helpers.avi({ repo = t.repo({ [name] = "one\ntwo\nthree\n" }), config = [[
    vim.g.mapleader = " "
    _G.early = vim.fn.argv()
  ]] })
  local file = ui.repo .. "/" .. name
  local server = edit_from_avi(ui, file, 2)
  opens_at(server, file, 2)
  t.eq({ file }, server.lua("return _G.early"))
  t.eq(vim.NIL, server.lua("return vim.g.ran"))
  works(ui, server)
end

-- No file can have this name, and every function of Neovim's refuses it.
function T.a_name_that_neovim_refuses_does_not_break_the_ide()
  local ui = helpers.avi({ repo = app_repo() })
  local server = edit_from_avi(ui, ui.repo .. "/a\0b", 1)
  t.wait(function() return ui.screen():find("E976", 1, true) and ui.screen():find("Press ENTER", 1, true) end, 3000,
    "it said nothing\n" .. ui.screen())
  ui.keys("Enter")
  works(ui, server)
end

function T.a_file_opens_in_a_window_for_files()
  local ui = helpers.avi({ repo = app_repo() })
  local file = ui.repo .. "/src/app.lua"
  local server = to_ide(ui)
  server.lua([[
    -- A window with nothing but its own buffer in it, which has the cursor.
    function _G.panel(fixed, float)
      local buffer = vim.api.nvim_create_buf(false, true)
      if fixed then vim.bo[buffer].buftype = "" end
      _G.window = vim.api.nvim_open_win(buffer, true,
        float and { relative = "editor", row = 1, col = 1, width = 20, height = 3 } or { split = "left", win = -1 })
      _G.buffer = buffer
      vim.wo[_G.window].winfixbuf = fixed
    end
    vim.cmd.edit("README.md")
    _G.editor = vim.api.nvim_get_current_win()
  ]])
  local function opens(where, panel)
    server.lua(panel)
    to_avi(ui)
    edit_from_avi(ui, file, 2)
    t.eq({ file, 2 }, place(server), where)
    t.eq("", server.lua("return vim.api.nvim_win_get_config(0).relative"), where)
    t.eq(false, server.lua("return vim.wo.winfixbuf"), where)
    t.eq(true, server.lua("return vim.api.nvim_win_get_buf(_G.window) == _G.buffer"), where .. ": the panel changed")
  end
  local function in_the_editor(where, panel)
    opens(where, panel)
    t.eq(true, server.lua("return vim.api.nvim_get_current_win() == _G.editor"), where)
    server.lua("vim.api.nvim_win_close(_G.window, true); vim.cmd.edit('README.md')")
  end
  in_the_editor("from a window fixed to its buffer", "_G.panel(true)")
  in_the_editor("from a sidebar", "_G.panel(false)")
  in_the_editor("from a floating window", "vim.cmd.edit('README.md'); _G.panel(false, true)")
  in_the_editor("from a floating window with a file", [[
    _G.panel(false, true)
    vim.cmd.edit("README.md")
    _G.buffer = vim.api.nvim_get_current_buf()
  ]])
  opens("from a file that cannot be hidden with its edits", [[
    vim.cmd.edit("notes.txt")
    vim.bo.bufhidden = "wipe"
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { "mine" })
    _G.window, _G.buffer = _G.editor, vim.api.nvim_get_current_buf()
  ]])
  t.eq({ "mine" }, server.lua("return vim.api.nvim_buf_get_lines(_G.buffer, 0, -1, false)"))
  opens("that file itself", "vim.api.nvim_set_current_win(_G.editor); vim.cmd('silent write! | edit src/app.lua')"
    .. " vim.bo.bufhidden = 'wipe'; vim.cmd('only | silent undojoin | normal! yyP')"
    .. " _G.window, _G.buffer = _G.editor, vim.api.nvim_get_current_buf()")
  t.eq(1, server.lua("return #vim.api.nvim_tabpage_list_wins(0)"))
  server.lua("vim.bo.bufhidden = ''; vim.cmd('silent undo')")
  opens("with only a file tree and a start screen", "_G.panel(false); vim.cmd.only(); _G.panel(false)")
  t.eq(3, server.lua("return #vim.api.nvim_tabpage_list_wins(0)"))
  opens("with only a fixed window and a floating one", "_G.panel(true); vim.cmd.only(); _G.panel(false, true)")
  t.eq(3, server.lua("return #vim.api.nvim_tabpage_list_wins(0)"))
  opens("with only two sidebars and a preview of the file", [[
    vim.o.switchbuf = "useopen"
    _G.panel(false)
    vim.cmd.only()
    _G.panel(false)
    vim.api.nvim_open_win(vim.fn.bufadd("src/app.lua"), true, { relative = "editor", row = 1, col = 1, width = 20, height = 3 })
  ]])
end

-- As a dashboard plugin leaves it: a buffer that is no file, in the only window.
function T.a_file_takes_the_place_of_a_start_screen()
  local ui = helpers.avi({ repo = app_repo() })
  local file = ui.repo .. "/src/app.lua"
  local server = to_ide(ui)
  -- Show a new buffer of this kind in a single window, and open the file.
  local function opens(kind, windows, more)
    server.lua([[
      vim.cmd("silent! only | enew")
      vim.bo.buftype, vim.bo.bufhidden = ..., "wipe"
      vim.api.nvim_buf_set_name(0, "special")
      vim.api.nvim_buf_set_lines(0, 0, -1, false, { "special" })
      _G.special = vim.api.nvim_get_current_buf()
    ]], kind)
    if more then server.lua(more) end
    to_avi(ui)
    edit_from_avi(ui, file, 2)
    t.eq({ file, 2 }, place(server), kind)
    t.eq(windows, server.lua("return #vim.api.nvim_tabpage_list_wins(0)"), kind .. ": windows")
  end
  opens("nofile", 1)
  opens("nofile", 2, "vim.cmd('vsplit | enew | setlocal buftype=nofile winfixbuf')") -- a file tree
  -- Edits that would be lost with their buffer.
  opens("acwrite", 2)
  t.eq({ "special" }, server.lua("return vim.api.nvim_buf_get_lines(_G.special, 0, -1, false)"))
end

-- The file opens all the same.
function T.an_error_while_the_file_opens_is_shown_in_the_ide()
  local ui = helpers.avi({ repo = app_repo() })
  local server = to_ide(ui)
  server.lua([[vim.api.nvim_create_autocmd("BufReadPost", { callback = function() error("broken plugin") end })]])
  local said = listen(server)
  to_avi(ui)
  edit_from_avi(ui, ui.repo .. "/src/app.lua", 2)
  t.eq({ ui.repo .. "/src/app.lua", 2 }, place(server))
  t.wait(function() return said():find("broken plugin", 1, true) end, 3000, "it said nothing")
end

-- The agent added lines while the IDE, which has the file open, was hidden.
function T.a_file_that_changed_opens_at_a_line_it_did_not_have()
  local ui = helpers.avi({ repo = app_repo() })
  local file = ui.repo .. "/src/app.lua"
  local server = edit_from_avi(ui, file, 1)
  to_avi(ui)
  server.lua("vim.o.autoread = false") -- as where Neovim cannot watch files
  t.write(file, "0\n0\n0\none\ntwo\nthree\n")
  vim.wait(300)
  server.lua("vim.o.autoread = true")
  edit_from_avi(ui, file, 5)
  t.eq({ file, 5 }, place(server))
  t.eq("two", server.lua("return vim.fn.getline('.')"))
end

-- Opening one can take longer than avi waits for an answer.
function T.a_file_that_opens_slowly_does_not_stop_the_switch()
  local ui = helpers.avi({ repo = app_repo() })
  local server = to_ide(ui)
  server.lua([[vim.api.nvim_create_autocmd("BufReadPost", { command = "sleep 2300m" })]])
  to_avi(ui)
  local said = listen(ui)
  edit_from_avi(ui, ui.repo .. "/src/app.lua", 2)
  opens_at(server, ui.repo .. "/src/app.lua", 2)
  t.eq("", said())
end

-- AVI_CONFIG can be relative, and the IDE runs in another directory.
function T.a_relative_path_is_avis_own()
  local ui = helpers.avi({ repo = app_repo() })
  ui.lua("vim.cmd.cd(...)", ui.repo .. "/src")
  t.eq({ ui.repo .. "/src/app.lua", 2 }, place(edit_from_avi(ui, "app.lua", 2)))
end

-- avi, and a file with what a crashed Neovim leaves behind.
local function with_swap_file()
  local swap = t.tmp()
  local ui = helpers.avi({ repo = app_repo(), config = "vim.g.mapleader = ' '\nvim.o.directory = '" .. swap .. "'" })
  local file = ui.repo .. "/src/app.lua"
  vim.system({ vim.v.progpath, "--headless", "-u", "NONE", "-i", "NONE", "--cmd", "set directory=" .. swap, file,
    "-c", "call setline(1, 'lost')", "-c", "preserve", "-c", "lua vim.uv.kill(vim.fn.getpid(), 'sigkill')" },
    { env = ide.env(), clear_env = true }):wait()
  t.ok(vim.uv.fs_stat(swap .. "/app.lua.swp"), "no swap file")
  return ui, file
end

local function asks_about_swap(ui, where)
  t.wait(function() return ui.screen():find("(E)dit anyway", 1, true) end, 3000, where .. ": no question\n" .. ui.screen())
end

-- The question about it must be readable.
function T.neovims_question_about_a_swap_file_can_be_answered()
  local ui, file = with_swap_file()
  local server = to_ide(ui)
  local function question(where, answer)
    to_avi(ui)
    edit_from_avi(ui, file, 2)
    asks_about_swap(ui, where)
    ui.keys(answer)
  end
  local function asks(where)
    question(where, "e")
    opens_at(server, file, 2)
    t.eq("n", server.lua("return vim.api.nvim_get_mode().mode"), where)
    clean(ui)
  end
  asks("in the window that is there")
  server.lua("vim.cmd('%bwipeout | setlocal buftype=nofile | vnew | setlocal buftype=nofile')")
  asks("in a split")
  t.eq(3, server.lua("return #vim.api.nvim_tabpage_list_wins(0)"))
  -- When the file is not to be opened, nothing is left of the split.
  for _, answer in ipairs({ "a", "q" }) do
    server.lua("vim.cmd('%bwipeout! | setlocal buftype=nofile | vnew | setlocal buftype=nofile | wincmd p')")
    local function windows()
      return server.lua([[
        local unnamed = vim.tbl_filter(function(buffer) return vim.api.nvim_buf_get_name(buffer) == "" end, vim.api.nvim_list_bufs())
        return { vim.api.nvim_tabpage_list_wins(0), vim.api.nvim_get_current_win(), #unnamed }
      ]])
    end
    local before = windows()
    question("answer " .. answer, answer)
    t.wait(function() return server.lua("return vim.api.nvim_get_mode().mode") == "n" end, 3000,
      answer .. ": it still waits\n" .. ui.screen())
    vim.wait(100)
    t.eq(before, windows(), answer)
  end
  to_avi(ui)
end

-- Neovim ends when the question about a file it was started with is answered with
-- Abort, and runs no autocommand that could return the screen.
function T.a_new_ide_survives_every_answer_about_a_swap_file()
  for _, answer in ipairs({ "a", "q", "e" }) do
    local ui, file = with_swap_file()
    ui.lua("local file, directory = ...; vim.schedule(function() require('avi').edit(file, 2, directory) end)", file, ui.repo)
    asks_about_swap(ui, answer)
    ui.keys(answer)
    local server = ide_shown(ui)
    t.wait(function() return server.lua("return vim.api.nvim_get_mode().mode") == "n" end, 3000, answer .. ": it still waits")
    if answer == "e" then opens_at(server, file, 2) end
    t.ok(not vim.wait(1000, function() return ui.on() ~= "ide" end), answer .. ": it stays on the IDE")
    to_avi(ui)
  end
end

-- :restart restores the files that were open, not the one avi asked for long ago.
function T.a_restarted_ide_does_not_open_its_first_file_again()
  local ui = helpers.avi({ repo = app_repo() })
  local server = edit_from_avi(ui, ui.repo .. "/src/app.lua", 2)
  local before = server.lua("return vim.fn.getpid()")
  server.lua("vim.cmd('edit README.md | bwipeout #')")
  ui.keys(":restart", "Enter")
  t.wait(function() return vim.uv.kill(before, 0) ~= 0 end, 6000, "the old IDE is still running")
  t.wait(function() return ui.on() == "ide" end, 5000, "the new IDE is not on screen")
  server = ide_shown(ui)
  vim.wait(500)
  t.eq(-1, server.lua("return vim.fn.bufnr('app.lua')"))
  t.eq(ui.repo .. "/README.md", server.lua("return vim.api.nvim_buf_get_name(0)"))
end

-- Leaving -------------------------------------------------------------------------

local function ended(pid) return vim.uv.kill(pid, 0) ~= 0 end

local function pid(server) return server.lua("return vim.fn.getpid()") end

-- Neovims notice every 2 s whether their terminal is still there.
local function ends(process, name, timeout)
  t.wait(function() return ended(process) end, timeout or 6000, name .. " is still running")
end

function T.quitting_the_ide_returns_to_avi()
  local ui = helpers.avi()
  local server = to_ide(ui)
  local first = pid(server)
  edit(server)
  ui.keys(":qa!", "Enter")
  t.wait(function() return ui.on() == "avi" end, 5000, "avi never took the screen back")
  t.wait(function() return not ui.lua("return require('avi.ui.dither').covered()") end, 3000, "avi stayed covered")
  clean(ui)
  t.match("Sessions", ui.screen())
  t.eq(false, ui.lua("return require('avi')._hidden()"))
  ends(first, "the IDE")
  t.ok(not ide.running(ide.address(ui.repo)))
  t.ok(pid(to_ide(ui)) ~= first, "a later switch starts a new one")
end

-- Neovim exits without sending what still waits for a slow terminal, and so could
-- end before the terminal's client knows where to go.
function T.quitting_with_much_still_to_draw_returns_to_avi()
  local ui = helpers.avi()
  local server = to_ide(ui)
  local editor = pid(server)
  ui.stalled(function()
    server.lua([[
      vim.api.nvim_buf_set_lines(0, 0, -1, false, vim.fn["repeat"]({ ("0123456789"):rep(12) }, 40))
      vim.schedule(function()
        for _ = 1, 10 do vim.cmd("redraw!") end
        vim.cmd("qa!")
      end)
    ]])
    vim.wait(500)
  end)
  t.wait(function() return ui.on() == "avi" end, 10000, "avi never took the screen back")
  ends(editor, "the IDE")
end

-- The other screen has nowhere to go, and closes only when the IDE has ended.
function T.quitting_does_not_wait_for_a_second_screen()
  local ui = helpers.avi()
  local server = to_ide(ui)
  helpers.attach(ide.address(ui.repo))
  t.wait(function() return server.lua("return #vim.api.nvim_list_uis()") == 2 end, 3000, "no second screen")
  local file = t.tmp() .. "/took"
  server.lua([[
    local file, started = ..., nil
    vim.api.nvim_create_autocmd("QuitPre", { callback = function() started = vim.uv.hrtime() end })
    vim.api.nvim_create_autocmd("VimLeave", { callback = function()
      vim.fn.writefile({ tostring((vim.uv.hrtime() - started) / 1e6) }, file)
    end })
  ]], file)
  ui.keys(":qa!", "Enter")
  t.wait(function() return ui.on() == "avi" end, 5000, "avi never took the screen back")
  local took = tonumber(t.wait(function() return t.read(file) end, 5000, "the IDE is still running"))
  t.ok(took < 1500, "it took " .. took .. " ms")
end

function T.quitting_that_neovim_refuses_stays_on_the_ide()
  local ui = helpers.avi()
  local server = to_ide(ui)
  edit(server)
  ui.keys(":qa", "Enter")
  t.wait(function() return ui.screen():find("E%d+: No write since last change") end, 3000, "no error\n" .. ui.screen())
  t.ok(not vim.wait(1000, function() return ui.on() ~= "ide" end), "it stays on the IDE")
  ui.keys("Enter")
  t.eq({ true, "changed" }, server.lua("return { vim.bo.modified, vim.fn.getline(1) }"))
  t.eq("hello\n", t.read(ui.repo .. "/README.md"))
end

function T.quitting_asks_first_when_the_configuration_says_so()
  local ui = helpers.avi({ config = "vim.g.mapleader = ' '\nvim.o.confirm = true" })
  local server = to_ide(ui)
  local process = pid(server)
  edit(server)
  local function quit()
    ui.keys(":qa", "Enter")
    t.wait(function() return ui.screen():find("Save changes to", 1, true) end, 3000, "no question\n" .. ui.screen())
  end
  quit()
  t.ok(not vim.wait(1000, function() return ui.on() ~= "ide" end), "it stays on the IDE")
  t.eq("hello\n", t.read(ui.repo .. "/README.md"))
  ui.keys("c")
  t.wait(function() return server.lua("return vim.api.nvim_get_mode().mode") == "n" end, 3000, "it still asks")
  t.eq("ide", ui.on())
  t.eq({ true, "changed" }, server.lua("return { vim.bo.modified, vim.fn.getline(1) }"))
  quit()
  ui.keys("n")
  t.wait(function() return ui.on() == "avi" end, 5000, "avi never took the screen back")
  ends(process, "the IDE")
  t.eq("hello\n", t.read(ui.repo .. "/README.md"))
end

-- :restart quits too, but it takes the screen to the new Neovim itself.
function T.restarting_the_ide_stays_on_it()
  local ui = helpers.avi()
  local before = pid(to_ide(ui))
  ui.keys(":restart", "Enter")
  ends(before, "the old IDE")
  t.wait(function() return ui.on() == "ide" end, 5000, "the new IDE is not on screen")
  t.ok(not vim.wait(1000, function() return ui.on() ~= "ide" end), "it stays there")
  t.eq(1, #helpers.pids(ide.address(ui.repo)))
  t.wait(function() return not ui.ide(ui.repo).lua("return AviIde.dither.covered()") end, 3000, "it stayed covered")
  to_avi(ui)
end

-- Neovim restarts with the arguments it was first started with.
function T.a_restarted_ide_returns_to_the_avi_that_showed_it_last()
  local first = helpers.avi()
  local server = to_ide(first)
  local before = pid(server)
  local avi = pid(first)
  edit(server)
  first.close()
  ends(avi, "avi")
  local ui = helpers.avi({ repo = first.repo })
  to_ide(ui)
  server.lua("vim.cmd('silent write')")
  ui.keys(":restart", "Enter")
  ends(before, "the old IDE")
  t.wait(function() return ui.on() == "ide" end, 5000, "the new IDE is not on screen")
  server = ui.ide(ui.repo)
  local state = server.lua("return AviIde.state")
  t.eq({ ui.lua("return vim.v.servername"), ui.lua("return vim.uv.os_getppid()") }, { state.ui, state.tui })
  ui.keys(":qa", "Enter")
  t.wait(function() return ui.on() == "avi" end, 5000, "avi never took the screen back")
end

function T.closing_the_terminal_on_the_ide_stops_everything_clean()
  local ui = helpers.avi()
  local avi, editor = pid(ui), pid(to_ide(ui))
  ui.close()
  ends(avi, "avi")
  ends(editor, "the IDE")
end

function T.closing_the_terminal_stops_an_ide_with_only_a_plugins_unlisted_buffer()
  local ui = helpers.avi()
  local server = to_ide(ui)
  local editor = pid(server)
  server.lua(preview)
  ui.close()
  ends(editor, "the IDE")
end

function T.closing_the_terminal_keeps_an_ide_with_unsaved_files()
  local ui = helpers.avi()
  local server = to_ide(ui)
  local avi, editor = pid(ui), pid(server)
  edit(server)
  ui.close()
  ends(avi, "avi")
  t.ok(not vim.wait(3000, function() return ended(editor) end), "the IDE ended")
  local again = helpers.avi({ repo = ui.repo })
  t.eq(editor, pid(to_ide(again)))
  t.eq({ true, "changed" }, server.lua("return { vim.bo.modified, vim.fn.getline(1) }"))
  -- From then on it belongs to the new terminal.
  server.lua("vim.cmd('silent write')")
  t.ok(not vim.wait(3000, function() return ended(editor) end), "the IDE ended under its new terminal")
  -- It stops by itself, also when avi has crashed and cannot stop it.
  vim.uv.kill(pid(again), "sigkill")
  again.close()
  ends(editor, "the IDE")
end

-- Ending Insert mode for the next arrival can itself save the last edit.
function T.closing_the_terminal_stops_an_ide_that_saves_its_edits_afterwards()
  local ui = helpers.avi({ config = [[
    vim.g.mapleader = " "
    vim.api.nvim_create_autocmd("InsertLeave", { command = "silent! write" })
  ]] })
  local server = to_ide(ui)
  local editor = pid(server)
  server.lua("vim.cmd.edit('README.md')")
  ui.keys("i", "typed ")
  t.wait(function() return server.lua("return vim.fn.getline(1)") == "typed hello" end, 3000, "nothing was typed")
  t.eq("hello\n", t.read(ui.repo .. "/README.md"))
  ui.close()
  ends(editor, "the IDE", 8000)
  t.eq("typed hello\n", t.read(ui.repo .. "/README.md"))
end

function T.closing_the_terminal_presses_escape_only_once()
  local ui = helpers.avi()
  local server = to_ide(ui)
  edit(server)
  server.lua([[
    _G.escapes = 0
    vim.on_key(function(key) if key == "\27" then _G.escapes = _G.escapes + 1 end end)
  ]])
  ui.close()
  vim.wait(7000) -- three times what the IDE watches at
  t.eq(1, server.lua("return _G.escapes"))
end

function T.closing_the_terminal_on_avi_after_a_round_trip_stops_avi()
  local ui = helpers.avi()
  local avi, editor = pid(ui), pid(to_ide(ui))
  to_avi(ui)
  ui.close()
  ends(avi, "avi")
  ends(editor, "the IDE")
end

-- The attempt already made this Neovim one that survives its terminal.
function T.closing_the_terminal_after_a_failed_switch_stops_avi()
  local ui = helpers.avi()
  local said = listen(ui)
  local nobody = t.tmp() .. "/nobody.sock"
  ui.lua("local address = ...; require('avi.ide').start = function() return address end", nobody)
  refused(ui, said, "Cannot connect")
  local avi = pid(ui)
  ui.close()
  ends(avi, "avi")
end

function T.closing_the_terminal_after_an_error_during_a_switch_stops_avi()
  local ui = helpers.avi()
  local said = listen(ui)
  ui.lua("require('avi.ide').start = function() error('broken') end")
  refused(ui, said, "broken")
  local avi = pid(ui)
  ui.close()
  ends(avi, "avi")
end

function T.closing_the_terminal_leaves_an_ide_on_another_screen_alone()
  local first = helpers.avi()
  local server = to_ide(first)
  to_avi(first)
  local second = helpers.avi({ repo = first.repo })
  to_ide(second)
  local avi, editor = pid(first), pid(server)
  first.close()
  ends(avi, "avi")
  t.ok(not vim.wait(3000, function() return ended(editor) end), "the IDE ended")
  t.eq("ide", second.on())
  to_avi(second)
end

-- Hidden, but the other avi returns to it.
function T.closing_the_terminal_leaves_an_ide_another_avi_has_taken_over_alone()
  local first = helpers.avi()
  local editor = pid(to_ide(first))
  to_avi(first)
  local second = helpers.avi({ repo = first.repo })
  to_ide(second)
  to_avi(second)
  local avi = pid(first)
  first.close()
  ends(avi, "avi")
  t.ok(not vim.wait(3000, function() return ended(editor) end), "the IDE ended")
  t.eq(editor, pid(to_ide(second)))
end

-- Another terminal can show the IDE, and the user type in it, at any moment.
function T.an_edit_made_while_avi_stops_its_ides_is_kept()
  local ui = helpers.avi()
  local server = to_ide(ui)
  server.lua([[
    vim.cmd.edit("README.md")
    function _G.work() vim.api.nvim_buf_set_lines(0, 0, -1, false, { "changed" }); return 1 end
  ]])
  to_avi(ui)
  local avi, editor = pid(ui), pid(server)
  -- Right after avi's first question.
  ui.lua([[
    local ide = require("avi.ide")
    local call = ide.call
    ide.call = function(address, ...)
      local reply = call(address, ...)
      ide.call = call
      call(address, "v:lua.work()")
      return reply
    end
  ]])
  -- Its own timer must not come first.
  server.lua("vim.uv.kill = function() return 0 end")
  ui.close()
  ends(avi, "avi")
  t.ok(not vim.wait(3000, function() return ended(editor) end), "the IDE ended")
  t.eq({ true, "changed" }, server.lua("return { vim.bo.modified, vim.fn.getline(1) }"))
end

function T.closing_the_terminal_runs_no_mapping()
  local ui = helpers.avi({ config = "vim.g.mapleader = ' '\nvim.keymap.set('n', '<Esc>', '<Cmd>write<CR>')" })
  local server = to_ide(ui)
  edit(server)
  local avi = pid(ui)
  ui.close()
  ends(avi, "avi")
  vim.wait(3000)
  t.eq("hello\n", t.read(ui.repo .. "/README.md"))
  t.eq(true, server.lua("return vim.bo.modified"))
end

function T.a_terminal_that_attaches_later_is_watched_too()
  local ui = helpers.avi({ headless = true })
  t.wait(function() return ui.on() == "avi" end, 5000, "no terminal attached")
  local terminal = ui.lua("return vim.api.nvim_get_chan_info(vim.api.nvim_list_uis()[1].chan).client.attributes.pid")
  local server = to_ide(ui)
  t.eq(terminal, server.lua("return AviIde.state.tui"))
  to_avi(ui)
end

-- A Neovim that waits at "-- More --" runs nothing it has scheduled.
local function closed_at_more(ui, server)
  server.lua("local message = ...; vim.schedule(function() vim.api.nvim_echo({ { message } }, true, {}) end)",
    ("line\n"):rep(150) .. "the end")
  t.wait(function() return ui.screen():find("-- More --", 1, true) end, 3000, "no prompt\n" .. ui.screen())
  ui.close()
end

function T.closing_the_terminal_at_a_more_prompt_stops_a_clean_ide()
  local ui = helpers.avi()
  local server = to_ide(ui)
  local avi, editor = pid(ui), pid(server)
  closed_at_more(ui, server)
  ends(avi, "avi", 10000)
  ends(editor, "the IDE", 10000)
end

function T.closing_the_terminal_at_a_more_prompt_keeps_unsaved_files_in_reach()
  local ui = helpers.avi()
  local server = to_ide(ui)
  local editor = pid(server)
  edit(server)
  closed_at_more(ui, server)
  t.ok(not vim.wait(5000, function() return ended(editor) end), "the IDE ended")
  local again = helpers.avi({ repo = ui.repo })
  t.eq(editor, pid(to_ide(again)))
  clean(again)
  t.eq({ true, "changed" }, server.lua("return { vim.bo.modified, vim.fn.getline(1) }"))
  to_avi(again)
end

function T.closing_the_terminal_at_a_more_prompt_stops_avi()
  local ui = helpers.avi()
  to_ide(ui)
  to_avi(ui)
  local avi = pid(ui)
  closed_at_more(ui, ui)
  ends(avi, "avi", 10000)
end

-- Neovim itself cancels its question on :qa when the screen goes, but not one a plugin asks.
function T.closing_the_terminal_at_the_question_about_saving_keeps_unsaved_files_in_reach()
  local ui = helpers.avi({ config = [[
    vim.g.mapleader = " "
    vim.o.confirm = true
    vim.keymap.set("n", "Q", function() vim.fn.confirm("Save changes to it?", "&Yes\n&No", 2) end)
  ]] })
  local server = to_ide(ui)
  local editor = pid(server)
  edit(server)
  for _, keys in ipairs({ { ":qa", "Enter" }, { "Q" } }) do
    ui.keys(unpack(keys))
    t.wait(function() return ui.screen():find("Save changes to", 1, true) end, 3000, "no question\n" .. ui.screen())
    ui.close()
    t.ok(not vim.wait(5000, function() return ended(editor) end), "the IDE ended")
    t.eq("hello\n", t.read(ui.repo .. "/README.md"))
    ui = helpers.avi({ repo = ui.repo })
    t.eq(editor, pid(to_ide(ui)))
    clean(ui)
    t.eq({ "n", true, "changed" },
      server.lua("return { vim.api.nvim_get_mode().mode, vim.bo.modified, vim.fn.getline(1) }"))
  end
  to_avi(ui)
end

function T.closing_the_terminal_while_an_ide_starts_leaves_no_ide()
  local ui = helpers.avi()
  ui.lua([[
    local ide = require("avi.ide")
    local start = ide.start
    ide.start = function(...)
      local address, err, running = start(...)
      _G.starting = true
      vim.wait(4000)
      return address, err, running
    end
  ]])
  ui.keys("Space", ";")
  t.wait(function() return ui.lua("return _G.starting") == true end)
  local avi, editor = pid(ui), t.ok(helpers.pids(ide.address(ui.repo))[1])
  ui.close()
  ends(avi, "avi", 12000)
  ends(editor, "the IDE")
end

-- mini.ai and others read a key inside an expression mapping, where Neovim
-- refuses both to quit and to change windows.
local function closed_in_a_mapping(change)
  local ui = helpers.avi({ config = [[
    vim.g.mapleader = " "
    vim.keymap.set("n", "Q", function() _G.reading = true; return vim.fn.getcharstr() end, { expr = true })
  ]] })
  local server = to_ide(ui)
  if change then edit(server) end
  ui.keys("Q")
  t.wait(function() return server.lua("return _G.reading") == true end, 3000)
  ui.close()
  return ui, server, pid(server)
end

function T.closing_the_terminal_in_a_waiting_mapping_stops_a_clean_ide()
  local _, _, editor = closed_in_a_mapping(false)
  ends(editor, "the IDE", 10000)
end

function T.closing_the_terminal_in_a_waiting_mapping_keeps_unsaved_files_in_reach()
  local ui, server, editor = closed_in_a_mapping(true)
  t.ok(not vim.wait(5000, function() return ended(editor) end), "the IDE ended")
  local again = helpers.avi({ repo = ui.repo })
  t.eq(editor, pid(to_ide(again)))
  t.eq({ true, "changed" }, server.lua("return { vim.bo.modified, vim.fn.getline(1) }"))
  to_avi(again)
end

-- The IDE runs by then, but no screen has shown it, so it cannot watch by itself.
function T.closing_the_terminal_during_the_first_switch_leaves_no_ide()
  local ui = helpers.avi()
  ui.lua([[require("avi.ui.dither").cover = function(done) _G.covering = true; vim.defer_fn(done, 1000) end]])
  ui.keys("Space", ";")
  t.wait(function() return ui.lua("return _G.covering") == true end)
  local avi, editor = pid(ui), t.ok(helpers.pids(ide.address(ui.repo))[1])
  ui.close()
  ends(avi, "avi")
  ends(editor, "the IDE")
end

-- On a busy machine it can miss avi's first question, and nobody would stop it later.
function T.an_ide_no_screen_ever_showed_is_stopped_although_it_answers_late()
  local ui = helpers.avi()
  ui.lua([[
    require("avi.ui.dither").cover = function(done)
      local ide = require("avi.ide")
      local call = ide.call
      ide.call = function() ide.call = call end
      _G.covering = true
      vim.defer_fn(done, 1000)
    end
  ]])
  ui.keys("Space", ";")
  t.wait(function() return ui.lua("return _G.covering") == true end)
  local avi, editor = pid(ui), t.ok(helpers.pids(ide.address(ui.repo))[1])
  ui.close()
  ends(avi, "avi", 10000)
  ends(editor, "the IDE")
end

-- avi tries again while one of its IDEs does not answer. By then another avi can have
-- started one where it has stopped its own.
function T.an_ide_that_replaces_a_stopped_one_is_left_alone()
  helpers.isolate()
  local ui = helpers.avi()
  local server = to_ide(ui)
  local first = pid(server)
  server.lua("vim.uv.kill = function() return 0 end") -- avi is to stop it, not its own timer
  to_avi(ui)
  local one = workspace(ui)
  point_at(ui, one.id)
  local silent = pid(to_ide(ui, one.dir))
  to_avi(ui)
  local avi = pid(ui)
  t.defer(function() vim.uv.kill(silent, "sigcont") end)
  vim.uv.kill(silent, "sigstop")
  ui.close()
  ends(first, "the first IDE", 10000)
  local replacement = helpers.pids(helpers.start(ui.repo))[1]
  t.ok(not ended(avi), "avi did not try again")
  ends(avi, "avi", 30000)
  t.ok(not vim.wait(1000, function() return ended(replacement) end), "the new IDE ended")
end

-- Another terminal shows it right after avi has asked whether any ever did.
function T.an_ide_that_another_screen_takes_during_a_switch_is_not_stopped()
  helpers.isolate()
  local ui = helpers.avi()
  local said = listen(ui)
  local address = helpers.start(ui.repo, { ui = "/nonexistent", tui = vim.fn.getpid(), animations = false })
  local editor = helpers.pids(address)[1]
  ui.lua([[
    local ide = require("avi.ide")
    local call = ide.call
    ide.call = function(...)
      ide.call = call
      local reply = call(...)
      _G.asked = true
      vim.wait(10000, function() return _G.go end)
      return reply
    end
  ]])
  ui.keys("Space", ";")
  t.wait(function() return ui.lua("return _G.asked") == true end)
  helpers.attach(address)
  ui.lua("_G.go = true")
  stays(ui, said, "is on another screen.")
  t.ok(not ended(editor), "the IDE ended")
end

-- :restart! gives avi another parent process, on the same terminal.
function T.a_restarted_avi_still_knows_its_terminal()
  local ui = helpers.avi()
  local address, before = ui.lua("return vim.v.servername"), pid(ui)
  ui.keys(":restart!", "Enter")
  ends(before, "the old avi")
  t.wait(function() return ui.on() == "avi" end, 5000, "avi did not start again")
  local again = helpers.server(address)
  t.wait(function() return again.lua("return vim.v.vim_did_enter") == 1 end)
  local avi, editor = pid(again), pid(to_ide(ui))
  t.ok(not vim.wait(5000, function() return ended(avi) or ended(editor) end), "one of them ended")
  ui.close()
  ends(avi, "avi")
  ends(editor, "the IDE")
end

-- Unsaved files ---------------------------------------------------------------------

function T.the_diff_of_an_unsaved_file_is_against_the_disk()
  local unsaved = require("avi.ui.unsaved")
  local parse = require("avi.ui.sidebyside").parse
  local path = t.tmp() .. "/a.txt"
  local function diff(disk, lines)
    t.write(path, disk)
    return unsaved.diff({ path = path, name = "a.txt", lines = lines })
  end
  local changed = diff("one\ntwo\n", { "one", "2", "three" })
  t.eq({ "diff --git a/a.txt b/a.txt", "@@ -1,2 +1,3 @@", " one", "-two", "+2", "+three" }, changed)
  local parsed = parse(changed)
  t.eq({ 1, "a.txt", 2, 1 }, { #parsed, parsed[1].path, parsed[1].added, parsed[1].deleted })

  -- Without a file on disk everything is new. A plugin's buffer has its own address.
  for _, nowhere in ipairs({ "", path .. ".new", "plugin://it", vim.fs.dirname(path) }) do
    local new = unsaved.diff({ path = nowhere, name = "it", lines = { "a" } })
    t.eq({ "diff --git a/it b/it", "@@ -0,0 +1 @@", "+a" }, new, nowhere)
    t.eq(1, #parse(new)[1].hunks)
  end

  -- How lines end is not an edit.
  local function edits(...) return vim.list_slice(diff(...), 3) end
  t.eq({ " one", "-two", "+2" }, edits("one\r\ntwo\r\n", { "one", "2" }), "DOS lines")
  t.eq({ " one", "+two" }, edits("one", { "one", "two" }), "no newline at the end")
  t.eq({ "-one" }, edits("one\n", { "" }), "emptied")
  t.eq({}, edits("one\n", { "one" }), "the same text")
  t.eq({ " one", "+a\0b" }, edits("one\n", { "one", "a\nb" }), "Neovim keeps a NUL as a newline")
end

-- The text of the pane's two halves, left and right, or false when it is closed.
local function pane(ui)
  return ui.lua([[
    local windows = vim.tbl_filter(function(window)
      return vim.api.nvim_win_get_config(window).relative ~= ""
    end, vim.api.nvim_list_wins())
    table.sort(windows, function(a, b) return vim.fn.win_screenpos(a)[2] < vim.fn.win_screenpos(b)[2] end)
    return #windows == 2 and vim.tbl_map(function(window)
      return table.concat(vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(window), 0, -1, false), "\n")
    end, windows)
  ]])
end

local function on_screen(ui, ...)
  for _, text in ipairs({ ... }) do
    local there = vim.wait(6000, function() return ui.screen():find(text, 1, true) ~= nil end, 50)
    t.ok(there, "not on screen: " .. text .. "\n" .. ui.screen())
  end
end

-- Change a file of an IDE to a line of text, from outside.
local function change(server, file, text)
  server.lua([[
    local file, text = ...
    if vim.fn.bufnr() ~= vim.fn.bufnr(file) then vim.cmd("hide edit " .. file) end
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { text })
  ]], file, text)
end

-- avi in front, its IDE hidden with README.md changed to "edited".
local function with_unsaved(options)
  local ui = helpers.avi(options)
  local server = to_ide(ui)
  change(server, "README.md", "edited")
  to_avi(ui)
  return ui, server, pid(ui), pid(server)
end

local function press_quit(ui) ui.keys("C-]", "q") end

local function still_unsaved(server)
  t.eq({ true, "edited" }, server.lua([[
    local buffer = vim.fn.bufnr("README.md")
    return { vim.bo[buffer].modified, vim.api.nvim_buf_get_lines(buffer, 0, 1, false)[1] }
  ]]))
end

function T.quitting_with_nothing_unsaved_stops_the_ides_and_quits()
  local ui = helpers.avi()
  local server = to_ide(ui)
  to_avi(ui)
  local avi, editor = pid(ui), pid(server)
  -- Its own timer would stop it as well, once avi is gone.
  server.lua("vim.uv.kill = function() return 0 end")
  press_quit(ui)
  ends(avi, "avi")
  ends(editor, "the IDE")
end

function T.quitting_shows_what_is_unsaved_and_cancel_changes_nothing()
  local ui, server, avi, editor = with_unsaved()
  for _, key in ipairs({ "q", "Escape" }) do
    press_quit(ui)
    on_screen(ui, "Quit avi", vim.fs.basename(ui.repo), "README.md", "- hello", "+ edited",
      " s save all · x quit without saving · q cancel ")
    ui.keys(key)
    t.wait(function() return not pane(ui) end, 3000, "the pane is still open")
    t.eq(true, ui.lua("return vim.api.nvim_get_current_win() == require('avi.ui.sidebar').window"))
  end
  t.ok(not vim.wait(1000, function() return ended(avi) or ended(editor) end), "one of them ended")
  still_unsaved(server)
  t.eq("hello\n", t.read(ui.repo .. "/README.md"))

  press_quit(ui)
  on_screen(ui, " s save all")
  ui.resize(80, 24)
  on_screen(ui, "╰s save all · x quit without saving · q cancel")
end

function T.save_all_writes_the_files_and_quits()
  local ui, _, avi, editor = with_unsaved()
  press_quit(ui)
  on_screen(ui, "+ edited")
  ui.keys("s")
  ends(avi, "avi")
  ends(editor, "the IDE")
  t.eq("edited\n", t.read(ui.repo .. "/README.md"))
end

function T.quit_without_saving_leaves_the_disk_alone()
  local ui, _, avi, editor = with_unsaved()
  press_quit(ui)
  on_screen(ui, "+ edited")
  ui.keys("x")
  ends(avi, "avi")
  ends(editor, "the IDE")
  t.eq("hello\n", t.read(ui.repo .. "/README.md"))
end

function T.save_all_keeps_the_pane_for_what_cannot_be_saved()
  local ui, server, avi, editor = with_unsaved()
  server.lua([[
    vim.cmd("hide enew")
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { "scratch" })
    vim.cmd("hide edit gone/file.txt")
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { "lost" })
  ]])
  press_quit(ui)
  on_screen(ui, "README.md", "[No Name]", "gone/file.txt")
  ui.keys("s")
  on_screen(ui, "These could not be saved.")
  t.eq("edited\n", t.read(ui.repo .. "/README.md"))
  local tree = pane(ui)[1]
  t.ok(tree:find("[No Name]", 1, true), tree)
  t.ok(tree:find("gone/file.txt", 1, true), tree)
  t.ok(not tree:find("README.md", 1, true), tree)
  t.ok(not vim.wait(1000, function() return ended(avi) or ended(editor) end), "one of them ended")
end

-- Every file of every IDE can be looked at, with the keys of the Changes pane.
function T.the_pane_shows_the_files_of_all_ides()
  local ui, server = with_unsaved()
  server.lua("vim.fn.writefile(vim.split(('x'):rep(99, '\\n'), '\\n'), 'long.txt')")
  change(server, "long.txt", "short")
  local one = workspace(ui)
  point_at(ui, one.id)
  change(to_ide(ui, one.dir), "README.md", "elsewhere")
  to_avi(ui)
  press_quit(ui)
  on_screen(ui, vim.fs.basename(ui.repo), vim.fs.basename(one.dir), "README.md", "long.txt")
  local seen = {}
  for _ = 1, 3 do
    for _, text in ipairs({ "edited", "elsewhere", "short" }) do
      if pane(ui)[2]:find(text, 1, true) then seen[text] = true end
    end
    ui.keys("j")
    vim.wait(200)
  end
  t.eq({ edited = true, elsewhere = true, short = true }, seen)

  local function top() return ui.lua("return vim.api.nvim_win_call(_G.diff, function() return vim.fn.line('w0') end)") end
  ui.lua("_G.tree = vim.api.nvim_get_current_win()")
  ui.keys("Tab")
  t.wait(function() return ui.lua("return vim.api.nvim_get_current_win() ~= _G.tree") end, 3000, "Tab did nothing")
  ui.lua("_G.diff = vim.api.nvim_get_current_win()")
  ui.keys("Tab")
  t.wait(function() return ui.lua("return vim.api.nvim_get_current_win() == _G.tree") end, 3000, "Tab did not return")
  for _ = 1, 3 do
    if pane(ui)[2]:find("short", 1, true) then break end
    ui.keys("k")
    vim.wait(200)
  end
  ui.keys("C-d")
  t.wait(function() return top() > 1 end, 3000, "Ctrl-D did not scroll the diff")
  ui.keys("C-u")
  t.wait(function() return top() == 1 end, 3000, "Ctrl-U did not scroll the diff")

  -- As the Changes pane, it goes away when another pane of avi is used.
  ui.lua("vim.api.nvim_set_current_win(require('avi.ui.sidebar').window)")
  t.wait(function() return not pane(ui) end, 3000, "the pane is still open")
end

-- The pane can stay open for long, and another avi can show the same IDE.
function T.edits_made_after_the_pane_opened_are_shown_before_they_are_dropped()
  local ui, server, avi, editor = with_unsaved()
  press_quit(ui)
  on_screen(ui, "+ edited")
  change(server, "README.md", "edited again")
  ui.keys("x")
  on_screen(ui, "These changed meanwhile.", "+ edited again")
  t.ok(not ended(avi) and not ended(editor), "one of them ended")
  ui.keys("x")
  ends(avi, "avi")
  ends(editor, "the IDE")
end

-- Agents keep working while the pane is open.
function T.a_file_that_changed_on_disk_is_shown_again_before_it_is_written_over()
  local ui, _, avi = with_unsaved()
  press_quit(ui)
  on_screen(ui, "- hello")
  t.write(ui.repo .. "/README.md", "agent was here\n")
  ui.keys("s")
  on_screen(ui, "These changed meanwhile.", "- agent was here")
  t.eq("agent was here\n", t.read(ui.repo .. "/README.md"))
  ui.keys("s")
  ends(avi, "avi")
  t.eq("edited\n", t.read(ui.repo .. "/README.md"))
end

-- What is unsaved in it is not known, so no choice may touch it.
function T.an_ide_that_does_not_answer_is_listed_and_left_running()
  local ui, server, avi, editor = with_unsaved()
  t.defer(function() vim.uv.kill(editor, "sigcont") end)
  vim.uv.kill(editor, "sigstop")
  press_quit(ui)
  on_screen(ui, vim.fs.basename(ui.repo), "not answering", "Files may be unsaved in this IDE. It is left running.")
  ui.keys("s")
  on_screen(ui, "These could not be saved.", "not answering")
  t.ok(not ended(avi), "avi quit although something may be unsaved")
  ui.keys("x")
  ends(avi, "avi", 10000)
  -- It must not find out by itself, for this test, that its terminal is gone.
  vim.uv.kill(editor, "sigcont")
  t.ok(not vim.wait(3000, function() return ended(editor) end), "the IDE ended")
  still_unsaved(server)
end

-- It keeps the text of each diff it draws.
function T.a_closed_pane_leaves_no_diff_behind()
  local unsaved, unified = require("avi.ui.unsaved"), require("avi.ui.unified")
  local before = vim.tbl_count(unified._gutters)
  for _, close in ipairs({ unsaved.close, function()
    vim.api.nvim_feedkeys("\t", "xm", false)
    vim.cmd.close()
  end }) do
    unsaved.open({ title = "Quit avi", groups = { { name = "it", files = { { path = "", name = "it", lines = { "a" } } } } } })
    t.eq(before + 1, vim.tbl_count(unified._gutters))
    close()
    vim.wait(100)
    t.eq(before, vim.tbl_count(unified._gutters))
    t.eq(1, #vim.api.nvim_list_wins())
  end
end

-- On its screen, or hidden while it is that avi's to return to.
function T.quitting_leaves_an_ide_that_another_avi_uses_alone()
  for _, hidden in ipairs({ false, true }) do
    local first, server, avi, editor = with_unsaved()
    local second = helpers.avi({ repo = first.repo })
    to_ide(second)
    if hidden then to_avi(second) end
    press_quit(first)
    ends(avi, "the first avi")
    t.ok(not vim.wait(3000, function() return ended(editor) end), "the IDE ended")
    still_unsaved(server)
    t.eq("hello\n", t.read(first.repo .. "/README.md"))
    t.eq(hidden and "avi" or "ide", second.on())
  end
end

-- One with a conversation, which archiving keeps.
local function workspace_with_ide(ui)
  local one = workspace(ui, { text = "hello" })
  t.wait(function()
    return ui.lua([[
      local client = require("avi.client")
      client.poll()
      return client.sessions_of(...)[1].agent == "done"
    ]], one.id)
  end, 10000, "the agent did not finish")
  point_at(ui, one.id)
  return one, to_ide(ui, one.dir)
end

local function archived(ui, id)
  return ui.lua([[
    local client = require("avi.client")
    client.poll()
    return client.state.workspaces[...].archived_at ~= nil
  ]], id)
end

local function gone(ui, text)
  t.wait(function() return not ui.screen():find(text, 1, true) end, 3000, "still on screen: " .. text)
end

function T.archiving_a_workspace_asks_about_its_unsaved_files_and_stops_its_ide()
  local ui = helpers.avi()
  local one, server = workspace_with_ide(ui)
  local editor = pid(server)
  change(server, "README.md", "edited")
  to_avi(ui)
  point_at(ui, one.id)
  local name = ui.lua("return require('avi.client').state.workspaces[...].name", one.id)
  ui.keys("A")
  on_screen(ui, "and remove its worktree?")
  ui.keys("y")
  on_screen(ui, "Archive " .. name, "README.md", "- hello", "+ edited",
    " s save all · x go on without saving · q cancel ")
  ui.resize(80, 24)
  on_screen(ui, "╰s save all · x go on without saving · q cancel")
  ui.keys("x")
  ends(editor, "the IDE")
  t.wait(function() return archived(ui, one.id) end, 5000, "not archived\n" .. ui.screen())
end

function T.nothing_happens_to_the_ide_before_both_answers()
  local ui = helpers.avi()
  local one, server = workspace_with_ide(ui)
  local editor = pid(server)
  to_avi(ui)
  local questions = { A = "and remove its worktree?", D = "and its conversation?" }
  local function answer(key, reply)
    point_at(ui, one.id)
    ui.keys(key)
    on_screen(ui, questions[key])
    ui.keys(reply)
    gone(ui, questions[key])
  end
  local function untouched()
    t.ok(not vim.wait(1000, function() return ended(editor) end), "the IDE ended")
    t.eq(false, archived(ui, one.id))
  end
  for key in pairs(questions) do -- with nothing unsaved there is no pane to stop at
    answer(key, "n")
    untouched()
  end
  change(server, "README.md", "edited")
  for key in pairs(questions) do
    answer(key, "n")
    untouched()
    t.eq(false, pane(ui))
    still_unsaved(server)
    answer(key, "y")
    on_screen(ui, "+ edited")
    ui.keys("q")
    t.wait(function() return not pane(ui) end, 3000, "the pane is still open")
    untouched()
    still_unsaved(server)
  end
  t.eq("hello\n", t.read(one.dir .. "/README.md"))
end

function T.deleting_a_workspace_asks_about_its_unsaved_files_too()
  local ui = helpers.avi()
  local one, server = workspace_with_ide(ui)
  change(server, "README.md", "edited")
  to_avi(ui)
  point_at(ui, one.id)
  ui.keys("D")
  on_screen(ui, "and its conversation?")
  ui.keys("y")
  on_screen(ui, "Delete ", "+ edited", "x go on without saving")
  -- Saved, they are changes in the worktree, which avi asks about as always.
  ui.keys("s")
  on_screen(ui, "uncommitted changes")
  t.eq("edited\n", t.read(one.dir .. "/README.md"))
end

function T.a_workspace_whose_ide_is_slow_to_stop_can_be_archived_once_it_has()
  local ui = helpers.avi()
  local one, server = workspace_with_ide(ui)
  local editor = pid(server)
  change(server, "README.md", "edited")
  server.lua("vim.api.nvim_create_autocmd('VimLeavePre', { callback = function() vim.uv.sleep(6000) end })")
  to_avi(ui)
  local said = listen(ui)
  local function archive()
    point_at(ui, one.id)
    ui.keys("A")
    on_screen(ui, "and remove its worktree?")
    ui.keys("y")
  end
  archive()
  on_screen(ui, "+ edited")
  ui.keys("x")
  t.wait(function() return said() ~= "" end, 8000, "nothing was said")
  t.eq("The IDE for " .. vim.fs.basename(one.dir) .. " is still stopping. Try again in a moment.", said())
  t.eq(false, pane(ui))
  t.eq(false, archived(ui, one.id))
  t.ok(vim.uv.fs_stat(one.dir))
  ends(editor, "the IDE", 8000)
  archive()
  t.wait(function() return archived(ui, one.id) end, 5000, "not archived\n" .. ui.screen())
end

-- Whoever saw that it does not answer, and what that means, may still go on.
function T.a_workspace_whose_ide_does_not_answer_can_be_archived()
  local ui = helpers.avi()
  local one, server = workspace_with_ide(ui)
  local editor = pid(server)
  to_avi(ui)
  t.defer(function() vim.uv.kill(editor, "sigcont") end)
  vim.uv.kill(editor, "sigstop")
  local function ask(key, question)
    point_at(ui, one.id)
    ui.keys(key)
    on_screen(ui, question)
    ui.keys("y")
    on_screen(ui, "not answering")
    t.eq("This IDE is not answering, so its unsaved edits cannot be shown. Going on without saving removes its directory.",
      pane(ui)[2])
  end
  ask("D", "and its conversation?")
  ui.resize(80, 24)
  on_screen(ui, "removes its", "directory.") -- all of it is readable
  ui.keys("q")
  ask("A", "and remove its worktree?")
  ui.keys("x")
  t.wait(function() return archived(ui, one.id) end, 10000, "not archived\n" .. ui.screen())
  t.ok(not ended(editor))
end

-- That is the main checkout's.
function T.archiving_or_deleting_a_workspace_without_a_worktree_leaves_the_ide_alone()
  local ui = helpers.avi()
  local server = to_ide(ui)
  local editor = pid(server)
  to_avi(ui)
  local function remove(key, question)
    local one = workspace(ui, { text = "hello", worktree = false })
    t.eq(ui.repo, one.dir)
    point_at(ui, one.id)
    ui.keys(key)
    on_screen(ui, question)
    ui.keys("y")
    t.wait(function()
      return ui.lua([[
        local client = require("avi.client")
        client.poll()
        local one = client.state.workspaces[...]
        return one == nil or one.archived_at ~= nil
      ]], one.id)
    end, 5000, "it is still there\n" .. ui.screen())
    t.eq(false, pane(ui))
    t.ok(not vim.wait(1000, function() return ended(editor) end), "the IDE ended")
  end
  for _, unsaved in ipairs({ false, true }) do
    if unsaved then change(server, "README.md", "edited") end
    remove("A", "Archive ")
    remove("D", "and its conversation?")
  end
  still_unsaved(server)
  t.eq("hello\n", t.read(ui.repo .. "/README.md"))
end

-- Its directory can be the main checkout, which others still use.
function T.deleting_an_archived_conversation_leaves_the_ide_alone()
  local ui = helpers.avi()
  local one = workspace(ui, { text = "hello", worktree = false })
  t.wait(function()
    return ui.lua("return require('avi.client').call('archive', { workspace = ... })", one.id) and archived(ui, one.id)
  end, 5000)
  local server = to_ide(ui)
  change(server, "README.md", "edited")
  to_avi(ui)
  ui.lua("require('avi.ui.sidebar').show_archived = true")
  point_at(ui, one.id)
  ui.keys("D")
  on_screen(ui, "and its conversation?")
  ui.keys("y")
  t.wait(function() return ui.lua("return require('avi.client').state.workspaces[...] == nil", one.id) end, 5000, "not deleted")
  still_unsaved(server)
end

function T.a_workspace_whose_ide_is_on_another_screen_is_not_archived()
  local first = helpers.avi()
  local one, server = workspace_with_ide(first)
  change(server, "README.md", "edited")
  local second = helpers.avi({ repo = first.repo })
  local said = listen(second)
  point_at(second, one.id)
  second.keys("A")
  on_screen(second, "and remove its worktree?")
  second.keys("y")
  t.wait(function() return said() ~= "" end, 5000, "nothing was said")
  t.eq("The IDE for " .. vim.fs.basename(one.dir) .. " is on another screen.", said())
  t.eq("", second.lua("return vim.api.nvim_win_get_config(0).relative"), "it asks nothing")
  still_unsaved(server)
end

-- What needs the user while the IDE is on screen ------------------------------------

-- Start a session in the repository's project. "ASK" makes it ask something.
local function session(ui, text)
  return ui.lua([[
    local directory, text = ...
    return assert(require("avi.client").call("start", { directory = directory, text = text, worktree = false })).session
  ]], ui.repo, text)
end

local function get(ui, id)
  return ui.lua("local client = require('avi.client'); client.poll(); return client.state.sessions[...]", id)
end

local function asks(ui, id)
  t.wait(function() return #get(ui, id).requests == 1 end, 10000, "it never asked")
end

local function finishes(ui, id)
  t.wait(function() return get(ui, id).agent == "done" end, 10000, "it never finished")
end

-- As looking at it in avi would.
local function read(ui, id)
  ui.lua("require('avi.client').call('session_update', { session = ..., fields = { unread = false } })", id)
end

-- Wait until the screen's top row ends with the badge that says `text`, or has none.
local function badge(ui, text, message)
  local function top() return vim.trim((vim.split(ui.screen(), "\n")[1])) end
  local there = vim.wait(6000, function()
    if not text then return not top():find("avi  ", 1, true) end
    return vim.endswith(top(), "avi  " .. text)
  end, 50)
  t.ok(there, (message or "the badge") .. ": expected " .. (text or "none") .. ", got: " .. top())
end

-- Tell an IDE directly what is waiting: { { name, count }, … }.
local function tell(server, ...)
  local waiting = vim.tbl_map(function(one) return { name = one[1], count = one[2] } end, { ... })
  t.eq("ok", server.lua("return AviIde.attention(...)", vim.json.encode(waiting)))
end

function T.the_badge_shows_what_needs_you_and_goes_when_nothing_does()
  local ui = helpers.avi()
  local name = vim.fs.basename(ui.repo)
  local server = to_ide(ui)
  server.lua("vim.cmd.vsplit()")
  local function window() return server.lua("return vim.api.nvim_get_current_win()") end
  local before = window()
  badge(ui, nil)
  local id = session(ui, "ASK")
  badge(ui, name .. " 1")
  t.eq(before, window(), "it takes no focus")
  for _ = 1, 2 do ui.keys("C-w", "w") end
  ui.keys("i", "x", "Escape")
  t.wait(function() return server.lua("return vim.fn.mode() == 'n' and vim.fn.getline(1) == 'x'") end, 3000, "no text")
  t.eq(before, window(), "nor can it be reached")
  ui.lua([[
    local client = require("avi.client")
    local id = ...
    local request = client.state.sessions[id].requests[1].id
    assert(client.call("respond", { session = id, request = request, response = { answers = { ["Red or blue?"] = "Blue" } } }))
  ]], id)
  finishes(ui, id)
  vim.wait(500)
  badge(ui, name .. " 1", "it has finished, which is news too")
  read(ui, id)
  badge(ui, nil)
end

function T.the_badge_is_there_on_arrival()
  local ui = helpers.avi()
  local name = vim.fs.basename(ui.repo)
  local first = session(ui, "ASK")
  asks(ui, first)
  to_ide(ui)
  badge(ui, name .. " 1", "in a new IDE")
  to_avi(ui)
  local second = session(ui, "ASK")
  asks(ui, second)
  to_ide(ui)
  badge(ui, name .. " 2", "in one that was hidden")
  to_avi(ui)
  for _, id in ipairs({ first, second }) do
    ui.lua("assert(require('avi.client').call('delete', { workspace = ..., force = true }))", get(ui, id).workspace)
  end
  t.wait(function() return ui.lua("require('avi.client').poll(); return #require('avi.ui.sidebar').attention() == 0") end)
  to_ide(ui)
  badge(ui, nil, "once nothing is waiting")
end

-- The IDE loads its part of avi only once it has a screen, and cannot be told before.
function T.a_change_during_the_first_switch_reaches_the_badge()
  local ui = helpers.avi()
  ui.lua([[
    local repo = ...
    local dither = require("avi.ui.dither")
    local cover = dither.cover
    dither.cover = function(done)
      dither.cover = cover
      require("avi.client").call("project_create", { directory = repo, name = "late" })
      -- Longer than a real one, for avi to notice and to tell the IDE too early.
      require("avi.client").call("start", { directory = repo, text = "ASK", worktree = false })
      vim.defer_fn(function() cover(done) end, 1500)
    end
  ]], ui.repo)
  to_ide(ui)
  badge(ui, "late 1")
end

function T.the_badge_stays_in_the_corner()
  local ui = helpers.avi({ config = "vim.g.mapleader = ' '\nvim.o.winborder = 'rounded'" })
  local server = to_ide(ui)
  tell(server, { "cograph", 2 }, { "tabby", 1 })
  badge(ui, "cograph 2 · tabby 1")
  -- `after`: how many blank columns follow the text.
  local function at_the_end(columns, text, after)
    ui.resize(columns, 30)
    local row = (" "):rep(columns - vim.fn.strwidth(text) - (after or 1)) .. text
    local there = vim.wait(3000, function() return vim.split(ui.screen(), "\n")[1] == row end, 50)
    t.ok(there, "not at the end of " .. columns .. " columns: " .. text .. "\n" .. ui.screen())
  end
  at_the_end(160, "avi  cograph 2 · tabby 1")
  at_the_end(60, "avi  cograph 2 · tabby 1")
  -- Cut when it is wider than half of the screen.
  t.eq("ok", server.lua("return AviIde.attention(...)", '[{"name":"cograph","count":2},{"name":"日本語","count":1}]'))
  at_the_end(40, "avi  cograph 2 · …", 0)
  at_the_end(12, "avi …", 0)
  at_the_end(120, "avi  cograph 2 · 日本語 1")
  t.ok(not server.lua("return vim.fn.execute('messages')"):find("Error", 1, true))
end

-- It is drawn again on every resize, and the user waits for that.
function T.a_very_long_badge_is_drawn_at_once()
  local ui = helpers.avi()
  local server = to_ide(ui)
  local started = vim.uv.hrtime()
  tell(server, { ("a"):rep(18000), 1 })
  local took = (vim.uv.hrtime() - started) / 1e6
  badge(ui, ("a"):rep(53) .. "…")
  t.ok(took < 1000, "it took " .. took .. " ms") -- it was 1800, and a busy machine is slow
end

function T.nothing_the_user_does_loses_the_badge()
  local ui = helpers.avi()
  local server = to_ide(ui)
  tell(server, { "cograph", 2 })
  badge(ui, "cograph 2")
  for _, command in ipairs({ "colorscheme blue", "tabnew", "tabclose", "vsplit | only", "%bwipeout!", "autocmd!" }) do
    server.lua("vim.cmd(...)", command)
    vim.wait(100)
    badge(ui, "cograph 2", command)
    t.eq("DiagnosticWarn", server.lua("return vim.api.nvim_get_hl(0, { name = 'AviIdeBadge' }).link"), command)
  end
  t.eq(2, server.lua("return #vim.api.nvim_list_wins()"), "one badge")
  tell(server)
  badge(ui, nil)
  t.eq(1, server.lua("return #vim.api.nvim_list_wins()"))
  -- Nor does the badge change what the user does: the last window still quits.
  tell(server, { "cograph", 2 })
  ui.keys(":q", "Enter")
  t.wait(function() return ui.on() == "avi" end, 5000, "avi never took the screen back\n" .. ui.screen())
end

-- No key reaches the badge's window, but a plugin that goes through all windows does.
function T.a_file_put_in_the_badges_window_is_left_alone()
  local ui = helpers.avi()
  local server = to_ide(ui)
  tell(server, { "cograph", 2 })
  local taken = server.lua([[
    local window = vim.iter(vim.api.nvim_list_wins()):find(function(one)
      return vim.api.nvim_win_get_config(one).relative ~= ""
    end)
    vim.cmd.edit("README.md")
    vim.api.nvim_win_set_buf(window, vim.api.nvim_get_current_buf())
    return window
  ]])
  tell(server, { "cograph", 3 })
  t.eq({ "hello", false }, server.lua("return { vim.fn.getline(1), vim.bo.modified }"))
  badge(ui, "cograph 3")
  tell(server)
  t.eq(true, server.lua("return vim.api.nvim_win_is_valid(...)", taken), "nor is its window closed")
  t.eq(2, server.lua("return #vim.api.nvim_list_wins()"), "while the badge is")
end

function T.the_badge_is_under_the_transition()
  local ui = helpers.avi()
  local server = to_ide(ui)
  tell(server, { "cograph", 2 })
  badge(ui, "cograph 2")
  server.lua("AviIde.dither.solid()")
  badge(ui, nil)
  server.lua("AviIde.dither.close()")
  badge(ui, "cograph 2")
end

function T.a_restarted_ide_still_has_the_badge()
  local ui = helpers.avi()
  local server = to_ide(ui)
  local before = pid(server)
  asks(ui, session(ui, "ASK"))
  badge(ui, vim.fs.basename(ui.repo) .. " 1")
  ui.keys(":restart", "Enter")
  ends(before, "the old IDE")
  badge(ui, vim.fs.basename(ui.repo) .. " 1", "after :restart")
end

function T.a_stuck_ide_gets_one_message_at_a_time_and_then_the_last_state()
  local ui = helpers.avi()
  local name = vim.fs.basename(ui.repo)
  local id = session(ui, "ECHO hello")
  finishes(ui, id)
  local process = pid(to_ide(ui))
  badge(ui, name .. " 1")
  ui.lua([[
    local ide = require("avi.ide")
    local send, under_way = ide.send, 0
    _G.most, _G.sent = 0, 0
    ide.send = function(...)
      under_way, _G.sent = under_way + 1, _G.sent + 1
      _G.most = math.max(_G.most, under_way)
      local answer = send(...)
      under_way = under_way - 1
      return answer
    end
  ]])
  vim.uv.kill(process, "sigstop")
  t.defer(function() vim.uv.kill(process, "sigcont") end)
  local started = vim.uv.hrtime()
  for turn = 1, 9 do
    ui.lua([[
      local id, unread = ...
      local client = require("avi.client")
      client.call("session_update", { session = id, fields = { unread = unread } })
      client.poll()
    ]], id, turn % 2 == 0)
  end
  t.ok(vim.uv.hrtime() - started < 1e9, "avi waited for the IDE")
  t.eq(1, ui.lua("return _G.sent"))
  t.wait(function() return ui.lua("return _G.sent") == 2 end, 5000, "it did not try again")
  vim.uv.kill(process, "sigcont")
  badge(ui, nil)
  t.eq(1, ui.lua("return _G.most"), "messages at a time")
end

-- What avi would tell the user on macOS, the message or the sound's file, instead of
-- telling them. Its messages go through a script that lockf runs (see notifier.lua).
local function notifications(ui)
  ui.lua([[
    local has, system = vim.fn.has, vim.system
    vim.fn.has = function(feature) return feature == "mac" and 1 or has(feature) end
    _G.ran = {}
    vim.system = function(command, ...)
      if command[1] ~= "lockf" and command[1] ~= "afplay" then return system(command, ...) end
      table.insert(_G.ran, command[#command])
    end
  ]])
  return function() return ui.lua("return _G.ran") end
end

function T.the_open_session_stays_unread_and_notifies_while_hidden()
  local ui = helpers.avi({ settings = { notify = true, sound = "Glass" } })
  local ran = notifications(ui)
  local id = session(ui, "HOLD")
  t.wait(function() return get(ui, id).agent == "active" end)
  ui.lua("require('avi').open(...)", id)
  to_ide(ui)
  t.write(ui.lua("return vim.env.FAKE_CLAUDE_DIR") .. "/release", "1")
  finishes(ui, id)
  vim.wait(300)
  t.eq(true, get(ui, id).unread)
  t.match("HOLD finished", ui.lua("return vim.fn.execute('messages')"))
  local expected = { "HOLD finished" }
  t.eq(expected, ran())
  ui.lua("assert(require('avi.client').call('send', { session = ..., text = 'ASK' }))", id)
  asks(ui, id)
  vim.wait(300)
  vim.list_extend(expected, { "HOLD has a question", "/System/Library/Sounds/Glass.aiff" })
  t.eq(expected, ran())
  to_avi(ui)
  t.wait(function() return not get(ui, id).unread end, 3000, "it is on screen again, and still unread")
end

-- Holding Cmd numbers the sessions in the sidebar, which nobody sees meanwhile.
function T.nothing_watches_the_command_key_while_hidden()
  local ui = helpers.avi()
  local watching = "return require('avi.command_key').watching"
  ui.lua([[
    local command_key = require("avi.command_key")
    command_key.start = function() command_key.watching = true end
    command_key.stop = function() command_key.watching = false end
    vim.cmd.AviSessions()
    vim.api.nvim_exec_autocmds("FocusGained", {})
  ]])
  t.eq(true, ui.lua(watching))
  to_ide(ui)
  t.eq(false, ui.lua(watching))
  to_avi(ui)
  t.eq(true, ui.lua(watching))
end

-- Without a Neovim configuration --------------------------------------------------

local question = "No Neovim configuration found. Set up LazyVim in"

local function starter() return t.repo({ ["init.lua"] = "vim.g.mapleader = ' '\nvim.g.from_starter = true\n" }) end

local function asked(ui)
  t.wait(function() return ui.screen():find(question, 1, true) end, 5000, "avi did not ask\n" .. ui.screen())
end

-- Everything next to the configuration directory, and it.
local function config_home(ui) return vim.fn.readdir(vim.fs.dirname(ui.config)) end

local function answer_no(ui)
  ui.keys("n")
  t.wait(function() return not ui.screen():find(question, 1, true) end, 3000, "the question stayed\n" .. ui.screen())
  t.ok(not vim.wait(500, function() return ui.on() ~= "avi" end), "avi stays on screen")
  t.eq({}, config_home(ui), "written after a no")
end

-- Make fetching the starter wait until the test calls what this returns, and count.
local function slow_fetch(ui)
  ui.lua([[
    local util = require("avi.util")
    local exec = util.exec
    _G.fetches = 0
    util.exec = function(argv, options, callback)
      if argv[2] ~= "clone" then return exec(argv, options, callback) end
      _G.fetches = _G.fetches + 1
      _G.fetch = function() exec(argv, options, callback) end
    end
  ]])
  local function count() return ui.lua("return _G.fetches") end
  return function() ui.lua("_G.fetch()") end, count
end

function T.with_no_configuration_avi_offers_lazyvim_and_no_writes_nothing()
  local ui = helpers.avi({ config = false, starter = starter() })
  ui.keys("Space", ";")
  asked(ui)
  answer_no(ui)
  t.eq(nil, vim.uv.fs_stat(ui.config))
  t.eq({}, helpers.pids(ide.address(ui.repo)), "an IDE was started")
end

function T.saying_yes_installs_the_starter_and_opens_the_ide()
  local ui = helpers.avi({ config = false, starter = starter() })
  vim.fn.delete(vim.fs.dirname(ui.config), "d") -- a new machine has no ~/.config either
  ui.keys("Space", ";")
  asked(ui)
  ui.keys("y")
  local server = ide_shown(ui)
  t.eq(true, server.lua("return vim.g.from_starter"))
  t.eq(ui.config .. "/init.lua", server.lua("return vim.env.MYVIMRC"))
  t.eq({ "README.md", "init.lua" }, vim.fn.readdir(ui.config), "the starter, without its .git")
  t.eq({ "nvim" }, config_home(ui), "nothing is left beside it")
  -- It is a configuration like any other from now on.
  to_avi(ui)
  to_ide(ui)
end

function T.an_existing_configuration_is_used_as_it_is()
  local ui = helpers.avi({ config = "vim.g.mapleader = ' '\nvim.g.mine = 1\n", starter = starter() })
  t.eq(1, to_ide(ui).lua("return vim.g.mine"))
  t.eq({ "init.lua" }, vim.fn.readdir(ui.config))
end

function T.a_configuration_in_vimscript_is_used_as_it_is()
  local ui = helpers.avi({ config = false, starter = starter() })
  t.write(ui.config .. "/init.vim", "let mapleader = ' '\nlet g:mine = 1\n")
  t.eq(1, to_ide(ui).lua("return vim.g.mine"))
  t.eq({ "init.vim" }, vim.fn.readdir(ui.config))
end

-- Everything Neovim itself would load, in the order of :help initialization.
function T.a_configuration_in_another_place_counts()
  helpers.isolate(false)
  t.eq(false, ide.configured())
  for _, name in ipairs({ "VIMINIT", "EXINIT" }) do
    vim.env[name] = "let g:mine = 1"
    t.eq(true, ide.configured(), name)
    vim.env[name] = nil
  end
  local shared = t.tmp()
  helpers.setenv("XDG_CONFIG_DIRS", t.tmp() .. ":" .. shared)
  t.eq(false, ide.configured())
  t.write(shared .. "/nvim/init.vim", "let g:mine = 1\n")
  t.eq(true, ide.configured(), "a directory for all users")
end

-- The user's own directory counts whatever is in it, as avi would write there. One for
-- all users only with what Neovim loads: some systems keep other things there.
function T.a_configuration_without_an_init_file_counts()
  for _, file in ipairs({ "notes.txt", "ftplugin/lua.lua", "plugin/mine.lua", "after/plugin/mine.vim" }) do
    helpers.isolate(false)
    vim.fn.mkdir(vim.env.XDG_CONFIG_HOME .. "/nvim")
    t.eq(false, ide.configured(), "an empty directory")
    t.write(vim.env.XDG_CONFIG_HOME .. "/nvim/" .. file, "")
    t.eq(true, ide.configured(), file)
  end
  helpers.isolate(false)
  t.write(vim.env.XDG_CONFIG_DIRS .. "/nvim/sysinit.vim", "")
  t.eq(false, ide.configured(), "sysinit.vim")
  t.write(vim.env.XDG_CONFIG_DIRS .. "/nvim/pack/mine/start/one/plugin/one.lua", "")
  t.eq(true, ide.configured(), "a package for all users")
end

function T.a_directory_with_anything_in_it_is_used_as_it_is()
  local ui = helpers.avi({ config = false, starter = starter() })
  t.write(ui.config .. "/notes.txt", "mine\n")
  local server = to_ide(ui)
  t.eq("\\;", server.lua("return vim.fn.maparg('<Leader>;', 'n', false, true).lhs"), "Neovim's own Leader")
  t.eq("mine\n", t.read(ui.config .. "/notes.txt"))
  t.eq({ "notes.txt" }, vim.fn.readdir(ui.config))
  t.eq({ "nvim" }, config_home(ui))
end

function T.an_empty_directory_is_filled_also_behind_a_link()
  local ui = helpers.avi({ config = false, starter = starter() })
  local real = t.tmp() .. "/dotfiles"
  vim.fn.mkdir(real, "", 448)
  assert(vim.uv.fs_symlink(real, ui.config))
  ui.keys("Space", ";")
  asked(ui)
  ui.keys("y")
  t.eq(true, ide_shown(ui).lua("return vim.g.from_starter"))
  t.eq({ "README.md", "init.lua" }, vim.fn.readdir(real))
  t.eq("link", vim.uv.fs_lstat(ui.config).type)
  t.eq(448, bit.band(vim.uv.fs_stat(real).mode, 511), "it is still private")
end

function T.a_starter_that_cannot_be_fetched_leaves_nothing_behind()
  local ui = helpers.avi({ config = false })
  local said = listen(ui)
  local function try()
    ui.lua("_G.said = {}")
    ui.keys("Space", ";")
    asked(ui)
    ui.keys("y")
  end
  try()
  stays(ui, said, "does not exist")
  t.eq({}, config_home(ui))
  -- A directory that was there stays.
  vim.fn.mkdir(ui.config)
  try()
  stays(ui, said, "does not exist")
  t.eq({ "nvim" }, config_home(ui))
  t.eq({}, vim.fn.readdir(ui.config))
  -- And the next attempt is not refused.
  ui.lua("vim.env.AVI_IDE_STARTER = ...", starter())
  try()
  t.eq(true, ide_shown(ui).lua("return vim.g.from_starter"))
end

-- Neovim reports a process that a signal ended with exit code 0.
function T.a_fetch_that_is_killed_installs_nothing()
  helpers.isolate(false)
  local programs = t.tmp()
  t.write(programs .. "/git", '#!/bin/sh\nmkdir "$5"\necho half > "$5/README.md"\nkill -9 $$\n')
  vim.uv.fs_chmod(programs .. "/git", 493)
  helpers.setenv("PATH", programs .. ":" .. vim.env.PATH)
  local result
  ide.install_starter(function(...) result = { ... } end)
  t.wait(function() return result end)
  t.eq({ false, "Git did not finish." }, result)
  t.eq({}, vim.fn.readdir(vim.env.XDG_CONFIG_HOME))
end

function T.a_machine_without_git_is_told_so()
  helpers.isolate(false)
  helpers.setenv("PATH", t.tmp())
  local result
  ide.install_starter(function(...) result = { ... } end)
  t.wait(function() return result end)
  t.eq(false, result[1])
  t.match("git", result[2])
  t.eq({}, vim.fn.readdir(vim.env.XDG_CONFIG_HOME))
end

-- What appears in the directory while the starter is fetched is not avi's to delete.
function T.a_configuration_that_appears_during_the_fetch_is_kept()
  local ui = helpers.avi({ config = false, starter = starter() })
  local fetch, count = slow_fetch(ui)
  local said = listen(ui)
  ui.keys("Space", ";")
  asked(ui)
  ui.keys("y")
  t.wait(function() return count() == 1 end)
  t.write(ui.config .. "/init.lua", "vim.g.mapleader = ' '\nvim.g.mine = 1\n")
  fetch()
  stays(ui, said, "LazyVim was not set up")
  t.eq({ "init.lua" }, vim.fn.readdir(ui.config))
  t.eq({ "nvim" }, config_home(ui))
  t.eq(1, to_ide(ui).lua("return vim.g.mine"))
end

function T.the_starter_is_fetched_only_once_at_a_time()
  local ui = helpers.avi({ config = false, starter = starter() })
  local fetch, count = slow_fetch(ui)
  ui.keys("Space", ";")
  asked(ui)
  -- So fast that the second question opens before the first answer is acted on.
  ui.keys("y", "Space", ";", "y")
  t.wait(function() return count() == 1 end)
  local said = listen(ui)
  refused(ui, said, "LazyVim is still being set up.")
  t.ok(not ui.screen():find(question, 1, true), "it asked again")
  t.eq(1, count())
  fetch()
  t.eq(true, ide_shown(ui).lua("return vim.g.from_starter"))
  t.eq(1, count())
end

function T.quitting_during_the_fetch_leaves_nothing_behind()
  local ui = helpers.avi({ config = false, starter = starter() })
  -- A Git that has not written anything yet when avi quits.
  local programs = t.tmp()
  t.write(programs .. "/git", ([[#!/bin/sh
if [ "$1" != clone ]; then exec "%s" "$@"; fi
echo $$ > "%s/pid"
sleep 2
mkdir -p "$5"
]]):format(vim.fn.exepath("git"), programs))
  vim.uv.fs_chmod(programs .. "/git", 493)
  ui.lua("vim.env.PATH = ... .. ':' .. vim.env.PATH", programs)
  ui.keys("Space", ";")
  asked(ui)
  ui.keys("y")
  local fetching = tonumber(t.wait(function()
    local text = t.read(programs .. "/pid")
    return text and text:match("%d+")
  end))
  t.eq(1, #config_home(ui))
  local process = ui.lua("return vim.fn.getpid()")
  ui.keys("q")
  t.wait(function() return vim.uv.kill(process, 0) ~= 0 end, 5000, "avi did not quit")
  t.wait(function() return vim.uv.kill(fetching, 0) ~= 0 end, 5000, "Git is still running")
  t.eq({}, config_home(ui))
end

function T.a_file_opens_at_its_line_after_the_setup()
  local ui = helpers.avi({ config = false, starter = starter(), repo = app_repo() })
  find(ui, "three", "No matches")
  ui.keys("Tab")
  t.wait(function() return ui.screen():find("src/app.lua:3", 1, true) end, 3000, "not found\n" .. ui.screen())
  ui.keys("Enter")
  asked(ui)
  ui.keys("y")
  opens_at(ide_shown(ui), ui.repo .. "/src/app.lua", 3)
end

-- The place the user was pointing at when asked, wherever the cursor went since.
function T.the_setup_ends_in_the_ide_that_was_asked_for()
  local ui = helpers.avi({ config = false, starter = starter() })
  local one, other = workspace(ui), workspace(ui)
  local fetch, count = slow_fetch(ui)
  point_at(ui, one.id)
  ui.keys("Space", ";")
  asked(ui)
  ui.keys("y")
  t.wait(function() return count() == 1 end)
  point_at(ui, other.id)
  ui.keys("C-p") -- also from a popup
  t.wait(function() return ui.screen():find("Commands", 1, true) end)
  fetch()
  t.eq(one.dir, ide_shown(ui, one.dir).lua("return vim.uv.cwd()"))
end

function T.every_way_into_the_ide_asks()
  local ui = helpers.avi({ config = false, starter = starter() })
  ui.keys(":AviIde", "Enter")
  asked(ui)
  answer_no(ui)
  ui.keys("C-p")
  t.wait(function() return ui.lua("return vim.fn.mode()") == "i" end)
  ui.keys("IDE: switch")
  t.wait(function() return not ui.screen():find("Dev server", 1, true) end, 3000, "the palette lists everything")
  ui.keys("Enter")
  asked(ui)
  answer_no(ui)
  ui.keys("c") -- the configuration, from the welcome screen
  asked(ui)
  answer_no(ui)
  ui.lua("require('avi').new_session(); require('avi.ui.chat').focus_composer(true)")
  t.wait(function() return ui.lua("return vim.fn.mode()") == "i" end)
  ui.keys("C-g", ";")
  asked(ui)
  answer_no(ui)
end

-- Neovim crashes when a screen comes back to a message that waits for Enter.
function T.a_prompt_during_the_setup_does_not_end_avi()
  local ui = helpers.avi({ config = false, starter = starter() })
  local fetch, count = slow_fetch(ui)
  ui.keys("Space", ";")
  asked(ui)
  ui.keys("y")
  t.wait(function() return count() == 1 end)
  ui.lua("local message = ...; vim.schedule(function() vim.notify(message, vim.log.levels.ERROR) end)", several)
  t.wait(function() return ui.lua("return vim.api.nvim_get_mode().mode") == "r" end, 3000, "no prompt")
  fetch()
  t.wait(function() return vim.uv.fs_stat(ui.config) end)
  t.ok(not vim.wait(1000, function() return ui.on() ~= "avi" end), "the message can still be read")
  ui.keys("Enter")
  ide_shown(ui)
  to_avi(ui)
end

-- Whoever deletes a configuration to start afresh still gets back to unsaved work.
function T.a_running_ide_needs_no_configuration()
  local ui = helpers.avi({ starter = starter() })
  local server = to_ide(ui)
  edit(server)
  to_avi(ui)
  vim.fn.delete(ui.config, "rf")
  t.eq("changed", to_ide(ui).lua("return vim.fn.getline(1)"))
  t.eq({}, config_home(ui))
end

function T.a_busy_ide_needs_no_configuration_either()
  local ui = helpers.avi({ starter = starter() })
  edit(to_ide(ui))
  to_avi(ui)
  vim.fn.delete(ui.config, "rf")
  local said = listen(ui)
  local process = helpers.pids(ide.address(ui.repo))[1]
  vim.uv.kill(process, "sigstop")
  t.defer(function() vim.uv.kill(process, "sigcont") end)
  ui.keys("Space", ";")
  t.wait(function() return said() ~= "" or ui.screen():find(question, 1, true) end, 15000, "nothing happened")
  t.eq("The IDE is not answering.", said())
end

function T.the_starter_is_lazyvims_own()
  helpers.isolate(false)
  helpers.setenv("AVI_IDE_STARTER", nil)
  local util = require("avi.util")
  local exec, ran = util.exec, nil
  t.defer(function() util.exec = exec end)
  util.exec = function(argv, _, callback)
    ran = argv
    callback({ ok = false, code = 1, signal = 0, stdout = "", stderr = "no" })
  end
  local result
  ide.install_starter(function(...) result = { ... } end)
  t.wait(function() return result end)
  t.eq({ false, "no" }, result)
  t.eq({ "git", "clone", "--depth", "1", "https://github.com/LazyVim/starter" }, vim.list_slice(ran, 1, 5))
end

return T
