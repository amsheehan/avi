-- A unified diff laid out side by side: the old file on the left, the new one
-- on the right, with line numbers, removed lines in red and added lines in green.
local M = {}

function M.setup_highlights()
  local light = vim.o.background == "light"
  vim.api.nvim_set_hl(0, "AviDiffAdd", { bg = light and "#dafbe1" or "#12261e", default = true })
  vim.api.nvim_set_hl(0, "AviDiffDel", { bg = light and "#ffebe9" or "#2d1619", default = true })
  vim.api.nvim_set_hl(0, "AviDiffFile", { bold = true, bg = light and "#f6f8fa" or "#1c2128", default = true })
end

-- Files of a unified diff: { path, added, deleted, note, hunks = { { header, rows } } }.
-- A row is { old number, old text, new number, new text, changed = true or nil };
-- a missing side is nil.
function M.parse(diff)
  local files, file, hunk, old, new = {}, nil, nil, 0, 0
  local removed = {} -- rows waiting for an added line to sit beside
  for _, line in ipairs(diff) do
    local sign = line:sub(1, 1)
    if vim.startswith(line, "diff --git ") then
      file = { path = line:match(" b/(.*)$") or line, added = 0, deleted = 0, hunks = {} }
      files[#files + 1], hunk, removed = file, nil, {}
    elseif not file then
      -- Nothing before the first file header is part of a diff.
    elseif vim.startswith(line, "@@") then
      local old_start, new_start, rest = line:match("^@@ %-(%d+)[,%d]* %+(%d+)[,%d]* @@ ?(.*)$")
      old, new = tonumber(old_start) or 0, tonumber(new_start) or 0
      hunk = { header = rest or "", rows = {} }
      file.hunks[#file.hunks + 1], removed = hunk, {}
    elseif not hunk then
      if vim.startswith(line, "Binary files") then file.note = "Binary file, not shown" end
      if vim.startswith(line, "new file") then file.note = "New file" end
      if vim.startswith(line, "deleted file") then file.note = "Deleted file" end
      local renamed = line:match("^rename to (.*)$")
      if renamed then file.path = renamed end
    elseif sign == "-" then
      local row = { old, line:sub(2), changed = true }
      hunk.rows[#hunk.rows + 1], removed[#removed + 1] = row, row
      old, file.deleted = old + 1, file.deleted + 1
    elseif sign == "+" then
      -- Beside the oldest removed line that has no partner yet, else on a row of its own.
      local row = table.remove(removed, 1)
      if row then
        row[3], row[4] = new, line:sub(2)
      else
        hunk.rows[#hunk.rows + 1] = { nil, nil, new, line:sub(2), changed = true }
      end
      new, file.added = new + 1, file.added + 1
    elseif sign == " " or line == "" then
      hunk.rows[#hunk.rows + 1] = { old, line:sub(2), new, line:sub(2) }
      old, new, removed = old + 1, new + 1, {}
    end
  end
  return files
end

-- Cut or pad text to exactly `width` display cells.
local function fit(text, width)
  text = text:gsub("\t", "    "):gsub("%c", " ")
  if vim.fn.strdisplaywidth(text) > width then
    text = vim.fn.strcharpart(text, 0, width - 1)
    while vim.fn.strdisplaywidth(text) > width - 1 do text = vim.fn.strcharpart(text, 0, vim.fn.strchars(text) - 1) end
    text = text .. "›"
  end
  return text .. string.rep(" ", width - vim.fn.strdisplaywidth(text))
end

-- Lines and highlights for a window `width` cells wide.
-- Returns lines, marks = { { line, col_start, col_end, group } } (0-based, end -1 for the whole line).
function M.render(diff, width)
  local lines, marks = {}, {}
  local function add(text, group)
    lines[#lines + 1] = text
    if group then marks[#marks + 1] = { #lines - 1, 0, -1, group } end
  end
  local files = M.parse(diff)
  local digits = 3
  for _, file in ipairs(files) do
    for _, hunk in ipairs(file.hunks) do
      local last = hunk.rows[#hunk.rows]
      if last then digits = math.max(digits, #tostring(math.max(last[1] or 0, last[3] or 0))) end
    end
  end
  -- Each side: number, a sign, the text. A bar separates the two sides.
  local cell = math.max(10, math.floor((width - 1) / 2) - digits - 3)
  local function side(number, text, sign)
    if not text then return string.rep(" ", digits + 3 + cell) end
    return string.format("%" .. digits .. "d %s ", number, sign) .. fit(text, cell)
  end
  for index, file in ipairs(files) do
    if index > 1 then add("") end
    add(" " .. file.path .. "   +" .. file.added .. " −" .. file.deleted, "AviDiffFile")
    local stats = #" " + #file.path + 3
    marks[#marks + 1] = { #lines - 1, stats, stats + #("+" .. file.added), "AviAdd" }
    marks[#marks + 1] = { #lines - 1, stats + #("+" .. file.added) + 1, -1, "AviDel" }
    if file.note then add(" " .. file.note, "AviDim") end
    for _, hunk in ipairs(file.hunks) do
      add(string.rep(" ", digits + 1) .. "⋯ " .. hunk.header, "AviDim")
      for _, row in ipairs(hunk.rows) do
        local changed = row.changed
        local left = side(row[1], row[2], changed and "-" or " ")
        local right = side(row[3], row[4], changed and "+" or " ")
        lines[#lines + 1] = left .. "│" .. right
        local line, start = #lines - 1, #left + #"│"
        marks[#marks + 1] = { line, 0, digits, "AviDim" }
        marks[#marks + 1] = { line, #left, start, "AviDim" }
        marks[#marks + 1] = { line, start, start + digits, "AviDim" }
        if changed and row[2] then
          marks[#marks + 1] = { line, digits, #left, "AviDiffDel" }
          marks[#marks + 1] = { line, digits + 1, digits + 2, "AviDel" }
        end
        if changed and row[4] then
          marks[#marks + 1] = { line, start + digits, -1, "AviDiffAdd" }
          marks[#marks + 1] = { line, start + digits + 1, start + digits + 2, "AviAdd" }
        end
      end
    end
  end
  return lines, marks
end

return M
