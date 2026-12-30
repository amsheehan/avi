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
  vim.env.AVI_CODEX = vim.env.AVI_ROOT .. "/tests/bin/codex"
  vim.env.FAKE_CLAUDE_DIR = fake
  t.write(vim.env.AVI_CONFIG, vim.json.encode(vim.tbl_extend("force", { dev_autostart = false, provider = "codex" }, settings or {})))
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
local function log(fake)
  local list = {}
  for line in (t.read(fake .. "/codex.jsonl") or ""):gmatch("[^\n]+") do list[#list + 1] = vim.json.decode(line) end
  return list
end
local function last_text(id)
  local list = items(id, "assistant")
  return list[#list] and list[#list].text
end

function T.changed_instructions_reach_the_next_turn_of_a_live_thread()
  local fake = setup()
  t.stub_os("Darwin")
  local id = call("start", { directory = t.repo(), text = "hi" }).session
  idle(id)
  call("send", { session = id, text = "ECHO same" })
  idle(id)
  t.eq(1, #vim.tbl_filter(function(entry) return entry["thread/start"] or entry["thread/resume"] end, log(fake)),
    "unchanged instructions leave the thread alone")

  -- kittybrowser is installed while the thread is open.
  vim.env.AVI_KB = vim.env.AVI_ROOT .. "/tests/bin/kb"
  call("send", { session = id, text = "ECHO again" })
  idle(id)
  local resumes = vim.tbl_filter(function(entry) return entry["thread/resume"] end, log(fake))
  t.eq(1, #resumes)
  t.match("kb ctl %-i avi%-", resumes[1]["thread/resume"].developerInstructions)

  local function turns() return vim.tbl_filter(function(entry) return entry.turn end, log(fake)) end
  local sent = turns()
  t.eq(nil, sent[1].turn.additionalContext, "a fresh thread gets its instructions from thread/start")
  t.eq(nil, sent[2].turn.additionalContext, "unchanged instructions need no update")
  local context = t.ok(sent[3].turn.additionalContext, "resume parameters alone do not reach the model")
  t.eq("application", context.avi.kind)
  t.match("kb ctl %-i avi%-", context.avi.value)
  t.eq("ECHO again", sent[3].text)

  call("send", { session = id, text = "ECHO once more" })
  idle(id)
  t.eq(nil, turns()[4].turn.additionalContext, "a delivered update is not sent again")
end

function T.saved_threads_receive_instructions_even_if_avi_previously_sent_them_only_on_resume()
  local fake = setup()
  t.stub_os("Darwin")
  vim.env.AVI_KB = vim.env.AVI_ROOT .. "/tests/bin/kb"
  local id = call("start", { directory = t.repo(), text = "hi" }).session
  idle(id)
  session(id).codex_instructions = nil -- A session saved by an older Avi.
  local thread_id = session(id).tool_session_id
  daemon._reset()

  call("send", { session = id, text = "FAIL" })
  idle(id)
  t.eq("failed", session(id).agent)
  call("send", { session = id, text = "Try again" })
  idle(id)
  t.eq("done", session(id).agent)
  t.eq(thread_id, session(id).tool_session_id)
  local turns = vim.tbl_filter(function(entry) return entry.turn end, log(fake))
  t.match("kb ctl %-i avi%-", turns[2].turn.additionalContext.avi.value)
  t.eq(turns[2].turn.additionalContext, turns[3].turn.additionalContext, "retry an update after a failed turn")
end

function T.instructions_that_return_after_an_unfinished_turn_are_sent_again()
  local fake = setup()
  local id = call("start", { directory = t.repo(), text = "hi" }).session
  idle(id)
  call("session_update", { session = id, fields = { mode = "ask" } })
  call("send", { session = id, text = "FAIL" })
  idle(id)
  t.eq("failed", session(id).agent)
  call("session_update", { session = id, fields = { mode = "code" } })
  call("send", { session = id, text = "ECHO back" })
  idle(id)
  local turns = vim.tbl_filter(function(entry) return entry.turn end, log(fake))
  t.eq(nil, turns[2].turn.additionalContext.avi.value:find("save your work", 1, true))
  local context = t.ok(turns[3].turn.additionalContext, "the failed turn may have replaced the first instructions")
  t.match("save your work", context.avi.value)
end

function T.linux_threads_omit_the_shared_window_instructions_even_with_kb_installed()
  local fake = setup()
  t.stub_os("Linux")
  vim.env.AVI_KB = vim.env.AVI_ROOT .. "/tests/bin/kb"
  t.eq(1, vim.fn.executable(vim.env.AVI_KB))
  local id = call("start", { directory = t.repo(), text = "hi" }).session
  idle(id)
  local instructions = log(fake)[1]["thread/start"].developerInstructions
  t.match("avi%-title", instructions)
  t.eq(nil, instructions:find("A shared browser", 1, true), "Linux has no shared Ghostty window")
end

function T.a_turn_streams_text_tools_todos_and_usage()
  local fake = setup()
  local started = call("start", { directory = t.repo(), text = "hi" })
  local id = started.session
  idle(id)
  local s = session(id)
  t.eq("done", s.agent)
  t.eq("Codex says hi", s.name)
  t.eq("Hello from Codex", last_text(id))
  t.eq(120, s.context_tokens)
  t.eq(400000, s.context_window)
  t.eq(100, s.usage.input)
  t.eq("Edit", items(id, "tool")[1].name)
  t.eq({ "a.txt" }, items(id, "tool")[1].input.files)
  t.eq({ text = "Fix", status = "in_progress" }, items(id, "todos")[1].todos[2])
  local start = log(fake)[1]["thread/start"]
  t.eq("workspace-write", start.sandbox)
  t.eq("on-request", start.approvalPolicy)
  t.match("avi%-title", start.developerInstructions)
  t.eq(session(id).cwd, start.cwd)
  local ws = daemon._state().workspaces[started.workspace]
  t.eq({ ws.repository .. "/.git" }, start.config["sandbox_workspace_write.writable_roots"],
    "the sandbox may write the main repository's git data, or commits fail in a worktree")
  t.match("silently save your work", start.developerInstructions)

  call("send", { session = id, text = "ECHO again" })
  idle(id)
  t.eq("PROMPT[ECHO again]", last_text(id))
  t.eq(2, #vim.tbl_filter(function(entry) return entry.turn end, log(fake)), "one app-server serves both turns")
end

function T.an_untrusted_checkout_is_marked_untrusted_for_codex()
  local fake = setup()
  local repo = t.repo()
  t.sh(repo, "mkdir sub && touch sub/a && git add -A && git commit -qm sub")
  local started = call("start", {
    directory = repo .. "/sub", text = "ECHO go", untrusted = true, checkout = { detach = t.sh(repo, "git rev-parse HEAD") },
  })
  idle(started.session)
  local ws = daemon._state().workspaces[started.workspace]
  local untrusted = { trust_level = "untrusted" }
  -- Codex takes trust from the main repository unless the worktree says otherwise.
  t.eq({ [vim.uv.fs_realpath(ws.dir)] = untrusted, [vim.uv.fs_realpath(ws.cwd)] = untrusted },
    log(fake)[1]["thread/start"].config.projects)
  t.ok(ws.git_dir)
  t.eq(nil, log(fake)[1]["thread/start"].config["sandbox_workspace_write.writable_roots"],
    "code run in the sandbox could plant a hook in the main repository")
  t.eq("untrusted", log(fake)[1]["thread/start"].approvalPolicy, "with on-request, what the sandbox allows runs unasked")
  t.eq("user", log(fake)[1]["thread/start"].approvalsReviewer, "not a subagent in the user's place")

  idle(call("start", { directory = repo, text = "ECHO go" }).session)
  local plain = vim.tbl_filter(function(entry) return entry["thread/start"] end, log(fake))[2]["thread/start"]
  t.eq(nil, plain.config.projects)
  t.eq("on-request", plain.approvalPolicy)
  t.eq(nil, plain.approvalsReviewer)
end

function T.someone_elses_code_never_loosens_what_codex_asks_about()
  local codex = require("avi.provider.codex")
  local function policy(fields)
    return codex.thread_params(vim.tbl_extend("force", { cwd = "/x", untrusted_dir = "/x", model = "", mode = "code" }, fields)).approvalPolicy
  end
  t.eq("untrusted", policy({ untrusted = true, permission = "auto" }))
  t.eq("untrusted", policy({ untrusted = true, permission = "edits", mode = "ask" }))
  t.eq("never", policy({ permission = "auto" }))
  t.eq("on-request", policy({ permission = "edits" }))

  -- The same parameters resume a thread.
  local resumed = codex.thread_params({ cwd = "/x", untrusted_dir = "/x", model = "", untrusted = true, tool_session_id = "t" })
  t.eq({ "t", "user" }, { resumed.threadId, resumed.approvalsReviewer })
end

function T.delegated_thread_with_only_lifecycle_events_reads_its_final_turn()
  setup()
  local id = call("start", { directory = t.repo(), text = "SUMMARYONLY" }).session
  idle(id)
  t.wait(function() return #items(id, "assistant") == 2 end)
  local child = session(id).delegates[1]
  t.eq("helper: Run the tests", child.label)
  t.eq("done", child.status)
  t.eq("Finished", session(id).preview)
  for _, item in ipairs(items(id, "assistant")) do
    if item.parent then
      t.eq(child.id, item.parent)
      t.eq("The tests passed", item.text)
    end
  end
end

function T.a_finished_turn_is_followed_by_a_suggested_prompt()
  local fake = setup()
  local id = call("start", { directory = t.repo(), text = "ECHO" }).session
  t.wait(function() return session(id).suggestion end, 5000, "no suggestion arrived")
  t.eq("run the tests", session(id).suggestion)
  t.eq(1, #items(id, "assistant"), "the suggestion stays out of the transcript")
  call("send", { session = id, text = "ECHO again" })
  idle(id)
  local function samples() return vim.tbl_filter(function(entry) return entry["thread/sample"] end, log(fake)) end
  t.wait(function() return #samples() == 2 end)
  t.eq("turn-2", samples()[2]["thread/sample"].expectedTurnId)
  vim.wait(200)
  t.eq(nil, session(id).suggestion, "NONE is not a suggestion")
end

function T.suggested_prompts_can_be_turned_off()
  local fake = setup({ suggestions = false })
  local id = call("start", { directory = t.repo(), text = "ECHO" }).session
  idle(id)
  vim.wait(300)
  t.eq(nil, session(id).suggestion)
  t.eq({}, vim.tbl_filter(function(entry) return entry["thread/sample"] end, log(fake)))
end

function T.command_approval_accept_session_and_decline()
  setup()
  local started = call("start", { directory = t.repo(), text = "CMD" })
  local id = started.session
  t.wait(function() return session(id) and #session(id).requests == 1 end)
  local request = session(id).requests[1]
  t.eq("approval", request.kind)
  t.eq("touch made.txt", request.detail.command)
  call("respond", { session = id, request = request.id, response = { decision = "allow_session" } })
  idle(id)
  t.eq("Ran it (acceptForSession)", last_text(id))
  t.eq("done", items(id, "tool")[1].status)
  t.eq(0, items(id, "tool")[1].exit_code)

  call("send", { session = id, text = "CMD" })
  t.wait(function() return #session(id).requests == 1 end)
  call("respond", { session = id, request = session(id).requests[1].id, response = { decision = "deny" } })
  idle(id)
  t.eq("Declined", last_text(id))
  t.eq("error", items(id, "tool")[1].status)
end

function T.declining_with_feedback_steers_the_turn()
  setup()
  vim.env.FAKE_CODEX_WAIT_AFTER_DECLINE = "1"
  t.defer(function() vim.env.FAKE_CODEX_WAIT_AFTER_DECLINE = nil end)
  local started = call("start", { directory = t.repo(), text = "CMD" })
  local id = started.session
  t.wait(function() return session(id) and #session(id).requests == 1 end)
  call("send", { session = id, text = "use mkdir instead" })
  idle(id)
  t.eq("STEERED[use mkdir instead]", last_text(id))
end

function T.questions_are_answered_by_id()
  setup()
  local started = call("start", { directory = t.repo(), text = "ASK" })
  local id = started.session
  t.wait(function() return session(id) and #session(id).requests == 1 end)
  local request = session(id).requests[1]
  t.eq("question", request.kind)
  call("respond", { session = id, request = request.id, response = { answers = { ["Red or blue?"] = "Blue" } } })
  idle(id)
  t.eq("You chose Blue", last_text(id))
end

function T.interrupt_and_native_steer()
  local fake = setup()
  local started = call("start", { directory = t.repo(), text = "SLOW" })
  local id = started.session
  t.wait(function() return t.read(fake .. "/slow-started") end)
  call("send", { session = id, text = "go left", steer = true })
  idle(id)
  t.eq("STEERED[go left]", last_text(id))
  t.eq("go left", items(id, "user")[2].text)

  os.remove(fake .. "/slow-started")
  call("send", { session = id, text = "SLOW" })
  t.wait(function() return t.read(fake .. "/slow-started") end)
  call("interrupt", { session = id })
  t.wait(function() return session(id).agent == "stopped" end)
end

function T.failure_and_missing_thread_recovery()
  local fake = setup()
  local started = call("start", { directory = t.repo(), text = "ECHO one" })
  local id = started.session
  idle(id)
  call("send", { session = id, text = "FAIL" })
  t.wait(function() return session(id).agent == "failed" end)
  t.eq("model exploded", session(id).error)

  -- Changing a setting restarts the app-server; the saved thread has vanished.
  local thread = session(id).tool_session_id
  os.remove(fake .. "/" .. thread)
  call("session_update", { session = id, fields = { permission = "auto" } })
  call("send", { session = id, text = "ECHO two" })
  idle(id)
  t.eq("done", session(id).agent)
  t.match("<conversation%-history>.*User: ECHO one.*ECHO two%]", last_text(id))
  t.ok(session(id).tool_session_id ~= thread)
  local starts = vim.tbl_filter(function(entry) return entry["thread/start"] end, log(fake))
  t.eq("danger-full-access", starts[#starts]["thread/start"].sandbox)
  t.eq("never", starts[#starts]["thread/start"].approvalPolicy)
end

function T.modes_use_prompt_prefixes_and_a_read_only_sandbox()
  local fake = setup()
  local started = call("start", { directory = t.repo(), text = "ECHO q", mode = "ask" })
  idle(started.session)
  t.match("PROMPT%[Do NOT modify any files", last_text(started.session))
  t.eq("read-only", log(fake)[1]["thread/start"].sandbox)
  call("session_update", { session = started.session, fields = { mode = "plan" } })
  call("send", { session = started.session, text = "ECHO p" })
  idle(started.session)
  t.match("PROMPT%[Before implementing, first create a detailed plan", last_text(started.session))
end

function T.switching_from_claude_to_codex_replays_the_conversation()
  setup({ provider = "claude" })
  vim.env.AVI_CLAUDE = vim.env.AVI_ROOT .. "/tests/bin/claude"
  local started = call("start", { directory = t.repo(), text = "ECHO from claude" })
  local id = started.session
  idle(id)
  call("session_update", { session = id, fields = { provider = "codex" } })
  call("send", { session = id, text = "ECHO from codex" })
  idle(id)
  t.match("^PROMPT%[<conversation%-history>.*User: ECHO from claude.*ECHO from codex%]$", last_text(id))
end

function T.codex_text_mentioning_the_title_tag_and_errors_reported_once()
  setup()
  local started = call("start", { directory = t.repo(), text = "TITLEDOC" })
  local id = started.session
  idle(id)
  t.match("Put it first in a reply%.$", last_text(id))
  call("send", { session = id, text = "ERRNOTE" })
  t.wait(function() return session(id).agent == "failed" end)
  local errors = vim.tbl_filter(function(item) return item.level == "error" end, items(id, "notice"))
  t.eq(1, #errors, vim.inspect(errors))
  t.eq("usage limit reached", errors[1].text)
end

function T.switching_to_codex_after_a_long_non_ascii_message()
  setup({ provider = "claude" })
  vim.env.AVI_CLAUDE = vim.env.AVI_ROOT .. "/tests/bin/claude"
  local started = call("start", { directory = t.repo(), text = "ECHO " .. string.rep("é", 7000) })
  local id = started.session
  idle(id)
  call("session_update", { session = id, fields = { provider = "codex" } })
  call("send", { session = id, text = "ECHO from codex" })
  idle(id)
  t.eq("done", session(id).agent, tostring(session(id).error))
end

function T.a_steer_that_arrives_as_the_turn_ends_still_runs()
  setup()
  local started = call("start", { directory = t.repo(), text = "ECHO one" })
  local id = started.session
  t.wait(function() return session(id).agent == "active" end)
  call("send", { session = id, text = "ECHO steer", steer = true })
  t.wait(function() return session(id).agent ~= "active" end)
  vim.wait(2500)
  local s = session(id)
  local replies = vim.tbl_map(function(item) return item.text:match("PROMPT%[(.-)%]") or item.text end, items(id, "assistant"))
  t.eq(0, #s.queue, "the steered message is stranded in the queue; replies: " .. vim.inspect(replies))
  t.eq(nil, s.steering, "a stale steering flag would make the next interrupt drain the queue")
  t.eq({ "ECHO one", "ECHO steer" }, replies)
end

function T.a_steer_pending_when_its_session_is_closed_does_not_start_a_turn()
  setup()
  local started = call("start", { directory = t.repo() })
  local ws = daemon._state().workspaces[started.workspace]
  t.wait(function() return ws.status == "ready" end)
  call("session_create", { workspace = ws.id })
  local stale = session(started.session)
  call("send", { session = stale.id, text = "SLOW" })
  call("send", { session = stale.id, text = "ECHO steer", steer = true })
  call("session_delete", { session = stale.id })
  vim.wait(3000, function() return false end, 50)
  t.eq(nil, session(stale.id))
  t.ok(stale.agent ~= "active", "a turn was started for a session that no longer exists")
  t.eq(nil, vim.uv.fs_stat(vim.env.AVI_STATE_DIR .. "/transcripts/" .. stale.id .. ".jsonl"), "its transcript came back")
end

return T
