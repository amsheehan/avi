-- How a review and avi's own questions are drawn and announced.
local t = require("helpers")
local T = {}

local function render() return require("avi.ui.render") end

local function item(fields)
  return vim.tbl_extend("force", {
    id = "item-1", type = "review", round = 1, posted = "posted",
    pr = { repo = "me/app", number = 41, title = "Cache the lookup", url = "https://github.com/me/app/pull/41" },
    summary = "Two problems.",
    findings = {
      { id = 1, severity = "critical", file = "src/cache.lua", line = 12, title = "Stale entry", body = "Never expires.\nThe old tenant stays." },
      { id = 2, severity = "major", file = "src/key.lua", title = "Keys collide", body = "Two tenants share one." },
    },
  }, fields or {})
end

local function lines(fields) return render().item(item(fields), {}).lines end

-- The highlight group of the text after the bar, on the line holding `text`.
local function group_of(out, text)
  for _, mark in ipairs(out.marks) do
    if out.lines[mark.line + 1]:find(text, 1, true) and mark.col_start == #"│ " then return mark.group end
  end
end

function T.a_review_lists_its_summary_and_findings()
  t.eq({
    "╭─ Review of #41  · posted to GitHub",
    "│ Two problems.",
    "│ ",
    "│ critical  src/cache.lua:12  Stale entry",
    "│   Never expires.",
    "│   The old tenant stays.",
    "│ ",
    "│ major  src/key.lua  Keys collide",
    "│   Two tenants share one.",
    "╰─",
    "",
  }, lines())
end

function T.each_severity_has_its_colour()
  local findings = {}
  for index, severity in ipairs({ "critical", "major", "minor" }) do
    findings[index] = { id = index, severity = severity, title = severity .. " title", body = "" }
  end
  local out = render().item(item({ findings = findings }), {})
  t.eq("AviError", group_of(out, "critical title"))
  t.eq("AviWarn", group_of(out, "major title"))
  t.eq("AviDim", group_of(out, "minor title"))
end

function T.a_later_round_says_which()
  t.eq("╭─ Review of #41, round 2  · in this session only", lines({ round = 2, posted = "session" })[1])
end

function T.the_heading_says_what_became_of_the_review()
  local states = {
    posted = "posted to GitHub", held = "not posted yet", none = "not posted",
    failed = "could not be posted", session = "in this session only",
  }
  for posted, state in pairs(states) do
    t.eq("╭─ Review of #41  · " .. state, lines({ posted = posted })[1])
  end
end

function T.a_finding_without_a_file_shows_no_location()
  local out = lines({ summary = "", findings = { { id = 1, severity = "major", title = "Review", body = "All of it." } } })
  t.eq({ "╭─ Review of #41  · posted to GitHub", "│ major  Review", "│   All of it.", "╰─", "" }, out)
end

function T.a_review_without_findings_says_so()
  local out = lines({ posted = "none", summary = "Reads well.", findings = {} })
  t.eq({ "╭─ Review of #41  · not posted", "│ Reads well.", "│ ", "│ No findings.", "╰─", "" }, out)
end

local function footer(request)
  return render().footer({ session = { agent = "done", requests = { request }, queue = {} } }).lines
end

function T.avi_owns_up_to_its_own_questions()
  t.eq({ "  ⚠ avi has a question", "    ga  answer", "" }, footer({ kind = "question", own = "next_mine" }))
  t.eq({ "  ⚠ The agent has a question", "    ga  answer   ·   or type a reply", "" }, footer({ kind = "question" }))
end

local function announced(request)
  local client, avi = require("avi.client"), require("avi")
  local state, notify, said = client.state, vim.notify, {}
  t.defer(function() client.state, vim.notify = state, notify end)
  vim.notify = function(text) said[#said + 1] = text end
  local session = { kind = "chat", name = "Cache fix", agent = "done", requests = {}, workspace = "w" }
  local id = "s-" .. tostring(request.own)
  client.state = { sessions = { [id] = session }, workspaces = {}, projects = {} }
  avi._on_state()
  session.requests = { request }
  avi._on_state()
  return said
end

function T.the_notification_for_avis_question_names_avi()
  t.eq({ "avi has a question about Cache fix" }, announced({ kind = "question", own = "next_mine" }))
  t.eq({ "Cache fix has a question" }, announced({ kind = "question" }))
end

return T
