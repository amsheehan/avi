-- The Dot row, driven by real keystrokes in a second Neovim, with a stand-in
-- for Codex's own screen in a real tmux server.
local t = require("helpers")
local tmux = require("avi.tmux")
local T = {}
if not tmux.available() then return T end

local function start(options)
  options = options or {}
  t.write(vim.env.AVI_CONFIG, vim.json.encode({ dev_autostart = false, notify = false, dot_name = options.name }))
  vim.env.AVI_SOCKET = "avi-dot-test-" .. vim.fn.getpid()
  t.defer(function() tmux.run({ "kill-server" }) end)
  local fake = t.tmp()
  local env = {
    AVI_INPROCESS = "1", AVI_WORKSPACE = t.repo(), FAKE_CLAUDE_DIR = fake, FAKE_CODEX_SCREEN = options.screen or "",
    AVI_CLAUDE = vim.env.AVI_ROOT .. "/tests/bin/claude",
    AVI_CODEX = options.codex or (vim.env.AVI_ROOT .. "/tests/bin/codex"), HOME = t.tmp(),
  }
  if options.before then options.before(env) end
  local job = vim.fn.jobstart({ vim.v.progpath, "--embed", "--headless", "-u", "NONE" }, { rpc = true, env = env })
  t.defer(function() vim.fn.jobstop(job) end)
  local child = {}
  function child.lua(code, ...) return vim.rpcrequest(job, "nvim_exec_lua", code, { ... }) end
  function child.type(keys)
    vim.rpcrequest(job, "nvim_input", keys)
    vim.wait(100)
  end
  function child.log() return t.read(fake .. "/screen.log") or "" end
  function child.messages() return child.lua([[return table.concat(messages, "\n")]]) end
  -- The text in the main pane, or nil when it shows no terminal.
  function child.main()
    return child.lua([[
      for _, window in ipairs(vim.api.nvim_list_wins()) do
        local buffer = vim.api.nvim_win_get_buf(window)
        if vim.bo[buffer].buftype == "terminal" then
          return table.concat(vim.api.nvim_buf_get_lines(buffer, 0, -1, false), "\n")
        end
      end
    ]])
  end
  function child.shows(text)
    t.wait(function()
      local shown = child.main()
      return type(shown) == "string" and shown:find(text, 1, true)
    end, 8000, "never showed " .. text .. "\n" .. vim.inspect(child.main()) .. "\n" .. child.log())
  end
  function child.says(text)
    t.wait(function() return child.messages():find(text, 1, true) end, 12000, "never said " .. text .. "\n" .. child.messages())
  end
  function child.open()
    child.type("<C-]>")
    child.type("gg")
    child.type("<CR>")
  end
  function child.in_sidebar()
    return child.lua([[return vim.api.nvim_get_current_win() == require("avi.ui.sidebar").window]])
  end
  child.lua([[
    vim.o.columns, vim.o.lines = 120, 40
    vim.opt.runtimepath:prepend(vim.env.AVI_ROOT)
    messages = {}
    vim.notify = function(text) messages[#messages + 1] = text end
    require("avi.ui.dot").ready_ms = ...
    require("avi").setup()
  ]], options.ready_ms or 20000)
  vim.wait(100)
  return child
end

local function starts(child) return select(2, child.log():gsub("start ", "")) end

function T.enter_on_dot_opens_the_conversation_and_keeps_it_running()
  local child = start()
  child.open()
  child.shows("DOT ROOM")
  t.match("start %-%-no%-daemon %-%-enable tui_dots\n", child.log(), "Codex's shared server is left alone")
  t.eq("dot", child.lua([[return require("avi.ui.sidebar").selected]]))
  child.type("<C-]>")
  t.ok(child.in_sidebar())
  child.lua([[require("avi").new_session()]])
  vim.wait(100)
  local before = child.log()
  child.open()
  child.shows("DOT ROOM")
  vim.wait(500)
  t.eq(1, starts(child), "the same Codex is shown again")
  t.eq(before, child.log(), "and nothing more is typed into it")
end

function T.dot_is_ready_before_it_is_opened()
  local child = start()
  t.wait(function() return child.log():find("\\r", 1, true) end, 8000, "Dot never started on its own")
  vim.wait(1000)
  t.eq(vim.NIL, child.main() or vim.NIL, "it is not shown until asked for")
  local before = child.log()
  child.open()
  child.shows("DOT ROOM")
  t.wait(function() return child.lua([[return vim.fn.mode()]]) == "t" end, 1000, "it can be typed into at once")
  t.eq(before, child.log(), "nothing more is started or typed")
end

function T.dot_search_reads_the_loaded_transcript_without_typing_into_codex()
  local child = start({ name = "Gunt" })
  child.open()
  child.shows("DOT ROOM")
  t.wait(function() return child.lua([[return vim.fn.mode()]]) == "t" end, 3000)
  t.eq("Gunt", child.lua([[return require("avi.ui.dot").name]]))
  local before = child.log()
  child.lua([[vim.ui.input = function(_, callback) callback("the LIGHTHOUSE") end]])
  child.type("<C-f>")
  t.match("How do I find the lighthouse", child.lua([[return vim.api.nvim_get_current_line()]]))
  child.type("<CR>")
  t.match("Gunt transcript", child.lua([[return vim.inspect(vim.api.nvim_win_get_config(0).title)]]))
  t.match("12:05 you", child.lua([[return vim.api.nvim_get_current_line()]]))
  child.type("q")
  t.eq(before, child.log(), "search never types into Dot")
end

function T.dot_uses_the_name_reported_by_codex()
  local child = start({ name = "Gunt", screen = "named" })
  t.wait(function()
    return child.lua([[
      local sidebar = require("avi.ui.sidebar")
      return vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(sidebar.window), 0, 1, false)[1]
    ]]):find("Oona", 1, true)
  end, 8000, "the sidebar never showed the Dot name")
end

function T.dot_is_asked_for_again_while_codex_refuses_it()
  local child = start({ screen = "early" })
  child.open()
  child.shows("DOT ROOM")
  t.eq(1, starts(child))
  t.eq("", child.messages())
end

function T.a_dot_that_cannot_be_reached_is_tried_again_on_enter()
  local child = start({ screen = "offline" })
  child.open()
  child.says("could not reach Dot")
  child.open()
  child.shows("DOT ROOM")
  t.eq(1, starts(child))
end

function T.a_codex_left_at_its_coding_prompt_by_an_older_avi_is_taken_to_dot()
  local child = start({ before = function(env)
    tmux.run({ "new-session", "-d", "-s", "dot", "-e", "FAKE_CLAUDE_DIR=" .. env.FAKE_CLAUDE_DIR, env.AVI_CODEX })
    tmux.run({ "set-option", "-t", "=dot:", "@avi_dot", "open" })
  end })
  child.open()
  child.shows("DOT ROOM")
  t.eq(1, starts(child))
end

function T.problems_starting_dot_are_not_reported_until_it_is_opened()
  local child = start({ codex = "/nonexistent/codex" })
  vim.wait(300)
  t.eq("", child.messages())
  child = start({ screen = "exit" })
  vim.wait(1500)
  t.eq("", child.messages())
end

function T.ctrl_c_goes_to_the_sidebar_and_leaves_dot_open()
  local child = start()
  child.open()
  child.shows("DOT ROOM")
  local before = child.log()
  child.type("<C-c>")
  t.wait(child.in_sidebar)
  t.eq(before, child.log(), "Codex never sees it")
end

function T.ctrl_w_leaves_dot_for_the_other_panes()
  local child = start()
  child.open()
  child.shows("DOT ROOM")
  t.wait(function() return child.lua([[return vim.fn.mode()]]) == "t" end, 3000)
  local before = child.log()
  child.type("<C-w>")
  child.type("h")
  t.wait(child.in_sidebar, 1000, "Ctrl-W h did not reach the sidebar")
  t.eq("n", child.lua([[return vim.fn.mode()]]))
  child.type("<C-w>l")
  t.eq("terminal", child.lua([[return vim.bo.buftype]]))
  t.eq(before, child.log(), "Codex never sees it")
end

function T.escape_leaves_insert_mode_and_ctrl_g_escape_goes_to_codex()
  local child = start()
  child.open()
  child.shows("DOT ROOM")
  t.wait(function() return child.lua([[return vim.fn.mode()]]) == "t" end, 3000)
  local before = child.log()
  child.type("<Esc>")
  t.eq("nt", child.lua([[return vim.fn.mode(1)]]))
  vim.wait(200)
  t.eq(before, child.log(), "Codex never sees it")
  child.type("i")
  child.type("<C-g><Esc>")
  t.wait(function() return child.log() == before .. "key '\\x1b'\n" end, 2000, "Codex did not get Escape")
  t.eq("t", child.lua([[return vim.fn.mode()]]))
end

function T.a_codex_without_dot_is_never_sent_the_command()
  local child = start({ screen = "nodot" })
  child.open()
  child.says("offers no Dot screen")
  t.ok(not child.log():find("\\r", 1, true), "Enter is not pressed")
  child.lua([[vim.env.FAKE_CODEX_SCREEN = ""]]) -- as after `codex update`
  child.lua([[require("avi.tmux").run({ "set-environment", "-g", "FAKE_CODEX_SCREEN", "" })]])
  child.open()
  child.shows("DOT ROOM")
end

function T.keys_typed_while_dot_starts_do_not_reach_codex()
  local child = start({ screen = "slow" })
  child.open()
  child.type("dd")
  child.type("dd")
  child.shows("DOT ROOM")
  t.ok(not child.log():find("key 'd'\nkey 'd'", 1, true), child.log())
  t.wait(function() return child.lua([[return vim.fn.mode()]]) == "t" end, 3000, "typing works once Dot is open")
end

function T.dot_from_the_palette_moves_the_sidebar_cursor_to_its_row()
  local child = start()
  child.lua([[
    local sidebar = require("avi.ui.sidebar")
    vim.api.nvim_win_set_cursor(sidebar.window, { 3, 0 })
    require("avi").open_dot()
  ]])
  child.shows("DOT ROOM")
  child.type("<C-c>")
  t.eq("dot", child.lua([[return require("avi.ui.sidebar").current().chats]]))
end

function T.a_question_from_codex_is_left_to_the_user()
  local child = start({ screen = "question", ready_ms = 1000 })
  child.open()
  child.shows("Do you trust")
  child.says("Answer it, then press Enter on Dot again")
  t.ok(not child.log():find("key", 1, true), "nothing is typed into a question")
  t.wait(function() return child.lua([[return vim.fn.mode()]]) == "t" end, 3000, "it can be answered")
  child.type("1")
  child.shows("Ask Codex")
  child.open()
  child.shows("DOT ROOM")
  t.eq(1, starts(child))
end

function T.a_codex_that_does_not_start_is_reported()
  local child = start({ screen = "exit" })
  child.open()
  child.says("Codex closed before Dot opened")
end

function T.missing_codex_is_reported()
  local child = start({ codex = "/nonexistent/codex" })
  child.open()
  child.says("Dot needs Codex")
  t.eq(vim.NIL, child.main() or vim.NIL)
end

return T
