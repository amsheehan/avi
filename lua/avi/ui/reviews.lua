-- The floating list of pull requests to review: the user's own, and those that
-- wait for a review of the user or a team. Choosing one starts its review.
local client = require("avi.client")
local motion = require("avi.ui.motion")
local picker = require("avi.ui.picker")
local sidebar = require("avi.ui.sidebar")
local M = {}

local headings = {
  { "mine", "Yours" }, { "review", "Needs your review" }, { "team", "Needs your team's review" },
}
local check_marks = { passing = { "✓", "AviOk" }, failing = { "✗", "AviError" }, pending = { "●", "AviInfo" } }
local footer = "Enter review · o open in browser · r refresh"
local namespace = vim.api.nvim_create_namespace("avi-review-spinners")
local group = vim.api.nvim_create_augroup("avi-review-list", { clear = true })

local list    -- the open picker
local reply   -- what the background process said last
local actions
local spinners, frame = {}, nil
local pending -- what the review that is starting in the background was started with

local function is_open() return list ~= nil and vim.api.nvim_win_is_valid(list.window) end

local function columns(text) return vim.fn.strdisplaywidth(text) end
local function pad(text, width) return text .. string.rep(" ", width - columns(text)) end

-- Like sidebar.truncate, for text whose characters can be two columns wide.
local function cut(text, width)
  if columns(text) <= width then return text end
  local count, shorter = vim.fn.strchars(text), nil
  repeat
    count = count - 1
    shorter = vim.fn.strcharpart(text, 0, count) .. "…"
  until count <= 0 or columns(shorter) <= width
  return shorter
end

local function reference(pr)
  return sidebar.truncate(vim.fs.basename(pr.repo), 24) .. " #" .. pr.number
end

-- What stands between the title and the checks: { text, highlight } for each.
local function notes(pr, mine)
  local found = {}
  local function add(text) found[#found + 1] = { "  " .. text, "AviDim" } end
  if not mine and pr.author then add("@" .. sidebar.truncate(pr.author, 20)) end
  if pr.draft then add("draft") end
  if not pr.project then add("no project here") end
  return found
end

local function mark_of(pr)
  local starting = pending and pending.repo == pr.repo and pending.number == pr.number
  local status = (starting or pr.stage and pr.stage ~= "asking") and "active" or pr.status
  if not status then return " " end
  if status == "active" or status == "preparing" then return "◌", true end
  return sidebar.icon(status), false
end

-- The row of a pull request, `width` columns wide, and its highlights. The
-- title gets what the rest leaves.
local function label(pr, mine, reference_width, width)
  local text, marks = "", {}
  local function add(piece, group)
    if group and pr.project then marks[#marks + 1] = { #text, #text + #piece, group } end
    text = text .. piece
  end
  local icon, turning = mark_of(pr)
  add(icon)
  add(" " .. pad(reference(pr), reference_width) .. "  ")
  local about = notes(pr, mine)
  local room = width - columns(text) - 9 -- the checks and the age
  for _, note in ipairs(about) do room = room - columns(note[1]) end
  add(pad(cut(pr.title, room), room))
  for _, note in ipairs(about) do add(note[1], note[2]) end
  local checks = check_marks[pr.checks] or { " " }
  add("  ")
  add(checks[1], checks[2])
  local age = sidebar.ago(pr.updated_at)
  add(string.rep(" ", 6 - columns(age)) .. age, "AviDim")
  if not pr.project then marks = { { 0, #text, "AviDim" } } end
  return text, marks, turning
end

-- `text` in lines of at most `width` columns, broken between words.
local function wrapped(text, width)
  local lines = {}
  for paragraph in vim.gsplit(text, "\n", { trimempty = true }) do
    local line = ""
    for word in paragraph:gmatch("%S+") do
      if line ~= "" and columns(line .. " " .. word) > width then
        lines[#lines + 1], line = line, ""
      end
      line = line == "" and word or line .. " " .. word
    end
    lines[#lines + 1] = line
  end
  return lines
end

-- A row is a pull request, { pr, text, marks }, or only { text, marks }.
local function items()
  local room = picker.max_width() - 4
  local found, reference_width, width = {}, 0, columns(footer) + 2
  local function say(text, group) found[#found + 1] = { text = text, marks = { { 0, #text, group } } } end
  if reply.problem and not reply.loading then
    for _, line in ipairs(wrapped(reply.problem, room)) do say(line, "AviWarn") end
  end
  for _, heading in ipairs(headings) do
    local group = reply.groups[heading[1]] or {}
    if #group > 0 then say(heading[2], "AviTitle") end
    for _, pr in ipairs(group) do
      found[#found + 1] = { pr = pr, mine = heading[1] == "mine" }
      reference_width = math.max(reference_width, columns(reference(pr)))
    end
  end
  for _, item in ipairs(found) do
    if item.pr then
      local natural = 2 + reference_width + 2 + columns(item.pr.title) + 9
      for _, note in ipairs(notes(item.pr, item.mine)) do natural = natural + columns(note[1]) end
      width = math.max(width, natural)
    end
  end
  width = math.min(width, room)
  spinners, frame = {}, nil
  for row, item in ipairs(found) do
    if item.pr then
      local turning
      item.text, item.marks, turning = label(item.pr, item.mine, reference_width, width)
      if turning then spinners[row - 1] = item.pr.project == nil end
    end
  end
  if #found == 0 then say(reply.loading and "Loading…" or "No open pull requests.", "AviDim") end
  return found
end

local function title()
  if pending then return "Code review · Starting the review…" end
  local known = vim.iter(headings):any(function(heading) return #(reply.groups[heading[1]] or {}) > 0 end)
  return "Code review" .. (reply.loading and known and " · Loading…" or "")
end

local function ask(params)
  local found, problem = client.call("reviews", params)
  found = found or { groups = {}, problem = problem }
  if vim.deep_equal(reply, found) then return false end
  reply = found
  return true
end

local function draw()
  if not is_open() then return end
  vim.api.nvim_buf_clear_namespace(list.buffer, namespace, 0, -1)
  list.update(items(), title())
  M.tick()
end

vim.api.nvim_create_autocmd("VimResized", { group = group, callback = draw })

-- What a review is refused for unless the user agrees: the flag of the
-- failure, the question, and the parameter that says yes.
local questions = {
  { "archived", "This pull request's session \"%s\" is archived. Un-archive it to review?", "unarchive" },
  { "busy", "A session in this workspace is still working. Review anyway?", "anyway" },
  { "branch_gone", "Its branch no longer exists. Review in a new workspace instead?", "fresh" },
}

local start

-- How the start with `params` ended. Without a list there is nobody to ask, and
-- the new session is in the sidebar.
local function ended(params, result, problem, why)
  if result and result.session then
    if not is_open() then return end
    list.close()
    return actions.open(result.session)
  end
  draw()
  for _, question in ipairs(is_open() and questions or {}) do
    if why and why[question[1]] then
      return picker.confirm(question[2]:format(why.name), function()
        start(vim.tbl_extend("force", params, { [question[3]] = true }))
      end, { default = "No" })
    end
  end
  vim.notify(problem or "avi no longer knows how the start of this review ended. Pick the pull request again.",
    vim.log.levels.ERROR)
end

start = function(params)
  if pending then return vim.notify("A review is already starting.") end
  local result, problem, why = client.call("review_start", params)
  if not (result and result.starting) then return ended(params, result, problem, why) end
  pending = params
  draw()
end

-- See whether the review that is starting has started.
local function check_pending()
  local params = pending
  local result, problem, why = client.call("review_outcome", { repo = params.repo, number = params.number })
  if result and result.starting then return end
  pending = nil
  -- Later, for this runs inside of client.poll, and opening a session polls.
  vim.schedule(function() ended(params, result, problem, why) end)
end

local function choose(item)
  local pr = item.pr
  if not pr.project then return vim.notify("avi has no project for " .. pr.repo .. ".") end
  start({ repo = pr.repo, number = pr.number })
end

-- given: open(session id).
function M.open(given)
  if is_open() then list.close() end
  actions = given
  ask()
  list = picker.open({
    title = title(), items = items(), stay = true, footer = footer,
    format = function(item) return item.text, item.marks end,
    is_text = function(item) return not item.pr end,
    id = function(item) return item.pr.url end,
    on_choice = choose,
    keys = {
      o = function(item) if item then vim.ui.open(item.pr.url) end end,
      r = function()
        ask({ refresh = true })
        draw()
      end,
    },
  })
  M.tick()
end

function M.on_state()
  if pending then check_pending() end
  if not is_open() then return end
  if ask() then draw() end
end

function M.tick()
  if not is_open() or not next(spinners) then return end
  local icon = motion.enabled and motion.frame(motion.spinner, 120) or nil
  if frame == icon then return end
  frame = icon
  vim.api.nvim_buf_clear_namespace(list.buffer, namespace, 0, -1)
  if not icon then return end
  for row, dim in pairs(spinners) do
    -- The picker indents selectable rows by two spaces.
    vim.api.nvim_buf_set_extmark(list.buffer, namespace, row, 2, {
      virt_text = { { icon, dim and "AviDim" or nil } }, virt_text_pos = "overlay", hl_mode = "combine",
    })
  end
end

return M
