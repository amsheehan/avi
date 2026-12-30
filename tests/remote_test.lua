-- Cloud sessions in the UI: the real bridge and a background process of its own,
-- with only ssh faked.
local t = require("helpers")
vim.env.AVI_INPROCESS = "1"
vim.o.columns, vim.o.lines = 140, 45
local client = require("avi.client")
local daemon = require("avi.daemon")
local remote = require("avi.remote")
local T = {}
local avi, chat, sidebar, changes
local name = "avi-app-123456"

local function text_of(buffer) return table.concat(vim.api.nvim_buf_get_lines(buffer, 0, -1, false), "\n") end
local function sidebar_text() return text_of(sidebar.buffer) end
local function transcript() return text_of(chat.active().transcript) end
local function toolbar()
  local _, composer = chat.windows()
  return vim.api.nvim_eval_statusline(vim.wo[composer].winbar, { winid = composer, use_winbar = true }).str
end

local function project()
  for _, each in pairs(client.state.projects) do return each end
end
local function cloud_session()
  for _, session in pairs(client.state.sessions) do if session.cloud then return session end end
end
-- Put the sidebar cursor on the first row that `test` accepts.
local function to_row(test)
  vim.api.nvim_set_current_win(sidebar.window)
  for row = 1, vim.api.nvim_buf_line_count(sidebar.buffer) do
    if sidebar.rows()[row] and test(sidebar.rows()[row]) then return vim.api.nvim_win_set_cursor(sidebar.window, { row, 0 }) end
  end
  error("no such row in the sidebar:\n" .. sidebar_text(), 2)
end

local function start_ui()
  vim.cmd("silent! only!")
  for module in pairs(package.loaded) do
    if module:match("^avi%.ui") or module == "avi" then package.loaded[module] = nil end
  end
  for _, buffer in ipairs(vim.api.nvim_list_bufs()) do pcall(vim.api.nvim_buf_delete, buffer, { force = true }) end
  avi, chat, sidebar, changes = require("avi"), require("avi.ui.chat"), require("avi.ui.sidebar"), require("avi.ui.changes")
  avi.setup()
  vim.wait(50)
end

-- A project here and its clone on a machine. Returns both folders and the
-- folder where the machine can be made unreachable.
local function setup()
  daemon._reset()
  client._reset()
  local fake, home = t.tmp(), t.tmp()
  vim.env.AVI_SSH = vim.env.AVI_ROOT .. "/tests/bin/ssh"
  vim.env.FAKE_FLY_DIR, vim.env.FAKE_REMOTE_HOME = fake, home
  vim.env.AVI_CLAUDE, vim.env.FAKE_CLAUDE_DIR = vim.env.AVI_ROOT .. "/tests/bin/claude", t.tmp()
  local previous_path = vim.env.PATH
  local machine_bin = home .. "/bin"
  vim.fn.mkdir(machine_bin, "p")
  t.ok(vim.uv.fs_symlink(vim.env.AVI_CLAUDE, machine_bin .. "/claude"))
  vim.env.PATH = machine_bin .. ":" .. previous_path
  t.defer(function() vim.env.PATH = previous_path end)
  vim.env.AVI_SOCKET = "avi-test-" .. vim.fn.getpid()
  t.write(vim.env.AVI_CONFIG, vim.json.encode({ dev_autostart = false, notify = false }))
  t.write(home .. "/.config/avi/config.json", vim.json.encode({ dev_autostart = false, notify = false }))
  local repo = t.repo({ ["src/app.lua"] = "local a = 1\nreturn a\n" })
  vim.env.AVI_WORKSPACE = repo
  local clone = home .. "/avi-projects/me/app"
  vim.fn.mkdir(vim.fs.dirname(clone), "p")
  t.sh(home, "git clone -q " .. repo .. " " .. clone .. " && cd " .. clone
    .. " && git config user.email t@example.com && git config user.name T && git config commit.gpgsign false")
  t.ok(remote.register({ host = "me@box", name = name, slug = "me/app", dir = "avi-projects/me/app" }, repo))
  t.defer(function()
    client._reset()
    daemon._reset()
    os.remove(fake .. "/unreachable")
    vim.system({ vim.env.AVI_SSH, "~/.avi-cloud/avi stop; tmux -L $AVI_SOCKET kill-server" }):wait()
    require("avi.tmux").run({ "kill-server" })
    remote.idle_ms = 2 * 60 * 1000
  end)
  start_ui()
  client.call("project_create", { directory = repo })
  client.poll()
  return repo, clone, fake
end

-- The id of the open session, once the machine has started it.
local function started()
  return t.wait(function()
    local id = chat.active() and chat.active().id
    return id and client.state.sessions[id] and not client.state.sessions[id].stand_in and id
  end, 20000, "no session")
end

local function start_cloud_chat(prompt)
  to_row(function(row) return row.project end)
  avi.cloud()
  t.match("󰅟 cloud", toolbar(), "the draft says where it will run")
  vim.api.nvim_buf_set_lines(chat.active().composer, 0, -1, false, { prompt })
  chat._send(chat.active())
  return started()
end

local function set_composer(text) vim.api.nvim_buf_set_lines(chat.active().composer, 0, -1, false, vim.split(text, "\n")) end
local function say(text)
  set_composer(text)
  chat._send(chat.active())
end
local function done(id) t.wait(function() return client.state.sessions[id].agent == "done" end, 10000, "still working") end

-- End the connection as if nothing had happened for a while.
local function fall_asleep()
  remote.idle_ms = 0
  t.wait(function() remote.tick() return remote.status(name) == "off" end, 5000, "something is still going on")
  remote.idle_ms = 60000
  client.poll()
end

-- What fn() takes, which must be too little to have waited for the machine.
local function at_once(fn)
  local from = vim.uv.hrtime()
  fn()
  local took = (vim.uv.hrtime() - from) / 1e6
  t.ok(took < 400, "it took " .. took .. " ms")
end

local function messages_shown()
  local shown, notify = {}, vim.notify
  vim.notify = function(text) shown[#shown + 1] = text end
  t.defer(function() vim.notify = notify end)
  return function() return table.concat(shown, "\n") end
end

-- The prompts that the machine has of a session, in order.
local function prompts(id)
  local list = {}
  for _, item in ipairs((client.transcripts[id] or {}).items or {}) do
    if item.type == "user" then list[#list + 1] = item.text end
  end
  return list
end

function T.a_cloud_session_is_in_the_same_list_and_opens_here()
  local repo = setup()
  client.call("start", { directory = repo, text = "ECHO local work", provider = "claude" })
  local id = start_cloud_chat("ECHO cloud work")
  t.ok(vim.endswith(id, "@" .. name), id)
  t.wait(function() return transcript():find("PROMPT[ECHO cloud work]", 1, true) end, 10000, "the answer streams in")
  t.wait(function() return client.state.sessions[id].agent == "done" end)
  t.eq(1, vim.tbl_count(client.state.projects), "the same project")
  t.eq(2, vim.tbl_count(client.state.workspaces))
  local marked, plain = 0, 0
  for line in sidebar_text():gmatch("[^\n]+") do
    if line:find("cloud work 󰅟 ", 1, true) then marked = marked + 1 end
    if line:find("local work", 1, true) and not line:find("󰅟", 1, true) then plain = plain + 1 end
  end
  t.eq({ 1, 1 }, { marked, plain }, sidebar_text())
  t.match("ECHO cl.*󰅟 cloud", toolbar())
  t.eq(1, #vim.tbl_filter(function(session) return not session.cloud end, vim.tbl_values(client.state.sessions)))
  -- A second message goes to the same session.
  vim.api.nvim_buf_set_lines(chat.active().composer, 0, -1, false, { "ECHO again" })
  chat._send(chat.active())
  t.wait(function() return transcript():find("again.*again") end, 10000)
  -- Pinned, it has its cloud too.
  client.call("session_update", { session = id, fields = { pinned = true } })
  client.poll()
  t.wait(function() return sidebar_text():find("Pinned\n[^\n]*cloud work 󰅟 ") end, 3000, sidebar_text())
end

function T.login_signs_in_the_sessions_agent_where_it_runs()
  local repo = setup()
  local id = start_cloud_chat("ECHO one")
  t.wait(function() return client.state.sessions[id].agent == "done" end)
  local started, original = {}, vim.fn.termopen
  vim.fn.termopen = function(command, options) started[#started + 1] = { command, options } return 1 end
  t.defer(function() vim.fn.termopen = original end)
  local view = chat.active()
  local function starts()
    local count = 0
    for line in io.lines(vim.env.FAKE_CLAUDE_DIR .. "/invocations.jsonl") do count = count + 1 end
    return count
  end
  local before = starts()
  vim.api.nvim_buf_set_lines(view.composer, 0, -1, false, { "/login" })
  chat._send(view)
  t.eq({ vim.env.AVI_ROOT .. "/avi", "cloud", "login", "claude" }, started[1][1])
  t.eq(repo, started[1][2].cwd)
  t.ok(vim.api.nvim_win_get_config(0).relative ~= "", "in a floating pane")
  started[1][2].on_exit(1, 0)
  t.wait(function() return vim.api.nvim_win_get_config(0).relative == "" end, 3000, "the pane closes")
  -- The process from before the sign-in is not used again.
  vim.api.nvim_buf_set_lines(view.composer, 0, -1, false, { "ECHO two" })
  chat._send(view)
  t.wait(function() return transcript():find("PROMPT[ECHO two]", 1, true) end, 10000)
  t.eq(before + 1, starts())
  -- A session on this computer signs in here.
  local gemini = vim.env.AVI_GEMINI
  vim.env.AVI_GEMINI = vim.env.AVI_ROOT .. "/tests/bin/agy"
  t.defer(function() vim.env.AVI_GEMINI = gemini end)
  avi.sign_in("gemini")
  t.eq({ vim.env.AVI_GEMINI, "login" }, started[2][1])
end

function T.changes_files_and_search_are_the_machines()
  local repo, clone = setup()
  local id = start_cloud_chat("ECHO hi")
  local workspace = t.wait(function()
    local each = client.state.workspaces[client.state.sessions[id].workspace]
    return each.status == "ready" and each
  end, 10000)
  local machine, there = remote.split(workspace.dir)
  t.eq(name, machine)
  t.ok(there ~= clone and vim.startswith(there, vim.env.FAKE_REMOTE_HOME), "a worktree on the machine: " .. there)
  t.write(there .. "/src/app.lua", "local a = 2\nreturn a\n")
  t.write(there .. "/src/new.lua", "one\ntwo\n")
  avi.changes()
  local view = t.ok(changes._views[workspace.id])
  t.wait(function() return view.files[2] and view.shown end)
  t.eq({ "src/app.lua", "src/new.lua" }, vim.tbl_map(function(file) return file.path end, view.files))
  t.eq(2, view.files[2].added, "lines of a new file are counted there")
  t.match("local a = 2", text_of(view.diff_buffer))
  vim.cmd("silent! fclose!")
  -- A file opens, is saved there, and keeps its missing last newline.
  t.write(there .. "/src/bare.lua", "return 1")
  avi.edit(workspace.dir .. "/src/bare.lua", 1)
  t.wait(function() return vim.bo.modifiable end)
  t.eq("return 1", text_of(0))
  t.eq("lua", vim.bo.filetype)
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "return 2" })
  vim.cmd.write()
  t.eq("return 2", t.read(there .. "/src/bare.lua"))
  t.eq(false, vim.bo.modified)
  t.eq(nil, t.read(repo .. "/src/bare.lua"))
  -- Search.
  local found
  local pane = require("avi.ui.explore").open({ dir = workspace.dir, mode = "text", on_open = function(path) found = path end })
  vim.api.nvim_buf_set_lines(pane.prompt, 0, -1, false, { "local a = 2" })
  vim.api.nvim_exec_autocmds("TextChanged", { buffer = pane.prompt })
  t.wait(function() return text_of(pane.list):find("src/app.lua:1", 1, true) end)
  t.wait(function() return text_of(pane.preview):find("local a = 2", 1, true) end)
  pane.close()
  t.eq(nil, found)
end

-- An IDE runs on this computer, where the files are not.
function T.a_cloud_workspace_has_no_ide()
  local repo = setup()
  local ide = require("avi.ide")
  local address = ide.address
  t.defer(function() ide.address = address end)
  ide.address = function(directory) error("asked for the IDE of " .. directory) end
  local id = start_cloud_chat("ECHO hi")
  done(id)
  local workspace = client.state.workspaces[client.state.sessions[id].workspace]
  local shown = messages_shown()
  local function refused(where)
    local before = shown()
    avi.ide()
    t.match("^This workspace is on a cloud machine;", vim.trim(shown():sub(#before + 1)), where)
  end
  vim.cmd.stopinsert()
  refused("from the conversation")
  to_row(function(row) return row.workspace == workspace.id end)
  refused("from the sidebar")
  -- A file found with Ctrl-F opens in the main window.
  local pane = avi.explore("files")
  t.wait(function() return text_of(pane.list):find("src/app.lua", 1, true) end)
  vim.api.nvim_buf_set_lines(pane.prompt, 0, -1, false, { "app.lua" })
  vim.api.nvim_exec_autocmds("TextChanged", { buffer = pane.prompt })
  vim.api.nvim_feedkeys(vim.keycode("<CR>"), "x", false)
  t.wait(function() return vim.api.nvim_buf_get_name(0) == workspace.dir .. "/src/app.lua" end)
  t.wait(function() return text_of(0):find("local a = 1", 1, true) end)
  -- Archiving asks no IDE, here or there.
  to_row(function(row) return row.workspace == workspace.id end)
  avi._archive()
  vim.api.nvim_feedkeys("y", "x", false)
  t.wait(function()
    local now = client.state.workspaces[workspace.id]
    return not now or now.archived_at
  end, 10000, "it was not archived: " .. shown())
  t.ok(vim.uv.fs_stat(repo))
end

function T.changes_files_and_terminals_open_before_the_machine_answers()
  local _, _, fake = setup()
  local id = start_cloud_chat("ECHO hi")
  done(id)
  local workspace = client.state.workspaces[client.state.sessions[id].workspace]
  local _, there = remote.split(workspace.dir)
  local long = {}
  for index = 1, 60 do long[index] = "line " .. index end
  t.write(there .. "/src/app.lua", table.concat(long, "\n") .. "\n")
  t.write(there .. "/src/new.lua", "one\n")
  t.write(fake .. "/slow", "0.8")
  -- Changes.
  fall_asleep()
  at_once(avi.changes)
  local view = changes._views[workspace.id]
  t.match("Loading…", text_of(view.tree_buffer))
  t.wait(function() return text_of(view.diff_buffer):find("line 60", 1, true) end)
  t.match("app.lua", text_of(view.tree_buffer))
  -- The next file takes a while: the first one's diff does not stand in for it.
  fall_asleep()
  at_once(function()
    vim.api.nvim_set_current_win(view.tree_window)
    vim.api.nvim_feedkeys("j", "x", false)
  end)
  t.wait(function() return text_of(view.diff_buffer) == "  Loading…" end)
  t.wait(function() return text_of(view.diff_buffer):find("one", 1, true) end)
  -- Opened again, what was there is there.
  vim.api.nvim_feedkeys("q", "x", false)
  fall_asleep()
  at_once(avi.changes)
  t.match("app.lua", text_of(view.tree_buffer))
  t.wait(function() return remote.status(name) == "on" end)
  vim.api.nvim_feedkeys("q", "x", false)
  -- A file, at its line.
  fall_asleep()
  at_once(function() avi.edit(workspace.dir .. "/src/app.lua", 40) end)
  t.eq("Loading…", text_of(0))
  t.wait(function() return text_of(0):find("line 60", 1, true) end)
  t.eq(40, vim.api.nvim_win_get_cursor(0)[1])
  t.eq(false, vim.bo.modified)
  -- Finding one.
  fall_asleep()
  local pane
  at_once(function() pane = require("avi.ui.explore").open({ dir = workspace.dir, mode = "files", on_open = function() end }) end)
  t.match("Loading…", text_of(pane.list))
  t.wait(function() return text_of(pane.list):find("src/new.lua", 1, true) end)
  t.wait(function() return #text_of(pane.preview) > 0 end)
  pane.close()
  -- A terminal, and one that is put away before it is there.
  if vim.fn.executable("tmux") ~= 1 then return end
  avi.open(id)
  for _, stays in ipairs({ false, true }) do
    fall_asleep()
    at_once(avi.terminal)
    t.match("Opening…", text_of(0))
    if not stays then avi.terminal() end
    t.wait(function() return remote.status(name) == "on" end)
    vim.wait(200)
    t.eq(stays, require("avi.ui.terminal").is_open())
  end
  t.wait(function() return vim.bo.buftype == "terminal" end)
  avi.terminal()
end

function T.views_say_when_the_machine_is_out_of_reach()
  local _, _, fake = setup()
  local id = start_cloud_chat("ECHO hi")
  done(id)
  local workspace = client.state.workspaces[client.state.sessions[id].workspace]
  fall_asleep()
  t.write(fake .. "/unreachable", "")
  local shown = messages_shown()
  avi.changes()
  t.wait(function() return text_of(changes._views[workspace.id].tree_buffer):find("could not be read", 1, true) end)
  t.match("no route to host", shown())
  t.eq(nil, shown():find("traceback", 1, true))
  vim.api.nvim_feedkeys("q", "x", false)
  avi.terminal()
  t.wait(function() return shown():find("Could not open the terminal", 1, true) end)
  t.eq(false, require("avi.ui.terminal").is_open())
end

function T.a_file_that_cannot_be_read_cannot_be_overwritten()
  setup()
  local message
  local notify = vim.notify
  vim.notify = function(text) message = text end
  t.defer(function() vim.notify = notify end)
  avi.edit(remote.path(name, "~/missing.txt"))
  t.eq(false, pcall(vim.cmd.write), "nor while it loads")
  t.wait(function() return message end)
  t.match("No such file", message)
  t.eq(false, vim.bo.modifiable)
end

function T.an_approval_can_be_answered_after_the_machine_slept()
  setup()
  t.write(vim.env.AVI_CONFIG, vim.json.encode({ dev_autostart = false, notify = false, permission = "ask" }))
  local id = start_cloud_chat("WRITE")
  t.wait(function() return #client.state.sessions[id].requests == 1 end, 10000)
  remote.idle_ms = 0
  vim.wait(5)
  remote.tick()
  client.poll()
  t.eq("off", remote.status(name), "waiting for you costs nothing")
  t.match(" %? WRITE 󰅟", sidebar_text())
  remote.idle_ms = 60000
  chat._answer(chat.active())
  vim.api.nvim_feedkeys("y", "x", false)
  t.wait(function() return #client.state.sessions[id].requests == 0 end)
  t.ok(remote.status(name) ~= "on", "answered before there is a connection")
  t.wait(function() return client.state.sessions[id].agent == "done" end, 10000)
  t.wait(function() return transcript():find("Wrote the file", 1, true) end)
  t.match("Write  written.txt", transcript(), "paths are shown from the session's folder")
end

function T.an_unused_connection_ends_and_the_list_stays()
  local _, _, fake = setup()
  local id = start_cloud_chat("ECHO before")
  t.wait(function() return client.state.sessions[id].agent == "done" end, 10000)
  remote.idle_ms = 0
  vim.wait(5)
  remote.tick()
  t.eq("off", remote.status(name))
  client.poll()
  t.match("before 󰅟", sidebar_text())
  t.match("before", transcript(), "and so does the conversation")
  -- A restarted avi still lists it, without connecting.
  local connections = #vim.split(t.read(fake .. "/ssh.log"), "\n")
  client._reset()
  start_ui()
  client.poll()
  remote.tick()
  t.match("before 󰅟", sidebar_text())
  t.eq(connections, #vim.split(t.read(fake .. "/ssh.log"), "\n"))
  -- One that never saw the machine looks once what is there.
  t.ok(remote.register({ host = "me@box", name = name, slug = "me/app", dir = "avi-projects/me/app" }, vim.env.AVI_WORKSPACE))
  local path = vim.env.AVI_STATE_DIR .. "/cloud/" .. name .. ".json"
  local saved = vim.json.decode(t.read(path))
  t.ok(saved.state, "setting up again keeps what is known")
  saved.state = nil
  t.write(path, vim.json.encode(saved))
  client._reset()
  start_ui()
  client.poll()
  t.eq(nil, cloud_session())
  remote.tick()
  t.wait(function() return cloud_session() end, 10000)
  -- Opening it connects again.
  remote.idle_ms = 60000
  avi.open(id)
  t.wait(function() return transcript():find("before", 1, true) end, 10000)
  t.eq("on", remote.status(name))
end

function T.a_lost_connection_is_only_retried_while_work_goes_on()
  setup()
  local id = start_cloud_chat("ECHO hi")
  t.wait(function() return client.state.sessions[id].agent == "done" end, 10000)
  local jobs = {}
  for _, channel in ipairs(vim.api.nvim_list_chans()) do
    if channel.argv and table.concat(channel.argv, " "):find("avi bridge", 1, true) then jobs[#jobs + 1] = channel.id end
  end
  t.eq(1, #jobs)
  vim.fn.jobstop(jobs[1])
  t.wait(function() return remote.status(name) == "off" end)
  vim.wait(20)
  remote.tick()
  t.eq("off", remote.status(name), "nothing is going on there")
  for _, entry in ipairs(remote.states()) do for _, session in pairs(entry.state.sessions) do session.agent = "active" end end
  t.wait(function() remote.tick() return remote.status(name) == "on" end, 15000, "it comes back for a working agent")
  t.wait(function() client.poll() return client.state.sessions[id].agent == "done" end, 5000, "and learns how it ended")
end

function T.an_unreachable_machine_says_so_and_keeps_the_prompt()
  local _, _, fake = setup()
  t.write(fake .. "/unreachable", "")
  local shown = messages_shown()
  to_row(function(row) return row.project end)
  avi.cloud()
  say("precious words")
  t.wait(function() return shown():find("failed: ssh: no route to host", 1, true) end)
  t.eq("precious words", text_of(chat.active().composer))
  t.eq(nil, chat.active().id, "back in the draft")
  t.eq(nil, cloud_session())
end

function T.typing_wakes_the_machine()
  local _, _, fake = setup()
  local id = start_cloud_chat("ECHO one")
  done(id)
  fall_asleep()
  local composer = chat.active().composer
  local function type_a_key() vim.api.nvim_exec_autocmds("TextChangedI", { buffer = composer }) end
  t.write(fake .. "/unreachable", "")
  type_a_key()
  t.wait(function() return remote.status(name) == "off" end)
  local tries = #vim.split(t.read(fake .. "/ssh.log"), "\n")
  type_a_key()
  type_a_key()
  vim.wait(100)
  t.eq(tries, #vim.split(t.read(fake .. "/ssh.log"), "\n"), "not again at every key")
  os.remove(fake .. "/unreachable")
  avi.open(id)
  chat.close()
  avi.open(id)
  t.wait(function() return remote.status(name) == "on" end)
  fall_asleep()
  vim.api.nvim_exec_autocmds("TextChangedI", { buffer = chat.active().composer })
  t.wait(function() return remote.status(name) == "on" end)
end

function T.a_message_to_a_sleeping_machine_is_there_at_once()
  local _, _, fake = setup()
  local id = start_cloud_chat("ECHO one")
  done(id)
  fall_asleep()
  t.write(fake .. "/slow", "0.8")
  local picture = t.tmp() .. "/shot.png"
  t.write(picture, "\137PNG\r\n")
  chat.active().attachments = { { path = picture, label = "shot.png" } }
  at_once(function() say("ECHO two") end)
  t.match("┃ ECHO two\n┃ ⌁ shot.png\n\n.*is working", transcript())
  t.match("󰅟 cloud", toolbar())
  t.eq("", text_of(chat.active().composer))
  t.eq({}, chat.active().attachments)
  at_once(function() say("ECHO three") end) -- must not overtake the one with a file
  t.match("Queued %(1%)\n    1. ECHO three", transcript())
  t.ok(remote.status(name) ~= "on", "all that before there was a connection")
  local _, colour = remote.mark({ cloud = name })
  t.eq("AviInfo", colour)
  t.wait(function() return transcript():find("PROMPT[ECHO three]", 1, true) end, 15000)
  done(id)
  t.eq({ "ECHO one", "ECHO two", "ECHO three" }, prompts(id))
  local _, count = transcript():gsub("┃ ECHO two", "")
  t.eq(1, count)
end

function T.messages_that_do_not_arrive_come_back_in_order()
  local _, _, fake = setup()
  local id = start_cloud_chat("ECHO one")
  done(id)
  fall_asleep()
  t.write(fake .. "/unreachable", "")
  local shown = messages_shown()
  local file = t.tmp() .. "/notes.txt"
  t.write(file, "notes")
  chat.active().attachments = { { path = file, label = "notes.txt" } }
  say("first\nof two lines")
  say("second")
  set_composer("not sent yet")
  t.wait(function() return shown():find("no route to host", 1, true) end)
  client.poll()
  t.eq("first\nof two lines\nsecond\nnot sent yet", text_of(chat.active().composer))
  t.eq("notes.txt", chat.active().attachments[1].label)
  t.eq(nil, transcript():find("second", 1, true))
  t.eq("done", client.state.sessions[id].agent)
  t.eq(nil, shown():find("may still have received", 1, true))
  t.eq(nil, shown():find("finished", 1, true))
end

function T.a_message_that_may_have_arrived_says_so()
  setup()
  local id = start_cloud_chat("ECHO one")
  done(id)
  local shown = messages_shown()
  for _, channel in ipairs(vim.api.nvim_list_chans()) do
    if channel.argv and table.concat(channel.argv, " "):find("avi bridge", 1, true) then
      vim.uv.kill(-vim.fn.jobpid(channel.id), "sigkill")
      say("ECHO two") -- before avi has noticed
    end
  end
  t.wait(function() return shown():find("may still have received this", 1, true) end)
  t.eq("ECHO two", text_of(chat.active().composer))
end

function T.settings_and_names_change_at_once()
  local _, _, fake = setup()
  local id = start_cloud_chat("ECHO one")
  done(id)
  fall_asleep()
  t.write(fake .. "/slow", "0.8")
  at_once(function()
    set_composer("/model opus")
    chat._send(chat.active())
  end)
  t.match("claude opus", toolbar())
  client.act("session_update", { session = id, fields = { name = "Better name", pinned = true } }, function() end)
  t.match("Pinned\n[^\n]*Better name", sidebar_text())
  t.ok(remote.status(name) ~= "on")
  t.wait(function() return remote.status(name) == "on" end)
  vim.wait(300)
  t.match("claude opus", toolbar())
  t.eq("Better name", client.state.sessions[id].name)
  -- What does not arrive is taken back.
  fall_asleep()
  t.write(fake .. "/unreachable", "")
  client.act("session_update", { session = id, fields = { name = "Worse name" } }, function() end)
  t.eq("Worse name", client.state.sessions[id].name)
  t.wait(function() return client.state.sessions[id].name == "Better name" end)
end

function T.a_new_session_is_open_before_the_machine_has_it()
  local _, _, fake = setup()
  t.write(fake .. "/slow", "0.8")
  to_row(function(row) return row.project end)
  avi.cloud()
  at_once(function() say("ECHO start") end)
  local view = chat.active()
  t.ok(client.state.sessions[view.id].stand_in)
  t.match("ECHO start", transcript())
  t.match("ECHO start 󰅟", sidebar_text())
  say("ECHO more")
  set_composer("half a thou")
  local id = started()
  t.eq(view, chat.active(), "the same view goes on")
  t.eq(id, sidebar.selected)
  t.eq("half a thou", text_of(view.composer))
  t.wait(function() return transcript():find("PROMPT[ECHO more]", 1, true) end, 15000)
  t.eq({ "ECHO start", "ECHO more" }, prompts(id))
  local rows = 0
  for _ in sidebar_text():gmatch("ECHO start") do rows = rows + 1 end
  t.eq(1, rows, sidebar_text())
end

function T.a_new_session_does_not_pull_you_back()
  local repo, _, fake = setup()
  local here = client.call("start", { directory = repo, text = "ECHO local", provider = "claude" }).session
  client.poll()
  t.write(fake .. "/slow", "0.5")
  to_row(function(row) return row.project end)
  avi.cloud()
  say("ECHO away")
  avi.open(here)
  t.wait(function() return cloud_session() and not cloud_session().stand_in end, 15000)
  t.eq(here, chat.active().id)
  done(cloud_session().id)
  -- One that fails waits in the draft for when you come back.
  fall_asleep()
  t.write(fake .. "/unreachable", "")
  local shown = messages_shown()
  to_row(function(row) return row.project end)
  avi.cloud()
  t.eq("", text_of(chat.active().composer))
  say("precious")
  set_composer("and more")
  avi.open(here)
  t.wait(function() return shown():find("no route to host", 1, true) end)
  t.eq(here, chat.active().id)
  to_row(function(row) return row.project end)
  avi.cloud()
  t.eq("precious\nand more", text_of(chat.active().composer))
end

function T.a_conversation_is_kept_here()
  local repo, _, fake = setup()
  local here = client.call("start", { directory = repo, text = "ECHO local", provider = "claude" }).session
  local id = start_cloud_chat("ECHO one")
  t.wait(function() return transcript():find("PROMPT[ECHO one]", 1, true) end, 10000)
  done(id)
  local resets = 0
  local on_transcript = client.on_transcript
  client.on_transcript = function(session, changed)
    if session == id and not changed then resets = resets + 1 end
    return on_transcript(session, changed)
  end
  avi.open(here)
  client.call("send", { session = id, text = "ECHO two" }) -- while it is not open
  avi.open(id)
  t.match("PROMPT%[ECHO one%]", transcript(), "there at once")
  t.wait(function() return transcript():find("PROMPT[ECHO two]", 1, true) end, 10000)
  t.eq(0, resets, "only what was new came")
  done(id)
  -- After a restart, with the machine out of reach.
  avi.open(here)
  fall_asleep()
  t.write(fake .. "/unreachable", "")
  client._reset()
  start_ui()
  client.poll()
  avi.open(id)
  t.match("PROMPT%[ECHO two%]", transcript())
  t.wait(function() return remote.status(name) == "off" end, 5000, "the offline connection attempt finishes")
  -- Another background process over there counts from the start.
  os.remove(fake .. "/unreachable")
  local kept = remote.saved(id)
  kept.run, kept.cursor = "another", 3
  table.remove(kept.items)
  remote.keep(id, kept)
  chat.close()
  remote.keep(id, kept)
  avi.open(id)
  t.wait(function() return #prompts(id) == 2 and #client.transcripts[id].items > #kept.items end, 10000)
  -- It goes when the session does.
  remote.forget(name)
  t.eq(nil, remote.saved(id))
end

function T.what_comes_twice_is_added_once()
  setup()
  local id = start_cloud_chat("ECHO one")
  done(id)
  local data, take = client.transcripts[id], remote.take
  t.defer(function() remote.take = take end)
  local at = data.cursor
  local function arrive(cursor, ops)
    remote.take = function() return { transcripts = { { id, { cursor = cursor, run = data.run, ops = ops } } } } end
    client.poll()
  end
  local a = { item = { id = "x", type = "assistant", text = "a" } }
  local function more(text) return { delta = { id = "x", text = text } } end
  arrive(at + 2, { a, more("b") })
  arrive(at + 3, { more("b"), more("c") })
  arrive(at + 2, { a, more("b") })
  t.eq("abc", data.items[data.index.x].text)
  t.eq(at + 3, data.cursor)
end

function T.files_are_copied_to_the_machine_for_the_agent()
  setup()
  local picture = t.tmp() .. "/shot.png"
  local bytes = "\137PNG\r\n\26\n\0\255\128 not really"
  t.write(picture, bytes)
  to_row(function(row) return row.project end)
  avi.cloud()
  local view = chat.active()
  view.attachments = { { path = picture, label = "shot.png" } }
  vim.api.nvim_buf_set_lines(view.composer, 0, -1, false, { "ECHO look" })
  chat._send(view)
  started()
  local copies = vim.fn.glob(vim.env.FAKE_REMOTE_HOME .. "/.avi-attachments/*/shot.png", true, true)
  t.eq(1, #copies)
  t.eq(bytes, t.read(copies[1]))
end

function T.its_terminal_runs_on_the_machine()
  local _, clone = setup()
  if vim.fn.executable("tmux") ~= 1 then return end
  start_cloud_chat("ECHO hi")
  avi.terminal()
  local buffer = vim.api.nvim_get_current_buf()
  t.wait(function() return vim.api.nvim_win_get_config(0).title[1][1]:find("Terminal 1 · .*󰅟") end)
  t.eq(name, vim.b[buffer].avi_cloud)
  t.wait(function() return text_of(buffer):find("%S") end, 10000)
  vim.fn.chansend(vim.bo[buffer].channel, "pwd > ~/where\r")
  t.eq(clone, t.wait(function()
    local text = t.read(vim.env.FAKE_REMOTE_HOME .. "/where")
    return text and text ~= "" and vim.trim(text)
  end, 10000))
  avi.terminal()
end

function T.a_port_of_the_machine_opens_here()
  setup()
  local here = t.ok(remote.forward(name, 5173))
  t.ok(here > 0)
  t.match("127%.0%.0%.1:" .. here .. ":localhost:5173", t.read(vim.env.FAKE_FLY_DIR .. "/ssh.log"))
  t.eq(here, remote.forward(name, 5173), "one tunnel is enough")
end

function T.a_project_with_cloud_sessions_is_not_deleted()
  setup()
  local id = start_cloud_chat("ECHO hi")
  local message
  local notify = vim.notify
  vim.notify = function(text) message = text end
  t.defer(function() vim.notify = notify end)
  to_row(function(row) return row.project and not row.workspace end)
  vim.api.nvim_feedkeys("D", "x", false)
  t.match("sessions on its cloud machine", message)
  t.ok(project())
  -- Deleting the session goes to the machine.
  t.wait(function() return client.state.sessions[id].agent == "done" end, 10000)
  t.ok(client.call("delete", { workspace = client.state.sessions[id].workspace, force = true }))
  client.poll()
  t.eq(nil, cloud_session())
end

function T.a_deleted_machine_leaves_the_list()
  setup()
  start_cloud_chat("ECHO hi")
  remote.forget(name)
  remote.sync()
  client.poll()
  t.eq(nil, cloud_session())
  t.eq("off", remote.status(name))
end

function T.names_on_a_machine_are_taken_apart_again()
  t.eq("cloud://m/home/me/x", remote.path("m", "/home/me/x"))
  t.eq({ "m", "/home/me/x" }, { remote.split("cloud://m/home/me/x") })
  t.eq({ "m", "~/x" }, { remote.split(remote.path("m", "~/x")) })
  t.eq({ nil, "/here" }, { remote.split("/here") })
  t.eq("m", remote.of({ session = "raven-s1@m" }))
  t.eq(nil, remote.of({ session = "raven-s1", text = "mail me@m" }))
end

return T
