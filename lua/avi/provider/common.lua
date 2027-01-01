-- Pieces shared by the provider adapters.
--
-- An adapter is created with new(session, hooks) and exposes send(input),
-- interrupt(), respond(request, response), steer(input, callback) and close().
-- It reports through hooks:
--   item(item)                  upsert a finished transcript item
--   delta(id, type, text, parent) append streamed text to an item
--   request(request)            the agent needs an approval, an answer or a plan review
--   resolved(id)                a request was withdrawn by the agent
--   session(patch)              session fields changed (tool_session_id, title, usage…)
--   done(result)                the turn ended: { status = done|failed|interrupted, error }
--   suggestion(text)            after done: a guess at the user's next prompt
local M = {}

-- The program behind a provider. Gemini's is Google's Antigravity CLI.
function M.command(provider)
  return vim.env["AVI_" .. provider:upper()] or (provider == "gemini" and "agy" or provider)
end

M.title_instruction = table.concat({
  "You may set the session title by writing a short title (5-8 words) wrapped in XML tags:",
  "<avi-title>Your title here</avi-title>.",
  "Do this ONCE, at the very start of your first response in a conversation,",
  "and again only if the task changes substantially. The tag is hidden from the user.",
}, " ")

local save_steps = {
  commit = "1. git add -A  2. Commit with a short, descriptive message.",
  push = "1. git add -A  2. Commit with a short, descriptive message.  3. git push -u origin HEAD",
}

-- Standing instructions for a session: titling, plus saving work and the
-- base branch when the session runs in its own worktree, and the shared
-- browser (`browser`, a paragraph) when there is one.
function M.instructions(options)
  local parts = { M.title_instruction }
  if save_steps[options.autosave] then
    parts[#parts + 1] = "Before completing every response that changes the workspace, silently save your work: "
      .. save_steps[options.autosave] .. " Mention it only if it fails."
  end
  if options.base then
    parts[#parts + 1] = "This workspace is a git worktree on its own branch, created from " .. options.base
      .. ". Pull requests and merges should target " .. options.base .. " unless the user says otherwise."
  end
  parts[#parts + 1] = options.browser
  return table.concat(parts, "\n\n")
end

M.mode_prefix = {
  plan = "Before implementing, first create a detailed plan and present it for review. "
    .. "Do not modify any files yet. Once the plan is approved, proceed with implementation.\n\n",
  ask = "Do NOT modify any files. Only read files and answer questions.\n\n",
}

local open_tag, close_tag = "<avi-title>", "</avi-title>"

-- Take a leading <avi-title> tag off a message. Only a tag that opens the
-- message counts, so text that merely mentions the tag is left alone. While
-- `streaming`, a tag that has started but not finished arriving is held back.
-- Returns the visible text and the title, if a complete tag was found.
function M.strip_title(text, streaming)
  local lead = text:match("^%s*")
  local rest = text:sub(#lead + 1)
  if vim.startswith(rest, open_tag) then
    local finish, finish_end = rest:find(close_tag, #open_tag + 1, true)
    if finish then
      local title = vim.trim(rest:sub(#open_tag + 1, finish - 1))
      return (rest:sub(finish_end + 1):gsub("^%s+", "")), title ~= "" and title or nil
    end
    return streaming and "" or text
  elseif streaming and #rest < #open_tag and open_tag:sub(1, #rest) == rest then
    return "" -- nothing but whitespace or the start of a tag so far
  end
  return text
end

-- Streams text deltas with title tags removed. feed() returns the new visible
-- text to append (possibly empty) and a title when one completes.
function M.title_filter()
  local raw, emitted, reported = "", 0, nil
  return function(delta)
    raw = raw .. delta
    local clean, title = M.strip_title(raw, true)
    local fresh = clean:sub(emitted + 1)
    emitted = math.max(emitted, #clean)
    if title and title ~= reported then
      reported = title
      return fresh, title
    end
    return fresh
  end
end

local string_limit = 20000

-- The first `limit` bytes of text, without splitting a UTF-8 character.
function M.cut(text, limit)
  if #text <= limit then return text end
  while limit > 0 do
    local byte = text:byte(limit + 1)
    if not byte or byte < 0x80 or byte >= 0xC0 then break end
    limit = limit - 1
  end
  return text:sub(1, limit)
end

-- Tool inputs can carry whole files; keep them bounded in the transcript.
function M.trim(value, depth)
  depth = depth or 0
  if type(value) == "string" then
    if #value > string_limit then
      return M.cut(value, string_limit) .. "\n… (" .. (#value - string_limit) .. " more bytes)"
    end
    return value
  elseif type(value) == "table" and depth < 6 then
    local copy = {}
    for key, item in pairs(value) do copy[key] = M.trim(item, depth + 1) end
    return copy
  elseif type(value) == "table" then
    return nil
  elseif value == vim.NIL then
    return nil
  end
  return value
end

-- Earlier conversation as text, for a provider with no session to resume
-- (a fork, a switched provider, or a lost resume id).
function M.history(items, total_limit, entry_limit)
  total_limit, entry_limit = total_limit or 96000, entry_limit or 12000
  local entries = {}
  for _, item in ipairs(items) do
    if (item.type == "user" or item.type == "assistant") and not item.parent and vim.trim(item.text or "") ~= "" then
      local text = item.text
      if #text > entry_limit then text = M.cut(text, entry_limit) .. "\n[truncated]" end
      entries[#entries + 1] = (item.type == "user" and "User: " or "Assistant: ") .. text
    end
  end
  if #entries == 0 then return nil end
  -- Keep the first entry and as much of the newest tail as fits.
  local kept, size = {}, #entries[1]
  local first_kept = #entries + 1
  for index = #entries, 2, -1 do
    if size + #entries[index] > total_limit then break end
    size = size + #entries[index]
    first_kept = index
  end
  kept[1] = entries[1]
  if first_kept > 2 then kept[#kept + 1] = "[" .. (first_kept - 2) .. " earlier messages omitted]" end
  for index = first_kept, #entries do kept[#kept + 1] = entries[index] end
  return "<conversation-history>\n" .. table.concat(kept, "\n\n") .. "\n</conversation-history>\n\n"
    .. "The conversation above happened earlier in this workspace. Continue from it.\n\n"
end

-- Split a stream into lines, keeping the unfinished tail between chunks.
function M.line_reader(on_line)
  local partial = ""
  return function(_, data)
    data[1] = partial .. data[1]
    partial = table.remove(data) or ""
    for _, line in ipairs(data) do
      if line ~= "" then on_line(line) end
    end
  end
end

return M
