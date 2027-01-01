-- The UI's connection to a real background process (no AVI_INPROCESS).
local t = require("helpers")
local T = {}

function T.attach_leaves_a_socket_it_cannot_connect_to()
  local client = require("avi.client")
  local path = "/tmp/avi-" .. vim.uv.os_get_passwd().uid .. "/"
    .. vim.fn.sha256(vim.env.AVI_STATE_DIR):sub(1, 24) .. ".sock"
  t.defer(function() os.remove(path) end)
  t.eq(false, (client.attach()))
  t.eq(nil, vim.uv.fs_stat(path), "no background process was started")
  t.write(path, "") -- Refuses connections, like a live socket seen from a sandbox.
  t.eq(false, (client.attach()))
  t.ok(vim.uv.fs_stat(path), "the socket of a running process must survive")
end

function T.the_ui_recovers_after_the_background_process_exits()
  local client = require("avi.client")
  client._reset()
  t.ok(client.connect())
  t.defer(function() client.call("shutdown") end)
  client.poll()
  local pid = client.call("hello").pid
  -- Stands in for the idle exit that happens while a UI is suspended (Ctrl-Z).
  client.call("shutdown")
  t.wait(function() return vim.uv.kill(pid, 0) ~= 0 end, 5000, "the old process should exit")
  client.poll()
  local hello = client.call("hello")
  t.ok(hello and hello.pid ~= pid, "the client should start a new background process and carry on")
  client.poll()
  t.ok(client.state.workspaces)
end

-- Processes that listen on the socket of this test's state folder.
local function processes(socket)
  local found = vim.system({ "ps", "-A", "-ww", "-o", "pid=,args=" }, { text = true }):wait().stdout
  local list = {}
  for line in found:gmatch("[^\n]+") do
    if line:find("--listen " .. socket, 1, true) then list[#list + 1] = tonumber(line:match("%d+")) end
  end
  return list
end

local function socket_of(state)
  return "/tmp/avi-" .. vim.uv.os_get_passwd().uid .. "/" .. vim.fn.sha256(state):sub(1, 24) .. ".sock"
end

function T.clients_that_replace_an_older_background_process_together_start_one()
  -- An avi of its own, so that it can be updated.
  local root, script = t.tmp(), t.tmp() .. "/connect.lua"
  t.sh(root, "cp -R '" .. vim.env.AVI_ROOT .. "/lua' .")
  t.write(script, "vim.opt.runtimepath:prepend(vim.env.AVI_ROOT)\nlocal ok, why = require('avi.client').connect()\nif not ok then error(why) end\n")
  local function connect(count)
    local jobs = {}
    for index = 1, count do
      jobs[index] = vim.system({ vim.v.progpath, "--headless", "-u", "NONE", "-i", "NONE", "-l", script }, { text = true, env = { AVI_ROOT = root } })
    end
    for _, job in ipairs(jobs) do
      local result = job:wait(30000)
      t.eq(0, result.code, result.stderr)
    end
  end
  local socket = socket_of(vim.env.AVI_STATE_DIR)
  t.defer(function() for _, pid in ipairs(processes(socket)) do vim.uv.kill(pid, "sigkill") end end)
  connect(1)
  local old = processes(socket)
  t.eq(1, #old)
  local later = os.time() + 60
  vim.uv.fs_utime(root .. "/lua/avi/client.lua", later, later)
  connect(6)
  local new = processes(socket)
  t.eq(1, #new)
  t.ok(new[1] ~= old[1])
end

function T.an_older_background_process_is_replaced_once_its_agents_are_done()
  local client = require("avi.client")
  local root, repo = t.tmp(), t.repo()
  t.sh(root, "cp -R '" .. vim.env.AVI_ROOT .. "/lua' .")
  t.write(vim.env.AVI_CONFIG, vim.json.encode({
    dev = "exec python3 -m http.server $PORT --bind 127.0.0.1", dev_autostart = false, notify = false,
  }))
  local before = { root = vim.env.AVI_ROOT, claude = vim.env.AVI_CLAUDE, fake = vim.env.FAKE_CLAUDE_DIR, quiet = client.quiet_ms }
  t.defer(function()
    client.call("shutdown")
    client._reset()
    vim.env.AVI_ROOT, vim.env.AVI_CLAUDE, vim.env.FAKE_CLAUDE_DIR, client.quiet_ms = before.root, before.claude, before.fake, before.quiet
  end)
  vim.env.AVI_CLAUDE, vim.env.FAKE_CLAUDE_DIR, vim.env.AVI_ROOT = before.root .. "/tests/bin/claude", t.tmp(), root
  client._reset()
  client.quiet_ms = 300
  t.ok(client.connect())
  local old = client.call("hello").pid
  local started = t.ok(client.call("start", { directory = repo, worktree = false, provider = "claude", text = "SLOW" }))
  local function session() return client.state.sessions[started.session] or {} end
  local function dev() return (client.state.workspaces[started.workspace] or {}).dev or {} end
  t.wait(function() client.poll() return session().agent == "active" end)
  t.ok(client.call("dev", { workspace = started.workspace, action = "start" }))
  t.wait(function() client.poll() return dev().status == "running" end, 10000)

  local later = os.time() + 60
  vim.uv.fs_utime(root .. "/lua/avi/client.lua", later, later)
  t.ok(client.connect())
  t.ok(client.stale)
  client.watch(started.session)
  client.start_polling()
  vim.wait(1000)
  t.eq(old, client.call("hello").pid, "it is left alone while an agent works")

  client.call("interrupt", { session = started.session })
  t.wait(function() return not client.stale end, 10000, "it was not replaced")
  local hello = client.call("hello")
  t.ok(hello.pid ~= old)
  t.eq(require("avi.daemon").version(), hello.version)
  t.eq({ hello.pid }, processes(socket_of(vim.env.AVI_STATE_DIR)))
  t.wait(function() return dev().status == "running" end, 10000, "its dev server did not come back")
  t.eq("stopped", session().agent)
  t.ok(#client.transcripts[started.session].items > 0, "the open conversation is still there")
end

function T.a_background_process_whose_socket_was_deleted_is_found_again()
  local client = require("avi.client")
  client._reset()
  t.ok(client.connect())
  local socket = socket_of(vim.env.AVI_STATE_DIR)
  local pid = client.call("hello").pid
  t.defer(function() vim.uv.kill(pid, "sigterm") end)
  t.ok(os.remove(socket))
  t.ok(client.connect())
  t.eq(pid, client.call("hello").pid, "not a second one")
  t.eq({ pid }, processes(socket))
end

return T
