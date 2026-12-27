local t = require("helpers")
local dev = require("avi.devserver")
local T = {}

local function connects(port)
  local done, ok = false, false
  local socket = vim.uv.new_tcp()
  socket:connect("127.0.0.1", port, function(err)
    ok, done = not err, true
    socket:close()
  end)
  vim.wait(2000, function() return done end, 10)
  return ok
end

local function alive(pid)
  return vim.uv.kill(pid, 0) == 0
end

function T.find_url_handles_common_dev_server_output()
  t.eq("http://localhost:5173", (dev.find_url("  \27[32m➜\27[39m  Local:   \27[36mhttp://localhost:\27[1m5173\27[22m/\27[39m")))
  t.eq("http://localhost:3000", (dev.find_url("- Network: http://192.168.1.4:3000\n- Local: http://127.0.0.1:3000\n")))
  t.eq("http://localhost:8000", (dev.find_url("Serving HTTP on 0.0.0.0 port 8000 (http://0.0.0.0:8000/) ...")))
  t.eq("https://localhost:8443", (dev.find_url("ready at https://[::1]:8443\n")))
  t.eq(nil, dev.find_url("see https://example.com:443/docs"))
end

function T.serves_on_the_injected_port_and_stops_cleanly()
  local dir = t.tmp()
  t.defer(dev.stop_all)
  t.ok(dev.start("a", { command = "exec python3 -m http.server $PORT --bind 127.0.0.1", cwd = dir }))
  t.eq("starting", dev.get("a").status)
  t.wait(function() return dev.get("a").status == "running" end, 10000)
  local state = dev.get("a")
  t.eq("http://localhost:" .. state.port, state.url)
  t.ok(connects(state.port))
  t.match("http.server", t.read(state.log))
  local stopped = false
  dev.stop("a", function() stopped = true end)
  t.wait(function() return stopped end)
  t.eq("stopped", dev.get("a").status)
  t.eq(nil, dev.get("a").url)
  t.eq(false, connects(state.port))
end

function T.two_servers_get_different_ports()
  local dir = t.tmp()
  t.defer(dev.stop_all)
  dev.start("a", { command = "exec python3 -m http.server $PORT --bind 127.0.0.1", cwd = dir })
  dev.start("b", { command = "exec python3 -m http.server $PORT --bind 127.0.0.1", cwd = dir })
  t.wait(function() return dev.get("a").status == "running" and dev.get("b").status == "running" end, 10000)
  t.ok(dev.get("a").port ~= dev.get("b").port)
end

function T.uses_the_url_the_server_prints_when_it_ignores_PORT()
  local dir = t.tmp()
  t.defer(dev.stop_all)
  local port = dev.free_port()
  dev.start("a", {
    command = "echo \"  Local: http://localhost:" .. port .. "/\"; exec python3 -m http.server " .. port .. " --bind 127.0.0.1",
    cwd = dir,
  })
  t.wait(function() return dev.get("a").status == "running" end, 10000)
  t.eq(port, dev.get("a").port)
  t.eq("http://localhost:" .. port, dev.get("a").url)
end

function T.stop_kills_child_processes()
  local dir = t.tmp()
  t.defer(dev.stop_all)
  dev.start("a", { command = "sleep 300 & echo $! > child.pid; wait", cwd = dir })
  local pid = t.wait(function() return tonumber(t.read(dir .. "/child.pid") or "") end)
  t.ok(alive(pid))
  local stopped = false
  dev.stop("a", function() stopped = true end)
  t.wait(function() return stopped end)
  t.wait(function() return not alive(pid) end, 3000, "child process survived stop")
end

function T.failed_command_reports_failure_and_exit_code()
  local changes = 0
  dev.on_change = function() changes = changes + 1 end
  t.defer(function() dev.on_change = function() end end)
  dev.start("a", { command = "echo boom; exit 3", cwd = t.tmp() })
  t.wait(function() return dev.get("a").status == "failed" end)
  t.eq(3, dev.get("a").exit_code)
  t.match("boom", t.read(dev.get("a").log))
  t.ok(changes >= 2)
end

function T.restart_replaces_the_running_server()
  local dir = t.tmp()
  t.defer(dev.stop_all)
  dev.start("a", { command = "exec python3 -m http.server $PORT --bind 127.0.0.1", cwd = dir })
  t.wait(function() return dev.get("a").status == "running" end, 10000)
  local first = dev.get("a").port
  dev.start("a", { command = "exec python3 -m http.server $PORT --bind 127.0.0.1", cwd = dir })
  t.wait(function() return dev.get("a").status == "running" and dev.get("a").port ~= first end, 10000)
  t.eq(false, connects(first))
  t.ok(connects(dev.get("a").port))
end

function T.long_running_command_without_a_port_becomes_running()
  dev.ready_timeout = 300
  t.defer(function() dev.ready_timeout = 120000 end)
  t.defer(dev.stop_all)
  dev.start("a", { command = "sleep 300", cwd = t.tmp() })
  t.wait(function() return dev.get("a").status == "running" end, 5000)
  t.eq(nil, dev.get("a").url)
end

-- Regression tests from review ---------------------------------------------------

function T.forget_after_restart_leaves_nothing_running()
  local dir = t.tmp()
  t.defer(dev.stop_all)
  local pidfile = dir .. "/pid"
  local cmd = "echo $$ >> " .. pidfile .. "; exec sleep 30"
  dev.start("a", { command = cmd, cwd = dir })
  t.wait(function() return t.read(pidfile) end)
  dev.start("a", { command = cmd, cwd = dir })
  dev.forget("a")
  vim.wait(1500, function()
    local data = t.read(pidfile)
    return data and select(2, data:gsub("\n", "")) >= 2
  end, 20)
  vim.wait(300)
  local second = tonumber(vim.split(vim.trim(t.read(pidfile)), "\n")[2])
  local leaked = second ~= nil and vim.uv.kill(second, 0) == 0
  if leaked then vim.uv.kill(second, "sigkill") end
  t.eq(false, leaked, "a dev server is running that devserver no longer tracks")
  t.eq(nil, dev.get("a"))
end

function T.url_split_across_output_chunks_is_not_truncated()
  local dir = t.tmp()
  t.defer(dev.stop_all)
  local port = tostring(dev.free_port())
  dev.start("a", { cwd = dir, command = "printf '  Local: http://localhost:" .. port:sub(1, 2) .. "'; sleep 0.5; printf '"
    .. port:sub(3) .. "/\\n'; exec python3 -m http.server " .. port .. " --bind 127.0.0.1" })
  t.wait(function() return dev.get("a").status == "running" end, 10000)
  t.eq("http://localhost:" .. port, dev.get("a").url)
end

function T.find_url_does_not_accept_a_port_at_the_end_of_the_buffer()
  t.eq(nil, dev.find_url("Local: http://localhost:51"))
  t.eq("http://localhost:5173", (dev.find_url("Local: http://localhost:5173\n")))
end

function T.the_injected_port_wins_over_other_urls_in_the_output()
  local dir = t.tmp()
  t.defer(dev.stop_all)
  dev.start("a", {
    cwd = dir,
    command = "echo '[HPM] Proxy created: /api -> http://localhost:4000'; exec python3 -m http.server $PORT --bind 127.0.0.1",
  })
  t.wait(function() return dev.get("a").status == "running" end, 10000)
  t.ok(dev.get("a").port ~= 4000)
  t.eq("http://localhost:" .. dev.get("a").port, dev.get("a").url)
end

function T.a_child_that_ignores_sigterm_is_still_killed()
  local dir = t.tmp()
  t.defer(dev.stop_all)
  dev.kill_timeout = 300
  t.defer(function() dev.kill_timeout = 5000 end)
  dev.start("a", { cwd = dir, command = "(trap '' TERM HUP; echo $$ > child.pid; while true; do sleep 1; done) & wait" })
  local pid = t.wait(function() return tonumber(t.read(dir .. "/child.pid") or "") end)
  local stopped = false
  dev.stop("a", function() stopped = true end)
  t.wait(function() return stopped end, 5000)
  t.wait(function() return not alive(pid) end, 3000, "child survived stop")
end

function T.a_missing_directory_fails_cleanly()
  t.eq(false, dev.start("a", { command = "true", cwd = "/nonexistent/dir" }))
  t.eq("failed", dev.get("a").status)
  t.ok(dev.get("a").error)
end

function T.stop_cancels_a_pending_restart()
  t.defer(dev.stop_all)
  local dir = t.tmp()
  local options = { command = "trap 'sleep 0.5; exit 0' TERM; touch trapped; while :; do sleep 0.1; done", cwd = dir }
  dev.start("k", options)
  t.wait(function() return vim.uv.fs_stat(dir .. "/trapped") end, 5000, "the server is up and will exit slowly")
  dev.start("k", options)
  dev.stop("k")
  vim.wait(2500, function() return false end, 50)
  t.eq(false, dev.is_live("k"), "the server came back after being stopped")
end

function T.a_server_stopped_as_soon_as_it_starts_exits_at_once()
  -- A signal sent before the child has become the shell is lost, or reaches avi itself.
  t.defer(dev.stop_all)
  local dir = t.tmp()
  for _ = 1, 100 do
    dev.start("k", { command = "sleep 30", cwd = dir })
    dev.stop("k")
    t.wait(function() return not dev.is_live("k") end, 2000, "the server stops")
  end
end

return T
