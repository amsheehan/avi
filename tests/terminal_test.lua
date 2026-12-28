-- The floating terminal, driven by real keystrokes in a second Neovim and a
-- real tmux server.
local t = require("helpers")
local tmux = require("avi.tmux")
local T = {}
if not tmux.available() then return T end

local function start(options)
  options = options or {}
  local repo = options.repo or t.repo({ ["sub/file"] = "x\n" })
  t.write(vim.env.AVI_CONFIG, vim.json.encode({ dev_autostart = false, notify = false }))
  vim.env.AVI_SOCKET = "avi-terminal-test-" .. vim.fn.getpid()
  t.defer(function() tmux.run({ "kill-server" }) end)
  local job = vim.fn.jobstart({ vim.v.progpath, "--embed", "--headless", "-u", "NONE" }, {
    rpc = true,
    env = {
      AVI_INPROCESS = "1", AVI_WORKSPACE = options.directory or repo, FAKE_CLAUDE_DIR = t.tmp(),
      AVI_CLAUDE = vim.env.AVI_ROOT .. "/tests/bin/claude", AVI_CODEX = "/nonexistent", -- no Dot among the terminals
      SHELL = "/bin/sh", HOME = t.tmp(), PATH = options.path or vim.env.PATH,
    },
  })
  t.defer(function() vim.fn.jobstop(job) end)
  local child = { repo = repo }
  function child.lua(code, ...) return vim.rpcrequest(job, "nvim_exec_lua", code, { ... }) end
  function child.type(keys)
    vim.rpcrequest(job, "nvim_input", keys)
    vim.wait(60)
    -- Asking anything else of a Neovim that waits for a key would hang.
    if vim.rpcrequest(job, "nvim_get_mode").blocking then error(keys .. " left Neovim waiting for another key", 2) end
  end
  function child.mouse(button, action, row, col)
    vim.rpcrequest(job, "nvim_input_mouse", button, action, "", 0, row, col)
    vim.wait(60)
  end
  function child.quit()
    vim.fn.jobstop(job)
    vim.fn.jobwait({ job }, 2000)
  end
  function child.screen()
    return child.lua([[
      vim.cmd.redraw()
      local rows = {}
      for row = 1, vim.o.lines do
        local cells = {}
        for col = 1, vim.o.columns do cells[col] = vim.fn.screenstring(row, col) end
        rows[row] = table.concat(cells)
      end
      return table.concat(rows, "\n")
    ]])
  end
  function child.shows(pattern, message)
    t.wait(function() return child.screen():find(pattern) end, 5000,
      (message or ("the screen never showed " .. pattern)) .. "\n" .. child.screen())
  end
  -- The floating terminal's window configuration, or nil when it is hidden.
  function child.float()
    local found = child.lua([[
      for _, window in ipairs(vim.api.nvim_list_wins()) do
        local config = vim.api.nvim_win_get_config(window)
        if config.relative ~= "" and vim.bo[vim.api.nvim_win_get_buf(window)].buftype == "terminal" then
          return { width = config.width, height = config.height, row = config.row, col = config.col,
            title = config.title[1][1], focused = window == vim.api.nvim_get_current_win() }
        end
      end
      return false
    ]])
    return found or nil
  end
  function child.opened()
    return t.wait(function()
      local float = child.float()
      return float and float.focused and child.lua("return vim.fn.mode()") == "t" and float
    end, 5000, "the terminal did not open")
  end
  function child.hidden() t.wait(function() return not child.float() end, 5000, "the terminal stayed open") end
  -- Run a command in the shell; `$((…))` keeps its echo apart from its output.
  function child.run(command, pattern)
    child.type((command:gsub("<", "<lt>")) .. "<CR>")
    child.shows(pattern)
  end
  function child.workspace(prompt)
    local started = child.lua([[
      local client = require("avi.client")
      local result = assert(client.call("start", { directory = vim.env.AVI_WORKSPACE, text = ... }))
      return result
    ]], prompt)
    t.wait(function()
      return child.lua([[
        local client = require("avi.client")
        client.poll()
        local session = client.state.sessions[...]
        return session and session.agent == "done"
      ]], started.session)
    end, 10000, "the session did not settle")
    started.dir = child.lua([[return require("avi.client").state.workspaces[...].dir]], started.workspace)
    return started
  end
  function child.open(session) child.lua([[require("avi").open(...)]], session) end
  child.lua([[
    vim.o.columns, vim.o.lines = 120, 40
    vim.opt.runtimepath:prepend(vim.env.AVI_ROOT)
    messages = {}
    vim.notify = function(text) messages[#messages + 1] = text end
    require("avi").setup()
  ]])
  vim.wait(100)
  -- Without a session open, the sidebar's row says which project is meant.
  function child.project(directory)
    return child.lua([[
      local client = require("avi.client")
      local id = client.call("project_for", { directory = ... }).project
        or client.call("project_create", { directory = ... }).project
      client.poll()
      return id
    ]], directory)
  end
  function child.point(key, value)
    child.lua([[
      local sidebar = require("avi.ui.sidebar")
      local key, value = ...
      for row = vim.api.nvim_buf_line_count(sidebar.buffer), 1, -1 do
        local entry = sidebar.rows()[row]
        if entry and entry[key] == value then vim.api.nvim_win_set_cursor(sidebar.window, { row, 0 }) end
      end
    ]], key, value)
  end
  child.home = child.project(options.directory or repo)
  child.point("project", child.home)
  return child
end

function T.ctrl_backslash_shows_and_hides_a_shell_that_keeps_running()
  local child = start()
  child.type("<C-Bslash>")
  child.opened()
  child.run("kept=$((40+2)); echo first-$kept", "first%-42")
  child.type("<C-Bslash>")
  child.hidden()
  child.type("<C-Bslash>")
  child.opened()
  child.shows("first%-42", "the earlier output is still there")
  child.run("echo again-$kept", "again%-42")
end

function T.hiding_returns_to_the_composer_in_insert_mode_at_the_same_place()
  local child = start()
  child.lua([[require("avi").new_session()]])
  vim.wait(100)
  local function composer()
    return child.lua([[return table.concat(vim.api.nvim_buf_get_lines(require("avi.ui.chat").active().composer, 0, -1, false), "\n")]])
  end
  child.type("one three")
  child.type("<C-Bslash>")
  child.opened()
  child.type("<C-Bslash>")
  child.hidden()
  child.type("!")
  t.eq("one three!", composer(), "at the end of the line")
  child.type("<Left><Left><Left><Left><Left><Left>")
  child.type("<C-Bslash>")
  child.opened()
  child.type("<C-Bslash>")
  child.hidden()
  child.type("two ")
  t.eq("one two three!", composer(), "in the middle of the line")
  child.type("<Esc><C-Bslash>")
  child.opened()
  child.type("<C-Bslash>")
  child.hidden()
  t.eq("n", child.lua("return vim.fn.mode()"), "Normal mode stays Normal mode")
end

function T.every_session_of_a_project_opens_its_terminals_in_the_projects_folder()
  local child = start()
  local one, two = child.workspace("ECHO one"), child.workspace("ECHO two")
  local folder = vim.pesc(vim.fs.basename(child.repo))
  child.open(one.session)
  child.type("<C-Bslash>")
  t.match(folder, child.opened().title)
  child.run("mine=1; basename $PWD-$((40+2))", folder .. "%-42")
  child.type("<C-Bslash>")
  child.hidden()
  child.open(two.session)
  child.type("<C-Bslash>")
  child.opened()
  child.run("echo same-$mine-$((40+2))", "same%-1%-42")
  t.eq(1, vim.tbl_count(tmux.sessions()))
end

function T.the_sidebar_row_decides_which_projects_terminals_open()
  local child = start()
  local one = child.workspace("ECHO one")
  local other = t.repo()
  local project = child.project(other)
  child.open(one.session)
  child.lua([[vim.api.nvim_set_current_win(require("avi.ui.sidebar").window)]])
  child.point("project", project)
  child.type("<C-Bslash>")
  t.match(vim.pesc(vim.fs.basename(other)), child.opened().title, "a heading")
  child.run("basename $PWD-$((40+2))", vim.pesc(vim.fs.basename(other)) .. "%-42")
  child.type("<C-Bslash>")
  child.hidden()
  child.point("workspace", one.workspace)
  child.type("<C-Bslash>")
  t.match(vim.pesc(vim.fs.basename(child.repo)), child.opened().title, "a session")
end

function T.a_draft_of_a_new_session_opens_its_projects_terminals()
  local child = start()
  local other = t.repo()
  local project = child.project(other)
  child.point("project", child.home)
  child.lua([[require("avi").new_session(nil, require("avi.client").state.projects[...])]], project)
  child.type("<C-Bslash>")
  t.match(vim.pesc(vim.fs.basename(other)), child.opened().title)
end

function T.a_project_made_from_a_subfolder_has_its_terminals_at_the_top()
  local repo = t.repo({ ["sub/file"] = "x\n" })
  local child = start({ repo = repo, directory = repo .. "/sub" })
  child.type("<C-Bslash>")
  child.opened()
  child.run("basename $PWD-$((40+2))", vim.pesc(vim.fs.basename(repo)) .. "%-42")
end

function T.a_number_first_picks_a_terminal_and_none_reopens_the_last()
  local child = start()
  child.type("<C-Bslash>")
  child.opened()
  child.run("me=one; echo in-$me-$((40+2))", "in%-one%-42")
  child.type("<C-Bslash>")
  child.hidden()
  child.type("2<C-Bslash>")
  t.match("Terminal 2", child.opened().title)
  child.run("echo in-$me-$((40+2)); me=two", "in%-%-42")
  child.type("<C-Bslash>")
  child.hidden()
  child.type("<C-Bslash>")
  t.match("Terminal 2", child.opened().title, "the last one used comes back")
  child.run("echo back-$me", "back%-two")
  child.type("<C-Bslash>")
  child.hidden()
  child.type("1<C-Bslash>")
  child.opened()
  child.run("echo back-$me", "back%-one")
end

function T.after_the_last_used_terminal_exits_another_running_one_opens()
  local child = start()
  child.type("3<C-Bslash>")
  child.opened()
  child.run("me=three; echo in-$me-$((40+2))", "in%-three%-42")
  child.type("<C-Bslash>")
  child.hidden()
  child.type("2<C-Bslash>")
  child.opened()
  child.run("echo ready-$((40+2))", "ready%-42")
  child.type("exit<CR>")
  child.hidden()
  child.type("<C-Bslash>")
  t.match("Terminal 3", child.opened().title)
  child.quit()
  child = start({ repo = child.repo })
  child.type("<C-Bslash>")
  t.match("Terminal 3", child.opened().title, "also after a restart")
  child.run("echo back-$me", "back%-three")
end

function T.numbers_are_separate_in_each_project()
  local child = start()
  local other = t.repo()
  for _, project in ipairs({ { child.home, child.repo }, { child.project(other), other } }) do
    child.point("project", project[1])
    child.type("2<C-Bslash>")
    t.match("Terminal 2", child.opened().title)
    child.run("basename $PWD-$((40+2))-$mine-; mine=1", vim.pesc(vim.fs.basename(project[2])) .. "%-42%-%-")
    child.type("<C-Bslash>")
    child.hidden()
  end
end

function T.the_sidebar_shows_what_runs_in_a_hidden_terminal_in_its_colour()
  local child = start()
  child.type("2<C-Bslash>")
  child.opened()
  local border = child.lua("return vim.wo.winhighlight")
  t.match("FloatBorder:AviTerminal2", border)
  t.match("FloatTitle:AviTerminal2", border)
  child.run("echo ready-$((40+2))", "ready%-42")
  child.type("sleep 300<CR>")
  child.type("<C-Bslash>")
  child.hidden()
  local function look()
    child.lua([[for _ = 1, 5 do require("avi.daemon").tick() end]])
    vim.wait(200)
    child.lua([[require("avi.client").poll()]])
    return child.screen()
  end
  t.wait(function() return look():find("▶ 2 sleep 300", 1, true) end, 6000, "the running command is shown")
  child.type("<C-Bslash>")
  child.opened()
  child.type("<C-c>")
  child.type("<C-Bslash>")
  child.hidden()
  t.wait(function() return not look():find("▶ 2", 1, true) end, 6000, "and gone once it ends")
end

function T.the_shell_survives_quitting_avi()
  local child = start()
  child.type("<C-Bslash>")
  child.opened()
  child.run("kept=$((40+2)); echo first-$kept", "first%-42")
  child.quit()
  child = start({ repo = child.repo })
  child.type("<C-Bslash>")
  child.opened()
  child.run("echo again-$kept", "again%-42")
end

function T.exit_ends_the_shell_and_closes_the_window()
  local child = start()
  child.type("<C-Bslash>")
  child.opened()
  child.run("kept=1; echo first-$((40+2))", "first%-42")
  child.type("exit<CR>")
  child.hidden()
  t.eq("n", child.lua("return vim.fn.mode()"))
  t.eq({}, tmux.sessions())
  child.type("<C-Bslash>")
  child.opened()
  child.run("echo new-$((40+2))-$kept-", "new%-42%-%-")
end

function T.leaving_the_window_hides_it_and_ctrl_bracket_goes_to_the_sidebar()
  local child = start()
  child.type("<C-Bslash>")
  child.opened()
  child.type("<C-]>")
  child.hidden()
  t.ok(child.lua([[return vim.api.nvim_get_current_win() == require("avi.ui.sidebar").window]]), "in the sidebar")
  t.eq("n", child.lua("return vim.fn.mode()"))
  child.type("<C-w>l<C-Bslash>")
  child.opened()
  child.lua([[vim.api.nvim_set_current_win(require("avi.ui.sidebar").window)]])
  child.hidden()
  t.ok(child.lua([[return vim.api.nvim_get_current_win() == require("avi.ui.sidebar").window]]), "focus stays where it went")
end

function T.other_control_keys_reach_the_shell()
  local child = start()
  child.type("<C-Bslash>")
  child.opened()
  child.run("echo ready-$((40+2))", "ready%-42")
  child.type("cat -v<CR>")
  for _, key in ipairs({ "h", "k", "l", "p", "f" }) do child.type("<C-v><C-" .. key .. ">") end
  child.type("<CR>")
  child.shows("%^H%^K%^L%^P%^F")
  t.ok(child.float(), "none of them closed the window")
end

function T.it_works_from_avis_own_terminal_sessions()
  local child = start()
  local one = child.workspace("ECHO one")
  local shell = child.lua([[
    local client = require("avi.client")
    local result = assert(client.call("session_create", { workspace = ..., kind = "terminal", provider = "shell", name = "Shell" }))
    client.poll()
    return result.session
  ]], one.workspace)
  child.open(shell)
  t.wait(function() return child.lua("return vim.fn.mode()") == "t" end)
  child.type("<C-Bslash>")
  child.opened()
  child.type("<C-Bslash>")
  child.hidden()
  t.wait(function() return child.lua("return vim.fn.mode()") == "t" end, 2000, "typing goes to the session again")
end

function T.it_does_nothing_while_a_popup_has_focus()
  local child = start()
  for _, key in ipairs({ "<C-p>", "?", "<C-f>" }) do
    child.type(key)
    local popup = child.lua("return vim.api.nvim_get_current_win()")
    child.type("<C-Bslash>")
    vim.wait(100)
    t.eq(nil, child.float(), key)
    t.eq(popup, child.lua("return vim.api.nvim_get_current_win()"), key .. " keeps focus")
    child.type("<Esc>")
    vim.wait(50)
  end
end

function T.the_window_is_centred_and_follows_a_resize()
  local child = start()
  child.type("<C-Bslash>")
  local float = child.opened()
  t.eq({ 100, 30 }, { float.width, float.height })
  t.eq({ 9, 4 }, { float.col, float.row })
  local function resized(columns, lines)
    child.lua("vim.o.columns, vim.o.lines = ...", columns, lines)
    vim.wait(50)
    float = child.float()
    return { float.width, float.height }
  end
  t.eq({ 140, 50 }, resized(160, 60))
  t.eq({ 80, 20 }, resized(90, 25), "at least 80x20")
  local small = resized(70, 18)
  t.ok(small[1] + 2 <= 70 and small[2] + 2 <= 18, "never larger than the screen")
end

function T.the_wheel_scrolls_back_and_dragging_copies()
  local bin, copied = t.tmp(), t.tmp() .. "/copied"
  t.write(bin .. "/pbcopy", "#!/bin/sh\ncat > '" .. copied .. "'\n")
  t.sh(bin, "chmod +x pbcopy")
  local child = start({ path = bin .. ":" .. vim.env.PATH })
  child.type("<C-Bslash>")
  local float = child.opened()
  child.run("for i in $(seq 1 90); do echo line-$i-; done", "line%-90%-")
  t.ok(not child.screen():find("line-40-", 1, true))
  for _ = 1, 8 do child.mouse("wheel", "up", 20, 40) end
  child.shows("line%-40%-")
  local row
  for index, text in ipairs(vim.split(child.screen(), "\n")) do
    if text:find("line-50-", 1, true) then row = index - 1 end
  end
  t.ok(row, "line 50 is on the screen")
  local left = float.col + 1
  child.mouse("left", "press", row, left)
  child.mouse("left", "drag", row, left + 3)
  child.mouse("left", "drag", row, left + 7)
  child.mouse("left", "release", row, left + 7)
  t.wait(function() return t.read(copied) and t.read(copied) ~= "" end, 3000, "nothing was copied")
  t.match("^line%-50", t.read(copied))
end

function T.it_says_why_it_cannot_open()
  local child = start()
  local function refuses(pattern)
    child.lua("messages = {}")
    child.type("<C-Bslash>")
    vim.wait(100)
    t.eq(nil, child.float())
    t.match(pattern, child.lua([[return table.concat(messages, "\n")]]))
  end
  child.point("chats", "dot")
  refuses("Go to a project or one of its sessions")
  local one = child.workspace("ECHO one")
  child.point("workspace", one.workspace)
  child.lua([[require("avi.ui.sidebar").selected = require("avi.ui.dot").id]])
  refuses("Go to a project or one of its sessions")
  child.lua([[require("avi").new_chat("claude")]])
  child.type("<Esc>")
  child.point("project", child.home)
  refuses("Go to a project or one of its sessions")
  child.lua([[require("avi")._show_home()]])
  child.lua([[require("avi.client").state.projects[...].dir = "/nowhere/at-all"]], child.home)
  refuses("/nowhere/at%-all does not exist")
  child.lua([[require("avi.tmux").available = function() return false end]])
  refuses("tmux")
end

function T.archiving_a_workspace_leaves_an_open_terminal_alone()
  local child = start()
  local one = child.workspace("ECHO one")
  child.open(one.session)
  child.type("<C-Bslash>")
  child.opened()
  child.lua([[assert(require("avi.client").call("archive", { workspace = ..., force = true }))]], one.workspace)
  child.run("echo still-$((40+2))", "still%-42")
end

function T.it_is_a_command_and_in_the_palette_and_help()
  local child = start()
  child.lua("vim.cmd.AviTerminal()")
  child.opened()
  child.type("<C-Bslash>")
  child.hidden()
  child.type("<C-p>")
  child.type("terminal: show")
  child.type("<CR>")
  child.opened()
  child.type("<C-Bslash>")
  child.hidden()
  child.type("?")
  t.match("Ctrl%-\\ +", child.lua([[return table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")]]))
end

return T
