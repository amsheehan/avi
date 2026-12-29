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
local function header() return vim.wo[(chat.windows())].winbar end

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

local function start_cloud_chat(prompt)
  to_row(function(row) return row.project end)
  avi.cloud()
  t.match("󰅟 cloud", header():gsub("connecting…", "cloud"), "the draft says where it will run")
  vim.api.nvim_buf_set_lines(chat.active().composer, 0, -1, false, { prompt })
  chat._send(chat.active())
  t.wait(function() return chat.active() and chat.active().id end, 20000, "no session")
  return chat.active().id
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
  t.match("cloud work.*󰅟 cloud", header())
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
  avi.sign_in("gemini")
  t.eq({ "login" }, vim.list_slice(started[2][1], 2))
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
  t.eq({ "src/app.lua", "src/new.lua" }, vim.tbl_map(function(file) return file.path end, view.files))
  t.eq(2, view.files[2].added, "lines of a new file are counted there")
  t.match("local a = 2", text_of(view.diff_buffer))
  vim.cmd("silent! fclose!")
  -- A file opens, is saved there, and keeps its missing last newline.
  t.write(there .. "/src/bare.lua", "return 1")
  avi.edit(workspace.dir .. "/src/bare.lua", 1)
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

function T.a_file_that_cannot_be_read_cannot_be_overwritten()
  setup()
  local message
  local notify = vim.notify
  vim.notify = function(text) message = text end
  t.defer(function() vim.notify = notify end)
  avi.edit(remote.path(name, "~/missing.txt"))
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
  local messages, notify = {}, vim.notify
  vim.notify = function(text) messages[#messages + 1] = text end
  t.defer(function() vim.notify = notify end)
  to_row(function(row) return row.project end)
  avi.cloud()
  vim.api.nvim_buf_set_lines(chat.active().composer, 0, -1, false, { "precious words" })
  chat._send(chat.active())
  t.match("failed: ssh: no route to host", table.concat(messages, "\n"))
  t.eq("precious words", text_of(chat.active().composer))
  t.eq(nil, cloud_session())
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
  t.wait(function() return chat.active() and chat.active().id end, 20000)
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
  t.match("Terminal 1 · .*󰅟", vim.api.nvim_win_get_config(0).title[1][1])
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
