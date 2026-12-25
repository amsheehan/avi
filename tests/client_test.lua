-- The UI's connection to a real background process (no AVI_INPROCESS).
local t = require("helpers")
local T = {}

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

return T
