local t = require("helpers")
local command_key = require("avi.command_key")
local T = {}

local function start(command)
  local original, seen = command_key.command, {}
  command_key.command = command
  t.defer(function()
    command_key.stop()
    command_key.command = original
  end)
  command_key.start(function(held) seen[#seen + 1] = held end)
  return seen
end

function T.reports_the_key_going_down_and_up()
  local seen = start({ "/bin/sh", "-c", "echo 1; sleep 0.1; echo 0; sleep 0.1; printf '1\\n0\\n1\\n'; sleep 5" })
  t.wait(function() return #seen >= 3 end)
  t.eq({ true, false, true }, seen, "only the latest state of a batch counts")
end

function T.says_nothing_after_it_is_stopped()
  local seen = start({ "/bin/sh", "-c", "while :; do echo 1; sleep 0.02; done" })
  t.wait(function() return #seen > 0 end)
  command_key.stop()
  local count = #seen
  vim.wait(150)
  t.eq(count, #seen)
end

function T.starting_twice_runs_one_helper()
  local file = t.tmp() .. "/starts"
  start({ "/bin/sh", "-c", "echo x >> " .. file .. "; sleep 5" })
  command_key.start(function() end)
  t.wait(function() return t.read(file) end)
  vim.wait(100)
  t.eq("x\n", t.read(file))
end

function T.can_be_stopped_and_started_after_the_helper_died()
  local seen = start({ "/bin/sh", "-c", "echo 1" })
  t.wait(function() return #seen == 1 end)
  vim.wait(100)
  command_key.stop()
  command_key.start(function(held) seen[#seen + 1] = held end)
  t.wait(function() return #seen == 2 end)
end

function T.the_macos_helper_ends_when_avi_is_gone()
  if vim.fn.has("mac") ~= 1 then return end
  local script = vim.env.AVI_ROOT .. "/scripts/command-key.js"
  -- The shell leaves the helper behind, as a killed avi would.
  local pid = t.sh(t.tmp(), "sh -c 'osascript -l JavaScript \"" .. script .. "\" >/dev/null 2>&1 & echo $!; sleep 1; kill -0 $! || echo died early'")
  t.match("^%d+$", pid, "it runs while its parent does")
  t.wait(function() return vim.uv.kill(tonumber(pid), 0) ~= 0 end, 3000, "the helper outlived its parent")
end

return T
