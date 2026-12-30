local t = require("helpers")
local daemon = require("avi.daemon")
local T = {}

local function call(method, params)
  local reply = daemon.call(method, params)
  if reply.error then error(method .. ": " .. reply.error, 2) end
  return reply.result
end

local function setup(settings)
  daemon._reset()
  t.defer(daemon._reset)
  local fake = t.tmp()
  vim.env.AVI_CLAUDE = vim.env.AVI_ROOT .. "/tests/bin/claude"
  vim.env.AVI_CODEX = vim.env.AVI_ROOT .. "/tests/bin/codex"
  vim.env.AVI_GEMINI, vim.env.AVI_GEMINI_DIR = vim.env.AVI_ROOT .. "/tests/bin/agy", t.tmp()
  vim.env.FAKE_CLAUDE_DIR = fake
  vim.env.AVI_SOCKET = "avi-test-" .. vim.fn.getpid()
  t.write(vim.env.AVI_CONFIG, vim.json.encode(vim.tbl_extend("force", { dev_autostart = false }, settings or {})))
  return fake
end

local function session(id) return daemon._state().sessions[id] end
local function workspace(id) return daemon._state().workspaces[id] end
local function items(id, kind)
  return vim.tbl_filter(function(item) return not kind or item.type == kind end, daemon._transcript(id).items)
end
local function idle(id, timeout)
  t.wait(function()
    local s = session(id)
    return s and s.agent ~= "active" and s.agent ~= "not_started" and #s.queue == 0
  end, timeout or 10000, "session did not settle: " .. vim.inspect(session(id)))
end
local function invocations(fake)
  local list = {}
  for line in (t.read(fake .. "/invocations.jsonl") or ""):gmatch("[^\n]+") do list[#list + 1] = vim.json.decode(line) end
  return list
end
local function last_text(id)
  local list = items(id, "assistant")
  return list[#list] and list[#list].text
end

function T.start_creates_a_worktree_runs_the_prompt_and_titles_everything()
  setup()
  local repo = t.repo()
  local started = call("start", { directory = repo, text = "hello" })
  local ws = workspace(started.workspace)
  t.eq("preparing", ws.status)
  idle(started.session)
  t.eq("ready", ws.status)
  t.eq(true, ws.managed)
  t.ok(vim.startswith(ws.dir, vim.env.AVI_STATE_DIR .. "/worktrees/"))
  t.eq("main", ws.base)
  local s = session(started.session)
  t.eq("done", s.agent)
  t.eq(true, s.unread)
  t.eq("Friendly greeting", s.name)
  t.eq("Friendly greeting", ws.name)
  t.eq("Hello there", s.preview)
  t.ok(s.tool_session_id)
  t.eq(200000, s.context_window)
  t.eq(100, s.context_tokens)
  t.eq(0.01, s.cost)
  local list = items(started.session)
  t.eq("user", list[1].type)
  t.eq("hello", list[1].text)
  t.eq("assistant", list[2].type)
  t.eq("Hello there", list[2].text, "title tag must be stripped")
  t.eq(2, #list)
  t.wait(function() return ws.branch == "avi/" .. ws.slug .. "-friendly-greeting" end, 3000,
    "branch should be renamed after the title: " .. tostring(ws.branch))
  t.eq(ws.branch, t.sh(ws.dir, "git branch --show-current"))
end

function T.start_outside_git_and_without_worktree_uses_the_directory()
  local fake = setup()
  local dir = t.tmp()
  local started = call("start", { directory = dir, text = "ECHO" })
  idle(started.session)
  local ws = workspace(started.workspace)
  t.eq(nil, ws.managed)
  t.eq(dir, ws.cwd)
  t.eq(dir, invocations(fake)[1].cwd)

  local repo = t.repo()
  t.sh(repo, "mkdir sub")
  started = call("start", { directory = repo .. "/sub", text = "ECHO", worktree = false })
  idle(started.session)
  ws = workspace(started.workspace)
  t.eq(repo, ws.dir)
  t.eq(repo .. "/sub", ws.cwd)
  t.eq(repo, ws.repository)
  t.eq("main", ws.branch)
end

function T.subdirectory_is_preserved_inside_a_worktree()
  local fake = setup()
  local repo = t.repo({ ["apps/web/index.js"] = "x\n" })
  local started = call("start", { directory = repo .. "/apps/web", text = "ECHO" })
  idle(started.session)
  local ws = workspace(started.workspace)
  t.eq(ws.dir .. "/apps/web", ws.cwd)
  t.eq(ws.cwd, invocations(fake)[1].cwd)
end

function T.a_suggested_prompt_follows_the_turn_until_the_next_message()
  local fake = setup()
  local id = call("start", { directory = t.repo(), text = "SUGGEST" }).session
  t.wait(function() return session(id).suggestion end, 5000, "no suggestion arrived")
  t.eq("write tests for it", session(id).suggestion)
  t.eq("done", session(id).agent)
  t.wait(function() return t.read(fake .. "/exited") end, 3000, "the process should exit once it has suggested")
  call("send", { session = id, text = "ECHO" })
  t.eq(nil, session(id).suggestion)
  idle(id)
  t.match("TURN%[1%]", last_text(id), "the conversation is resumed")
end

function T.suggested_prompts_can_be_turned_off()
  local fake = setup({ suggestions = false })
  local id = call("start", { directory = t.repo(), text = "SUGGEST" }).session
  idle(id)
  t.ok(not vim.tbl_contains(invocations(fake)[1].args, "--prompt-suggestions"))
  t.ok(t.read(fake .. "/exited"), "nothing keeps the process after its turn")
  t.eq(nil, session(id).suggestion)
end

function T.a_suggestion_for_an_earlier_turn_is_ignored()
  local fake = setup()
  local id = call("start", { directory = t.repo(), text = "SUGGESTLATE" }).session
  idle(id)
  t.eq(nil, t.read(fake .. "/exited"), "the turn is done before the process exits")
  call("send", { session = id, text = "ECHO" })
  idle(id)
  t.wait(function() return t.read(fake .. "/exited") end)
  vim.wait(200)
  t.eq(nil, session(id).suggestion)
end

function T.a_process_with_nothing_to_suggest_is_let_go()
  local fake = setup()
  local claude = daemon._providers.claude
  local wait_ms = claude.suggestion_ms
  claude.suggestion_ms = 200
  t.defer(function() claude.suggestion_ms = wait_ms end)
  local id = call("start", { directory = t.repo(), text = "ECHO" }).session
  idle(id)
  t.wait(function() return t.read(fake .. "/exited") end, 3000, "the process should be told to exit")
  vim.wait(100)
  t.eq("done", session(id).agent)
  t.eq(nil, session(id).suggestion)
end

function T.a_turn_lasts_until_its_background_tasks_are_done()
  setup()
  local id = call("start", { directory = t.repo(), text = "BACKGROUND" }).session
  idle(id)
  t.eq("It finished", last_text(id))
end

function T.messages_queue_while_active_and_drain_in_order()
  setup()
  local started = call("start", { directory = t.repo(), text = "ECHO one" })
  local id = started.session
  call("send", { session = id, text = "ECHO two" })
  call("send", { session = id, text = "ECHO three" })
  t.eq(3, #session(id).queue)
  idle(id)
  local replies = vim.tbl_map(function(item) return item.text:match("PROMPT%[(.-)%]") end, items(id, "assistant"))
  t.eq({ "ECHO one", "ECHO two", "ECHO three" }, replies)
  local users = vim.tbl_map(function(item) return item.text end, items(id, "user"))
  t.eq({ "ECHO one", "ECHO two", "ECHO three" }, users)
end

function T.interrupt_stops_the_turn_and_keeps_the_queue()
  local fake = setup()
  local started = call("start", { directory = t.repo(), text = "SLOW" })
  local id = started.session
  t.wait(function() return t.read(fake .. "/slow-started") end)
  call("send", { session = id, text = "ECHO later" })
  t.eq(1, #session(id).queue)
  call("interrupt", { session = id })
  t.wait(function() return session(id).agent == "stopped" end)
  t.eq(1, #session(id).queue, "a user interrupt must not start queued messages")
  t.eq("Interrupted", items(id, "notice")[1].text)
  t.eq("Working on it", items(id, "assistant")[1].text)
  -- A new message goes first; the queue follows once its turn is over.
  t.eq({ started = true }, call("send", { session = id, text = "ECHO newest" }))
  t.eq({ "ECHO later" }, vim.tbl_map(function(message) return message.text end, session(id).queue))
  idle(id)
  t.match("ECHO newest", items(id, "assistant")[2].text)
  t.match("ECHO later", items(id, "assistant")[3].text)
end

function T.a_message_sent_while_an_interrupt_is_landing_runs_next()
  local fake = setup()
  local started = call("start", { directory = t.repo(), text = "SLOW" })
  local id = started.session
  t.wait(function() return t.read(fake .. "/slow-started") end)
  call("send", { session = id, text = "ECHO queued" })
  call("interrupt", { session = id })
  t.eq("active", session(id).agent, "the turn has not stopped yet")
  call("send", { session = id, text = "ECHO newest" })
  call("send", { session = id, text = "ECHO after" })
  idle(id)
  local replies = vim.tbl_map(function(item) return item.text:match("PROMPT%[(.-)%]") end, items(id, "assistant"))
  t.eq({ "ECHO newest", "ECHO queued", "ECHO after" }, vim.list_slice(replies, 2))
end

function T.any_queued_message_can_be_sent_after_an_interrupt()
  local fake = setup()
  local started = call("start", { directory = t.repo(), text = "SLOW" })
  local id = started.session
  t.wait(function() return t.read(fake .. "/slow-started") end)
  for _, text in ipairs({ "ECHO one", "ECHO two", "ECHO three" }) do call("send", { session = id, text = text }) end
  call("interrupt", { session = id })
  t.wait(function() return session(id).agent == "stopped" end)
  call("queue_steer", { session = id, index = 2 })
  idle(id)
  local replies = vim.tbl_map(function(item) return item.text:match("PROMPT%[(.-)%]") end, items(id, "assistant"))
  t.eq({ "ECHO two", "ECHO one", "ECHO three" }, vim.list_slice(replies, 2))
end

function T.steer_interrupts_and_runs_the_message_next()
  local fake = setup()
  local started = call("start", { directory = t.repo(), text = "SLOW" })
  local id = started.session
  t.wait(function() return t.read(fake .. "/slow-started") end)
  call("send", { session = id, text = "ECHO queued" })
  call("send", { session = id, text = "ECHO steer", steer = true })
  idle(id)
  local replies = vim.tbl_map(function(item) return item.text:match("PROMPT%[(.-)%]") end, items(id, "assistant"))
  t.eq({ "ECHO steer", "ECHO queued" }, vim.list_slice(replies, 2))
  t.eq(0, #items(id, "notice"), "steering is not reported as an interruption")
  t.eq("done", session(id).agent)
end

function T.approval_allow_deny_and_allow_for_session()
  setup({ permission = "ask" })
  local started = call("start", { directory = t.repo(), text = "WRITE" })
  local id = started.session
  local ws = workspace(started.workspace)
  t.wait(function() return session(id) and #session(id).requests == 1 end)
  local request = session(id).requests[1]
  t.eq("approval", request.kind)
  t.eq("Write", request.tool)
  t.match("written.txt", request.detail.file_path)
  t.eq("active", session(id).agent)
  call("respond", { session = id, request = request.id, response = { decision = "allow" } })
  idle(id)
  t.eq("from the agent\n", t.read(ws.cwd .. "/written.txt"))
  t.eq(0, #session(id).requests)
  local tool = items(id, "tool")[1]
  t.eq("done", tool.status)
  t.eq("File created", tool.output)
  t.match("permissions=null", last_text(id))

  call("send", { session = id, text = "WRITE again" })
  t.wait(function() return #session(id).requests == 1 end)
  call("respond", { session = id, request = session(id).requests[1].id, response = { decision = "deny" } })
  idle(id)
  t.match("Skipped: The user declined", last_text(id))
  t.match("Declined", items(id, "notice")[1].text)

  call("send", { session = id, text = "WRITE third" })
  t.wait(function() return #session(id).requests == 1 end)
  call("respond", { session = id, request = session(id).requests[1].id, response = { decision = "allow_session" } })
  idle(id)
  t.match("acceptEdits", last_text(id))
  local stale = daemon.call("respond", { session = id, request = "nope", response = { decision = "allow" } })
  t.match("no longer pending", stale.error)
end

function T.a_message_during_a_request_answers_it()
  setup({ permission = "ask" })
  local started = call("start", { directory = t.repo(), text = "WRITE" })
  local id = started.session
  t.wait(function() return session(id) and #session(id).requests == 1 end)
  local reply = call("send", { session = id, text = "use another file" })
  t.ok(reply.answered)
  idle(id)
  t.match("Skipped: use another file", last_text(id))
  t.eq(0, #session(id).queue)
end

function T.question_is_answered_with_choices_or_text()
  setup()
  local started = call("start", { directory = t.repo(), text = "ASK" })
  local id = started.session
  t.wait(function() return session(id) and #session(id).requests == 1 end)
  local request = session(id).requests[1]
  t.eq("question", request.kind)
  t.eq("Red or blue?", request.questions[1].question)
  t.eq("Blue", request.questions[1].options[2].label)
  t.eq("question", items(id, "question")[1].type)
  call("respond", { session = id, request = request.id, response = { answers = { ["Red or blue?"] = "Blue" } } })
  idle(id)
  t.eq("You chose Blue", last_text(id))
  t.eq("Blue", items(id, "question")[1].answers["Red or blue?"])

  call("send", { session = id, text = "ASK again" })
  t.wait(function() return #session(id).requests == 1 end)
  call("respond", { session = id, request = session(id).requests[1].id, response = { message = "neither, green" } })
  idle(id)
  t.eq("You said: neither, green", last_text(id))
end

local fix_question = {
  header = "Review", question = "What next?",
  options = { { label = "Fix the findings" }, { label = "Leave it" } },
}

-- A session whose turn has ended, and the answers its own questions get.
local function own_question_setup()
  local fake = setup()
  local id = call("start", { directory = t.repo(), text = "ECHO" }).session
  idle(id)
  local answered = {}
  daemon.on_answer("test-step", function(asked, answer, data)
    answered[#answered + 1] = { session = asked.id, answer = answer, data = data, waiting = #asked.requests }
  end)
  return id, answered, fake
end

function T.avi_asks_a_question_of_its_own()
  local id = own_question_setup()
  call("session_update", { session = id, fields = { unread = false } })
  local request_id = daemon.ask(session(id), "test-step", fix_question, { round = 1 })
  t.eq(1, #session(id).requests)
  local request = session(id).requests[1]
  t.eq(request_id, request.id)
  t.match("^own%-%d+$", request.id)
  t.eq("question", request.kind)
  t.eq("test-step", request.own)
  t.eq({ fix_question }, request.questions)
  t.eq({ round = 1 }, request.data)
  t.eq(true, session(id).unread)
  local item = items(id, "question")[1]
  t.eq(item.id, request.item)
  t.eq({ fix_question }, item.questions)
  t.eq("done", session(id).agent)
end

function T.an_answer_to_avis_own_question_goes_to_its_step()
  local id, answered = own_question_setup()
  local first = daemon.ask(session(id), "test-step", fix_question, { round = 1 })
  local response = { answers = { ["What next?"] = "Fix the findings" } }
  call("respond", { session = id, request = first, response = response })
  t.eq({ { session = id, answer = "Fix the findings", data = { round = 1 }, waiting = 0 } }, answered)
  t.eq({}, session(id).requests)
  t.eq("Fix the findings", items(id, "question")[1].answers["What next?"])
  t.match("no longer pending", daemon.call("respond", { session = id, request = first, response = response }).error)

  local second = daemon.ask(session(id), "test-step", fix_question)
  t.ok(second ~= first, "a late answer to the first question must not reach the second")
  call("respond", { session = id, request = second, response = { message = "only the first one" } })
  t.eq("only the first one", answered[2].answer)
  t.eq("only the first one", items(id, "question")[2].answer_text)
  t.eq(2, #answered)
end

function T.avis_own_question_needs_no_agent_process()
  local id, answered, fake = own_question_setup()
  -- Changing the model closes the agent's process.
  call("session_update", { session = id, fields = { model = "other" } })
  local request = daemon.ask(session(id), "test-step", fix_question)
  call("respond", { session = id, request = request, response = { answers = { ["What next?"] = "Leave it" } } })
  t.eq("Leave it", answered[1].answer)
  t.eq("done", session(id).agent)
  t.eq(1, #invocations(fake), "no agent was started for it")
end

function T.a_message_withdraws_avis_own_question()
  local id, answered = own_question_setup()
  local request = daemon.ask(session(id), "test-step", fix_question)
  t.eq({ started = true }, call("send", { session = id, text = "ECHO something else" }))
  t.eq({}, session(id).requests)
  idle(id)
  t.match("ECHO something else", last_text(id))
  t.eq("(not answered)", items(id, "question")[1].answer_text)
  t.match("no longer pending", daemon.call("respond", { session = id, request = request }).error)
  t.eq({}, answered)
end

function T.avis_own_question_survives_a_restart()
  local id, answered = own_question_setup()
  local first = daemon.ask(session(id), "test-step", fix_question, { round = 2, files = { "a.lua" } })
  daemon._reset()
  daemon.load()
  t.eq(1, #session(id).requests)
  t.eq(first, session(id).requests[1].id)
  call("respond", { session = id, request = first, response = { answers = { ["What next?"] = "Leave it" } } })
  t.eq({ { session = id, answer = "Leave it", data = { round = 2, files = { "a.lua" } }, waiting = 0 } }, answered)
  t.eq({}, session(id).requests)
  t.eq("Leave it", items(id, "question")[1].answers["What next?"])
  t.ok(daemon.ask(session(id), "test-step", fix_question) ~= first, "ids are not used again after a restart")
end

function T.a_lost_transcript_does_not_block_messages_while_avis_question_waits()
  local id = own_question_setup()
  daemon.ask(session(id), "test-step", fix_question)
  daemon._reset()
  os.remove(vim.env.AVI_STATE_DIR .. "/transcripts/" .. id .. ".jsonl")
  call("send", { session = id, text = "ECHO again" })
  t.eq({}, session(id).requests)
  idle(id)
  t.match("ECHO again", last_text(id))
end

function T.an_agents_question_does_not_survive_a_restart()
  setup()
  local id = call("start", { directory = t.repo(), text = "ASK" }).session
  t.wait(function() return session(id) and #session(id).requests == 1 end)
  daemon._reset()
  daemon.load()
  t.eq({}, session(id).requests)
end

function T.avis_own_question_stays_when_nothing_knows_its_step()
  local id = own_question_setup()
  local request = daemon.ask(session(id), "unknown-step", fix_question)
  t.match("Send a message", daemon.call("respond", { session = id, request = request, response = { message = "x" } }).error)
  t.eq(1, #session(id).requests)
end

function T.avi_does_not_ask_while_the_agent_works()
  setup()
  local id = call("start", { directory = t.repo(), text = "ASK" }).session
  t.wait(function() return session(id) and #session(id).requests == 1 end)
  local ok, err = pcall(daemon.ask, session(id), "test-step", fix_question)
  t.eq(false, ok)
  t.match("still working", err.avi)
  t.eq(1, #session(id).requests)
  t.eq(1, #items(id, "question"))
end

function T.plan_review_approve_revise_and_new_session()
  local fake = setup({ permission = "edits" })
  local started = call("start", { directory = t.repo(), text = "PLAN", mode = "plan" })
  local id = started.session
  t.wait(function() return session(id) and #session(id).requests == 1 end)
  t.ok(vim.tbl_contains(invocations(fake)[1].args, "plan"))
  local request = session(id).requests[1]
  t.eq("plan", request.kind)
  t.match("Do the thing", request.plan)
  t.match("Do the thing", items(id, "plan")[1].text)
  call("respond", { session = id, request = request.id, response = { message = "add tests first" } })
  idle(id)
  t.eq("Revising: Please revise the plan: add tests first", last_text(id))
  t.eq("plan", session(id).mode)
  t.eq("revise", items(id, "plan")[1].decision)

  call("send", { session = id, text = "PLAN v2" })
  t.wait(function() return #session(id).requests == 1 end)
  call("respond", { session = id, request = session(id).requests[1].id, response = { decision = "approve" } })
  idle(id)
  t.match("Implementing.*acceptEdits", last_text(id))
  t.eq("code", session(id).mode, "approving a plan leaves plan mode")

  call("session_update", { session = id, fields = { mode = "plan" } })
  call("send", { session = id, text = "PLAN v3" })
  t.wait(function() return #session(id).requests == 1 end)
  local created = call("plan_new_session", { session = id, request = session(id).requests[1].id })
  idle(created.session)
  t.wait(function() return session(id).agent == "stopped" end)
  t.eq(started.workspace, session(created.session).workspace)
  t.match("^Implement the following plan:\n\n# Plan", items(created.session, "user")[1].text)
  t.eq("code", session(created.session).mode)
end

function T.turns_resume_and_lost_conversations_replay_history()
  local fake = setup()
  local started = call("start", { directory = t.repo(), text = "ECHO first" })
  local id = started.session
  idle(id)
  local resume = session(id).tool_session_id
  call("send", { session = id, text = "ECHO second" })
  idle(id)
  local second = invocations(fake)[2].args
  t.eq(resume, second[#second])
  t.eq("--resume", second[#second - 1])
  t.match("TURN%[1%]", last_text(id))

  os.remove(fake .. "/" .. resume)
  call("send", { session = id, text = "ECHO third" })
  idle(id)
  t.eq("done", session(id).agent)
  local text = last_text(id)
  t.match("<conversation%-history>", text)
  t.match("User: ECHO first", text)
  t.match("ECHO third%]", text)
  t.ok(session(id).tool_session_id ~= resume)
  t.eq(3, #items(id, "user"), "the replayed message is not duplicated")
end

function T.failures_are_reported_and_do_not_drain_the_queue()
  setup()
  local started = call("start", { directory = t.repo(), text = "FAIL" })
  local id = started.session
  call("send", { session = id, text = "ECHO never" })
  t.wait(function() return session(id).agent == "failed" end)
  t.match("boom: the fake failed", session(id).error)
  t.eq("error", items(id, "notice")[1].level)
  t.eq(1, #session(id).queue)

  local other = call("start", { directory = t.repo(), text = "ERROR_RESULT" })
  t.wait(function() return session(other.session).agent == "failed" end)
  t.match("overloaded", session(other.session).error)
end

function T.missing_cli_fails_cleanly()
  setup()
  vim.env.AVI_CLAUDE = "/nonexistent/claude"
  local started = call("start", { directory = t.repo(), text = "hello" })
  t.wait(function() return session(started.session).agent == "failed" end)
  t.match("not installed", session(started.session).error)
end

function T.delegated_work_survives_daemon_restart_without_a_transcript_watch()
  setup()
  local id = call("start", { directory = t.repo(), text = "TOOLS" }).session
  idle(id)
  local list = session(id).delegates
  t.eq(1, #list)
  t.eq("Explore: Explore the code", list[1].label)
  t.eq("done", list[1].status)
  daemon._reset()
  local poll = call("poll", { rev = 0 })
  t.eq(nil, poll.transcripts)
  t.eq(list, poll.state.sessions[id].delegates)
end

function T.tools_subagents_and_todos_are_normalized()
  setup()
  local started = call("start", { directory = t.repo(), text = "TOOLS" })
  local id = started.session
  idle(id)
  local tools = items(id, "tool")
  t.eq("Bash", tools[1].name)
  t.eq("ls -la", tools[1].input.command)
  t.eq("README.md\n", tools[1].output)
  t.eq("done", tools[1].status)
  t.eq("Task", tools[2].name)
  t.eq("Read", tools[3].name)
  t.eq(tools[2].id, tools[3].parent)
  local todos = items(id, "todos")
  t.eq(1, #todos)
  t.eq({ text = "Second", status = "in_progress" }, todos[1].todos[2])
  local texts = items(id, "assistant")
  t.eq(tools[2].id, texts[1].parent)
  t.eq("All done", session(id).preview, "the preview skips subagent output")
end

function T.modes_and_permissions_become_cli_flags_and_prefixes()
  local fake = setup({ permission = "auto", model = "opus", effort = "high" })
  local started = call("start", { directory = t.repo(), text = "ECHO q", mode = "ask" })
  idle(started.session)
  local args = invocations(fake)[1].args
  t.ok(vim.tbl_contains(args, "bypassPermissions"))
  t.ok(vim.tbl_contains(args, "--disallowed-tools"))
  t.eq("opus", args[vim.fn.index(args, "--model") + 2])
  t.eq("high", args[vim.fn.index(args, "--effort") + 2])
  t.match("PROMPT%[Do NOT modify any files", last_text(started.session))
  local busy = daemon.call("session_update", { session = started.session, fields = { mode = "code" } })
  t.eq(nil, busy.error)
  call("send", { session = started.session, text = "ECHO again" })
  idle(started.session)
  t.match("PROMPT%[ECHO again%]", last_text(started.session))
end

function T.sessions_are_told_about_the_shared_browser_when_kb_is_installed()
  local fake = setup({})
  t.stub_os("Darwin")
  local function prompt()
    local all = invocations(fake)
    local args = all[#all].args
    return args[vim.fn.index(args, "--append-system-prompt") + 2]
  end
  local first = call("start", { directory = t.repo(), text = "ECHO go" })
  idle(first.session)
  t.ok(not prompt():find("kb ctl", 1, true), "nothing without kb")

  -- Installed while avi runs: the next turn knows.
  vim.env.AVI_KB = vim.env.AVI_ROOT .. "/tests/bin/kb"
  local before = #invocations(fake)
  call("send", { session = first.session, text = "ECHO again" })
  idle(first.session)
  t.eq(before + 1, #invocations(fake))
  t.match("kb ctl %-i avi%-" .. vim.pesc(session(first.session).workspace) .. " ", prompt())

  -- Not only managed worktrees.
  local plain = call("start", { directory = t.repo(), text = "ECHO go", worktree = false })
  idle(plain.session)
  t.match("kb ctl %-i avi%-", prompt())
  t.match("avi%-title", prompt())
  t.ok(not prompt():find("save your work", 1, true))
end

function T.deleting_a_workspace_removes_its_browsers_logins()
  setup({})
  local started = call("start", { directory = t.repo(), text = "ECHO go" })
  idle(started.session)
  local id = session(started.session).workspace
  local profile = vim.env.AVI_KB_DIR .. "/profiles/avi-" .. id
  vim.fn.mkdir(profile, "p")

  call("archive", { workspace = id, force = true })
  t.ok(workspace(id).archived_at, "it has a conversation, so it is kept")
  t.ok(vim.uv.fs_stat(profile), "archiving keeps the logins: the workspace may come back")
  call("delete", { workspace = id })
  t.wait(function() return vim.uv.fs_stat(profile) == nil end, 2000, "the profile is still there")
end

function T.the_configured_model_is_not_given_to_another_agent()
  setup({ provider = "codex", model = "gpt-fake", effort = "medium" })
  local started = call("start", { directory = t.repo(), text = "ECHO q", provider = "claude" })
  idle(started.session)
  t.eq({ "", "" }, { session(started.session).model, session(started.session).effort })
  local tab = session(call("session_create", { workspace = started.workspace }).session)
  t.eq({ "codex", "gpt-fake", "medium" }, { tab.provider, tab.model, tab.effort })
end

function T.worktree_sessions_are_told_to_commit_and_allowed_to()
  local fake = setup({ permission = "ask" })
  local started = call("start", { directory = t.repo(), text = "ECHO go" })
  idle(started.session)
  local args = invocations(fake)[1].args
  local prompt = args[vim.fn.index(args, "--append-system-prompt") + 2]
  t.match("avi%-title", prompt)
  t.match("silently save your work: 1%. git add %-A  2%. Commit", prompt)
  t.ok(not prompt:find("git push", 1, true), "pushing is opt-in")
  t.match("created from main", prompt)
  t.ok(vim.tbl_contains(args, "Bash(git commit:*)"))

  -- The user's own checkout is never committed to automatically.
  local plain = call("start", { directory = t.repo(), text = "ECHO go", worktree = false })
  idle(plain.session)
  args = invocations(fake)[2].args
  t.ok(not vim.tbl_contains(args, "Bash(git commit:*)"))
  t.ok(not args[vim.fn.index(args, "--append-system-prompt") + 2]:find("save your work", 1, true))

  t.write(vim.env.AVI_CONFIG, vim.json.encode({ dev_autostart = false, autosave = "push" }))
  local pushing = call("start", { directory = t.repo(), text = "ECHO go" })
  idle(pushing.session)
  args = invocations(fake)[3].args
  t.match("git push %-u origin HEAD", args[vim.fn.index(args, "--append-system-prompt") + 2])
  t.ok(vim.tbl_contains(args, "Bash(git push:*)"))
end

function T.attachments_reach_the_agent()
  setup()
  local dir = t.tmp()
  local image = dir .. "/pixel.png"
  t.write(image, "\137PNG\r\n\26\n fake")
  local started = call("start", {
    directory = t.repo(), text = "ECHO look", labels = { "pixel.png", "notes.txt" },
    parts = { { type = "localImage", path = image }, { type = "text", text = "[Avi attachment: \"notes.txt\"]\nremember" } },
  })
  idle(started.session)
  t.match("IMAGES%[1%]", last_text(started.session))
  t.match("remember", last_text(started.session))
  t.eq({ "pixel.png", "notes.txt" }, items(started.session, "user")[1].attachments)
end

function T.setup_runs_before_the_first_prompt_and_env_files_are_copied()
  local fake = setup({ setup = "sleep 0.3; echo installed > setup-ran.txt" })
  local repo = t.repo({ [".gitignore"] = ".env\nsetup-ran.txt\n" })
  t.write(repo .. "/.env", "KEY=1\n")
  local started = call("start", { directory = repo, text = "ECHO go" })
  local ws = workspace(started.workspace)
  t.wait(function() return ws.setup and ws.setup.status == "running" end)
  t.eq(0, #invocations(fake), "the agent waits for setup")
  idle(started.session)
  t.eq("completed", ws.setup.status)
  t.eq("installed\n", t.read(ws.dir .. "/setup-ran.txt"))
  t.eq("KEY=1\n", t.read(ws.dir .. "/.env"))
end

function T.failed_setup_does_not_block_the_prompt_and_can_be_retried()
  setup({ setup = "echo nope; test -f fixed" })
  local started = call("start", { directory = t.repo(), text = "ECHO go" })
  idle(started.session)
  local ws = workspace(started.workspace)
  t.eq("ready", ws.status)
  t.eq("failed", ws.setup.status)
  t.match("nope", t.read(ws.setup.log))
  t.match("Setup failed", items(started.session, "notice")[1].text)
  t.eq("done", session(started.session).agent)
  t.write(ws.dir .. "/fixed", "")
  call("retry", { workspace = ws.id })
  t.wait(function() return ws.setup.status == "completed" end)
end

function T.dev_server_autostarts_and_archive_cleans_up()
  setup({ dev = "exec python3 -m http.server $PORT --bind 127.0.0.1", dev_autostart = true })
  local repo = t.repo()
  local started = call("start", { directory = repo, text = "ECHO go" })
  local ws = workspace(started.workspace)
  t.wait(function() return ws.dev and ws.dev.status == "running" end, 15000)
  t.match("^http://localhost:%d+$", ws.dev.url)
  idle(started.session)
  call("dev", { workspace = ws.id, action = "stop" })
  t.wait(function() return ws.dev.status == "stopped" end)
  call("open", { workspace = ws.id })
  t.eq("stopped", ws.dev.status, "a server the user stopped stays stopped")
  call("dev", { workspace = ws.id, action = "start" })
  t.wait(function() return ws.dev.status == "running" end, 15000)

  t.write(ws.dir .. "/wip.txt", "wip\n")
  local refused = daemon.call("archive", { workspace = ws.id })
  t.match("uncommitted", refused.error)
  t.eq(true, refused.dirty)
  t.eq(nil, ws.archived_at)
  t.ok(vim.uv.fs_stat(ws.dir))
  call("archive", { workspace = ws.id, force = true })
  t.ok(ws.archived_at)
  t.eq(nil, ws.dev)
  t.wait(function() return not vim.uv.fs_stat(ws.dir) end, 5000, "worktree should be removed")
  t.wait(function() return t.sh(repo, "git worktree list --porcelain | grep -c avi/ || true") == "0" end, 5000)
  t.match("archived", daemon.call("send", { session = started.session, text = "x" }).error)
  call("delete", { workspace = ws.id })
  t.eq(nil, workspace(ws.id))
  t.eq(nil, session(started.session))
end

function T.only_a_bounded_number_of_dev_servers_run()
  setup({ dev = "exec python3 -m http.server $PORT --bind 127.0.0.1", dev_autostart = true, max_dev_servers = 1 })
  local repo = t.repo()
  local first = workspace(call("start", { directory = repo }).workspace)
  t.wait(function() return first.dev and first.dev.status == "running" end, 15000)
  local second = workspace(call("start", { directory = repo }).workspace)
  t.wait(function() return second.dev and second.dev.status == "running" end, 15000)
  t.wait(function() return first.dev.status == "stopped" end)
end

function T.spotlight_mirrors_commits_into_the_main_checkout()
  setup()
  local repo = t.repo()
  local started = call("start", { directory = repo, text = "COMMIT" })
  idle(started.session)
  local ws = workspace(started.workspace)
  t.eq(true, call("spotlight", { workspace = ws.id }).spotlight)
  t.eq("feature\n", t.read(repo .. "/feature.txt"))
  t.eq(ws.id, daemon._state().spotlights[repo].workspace)
  -- The next commit in the workspace follows without being asked.
  t.write(ws.dir .. "/feature.txt", "feature v2\n")
  t.sh(ws.dir, "git commit -qam v2")
  daemon._spotlight_sync()
  t.wait(function()
    return daemon._state().spotlights[repo].synced_commit == t.sh(ws.dir, "git rev-parse HEAD")
  end, 5000)
  t.eq("feature v2\n", t.read(repo .. "/feature.txt"))
  -- Editing the main checkout pauses following instead of overwriting the edit.
  t.write(repo .. "/README.md", "my edit\n")
  t.write(ws.dir .. "/feature.txt", "feature v3\n")
  t.sh(ws.dir, "git commit -qam v3")
  daemon._spotlight_sync()
  t.wait(function() return daemon._state().spotlights[repo].paused end, 5000)
  t.eq("feature v2\n", t.read(repo .. "/feature.txt"))
  t.eq("my edit\n", t.read(repo .. "/README.md"))
  t.match("Spotlight could not restore", daemon.call("archive", { workspace = ws.id }).error)
  t.sh(repo, "git checkout -q README.md")
  call("archive", { workspace = ws.id })
  t.eq("main", t.sh(repo, "git branch --show-current"), "archiving puts the main checkout back")
  t.eq(nil, daemon._state().spotlights[repo])

  local plain = call("start", { directory = t.repo(), worktree = false })
  t.match("own worktree", daemon.call("spotlight", { workspace = plain.workspace }).error)
end

function T.archiving_an_empty_workspace_deletes_it()
  setup()
  local started = call("start", { directory = t.repo() })
  local ws = workspace(started.workspace)
  t.wait(function() return ws.status == "ready" end)
  t.eq("not_started", session(started.session).agent)
  call("archive", { workspace = ws.id })
  t.eq(nil, workspace(ws.id))
  t.wait(function() return not vim.uv.fs_stat(ws.dir) end)
end

function T.git_summary_follows_the_agent()
  setup()
  local started = call("start", { directory = t.repo(), text = "COMMIT" })
  idle(started.session)
  local ws = workspace(started.workspace)
  t.wait(function()
    local summary = ws.git
    return summary and summary.ahead == 1 and summary.files == 1 and summary.added == 1 and summary.dirty == false
  end, 5000, vim.inspect(ws.git))
end

function T.fork_branches_from_the_source_commit_with_history()
  setup()
  local repo = t.repo()
  local started = call("start", { directory = repo, text = "COMMIT" })
  idle(started.session)
  call("send", { session = started.session, text = "ECHO more" })
  idle(started.session)
  local first_reply = items(started.session, "assistant")[1]
  local forked = call("fork", { session = started.session, item = first_reply.id })
  local ws = workspace(forked.workspace)
  t.wait(function() return ws.status == "ready" end)
  t.eq("feature\n", t.read(ws.dir .. "/feature.txt"), "fork starts from the source workspace's commit")
  t.eq(started.workspace, ws.forked_from)
  t.eq("main", ws.base)
  t.eq(2, #items(forked.session), "history up to the chosen message")
  call("send", { session = forked.session, text = "ECHO continue" })
  idle(forked.session)
  t.match("<conversation%-history>.*User: COMMIT.*Assistant: Committed", last_text(forked.session))
  t.ok(not last_text(forked.session):find("ECHO more", 1, true))
end

function T.switching_provider_or_adding_a_session_carries_context()
  setup()
  local started = call("start", { directory = t.repo(), text = "ECHO one" })
  idle(started.session)
  local second = call("session_create", { workspace = started.workspace, source = started.session, text = "ECHO two" })
  idle(second.session)
  t.eq(started.workspace, session(second.session).workspace)
  t.match("<conversation%-history>.*User: ECHO one", last_text(second.session))
  t.eq(session(started.session).cwd, session(second.session).cwd)
  local only = daemon.call("session_delete", { session = second.session })
  t.eq(nil, only.error)
  t.match("only session", daemon.call("session_delete", { session = started.session }).error)
end

function T.poll_returns_state_once_and_transcript_increments()
  setup()
  local first = call("poll", { rev = 0 })
  t.ok(first.state)
  t.eq(nil, call("poll", { rev = first.rev }).state)
  local started = call("start", { directory = t.repo(), text = "hello" })
  local id = started.session
  local snapshot = call("poll", { rev = first.rev, cursors = { [id] = vim.NIL } })
  t.ok(snapshot.state.sessions[id])
  t.eq(true, snapshot.transcripts[id].reset)
  local cursor = snapshot.transcripts[id].cursor
  idle(id)
  local update = call("poll", { rev = snapshot.rev, cursors = { [id] = cursor } })
  local ops = update.transcripts[id].ops
  t.ok(#ops >= 3)
  local streamed = ""
  for _, op in ipairs(ops) do
    if op.delta then streamed = streamed .. op.delta.text end
  end
  t.eq("Hello there", streamed, "streamed text hides the title tag")
  t.eq(nil, call("poll", { rev = update.rev, cursors = { [id] = update.transcripts[id].cursor } }).transcripts)
  t.eq(true, call("poll", { rev = update.rev, cursors = { [id] = 99999 } }).transcripts[id].reset)
end

function T.state_survives_a_restart()
  local fake = setup()
  local started = call("start", { directory = t.repo(), text = "hello" })
  idle(started.session)
  local slow = call("start", { directory = t.repo(), text = "SLOW" })
  t.wait(function() return t.read(fake .. "/slow-started") end)
  vim.wait(300)
  daemon._reset()
  t.eq(nil, session(started.session))
  call("poll", { rev = 0 })
  t.eq("done", session(started.session).agent)
  t.eq("Friendly greeting", workspace(started.workspace).name)
  t.eq(2, #items(started.session))
  t.eq("stopped", session(slow.session).agent)
  t.match("restarted", items(slow.session, "notice")[1].text)
  call("send", { session = started.session, text = "ECHO back" })
  idle(started.session)
  t.match("TURN%[1%]", last_text(started.session))
end

function T.terminal_sessions_run_in_tmux()
  if vim.fn.executable("tmux") ~= 1 then return end
  setup()
  local tmux = require("avi.tmux")
  t.defer(function() tmux.run({ "kill-server" }) end)
  local started = call("start", { directory = t.repo(), text = "hello" })
  idle(started.session)
  local created = call("session_create", {
    workspace = started.workspace, kind = "terminal", provider = "custom", command = "sleep 300",
  })
  t.ok(tmux.sessions()[created.session])
  t.eq("terminal", session(created.session).kind)
  call("session_delete", { session = created.session })
  t.eq(nil, tmux.sessions()[created.session])

  local shell = call("session_create", { workspace = started.workspace, kind = "terminal", provider = "shell" })
  t.eq("off", vim.trim(tmux.run({ "show-options", "-t", shell.session, "-v", "status" }).stdout))
  call("archive", { workspace = started.workspace })
  t.eq(nil, tmux.sessions()[shell.session], "archiving ends the workspace's terminals")
  t.eq(nil, session(shell.session), "and drops them from the list")
  t.ok(session(started.session), "the conversation is kept")
end

-- Floating terminals: shells of a project, with what they run.
local function floating(directory, number)
  local tmux, floats = require("avi.tmux"), require("avi.floats")
  local name = floats.session(floats.name(directory), number)
  t.ok(tmux.create(name, directory, { "/bin/sh" }))
  return {
    name = name,
    type = function(...) tmux.run({ "send-keys", "-t", "=" .. name .. ":", ... }) end,
    live = function() return tmux.sessions()[name] ~= nil end,
  }
end

-- What a UI is told once the daemon has looked again.
local function terminals(project)
  for _ = 1, 5 do daemon.tick() end
  vim.wait(300)
  return (call("poll", {}).terminals or {})[project]
end

local function shows(project, expected)
  local found
  t.wait(function()
    found = terminals(project)
    return vim.deep_equal(found, expected)
  end, 6000, "expected " .. vim.inspect(expected))
end

local function floating_setup()
  if vim.fn.executable("tmux") ~= 1 then return end
  setup()
  t.defer(function() require("avi.tmux").run({ "kill-server" }) end)
  return true
end

function T.the_ui_is_told_which_floating_terminals_run_something()
  if not floating_setup() then return end
  local repo = t.repo()
  local id = call("project_create", { directory = repo }).project
  local one, two, ten = floating(repo, 1), floating(repo, 2), floating(repo, 10)
  one.type("sleep 301", "Enter")
  ten.type("/bin/sleep 302 &", "Enter")
  shows(id, { { number = 1, command = "sleep 301" }, { number = 10, command = "sleep 302" } })
  local rev = call("poll", {}).rev
  terminals(id)
  t.eq(rev, call("poll", {}).rev, "nothing changed, so there is nothing to redraw")
  two.type("sleep 303", "Enter")
  one.type("C-c")
  shows(id, { { number = 2, command = "sleep 303" }, { number = 10, command = "sleep 302" } })
  daemon.shutdown()
  t.ok(not (t.read(vim.env.AVI_STATE_DIR .. "/state.json") or ""):find("sleep 30", 1, true), "commands are not written to disk")
  two.type("C-c")
  ten.type("kill %1", "Enter")
  shows(id, nil)
end

function T.a_floating_terminal_starts_in_a_folder_with_a_hash_in_its_name()
  if not floating_setup() then return end
  local directory = t.tmp() .. "/C#Projects"
  vim.fn.mkdir(directory, "p")
  local one = floating(directory, 1)
  local pane = require("avi.tmux").run({ "display-message", "-p", "-t", "=" .. one.name .. ":", "#{pane_current_path}" })
  t.match("/C#Projects$", vim.trim(pane.stdout))
end

function T.commands_are_shortened_without_changing_what_they_say()
  if not floating_setup() then return end
  local repo = t.repo()
  local id = call("project_create", { directory = repo }).project
  local script = t.tmp() .. "/serve"
  t.write(script, "read line\n")
  local one, two, three = floating(repo, 1), floating(repo, 2), floating(repo, 3)
  one.type("/bin/sh " .. script .. " -v /host/data:/srv/data", "Enter")
  two.type("sleep 301 " .. ("0"):rep(400), "Enter")
  three.type("sh -c 'read line' /a/b/", "Enter")
  local found
  t.wait(function()
    found = terminals(id)
    return found and #found == 3
  end, 6000)
  t.eq("sh serve -v /host/data:/srv/data", found[1].command)
  t.eq(200, #found[2].command, "nobody reads the rest")
  t.eq("sh -c read line /a/b/", found[3].command)
end

function T.the_command_in_front_is_shown_before_one_in_the_background()
  if not floating_setup() then return end
  local repo = t.repo()
  local id = call("project_create", { directory = repo }).project
  local one = floating(repo, 1)
  one.type("sleep 301 &", "Enter")
  one.type("sleep 302", "Enter")
  shows(id, { { number = 1, command = "sleep 302" } })
end

function T.deleting_a_project_ends_its_floating_terminals_and_no_others()
  if not floating_setup() then return end
  local repo, other = t.repo(), t.repo()
  local id = call("project_create", { directory = repo }).project
  local twin = call("project_create", { directory = repo, name = "Twin" }).project
  call("project_create", { directory = other })
  local one, twelve, foreign = floating(repo, 1), floating(repo, 12), floating(other, 1)
  call("project_delete", { project = twin })
  t.ok(one.live() and twelve.live(), "another project in the same folder still has them")
  call("project_delete", { project = id })
  t.eq({ false, false, true }, { one.live(), twelve.live(), foreign.live() })
end

function T.archiving_or_deleting_a_workspace_leaves_the_projects_terminals_alone()
  if not floating_setup() then return end
  local repo = t.repo()
  local one = floating(repo, 1)
  for _, method in ipairs({ "archive", "delete" }) do
    local started = call("start", { directory = repo, text = "hello" })
    idle(started.session)
    -- Before terminals belonged to projects, each workspace had its own.
    local tmux, old = require("avi.tmux"), "float-" .. started.workspace
    for _, name in ipairs({ old, old .. "_2", old .. "-2" }) do t.ok(tmux.create(name, repo, { "sleep", "300" })) end
    call(method, { workspace = started.workspace })
    t.ok(one.live(), method)
    local live = tmux.sessions()
    t.eq({ nil, nil, true }, { live[old], live[old .. "_2"], live[old .. "-2"] }, "only an older version's terminals end")
  end
end

-- An IDE for a workspace, stopped when the test ends. Shown on a screen only when
-- there is something to edit in it.
local function start_ide(directory, text)
  local helpers = require("ide_helpers")
  helpers.isolate()
  local address = helpers.start(directory)
  if not text then return address end
  helpers.attach(address)
  local server = helpers.server(address)
  server.lua("vim.cmd.edit('README.md'); vim.api.nvim_buf_set_lines(0, 0, -1, false, { ... })", text)
  return address, server
end

function T.archiving_stops_the_workspaces_ide()
  if vim.fn.executable("tmux") ~= 1 then return end
  setup()
  local ide = require("avi.ide")
  for _, method in ipairs({ "archive", "delete" }) do
    local started = call("start", { directory = t.repo(), text = "hello" })
    idle(started.session)
    local ws = workspace(started.workspace)
    local address = start_ide(ws.dir)
    t.ok(ide.running(address))
    call(method, { workspace = ws.id })
    t.eq(false, ide.running(address), method)
    t.wait(function() return not vim.uv.fs_stat(ws.dir) end, 5000, "worktree should be removed")
  end
end

-- That is the main checkout's, which others may be using.
function T.archiving_a_workspace_without_a_worktree_leaves_the_ide_alone()
  if vim.fn.executable("tmux") ~= 1 then return end
  setup()
  local repo = t.repo()
  local address, server = start_ide(repo, "changed")
  for _, hidden in ipairs({ false, true }) do
    if hidden then server.lua("vim.api.nvim_list_uis = function() return {} end") end
    for _, method in ipairs({ "archive", "delete" }) do
      local started = call("start", { directory = repo, text = "hello", worktree = false })
      idle(started.session)
      t.eq(repo, workspace(started.workspace).dir)
      call(method, { workspace = started.workspace })
    end
  end
  server.lua("vim.cmd('edit!')") -- one with nothing unsaved would be stopped
  local started = call("start", { directory = repo, text = "hello", worktree = false })
  idle(started.session)
  call("archive", { workspace = started.workspace })
  t.eq(true, require("avi.ide").running(address))
end

-- A configuration can write files as its Neovim quits.
function T.what_the_ide_writes_as_it_stops_counts_as_uncommitted()
  if vim.fn.executable("tmux") ~= 1 then return end
  setup()
  local started = call("start", { directory = t.repo(), text = "hello" })
  idle(started.session)
  local ws = workspace(started.workspace)
  local address, server = start_ide(ws.dir, "changed")
  server.lua([[
    vim.cmd("edit!")
    vim.api.nvim_list_uis = function() return {} end
    vim.api.nvim_create_autocmd("VimLeavePre", { command = "call writefile(['notes'], 'notes.txt')" })
  ]])
  local refused = daemon.call("archive", { workspace = ws.id })
  t.eq(false, require("avi.ide").running(address))
  t.eq(true, refused.dirty)
  t.eq(nil, ws.archived_at)
  t.eq("notes\n", t.read(ws.dir .. "/notes.txt"))
end

-- Its worktree must not go while it still runs there.
function T.a_workspace_whose_ide_is_slow_to_stop_is_not_archived_yet()
  if vim.fn.executable("tmux") ~= 1 then return end
  setup()
  local started = call("start", { directory = t.repo(), text = "hello" })
  idle(started.session)
  local ws = workspace(started.workspace)
  local _, server = start_ide(ws.dir, "changed")
  local pid = server.lua([[
    vim.cmd("edit!")
    vim.api.nvim_list_uis = function() return {} end
    vim.api.nvim_create_autocmd("VimLeavePre", { callback = function()
      vim.uv.sleep(6000)
      vim.fn.writefile({ "notes" }, "notes.txt")
    end })
    return vim.fn.getpid()
  ]])
  local function archive(force) return daemon.call("archive", { workspace = ws.id, force = force }) end
  t.eq("The workspace's IDE is still stopping.", archive(true).error)
  t.eq(nil, ws.archived_at)
  t.wait(function() return vim.uv.kill(pid, 0) ~= 0 end, 8000, "the IDE never stopped")
  t.eq("notes\n", t.read(ws.dir .. "/notes.txt"))
  t.eq(true, archive().dirty)
  t.eq(true, archive(true).result)
  t.ok(ws.archived_at)
end

-- avi's screen asks about them first; whatever comes past it loses nothing.
function T.a_workspace_with_unsaved_ide_files_is_not_archived_even_when_forced()
  if vim.fn.executable("tmux") ~= 1 then return end
  setup()
  local started = call("start", { directory = t.repo(), text = "hello" })
  idle(started.session)
  local ws = workspace(started.workspace)
  local _, server = start_ide(ws.dir, "changed")
  local function refusal() return daemon.call("archive", { workspace = ws.id, force = true }).error end
  t.eq("The workspace's IDE is on another screen.", refusal())
  server.lua("vim.api.nvim_list_uis = function() return {} end")
  t.eq("The workspace's IDE has unsaved files.", refusal())
  local pid = server.lua("return vim.fn.getpid()")
  vim.uv.kill(pid, "sigstop")
  local why = refusal()
  vim.uv.kill(pid, "sigcont")
  t.eq("The workspace's IDE is not answering.", why)
  t.eq(nil, ws.archived_at)
  t.ok(vim.uv.fs_stat(ws.dir))
  t.eq("changed", server.lua("return vim.fn.getline(1)"))
end

-- Regression tests from review ---------------------------------------------------

function T.text_mentioning_the_title_tag_is_not_lost()
  setup()
  local started = call("start", { directory = t.repo(), text = "TITLEDOC" })
  idle(started.session)
  t.eq("The `<avi-title>` tag names a session. Put it first in a reply.", last_text(started.session))
  t.eq("TITLEDOC", session(started.session).name, "a mention is not a title")
  call("send", { session = started.session, text = "TRAILING" })
  idle(started.session)
  t.eq("Use the comparison a <", last_text(started.session))
end

function T.title_filter_only_hides_a_leading_tag()
  local common = require("avi.provider.common")
  local feed = common.title_filter()
  local shown, title = "", nil
  for _, chunk in ipairs({ " <avi-", "title>Fix it</avi", "-title>\n\nDone. Use `<avi-title>` like <", "so." }) do
    local fresh, found = feed(chunk)
    shown, title = shown .. fresh, found or title
  end
  t.eq("Done. Use `<avi-title>` like <so.", shown)
  t.eq("Fix it", title)
  feed = common.title_filter()
  t.eq("", (feed("<avi")))
  t.eq("<avify> x", (feed("fy> x")))
  t.eq("unclosed <avi-title>x", (common.strip_title("unclosed <avi-title>x")))
  t.eq("<avi-title>never closed", (common.strip_title("<avi-title>never closed")))
end

function T.a_turn_in_a_deleted_directory_fails_cleanly()
  for _, provider in ipairs({ "claude", "codex", "gemini" }) do
    setup({ provider = provider })
    local dir = t.tmp()
    local started = call("start", { directory = dir, text = "ECHO one", worktree = false })
    local id = started.session
    idle(id)
    call("session_update", { session = id, fields = { permission = "auto" } })
    vim.fn.delete(dir, "rf")
    daemon.call("send", { session = id, text = "ECHO two" })
    t.wait(function() return session(id).agent == "failed" end, 3000, provider .. " session is stuck " .. session(id).agent)
    t.ok(session(id).error)
  end
end

function T.null_token_counts_do_not_break_or_hang_a_turn()
  setup()
  local started = call("start", { directory = t.repo(), text = "NULLFIELDS" })
  local id = started.session
  idle(id)
  t.eq({}, vim.tbl_filter(function(item) return item.level == "error" end, items(id, "notice")))
  t.eq(3, session(id).context_tokens)
  call("send", { session = id, text = "NULLRESULT" })
  t.wait(function() return session(id).agent == "active" end)
  t.wait(function() return session(id).agent ~= "active" end, 4000, "the turn never ended")
  t.eq("done", session(id).agent)
end

function T.history_stays_valid_utf8_when_truncated()
  local common = require("avi.provider.common")
  local text = "a" .. string.rep("é", 7000)
  local history = common.history({ { type = "user", text = text }, { type = "assistant", text = "ok" } })
  t.eq(history, vim.fn.list2str(vim.fn.str2list(history, true), true), "history must be valid UTF-8")
  local trimmed = common.trim("a" .. string.rep("é", 12000))
  t.eq(trimmed, vim.fn.list2str(vim.fn.str2list(trimmed, true), true))
end

function T.a_subdirectory_missing_from_the_base_branch_does_not_strand_the_first_prompt()
  local fake = setup()
  local repo = t.repo()
  t.sh(repo, "mkdir -p apps/new")
  local started = call("start", { directory = repo .. "/apps/new", text = "ECHO go" })
  idle(started.session)
  t.eq("done", session(started.session).agent)
  t.eq(workspace(started.workspace).dir, invocations(fake)[1].cwd)
end

-- A `gh` that reports a merged pull request for the current branch once the
-- file named by $FAKE_GH_MERGED exists, and an open one before that if
-- $FAKE_GH_OPEN exists.
local function fake_gh()
  local bin = t.tmp()
  t.write(bin .. "/gh", table.concat({
    "#!/bin/sh",
    'state=OPEN; [ -f "$FAKE_GH_MERGED" ] && state=MERGED',
    '[ -f "$FAKE_GH_MERGED" ] || [ -f "$FAKE_GH_OPEN" ] || exit 1',
    [[printf '{"url":"https://example.com/pr/1","state":"%s","number":1,"title":"t","headRefName":"%s"}\n' "$state" "$(git branch --show-current)"]],
    "",
  }, "\n"))
  vim.fn.setfperm(bin .. "/gh", "rwxr-xr-x")
  local path = vim.env.PATH
  vim.env.PATH = bin .. ":" .. path
  vim.env.FAKE_GH_MERGED, vim.env.FAKE_GH_OPEN = bin .. "/merged", bin .. "/open"
  t.defer(function() vim.env.PATH, vim.env.FAKE_GH_MERGED, vim.env.FAKE_GH_OPEN = path, nil, nil end)
  return bin .. "/merged", bin .. "/open"
end

function T.a_pull_request_that_was_already_merged_does_not_archive_a_new_workspace()
  local fake = setup()
  local merged = fake_gh()
  local repo = t.repo()
  t.sh(repo, "git switch -q -c feature && git update-ref refs/remotes/origin/feature HEAD")
  t.write(merged, "1")
  local started = call("start", { directory = repo, text = "SLOW", worktree = false })
  local ws = workspace(started.workspace)
  t.wait(function() return t.read(fake .. "/slow-started") end)
  t.wait(function() return ws.pr ~= nil end, 5000, "the pull request should be noticed")
  vim.wait(300)
  t.eq(nil, ws.archived_at, "a session just started in the user's checkout must not be archived")
  t.eq("active", session(started.session).agent, "the first turn must keep running")
end

function T.a_merge_archives_only_once_the_agent_is_idle()
  local fake = setup()
  local merged, open = fake_gh()
  local repo = t.repo()
  local started = call("start", { directory = repo, text = "SLOW" })
  local ws = workspace(started.workspace)
  t.wait(function() return t.read(fake .. "/slow-started") end)
  t.sh(repo, "git update-ref refs/remotes/origin/" .. ws.branch .. " " .. ws.branch)
  t.write(open, "1")
  call("refresh", { workspace = ws.id })
  t.wait(function() return ws.pr and ws.pr.state == "open" end, 5000, "the open pull request should be noticed")
  t.write(merged, "1")
  call("refresh", { workspace = ws.id })
  t.wait(function() return ws.pr.state == "merged" end, 5000)
  vim.wait(300)
  t.eq("active", session(started.session).agent, "the running turn must not be stopped")
  t.eq(nil, ws.archived_at)
  t.ok(vim.uv.fs_stat(ws.dir), "the worktree must stay while the agent uses it")
  call("interrupt", { session = started.session })
  t.wait(function() return ws.archived_at ~= nil end, 5000, "an idle merged workspace is archived")
end

function T.a_merged_workspace_with_unsaved_ide_files_is_not_archived_automatically()
  local ide = require("avi.ide")
  local original = ide.busy
  t.defer(function() ide.busy = original end)
  local asked, unsaved = nil, true
  ide.busy = function(directory)
    asked = directory
    return unsaved
  end
  setup()
  local merged, open = fake_gh()
  local repo = t.repo()
  local started = call("start", { directory = repo, text = "hello" })
  local ws = workspace(started.workspace)
  idle(started.session)
  -- Its branch gets another name after the first turn.
  t.wait(function() return ws.branch:find("friendly") end, 3000)
  t.sh(repo, "git update-ref refs/remotes/origin/" .. ws.branch .. " " .. ws.branch)
  t.write(open, "1")
  call("refresh", { workspace = ws.id })
  t.wait(function() return ws.pr and ws.pr.state == "open" end, 5000, "the open pull request should be noticed")
  t.write(merged, "1")
  call("refresh", { workspace = ws.id })
  t.wait(function() return ws.pr.state == "merged" and asked end, 5000, "the IDE was not asked")
  t.eq(ws.dir, asked)
  vim.wait(300)
  t.eq(nil, ws.archived_at)
  t.ok(vim.uv.fs_stat(ws.dir))
  unsaved = false
  call("refresh", { workspace = ws.id })
  t.wait(function() return ws.archived_at ~= nil end, 5000, "with nothing unsaved it is archived")
  t.wait(function() return not vim.uv.fs_stat(ws.dir) end, 5000, "worktree should be removed")
end

function T.a_github_sign_in_problem_keeps_the_known_pull_request_until_it_is_solved()
  setup()
  local _, open = fake_gh()
  local repo = t.repo()
  t.sh(repo, "git switch -q -c feature && git update-ref refs/remotes/origin/feature HEAD")
  t.write(open, "1")
  local ws = workspace(call("start", { directory = repo, worktree = false }).workspace)
  t.wait(function() return ws.pr end, 5000, "the pull request should be noticed")
  local gh = vim.fs.dirname(open) .. "/gh"
  local working = t.read(gh)
  t.write(gh, "#!/bin/sh\nexit 4\n")
  call("refresh", { workspace = ws.id })
  t.wait(function() return ws.pr_error end, 5000, "the sign-in problem should be noticed")
  t.eq("GitHub sign-in needed", ws.pr_error)
  t.eq(1, ws.pr and ws.pr.number, "the pull request is still there")
  t.write(gh, working)
  call("refresh", { workspace = ws.id })
  t.wait(function() return not ws.pr_error end, 5000, "signing in clears the problem")
  t.eq(1, ws.pr.number)
end

function T.a_refresh_that_ends_after_archiving_keeps_the_pull_request()
  setup()
  local _, open = fake_gh()
  local repo = t.repo()
  t.sh(repo, "git switch -q -c feature && git update-ref refs/remotes/origin/feature HEAD")
  t.write(open, "1")
  local started = call("start", { directory = repo, worktree = false, text = "hello" })
  local ws = workspace(started.workspace)
  idle(started.session)
  t.wait(function() return ws.pr end, 5000, "the pull request should be noticed")
  -- As when the worktree is removed under a slow lookup: gh finds nothing.
  local gh = vim.fs.dirname(open) .. "/gh"
  local asked = vim.fs.dirname(open) .. "/asked"
  t.write(gh, "#!/bin/sh\ntouch " .. asked .. "\nsleep 1\nexit 1\n")
  call("refresh", { workspace = ws.id })
  t.wait(function() return vim.uv.fs_stat(asked) end, 5000, "the lookup should be under way")
  call("archive", { workspace = ws.id })
  vim.wait(1500)
  t.ok(ws.archived_at)
  t.eq(1, ws.pr and ws.pr.number, "an archived workspace keeps its pull request")
end

function T.a_failed_fetch_is_mentioned_in_the_new_session()
  setup()
  local repo = t.repo()
  t.sh(repo, "git remote add origin " .. t.tmp() .. "/missing")
  local started = call("start", { directory = repo, text = "hello" })
  idle(started.session)
  local notices = items(started.session, "notice")
  t.eq(1, #notices)
  t.match("^Could not fetch origin, so the worktree starts from local refs%.", notices[1].text)
end

function T.opening_a_workspace_restarts_the_dev_server_that_was_stopped_to_make_room()
  setup({ dev = "exec python3 -m http.server $PORT --bind 127.0.0.1", dev_autostart = true, max_dev_servers = 1 })
  local repo = t.repo()
  local first = workspace(call("start", { directory = repo }).workspace)
  t.wait(function() return first.dev and first.dev.status == "running" end, 15000)
  local second = workspace(call("start", { directory = repo }).workspace)
  t.wait(function() return second.dev and second.dev.status == "running" end, 15000)
  t.wait(function() return first.dev.status == "stopped" end)
  call("open", { workspace = first.id })
  t.wait(function() return first.dev and first.dev.status == "running" end, 15000,
    "opening the workspace should start its dev server again: " .. vim.inspect(first.dev))
end

function T.deleting_a_workspace_while_a_tool_runs_leaves_no_transcript_behind()
  setup({ permission = "ask" })
  local started = call("start", { directory = t.repo(), text = "WRITE" })
  local id = started.session
  t.wait(function() return session(id) and #session(id).requests == 1 end)
  local path = vim.env.AVI_STATE_DIR .. "/transcripts/" .. id .. ".jsonl"
  t.ok(vim.uv.fs_stat(path))
  call("delete", { workspace = started.workspace, force = true })
  vim.wait(1000)
  t.eq(nil, vim.uv.fs_stat(path), "the deleted session's transcript file came back")
end

function T.an_archived_workspace_shows_no_dev_server()
  setup({ dev = "exec python3 -m http.server $PORT --bind 127.0.0.1", dev_autostart = true })
  local started = call("start", { directory = t.repo(), text = "ECHO go" })
  local ws = workspace(started.workspace)
  t.wait(function() return ws.dev and ws.dev.status == "running" end, 15000)
  idle(started.session)
  call("archive", { workspace = ws.id })
  vim.wait(1500)
  t.eq(nil, ws.dev)
end

function T.idle_time_is_counted_in_ticks_not_wall_clock()
  setup()
  call("poll", { rev = 0 })
  local quit = false
  daemon._quit = function() quit = true end
  t.defer(function() daemon._quit = nil end)
  daemon.idle_exit_ms = 3000
  t.defer(function() daemon.idle_exit_ms = 5 * 60 * 1000 end)
  -- A laptop that slept for an hour: wall time jumped, but only two ticks ran.
  daemon.tick()
  daemon.tick()
  t.eq(false, quit)
  daemon.tick()
  daemon.tick()
  t.eq(true, quit)
end

function T.forced_archive_does_not_waive_the_spotlight_restore()
  setup()
  local repo = t.repo()
  local started = call("start", { directory = repo, text = "COMMIT" })
  idle(started.session)
  local ws = workspace(started.workspace)
  local branch = t.sh(ws.dir, "git branch --show-current")
  call("spotlight", { workspace = ws.id })
  t.write(repo .. "/README.md", "my edit\n")
  t.write(ws.dir .. "/scratch.txt", "wip\n")
  t.eq(true, daemon.call("archive", { workspace = ws.id }).dirty)
  local forced = daemon.call("archive", { workspace = ws.id, force = true })
  t.match("Spotlight could not restore", forced.error)
  t.eq(nil, ws.archived_at)
  t.ok(vim.uv.fs_stat(ws.dir))
  t.ok(daemon._state().spotlights[repo], "the way home is kept")
  t.eq(branch, t.sh(repo, "git branch --list " .. branch .. " --format='%(refname:short)'"))
end

function T.spotlight_cannot_be_toggled_while_it_is_updating_the_checkout()
  setup()
  local repo = t.repo()
  local started = call("start", { directory = repo, text = "COMMIT" })
  idle(started.session)
  local ws = workspace(started.workspace)
  t.eq(true, call("spotlight", { workspace = ws.id }).spotlight)
  t.write(repo .. "/.git/hooks/post-checkout", "#!/bin/sh\nsleep 1\n")
  t.sh(repo, "chmod +x .git/hooks/post-checkout")
  t.write(ws.dir .. "/feature.txt", "feature v2\n")
  t.sh(ws.dir, "git commit -qam v2")
  local tip = t.sh(ws.dir, "git rev-parse HEAD")
  daemon._spotlight_sync()
  t.wait(function() return t.sh(repo, "git rev-parse HEAD") == tip end, 5000)
  local reply = daemon.call("spotlight", { workspace = ws.id })
  t.match("updating", reply.error)
  t.ok(daemon._state().spotlights[repo], "a refused stop keeps the record")
  t.wait(function() return daemon._state().spotlights[repo].synced_commit == tip end, 5000)
  t.eq(false, call("spotlight", { workspace = ws.id }).spotlight)
  t.eq("main", t.sh(repo, "git branch --show-current"))
end

function T.title_filter_handles_whitespace_before_the_tag()
  local common = require("avi.provider.common")
  local feed = common.title_filter()
  local shown, title = "", nil
  for _, delta in ipairs({ "\n", "<avi-title>Fix login</avi-title>\n\n", "Hello there" }) do
    local fresh, found = feed(delta)
    shown, title = shown .. fresh, title or found
  end
  t.eq("Fix login", title)
  t.eq("Hello there", shown)
end

function T.cli_writes_to_stdout()
  setup({ setup = false })
  local root = vim.env.AVI_ROOT
  local repo = t.repo()
  local env = {
    AVI_STATE_DIR = t.tmp(), AVI_CONFIG = vim.env.AVI_CONFIG,
    AVI_CLAUDE = root .. "/tests/bin/claude", FAKE_CLAUDE_DIR = t.tmp(),
  }
  local function avi(...)
    return vim.system({ root .. "/avi", ... }, { cwd = repo, env = env, text = true }):wait(30000)
  end
  t.defer(function() avi("stop") end)
  local early = avi("browser", "finch")
  t.eq(1, early.code)
  t.match("cannot be reached", early.stderr, "avi browser never starts the background process")
  -- A sandbox refuses Neovim its log; the fallback is a file an agent would commit.
  vim.system({ root .. "/avi", "browser", "finch" }, { cwd = repo, text = true,
    env = vim.tbl_extend("force", env, { XDG_STATE_HOME = "/dev/null", NVIM_LOG_FILE = "" }) }):wait(30000)
  t.eq(nil, vim.uv.fs_stat(repo .. "/nvim.log"), "avi browser leaves no log in the workspace")
  local started = avi("new", "ECHO", "hi")
  t.eq(0, started.code, started.stderr)
  t.match("started", started.stdout, "avi new must report on stdout")
  local listed = avi("ls")
  t.match("ECHO hi", listed.stdout, "avi ls must list on stdout so it can be piped")
  t.eq("\n", listed.stdout:sub(-1))
end

function T.the_launcher_runs_through_a_symlink()
  local link = t.tmp() .. "/avi"
  assert(vim.uv.fs_symlink(vim.env.AVI_ROOT .. "/avi", link))
  local result = vim.system({ link, "help" }, { text = true }):wait(30000)
  t.eq(0, result.code, result.stderr)
end

function T.a_session_joins_the_project_for_its_repository_or_creates_one()
  setup()
  local repo = t.repo()
  local first = call("start", { directory = repo, text = "ECHO one" })
  local second = call("start", { directory = repo, text = "ECHO two" })
  local project = daemon._state().projects[workspace(first.workspace).project]
  t.eq(vim.fs.basename(repo), project.name)
  t.eq(repo, project.dir)
  t.eq(project.id, workspace(second.workspace).project, "the same repository reuses its project")
  t.eq(project.id, call("project_for", { directory = repo }).project)
  local other = call("start", { directory = t.tmp(), text = "ECHO three" })
  t.ok(workspace(other.workspace).project ~= project.id, "another directory gets its own project")
  idle(first.session)
  idle(second.session)
  idle(other.session)
end

function T.a_project_gives_its_sessions_a_directory_and_a_base_branch()
  setup()
  local repo = t.repo()
  t.sh(repo, "git branch release")
  local id = call("project_create", { directory = repo, name = " Release work ", base = "release" }).project
  local project = daemon._state().projects[id]
  t.eq("Release work", project.name)
  local started = call("start", { project = id, text = "ECHO hi" })
  idle(started.session)
  local ws = workspace(started.workspace)
  t.eq(id, ws.project)
  t.eq(repo, ws.repository)
  t.eq("release", ws.base, "the project's base branch is used")
  -- A second project on the same repository keeps its workspaces apart.
  local twin = call("project_create", { directory = repo, name = "Other work" }).project
  local second = call("start", { project = twin, text = "ECHO hi" })
  idle(second.session)
  t.eq(twin, workspace(second.workspace).project)
  t.eq("main", workspace(second.workspace).base)
  t.eq(id, call("project_for", { directory = repo }).project, "a bare directory goes to the oldest project")
  local forked = call("fork", { session = second.session })
  t.eq(twin, workspace(forked.workspace).project, "a fork stays in its project")
  t.wait(function() return workspace(forked.workspace).status == "ready" end)
  t.match("is not in the project", daemon.call("start", { project = id, directory = t.tmp(), text = "x" }).error)
end

function T.a_project_is_renamed_rebased_and_deleted_only_when_empty()
  setup()
  local repo = t.repo()
  local id = call("project_create", { directory = repo, base = "main" }).project
  call("project_update", { project = id, fields = { name = "Renamed", base = "" } })
  local project = daemon._state().projects[id]
  t.eq("Renamed", project.name)
  t.eq(nil, project.base, "an empty base clears it")
  local started = call("start", { project = id, text = "ECHO hi" })
  idle(started.session)
  call("archive", { workspace = started.workspace })
  t.match("still has 1 archived workspace", daemon.call("project_delete", { project = id }).error, "archived workspaces count")
  call("delete", { workspace = started.workspace })
  call("project_delete", { project = id })
  t.eq(nil, daemon._state().projects[id])
end

function T.a_project_is_deleted_with_its_archived_workspaces_only_when_asked()
  setup()
  local repo = t.repo()
  local id = call("project_create", { directory = repo }).project
  local old = call("start", { project = id, text = "ECHO old" })
  local live = call("start", { project = id, text = "ECHO live" })
  idle(old.session)
  idle(live.session)
  call("archive", { workspace = old.workspace })
  t.match("still has 1 active workspace", daemon.call("project_delete", { project = id, archived = true }).error)
  t.ok(workspace(old.workspace), "a refused delete removes nothing")
  call("archive", { workspace = live.workspace })
  call("project_delete", { project = id, archived = true })
  t.eq(nil, daemon._state().projects[id])
  t.eq(nil, workspace(old.workspace))
  t.eq(nil, workspace(live.workspace))
  t.eq(nil, session(old.session), "the archived conversation goes too")
end

function T.workspaces_saved_before_projects_existed_join_one_per_directory()
  setup()
  local repo = t.repo()
  local first = call("start", { directory = repo, text = "ECHO one", worktree = false })
  local second = call("start", { directory = repo, text = "ECHO two", worktree = false })
  idle(first.session)
  idle(second.session)
  local saved = vim.deepcopy(daemon._state())
  saved.projects = nil
  for _, ws in pairs(saved.workspaces) do ws.project = nil end
  daemon._reset()
  t.write(vim.env.AVI_STATE_DIR .. "/state.json", vim.json.encode(saved))
  call("hello")
  local project = daemon._state().projects[workspace(first.workspace).project]
  t.eq(repo, project.dir)
  t.eq(project.id, workspace(second.workspace).project)
  t.eq(1, vim.tbl_count(daemon._state().projects))
end

function T.a_project_remembers_the_permission_level_chosen_in_it()
  setup()
  local repo = t.repo()
  local first = call("start", { directory = repo, text = "ECHO one" })
  idle(first.session)
  local project = daemon._state().projects[workspace(first.workspace).project]
  t.eq("edits", session(first.session).permission)
  t.eq(nil, project.permission, "an untouched default is not pinned to the project")
  call("session_update", { session = first.session, fields = { permission = "auto" } })
  t.eq("auto", project.permission)
  local second = call("start", { directory = repo, text = "ECHO two" })
  t.eq("auto", session(second.session).permission, "the next session in the project starts with it")
  local tab = call("session_create", { workspace = first.workspace })
  t.eq("auto", session(tab.session).permission)
  idle(second.session)
  -- Another project is not affected; choosing a level in a draft counts too.
  local other = call("start", { directory = t.repo(), text = "ECHO three", permission = "ask" })
  idle(other.session)
  t.eq("ask", daemon._state().projects[workspace(other.workspace).project].permission)
  t.eq("auto", project.permission)
  -- It survives a restart.
  vim.wait(300)
  daemon._reset()
  local third = call("start", { directory = repo, text = "ECHO four" })
  t.eq("auto", session(third.session).permission)
  idle(third.session)
end

function T.a_pinned_session_stays_pinned_until_unpinned()
  setup()
  local id = call("start", { directory = t.repo(), text = "ECHO one" }).session
  idle(id)
  t.eq(nil, session(id).pinned_at)
  call("session_update", { session = id, fields = { pinned = true } })
  local pinned_at = session(id).pinned_at
  t.ok(pinned_at)
  call("session_update", { session = id, fields = { name = "Other" } })
  t.eq(pinned_at, session(id).pinned_at, "other updates leave the pin alone")
  -- It survives a restart.
  vim.wait(300)
  daemon._reset()
  call("hello")
  t.eq(pinned_at, session(id).pinned_at)
  call("session_update", { session = id, fields = { pinned = false } })
  t.eq(nil, session(id).pinned_at)
end

function T.a_permission_level_chosen_mid_turn_applies_when_the_turn_ends()
  local fake = setup()
  local started = call("start", { directory = t.repo(), text = "SLOW" })
  t.wait(function() return t.read(fake .. "/slow-started") end)
  local s = session(started.session)
  t.eq("active", s.agent)
  call("session_update", { session = s.id, fields = { permission = "auto" } })
  t.eq("edits", s.permission, "the running turn keeps its level")
  t.eq("auto", s.next_permission)
  t.eq("auto", daemon._state().projects[workspace(started.workspace).project].permission)
  call("session_update", { session = s.id, fields = { permission = "ask" } })
  t.eq("ask", s.next_permission, "it can be changed again before the turn ends")
  t.match("Wait for the current turn", daemon.call("session_update", { session = s.id, fields = { model = "opus" } }).error)
  call("interrupt", { session = s.id })
  idle(s.id)
  t.eq("ask", s.permission)
  t.eq(nil, s.next_permission)
  call("send", { session = s.id, text = "ECHO next" })
  idle(s.id)
  local runs = invocations(fake)
  local args = table.concat(runs[#runs].args, " ")
  t.match("%-%-permission%-mode default", args, "the next turn runs with the new level")
end

function T.a_chat_belongs_to_no_project_and_runs_in_its_own_folder()
  setup({ setup = "touch ran-setup" })
  local started = call("start", { chat = true, provider = "claude", text = "hello" })
  idle(started.session)
  local ws = workspace(started.workspace)
  t.eq(true, ws.chat)
  t.eq(nil, ws.project)
  t.eq(nil, ws.repository)
  t.eq(nil, ws.managed)
  t.eq(vim.env.AVI_STATE_DIR .. "/pinned-chats", ws.cwd)
  t.eq({}, daemon._state().projects, "no project is made for it")
  t.eq("Friendly greeting", session(started.session).name)
  t.eq({}, vim.fn.readdir(ws.cwd), "no setup command runs")
end

function T.a_saved_chat_is_loaded_without_a_project()
  setup()
  local started = call("start", { chat = true, provider = "claude", text = "hello" })
  idle(started.session)
  daemon._reset()
  t.eq(nil, workspace(started.workspace))
  call("hello")
  t.eq(true, workspace(started.workspace).chat)
  t.eq(nil, workspace(started.workspace).project)
  t.eq({}, daemon._state().projects)
end

function T.forking_a_chat_makes_another_chat()
  setup()
  local started = call("start", { chat = true, provider = "claude", text = "hello" })
  idle(started.session)
  local forked = call("fork", { session = started.session })
  t.wait(function() return workspace(forked.workspace).status == "ready" end)
  t.eq(true, workspace(forked.workspace).chat)
  t.eq({}, daemon._state().projects)
  t.eq("Hello there", last_text(forked.session))
  t.eq("Friendly greeting", session(forked.session).name, "it is listed under the same name until it gets its own")
  t.eq(nil, session(forked.session).renamed)
end

function T.implementing_a_chats_plan_in_a_new_session_makes_a_chat_of_its_own()
  setup()
  local started = call("start", { chat = true, provider = "claude", text = "PLAN", mode = "plan" })
  t.wait(function() return session(started.session).requests[1] end)
  local new = call("plan_new_session", { session = started.session, request = session(started.session).requests[1].id })
  t.ok(session(new.session).workspace ~= started.workspace, "deleting one must not delete the other")
  t.eq(true, workspace(session(new.session).workspace).chat)
  idle(new.session)
end

function T.a_working_agent_renews_the_cloud_machines_lease()
  setup()
  local dir = t.tmp()
  t.write(dir .. "/sprite-env", "#!/bin/sh\necho \"$*\" >> " .. dir .. "/log\n")
  t.sh(dir, "chmod +x sprite-env")
  vim.env.AVI_SPRITE_ENV = dir .. "/sprite-env"
  t.defer(function() vim.env.AVI_SPRITE_ENV = nil end)
  for _ = 1, 10 do daemon.tick() end
  vim.wait(200)
  t.eq(nil, t.read(dir .. "/log"), "nothing to keep it awake for")
  daemon._state().sessions.busy = { id = "busy", kind = "chat", agent = "active", requests = {}, queue = {}, created_at = 0 }
  for _ = 1, 10 do daemon.tick() end
  t.eq("keep-awake --for 2m\n", t.wait(function() return t.read(dir .. "/log") end))
end

-- A repository with someone else's commit, held only by refs/avi/pr/1, and
-- setup, dev and post-checkout commands that leave a line in the returned file.
local function untrusted_setup()
  local marker = t.tmp() .. "/ran"
  setup({ setup = "echo setup >> " .. marker, dev = "echo dev >> " .. marker, dev_autostart = true })
  local repo = t.repo({ [".gitignore"] = ".env\n" })
  t.write(repo .. "/.env", "SECRET=1\n")
  t.write(repo .. "/.git/hooks/post-checkout", "#!/bin/sh\n[ ! -f theirs.txt ] || echo hook >> " .. marker .. "\n")
  t.sh(repo, "git switch -q --detach && echo theirs > theirs.txt && git add -A && git commit -qm theirs"
    .. " && git update-ref refs/avi/pr/1 HEAD && git switch -q main && chmod +x .git/hooks/post-checkout")
  return repo, t.sh(repo, "git rev-parse refs/avi/pr/1"), marker
end

local function start_untrusted(repo, sha)
  local started = call("start", {
    directory = repo, name = "Review: theirs", text = "ECHO go", untrusted = true,
    checkout = { detach = sha }, review_pr = { repo = "o/n", number = 1 },
  })
  idle(started.session)
  return workspace(started.workspace), started.session
end

-- Give a command that should not run the time to do so.
local function nothing_ran(ws, marker, what)
  vim.wait(300)
  t.eq(nil, t.read(marker), what)
  t.eq(nil, ws.setup, what)
  t.eq(nil, ws.dev, what)
  t.eq(nil, t.read(ws.dir .. "/.env"), what)
end

local not_run = "This workspace holds someone else's code, so avi does not run it."

function T.an_untrusted_workspace_never_runs_or_copies_anything()
  local repo, sha, marker = untrusted_setup()
  local ws = start_untrusted(repo, sha)
  t.eq("ready", ws.status)
  t.eq({ detach = sha }, ws.checkout)
  t.eq({ repo = "o/n", number = 1 }, ws.review_pr)
  t.eq(nil, ws.branch)
  t.eq("theirs\n", t.read(ws.dir .. "/theirs.txt"))
  nothing_ran(ws, marker, "preparing")
  t.eq(not_run, daemon.call("dev", { workspace = ws.id, action = "start" }).error)
  t.eq(not_run, daemon.call("dev", { workspace = ws.id, action = "restart" }).error)
  nothing_ran(ws, marker, "dev")
  call("retry", { workspace = ws.id })
  nothing_ran(ws, marker, "retry")
  call("open", { workspace = ws.id })
  nothing_ran(ws, marker, "open")
end

function T.retrying_a_failed_untrusted_workspace_still_runs_and_copies_nothing()
  local repo, sha, marker = untrusted_setup()
  local started = call("start", { directory = repo, untrusted = true, checkout = { detach = ("0"):rep(40) } })
  local ws = workspace(started.workspace)
  t.wait(function() return ws.status == "failed" end)
  ws.checkout.detach = sha
  call("retry", { workspace = ws.id })
  t.wait(function() return ws.status == "ready" end)
  t.eq(sha, t.sh(ws.dir, "git rev-parse HEAD"))
  nothing_ran(ws, marker, "retry")
end

function T.sessions_started_from_an_untrusted_workspace_are_untrusted_too()
  local repo, sha, marker = untrusted_setup()
  local ws, id = start_untrusted(repo, sha)
  local fork = workspace(call("fork", { session = id }).workspace)
  t.wait(function() return fork.status == "ready" end)
  t.eq("theirs\n", t.read(fork.dir .. "/theirs.txt"))
  t.eq(true, fork.untrusted)
  nothing_ran(fork, marker, "fork")
  t.eq(not_run, daemon.call("dev", { workspace = fork.id, action = "start" }).error)

  local inside = workspace(call("start", { directory = ws.dir, worktree = false }).workspace)
  t.wait(function() return inside.status == "ready" end)
  t.eq(not_run, daemon.call("dev", { workspace = inside.id, action = "start" }).error)
  nothing_ran(inside, marker, "a session in its directory")
end

function T.naming_the_branch_of_a_forked_untrusted_workspace_runs_no_hooks()
  setup()
  local repo = t.repo()
  local sha, marker = t.commit_with_hooks(repo)
  local started = call("start", { directory = repo, name = "Theirs", text = "hello", untrusted = true, checkout = { detach = sha } })
  idle(started.session)
  local forked = call("fork", { session = started.session })
  local fork = workspace(forked.workspace)
  t.wait(function() return fork.status == "ready" end)
  call("send", { session = forked.session, text = "hello" })
  idle(forked.session)
  t.wait(function() return fork.branch == "avi/" .. fork.slug .. "-friendly-greeting" end)
  t.eq(nil, t.read(marker))
  t.sh(fork.dir, "git branch other")
  t.match("reference%-transaction", t.read(marker), "git runs the hook otherwise")
end

function T.an_untrusted_worktree_is_recognised_through_a_symlink()
  local repo, sha = untrusted_setup()
  local link = t.tmp() .. "/trees"
  assert(vim.uv.fs_symlink(t.tmp(), link))
  vim.env.AVI_WORKTREES_DIR = link
  local ws = start_untrusted(repo, sha)
  local inside = workspace(call("start", { directory = ws.dir, worktree = false }).workspace)
  t.wait(function() return inside.status == "ready" end)
  t.eq(not_run, daemon.call("dev", { workspace = inside.id, action = "start" }).error)
end

function T.an_untrusted_workspace_is_not_shown_in_the_main_checkout()
  local repo, sha = untrusted_setup()
  local ws = start_untrusted(repo, sha)
  t.match("someone else's code", daemon.call("spotlight", { workspace = ws.id }).error)
  t.eq("main", t.sh(repo, "git branch --show-current"))
end

local function flag(run, name)
  local index = vim.fn.index(run.args, name)
  return index >= 0 and run.args[index + 2] or nil
end

function T.claude_does_not_load_the_settings_of_an_untrusted_checkout()
  local repo, sha = untrusted_setup()
  local fake = vim.env.FAKE_CLAUDE_DIR
  start_untrusted(repo, sha)
  t.eq("user", flag(invocations(fake)[1], "--setting-sources"))
  idle(call("start", { directory = repo, text = "ECHO go" }).session)
  t.ok(not vim.tbl_contains(invocations(fake)[2].args, "--setting-sources"))
end

function T.an_untrusted_workspace_is_never_on_full_auto()
  local repo, sha = untrusted_setup()
  local fake = vim.env.FAKE_CLAUDE_DIR
  local plain = call("start", { directory = repo, permission = "auto" })
  t.eq("auto", session(plain.session).permission)
  local ws, id = start_untrusted(repo, sha)
  t.eq("edits", session(id).permission)
  t.eq("acceptEdits", flag(invocations(fake)[1], "--permission-mode"))
  local added = call("session_create", { workspace = ws.id, permission = "auto" })
  t.eq("edits", session(added.session).permission)

  local refused = daemon.call("session_update", { session = id, fields = { permission = "auto" } })
  t.eq("Full auto is off in a workspace that holds someone else's code.", refused.error)
  t.eq("edits", session(id).permission)
  call("session_update", { session = id, fields = { permission = "ask" } })
  t.eq("ask", session(id).permission)
  call("session_update", { session = plain.session, fields = { permission = "auto" } })
end

function T.a_turn_in_an_untrusted_workspace_does_not_commit()
  local repo, sha = untrusted_setup()
  local fake = vim.env.FAKE_CLAUDE_DIR
  t.write(vim.env.AVI_CONFIG, vim.json.encode({ dev_autostart = false, autosave = "commit" }))
  local _, id = start_untrusted(repo, sha)
  t.eq(nil, session(id).autosave)
  local run = invocations(fake)[1]
  t.ok(not flag(run, "--append-system-prompt"):find("save your work", 1, true))
  t.ok(not vim.tbl_contains(run.args, "Bash(git commit:*)"))
end

function T.gemini_takes_no_turns_in_an_untrusted_workspace()
  local repo, sha = untrusted_setup()
  local started = call("start", {
    directory = repo, text = "ECHO go", provider = "gemini", untrusted = true, checkout = { detach = sha },
  })
  idle(started.session)
  t.eq("failed", session(started.session).agent)
  t.eq("avi cannot stop Gemini from loading this code's own configuration. Use Claude or Codex here.",
    session(started.session).error)
  t.eq(nil, t.read(vim.env.FAKE_CLAUDE_DIR .. "/agy.jsonl"), "agy was never started")
end

function T.a_provider_not_known_to_be_safe_takes_no_turns_in_an_untrusted_workspace()
  local repo, sha = untrusted_setup()
  local sent = 0
  daemon._providers.later = { new = function(_, hooks)
    return {
      send = function()
        sent = sent + 1
        vim.schedule(function() hooks.done({ status = "done" }) end)
        return true
      end,
      busy = function() return false end, close = function() end,
    }
  end }
  t.defer(function() daemon._providers.later = nil end)
  local started = call("start", {
    directory = repo, text = "go", provider = "later", untrusted = true, checkout = { detach = sha },
  })
  idle(started.session)
  t.eq("avi cannot stop Later from loading this code's own configuration. Use Claude or Codex here.",
    session(started.session).error)
  t.eq(0, sent)
  idle(call("start", { directory = repo, text = "go", provider = "later" }).session)
  t.eq(1, sent)
end

function T.agent_terminals_in_an_untrusted_workspace_are_refused()
  local repo, sha = untrusted_setup()
  local tmux = require("avi.tmux")
  local create, argv = tmux.create, nil
  t.defer(function() tmux.create = create end)
  tmux.create = function(_, _, command)
    argv = command
    return true
  end
  local function terminal(ws, provider, command)
    argv = nil
    local reply = daemon.call("session_create", { workspace = ws.id, kind = "terminal", provider = provider, command = command })
    return argv and vim.list_slice(argv, 2), reply.error
  end
  local ws = start_untrusted(repo, sha)
  local refusal = "This workspace holds someone else's code, so avi does not start an agent's own terminal in it. "
    .. "Use a chat instead."
  for _, provider in ipairs({ "claude", "codex", "gemini" }) do
    local ran, refused = terminal(ws, provider)
    t.eq(nil, ran, provider)
    t.eq(refusal, refused, provider)
  end
  t.eq({ "-l" }, (terminal(ws, "shell")))
  t.eq({ "-c", "make" }, (terminal(ws, "custom", "make")))

  local notify, told = vim.notify, {}
  t.defer(function() vim.notify = notify end)
  vim.notify = function(message) table.insert(told, message) end
  for _, provider in ipairs({ "claude", "codex", "gemini" }) do
    argv, told = nil, {}
    local started = call("start", {
      directory = repo, kind = "terminal", provider = provider, untrusted = true, checkout = { detach = sha },
    })
    t.wait(function() return not workspace(started.workspace) end, 5000, provider)
    t.eq(nil, argv, provider)
    t.eq({ "avi: " .. refusal }, told, provider)
  end
  vim.notify = notify

  local plain = call("start", { directory = repo, text = "ECHO go" })
  idle(plain.session)
  for _, provider in ipairs({ "claude", "codex", "gemini" }) do
    t.eq({}, (terminal(workspace(plain.workspace), provider)), provider)
  end
end

function T.a_checkout_gets_its_own_worktree_and_keeps_its_branch_name()
  setup({ worktree = false })
  local repo = t.repo()
  t.sh(repo, "git branch avi/elsewhere")
  local started = call("start", { directory = repo, text = "hello", checkout = { branch = "avi/elsewhere" } })
  idle(started.session)
  local ws = workspace(started.workspace)
  t.eq("Friendly greeting", ws.name)
  t.eq(true, ws.managed)
  vim.wait(200)
  t.eq("avi/elsewhere", t.sh(ws.dir, "git branch --show-current"), "the title must not rename it")
end

function T.a_workspace_for_a_pull_request_asks_for_it_by_number()
  local repo, sha = untrusted_setup()
  local git = require("avi.git")
  local original, asked = git.pull_request, nil
  t.defer(function() git.pull_request = original end)
  git.pull_request = function(_, number)
    asked = number
    return { url = "https://example.com/pr/1", number = 1, state = "open", branch = "their-branch" }
  end
  local ws = start_untrusted(repo, sha)
  t.wait(function() return ws.pr end, 5000, "a branch the worktree is not on must not rule it out")
  t.eq(1, asked)
  t.eq(1, ws.pr.number)
end

local function archive(ws)
  call("archive", { workspace = ws.id })
  t.wait(function() return not vim.uv.fs_stat(ws.dir) end, 5000, "worktree should be removed")
end

local being_removed = "The old worktree is still being removed. Try again in a moment."

-- The reply to un-archiving once the removal has ended, which is a little
-- after the directory is gone.
local function unarchive(ws)
  local reply
  t.wait(function()
    reply = daemon.call("unarchive", { workspace = ws.id })
    return reply.error ~= being_removed
  end, 5000, "the removal should end")
  return reply
end

local function comes_back(ws)
  t.eq({ result = true }, unarchive(ws))
  t.wait(function() return ws.status ~= "preparing" end)
  t.eq("ready", ws.status, ws.error)
  t.eq(nil, ws.archived_at)
  t.eq(nil, ws.cleanup_error)
end

-- Replace a function of a module until the test ends.
local function stub(module, name, fn)
  local original = module[name]
  t.defer(function() module[name] = original end)
  module[name] = fn
  return original
end

function T.an_archived_workspace_comes_back_with_its_branch_and_conversation()
  setup({ setup = "echo ran > setup-ran.txt" })
  local repo = t.repo({ [".gitignore"] = ".env\nsetup-ran.txt\n" })
  t.write(repo .. "/.env", "KEY=1\n")
  local started = call("start", { directory = repo, text = "COMMIT" })
  idle(started.session)
  local ws = workspace(started.workspace)
  local dir, branch, head = ws.dir, ws.branch, t.sh(ws.dir, "git rev-parse HEAD")
  call("archive", { workspace = ws.id })
  t.eq(being_removed, daemon.call("unarchive", { workspace = ws.id }).error)
  t.ok(ws.archived_at)
  t.wait(function() return not vim.uv.fs_stat(dir) end, 5000, "worktree should be removed")
  ws.cleanup_error = "left over"

  t.eq({ result = true }, unarchive(ws))
  t.eq("preparing", ws.status)
  t.wait(function() return ws.status ~= "preparing" end)
  t.eq("ready", ws.status, ws.error)
  t.eq(nil, ws.archived_at)
  t.eq(nil, ws.worktree_deleted)
  t.eq(nil, ws.cleanup_error)
  t.eq(dir, ws.dir)
  t.eq(branch, ws.branch)
  t.eq(branch, t.sh(dir, "git branch --show-current"))
  t.eq(head, t.sh(dir, "git rev-parse HEAD"))
  t.eq("KEY=1\n", t.read(dir .. "/.env"))
  t.eq("ran\n", t.read(dir .. "/setup-ran.txt"))
  call("send", { session = started.session, text = "ECHO again" })
  idle(started.session)
  t.match("again", last_text(started.session))
  t.eq(true, call("unarchive", { workspace = ws.id }), "one that is not archived is left alone")
  t.eq("ready", ws.status)
end

function T.unarchiving_uses_the_branch_on_origin_when_the_local_one_is_gone()
  setup()
  local origin, repo = t.tmp(), t.repo()
  t.sh(origin, "git init -q --bare")
  t.sh(repo, "git remote add origin " .. origin .. " && git push -q origin main")
  local started = call("start", { directory = repo, text = "COMMIT" })
  idle(started.session)
  local ws = workspace(started.workspace)
  t.sh(ws.dir, "git push -q -u origin HEAD")
  archive(ws)
  t.wait(function() return t.sh(repo, "git branch --list 'avi/*'") == "" end, 5000, "a pushed branch is deleted")
  unarchive(ws)
  t.wait(function() return ws.status ~= "preparing" end)
  t.eq("ready", ws.status, ws.error)
  t.eq("feature\n", t.read(ws.dir .. "/feature.txt"))

  -- Deleted on origin since the last fetch: this repository still has its old ref.
  archive(ws)
  t.wait(function() return t.sh(repo, "git branch --list 'avi/*'") == "" end)
  t.sh(origin, "git branch -D " .. ws.branch)
  local refused = unarchive(ws)
  t.eq(true, refused.branch_gone)
  t.ok(ws.archived_at)
end

function T.unarchiving_fails_when_the_branch_is_gone()
  setup()
  local repo = t.repo()
  local started = call("start", { directory = repo, text = "COMMIT" })
  idle(started.session)
  local ws = workspace(started.workspace)
  archive(ws)
  -- The archived worktree may hold on to its branch a moment longer than to its directory.
  t.wait(function() return pcall(t.sh, repo, "git branch -D " .. ws.branch) end)
  local refused = unarchive(ws)
  t.eq("The branch " .. ws.branch .. " no longer exists, so this workspace cannot be un-archived.", refused.error)
  t.eq(true, refused.branch_gone)
  t.ok(ws.archived_at)
  t.eq("ready", ws.status)
end

function T.unarchiving_an_untrusted_workspace_still_runs_and_copies_nothing()
  local repo, sha, marker = untrusted_setup()
  local ws, id = start_untrusted(repo, sha)
  archive(ws)
  t.eq("", t.sh(repo, "git branch --list 'avi/*'"), "nothing to rescue")
  unarchive(ws)
  t.wait(function() return ws.status ~= "preparing" end)
  t.eq("ready", ws.status, ws.error)
  t.eq(sha, t.sh(ws.dir, "git rev-parse HEAD"))
  t.eq("", t.sh(ws.dir, "git branch --show-current"))
  nothing_ran(ws, marker, "un-archiving")
  t.eq(not_run, daemon.call("dev", { workspace = ws.id, action = "start" }).error)
  call("send", { session = id, text = "ECHO again" })
  idle(id)
  t.match("again", last_text(id))
end

function T.unarchiving_in_the_users_own_checkout_needs_it_on_the_same_branch()
  setup()
  local repo = t.repo()
  t.sh(repo, "git switch -q -c feature")
  local started = call("start", { directory = repo, text = "ECHO go", worktree = false })
  idle(started.session)
  local ws = workspace(started.workspace)
  t.eq("feature", ws.branch)
  call("archive", { workspace = ws.id })
  t.sh(repo, "git switch -q main")
  local refused = daemon.call("unarchive", { workspace = ws.id })
  t.eq("Your checkout is on main. Switch it to feature first.", refused.error)
  t.eq(true, refused.wrong_branch)
  t.ok(ws.archived_at)
  t.sh(repo, "git switch -q feature")
  call("unarchive", { workspace = ws.id })
  t.eq(nil, ws.archived_at)
  t.eq("ready", ws.status)
  call("send", { session = started.session, text = "ECHO again" })
  idle(started.session)
  t.match("again", last_text(started.session))
end

function T.unarchiving_is_refused_until_the_removal_has_ended()
  setup()
  local git, util = require("avi.git"), require("avi.util")
  local reached, released
  local run
  run = stub(git, "run", function(directory, args, options)
    if args[1] == "branch" and args[2] == "-D" then
      reached = true
      while not released do util.sleep(10) end
    end
    return run(directory, args, options)
  end)
  local repo = t.repo()
  local started = call("start", { directory = repo, text = "ECHO go" })
  idle(started.session)
  local ws = workspace(started.workspace)
  call("archive", { workspace = ws.id })
  t.wait(function() return reached end)
  -- The directory is gone, but its branch is only about to be deleted.
  t.eq(nil, vim.uv.fs_stat(ws.dir))
  t.ok(t.sh(repo, "git branch --list " .. ws.branch) ~= "")
  local early = daemon.call("unarchive", { workspace = ws.id })
  released = true
  t.eq(being_removed, early.error)
  t.ok(ws.archived_at)
  t.eq("ready", ws.status)
  t.eq(true, unarchive(ws).branch_gone, "nothing was on the branch, so it was deleted")
  t.ok(ws.archived_at)
end

function T.a_merge_while_archived_does_not_archive_again_after_unarchiving()
  setup()
  local merged, open = fake_gh()
  local repo = t.repo()
  local started = call("start", { directory = repo, text = "COMMIT" })
  idle(started.session)
  local ws = workspace(started.workspace)
  t.sh(repo, "git update-ref refs/remotes/origin/" .. ws.branch .. " " .. ws.branch)
  t.write(open, "1")
  call("refresh", { workspace = ws.id })
  t.wait(function() return ws.pr and ws.pr.state == "open" end, 5000, "the open pull request should be noticed")
  archive(ws)
  t.write(merged, "1")
  comes_back(ws)
  t.wait(function() return ws.pr and ws.pr.state == "merged" end, 5000, "the merge should be noticed")
  call("refresh", { workspace = ws.id })
  vim.wait(500)
  t.eq(nil, ws.archived_at)
  t.ok(vim.uv.fs_stat(ws.dir))
end

local function commit_in(ws)
  t.sh(ws.dir, "echo more > more.txt && git add more.txt && git commit -qm more")
  return t.sh(ws.dir, "git rev-parse HEAD")
end

function T.unarchiving_a_detached_workspace_keeps_the_commits_made_in_it()
  local repo, sha, marker = untrusted_setup()
  local ws = start_untrusted(repo, sha)
  local head = commit_in(ws)
  archive(ws)
  comes_back(ws)
  t.eq(head, t.sh(ws.dir, "git rev-parse HEAD"))
  t.eq({ detach = head }, ws.checkout)
  t.eq("", t.sh(ws.dir, "git branch --show-current"))
  nothing_ran(ws, marker, "un-archiving")
end

function T.unarchiving_a_detached_workspace_returns_to_where_it_was_not_to_a_branch_it_left()
  local repo, sha = untrusted_setup()
  local ws = start_untrusted(repo, sha)
  t.sh(ws.dir, "git switch -q -c fix")
  call("refresh", { workspace = ws.id })
  t.wait(function() return ws.branch == "fix" end)
  t.sh(ws.dir, "git switch -q --detach")
  local head = commit_in(ws)
  archive(ws)
  comes_back(ws)
  t.eq(head, t.sh(ws.dir, "git rev-parse HEAD"))

  -- And the other way round: on a branch that no refresh has seen yet.
  t.sh(ws.dir, "git switch -q -c later")
  archive(ws)
  comes_back(ws)
  t.eq("later", t.sh(ws.dir, "git branch --show-current"))
end

function T.a_worktree_that_could_not_be_removed_is_used_again()
  setup()
  local started = call("start", { directory = t.repo(), text = "COMMIT" })
  idle(started.session)
  local ws = workspace(started.workspace)
  t.write(ws.dir .. "/unsaved.txt", "work\n")
  local worktree = require("avi.worktree")
  for _, remove in ipairs({ function() return false, "no luck" end, function() error("no luck") end }) do
    stub(worktree, "remove", remove)
    call("archive", { workspace = ws.id, force = true })
    t.wait(function() return ws.cleanup_error end)
    t.match("no luck", ws.cleanup_error)
    comes_back(ws)
    t.eq("work\n", t.read(ws.dir .. "/unsaved.txt"))
    t.eq(ws.branch, t.sh(ws.dir, "git branch --show-current"))
  end
end

function T.a_worktree_whose_removal_was_cut_short_by_a_restart_is_used_again()
  local repo, sha, marker = untrusted_setup()
  local ws = start_untrusted(repo, sha)
  local head = commit_in(ws)
  local removals = 0
  stub(require("avi.worktree"), "remove", function()
    removals = removals + 1
    coroutine.yield() -- never resumed, as when the process ends here
  end)
  call("archive", { workspace = ws.id })
  t.wait(function() return removals == 1 end)
  t.eq(being_removed, daemon.call("unarchive", { workspace = ws.id }).error)
  daemon._reset()
  call("poll", { rev = 0 })
  ws = workspace(ws.id)
  t.ok(ws.archived_at)
  comes_back(ws)
  t.eq(head, t.sh(ws.dir, "git rev-parse HEAD"))
  nothing_ran(ws, marker, "using the old directory")
  t.eq(not_run, daemon.call("dev", { workspace = ws.id, action = "start" }).error)
end

function T.unarchiving_names_a_directory_that_is_in_the_way()
  setup()
  local repo = t.repo()
  local started = call("start", { directory = repo, text = "COMMIT" })
  idle(started.session)
  local ws = workspace(started.workspace)
  stub(require("avi.worktree"), "remove", function() return false, "no luck" end)
  call("archive", { workspace = ws.id })
  t.wait(function() return ws.cleanup_error end)
  local expected = "The directory " .. ws.dir .. " still exists but is not a usable worktree on the branch "
    .. ws.branch .. ", so it must be removed first."
  t.sh(ws.dir, "git switch -q -c elsewhere")
  t.eq(expected, daemon.call("unarchive", { workspace = ws.id }).error)
  t.sh(ws.dir, "git switch -q " .. ws.branch .. " && mv .git ../git-file")
  t.eq(expected, daemon.call("unarchive", { workspace = ws.id }).error)
  -- Another repository in its place, on a branch of the same name.
  t.sh(ws.dir, "git init -q -b " .. ws.branch)
  t.eq(expected, daemon.call("unarchive", { workspace = ws.id }).error)
  t.ok(ws.archived_at)
  t.ok(ws.cleanup_error)
  t.eq("ready", ws.status)
  t.sh(ws.dir, "rm -rf .git && mv ../git-file .git")
  comes_back(ws)
end

function T.archiving_deletes_the_sprite_services_that_run_from_the_worktree()
  setup()
  local started = call("start", { directory = t.repo(), text = "hello" })
  idle(started.session)
  local ws, dir = workspace(started.workspace), t.tmp()
  t.write(dir .. "/list.json", vim.json.encode({ services = {
    http = { endpoint = { port = 8080 } },
    shell = { process = { argv = { "/bin/bash", "-c", "cd '" .. ws.dir .. "' && exec pnpm dev" } } },
    cwd = { process = { argv = { "pnpm", "dev" }, cwd = ws.dir .. "/apps/web" } },
    neighbour = { process = { argv = { "pnpm", "dev" }, cwd = ws.dir .. "-2" } },
    postgres = { process = { argv = { "postgres" }, env = { SEED = ws.dir .. "/seed.sql" } } },
  } }))
  -- Whether the worktree is still there is part of the log: services go first.
  t.write(dir .. "/sprite-env", "#!/bin/sh\n[ \"$2\" = list ] && exec cat " .. dir .. "/list.json\n"
    .. "[ -d '" .. ws.dir .. "' ] && echo \"$*\" >> " .. dir .. "/log\n")
  t.sh(dir, "chmod +x sprite-env")
  vim.env.AVI_SPRITE_ENV, vim.env.AVI_CLOUD = dir .. "/sprite-env", "1"
  t.defer(function() vim.env.AVI_SPRITE_ENV, vim.env.AVI_CLOUD = nil, nil end)
  call("archive", { workspace = ws.id })
  t.wait(function() return not vim.uv.fs_stat(ws.dir) end, 10000, "worktree should be removed")
  local log = vim.split(t.read(dir .. "/log") or "", "\n", { trimempty = true })
  table.sort(log)
  t.eq({ "services delete cwd", "services delete shell" }, log)
end

-- A root directory with the parts of a Linux machine that clearing a worktree looks at.
local function machine()
  local root = t.tmp()
  local path, home = vim.env.PATH, vim.env.HOME
  vim.env.AVI_SYSROOT, vim.env.AVI_CLOUD, vim.env.HOME = root, "1", root .. "/home"
  vim.env.PATH = root .. "/bin:" .. path
  t.defer(function() vim.env.AVI_SYSROOT, vim.env.AVI_CLOUD, vim.env.PATH, vim.env.HOME = nil, nil, path, home end)
  t.write(root .. "/bin/sudo", "#!/bin/sh\n[ \"$1\" = -n ] && shift\nSUDO=sudo. exec \"$@\"\n")
  t.write(root .. "/bin/systemctl", "#!/bin/sh\necho \"$SUDO$*\" >> " .. root .. "/log\n")
  t.sh(root, "chmod +x bin/*; mkdir -p proc home")
  return root
end

function T.clearing_a_worktree_removes_the_systemd_units_that_run_from_it()
  local root = machine()
  local system, user = root .. "/etc/systemd/system/", root .. "/home/.config/systemd/user/"
  local transient = root .. "/run/systemd/transient/"
  t.write(system .. "web.service", "[Service]\nWorkingDirectory=/w/owl/apps/web\nExecStart=/usr/bin/vite\n")
  t.write(system .. "shell.service", "[Service]\nExecStart=/bin/sh -c \\\n  'cd /w/owl && exec pnpm dev'\n")
  t.write(transient .. "api.service", '[Service]\nExecStart="/w/owl/node_modules/.bin/tsx" "watch"\n')
  t.write(user .. "mine.service", "[Service]\nWorkingDirectory=/w/owl\nExecStart=/usr/bin/vite\n")
  t.write(system .. "neighbour.service", "[Service]\nWorkingDirectory=/w/owl-2\nExecStart=/usr/bin/vite\n")
  t.write(system .. "db.service", "[Service]\nEnvironment=SEED=/w/owl/seed.sql\nExecStart=/usr/bin/postgres\n")
  t.async(function() require("avi.cloud").clear("/w/owl") return true end)
  t.eq({ "db.service", "neighbour.service" }, vim.split(t.sh(system, "ls"), "\n"))
  t.eq("", t.sh(root, "ls run/systemd/transient home/.config/systemd/user | grep service || true"))
  local log = t.read(root .. "/log")
  for _, name in ipairs({ "web", "shell", "api" }) do t.match("sudo%.stop " .. name .. "%.service\n", log) end
  t.match("sudo%.disable web%.service\n", log)
  t.match("\n%-%-user stop mine%.service\n", "\n" .. log)
  t.eq(nil, log:find("neighbour") or log:find("db"))
end

function T.clearing_a_worktree_stops_what_still_runs_in_it_but_not_in_a_terminal()
  local root, cloud = machine(), require("avi.cloud")
  local grace = cloud.stop_timeout
  cloud.stop_timeout = 300
  t.defer(function() cloud.stop_timeout = grace end)
  local tree = root .. "/w/owl"
  t.sh(root, "mkdir -p w/owl/apps w/owl-2")
  -- Each child lists itself in the machine's /proc, and is gone from it when it ends.
  local function child(cwd, tty, on_term)
    local handle = vim.system({ "/bin/sh", "-c", ([[
      p=%s/proc/$$; mkdir $p; echo "$$ (a) b) S 1 1 1 %d -1" > $p/stat; trap '%s' TERM
      ln -s %s $p/cwd; while :; do sleep 0.05; done]]):format(root, tty, on_term or "rm -r $p; exit", cwd) })
    t.defer(function() handle:kill(9) end)
    t.wait(function() return vim.uv.fs_readlink(root .. "/proc/" .. handle.pid .. "/cwd") end)
    return function() return not handle:is_closing() end
  end
  local server, stubborn = child(tree .. "/apps", 0), child(tree, 0, ":")
  local shell, neighbour = child(tree, 34816), child(tree .. "-2", 0)
  vim.env.AVI_CLOUD = nil
  t.async(function() cloud.clear(tree) return true end)
  t.eq({ true, true }, { server(), stubborn() }, "only on a cloud machine")
  vim.env.AVI_CLOUD = "1"
  t.async(function() cloud.clear(tree) return true end)
  t.wait(function() return not server() and not stubborn() end, 3000, "both should have ended")
  t.eq({ true, true }, { shell(), neighbour() })
end

return T
