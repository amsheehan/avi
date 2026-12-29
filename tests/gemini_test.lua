local t = require("helpers")
local daemon = require("avi.daemon")
local T = {}

local function call(method, params)
  local reply = daemon.call(method, params)
  if reply.error then error(method .. ": " .. reply.error, 2) end
  return reply.result
end

local function env(name, value)
  vim.env[name] = value
  t.defer(function() vim.env[name] = nil end)
end

local function setup(settings)
  daemon._reset()
  t.defer(daemon._reset)
  local fake = t.tmp()
  env("AVI_GEMINI", vim.env.AVI_ROOT .. "/tests/bin/agy")
  env("AVI_GEMINI_DIR", t.tmp())
  vim.env.FAKE_CLAUDE_DIR = fake
  t.write(vim.env.AVI_CONFIG, vim.json.encode(vim.tbl_extend("force", { dev_autostart = false, provider = "gemini" }, settings or {})))
  return fake
end

local function session(id) return daemon._state().sessions[id] end
local function items(id, kind)
  return vim.tbl_filter(function(item) return not kind or item.type == kind end, daemon._transcript(id).items)
end
local function idle(id)
  t.wait(function()
    local s = session(id)
    return s and s.agent ~= "active" and s.agent ~= "not_started" and #s.queue == 0
  end, 10000, "session did not settle: " .. vim.inspect(session(id)))
end
-- What the fake was sent, by method; "start" has its flags and settings.
local function log(fake, method)
  local list = {}
  for line in (t.read(fake .. "/agy.jsonl") or ""):gmatch("[^\n]+") do
    local entry = vim.json.decode(line)
    if entry[method] then list[#list + 1] = method == "start" and entry or entry[method] end
  end
  return list
end
local function last_text(id)
  local list = items(id, "assistant")
  return list[#list] and list[#list].text
end
local function start(text, fields)
  return call("start", vim.tbl_extend("force", { directory = t.repo(), text = text }, fields or {})).session
end
local function pending(id)
  return t.wait(function() return session(id) and session(id).requests[1] end, 10000, "nothing was asked")
end

function T.a_turn_streams_text_tools_todos_and_usage()
  local fake = setup()
  local id = start("hi", { model = "gemini-fake", effort = "low" })
  idle(id)
  local s = session(id)
  t.eq("done", s.agent, s.error)
  t.eq("Gemini says hi", s.name)
  t.eq({ "Hello from Gemini", "Bye" }, vim.tbl_map(function(item) return item.text end, items(id, "assistant")))
  t.eq("Pondering", items(id, "thinking")[1].text)
  t.eq(1200, s.context_tokens)
  t.eq(1048576, s.context_window)
  t.eq({ input = 100, output = 20, cache_read = 50, cache_write = 0 }, s.usage)
  t.eq({ { text = "Look", status = "completed" }, { text = "Fix", status = "in_progress" } }, items(id, "todos")[1].todos)
  local read, edit, run = unpack(items(id, "tool"))
  t.eq({ "Read", s.cwd .. "/a.txt", "done", "hello" }, { read.name, read.input.file_path, read.status, read.output })
  t.eq({ "Edit", "hello", "goodbye" }, { edit.name, edit.input.old_string, edit.input.new_string })
  t.eq({ "Bash", "echo one", "one\n", 0 }, { run.name, run.input.command, run.output, run.exit_code })

  local opened = log(fake, "session/new")[1]
  t.eq(s.cwd, opened.cwd)
  t.match("avi%-title.*silently save your work", opened._meta.antigravity.systemPrompt.append)
  t.eq({ "model=gemini-fake", "thought_level=low", "mode=accept-edits" }, vim.tbl_map(function(option)
    return option.configId .. "=" .. option.value
  end, log(fake, "session/set_config_option")))

  call("send", { session = id, text = "ECHO again" })
  idle(id)
  t.eq("PROMPT[ECHO again]", last_text(id))
  t.eq(1, #log(fake, "start"), "one process serves both turns")
  t.eq(200, session(id).usage.input)
end

function T.the_permission_level_wins_over_the_users_own_settings()
  local fake = setup()
  t.write(vim.env.AVI_GEMINI_DIR .. "/settings.json",
    [[{"toolPermission":"always-proceed","theme":"x","permissions":{"allow":["command(ls)"],"deny":["command(rm)"]}}]])
  local function settings_for(fields)
    idle(start("ECHO", fields))
    local list = log(fake, "start")
    return list[#list].settings
  end
  local edits = settings_for({ permission = "edits" })
  t.eq("request-review", edits.toolPermission)
  t.eq("x", edits.theme)
  t.eq({ allow = { "command(ls)", "command(git add)", "command(git commit)", "command(git status)" },
    deny = { "command(rm)" } }, edits.permissions)
  t.eq({ "write_file(*)" }, settings_for({ permission = "ask" }).permissions.ask)
  t.eq("always-proceed", settings_for({ permission = "auto" }).toolPermission)
  local read_only = settings_for({ permission = "auto", mode = "ask" })
  t.eq("request-review", read_only.toolPermission, "ask mode only reads, whatever the permission level")
  t.eq({ "command(rm)", "write_file(*)" }, read_only.permissions.deny)
  t.match("always%-proceed.*theme", t.read(vim.env.AVI_GEMINI_DIR .. "/settings.json"), "the user's file is left alone")
end

function T.a_command_waits_for_approval()
  setup()
  local id = start("CMD")
  local request = pending(id)
  t.eq("approval", request.kind)
  t.eq("touch made.txt", request.detail.command)
  call("respond", { session = id, request = request.id, response = { decision = "allow" } })
  idle(id)
  t.eq("Ran it", last_text(id))
end

function T.allowing_a_command_for_the_session_does_not_ask_again()
  setup()
  env("FAKE_AGY_TWICE", "1")
  local id = start("CMD")
  call("respond", { session = id, request = pending(id).id, response = { decision = "allow_session" } })
  idle(id)
  t.eq("Ran it twice", last_text(id))
end

function T.declining_with_feedback_steers_the_turn()
  local fake = setup()
  env("FAKE_AGY_WAIT_AFTER_DECLINE", "1")
  local id = start("CMD")
  call("respond", { session = id, request = pending(id).id, response = { decision = "deny", message = "use mkdir" } })
  idle(id)
  t.eq("deny", log(fake, "reply")[1].outcome.optionId)
  t.eq("STEERED[use mkdir]", last_text(id))
  t.eq("done", session(id).agent)
  t.eq(200, session(id).usage.input, "both prompts count")
end

function T.questions_are_answered_through_the_form()
  setup()
  local id = start("ASK")
  local request = pending(id)
  t.eq("question", request.kind)
  t.eq({ "Which fruit?", true, "Fig" },
    { request.questions[1].question, request.questions[1].multiSelect, request.questions[1].options[3].label })
  call("respond", { session = id, request = request.id,
    response = { answers = { ["Which fruit?"] = "Apple, Fig", ["Which color?"] = "purple" } } })
  idle(id)
  t.eq('You chose {"action": "accept", "content": {"q1": ["1", "3"], "q2_other": "purple"}}', last_text(id))
  t.eq("purple", items(id, "question")[1].answers["Which color?"])
end

function T.a_plan_is_shown_and_its_own_file_needs_no_approval()
  local fake = setup()
  local id = start("PLAN", { mode = "plan", permission = "ask" })
  idle(id)
  t.eq("1. Do it", items(id, "plan")[1].text)
  t.eq("Reply to approve", last_text(id))
  local modes = log(fake, "session/set_config_option")
  t.eq({ "mode", "plan" }, { modes[#modes].configId, modes[#modes].value })
end

function T.only_agys_own_notes_are_written_without_asking()
  setup()
  env("FAKE_AGY_PLAN", "../../../plan.md")
  local request = pending(start("PLAN", { mode = "plan", permission = "ask" }))
  t.eq("Write", request.tool)
end

function T.a_message_sent_while_a_request_is_open_does_not_fail_the_turn()
  setup()
  local id = start("CMD")
  pending(id)
  call("send", { session = id, text = "ECHO instead", steer = true })
  t.wait(function() return last_text(id) == "PROMPT[ECHO instead]" end)
  idle(id)
  t.eq("done", session(id).agent)
end

function T.interrupting_stops_the_turn_and_withdraws_requests()
  local fake = setup()
  local id = start("SLOW")
  t.wait(function() return last_text(id) == "Working on it" end)
  call("interrupt", { session = id })
  idle(id)
  t.eq("stopped", session(id).agent)
  t.eq("stopped", items(id, "tool")[1].status)
  call("send", { session = id, text = "CMD" })
  pending(id)
  call("interrupt", { session = id })
  idle(id)
  t.eq({}, session(id).requests)
  t.eq("cancelled", log(fake, "reply")[1].outcome.outcome)
end

function T.a_restarted_process_resumes_and_a_lost_conversation_is_replayed()
  local fake = setup()
  local id = start("ECHO one")
  idle(id)
  local saved = session(id).tool_session_id
  call("session_update", { session = id, fields = { effort = "high" } })
  call("send", { session = id, text = "ECHO two" })
  idle(id)
  t.eq(saved, log(fake, "session/resume")[1].sessionId)
  t.match("avi%-title", log(fake, "session/resume")[1]._meta.antigravity.systemPrompt.append)
  t.eq("PROMPT[ECHO two]", last_text(id))

  os.remove(fake .. "/" .. saved)
  call("session_update", { session = id, fields = { effort = "low" } })
  call("send", { session = id, text = "ECHO three" })
  idle(id)
  t.eq("done", session(id).agent)
  t.match("ECHO one.*ECHO two.*ECHO three", last_text(id))
  t.ok(session(id).tool_session_id ~= saved)
end

function T.failures_end_the_turn_with_a_reason()
  local fake = setup()
  local id = start("FAIL")
  idle(id)
  t.eq({ "failed", "quota exhausted" }, { session(id).agent, session(id).error })
  call("send", { session = id, text = "CRASH" })
  idle(id)
  t.match("agy crashed", session(id).error)
  call("send", { session = id, text = "ECHO back" })
  idle(id)
  t.eq("PROMPT[ECHO back]", last_text(id), "the next message starts it again")

  id = start("ECHO", { model = "nope" })
  idle(id)
  t.eq("Unknown model ID: nope", session(id).error)

  env("FAKE_AGY_SIGNED_OUT", "1")
  id = start("ECHO")
  idle(id)
  t.match("agy login", session(id).error)

  vim.env.AVI_GEMINI = "/nonexistent/agy"
  id = start("ECHO")
  idle(id)
  t.match("not installed", session(id).error)
  t.ok(#log(fake, "start") > 0)
end

return T
