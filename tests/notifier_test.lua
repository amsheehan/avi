local t = require("helpers")
local notifier = require("avi.notifier")
local T = {}
if vim.fn.has("mac") ~= 1 then return T end

-- Stand-ins for the commands that would show something on this screen.
local function fake(open_code)
  local bin, path, terminal, tmux = t.tmp(), vim.env.PATH, vim.env.__CFBundleIdentifier, vim.env.TMUX
  t.write(bin .. "/open", '#!/bin/sh\nprintf "%s\\n" "$@" >> "' .. bin .. '/opened"\nexit ' .. open_code .. "\n")
  t.write(bin .. "/osascript", '#!/bin/sh\nprintf "%s\\n" "$@" > "' .. bin .. '/script.tmp"\nmv "' .. bin .. '/script.tmp" "' .. bin .. '/script"\n')
  t.sh(bin, "chmod +x open osascript")
  vim.env.PATH = bin .. ":" .. path
  vim.env.__CFBundleIdentifier, vim.env.TMUX = "com.example.terminal", nil
  t.defer(function() vim.env.PATH, vim.env.__CFBundleIdentifier, vim.env.TMUX = path, terminal, tmux end)
  return bin
end

local function count(bin, line)
  return select(2, ("\n" .. (t.read(bin .. "/opened") or "")):gsub("\n" .. vim.pesc(line), ""))
end

function T.makes_the_app_once_and_sends_the_message_through_it()
  local bin = fake(0)
  local app = vim.env.AVI_STATE_DIR .. "/aVi.app"
  local text = 'Fix “quotes” & $(dollars) needs approval'
  -- Both find no app yet.
  notifier.send(text)
  notifier.send("second")
  t.wait(function() return count(bin, "AVI_NOTIFY=") == 2 end, 20000)
  t.eq(1, count(bin, "AVI_NOTIFY=" .. text), "the text arrives as it is")
  t.eq("avi.notifications", t.sh(app, "plutil -extract CFBundleIdentifier raw Contents/Info.plist"))
  t.sh(app, "codesign --verify --strict .")
  t.sh(app, "cmp Contents/Resources/applet.icns '" .. vim.env.AVI_ROOT .. "/assets/notifier-icon.icns'")
  t.eq(nil, vim.uv.fs_stat(app .. "/Contents/Resources/Assets.car"), "the stock icon is gone")
  t.eq(nil, vim.uv.fs_stat(app .. "/aVi.app"), "one app, not one inside the other")
  t.eq("com.example.terminal", t.read(vim.env.AVI_STATE_DIR .. "/notifier-terminal"))

  local made = vim.uv.fs_stat(app).ino
  notifier.send("third")
  t.wait(function() return count(bin, "AVI_NOTIFY=third") == 1 end)
  t.eq(made, vim.uv.fs_stat(app).ino, "the app is kept")
  t.sh(app, "touch -t 200001010000 Contents/Info.plist")
  notifier.send("fourth")
  t.wait(function() return count(bin, "AVI_NOTIFY=fourth") == 1 end, 20000)
  t.ok(made ~= vim.uv.fs_stat(app).ino, "an app older than its sources is made again")
end

function T.a_click_returns_to_the_terminal_tmux_is_attached_from()
  local bin, pane = fake(0), vim.env.TMUX_PANE
  local tmux = "tmux -L avi-notifier-test-" .. vim.fn.getpid() .. " -f /dev/null "
  t.sh(bin, tmux .. "new-session -d -s main")
  t.defer(function()
    vim.env.TMUX_PANE = pane
    t.sh(bin, tmux .. "kill-server")
  end)
  vim.fn.jobstart(tmux .. "attach", { pty = true, env = { __CFBundleIdentifier = "com.example.attached", TERM = "xterm" } })
  t.wait(function() return t.sh(bin, tmux .. "list-clients") ~= "" end)
  local inside = vim.split(t.sh(bin, tmux .. "display-message -p -t main '#{socket_path},#{pid},0 #{pane_id}'"), " ")
  vim.env.TMUX, vim.env.TMUX_PANE = inside[1], inside[2]
  notifier.send("hello")
  t.wait(function() return count(bin, "AVI_NOTIFY=hello") == 1 end, 20000)
  t.eq("com.example.attached", t.read(vim.env.AVI_STATE_DIR .. "/notifier-terminal"))
end

function T.falls_back_to_a_plain_notification()
  local bin = fake(1)
  notifier.send('a "quoted" name failed')
  local script = t.wait(function() return t.read(bin .. "/script") end, 20000)
  t.eq('-e\ndisplay notification "a \\"quoted\\" name failed" with title "aVi"\n', script)
end

return T
