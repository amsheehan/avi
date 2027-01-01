local t = require("helpers")
vim.env.AVI_INPROCESS = "1"
vim.o.columns, vim.o.lines = 140, 45
local daemon = require("avi.daemon")
local client = require("avi.client")
local chat = require("avi.ui.chat")
local sidebar = require("avi.ui.sidebar")
local changes = require("avi.ui.changes")
local avi = require("avi")
local T = {}
local started = false

local function keys(text)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(text, true, false, true), "x", false)
end

local function setup(settings)
  daemon._reset()
  client._reset()
  t.defer(function()
    client._reset()
    daemon._reset()
  end)
  local fake = t.tmp()
  vim.env.AVI_CLAUDE = vim.env.AVI_ROOT .. "/tests/bin/claude"
  vim.env.AVI_CODEX = vim.env.AVI_ROOT .. "/tests/bin/codex"
  vim.env.AVI_GEMINI, vim.env.AVI_GEMINI_DIR = vim.env.AVI_ROOT .. "/tests/bin/agy", t.tmp()
  vim.env.FAKE_CLAUDE_DIR = fake
  vim.env.AVI_SOCKET = "avi-test-" .. vim.fn.getpid()
  t.defer(function() require("avi.tmux").run({ "kill-server" }) end)
  t.write(vim.env.AVI_CONFIG, vim.json.encode(vim.tbl_extend("force", { dev_autostart = false, notify = false }, settings or {})))
  local repo = t.repo({ ["src/app.lua"] = "local a = 1\nreturn a\n" })
  vim.env.AVI_WORKSPACE = repo
  if started then
    vim.cmd("silent! fclose!") -- :only fails from inside a float
    vim.cmd("silent! only!")
    for _, buffer in ipairs(vim.api.nvim_list_bufs()) do pcall(vim.api.nvim_buf_delete, buffer, { force = true }) end
    for name in pairs(package.loaded) do
      if name:match("^avi%.ui") or name == "avi" then package.loaded[name] = nil end
    end
    chat, sidebar, changes, avi = require("avi.ui.chat"), require("avi.ui.sidebar"), require("avi.ui.changes"), require("avi")
  end
  started = true
  avi.setup()
  vim.wait(50)
  return repo, fake
end

local function buffer_text(buffer)
  return table.concat(vim.api.nvim_buf_get_lines(buffer, 0, -1, false), "\n")
end
local function transcript() return buffer_text(chat.active().transcript) end
local function toolbar()
  local _, composer = chat.windows()
  return vim.wo[composer].winbar
end
local function sidebar_text() return buffer_text(sidebar.buffer) end
-- Put the sidebar cursor on the first row that `test` accepts.
local function to_row(test)
  for row = 1, vim.api.nvim_buf_line_count(sidebar.buffer) do
    if sidebar.rows()[row] and test(sidebar.rows()[row]) then
      return vim.api.nvim_win_set_cursor(sidebar.window, { row, 0 })
    end
  end
  error("no such row in the sidebar:\n" .. sidebar_text(), 2)
end
local function to_heading() to_row(function(row) return row.project end) end
local function session(id) return client.state.sessions[id] end
-- Collect what avi would open in the IDE. tests/ide_test.lua opens it for real,
-- which needs a terminal.
local function opened_in_ide()
  local switch, opened = avi.ide, {}
  t.defer(function() avi.ide = switch end)
  avi.ide = function(options) opened[#opened + 1] = options end
  return opened
end
local function type_prompt(text)
  local view = chat.active()
  vim.api.nvim_buf_set_lines(view.composer, 0, -1, false, vim.split(text, "\n"))
end
local function send(text)
  type_prompt(text)
  chat._send(chat.active())
end
local function settled(id)
  t.wait(function()
    local s = session(id)
    return s and s.agent ~= "active" and s.agent ~= "not_started" and #s.queue == 0
  end, 10000, "session did not settle")
  vim.wait(250)
end
local function active_id()
  return t.wait(function() return chat.active() and chat.active().id end, 5000, "no session opened")
end

function T.yanking_copies_to_the_clipboard_and_deleting_does_not()
  setup()
  local copied = t.tmp() .. "/copied"
  local copy, paste = { "sh", "-c", "cat > '" .. copied .. "'" }, { "cat", copied }
  vim.g.clipboard = { name = "test", copy = { ["+"] = copy, ["*"] = copy }, paste = { ["+"] = paste, ["*"] = paste } }
  local function reload()
    vim.g.loaded_clipboard_provider = nil
    vim.cmd("runtime autoload/provider/clipboard.vim")
  end
  reload()
  t.defer(function()
    vim.g.clipboard = nil
    reload()
  end)
  vim.cmd("botright new")
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "one two", "three" })
  keys("ggwviwy")
  t.wait(function() return t.read(copied) == "two" end, 2000, "the selection was not copied")
  keys("ggVjy")
  t.wait(function() return t.read(copied) == "one two\nthree\n" end, 2000, "the lines were not copied")
  keys("ggviwd")
  keys("ggviw\"ay")
  vim.wait(200)
  t.eq("one two\nthree\n", t.read(copied), "deletes and named registers leave the clipboard alone")
end

function T.new_session_from_a_draft_streams_into_the_transcript()
  setup()
  t.match("No sessions yet", sidebar_text())
  vim.api.nvim_set_current_win(sidebar.window)
  keys("n")
  local view = chat.active()
  t.ok(view.draft, "n opens a draft")
  t.match("Write a prompt below", transcript())
  t.eq("", vim.wo[(chat.windows())].winbar, "the transcript has no header")
  t.match("new worktree", toolbar())
  t.match("code", toolbar())
  t.match("%%#AviWarn#auto%-edit%%%*", toolbar(), "the permission level is colour-coded")
  t.match("claude.* default model", toolbar(), "the agent and model are shown")
  send("hello")
  local id = active_id()
  settled(id)
  local text = transcript()
  t.eq("📌 hello", chat._pin(), "the first prompt is pinned")
  t.ok(not text:find("┃ hello", 1, true), "and not repeated in the transcript")
  t.match("Hello there", text)
  t.ok(not text:find("avi-title", 1, true))
  t.match("Friendly greeting", sidebar_text())
  local workspace = client.state.workspaces[session(id).workspace]
  t.match("\n   " .. workspace.slug, sidebar_text(), "the workspace slug is shown under its name")
  t.wait(function()
    return client.state.workspaces[workspace.id].branch:find("-friendly-greeting", 1, true)
  end, 3000, "the branch is renamed")
  t.eq("", buffer_text(chat.active().composer))
  t.match("Friendl", toolbar())
  t.match("avi/", toolbar(), "the toolbar shows the worktree branch")
  t.wait(function() return session(id).unread ~= true end, 3000, "viewing a session marks it read")
end

function T.tools_expand_and_collapse_and_prompts_can_be_jumped()
  setup()
  avi.new_session()
  send("TOOLS")
  local id = active_id()
  settled(id)
  local text = transcript()
  t.match("Explored  ls %-la", text)
  t.match("Agent  Explore: Explore the code  · 1 step", text)
  t.ok(not text:find("child says hi", 1, true), "subagent output is folded away")
  t.ok(not text:find("README.md", 1, true), "tool output is collapsed")
  local view = chat.active()
  local window = vim.fn.bufwinid(view.transcript)
  vim.api.nvim_set_current_win(window)
  local lines = vim.api.nvim_buf_get_lines(view.transcript, 0, -1, false)
  for index, line in ipairs(lines) do
    if line:find("Explored", 1, true) then vim.api.nvim_win_set_cursor(window, { index, 0 }) end
  end
  keys("<CR>")
  t.match("%$ ls %-la\n%s+README.md", transcript())
  keys("<CR>")
  t.ok(not transcript():find("README.md", 1, true))
  for index, line in ipairs(vim.api.nvim_buf_get_lines(view.transcript, 0, -1, false)) do
    if line:find("Agent  Explore", 1, true) then vim.api.nvim_win_set_cursor(window, { index, 0 }) end
  end
  keys("<CR>")
  t.match("Read  /x/y.lua", transcript())
  t.match("child says hi", transcript())
  chat.focus_composer()
  send("ECHO second")
  settled(id)
  vim.api.nvim_set_current_win(window)
  vim.api.nvim_win_set_cursor(window, { 1, 0 })
  keys("]]")
  t.match("┃ ECHO second", vim.api.nvim_get_current_line())
  keys("[[")
  t.eq("", vim.api.nvim_get_current_line(), "the first prompt's place, under the pin")
  t.eq("📌 TOOLS", chat._pin())
end

-- The lines under an "Answer" divider, and the last line that is faded (nil when nothing is).
local function answers()
  local view = chat.active()
  local marked, faded = {}, nil
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(view.transcript, -1, 0, -1, { details = true })) do
    local above = mark[4].virt_lines
    if above and above[1][1][1]:find("Answer", 1, true) then
      t.eq("AviAnswer", above[1][1][2])
      marked[#marked + 1] = vim.api.nvim_buf_get_lines(view.transcript, mark[2], mark[2] + 1, false)[1]
    elseif mark[4].hl_group == "AviFaded" then
      t.eq(0, mark[2], "fading starts at the top")
      faded = vim.api.nvim_buf_get_lines(view.transcript, mark[4].end_row, mark[4].end_row + 1, false)[1]
    end
  end
  return marked, faded
end

function T.the_final_answer_has_a_divider_and_what_led_to_it_is_faded()
  local _, fake = setup()
  t.defer(function() t.write(fake .. "/release", "1") end)
  avi.new_session()
  send("TOOLS")
  local id = active_id()
  settled(id)
  local marked, faded = answers()
  t.eq({ "All done" }, marked)
  t.eq("All done", faded, "the fade ends at the answer")
  t.ok(not transcript():find("━", 1, true), "the divider is not part of the text")

  local window = chat.windows()
  vim.api.nvim_set_current_win(window)
  keys("gg")
  vim.api.nvim_exec_autocmds("CursorMoved", { buffer = chat.active().transcript })
  t.eq(nil, select(2, answers()), "bright while the cursor is above the answer")
  vim.fn.search("All done")
  vim.api.nvim_exec_autocmds("CursorMoved", { buffer = chat.active().transcript })
  t.eq("All done", select(2, answers()), "faded again on the answer")

  send("HOLD")
  t.wait(function() return transcript():find("Holding") end)
  marked, faded = answers()
  t.eq({ "All done" }, marked, "no divider until the turn ends")
  t.eq(nil, faded, "nothing is faded while the agent works")
  t.write(fake .. "/release", "1")
  settled(id)
  marked, faded = answers()
  t.eq({ "All done", "Holding" }, marked, "earlier answers keep their divider")
  t.eq("Holding", faded)

  local buffer = chat.active().transcript
  local priorities = {}
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(buffer, -1, 0, -1, { details = true })) do
    local details = mark[4]
    if details.hl_group then priorities[details.hl_group] = details.priority end
  end
  for _, group in ipairs({ "AviUser", "AviUserBar" }) do
    t.eq(0xa6d5ff, vim.api.nvim_get_hl(0, { name = group, link = false }).fg)
  end
  t.eq(0xff79c6, vim.api.nvim_get_hl(0, { name = "AviPin", link = false }).fg, "the pinned prompt is pink")
  t.ok(priorities.AviUser > priorities.AviFaded, "the follow-up prompt stays bright")
  t.ok(priorities.AviUserBar > priorities.AviFaded, "the prompt bar stays bright")
  t.eq(0, vim.wo[chat._pin_window()].winblend, "the pinned prompt is opaque")
end

-- The row of the transcript window that the answer's first line is on.
local function answer_row()
  local window = chat.windows()
  local line
  for index, text in ipairs(vim.api.nvim_buf_get_lines(chat.active().transcript, 0, -1, false)) do
    if text == "The long answer" then line = index end
  end
  vim.cmd.redraw()
  local row = vim.fn.screenpos(window, line, 1).row
  return row > 0 and row - vim.fn.win_screenpos(window)[1] or nil, line
end

function T.a_long_answer_is_shown_from_its_start()
  local _, fake = setup()
  avi.new_session()
  send("LONG")
  local id = active_id()
  settled(id)
  local window = chat.windows()
  local row, line = answer_row()
  t.eq(2, row, "under the pinned prompt and the divider")
  t.eq(line, vim.api.nvim_win_get_cursor(window)[1])
  t.eq("The long answer", select(2, answers()))
  vim.wait(300)
  t.eq(2, (answer_row()), "and it stays there")

  -- Scrolled elsewhere when the turn ends: nothing moves.
  send("LONG HELD")
  t.wait(function() return session(id).agent == "active" end)
  vim.wait(200)
  vim.api.nvim_win_set_cursor(window, { 5, 0 })
  t.write(fake .. "/release", "1")
  settled(id)
  t.eq(5, vim.api.nvim_win_get_cursor(window)[1])
end

function T.an_answer_that_came_while_away_opens_at_its_start()
  local _, fake = setup()
  avi.new_session()
  send("LONG HELD")
  local id = active_id()
  t.wait(function() return session(id).agent == "active" end)
  local other = client.call("session_create", { workspace = session(id).workspace })
  client.poll()
  avi.open(other.session)
  avi.open(id)
  t.write(fake .. "/release", "1")
  settled(id)
  t.eq(2, (answer_row()), "a turn that was under way when it was opened")
  os.remove(fake .. "/release")
  send("LONG HELD")
  t.wait(function() return session(id).agent == "active" end)
  avi.open(other.session)
  t.write(fake .. "/release", "1")
  t.wait(function() return session(id).unread end)
  avi.open(id)
  vim.wait(300)
  t.eq(2, (answer_row()))
  avi.open(other.session)
  avi.open(id)
  vim.wait(300)
  t.eq(vim.api.nvim_buf_line_count(chat.active().transcript), vim.api.nvim_win_get_cursor((chat.windows()))[1],
    "once read, it opens at the end as before")
end

function T.delegated_work_is_live_navigable_and_scoped()
  local _, fake = setup()
  t.defer(function() t.write(fake .. "/release", "1") end)
  avi.new_session()
  send("DELEGATE")
  local id = active_id()
  t.wait(function() return sidebar_text():find("3 agents · 2 running") end)
  t.match("▸ 3 agents", sidebar_text(), "agents start folded, even in the open session while it works")
  t.ok(not sidebar_text():find("Review API"))
  t.ok(not transcript():find("Run test files"))
  local window, composer = chat.windows()
  type_prompt("Unsent prompt")
  keys("]a")
  t.eq(window, vim.api.nvim_get_current_win())
  t.match("Review API.*Check types.*Run tests", sidebar_text(), "going to an agent unfolds them")
  t.match("Check all endpoints", transcript())
  t.match("Reviewing now", transcript())
  t.ok(not transcript():find("Testing now"))
  t.eq(nil, chat._pin())
  t.match("Reply to main.*Working", vim.wo[composer].winbar)
  t.eq(chat.active().agent, sidebar.current().agent)
  vim.api.nvim_win_set_cursor(window, { 1, 0 })
  vim.fn.search("Check types")
  keys("go")
  t.match("Types look good", transcript())
  t.match("Review API.*Check types.*done.*q parent", toolbar())
  t.eq("", vim.wo[window].winbar, "a delegated chat also has no header")
  keys("q")
  t.match("Check types", vim.api.nvim_get_current_line())
  keys("[a")
  t.match("Testing now", transcript())
  t.match("Run test files", transcript())
  keys("]a")
  t.write(fake .. "/release", "1")
  settled(id)
  t.match("All endpoints checked", transcript())
  t.match("No issues", transcript())
  t.match("3 agents · 1 failed", sidebar_text())
  t.ok(not transcript():find("Review finished"))
  keys("gA")
  t.match("3  Run tests.*failed", buffer_text(vim.api.nvim_get_current_buf()))
  keys("3")
  t.wait(function() return transcript():find("Missing dependency") end)
  keys("q")
  t.match("Review finished", transcript())
  t.eq("📌 DELEGATE", chat._pin())
  t.eq("Unsent prompt", buffer_text(chat.active().composer))
  keys("<C-]>j<CR>")
  t.match("▸ 3 agents", sidebar_text())
  t.ok(not sidebar_text():find("Review API"))
  keys("<CR>j<CR>")
  t.match("Reviewing now", transcript())
  t.eq(id, chat.active().id)
  t.eq(1, #client.sessions_of(session(id).workspace))
end

function T.delegated_codex_agents_keep_the_parent_session_separate()
  setup({ provider = "codex" })
  avi.new_session()
  send("DELEGATE")
  local id = active_id()
  settled(id)
  t.eq("Parent finished", session(id).preview)
  t.ok(session(id).name ~= "Wrong title")
  t.match("Parent finished", transcript())
  t.ok(not transcript():find("Looks good"))
  t.match("▸ 2 agents", sidebar_text())
  keys("]a")
  t.match("2 agents.*Ada: Review code.*helper", sidebar_text())
  t.match("Explored  ls", transcript())
  t.match("Looks good", transcript())
  t.ok(not transcript():find("Parent finished"))
  t.eq(1, select(2, transcript():gsub("Looks good", "")))
  keys("]a")
  t.match("Agent stopped", transcript())
  keys("q")
  t.eq(nil, chat.active().agent)
end

function T.delegated_work_opens_from_another_session_in_the_workspace()
  setup()
  avi.new_session()
  send("TOOLS")
  local id = active_id()
  settled(id)
  local workspace = session(id).workspace
  local other = client.call("session_create", { workspace = workspace })
  client.poll()
  avi.open(other.session)
  t.eq(nil, client.transcripts[id])
  type_prompt("Keep this")
  keys("<Esc>")
  vim.api.nvim_set_current_win(sidebar.window)
  sidebar.draw(id)
  keys("j<CR>j")
  t.eq(session(id).delegates[1].id, sidebar.current().agent)
  keys("x")
  t.eq(sidebar.window, vim.api.nvim_get_current_win(), "x on an agent must not close its parent")
  keys("<CR>")
  t.eq(id, chat.active().id)
  t.match("child says hi", transcript())
  t.match("explored", transcript())
  t.eq("Keep this", buffer_text(chat._views[other.session].composer))
  t.eq(2, #client.sessions_of(workspace))
end

function T.approval_request_is_shown_and_answered_from_the_picker()
  setup({ permission = "ask" })
  avi.new_session()
  send("WRITE")
  local id = active_id()
  t.wait(function() return session(id) and #session(id).requests == 1 end)
  vim.wait(200)
  t.match("Approval needed: Write", transcript())
  t.match("written.txt", transcript())
  local _, composer = chat.windows()
  t.match("Approval needed", vim.wo[composer].winbar)
  t.match(" %? ", sidebar_text())
  chat._answer(chat.active())
  t.match("y  Allow once", buffer_text(vim.api.nvim_get_current_buf()))
  keys("y")
  settled(id)
  t.match("Wrote the file", transcript())
  t.ok(not transcript():find("Approval needed", 1, true))
  t.match("Write  written.txt  %+1", transcript())
end

function T.questions_and_plans_are_answered_in_floats()
  setup()
  avi.new_session()
  send("ASK")
  local id = active_id()
  t.wait(function() return session(id) and #session(id).requests == 1 end)
  vim.wait(200)
  t.match("%? Color: Red or blue%?", transcript())
  t.match("2%. Blue  — cool", transcript())
  chat._answer(chat.active())
  keys("2")
  settled(id)
  t.match("You chose Blue", transcript())
  t.match("→ Blue", transcript())

  chat.focus_composer()
  keys("<S-Tab>")
  t.eq("plan", session(id).mode)
  send("PLAN")
  t.wait(function() return #session(id).requests == 1 end)
  vim.wait(200)
  t.match("╭─ Plan  · awaiting review", transcript())
  t.match("│ 1%. Do the thing", transcript())
  t.match("Plan ready for review", transcript())
  send("more tests please")
  settled(id)
  t.match("Revising: Please revise the plan: more tests please", transcript())
  t.match("Plan  · revision requested", transcript())
end

function T.queue_is_visible_and_editable_while_the_agent_works()
  local _, fake = setup()
  avi.new_session()
  send("SLOW")
  local id = active_id()
  t.wait(function() return t.read(fake .. "/slow-started") end)
  send("ECHO queued one")
  send("ECHO queued two")
  vim.wait(200)
  t.eq(2, #session(id).queue)
  t.match("Queued %(2%)", transcript())
  t.match("1%. ECHO queued one", transcript())
  t.match("is working", transcript())
  local _, composer = chat.windows()
  t.match("2 queued", vim.wo[composer].winbar)
  client.call("queue_set", { session = id, queue = { { text = "ECHO only" } } })
  client.call("interrupt", { session = id })
  t.wait(function() return session(id).agent == "stopped" end)
  vim.wait(200)
  t.match("Interrupted", transcript())
  t.match("Queued %(1%)", transcript())
  t.match("<Leader>q  send one now", transcript())
end

function T.sidebar_groups_sorts_and_navigates()
  local repo = setup()
  local first = client.call("start", { directory = repo, text = "hello" })
  local other = t.repo()
  local second = client.call("start", { directory = other, text = "ASK" })
  t.wait(function() return session(second.session) and #session(second.session).requests == 1 end)
  t.wait(function() return session(first.session).agent == "done" end)
  client.poll()
  vim.wait(200)
  local text = sidebar_text()
  t.match(vim.pesc(vim.fn.fnamemodify(repo, ":~"):sub(1, 20)), text)
  t.match("✓ Friendly greeting ●", text, "done and unread")
  t.match("%? ASK", text)
  vim.api.nvim_set_current_win(sidebar.window)
  to_heading()
  keys("j")
  local row = sidebar.current()
  t.ok(row.workspace)
  keys("j")
  t.ok(sidebar.current().workspace ~= row.workspace, "j moves a whole entry at a time")
  keys("k")
  t.eq(row.workspace, sidebar.current().workspace)
  keys("<CR>")
  t.eq(row.session, active_id())
  -- A second session in the workspace is listed under it.
  local tab = client.call("session_create", { workspace = row.workspace, text = "ECHO tab" })
  t.wait(function() return session(tab.session) and session(tab.session).agent == "done" end)
  client.poll()
  vim.wait(200)
  t.match("└ ✓ ECHO tab", sidebar_text())
end

function T.attention_counts_workspaces_that_need_you_by_project()
  local repo = setup()
  t.eq({}, sidebar.attention())
  local beta = client.call("project_create", { directory = t.repo(), name = "beta" }).project
  local alpha = client.call("project_create", { directory = repo, name = "Alpha" }).project
  -- A workspace is done once its session is as given.
  local function start(project, text, agent, unread)
    local started = client.call("start", { project = project, text = text, worktree = false })
    t.wait(function()
      local one = session(started.session)
      return one and (agent == "asks" and #one.requests == 1 or one.agent == agent)
    end, 10000, text .. " did not get there")
    client.call("session_update", { session = started.session, fields = { unread = unread } })
    client.poll()
    return started
  end
  start(alpha, "ASK", "asks", false)
  local finished = start(alpha, "ECHO finished", "done", true)
  local failed = start(beta, "FAIL", "failed", false)
  start(beta, "ECHO idle", "done", false)
  t.eq({ { name = "Alpha", count = 2 }, { name = "beta", count = 1 } }, sidebar.attention())
  -- Two unread sessions are still one workspace.
  local tab = client.call("session_create", { workspace = finished.workspace, text = "ECHO tab" })
  t.wait(function() return session(tab.session) and session(tab.session).agent == "done" end)
  t.eq({ { name = "Alpha", count = 2 }, { name = "beta", count = 1 } }, sidebar.attention())
  t.ok(client.call("archive", { workspace = failed.workspace, force = true }))
  client.poll()
  t.ok(client.state.workspaces[failed.workspace].archived_at)
  t.eq({ { name = "Alpha", count = 2 } }, sidebar.attention())
end

function T.attention_counts_chats_by_agent()
  setup()
  local function start(text, agent, unread)
    local id = client.call("start", { chat = true, provider = "claude", text = text }).session
    t.wait(function()
      local one = session(id)
      return one and (agent == "asks" and #one.requests == 1 or one.agent == agent)
    end, 10000, text .. " did not get there")
    client.call("session_update", { session = id, fields = { unread = unread } })
    client.poll()
  end
  start("ECHO read", "done", false)
  start("FAIL", "failed", false) -- its row does not show this either
  t.eq({}, sidebar.attention())
  start("ASK", "asks", false)
  start("ECHO unread", "done", true)
  t.eq({ { name = "Claude", count = 2 } }, sidebar.attention())
end

-- Put the sidebar cursor on a session's row, in the pinned list or under its workspace.
local function sidebar_cursor(id, pinned)
  vim.api.nvim_set_current_win(sidebar.window)
  t.wait(function()
    for row, entry in pairs(sidebar.rows()) do
      if entry.session == id and (entry.pinned or false) == pinned then
        vim.api.nvim_win_set_cursor(sidebar.window, { row, 0 })
        return true
      end
    end
  end, 3000, "the session has a row")
end

local function pinned_rows()
  local found = {}
  for row = 1, vim.api.nvim_buf_line_count(sidebar.buffer) do
    local entry = sidebar.rows()[row]
    if entry and entry.pinned then found[#found + 1] = entry.session end
  end
  return found
end

function T.pinned_sessions_are_listed_above_the_projects_and_stay_in_their_workspace()
  local repo = setup()
  local first = client.call("start", { directory = repo, text = "ECHO one" })
  settled(first.session)
  local tab = client.call("session_create", { workspace = first.workspace, text = "ECHO tab" })
  settled(tab.session)
  local other = client.call("start", { directory = t.repo(), text = "ECHO other" })
  settled(other.session)
  t.ok(not sidebar_text():find("Pinned", 1, true), "no heading without pins")

  sidebar_cursor(tab.session, false)
  keys("P")
  t.wait(function() return #pinned_rows() == 1 end, 3000, "P pins the session")
  t.eq(false, sidebar.current().pinned or false, "the cursor stays in the workspace")
  sidebar_cursor(other.session, false)
  keys("P")
  t.wait(function() return #pinned_rows() == 2 end, 3000, "sessions of any project can be pinned")
  t.match("\n\nPinned\n ✓ ECHO [^\n]*\n ✓ ECHO [^\n]*\n\n", sidebar_text())
  t.match("└ ✓ ECHO tab", sidebar_text(), "the session is still under its workspace")

  -- Opening from the pinned list keeps the cursor there.
  sidebar_cursor(tab.session, true)
  keys("<CR>")
  t.eq(tab.session, active_id())
  t.eq(true, sidebar.current().pinned, "the cursor stays in the pinned list")

  -- Unpinning from the pinned list moves the cursor to the session's own row.
  sidebar_cursor(tab.session, true)
  keys("P")
  t.wait(function() return #pinned_rows() == 1 end, 3000, "P unpins the session")
  t.eq(tab.session, sidebar.current().session)
  t.eq({ other.session }, pinned_rows())
end

-- The rows marked as open, top to bottom: the text of each, and its coloured name.
local function open_rows()
  local namespace = vim.api.nvim_get_namespaces()["avi-sidebar"]
  local found, names = {}, {}
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(sidebar.buffer, namespace, 0, -1, { details = true })) do
    local details = mark[4]
    t.ok(details.line_hl_group ~= "CursorLine", "only the cursor has the cursor's band")
    if details.virt_text then
      t.eq({ { "▌", "AviOpen" } }, details.virt_text)
      t.eq(0, mark[3], "the bar is at the left edge")
      found[#found + 1] = vim.api.nvim_buf_get_lines(sidebar.buffer, mark[2], mark[2] + 1, false)[1]
    elseif details.hl_group == "AviOpen" then
      names[#names + 1] = vim.api.nvim_buf_get_text(sidebar.buffer, mark[2], mark[3], mark[2], details.end_col, {})[1]
    end
  end
  return found, names
end

function T.the_open_session_is_marked_on_both_of_its_lines()
  local repo = setup()
  local first = client.call("start", { directory = repo, text = "ECHO one" })
  settled(first.session)
  local second = client.call("start", { directory = repo, text = "ECHO two" })
  settled(second.session)
  t.eq({}, (open_rows()), "nothing is open yet")
  for _, opened in ipairs({ first, second }) do
    avi.open(opened.session)
    local lines, names = open_rows()
    t.eq(2, #lines)
    t.match(vim.pesc(session(opened.session).name), lines[1])
    t.match("^   " .. vim.pesc(client.state.workspaces[opened.workspace].slug), lines[2])
    t.eq({ session(opened.session).name }, names)
  end
end

function T.an_open_session_is_marked_where_it_is_pinned_and_under_its_workspace()
  local repo = setup()
  local first = client.call("start", { directory = repo, text = "ECHO one" })
  settled(first.session)
  local tab = client.call("session_create", { workspace = first.workspace, text = "ECHO tab" })
  settled(tab.session)
  client.call("session_update", { session = tab.session, fields = { pinned = true } })
  t.wait(function() return #pinned_rows() == 1 end)
  avi.open(tab.session)
  local lines, names = open_rows()
  t.eq(2, #lines, "not the workspace, which has another session")
  t.match("^ ✓ ECHO tab", lines[1])
  t.match("^   └ ✓ ECHO tab", lines[2])
  t.eq({ "ECHO tab", "ECHO tab" }, names)
end

function T.an_open_agent_is_marked_instead_of_its_session()
  setup()
  avi.new_session()
  send("TOOLS")
  local id = active_id()
  settled(id)
  t.eq(2, #open_rows(), "the session")
  keys("]a")
  local lines, names = open_rows()
  t.eq(1, #lines)
  t.match("^   +└ ", lines[1])
  t.eq(1, #names)
  t.ok(vim.endswith(lines[1], " " .. names[1]), "the agent's label is coloured, not its icon")
end

function T.the_block_cursor_does_not_cover_the_open_sessions_bar()
  local repo = setup()
  local first = client.call("start", { directory = repo, text = "ECHO one" })
  settled(first.session)
  local second = client.call("start", { directory = repo, text = "ECHO two" })
  settled(second.session)
  avi.open(first.session)
  local usual = vim.o.guicursor
  local function hidden() return vim.o.guicursor:find("AviNoCursor", 1, true) ~= nil end
  local function to_session(id)
    to_row(function(row) return row.session == id end)
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = sidebar.buffer })
  end
  sidebar.draw(first.session)
  t.ok(not hidden(), "the cursor is in the chat")
  vim.api.nvim_set_current_win(sidebar.window)
  t.ok(hidden(), "on the open session")
  to_session(second.session)
  t.eq(usual, vim.o.guicursor, "on another session")
  to_session(first.session)
  t.ok(hidden(), "back on the open session")
  sidebar.selected = second.session
  sidebar.draw()
  t.eq(usual, vim.o.guicursor, "another session was opened")
  sidebar.selected = first.session
  sidebar.draw()
  t.ok(hidden())
  vim.api.nvim_set_current_win((chat.windows()))
  t.eq(usual, vim.o.guicursor, "every other window has its cursor")
  t.defer(function() vim.o.guicursor = usual end)
  vim.o.guicursor = ""
  vim.api.nvim_set_current_win(sidebar.window)
  t.eq("", vim.o.guicursor, "Neovim would not bring the cursor back")
end

function T.the_open_chats_row_is_marked()
  setup()
  sidebar.selected = "dot"
  sidebar.draw()
  local lines, names = open_rows()
  t.eq(1, #lines)
  t.match("^ ◇ Dot", lines[1])
  t.eq({ "Dot" }, names)
end

function T.a_workspace_with_several_sessions_is_not_pinned_itself()
  local repo = setup()
  local first = client.call("start", { directory = repo, text = "ECHO one" })
  settled(first.session)
  settled(client.call("session_create", { workspace = first.workspace, text = "ECHO tab" }).session)
  vim.api.nvim_set_current_win(sidebar.window)
  sidebar.draw(first.workspace)
  t.eq(nil, sidebar.current().session)
  keys("P")
  vim.wait(200)
  t.eq({}, pinned_rows())
end

function T.pins_of_archived_workspaces_show_only_with_the_archived_ones()
  local repo = setup()
  local first = client.call("start", { directory = repo, text = "ECHO one" })
  settled(first.session)
  client.call("session_update", { session = first.session, fields = { pinned = true } })
  t.wait(function() return #pinned_rows() == 1 end)
  client.call("archive", { workspace = first.workspace, force = true })
  t.wait(function() return #pinned_rows() == 0 end, 5000, "archiving hides the pin")
  vim.api.nvim_set_current_win(sidebar.window)
  keys("za")
  t.eq({ first.session }, pinned_rows(), "the pin is kept")
end

-- Open the changes float and put the cursor of its diff on a line of `path`.
local function diff_cursor(view, path, text)
  for index, file in ipairs(view.files) do
    if file.path == path then vim.api.nvim_win_set_cursor(view.tree_window, { view.file_rows[index], 0 }) end
  end
  vim.api.nvim_exec_autocmds("CursorMoved", { buffer = view.tree_buffer })
  vim.api.nvim_set_current_win(view.diff_window)
  for index, line in ipairs(vim.api.nvim_buf_get_lines(view.diff_buffer, 0, -1, false)) do
    if line == text then
      vim.api.nvim_win_set_cursor(view.diff_window, { index, 0 })
      return index
    end
  end
  error("no line " .. text .. " in the diff of " .. path)
end

function T.changes_view_lists_files_and_drives_git()
  setup()
  avi.new_session()
  send("COMMIT")
  local id = active_id()
  settled(id)
  local workspace = client.state.workspaces[session(id).workspace]
  t.write(workspace.dir .. "/src/app.lua", "local a = 2\nreturn a\n")
  t.write(workspace.dir .. "/notes.txt", "note\n")
  local origin = vim.api.nvim_get_current_win()
  avi.changes()
  local view = changes._views[workspace.id]
  local text = buffer_text(view.tree_buffer)
  t.match("avi/" .. workspace.slug, text)
  t.match("→  main", text)
  t.match("3 files  %+3 −1", text)
  t.match("\n src/\n   M app.lua +%+1 −1\n A feature.txt +%+1 −0\n A notes.txt", text)
  t.eq("local a = 1\nlocal a = 2\nreturn a", buffer_text(view.diff_buffer), "the first file's code, without diff markers")
  keys("j")
  t.eq("feature", buffer_text(view.diff_buffer), "moving in the tree changes the diff")
  keys("]f")
  t.eq("note", buffer_text(view.diff_buffer))
  local row = diff_cursor(view, "src/app.lua", "local a = 2")
  t.eq({ "src/app.lua", 1 }, { changes.locate(view, row) })
  keys("b")
  text = buffer_text(view.tree_buffer)
  t.match("2 files", text)
  t.match("uncommitted changes", text)
  t.ok(not text:find("feature.txt", 1, true))
  keys("q")
  t.eq(origin, vim.api.nvim_get_current_win(), "q returns to where you were")
  t.eq(nil, view.tree_window)
  -- Enter on a diff line opens the file at that line.
  avi.changes()
  diff_cursor(view, "src/app.lua", "return a")
  local opened = opened_in_ide()
  keys("<CR>")
  t.eq({ { directory = workspace.dir, file = workspace.dir .. "/src/app.lua", line = 2 } }, opened)
  t.eq(nil, view.tree_window, "opening a file closes the float")
end

function T.changes_float_closes_when_focus_leaves_but_not_for_a_picker()
  setup()
  avi.new_session()
  send("COMMIT")
  local id = active_id()
  settled(id)
  local workspace = client.state.workspaces[session(id).workspace]
  avi.changes()
  local view = changes._views[workspace.id]
  keys("p")
  vim.wait(50)
  t.match("Ask the agent", buffer_text(vim.api.nvim_get_current_buf()))
  keys("q")
  vim.wait(50)
  t.eq(view.tree_window, vim.api.nvim_get_current_win(), "a picker gives focus back to the float")
  keys("p")
  local menu = vim.api.nvim_get_current_win()
  vim.api.nvim_set_current_win(view.diff_window)
  t.wait(function() return not vim.api.nvim_win_is_valid(menu) end)
  t.eq(view.diff_window, vim.api.nvim_get_current_win(), "leaving the pull request menu keeps focus in the diff")
  vim.api.nvim_set_current_win(sidebar.window)
  t.wait(function() return view.tree_window == nil end, 1000, "the float stayed open")
  t.eq(sidebar.window, vim.api.nvim_get_current_win())
  avi.changes()
  vim.api.nvim_win_close(view.diff_window, true)
  t.wait(function() return view.tree_window == nil end, 1000, "one pane was left behind")
end

function T.changes_view_shows_renames_binaries_and_an_empty_result()
  setup()
  avi.new_session()
  send("COMMIT")
  local id = active_id()
  settled(id)
  local workspace = client.state.workspaces[session(id).workspace]
  local long = string.rep("line\n", 20)
  t.write(workspace.dir .. "/a [1].txt", long)
  t.sh(workspace.dir, "git add -A && git commit -q -m y")
  t.sh(workspace.dir, "git mv 'a [1].txt' b.txt")
  t.write(workspace.dir .. "/b.txt", long .. "more\n")
  t.write(workspace.dir .. "/c.bin", "a\0b")
  avi.changes()
  local view = changes._views[workspace.id]
  keys("b")
  t.eq("b.txt", view.files[1].path)
  t.eq("a [1].txt", view.files[1].from)
  t.eq("line\nline\nline\nmore", buffer_text(view.diff_buffer):gsub("^\n", ""), "only what changed since the rename")
  keys("j")
  t.eq("Binary file, not shown", view.rows[1].label)
  keys("t")
  t.eq("Binary file, not shown", view.rows[1].label, "side by side there is nothing to lay out either")
  keys("t")
  t.sh(workspace.dir, "git add -A && git commit -q -m z && git mv b.txt d.txt")
  keys("r")
  t.eq("Renamed from b.txt, content unchanged", view.rows[1].label)
  t.sh(workspace.dir, "git commit -q -m r")
  keys("r")
  t.match("No changes", buffer_text(view.tree_buffer))
  t.eq("No changes.", view.rows[1].label)
  keys("jk]fex") -- nothing is selected, so nothing happens
  t.ok(view.tree_window)
end

function T.unified_diff_groups_removed_before_added_lines_and_numbers_them()
  local unified, sidebyside = require("avi.ui.unified"), require("avi.ui.sidebyside")
  local lines, rows = unified.lines(sidebyside.parse({
    "diff --git a/a.txt b/a.txt", "--- a/a.txt", "+++ b/a.txt",
    "@@ -3,4 +3,5 @@ function x()", " keep", "-old one", "-old two", "+new one", "+new two", "+new three", " tail",
    "@@ -20,2 +21,1 @@", " a", "-gone",
  }), { path = "a.txt" })
  t.eq({ "", "keep", "old one", "old two", "new one", "new two", "new three", "tail", "", "a", "gone" }, lines)
  t.eq("⋯ function x()", rows[1].label)
  local numbers = {}
  for index, row in ipairs(rows) do numbers[index] = { row.old or 0, row.new or 0, row.target } end
  t.eq({ { 0, 0, 3 }, { 3, 3, 3 }, { 4, 0, 4 }, { 5, 0, 4 }, { 0, 4, 4 }, { 0, 5, 5 }, { 0, 6, 6 }, { 6, 7, 7 },
    { 0, 0, 21 }, { 20, 21, 21 }, { 21, 0, 22 } }, numbers)
end

function T.changes_view_does_not_commit_or_push_someone_elses_code()
  local repo = setup()
  local origin = t.tmp()
  t.sh(origin, "git init -q --bare")
  t.sh(repo, "git remote add origin " .. origin)
  local head = t.sh(repo, "git rev-parse HEAD")
  local started = client.call("start", { directory = repo, text = "ECHO go", untrusted = true, checkout = { detach = head } })
  t.wait(function() return session(started.session) and session(started.session).agent == "done" end)
  local workspace = client.state.workspaces[started.workspace]
  t.write(workspace.dir .. "/notes.txt", "note\n")
  local said, notify = {}, vim.notify
  t.defer(function() vim.notify = notify end)
  avi.open(started.session)
  avi.changes()
  vim.notify = function(message) said[#said + 1] = message end
  keys("c")
  keys("P")
  vim.wait(300)
  local refusal = "This workspace holds someone else's code, so avi does not commit or push from it."
  t.eq({ refusal, refusal }, said)
  t.ok(changes._views[workspace.id].tree_window, "no picker took over from the float")
  t.eq(head, t.sh(workspace.dir, "git rev-parse HEAD"))
  t.eq("", t.sh(origin, "git for-each-ref"))
end

-- Open a workspace that holds someone else's code, and collect what avi says.
local function open_theirs(repo, sha)
  local started = client.call("start", { directory = repo, text = "ECHO go", untrusted = true, checkout = { detach = sha } })
  t.wait(function() return session(started.session) and session(started.session).agent == "done" end)
  local said, notify = {}, vim.notify
  t.defer(function() vim.notify = notify end)
  avi.open(started.session)
  vim.notify = function(message) said[#said + 1] = message end
  return client.state.workspaces[started.workspace], started.session, said
end

local theirs_question = "This file is from someone else's pull request. Your editor's language tools may run code from it. Open it?"

-- The title of the list that has the cursor, if one does.
local function asking()
  if not vim.w.avi_picker then return nil end
  return vim.trim(vim.api.nvim_win_get_config(0).title[1][1])
end

function T.a_file_of_someone_elses_code_is_opened_only_after_asking_once()
  local repo = setup()
  local workspace = open_theirs(repo, t.sh(repo, "git rev-parse HEAD"))
  local file, readme = workspace.dir .. "/src/app.lua", workspace.dir .. "/README.md"
  -- The IDE itself asks too, however it is reached.
  avi.ide({ directory = workspace.dir })
  t.eq(theirs_question, asking())
  keys("n")
  vim.wait(100)
  local opened = opened_in_ide()
  avi.edit(file)
  t.eq(theirs_question, asking())
  keys("n")
  vim.wait(100)
  t.eq({}, opened, "no opens nothing")

  -- Explore and both keys of the changes pane ask as well.
  local pane = avi.explore("files")
  t.match("src/app.lua", buffer_text(pane.list))
  keys("<CR>")
  t.wait(function() return asking() == theirs_question end, 2000, "Explore did not ask")
  keys("n")
  vim.wait(100)
  t.write(file, "local a = 2\nreturn a\n")
  for _, key in ipairs({ "e", "<CR>" }) do
    avi.changes()
    diff_cursor(changes._views[workspace.id], "src/app.lua", "local a = 2")
    keys(key)
    t.wait(function() return asking() == theirs_question end, 2000, key .. " did not ask")
    keys("n")
    vim.wait(100)
  end
  t.eq({}, opened)

  avi.edit(file, 2)
  keys("y")
  t.wait(function() return #opened == 1 end, 2000, "yes did not open it")
  t.eq({ file, 2 }, { opened[1].file, opened[1].line })
  avi.edit(readme)
  t.eq(nil, asking(), "this workspace was agreed to")
  t.eq(readme, opened[2] and opened[2].file)

  local other = open_theirs(repo, t.sh(repo, "git rev-parse HEAD"))
  avi.edit(other.dir .. "/README.md")
  t.eq(theirs_question, asking(), "another one was not")
  keys("n")
  vim.wait(100)
  t.eq(2, #opened)
end

function T.a_file_of_an_ordinary_workspace_opens_without_a_question()
  local repo = setup()
  open_theirs(repo, t.sh(repo, "git rev-parse HEAD"))
  avi.new_session()
  send("ECHO go")
  local id = active_id()
  settled(id)
  local opened = opened_in_ide()
  for index, file in ipairs({ client.state.workspaces[session(id).workspace].dir .. "/README.md", repo .. "/README.md" }) do
    avi.edit(file)
    t.eq(nil, asking())
    t.eq(file, opened[index] and opened[index].file)
  end
end

function T.changes_view_commits_and_pushes_an_ordinary_workspace()
  local repo = setup()
  local origin = t.tmp()
  t.sh(origin, "git init -q --bare")
  t.sh(repo, "git remote add origin " .. origin)
  avi.new_session()
  send("ECHO go")
  local id = active_id()
  settled(id)
  local workspace = client.state.workspaces[session(id).workspace]
  local before = t.sh(workspace.dir, "git rev-parse HEAD")
  t.write(workspace.dir .. "/notes.txt", "note\n")
  local input = vim.ui.input
  t.defer(function() vim.ui.input = input end)
  vim.ui.input = function(_, callback) callback("Add notes") end
  avi.changes()
  keys("c")
  keys("1")
  t.wait(function() return t.sh(workspace.dir, "git rev-parse HEAD") ~= before end, 5000, "nothing was committed")
  t.eq("Add notes", t.sh(workspace.dir, "git log -1 --format=%s"))
  t.eq("notes.txt", t.sh(workspace.dir, "git show --format= --name-only HEAD"))
  t.wait(function() return vim.api.nvim_get_current_win() == changes._views[workspace.id].tree_window end)
  keys("P")
  local branch = t.sh(workspace.dir, "git branch --show-current")
  t.wait(function() return t.sh(origin, "git for-each-ref") ~= "" end, 5000, "nothing was pushed")
  t.eq(t.sh(workspace.dir, "git rev-parse HEAD") .. " refs/heads/" .. branch,
    t.sh(origin, "git for-each-ref --format='%(objectname) %(refname)'"))
end

function T.discarding_a_change_to_someone_elses_code_runs_no_hooks()
  local repo = setup()
  local sha, marker = t.commit_with_hooks(repo)
  local workspace = open_theirs(repo, sha)
  t.write(workspace.dir .. "/src/app.lua", "local a = 2\nreturn a\n")
  avi.changes()
  diff_cursor(changes._views[workspace.id], "src/app.lua", "local a = 2")
  keys("x")
  keys("y")
  t.wait(function() return t.read(workspace.dir .. "/src/app.lua") == "local a = 1\nreturn a\n" end)
  vim.wait(300)
  t.eq(nil, t.read(marker))
  t.write(workspace.dir .. "/src/app.lua", "local a = 2\nreturn a\n")
  t.sh(workspace.dir, "git checkout HEAD -- src/app.lua")
  t.match("post%-checkout", t.read(marker), "git runs the hook otherwise")
end

function T.the_agent_is_not_asked_to_merge_or_push_someone_elses_code()
  local repo = setup()
  local workspace, id, said = open_theirs(repo, t.sh(repo, "git rev-parse HEAD"))
  local refusal = "This workspace holds someone else's code, so avi does not commit or push from it."
  local turns = #vim.tbl_filter(function(item) return item.type == "user" end, daemon._transcript(id).items)
  local opened, open = nil, vim.ui.open
  t.defer(function() vim.ui.open = open end)
  vim.ui.open = function(url) opened = url end
  local function refused(how)
    t.wait(function() return #said > 0 end, 2000, how .. " said nothing")
    vim.wait(100)
    t.eq({ refusal }, said, how)
    table.remove(said)
  end
  avi.changes()
  keys("S")
  refused("S")
  keys("p")
  keys("1")
  refused("creating a pull request")
  keys("q")
  daemon._state().workspaces[workspace.id].pr = { url = "https://example.com/1", number = 1, state = "open" }
  client.state.workspaces[workspace.id].pr = { url = "https://example.com/1", number = 1, state = "open" }
  vim.api.nvim_set_current_win(sidebar.window)
  sidebar.draw(id)
  keys("p")
  keys("2")
  refused("merging a pull request from the sidebar")
  keys("p")
  keys("1")
  t.wait(function() return opened end)
  t.eq("https://example.com/1", opened)
  t.eq(turns, #vim.tbl_filter(function(item) return item.type == "user" end, daemon._transcript(id).items))
end

function T.the_permission_key_skips_full_auto_for_someone_elses_code()
  local repo = setup()
  local _, id, said = open_theirs(repo, t.sh(repo, "git rev-parse HEAD"))
  local function levels()
    vim.api.nvim_set_current_win(vim.fn.bufwinid(chat.active().composer))
    vim.cmd.stopinsert()
    local seen = { session(id).permission }
    for _ = 1, 3 do
      keys("<Space>P")
      client.poll()
      seen[#seen + 1] = session(id).permission
    end
    return seen
  end
  t.eq({ "edits", "ask", "edits", "ask" }, levels())
  t.eq({}, said)
  id = client.call("start", { directory = repo, text = "ECHO go" }).session
  settled(id)
  avi.open(id)
  t.eq({ "ask", "edits", "auto", "ask" }, levels())
end

function T.quoting_a_diff_puts_it_in_the_composer()
  setup()
  avi.new_session()
  send("COMMIT")
  local id = active_id()
  settled(id)
  local workspace = client.state.workspaces[session(id).workspace]
  t.write(workspace.dir .. "/src/app.lua", "local a = 2\nreturn a\n")
  avi.changes()
  local view = changes._views[workspace.id]
  diff_cursor(view, "src/app.lua", "local a = 1")
  keys("Vjgq")
  local composer = buffer_text(chat.active().composer)
  t.match("src/app.lua:1\n> %-local a = 1\n> %+local a = 2\n", composer)
  vim.wait(50)
  t.eq(chat.active().composer, vim.api.nvim_get_current_buf(), "the composer keeps the focus")
  -- Side by side both versions share a row.
  vim.api.nvim_buf_set_lines(chat.active().composer, 0, -1, false, {})
  vim.cmd.stopinsert()
  avi.changes()
  keys("t<Tab>G")
  keys("kVgq")
  t.match("src/app.lua:1\n> %-local a = 1\n> %+local a = 2\n", buffer_text(chat.active().composer))
end

function T.reopening_shows_the_saved_conversation()
  local repo = setup()
  avi.new_session()
  send("hello")
  local id = active_id()
  settled(id)
  local other = client.call("start", { directory = repo, text = "ECHO other" })
  t.wait(function() return session(other.session) and session(other.session).agent == "done" end)
  avi.open(other.session)
  vim.wait(200)
  t.match("PROMPT%[ECHO other%]", transcript())
  t.ok(not transcript():find("Hello there", 1, true))
  avi.open(id)
  vim.wait(200)
  t.match("Hello there", transcript())
  t.eq("📌 hello", chat._pin())
end

-- Regression tests from review ---------------------------------------------------

local function transcript_window() return vim.fn.bufwinid(chat.active().transcript) end

function T.question_and_todo_text_with_newlines_render()
  setup()
  avi.new_session()
  send("ASKNL")
  local id = active_id()
  t.wait(function() return session(id) and #session(id).requests == 1 end)
  vim.wait(300)
  t.match("Which approach", transcript())
  t.match("A keeps the API", transcript())
  t.match("The agent has a question", transcript())
  chat._answer(chat.active())
  keys("1")
  settled(id)
  t.match("\nok\n", transcript())

  avi.new_session()
  send("TODONL")
  t.wait(function() return chat.active().id and transcript():find("Working on it", 1, true) end)
  vim.wait(300)
  t.match("Tasks", transcript())
  t.match("First with detail", transcript())
  t.match("is working", transcript())
end

function T.explore_pane_finds_files_and_text_and_opens_the_match()
  local repo = setup()
  t.write(repo .. "/src/other.lua", "-- untracked\n\nlocal Needle = 2\n")
  local function query(pane, text)
    vim.api.nvim_buf_set_lines(pane.prompt, 0, -1, false, { text })
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = pane.prompt })
  end
  vim.api.nvim_set_current_win(sidebar.window)
  keys("f")
  t.ok(vim.api.nvim_win_get_config(0).relative ~= "", "f opens the pane")
  keys("<Esc>")
  vim.wait(50)
  t.eq(sidebar.window, vim.api.nvim_get_current_win(), "Esc returns to the sidebar")

  local pane = avi.explore("files")
  t.match("src/app.lua", buffer_text(pane.list))
  query(pane, "othr")
  t.eq("  src/other.lua", buffer_text(pane.list), "file names are matched fuzzily")
  t.match("local Needle = 2", buffer_text(pane.preview))
  keys("<Tab>")
  t.wait(function() return buffer_text(pane.list):find("No matches", 1, true) end, 3000,
    "Tab searches the text of the files for the same query")
  query(pane, "n")
  t.match("two characters", buffer_text(pane.list))
  query(pane, "needle")
  t.wait(function() return buffer_text(pane.list):find("src/other.lua:3  local Needle = 2", 1, true) end, 3000,
    "text search finds the line, ignoring case")
  query(pane, "needlE")
  t.wait(function() return buffer_text(pane.list):find("No matches", 1, true) end, 3000,
    "a capital letter makes the search case-sensitive")
  query(pane, "Needle")
  t.wait(function() return buffer_text(pane.list):find("other.lua:3", 1, true) end)
  local opened = opened_in_ide()
  keys("<CR>")
  t.wait(function() return #opened > 0 end, 3000, "Enter opens the file")
  t.eq({ { directory = repo, file = repo .. "/src/other.lua", line = 3 } }, opened, "at the matching line")
end

function T.cancelling_the_command_palette_returns_to_where_you_were()
  setup()
  avi.new_session()
  send("ECHO a")
  local id = active_id()
  settled(id)
  chat.focus_composer()
  vim.cmd.stopinsert()
  local _, composer = chat.windows()
  keys("<C-p>")
  vim.wait(50)
  t.ok(vim.api.nvim_win_get_config(0).relative ~= "", "the palette is open")
  keys("<Esc>")
  vim.wait(100)
  t.eq(composer, vim.api.nvim_get_current_win(), "focus returns to the composer")
end

function T.palette_action_applies_to_the_open_session_not_the_sidebar_cursor()
  local repo = setup()
  local other = client.call("start", { directory = repo, text = "ECHO other" })
  t.wait(function() return session(other.session) and session(other.session).agent == "done" end)
  avi.new_session()
  send("ECHO mine")
  local id = active_id()
  settled(id)
  vim.api.nvim_set_current_win(sidebar.window)
  for row, entry in pairs(sidebar.rows()) do
    if entry.workspace == other.workspace then
      vim.api.nvim_win_set_cursor(sidebar.window, { row, 0 })
      break
    end
  end
  chat.focus_composer()
  vim.cmd.stopinsert()
  keys("<C-p>")
  vim.wait(50)
  keys("iChanges: diff")
  vim.api.nvim_exec_autocmds("TextChanged", { buffer = vim.api.nvim_get_current_buf() })
  keys("<CR>")
  vim.wait(300)
  t.ok(changes._views[session(id).workspace], "Changes opened for the workspace of the open session")
  t.ok(not changes._views[other.workspace])
end

function T.queue_picker_does_not_resurrect_a_message_that_was_already_sent()
  local _, fake = setup()
  avi.new_session()
  send("HOLD")
  local id = active_id()
  t.wait(function() return t.read(fake .. "/hold-started") end)
  send("SLOW two")
  send("ECHO three")
  vim.wait(200)
  t.eq(2, #session(id).queue)
  chat.focus_composer()
  vim.cmd.stopinsert()
  keys("<Space>q")
  vim.wait(100)
  t.match("2%. ECHO three", buffer_text(vim.api.nvim_get_current_buf()))
  t.write(fake .. "/release", "1")
  t.wait(function() return t.read(fake .. "/slow-started") end)
  t.wait(function() return #session(id).queue == 1 end)
  keys("jd")
  vim.wait(300)
  t.eq({}, session(id).queue, "nothing may come back")
end

function T.diff_rows_locate_non_ascii_files()
  setup()
  avi.new_session()
  send("COMMIT")
  local id = active_id()
  settled(id)
  local workspace = client.state.workspaces[session(id).workspace]
  t.write(workspace.dir .. "/zoë.txt", "one\n")
  t.sh(workspace.dir, "git add -A && git commit -q -m y")
  avi.changes()
  local view = changes._views[workspace.id]
  t.eq({ "zoë.txt", 1 }, { changes.locate(view, diff_cursor(view, "zoë.txt", "one")) })
end

function T.a_github_sign_in_problem_is_shown_with_what_to_do()
  setup()
  avi.new_session()
  send("ECHO hi")
  local id = active_id()
  settled(id)
  local workspace = client.state.workspaces[session(id).workspace]
  sidebar.draw()
  t.ok(not sidebar_text():find("gh sign-in", 1, true))
  avi.changes()
  local view = changes._views[workspace.id]
  workspace.pr_error = "GitHub sign-in needed"
  sidebar.draw()
  changes.on_state()
  t.match("gh sign%-in", sidebar_text())
  t.match("GitHub sign%-in needed\n run `gh auth login`", buffer_text(view.tree_buffer))
  changes.pull_request(workspace.id)
  local title = vim.api.nvim_win_get_config(0).title
  t.eq(" GitHub sign-in needed: run `gh auth login` ", title and title[1][1])
  keys("<Esc>")
end

function T.changes_header_is_fresh_after_refresh()
  setup()
  avi.new_session()
  send("COMMIT")
  local id = active_id()
  settled(id)
  local workspace = client.state.workspaces[session(id).workspace]
  t.wait(function() return (client.state.workspaces[workspace.id].git or {}).ahead == 1 end)
  avi.changes()
  local view = changes._views[workspace.id]
  t.match("↑1 ↓0", buffer_text(view.tree_buffer))
  t.write(workspace.dir .. "/more.txt", "more\n")
  t.sh(workspace.dir, "git add -A && git commit -q -m more")
  keys("r")
  t.wait(function() return buffer_text(view.tree_buffer):find("↑2 ↓0", 1, true) end, 3000, "the header never caught up")
end

function T.transcript_shows_the_whole_request_when_it_arrives()
  setup({ permission = "ask" })
  avi.new_session()
  send("ECHO first")
  local id = active_id()
  settled(id)
  send("WRITE")
  t.wait(function() return #session(id).requests == 1 end)
  vim.wait(300)
  t.match("Approval needed: Write", transcript())
  local cursor = vim.api.nvim_win_get_cursor(transcript_window())[1]
  local count = vim.api.nvim_buf_line_count(chat.active().transcript)
  t.ok(cursor >= count - 1, "the request is below the cursor: line " .. cursor .. " of " .. count)
end

function T.clear_from_insert_mode_opens_a_usable_picker()
  setup()
  avi.new_session()
  send("ECHO a")
  local id = active_id()
  settled(id)
  chat.focus_composer()
  vim.cmd.stopinsert()
  keys("i/clear<C-s>")
  t.ok(vim.api.nvim_win_get_config(0).relative ~= "", "the Add picker opened")
  t.eq("n", vim.fn.mode(), "the menu's keys are Normal-mode keys")
  keys("1")
  t.wait(function() return chat.active() and chat.active().id and chat.active().id ~= id end, 3000,
    "picking the first entry starts a fresh session")
  t.eq(session(id).workspace, session(chat.active().id).workspace)
end

function T.model_and_effort_can_be_typed_with_a_value()
  setup()
  avi.new_session()
  send("/model opus")
  t.ok(chat.active().draft, "a command does not start the draft")
  t.eq("opus", chat.active().draft.model)
  t.eq("", buffer_text(chat.active().composer))
  send("ECHO a")
  local id = active_id()
  settled(id)
  t.eq("opus", session(id).model)
  send("/effort high")
  t.eq("high", session(id).effort)
  send("/model sonnet")
  t.eq("sonnet", session(id).model)
  t.eq("", session(id).effort, "another model starts at its default effort")
  send("/model default")
  t.eq("", session(id).model)
  send("/effort high")
  t.ok(not transcript():find("/model", 1, true), "commands are not sent to the agent")

  local messages, notify = {}, vim.notify
  vim.notify = function(message) messages[#messages + 1] = message end
  t.defer(function() vim.notify = notify end)
  send("/effort hihg")
  t.eq("high", session(id).effort, "a typo changes nothing")
  t.match("Unknown effort: hihg", messages[1])
  t.eq("/effort hihg", buffer_text(chat.active().composer), "and can be corrected")
end

function T.declining_to_discard_keeps_the_session_open()
  setup()
  avi.new_session()
  send("ECHO a")
  local id = active_id()
  settled(id)
  local workspace = client.state.workspaces[session(id).workspace]
  t.write(workspace.dir .. "/dirty.txt", "x\n")
  vim.api.nvim_set_current_win(sidebar.window)
  keys("A")
  vim.wait(50)
  keys("y")
  vim.wait(200)
  t.match("uncommitted", vim.inspect(vim.api.nvim_win_get_config(0).title))
  keys("n")
  vim.wait(200)
  t.ok(not client.state.workspaces[workspace.id].archived_at, "not archived")
  t.ok(chat.active() and chat.active().id == id, "the conversation is still open")
  -- Confirming does archive, and then the conversation closes.
  vim.api.nvim_set_current_win(sidebar.window)
  keys("A")
  vim.wait(50)
  keys("y")
  vim.wait(200)
  keys("y")
  t.wait(function() return client.state.workspaces[workspace.id].archived_at end, 3000)
  t.eq(nil, chat.active())
end

function T.repository_notify_setting_is_respected()
  local repo = setup({ notify = true })
  t.write(repo .. "/.avi.json", vim.json.encode({ notify = false }))
  local messages, notify = {}, vim.notify
  vim.notify = function(message) messages[#messages + 1] = message end
  t.defer(function() vim.notify = notify end)
  local other = client.call("start", { directory = repo, text = "ECHO other" })
  t.wait(function() return session(other.session) and session(other.session).agent == "done" end)
  vim.wait(300)
  t.eq({}, messages)
end

-- Records the sounds avi plays instead of playing them.
local function sounds()
  local played, system = {}, vim.system
  vim.system = function(command, ...)
    if command[1] ~= "afplay" then return system(command, ...) end
    played[#played + 1] = command[2]
  end
  t.defer(function() vim.system = system end)
  return played
end

function T.a_sound_plays_when_another_session_needs_you()
  local repo = setup({ sound = "Glass" })
  local played = sounds()
  local other = client.call("start", { directory = repo, text = "ASK" })
  t.wait(function() return session(other.session) and #session(other.session).requests == 1 end)
  vim.wait(300)
  t.eq({ "/System/Library/Sounds/Glass.aiff" }, played)
end

function T.no_sound_plays_for_the_session_on_screen()
  setup({ sound = "Glass" })
  local played = sounds()
  avi.new_session()
  send("ASK")
  local id = active_id()
  t.wait(function() return session(id) and #session(id).requests == 1 end)
  vim.wait(300)
  t.eq({}, played)
end

function T.no_sound_plays_when_a_session_finishes()
  local repo = setup({ sound = "Glass" })
  local played = sounds()
  local other = client.call("start", { directory = repo, text = "ECHO other" })
  t.wait(function() return session(other.session) and session(other.session).agent == "done" end)
  vim.wait(300)
  t.eq({}, played)
end

function T.sound_is_off_by_default()
  local repo = setup()
  local played = sounds()
  local other = client.call("start", { directory = repo, text = "ASK" })
  t.wait(function() return session(other.session) and #session(other.session).requests == 1 end)
  vim.wait(300)
  t.eq({}, played)
end

function T.draft_text_survives_looking_at_another_session()
  local repo = setup()
  local other = client.call("start", { directory = repo, text = "ECHO other" })
  t.wait(function() return session(other.session) and session(other.session).agent == "done" end)
  client.poll()
  vim.api.nvim_set_current_win(sidebar.window)
  keys("n")
  type_prompt("a long prompt I was writing")
  vim.cmd.stopinsert()
  avi.open(other.session)
  vim.wait(100)
  vim.api.nvim_set_current_win(sidebar.window)
  keys("n")
  t.eq("a long prompt I was writing", buffer_text(chat.active().composer))
  send("ECHO sent")
  settled(active_id())
  vim.api.nvim_set_current_win(sidebar.window)
  keys("n")
  t.eq("", buffer_text(chat.active().composer), "a sent draft starts clean")
end

function T.unread_toggle_on_open_session()
  setup()
  avi.new_session()
  send("ECHO a")
  local id = active_id()
  settled(id)
  vim.api.nvim_set_current_win(sidebar.window)
  keys("u")
  vim.wait(400)
  t.eq(true, session(id).unread)
end

function T.actions_on_a_repository_heading_do_not_hit_the_open_session()
  setup()
  avi.new_session()
  send("ECHO a")
  local id = active_id()
  settled(id)
  vim.api.nvim_set_current_win(sidebar.window)
  to_heading()
  t.eq(nil, sidebar.current().workspace)
  keys("A")
  vim.wait(100)
  t.eq("", vim.api.nvim_win_get_config(0).relative, "no archive prompt for a heading")
end

local function answer_input(value)
  local original = vim.ui.input
  vim.ui.input = function(_, callback) callback(value) end
  t.defer(function() vim.ui.input = original end)
end

function T.renaming_from_the_composer_names_the_session_and_its_workspace()
  setup()
  avi.new_session()
  send("hello")
  local id = active_id()
  settled(id)
  answer_input("  My own name ")
  chat.focus_composer()
  vim.cmd.stopinsert()
  keys("<Space>r")
  t.wait(function() return session(id).name == "My own name" end, 3000, "the session takes the new name")
  t.eq("My own name", client.state.workspaces[session(id).workspace].name, "a lone session names its workspace too")
  t.wait(function()
    return toolbar():find("My own name", 1, true)
  end, 3000, "the toolbar shows the new name")
  send("hello again")
  t.wait(function() return session(id).agent == "active" end)
  settled(id)
  t.eq("My own name", session(id).name, "a title from the agent does not replace a chosen name")
  t.match("My own name", sidebar_text())
end

function T.renaming_a_tab_in_the_sidebar_leaves_the_workspace_name()
  local repo = setup()
  local first = client.call("start", { directory = repo, text = "ECHO one" })
  t.wait(function() return session(first.session) and session(first.session).agent == "done" end)
  local tab = client.call("session_create", { workspace = first.workspace, text = "ECHO tab" })
  t.wait(function() return session(tab.session) and session(tab.session).agent == "done" end)
  local before = client.state.workspaces[first.workspace].name
  vim.api.nvim_set_current_win(sidebar.window)
  t.wait(function()
    for row, entry in pairs(sidebar.rows()) do
      if entry.session == tab.session then
        vim.api.nvim_win_set_cursor(sidebar.window, { row, 0 })
        return true
      end
    end
  end, 3000, "the tab has its own row")
  answer_input("Second tab")
  keys("R")
  t.wait(function() return session(tab.session).name == "Second tab" end, 3000, "the tab is renamed")
  t.eq(before, client.state.workspaces[first.workspace].name)
  t.ok(session(first.session).name ~= "Second tab")
end

function T.projects_are_created_listed_when_empty_renamed_and_deleted()
  setup()
  local other = t.repo()
  t.sh(other, "git branch release")
  local answers = { other, "Side project" }
  local original = vim.ui.input
  vim.ui.input = function(_, callback) callback(table.remove(answers, 1)) end
  t.defer(function() vim.ui.input = original end)
  vim.api.nvim_set_current_win(sidebar.window)
  keys("N")
  t.wait(function() return sidebar_text():find("Side project", 1, true) end, 3000, "an empty project is listed")
  local id = next(client.state.projects)
  t.eq(id, sidebar.current().project, "the cursor is on the new project")
  client.call("project_update", { project = id, fields = { base = "release" } })
  client.poll()
  -- n on the heading starts a session in the project.
  keys("n")
  t.eq(id, chat.active().draft.project)
  t.eq(other, chat.active().draft.directory)
  t.match("New session in Side", toolbar())
  t.match("new worktree from rele", toolbar())
  send("ECHO hi")
  local session_id = active_id()
  settled(session_id)
  local workspace = client.state.workspaces[session(session_id).workspace]
  t.eq(id, workspace.project)
  t.eq("release", workspace.base)
  -- R and D on the heading act on the project.
  vim.api.nvim_set_current_win(sidebar.window)
  to_heading()
  keys("j")
  t.eq(workspace.id, sidebar.current().workspace)
  keys("k")
  t.eq(nil, sidebar.current().workspace, "k reaches the heading")
  answers = { "Renamed project" }
  keys("R")
  t.wait(function() return client.state.projects[id].name == "Renamed project" end, 3000, "the project is renamed")
  t.eq("ECHO hi", client.state.workspaces[workspace.id].name:sub(1, 7), "the workspace keeps its name")
  keys("D")
  keys("y")
  vim.wait(200)
  t.ok(client.state.projects[id], "a project with workspaces is not deleted")
  client.call("delete", { workspace = workspace.id, force = true })
  client.poll()
  vim.api.nvim_set_current_win(sidebar.window)
  to_heading()
  keys("D")
  keys("y")
  t.wait(function() return client.state.projects[id] == nil end, 3000, "the empty project is deleted")
  t.match("No sessions yet", sidebar_text())
end

local function wait_for_models()
  t.wait(function() return vim.inspect(vim.api.nvim_win_get_config(0).title):find("Model") end, 5000,
    "/model opens the model list, not the agent list")
end

-- Filter the open picker and take the best match.
local function pick(query)
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { query })
  vim.api.nvim_exec_autocmds("TextChanged", { buffer = 0 })
  keys("<CR>")
end

function T.slash_model_lists_every_agents_models_and_can_switch_agents()
  setup()
  avi.new_session()
  local draft = chat.active().draft
  draft.model = "opus"
  send("/model")
  wait_for_models()
  local listed
  for _, window in ipairs(vim.api.nvim_list_wins()) do
    local text = buffer_text(vim.api.nvim_win_get_buf(window))
    if text:find("gpt-fake", 1, true) then listed = text end
  end
  t.match("claude +opus", listed)
  t.match("codex +gpt%-fake", listed)
  t.match("gemini +gemini%-fake\n", listed)
  pick("fake")
  t.wait(function() return draft.model == "gpt-fake" end, 3000, "the draft takes the model")
  t.eq("codex", draft.provider)
  -- And back, in a session that already has a conversation.
  send("ECHO one")
  local id = active_id()
  settled(id)
  send("/model")
  wait_for_models()
  pick("opus")
  t.wait(function() return session(id).model == "opus" end, 3000, "the session takes the model")
  t.eq("claude", session(id).provider)
  send("ECHO two")
  settled(id)
  t.match("ECHO one.*ECHO two", transcript():match("PROMPT%[<conversation.*") or "", "Claude gets the conversation so far")
end

function T.the_model_list_has_only_the_latest_version_of_each_model()
  setup()
  avi.new_session()
  send("/model")
  wait_for_models()
  local listed
  for _, window in ipairs(vim.api.nvim_list_wins()) do
    local text = buffer_text(vim.api.nvim_win_get_buf(window))
    if text:find("gpt-fake", 1, true) then listed = text end
  end
  local names = {}
  for name in listed:gmatch("gpt%-%S+") do names[#names + 1] = name end
  t.eq({ "gpt-fake", "gpt-6.10-astra", "gpt-6.1-luna" }, names)
end

function T.an_older_model_can_still_be_typed_and_keeps_its_own_efforts()
  setup()
  local model, details
  require("avi.ui.models").choose_model({ "codex" }, vim.fn.getcwd(), function(_, chosen, found)
    model, details = chosen, found
  end)
  wait_for_models()
  answer_input("gpt-6.9-astra")
  keys("G<CR>")
  t.wait(function() return model == "gpt-6.9-astra" end, 3000, "the typed model is taken")
  t.eq("low", details.supportedReasoningEfforts[1].reasoningEffort)
end

function T.gemini_models_are_listed_once_with_the_efforts_they_have()
  setup()
  local model, details
  require("avi.ui.models").choose_model({ "gemini" }, vim.fn.getcwd(), function(_, chosen, found)
    model, details = chosen, found
  end)
  wait_for_models()
  t.eq({ "Use CLI default", "gemini-fake", "gemini-4-other", "Enter custom model…" },
    vim.tbl_map(vim.trim, vim.split(vim.trim(buffer_text(0)), "\n")))
  keys("j<CR>")
  t.wait(function() return model == "gemini-fake" end, 3000, "the model is taken")
  t.eq({ "low", "high", "xhigh" },
    vim.tbl_map(function(effort) return effort.reasoningEffort end, details.supportedReasoningEfforts))
end

function T.slash_model_accepts_a_custom_model_of_another_agent()
  setup()
  avi.new_session()
  local draft = chat.active().draft
  send("/model")
  wait_for_models()
  answer_input("gpt-next")
  pick("codexcustom")
  t.wait(function() return draft.model == "gpt-next" end, 3000, "the draft takes the typed model")
  t.eq("codex", draft.provider)
end

function T.deleting_a_project_offers_to_delete_its_hidden_archived_workspaces()
  setup()
  local id = client.call("project_create", { directory = t.repo(), name = "Old work" }).project
  local started_session = client.call("start", { project = id, text = "ECHO hi" })
  client.poll()
  settled(started_session.session)
  client.call("archive", { workspace = started_session.workspace })
  client.poll()
  vim.api.nvim_set_current_win(sidebar.window)
  to_heading()
  keys("D")
  t.match("1 archived workspace", vim.inspect(vim.api.nvim_win_get_config(0).title), "the question says what goes with it")
  keys("n")
  t.ok(client.state.projects[id], "declining keeps the project")
  vim.api.nvim_set_current_win(sidebar.window)
  keys("D")
  keys("y")
  t.wait(function() return client.state.projects[id] == nil end, 3000, "the project is deleted")
  t.eq(nil, client.state.workspaces[started_session.workspace])
end

function T.deleting_a_project_says_how_many_running_terminals_it_ends()
  setup()
  local id = client.call("project_create", { directory = t.repo(), name = "Servers" }).project
  client.poll()
  local function question(running)
    client.terminals = { [id] = running }
    vim.api.nvim_set_current_win(sidebar.window)
    to_heading()
    keys("D")
    local title = vim.api.nvim_win_get_config(0).title
    keys("n")
    return vim.trim(type(title) == "table" and title[1][1] or title)
  end
  t.eq("Delete the project Servers?", question(nil))
  t.eq("Delete the project Servers and its 1 running terminal?", question({ { number = 1, command = "a" } }))
  local started_session = client.call("start", { project = id, text = "ECHO hi" })
  client.poll()
  settled(started_session.session)
  client.call("archive", { workspace = started_session.workspace })
  client.poll()
  t.eq("Delete the project Servers, its 1 archived workspace and 2 running terminals?",
    question({ { number = 1, command = "a" }, { number = 2, command = "b" } }))
end

function T.running_terminals_are_listed_under_the_projects_heading_in_their_colours()
  setup()
  local id = client.call("project_create", { directory = t.repo(), name = "Servers" }).project
  client.poll()
  local function line(running)
    client.terminals = { [id] = running }
    sidebar.draw()
    for row, entry in pairs(sidebar.rows()) do
      if entry.project == id and not entry.workspace then
        local text = vim.api.nvim_buf_get_lines(sidebar.buffer, row - 1, row, false)[1]
        if text:find("▶", 1, true) then return text, row end
      end
    end
  end
  t.eq(nil, line(nil), "no line with nothing running")
  local text, row = line({ { number = 1, command = "npm run dev" }, { number = 8, command = "sleep 60" } })
  t.eq("   ▶ 1 npm run dev  ▶ 8 sleep 60", text)
  local colours = {}
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(sidebar.buffer, -1, { row - 1, 0 }, { row - 1, -1 }, { details = true })) do
    local group = mark[4].hl_group
    if group then colours[group] = vim.trim(text:sub(mark[3] + 1, mark[4].end_col)) end
  end
  t.eq("▶ 1 npm run dev", colours.AviTerminal1)
  t.eq("▶ 8 sleep 60", colours.AviTerminal2, "after six, the colours start again")
  local seen = {}
  for number = 1, 6 do
    local colour = vim.api.nvim_get_hl(0, { name = "AviTerminal" .. number }).fg
    t.ok(colour and not seen[colour], "a colour of its own")
    seen[colour] = true
  end
  local width = vim.api.nvim_win_get_width(sidebar.window)
  text = line({ { number = 1, command = ("x"):rep(80) }, { number = 2, command = "short" } })
  t.ok(vim.fn.strdisplaywidth(text) < width, text)
  t.match("▶ 1 x+…  ▶ 2 short$", text, "the long command gives way")
  local many = {}
  for number = 1, 6 do many[number] = { number = number, command = "npm run dev" } end
  text = line(many)
  t.ok(vim.fn.strdisplaywidth(text) < width, text)
  for number = 1, 6 do t.match(" " .. number, text, "every number stays") end
  vim.api.nvim_win_set_width(sidebar.window, 24)
  for number = 7, 8 do many[number] = { number = number, command = "npm run dev" } end
  t.eq("   ▶ 1 2 3 4 5 6 7 8", line(many), "also in a narrow sidebar")
  local before = vim.uv.hrtime()
  line({ { number = 1, command = ("x"):rep(3000) } })
  t.ok(vim.uv.hrtime() - before < 100e6, "a very long command does not hold up drawing")
end

function T.slash_model_and_effort_change_one_setting_each()
  setup()
  avi.new_session()
  local draft = chat.active().draft
  draft.effort = "low"
  send("/model")
  wait_for_models()
  pick("opus")
  t.wait(function() return draft.model == "opus" end, 3000, "the draft takes the model")
  t.eq("", draft.effort, "/model goes back to the default effort")
  t.eq("", buffer_text(chat.active().composer), "the command is not left in the composer")
  send("ECHO one")
  local id = active_id()
  settled(id)
  t.eq("opus", session(id).model)
  send("/effort")
  t.match("Effort", vim.inspect(vim.api.nvim_win_get_config(0).title))
  keys("jjj<CR>")
  t.wait(function() return session(id).effort == "high" end, 3000, "the session takes the effort")
  t.eq("opus", session(id).model, "/effort keeps the model")
  t.wait(function()
    local _, composer = chat.windows()
    return vim.wo[composer].winbar:find("claude.* opus.* high")
  end, 3000, "the composer shows the agent, model and effort")
  t.eq("claude", session(id).provider)
  t.eq(1, #vim.tbl_filter(function(item) return item.type == "user" end, client.transcripts[id].items),
    "neither command is sent to the agent")
  -- Ctrl-G m reaches the full picker from Insert mode.
  t.match("Agent, model", vim.inspect(vim.fn.maparg("<Space>m", "n", false, true).desc))
  t.ok(vim.fn.maparg("<C-g>m", "i") ~= "", "Ctrl-G m is mapped in Insert mode")
end

-- The numbers shown in the sidebar, as { row = "text at the right edge" }.
local function shown_numbers()
  local found = {}
  local namespace = vim.api.nvim_get_namespaces()["avi-sidebar-numbers"]
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(sidebar.buffer, namespace, 0, -1, { details = true })) do
    local text, column = mark[4].virt_text[1][1], mark[4].virt_text_win_col
    t.eq(vim.api.nvim_win_get_width(sidebar.window) - 1, column + #text, "it ends where the times end")
    found[mark[2] + 1] = vim.trim(text)
  end
  return found
end

-- A list with a pin, two projects, a workspace with two sessions, and agents.
local function many_sessions(extra)
  local state = client.state
  state.projects = { a = { id = "a", name = "a", dir = "/a" }, b = { id = "b", name = "b", dir = "/b" } }
  state.workspaces, state.sessions = {}, {}
  local function add(project, workspace, id, fields)
    state.workspaces[workspace] = state.workspaces[workspace]
      or { id = workspace, slug = workspace, managed = true, project = project, name = workspace, created_at = 1 }
    state.sessions[id] = vim.tbl_extend("force",
      { id = id, name = id, workspace = workspace, requests = {}, queue = {}, created_at = 1 }, fields or {})
  end
  add("a", "w1", "one", { agent = "active", delegates = {
    { id = "x", label = "Agent x", depth = 0, status = "running" },
    { id = "y", label = "Agent y", depth = 0, status = "done", last = true },
  } })
  add("a", "w2", "two")
  add("a", "w2", "three", { created_at = 2 })
  add("b", "w3", "pin", { pinned_at = 1 })
  add("b", "w4", "four")
  for index = 1, extra or 0 do add("b", "z" .. index, ("more%02d"):format(index)) end
  sidebar.toggle_agents({ session = "one", open = false })
end

local function numbered()
  local found = {}
  for index, row in ipairs(sidebar.numbered()) do
    local entry = sidebar.rows()[row]
    found[index] = entry.session .. (entry.agent and "/" .. entry.agent or "")
  end
  return found
end

function T.sessions_and_agents_on_screen_are_numbered_from_the_top()
  setup()
  many_sessions()
  t.eq({ "pin", "one", "one/x", "one/y", "two", "three", "four" }, numbered())
  t.eq({}, shown_numbers(), "nothing is shown until asked for")

  sidebar.show_numbers(true)
  local expected = {}
  for index, row in ipairs(sidebar.numbered()) do expected[row] = tostring(index) end
  t.eq(expected, shown_numbers())
  sidebar.draw()
  t.eq(expected, shown_numbers(), "a redraw keeps them")
  client.state.sessions.pin.pinned_at = nil
  sidebar.draw()
  t.eq({ "one", "one/x", "one/y", "two", "three", "pin", "four" }, numbered(), "they follow the list")
  t.eq(7, vim.tbl_count(shown_numbers()))
  sidebar.show_numbers(false)
  t.eq({}, shown_numbers())
end

function T.only_nine_sessions_on_screen_are_numbered()
  setup()
  many_sessions(40)
  t.eq(9, #sidebar.numbered())
  vim.api.nvim_set_current_win(sidebar.window)
  sidebar.show_numbers(true)
  keys("G")
  vim.cmd("redraw")
  local top = vim.fn.line("w0", sidebar.window)
  t.ok(top > 1, "the list scrolled")
  local rows = sidebar.numbered()
  t.ok(rows[1] >= top, "rows above the window have no number")
  t.eq(9, #rows)
  vim.api.nvim_exec_autocmds("WinScrolled", { pattern = tostring(sidebar.window) })
  t.eq("1", shown_numbers()[rows[1]], "scrolling numbers the list again")
end

function T.alt_and_a_number_opens_that_session_from_the_sidebar()
  local repo = setup()
  local first = client.call("start", { directory = repo, text = "ECHO one" })
  settled(first.session)
  local second = client.call("start", { directory = repo, text = "ECHO two" })
  settled(second.session)
  client.poll()
  vim.api.nvim_set_current_win(sidebar.window)
  sidebar.draw()
  local order = numbered()
  t.eq(2, #order)
  keys("<M-9>")
  t.eq(sidebar.window, vim.api.nvim_get_current_win(), "a number without a session does nothing")
  keys("<M-2>")
  t.eq(order[2], active_id())
  t.eq(order[2], sidebar.current().session, "the cursor is on the opened session")
  vim.api.nvim_set_current_win(sidebar.window)
  order = numbered()
  keys("<D-1>")
  t.eq(order[1], active_id())

  -- Outside the sidebar the keys do nothing, rather than what Esc and 1 would.
  chat.focus_composer()
  keys("ia<M-1>b<Esc>")
  t.eq("ab", buffer_text(chat.active().composer))
end

function T.moving_right_from_the_sidebar_lands_in_the_composer()
  setup()
  avi.new_session()
  send("ECHO a")
  settled(active_id())
  local transcript_window, composer = chat.windows()
  for _, key in ipairs({ "<C-w>l", "<C-w>w" }) do
    vim.api.nvim_set_current_win(sidebar.window)
    keys(key)
    t.eq(composer, vim.api.nvim_get_current_win(), key .. " goes to the composer")
  end
  keys("<C-w>h")
  t.eq(sidebar.window, vim.api.nvim_get_current_win(), "Ctrl-W h goes back to the sidebar")
  vim.api.nvim_set_current_win(composer)
  keys("<C-w>k")
  t.eq(transcript_window, vim.api.nvim_get_current_win(), "the transcript is still reachable from the composer")
end

function T.spotlight_shows_main_checkout_changes_and_ways_to_resolve_them()
  local repo = setup()
  avi.new_session()
  send("ECHO a")
  local id = active_id()
  settled(id)
  local workspace = client.state.workspaces[session(id).workspace]
  t.sh(workspace.dir, "echo more >> README.md && git commit -qam more")
  t.write(repo .. "/src/app.lua", "local a = 2\nreturn a\n")
  vim.api.nvim_set_current_win(sidebar.window)
  sidebar.draw(workspace.id)
  keys("S")
  local text = buffer_text(vim.api.nvim_get_current_buf())
  t.match("Your main checkout has uncommitted changes", text)
  t.match(" M src/app.lua", text)
  t.match("1 %- local a = 1 +│ +1 %+ local a = 2", text, "the old and new lines sit side by side")
  t.match("2   return a +│ +2   return a", text, "with unchanged lines on both sides")
  t.match(" src/app.lua   %+1 −1", text)
  t.eq(nil, (client.state.spotlights or {})[repo], "nothing happens until a choice is made")
  keys("q")
  t.eq(chat.active().transcript, vim.api.nvim_get_current_buf(), "q goes back to the conversation")
  vim.api.nvim_set_current_win(sidebar.window)
  keys("S")
  keys("s")
  t.wait(function() return (client.state.spotlights or {})[repo] end, 3000, "s stashes and spotlights")
  t.match("avi spotlight", t.sh(repo, "git stash list"))
  t.eq("hello\nmore\n", t.read(repo .. "/README.md"))
  t.eq("local a = 1\nreturn a\n", t.read(repo .. "/src/app.lua"))
end

function T.up_and_down_walk_through_earlier_prompts()
  setup()
  avi.new_session()
  send("ECHO one")
  local id = active_id()
  settled(id)
  send("ECHO two\nsecond line")
  settled(id)
  local view = chat.active()
  local function text() return buffer_text(view.composer) end
  chat.focus_composer()
  vim.cmd.stopinsert()
  type_prompt("half typed")
  keys("<Up>")
  t.eq("ECHO two\nsecond line", text())
  t.eq(2, vim.api.nvim_win_get_cursor(0)[1], "the cursor is at the end of the prompt")
  keys("<Up>")
  t.eq("ECHO two\nsecond line", text(), "Up inside a prompt moves the cursor")
  t.eq(1, vim.api.nvim_win_get_cursor(0)[1])
  keys("<Up>")
  t.eq("ECHO one", text())
  keys("<Up>")
  t.eq("ECHO one", text(), "it stops at the oldest")
  keys("<Down>")
  t.eq("ECHO two\nsecond line", text())
  keys("<Down>")
  t.eq("half typed", text(), "past the newest, what was being typed comes back")
  keys("<Down>")
  t.eq("half typed", text())
  t.ok(vim.fn.maparg("<Up>", "i") ~= "" and vim.fn.maparg("<C-v>", "i") ~= "", "both work in Insert mode")
end

function T.enter_sends_from_insert_mode_and_ctrl_g_enter_adds_a_line()
  setup()
  avi.new_session()
  chat.focus_composer()
  keys("iECHO first<C-g><CR>second<CR>")
  local id = active_id()
  settled(id)
  t.eq("ECHO first\nsecond", client.transcripts[id].items[1].text, "Enter sent both lines as one message")
  t.eq("", buffer_text(chat.active().composer))
  t.eq("<CR>", vim.fn.maparg("<D-CR>", "i"), "Cmd-Enter adds a line")
end

function T.sending_from_insert_mode_returns_to_normal_mode()
  setup()
  avi.new_session()
  chat.focus_composer()
  local record_mode = "<Cmd>let g:avi_test_mode = mode()<CR>"
  keys("iECHO first<CR>" .. record_mode)
  t.eq("n", vim.g.avi_test_mode, "after the first prompt of a new session")
  settled(active_id())
  chat.focus_composer()
  keys("iECHO second<CR>" .. record_mode)
  t.eq("n", vim.g.avi_test_mode, "after a prompt in an open session")
  keys("i<CR>" .. record_mode)
  t.eq("i", vim.g.avi_test_mode, "nothing was sent, so typing continues")
end

function T.avi_opens_on_a_welcome_screen_with_working_keys()
  local repo = setup()
  vim.wait(50)
  local _, main = unpack(vim.api.nvim_tabpage_list_wins(0))
  t.eq(main, vim.api.nvim_get_current_win(), "the welcome screen has focus")
  local text = buffer_text(vim.api.nvim_get_current_buf())
  for _, label in ipairs({ "New session", "New project", "Projects", "Recent sessions", "Find text", "Configuration", "Quit" }) do
    t.match(label, text)
  end
  local opened = opened_in_ide()
  keys("c")
  t.eq({ { directory = repo, file = vim.env.AVI_CONFIG } }, opened, "c opens the configuration file")
  avi.new_session()
  send("ECHO a")
  local id = active_id()
  settled(id)
  avi._show_home()
  vim.api.nvim_set_current_win(main)
  keys("r")
  keys("<CR>")
  t.wait(function() return chat.active() and chat.active().id == id end, 3000, "r lists sessions and Enter opens one")
  avi._show_home()
  vim.api.nvim_set_current_win(main)
  keys("p")
  keys("<CR>")
  t.wait(function() return chat.active() and chat.active().draft end, 3000, "p picks a project for a new session")
  t.eq(client.state.workspaces[session(id).workspace].project, chat.active().draft.project)
end

function T.the_first_prompt_is_pinned_to_the_top_of_the_transcript()
  setup()
  avi.new_session()
  t.eq(nil, chat._pin(), "a draft has nothing to pin")
  send("ECHO first\nwith two lines")
  local id = active_id()
  settled(id)
  send("ECHO second")
  settled(id)
  t.wait(function() return chat._pin() end, 3000, "the pin appears")
  t.eq("📌 ECHO first ⏎ with two lines", chat._pin(), "it stays the first prompt")
  local text = transcript()
  t.ok(not text:find("┃ ECHO first", 1, true), "the first prompt is shown only by the pin")
  t.match("┃ ECHO second", text, "later prompts are in the transcript")
  local window = chat.windows()
  t.eq(vim.fn.screenpos(window, vim.fn.line("w0", window), 1).row, vim.fn.win_screenpos(chat._pin_window())[1],
    "the pin sits on the first line of the transcript")
  vim.api.nvim_win_set_buf(window, vim.api.nvim_create_buf(false, true))
  vim.wo[window].winbar = "Borrowed view"
  t.wait(function() return chat._pin() == nil end, 3000, "it is hidden while another view covers the transcript")
  chat.restore()
  t.wait(function() return chat._pin() end, 3000, "and comes back with the conversation")
  t.eq("", vim.wo[window].winbar, "restoring the chat clears the borrowed window's header")
  avi._show_home()
  t.wait(function() return chat._pin() == nil end, 3000, "it goes away with the conversation")
end

function T.side_by_side_diff_pairs_removed_and_added_lines()
  local sidebyside = require("avi.ui.sidebyside")
  local files = sidebyside.parse({
    "diff --git a/a.txt b/a.txt", "index 1..2 100644", "--- a/a.txt", "+++ b/a.txt",
    "@@ -3,4 +3,5 @@ function x()", " keep", "-old one", "-old two", "+new one", "+new two", "+new three", " tail",
    "diff --git a/b.bin b/b.bin", "Binary files a/b.bin and b/b.bin differ",
  })
  t.eq(2, #files)
  t.eq({ 3, 2 }, { files[1].added, files[1].deleted })
  local rows = files[1].hunks[1].rows
  t.eq({ 3, "keep", 3, "keep" }, rows[1])
  t.eq({ 4, "old one", 4, "new one", changed = true }, rows[2])
  t.eq({ 5, "old two", 5, "new two", changed = true }, rows[3])
  t.eq({ nil, nil, 6, "new three", changed = true }, rows[4])
  t.eq({ 6, "tail", 7, "tail" }, rows[5])
  t.eq("Binary file, not shown", files[2].note)
  local lines, marks = sidebyside.render({
    "diff --git a/a.txt b/a.txt", "@@ -1 +1 @@", "-" .. string.rep("x", 200), "+short",
  }, 80)
  for _, line in ipairs(lines) do t.ok(vim.fn.strdisplaywidth(line) <= 80, "no line is wider than the window") end
  t.match("›", lines[3], "a long line is cut, with a mark")
  local groups = {}
  for _, mark in ipairs(marks) do groups[mark[4]] = true end
  t.ok(groups.AviDiffAdd and groups.AviDiffDel, "added and removed cells are highlighted")
end

function T.welcome_logo_is_colored_by_part_and_left_out_when_it_does_not_fit()
  setup()
  local welcome = require("avi.ui.welcome")
  local buffer = vim.api.nvim_create_buf(false, true)
  local entries = { { "n", "New session" } }
  welcome.draw(buffer, 100, 60, entries)
  local seen = {}
  local namespace = vim.api.nvim_get_namespaces()["avi-welcome"]
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(buffer, namespace, 0, -1, { details = true })) do
    local text = vim.api.nvim_buf_get_text(buffer, mark[2], mark[3], mark[4].end_row or mark[2], mark[4].end_col, {})[1]
    seen[mark[4].hl_group] = (seen[mark[4].hl_group] or "") .. text
  end
  t.ok(seen.AviLogoV and not seen.AviLogoV:find("[^#|/]"), "the V is one color")
  t.ok(seen.AviLogoLetters and not seen.AviLogoLetters:find("[^@.']"), "a and i are one color")
  t.ok(seen.AviLogoDiamond and not seen.AviLogoDiamond:find("[^:.']"), "the diamond is one color")
  welcome.draw(buffer, 40, 60, entries)
  local narrow = buffer_text(buffer)
  t.ok(not narrow:find("@@", 1, true), "no logo in a narrow window")
  t.match("avi", narrow)
end

-- The animation painted over the open transcript, as { row, column, icon, group }.
local function motion_marks(buffer, name)
  local namespace = vim.api.nvim_get_namespaces()[name or "avi-motion"]
  local found = {}
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(buffer, namespace, 0, -1, { details = true })) do
    local icon = mark[4].virt_text and mark[4].virt_text[1]
    found[#found + 1] = { mark[2], mark[3], icon and icon[1], mark[4].hl_group or mark[4].line_hl_group or icon[2] }
  end
  return found
end

local function line_of(buffer, text)
  for index, line in ipairs(vim.api.nvim_buf_get_lines(buffer, 0, -1, false)) do
    if line:find(text, 1, true) then return index - 1 end
  end
end

function T.running_work_moves_in_the_transcript_until_the_turn_ends()
  local _, fake = setup()
  avi.new_session()
  send("BUSYTOOL")
  local id = active_id()
  local buffer = chat.active().transcript
  t.wait(function() return line_of(buffer, "make everything") end)
  local rows, before = {}, transcript()
  for _, mark in ipairs(motion_marks(buffer)) do rows[mark[1]] = true end
  t.eq({ [line_of(buffer, "make everything")] = true, [line_of(buffer, "is working")] = true }, rows,
    "the running tool and the working line move, and nothing else")
  local first = motion_marks(buffer)
  t.wait(function() return not vim.deep_equal(first, motion_marks(buffer)) end, 1000, "nothing moved")
  t.eq((before:gsub("%d+s", "")), (transcript():gsub("%d+s", "")), "the text itself is left alone")
  t.write(fake .. "/release", "1")
  settled(id)
  t.eq({}, motion_marks(buffer), "everything is still once the turn ends")
end

function T.nothing_moves_in_the_transcript_while_the_agent_waits_for_you()
  setup({ permission = "ask" })
  avi.new_session()
  send("WRITE")
  local id = active_id()
  t.wait(function() return session(id) and #session(id).requests == 1 end)
  vim.wait(300)
  t.match("Write  ", transcript())
  t.eq({}, motion_marks(chat.active().transcript))
end

function T.a_sidebar_row_glows_when_its_session_finishes_and_then_fades()
  local _, fake = setup()
  avi.new_session()
  send("HOLD")
  local id = active_id()
  t.wait(function() return t.read(fake .. "/hold-started") end)
  vim.wait(200)
  local function glow()
    for _, mark in ipairs(motion_marks(sidebar.buffer, "avi-sidebar")) do
      if mark[4]:find("^AviGlowAviOk") then return mark[4] end
    end
  end
  t.ok(not glow(), "no glow while it works")
  t.write(fake .. "/release", "1")
  t.wait(glow, 5000, "the row never glowed")
  t.eq("done", session(id).agent)
  t.wait(function() return not glow() end, 3000, "the glow never faded")
end

function T.the_dev_server_glows_when_it_comes_up()
  setup()
  avi.new_session()
  send("ECHO hi")
  local id = active_id()
  settled(id)
  vim.wait(2000, function() return #motion_marks(sidebar.buffer, "avi-sidebar") > 0 and not require("avi.ui.motion").glowing() end)
  local workspace = client.state.workspaces[session(id).workspace]
  local function glow()
    for _, mark in ipairs(motion_marks(sidebar.buffer, "avi-sidebar")) do
      if mark[4]:find("^AviGlow") then return mark end
    end
  end
  workspace.dev = { status = "starting" }
  sidebar.draw()
  t.ok(not glow(), "not while it starts")
  workspace.dev = { status = "running", port = 5173, url = "http://localhost:5173" }
  sidebar.draw()
  local mark = t.ok(glow(), "it glows once it accepts connections")
  local line = vim.api.nvim_buf_get_lines(sidebar.buffer, mark[1], mark[1] + 1, false)[1]
  t.eq("▶ :5173", line:sub(mark[2] + 1, mark[2] + #"▶ :5173"), "the port, not the whole row")
end

function T.animations_can_be_turned_off()
  local _, fake = setup({ animations = false })
  avi.new_session()
  send("BUSYTOOL")
  local id = active_id()
  local buffer = chat.active().transcript
  t.wait(function() return line_of(buffer, "make everything") end)
  vim.wait(200)
  local before = sidebar_text()
  t.match("◌", before, "a busy session has a still mark")
  vim.wait(400)
  t.eq(before, sidebar_text())
  t.eq({}, motion_marks(buffer))
  t.write(fake .. "/release", "1")
  settled(id)
  for _, mark in ipairs(motion_marks(sidebar.buffer, "avi-sidebar")) do t.ok(not mark[4]:find("Glow"), "no glow") end
end

function T.the_toolbar_meters_how_full_the_context_is()
  setup()
  avi.new_session()
  send("ECHO hi")
  local id = active_id()
  settled(id)
  client.state.workspaces[session(id).workspace].branch = "test-branch"
  local function meter(tokens)
    client.state.sessions[id].context_tokens, client.state.sessions[id].context_window = tokens, 100
    chat.on_state()
    return toolbar()
  end
  t.match("ctx %%#AviOk#▰▰%%%*%%#AviDim#▱▱▱%%%* 43%%%%", meter(43))
  t.match("AviWarn#▰▰▰▰%%", meter(75))
  t.match("AviError#▰▰▰▰%%", meter(96))
  local _, composer = chat.windows()
  local line = vim.api.nvim_eval_statusline(toolbar(), { winid = composer, use_winbar = true }).str
  t.match("ctx ▰▰▰▰▱ 96%%", line)
  t.match("test%-branch", line)
  local _, providers = line:gsub("claude", "")
  t.eq(1, providers, "the toolbar shows the provider and model once")
end

function T.the_logo_lights_up_and_leaves_nothing_behind()
  setup()
  local welcome = require("avi.ui.welcome")
  local buffer = vim.api.nvim_create_buf(false, true)
  welcome.draw(buffer, 100, 60, { { "n", "New session" } })
  welcome.light_up(buffer)
  t.wait(function() return #motion_marks(buffer) > 0 end, 1000, "the logo never lit up")
  t.wait(function() return #motion_marks(buffer) == 0 end, 3000, "the logo never settled")
  welcome.draw(buffer, 40, 60, { { "n", "New session" } })
  welcome.light_up(buffer)
  vim.wait(150)
  t.eq({}, motion_marks(buffer), "nothing to light when the logo does not fit")
end

local function to_chats(name)
  vim.api.nvim_set_current_win(sidebar.window)
  to_row(function(row) return row.chats == name end)
end
local function start_chat(provider, text)
  local id = client.call("start", { chat = true, provider = provider, text = text }).session
  client.poll()
  settled(id)
  return id
end
local function float_text() return buffer_text(vim.api.nvim_get_current_buf()) end
local function in_float() return vim.api.nvim_win_get_config(0).relative ~= "" end

function T.chats_come_before_the_projects()
  local repo = setup()
  local lines = vim.split(sidebar_text(), "\n")
  t.match("Dot", lines[1])
  t.match("ChatGPT", lines[2])
  t.match("Claude", lines[3])
  t.match("Gemini", lines[4])
  t.match("No sessions yet", sidebar_text(), "the hint for a first session stays")
  client.call("start", { directory = repo, text = "ECHO task" })
  client.poll()
  t.wait(function() return sidebar_text():find("ECHO task", 1, true) end)
  local found = sidebar_text()
  t.ok(found:find("Claude", 1, true) < found:find("ECHO task", 1, true))
  t.ok(not found:find("No sessions yet", 1, true))
end

function T.a_gemini_chat_runs_from_its_own_row()
  setup()
  local id = start_chat("gemini", "ECHO from gemini")
  t.eq("done", session(id).agent, session(id).error)
  t.match("Gemini ●", sidebar_text())
  to_chats("gemini")
  keys("<CR>")
  t.match("ECHO from gemini", float_text())
end

function T.an_agents_row_lists_only_its_own_agents_chats_and_opens_one()
  setup()
  local claude = start_chat("claude", "ECHO from claude")
  local codex = start_chat("codex", "ECHO from codex")
  t.match("ChatGPT ●", sidebar_text(), "an unread chat marks its row")
  to_chats("claude")
  keys("<CR>")
  t.ok(in_float(), "the list floats")
  t.match("Claude chats", vim.inspect(vim.api.nvim_win_get_config(0).title))
  t.match("New chat.*ECHO from claude", float_text())
  t.ok(not float_text():find("from codex", 1, true))
  keys("j<CR>")
  t.wait(function() return chat.active() and chat.active().id == claude end)
  to_chats("codex")
  keys("<CR>j<CR>")
  t.wait(function() return chat.active() and chat.active().id == codex end)
  t.wait(function() return not sidebar_text():find("ChatGPT ●", 1, true) end, 3000, "reading it clears the mark")
  t.eq({}, client.state.projects)
end

function T.chat_search_finds_a_message_and_opens_its_transcript()
  setup()
  local codex = start_chat("codex", "ECHO codex")
  local claude = start_chat("claude", "ECHO claude needle [42]")
  client.call("send", { session = codex, text = "ECHO find the NEEDLE [42] here" })
  settled(codex)
  answer_input("needle [42]")
  to_chats("codex")
  keys("<CR>/")
  t.wait(function() return in_float() and float_text():find("NEEDLE", 1, true) end)
  t.ok(not float_text():find("claude", 1, true))
  keys("<CR>")
  t.wait(function() return chat.active() and chat.active().id == codex end)
  t.eq(chat.active().transcript, vim.api.nvim_get_current_buf())
  t.match("NEEDLE", table.concat(vim.api.nvim_buf_get_lines(0, vim.fn.line(".") - 1, vim.fn.line(".") + 2, false), "\n"))
  to_chats("claude")
  keys("/")
  t.wait(function() return in_float() and float_text():find("claude needle", 1, true) end)
  keys("<CR>")
  t.wait(function() return chat.active() and chat.active().id == claude end)
end

function T.a_new_chat_starts_from_the_list_and_slash_clear_starts_another()
  setup({ provider = "claude", model = "opus" })
  to_chats("codex")
  keys("<CR><CR>")
  t.wait(function() return chat.active() and chat.active().draft end)
  local draft = chat.active().draft
  t.eq("codex", draft.provider)
  t.eq("", draft.model, "a model configured for the other agent is not used")
  t.ok(not toolbar():find("checkout", 1, true))
  send("hello")
  local id = active_id()
  settled(id)
  t.eq("codex", session(id).provider)
  t.eq(true, client.state.workspaces[session(id).workspace].chat)
  type_prompt("/clear")
  chat._send(chat.active())
  t.wait(function() return chat.active().draft end)
  t.eq("codex", chat.active().draft.provider)
  t.ok(chat.active().draft.chat)
  to_chats("claude")
  keys("n")
  t.eq("claude", chat.active().draft.provider)
  t.eq("opus", chat.active().draft.model, "the configured agent keeps its model")
end

function T.a_chat_draft_belongs_to_the_agent_it_would_go_to()
  setup()
  avi.new_chat("claude")
  type_prompt("half a thought")
  chat.active().draft.provider = "codex" -- as <Leader>m does
  avi.new_chat("codex")
  t.eq("half a thought", buffer_text(chat.active().composer))
  avi.new_chat("claude")
  t.eq("claude", chat.active().draft.provider)
  t.eq("", buffer_text(chat.active().composer))
  avi.new_chat("codex")
  t.eq("codex", chat.active().draft.provider)
  t.eq("", buffer_text(chat.active().composer))
end

function T.a_chat_is_renamed_and_deleted_from_the_list()
  setup()
  local id = start_chat("claude", "ECHO one")
  local workspace = session(id).workspace
  avi.open(id)
  to_chats("claude")
  answer_input("Trip plans")
  keys("<CR>jR")
  t.wait(function() return session(id).name == "Trip plans" end)
  t.wait(function() return in_float() and float_text():find("Trip plans", 1, true) end, 3000, "the list comes back")
  keys("jD")
  t.wait(function() return in_float() and vim.inspect(vim.api.nvim_win_get_config(0).title):find("Delete Trip plans", 1, true) end)
  keys("n")
  vim.wait(100)
  t.ok(session(id), "declining keeps the chat")
  to_chats("claude")
  keys("<CR>jD")
  t.wait(function() return in_float() and vim.inspect(vim.api.nvim_win_get_config(0).title):find("Delete", 1, true) end)
  keys("y")
  t.wait(function() return not session(id) and not client.state.workspaces[workspace] end)
  t.wait(function() return not chat.active() end, 3000, "the open chat closes with it")
end

function T.a_chat_has_no_dev_server_and_no_changes()
  setup({ dev = "sleep 30" })
  local id = start_chat("claude", "ECHO one")
  avi.open(id)
  chat.focus_composer()
  local said = {}
  local original = vim.notify
  vim.notify = function(text) said[#said + 1] = text end
  t.defer(function() vim.notify = original end)
  avi.dev()
  avi.changes()
  t.eq({ "Chats have no dev server.", "Chats have no changes to show." }, said)
  t.eq(nil, client.state.workspaces[session(id).workspace].dev)
end

function T.a_chat_starts_while_an_older_background_process_runs()
  setup()
  client.stale = true
  t.defer(function() client.stale = nil end)
  avi.new_chat("codex")
  t.ok(chat.active() and chat.active().draft, "no draft was opened")
  send("hello")
  local id = active_id()
  settled(id)
  t.eq(true, client.state.workspaces[session(id).workspace].chat)
end

function T.what_an_older_background_process_cannot_start_says_why()
  setup()
  client.stale = true
  t.defer(function() client.stale = nil end)
  local said = {}
  local original = vim.notify
  vim.notify = function(text) said[#said + 1] = text end
  t.defer(function() vim.notify = original end)
  avi.new_chat("unheard-of") -- as Gemini is to one from before it was added
  type_prompt("hello")
  chat._send(chat.active())
  t.match("Unknown provider.*older avi", table.concat(said, "\n"))
  t.match("hello", buffer_text(chat.active().composer), "the prompt is kept")
end

function T.archiving_a_chat_deletes_it_after_asking()
  setup()
  local id = start_chat("claude", "ECHO one")
  avi.open(id)
  chat.focus_composer()
  vim.cmd.stopinsert()
  avi._archive()
  t.match("Delete", vim.inspect(vim.api.nvim_win_get_config(0).title))
  keys("y")
  t.wait(function() return not session(id) end)
end

-- A worktree on disk that no workspace has.
local function leftover(repo, slug)
  return assert(require("avi.worktree").create({ repository = repo, slug = slug })).path
end
local function float_title() return vim.inspect(vim.api.nvim_win_get_config(0).title) end
local function open_worktrees()
  avi.worktrees()
  t.wait(function() return in_float() and float_title():find("Worktrees") end, 5000, "the list did not open")
  return vim.api.nvim_buf_get_lines(0, 0, -1, false)
end
local function to_line(text)
  for row, line in ipairs(vim.api.nvim_buf_get_lines(0, 0, -1, false)) do
    if line:find(text, 1, true) then return vim.api.nvim_win_set_cursor(0, { row, 0 }) end
  end
  error("no such line: " .. text, 2)
end
local function start_workspace(repo, text)
  local result = client.call("start", { directory = repo, text = text })
  client.poll()
  settled(result.session)
  return client.state.workspaces[result.workspace]
end

function T.worktrees_are_listed_with_their_workspace_and_leftovers_first()
  local repo = setup()
  local workspace = start_workspace(repo, "ECHO task")
  leftover(repo, "zebu")
  local lines = open_worktrees()
  t.eq(2, #lines)
  t.match("! zebu", lines[1])
  t.match("no workspace", lines[1])
  t.match("%d[KMG]", lines[1], "a leftover shows its size")
  t.match("  " .. workspace.slug, lines[2])
  t.ok(lines[2]:find(workspace.name, 1, true), "the workspace is named")
end

function T.a_leftover_worktree_is_deleted_after_asking()
  local repo = setup()
  local path = leftover(repo, "zebu")
  open_worktrees()
  keys("D")
  t.wait(function() return float_title():find("Delete") end)
  keys("n")
  vim.wait(100)
  t.ok(vim.uv.fs_stat(path), "declining keeps it")
  open_worktrees()
  keys("D")
  t.wait(function() return float_title():find("Delete") end)
  keys("y")
  t.wait(function() return not vim.uv.fs_stat(path) end, 5000, "the worktree is removed")
end

function T.a_leftover_with_uncommitted_changes_needs_a_second_yes()
  local repo = setup()
  local path = leftover(repo, "zebu")
  t.write(path .. "/wip.txt", "wip\n")
  open_worktrees()
  keys("D")
  t.wait(function() return float_title():find("Delete") end)
  keys("y")
  t.wait(function() return float_title():find("uncommitted") end, 5000, "no second question")
  t.ok(vim.uv.fs_stat(path .. "/wip.txt"))
  keys("n")
  vim.wait(100)
  t.ok(vim.uv.fs_stat(path .. "/wip.txt"), "declining keeps the changes")
  open_worktrees()
  keys("D")
  t.wait(function() return float_title():find("Delete") end)
  keys("y")
  t.wait(function() return float_title():find("uncommitted") end)
  keys("y")
  t.wait(function() return not vim.uv.fs_stat(path) end, 5000, "the worktree is removed")
end

function T.the_worktree_of_an_active_workspace_is_not_deleted_from_the_list()
  local repo = setup()
  local workspace = start_workspace(repo, "ECHO task")
  local messages, notify = {}, vim.notify
  vim.notify = function(message) messages[#messages + 1] = message end
  t.defer(function() vim.notify = notify end)
  open_worktrees()
  to_line(workspace.slug)
  keys("D")
  t.wait(function() return messages[1] end)
  t.match("rchive", messages[1], "says what to do instead")
  t.ok(not in_float(), "no question is asked")
  t.ok(vim.uv.fs_stat(workspace.dir))
end

function T.a_worktree_that_outlived_its_archived_workspace_is_a_leftover()
  local repo = setup()
  local workspace = start_workspace(repo, "ECHO task")
  t.sh(repo, "git worktree lock " .. workspace.dir) -- so the cleanup fails
  client.call("archive", { workspace = workspace.id })
  t.wait(function() return daemon._state().workspaces[workspace.id].cleanup_error end)
  client.poll()
  local line = open_worktrees()[1]
  t.match("! " .. workspace.slug, line)
  t.ok(line:find(workspace.name, 1, true), "still says whose it was")
  t.match("archived", line)
end

function T.a_leftover_that_cannot_be_deleted_says_why()
  local repo = setup()
  local locked = leftover(repo, "zebu")
  t.sh(repo, "git worktree lock " .. locked)
  local gone = t.repo()
  local orphan = leftover(gone, "yak")
  vim.fn.delete(gone, "rf")
  local messages, notify = {}, vim.notify
  vim.notify = function(message) messages[#messages + 1] = message end
  t.defer(function() vim.notify = notify end)
  for slug, why in pairs({ zebu = "locked", yak = "repository is gone" }) do
    messages = {}
    open_worktrees()
    to_line(slug)
    keys("D")
    t.wait(function() return float_title():find("Delete") end)
    keys("y")
    t.wait(function() return messages[1] end, 5000, "nothing said about " .. slug)
    t.match(why, messages[1])
  end
  t.ok(vim.uv.fs_stat(locked) and vim.uv.fs_stat(orphan))
end

function T.no_worktrees_says_so()
  setup()
  local messages, notify = {}, vim.notify
  vim.notify = function(message) messages[#messages + 1] = message end
  t.defer(function() vim.notify = notify end)
  avi.worktrees()
  t.wait(function() return messages[1] end)
  t.match("No worktrees", messages[1])
end

function T.workspace_keys_do_nothing_on_an_agents_row()
  setup()
  local id = start_chat("claude", "ECHO one")
  for _, name in ipairs({ "dot", "codex", "claude", "gemini" }) do
    for _, key in ipairs({ "a", "d", "s", "p", "A", "D", "R", "u", "x", "r", "b" }) do
      to_chats(name)
      keys(key)
      vim.wait(20)
      t.ok(not in_float(), key .. " opened something on " .. name)
      t.ok(not chat.active(), key .. " opened a chat on " .. name)
    end
  end
  t.ok(session(id))
end

function T.a_chat_can_be_pinned_between_the_chats_and_the_projects()
  local repo = setup()
  client.call("start", { directory = repo, text = "ECHO task" })
  local id = start_chat("claude", "ECHO question")
  avi.open(id)
  client.call("session_update", { session = id, fields = { pinned = true } })
  client.poll()
  t.wait(function() return #pinned_rows() == 1 end)
  t.match("Dot.*ChatGPT.*Claude.*\n\nPinned\n [^\n]*ECHO question[^\n]*Claude\n\n.*ECHO task", sidebar_text())
  chat.focus_composer()
  avi.new_session()
  sidebar_cursor(id, true)
  keys("<CR>")
  t.wait(function() return chat.active() and chat.active().id == id end)
  sidebar_cursor(id, true)
  keys("P")
  t.wait(function() return #pinned_rows() == 0 end, 3000, "P unpins it")
  t.ok(session(id), "and keeps the chat")
end

-- Code reviews ---------------------------------------------------------------------------

local function to_reviews()
  vim.api.nvim_set_current_win(sidebar.window)
  to_row(function(row) return row.reviews end)
end

local function pull_request(number, title, fields)
  return vim.tbl_extend("force", {
    repo = "me/app", number = number, title = title, url = "https://github.com/me/app/pull/" .. number,
    author = "me", draft = false, updated_at = os.time() - 2 * 3600, project = "p1",
  }, fields or {})
end

-- Answer for the background process: `groups` in the list, and what
-- `start(params)` returns when a review is started, or `outcome(params)` when
-- it is asked how that ended. Returns what the list replies, to change, and the
-- parameters of each call.
local function stub_reviews(groups, start, outcome)
  local reply = { loading = false, groups = groups }
  local calls = { reviews = {}, review_start = {}, review_outcome = {} }
  local original = client.call
  t.defer(function() client.call = original end)
  client.call = function(method, params)
    if not calls[method] then return original(method, params) end
    table.insert(calls[method], params or {})
    if method == "reviews" then return vim.deepcopy(reply) end
    if method == "review_outcome" then return outcome(params) end
    return start(params)
  end
  return reply, calls
end

local function messages_said()
  local said, notify = {}, vim.notify
  vim.notify = function(message) said[#said + 1] = message end
  t.defer(function() vim.notify = notify end)
  return said
end

local function open_reviews()
  to_reviews()
  keys("<CR>")
  t.ok(in_float() and float_title():find("Code review", 1, true), "the list did not open")
end

local function title_has(text) return in_float() and float_title():find(text, 1, true) end
local function wait_for_title(text)
  t.wait(function() return title_has(text) end, 3000, "no float with the title " .. text)
end

-- The groups of highlights on the first line of the list with `text`.
local function colours_of(text)
  for row, line in ipairs(vim.api.nvim_buf_get_lines(0, 0, -1, false)) do
    local column = line:find(text, 1, true)
    if column then
      local found = {}
      for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(0, -1, { row - 1, 0 }, { row - 1, -1 }, { details = true })) do
        if mark[3] <= column - 1 and (mark[4].end_col or 0) >= column then found[#found + 1] = mark[4].hl_group end
      end
      return found
    end
  end
  error("no line with " .. text .. " in\n" .. float_text(), 2)
end

function T.code_review_is_the_last_fixed_row_and_opens_the_list()
  local repo = setup()
  client.call("start", { directory = repo, text = "ECHO task" })
  client.poll()
  stub_reviews({ mine = { pull_request(41, "Add the feature") } })
  local lines = vim.split(sidebar_text(), "\n")
  t.match("Gemini", lines[4])
  t.match("^ ◆ Code Review%s*$", lines[5])
  t.eq("", lines[6], "the projects follow")
  to_chats("gemini")
  keys("j")
  t.ok(sidebar.current().reviews, "j reaches it")
  sidebar.draw()
  t.ok(sidebar.current().reviews, "and a redraw leaves the cursor there")
  keys("<CR>")
  t.ok(in_float())
  t.match("Code review", float_title())
  t.match("Enter review · o open in browser · r refresh", vim.inspect(vim.api.nvim_win_get_config(0).footer))
  t.match("app #41 +Add the feature", float_text())
  keys("q")
  t.ok(not in_float())
  t.eq(sidebar.window, vim.api.nvim_get_current_win())
  keys("+")
  t.eq("", vim.api.nvim_get_current_line(), "the cursor can land on the separator")
  local view = vim.fn.winsaveview()
  sidebar.draw()
  t.eq(view, vim.fn.winsaveview(), "a sidebar redraw keeps the cursor on the separator")
end

function T.workspace_keys_say_that_code_review_has_no_workspace()
  setup()
  local said = messages_said()
  for _, key in ipairs({ "a", "d", "s", "gs", "S", "o", "p", "A", "D", "R", "u", "P", "x", "r" }) do
    to_reviews()
    keys(key)
    t.eq({ "Code Review has no workspace." }, said, key)
    said[1] = nil
    t.ok(not in_float() and not chat.active(), key .. " opened something")
  end
end

function T.the_palette_and_the_help_know_code_review()
  setup()
  stub_reviews({ mine = { pull_request(41, "Add the feature") } })
  avi._palette()
  local offered = false
  for _, buffer in ipairs(vim.api.nvim_list_bufs()) do
    offered = offered or vim.api.nvim_buf_is_loaded(buffer) and buffer_text(buffer):find("\n  Code review\n", 1, true) ~= nil
  end
  t.ok(offered, "the palette lists it")
  vim.cmd.stopinsert()
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "Code review" })
  vim.api.nvim_exec_autocmds("TextChanged", { buffer = 0 })
  keys("<CR>")
  wait_for_title("Code review")
  t.match("Add the feature", float_text())
  keys("q")
  vim.api.nvim_set_current_win(sidebar.window)
  keys("?")
  t.match("Enter +on Code Review, ", float_text())
  keys("q")
end

function T.the_list_groups_pull_requests_and_says_what_is_known_of_each()
  setup()
  local elsewhere = pull_request(88, "Move settings to a drawer", { author = "sam", repo = "me/web" })
  elsewhere.project = nil
  stub_reviews({
    mine = {
      pull_request(41, "Show when GitHub needs a new sign-in", { workspace = "w1", status = "review", checks = "passing" }),
      pull_request(212, "Rate-limit the export endpoint", { repo = "me/api", workspace = "w2", status = "archived", archived = true, checks = "failing", draft = true }),
    },
    review = {},
    team = {
      pull_request(230, "Cache the tenant lookup", { author = "maria", workspace = "w3", status = "active", stage = "reviewing", checks = "pending" }),
      elsewhere,
    },
  })
  open_reviews()
  local lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
  t.eq(6, #lines, "a group with nothing in it is left out")
  t.eq(" Yours", lines[1])
  t.match("^  ◆ app #41   Show when GitHub needs a new sign%-in +✓ +2h$", lines[2])
  t.match("^  ▫ api #212  Rate%-limit the export endpoint +draft  ✗ +2h$", lines[3])
  t.eq(" Needs your team's review", lines[4])
  t.match("^  %S+ app #230  Cache the tenant lookup +@maria  ● +2h$", lines[5])
  t.match("^    web #88   Move settings to a drawer +@sam  no project here +2h$", lines[6])
  local width = vim.fn.strdisplaywidth(lines[2])
  for _, row in ipairs({ 3, 5, 6 }) do t.eq(width, vim.fn.strdisplaywidth(lines[row]), "the ages line up") end
  t.eq({ "AviTitle" }, colours_of("Yours"))
  t.eq({ "AviOk" }, colours_of("✓"))
  t.eq({ "AviError" }, colours_of("✗"))
  t.eq({}, colours_of("Cache the tenant"))
  t.eq({ "AviDim" }, colours_of("Move settings"), "without a project it is dimmed")
end

function T.a_long_title_leaves_room_for_the_rest_of_its_row()
  setup()
  stub_reviews({ review = { pull_request(41, ("word "):rep(40), { author = "maria" }) } })
  open_reviews()
  local line = vim.api.nvim_buf_get_lines(0, 1, 2, false)[1]
  t.match("…  @maria +2h$", line)
  t.ok(vim.fn.strdisplaywidth(line) <= vim.api.nvim_win_get_width(0), "the row fits")
end

function T.a_long_title_of_wide_characters_leaves_room_for_the_rest_of_its_row()
  setup()
  local emoji = pull_request(42, ("🎉"):rep(120), { author = "sam", draft = true })
  emoji.project = nil
  stub_reviews({ review = { pull_request(41, ("修复登录页面"):rep(20), { author = "maria" }), emoji } })
  open_reviews()
  local lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
  for _, line in ipairs(lines) do
    t.ok(vim.fn.strdisplaywidth(line) <= vim.api.nvim_win_get_width(0), "the row fits: " .. line)
  end
  t.match("修.*… +@maria +2h$", lines[2])
  t.match("🎉.*… +@sam  draft  no project here +2h$", lines[3])
end

function T.the_three_groups_are_headed_in_order()
  setup()
  stub_reviews({
    team = { pull_request(3, "Three") }, review = { pull_request(2, "Two") }, mine = { pull_request(1, "One") },
  })
  open_reviews()
  local found = vim.tbl_filter(function(line) return not line:find("#", 1, true) end,
    vim.api.nvim_buf_get_lines(0, 0, -1, false))
  t.eq({ " Yours", " Needs your review", " Needs your team's review" }, found)
end

function T.the_list_says_when_it_loads_is_empty_or_could_not_be_fetched()
  setup()
  local reply, calls = stub_reviews({ mine = {}, review = {}, team = {} })
  reply.loading = true
  open_reviews()
  t.eq("  Loading…", (float_text():gsub("^ +", "  ")))
  keys("<CR>")
  reply.loading = false
  avi._on_state()
  t.match("^ +No open pull requests%.$", float_text())
  reply.problem = "GitHub sign-in needed"
  avi._on_state()
  t.match("^ +GitHub sign%-in needed$", float_text())
  reply.problem = "error connecting\n" .. ("check your connection "):rep(8)
  avi._on_state()
  t.match("^ +error connecting\n", float_text())
  for _, line in ipairs(vim.api.nvim_buf_get_lines(0, 0, -1, false)) do
    t.ok(vim.fn.strdisplaywidth(line) <= vim.api.nvim_win_get_width(0), "a long problem is wrapped")
  end
  keys("r")
  t.eq({ refresh = true }, calls.reviews[#calls.reviews], "r works with nothing in the list")
  t.eq(0, #calls.review_start)
  reply.problem, reply.loading = nil, true
  reply.groups = { mine = { pull_request(41, "Add the feature") } }
  avi._on_state()
  t.match("Add the feature", float_text(), "what is known stays while it loads again")
  t.match("Loading…", float_title())
end

function T.the_cursor_passes_over_the_headings()
  setup()
  local _, calls = stub_reviews({
    mine = { pull_request(1, "One"), pull_request(2, "Two") }, team = { pull_request(3, "Three"), pull_request(4, "Four") },
  }, function() return nil, "no" end)
  local said = messages_said()
  open_reviews()
  local function on() return vim.api.nvim_get_current_line():match("#(%d)") end
  t.eq("1", on(), "it starts on the first pull request")
  keys("k")
  t.eq("1", on())
  keys("jj")
  t.eq("3", on())
  keys("k")
  t.eq("2", on())
  keys("2j")
  t.eq("4", on(), "a count counts pull requests")
  keys("j")
  t.eq("4", on())
  -- Other ways to move can land on one, until Neovim tells that the cursor moved.
  keys("gg<CR>")
  t.eq({}, calls.review_start, "a heading starts nothing")
  vim.api.nvim_exec_autocmds("CursorMoved", { buffer = 0 })
  t.eq("1", on())
  keys("<CR>")
  t.eq({ { repo = "me/app", number = 1 } }, calls.review_start)
  t.eq({ "no" }, said)
end

function T.the_list_follows_the_state_and_keeps_the_cursor_on_its_pull_request()
  setup()
  local reply = stub_reviews({ mine = { pull_request(1, "One"), pull_request(2, "Two") } })
  open_reviews()
  keys("j")
  t.match("Two", vim.api.nvim_get_current_line())
  local height = vim.api.nvim_win_get_height(0)
  reply.groups = {
    mine = { pull_request(5, "Five"), pull_request(1, "One"), pull_request(2, "Two", { workspace = "w", status = "needs_input", stage = "asking" }) },
  }
  avi._on_state()
  t.match("%? app #2 +Two", vim.api.nvim_get_current_line())
  t.eq(height + 1, vim.api.nvim_win_get_height(0), "the list grows with it")
  reply.groups = { mine = { pull_request(5, "Five") } }
  avi._on_state()
  t.match("Five", vim.api.nvim_get_current_line())
end

function T.a_running_review_has_a_turning_mark()
  setup()
  local motion, reviews = require("avi.ui.motion"), require("avi.ui.reviews")
  local now, enabled = motion.now, motion.enabled
  t.defer(function() motion.now, motion.enabled = now, enabled end)
  local time = 0
  motion.now, motion.enabled = function() return time end, true
  local _, calls = stub_reviews({ mine = { pull_request(1, "One", { workspace = "w", status = "review", stage = "fixing" }) } })
  open_reviews()
  local buffer = vim.api.nvim_get_current_buf()
  local namespace = vim.api.nvim_get_namespaces()["avi-review-spinners"]
  local function icon()
    local mark = vim.api.nvim_buf_get_extmarks(buffer, namespace, 0, -1, { details = true })[1]
    return mark[4].virt_text[1][1]
  end
  t.eq("⠋", icon())
  keys("w")
  vim.api.nvim_exec_autocmds("CursorMoved", { buffer = buffer })
  local view = vim.fn.winsaveview()
  t.ok(view.col > 0, "horizontal movement stays on the same row")
  local tick = vim.api.nvim_buf_get_changedtick(buffer)
  local asked = #calls.reviews
  time = 120
  reviews.tick()
  t.eq("⠙", icon())
  t.eq(tick, vim.api.nvim_buf_get_changedtick(buffer), "animation leaves the list text alone")
  t.eq(view, vim.fn.winsaveview(), "animation keeps the cursor and viewport")
  t.eq(asked, #calls.reviews, "without asking the background process")
  avi._on_state()
  t.eq(tick, vim.api.nvim_buf_get_changedtick(buffer), "an unchanged review list stays in place during a state refresh")
end

function T.picking_a_pull_request_opens_the_session_of_its_review()
  local repo = setup()
  local id = client.call("start", { directory = repo, text = "ECHO reviewer" }).session
  local _, calls = stub_reviews({ mine = { pull_request(41, "Add the feature") } }, function() return { session = id } end)
  client.state.sessions[id] = nil -- the background process made it just now
  open_reviews()
  keys("<CR>")
  t.wait(function() return chat.active() and chat.active().id == id end, 3000, "the session did not open")
  t.eq({ { repo = "me/app", number = 41 } }, calls.review_start)
  vim.wait(50)
  t.ok(not in_float(), "the list is gone")
  t.ok(vim.api.nvim_get_current_win() ~= sidebar.window, "the session keeps the focus")
end

function T.picking_one_with_an_archived_session_unarchives_it_only_after_a_yes()
  local repo = setup()
  local id = client.call("start", { directory = repo, text = "ECHO reviewer" }).session
  local _, calls = stub_reviews({ mine = { pull_request(41, "Add the feature") } }, function(params)
    if not params.unarchive then return nil, "It is archived.", { error = "It is archived.", archived = true, name = "Rate limits" } end
    return { session = id }
  end)
  open_reviews()
  keys("<CR>")
  wait_for_title("is archived")
  t.eq(' This pull request\'s session "Rate limits" is archived. Un-archive it to review? ',
    vim.api.nvim_win_get_config(0).title[1][1])
  vim.wait(50)
  keys("n")
  vim.wait(50)
  t.eq(1, #calls.review_start, "no starts nothing")
  t.ok(title_has("Code review"), "and leads back to the list")
  keys("<CR>")
  wait_for_title("is archived")
  keys("y")
  t.wait(function() return chat.active() and chat.active().id == id end, 3000, "the session did not open")
  t.eq({ repo = "me/app", number = 41, unarchive = true }, calls.review_start[3])
  t.eq(3, #calls.review_start)
end

function T.picking_one_asks_before_a_review_beside_a_working_session_or_in_a_new_workspace()
  local repo = setup()
  local id = client.call("start", { directory = repo, text = "ECHO reviewer" }).session
  local _, calls = stub_reviews({ mine = { pull_request(41, "Add the feature") } }, function(params)
    if not params.unarchive then return nil, "archived", { archived = true, name = "Rate limits" } end
    if not params.fresh then return nil, "gone", { branch_gone = true } end
    if not params.anyway then return nil, "busy", { busy = true } end
    return { session = id }
  end)
  open_reviews()
  keys("<CR>")
  wait_for_title("is archived")
  keys("y")
  wait_for_title("Its branch no longer exists. Review in a new workspace instead?")
  keys("y")
  wait_for_title("A session in this workspace is still working. Review anyway?")
  keys("y")
  t.wait(function() return chat.active() and chat.active().id == id end, 3000, "the session did not open")
  t.eq({ repo = "me/app", number = 41, unarchive = true, fresh = true, anyway = true }, calls.review_start[4],
    "each answer is remembered")
end

-- Reviews that start in the background. What `ends[1]` holds is how the start
-- ended: what client.call returns for it. It is told once.
local function slow_reviews(groups)
  local ends = {}
  local _, calls = stub_reviews(groups, function() return { starting = true } end, function()
    if not ends[1] then return { starting = true } end
    return unpack(table.remove(ends, 1), 1, 3)
  end)
  return ends, calls
end
local starting_title = "Code review · Starting the review…"

function T.a_review_starts_while_the_list_stays_usable()
  local repo = setup()
  local id = client.call("start", { directory = repo, text = "ECHO reviewer" }).session
  local ends, calls = slow_reviews({ mine = { pull_request(41, "Add the feature"), pull_request(42, "Another") } })
  local said = messages_said()
  open_reviews()
  local list = vim.api.nvim_get_current_win()
  keys("<CR>")
  t.ok(title_has(starting_title))
  t.match("^  ◌ app #41", vim.api.nvim_get_current_line(), "its row has the mark of a running review")
  avi._on_state()
  t.eq({ { repo = "me/app", number = 41 } }, calls.review_outcome)
  t.ok(title_has(starting_title), "nothing changes until it has ended")
  keys("j")
  t.match("^    app #42", vim.api.nvim_get_current_line())
  keys("<CR>")
  t.eq({ "A review is already starting." }, said)
  t.eq(1, #calls.review_start)
  t.eq(list, vim.api.nvim_get_current_win())
  keys("r")
  t.ok(title_has(starting_title))

  ends[1] = { { session = id, workspace = "w" } }
  avi._on_state()
  t.wait(function() return chat.active() and chat.active().id == id end, 3000, "the session did not open")
  t.ok(not vim.api.nvim_win_is_valid(list), "the list is gone")
  local asked = #calls.review_outcome
  avi._on_state()
  t.eq(asked, #calls.review_outcome, "nothing is pending any more")
  t.eq(1, #said)
end

function T.a_question_that_comes_after_the_start_leads_to_another_one()
  setup()
  local ends, calls = slow_reviews({ mine = { pull_request(41, "Add the feature") } })
  open_reviews()
  keys("<CR>")
  ends[1] = { nil, "It is archived.", { error = "It is archived.", archived = true, name = "Rate limits" } }
  avi._on_state()
  wait_for_title('This pull request\'s session \\"Rate limits\\" is archived. Un-archive it to review?')
  keys("y")
  t.wait(function() return #calls.review_start == 2 end)
  t.eq({ repo = "me/app", number = 41, unarchive = true }, calls.review_start[2])
  t.ok(title_has(starting_title))
  avi._on_state()
  t.eq({ repo = "me/app", number = 41 }, calls.review_outcome[2])
end

function T.an_enter_meant_for_the_list_does_not_answer_a_question_that_just_appeared()
  setup()
  local ends, calls = slow_reviews({ mine = { pull_request(41, "Add the feature") } })
  local function ask()
    ends[1] = { nil, "It is still working.", { error = "It is still working.", busy = true } }
    avi._on_state()
    wait_for_title("A session in this workspace is still working. Review anyway?")
  end
  open_reviews()
  keys("<CR>")
  ask()
  keys("<CR>")
  vim.wait(50)
  t.eq(1, #calls.review_start, "Enter starts nothing")
  t.ok(title_has(" Code review "), "and leads back to the list")
  keys("<CR>")
  ask()
  keys("y")
  t.wait(function() return #calls.review_start == 3 end)
  t.eq({ repo = "me/app", number = 41, anyway = true }, calls.review_start[3])
end

function T.enter_answers_yes_to_an_ordinary_question()
  setup()
  local agreed = 0
  require("avi.ui.picker").confirm("Sure?", function() agreed = agreed + 1 end)
  keys("<CR>")
  t.wait(function() return agreed == 1 end)
end

function T.a_start_that_fails_later_says_why_and_leaves_the_list_open()
  setup()
  local ends = slow_reviews({ mine = { pull_request(41, "Add the feature") } })
  local said = messages_said()
  open_reviews()
  keys("<CR>")
  ends[1] = { nil, "GitHub did not answer. Try again.", { error = "GitHub did not answer. Try again." } }
  avi._on_state()
  t.wait(function() return #said > 0 end)
  t.eq({ "GitHub did not answer. Try again." }, said)
  t.ok(title_has(" Code review "))
  t.match("^    app #41", vim.api.nvim_get_current_line())
  -- The background process was restarted meanwhile, so it knows of no start.
  keys("<CR>")
  ends[1] = { {} }
  avi._on_state()
  t.wait(function() return #said > 1 end)
  t.eq("avi no longer knows how the start of this review ended. Pick the pull request again.", said[2])
  t.ok(title_has(" Code review "))
end

function T.a_start_that_ends_after_the_list_was_closed_only_tells_of_a_failure()
  local repo = setup()
  local id = client.call("start", { directory = repo, text = "ECHO reviewer" }).session
  local ends, calls = slow_reviews({ mine = { pull_request(41, "Add the feature") } })
  local said = messages_said()
  open_reviews()
  keys("<CR>")
  keys("q")
  avi._on_state()
  t.eq(1, #calls.review_outcome, "the start goes on")
  ends[1] = { nil, "It is archived.", { error = "It is archived.", archived = true, name = "Rate limits" } }
  avi._on_state()
  avi._on_state()
  vim.wait(50)
  t.eq({ "It is archived." }, said, "a question is only told")
  t.ok(not in_float())

  open_reviews()
  t.ok(title_has(" Code review "))
  keys("<CR>")
  keys("q")
  ends[1] = { { session = id, workspace = "w" } }
  avi._on_state()
  vim.wait(50)
  t.eq(nil, chat.active())
  t.ok(not in_float())
  t.eq(1, #said)
end

function T.the_background_process_is_polled_for_how_a_start_ended()
  setup()
  local bin, path = t.tmp(), vim.env.PATH
  t.write(bin .. "/gh", "#!/bin/sh\nsleep 0.5\necho 'no such pull request' >&2\nexit 1\n")
  t.sh(bin, "chmod +x gh")
  vim.env.PATH = bin .. ":" .. path
  t.defer(function() vim.env.PATH = path end)
  local call, reply = client.call, { groups = { mine = { pull_request(41, "Add the feature") } } }
  t.defer(function() client.call = call end)
  client.call = function(method, params)
    if method == "reviews" then return vim.deepcopy(reply) end
    return call(method, params)
  end
  local said = messages_said()
  open_reviews()
  local began = vim.uv.now()
  keys("<CR>")
  t.ok(vim.uv.now() - began < 400, "the call does not wait for GitHub")
  t.ok(title_has(starting_title))
  t.wait(function() return #said > 0 end, 3000, "the failure was not noticed")
  t.eq({ "no such pull request" }, said)
  t.ok(title_has(" Code review "))
end

function T.a_review_that_cannot_start_says_why_and_leaves_the_list_open()
  setup()
  local why = "Your checkout is on main. Switch it to feature first."
  stub_reviews({ mine = { pull_request(41, "Add the feature") } }, function() return nil, why, { wrong_branch = true } end)
  local said = messages_said()
  open_reviews()
  keys("<CR>")
  vim.wait(50)
  t.eq({ why }, said)
  t.ok(title_has(" Code review "), "the title no longer says that it starts")
end

function T.a_pull_request_without_a_project_only_says_so()
  setup()
  local pr = pull_request(88, "Move settings", { repo = "me/web" })
  pr.project = nil
  local _, calls = stub_reviews({ mine = { pr } })
  local said = messages_said()
  open_reviews()
  keys("<CR>")
  vim.wait(50)
  t.eq({}, calls.review_start)
  t.eq({ "avi has no project for me/web." }, said)
  t.ok(title_has("Code review"), "the list stays")
end

function T.the_list_refreshes_and_opens_the_browser_without_closing()
  setup()
  local reply, calls = stub_reviews({ mine = { pull_request(1, "One"), pull_request(2, "Two") } })
  local opened, open = {}, vim.ui.open
  vim.ui.open = function(url) opened[#opened + 1] = url end
  t.defer(function() vim.ui.open = open end)
  open_reviews()
  t.eq({}, calls.reviews[1], "opening it takes what is known")
  keys("jo")
  t.eq({ "https://github.com/me/app/pull/2" }, opened)
  reply.groups = { mine = { pull_request(2, "Two, renamed") } }
  keys("r")
  t.eq({ refresh = true }, calls.reviews[#calls.reviews])
  t.match("Two, renamed", vim.api.nvim_get_current_line())
end

function T.the_list_closes_when_the_user_goes_elsewhere()
  setup()
  local _, calls = stub_reviews({ mine = { pull_request(1, "One") } })
  open_reviews()
  local list = vim.api.nvim_get_current_win()
  avi._palette()
  vim.wait(50)
  t.ok(vim.api.nvim_win_is_valid(list), "the palette on top of it leaves it open")
  vim.cmd.stopinsert()
  keys("<Esc>")
  t.eq(list, vim.api.nvim_get_current_win(), "and leads back to it")
  avi.new_session()
  local composer = vim.api.nvim_get_current_win()
  t.wait(function() return not vim.api.nvim_win_is_valid(list) end, 3000, "the list is still there")
  t.eq(composer, vim.api.nvim_get_current_win(), "without taking the focus back")
  local asked = #calls.reviews
  avi._on_state()
  t.eq(asked, #calls.reviews, "a closed list asks for nothing")
end

-- A session, the sidebar cursor on it, and where the stand-ins log.
local function browser_setup()
  setup()
  local dir = t.tmp()
  vim.env.AVI_KB = vim.env.AVI_ROOT .. "/tests/bin/kb"
  vim.env.AVI_OPEN = vim.env.AVI_ROOT .. "/tests/bin/open"
  vim.env.FAKE_KB_DIR = dir
  vim.api.nvim_set_current_win(sidebar.window)
  keys("n")
  send("hello")
  local id = active_id()
  settled(id)
  vim.api.nvim_set_current_win(sidebar.window)
  return client.state.workspaces[session(id).workspace], dir
end

function T.O_opens_the_workspaces_browser_on_the_dev_servers_url()
  local workspace, dir = browser_setup()
  daemon._state().workspaces[workspace.id].dev = { status = "running", port = 4000, url = "http://localhost:4000" }
  keys("O")
  t.match("%-%-name avi%-" .. vim.pesc(workspace.id) .. " http://localhost:4000\n$", t.read(dir .. "/open.log"))
end

function T.O_shares_the_startup_check_with_agent_window_requests()
  local workspace, dir = browser_setup()
  local messages, notify = {}, vim.notify
  vim.notify = function(message) messages[#messages + 1] = message end
  t.defer(function() vim.notify = notify end)

  local result = assert(client.call("browser_open", { workspace = workspace.id, url = "https://example.com" }))
  t.eq(true, result.opened)
  local opened = t.read(dir .. "/open.log")
  t.match("https://example%.com\n$", opened)
  keys("O")
  t.eq("The shared browser is opening.", messages[1])
  t.eq(opened, t.read(dir .. "/open.log"))
end

function T.O_says_that_a_cloud_session_has_no_shared_browser()
  local _, dir = browser_setup()
  local messages, notify = {}, vim.notify
  vim.notify = function(message) messages[#messages + 1] = message end
  t.defer(function() vim.notify = notify end)
  client.state.workspaces["finch@avi-x"] = { id = "finch@avi-x", cloud = "avi-x" }
  require("avi").browser("finch@avi-x")
  t.eq({ "The shared browser works only for sessions on this computer." }, messages)
  t.eq(nil, vim.uv.fs_stat(dir .. "/open.log"))
end

function T.O_works_without_a_dev_server_and_says_when_kb_is_missing()
  local workspace, dir = browser_setup()
  local messages, notify = {}, vim.notify
  vim.notify = function(message) messages[#messages + 1] = message end
  t.defer(function() vim.notify = notify end)
  keys("O")
  t.match("%-%-name avi%-" .. vim.pesc(workspace.id) .. "\n$", t.read(dir .. "/open.log"))
  t.eq({}, messages)

  vim.env.AVI_KB = "/nonexistent/kb"
  keys("O")
  t.match("brew install graiz/tap/kittybrowser", messages[1])
  t.eq(1, #vim.split(vim.trim(t.read(dir .. "/open.log")), "\n"), "no window without kb")
end

return T
