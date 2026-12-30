-- One file's diff in a single column. The buffer holds only the code, so the
-- language's syntax colours apply; line numbers and signs are in the gutter.
local M = {}

local namespace = vim.api.nvim_create_namespace("avi-unified")
local gutters = {} -- buffer -> { rows, digits }
local backgrounds = { add = "AviDiffAdd", del = "AviDiffDel", hunk = "AviDiffFile" }
local signs = { add = "+", del = "-", context = " " }

-- Lines and rows for the parsed files of a diff (see sidebyside.parse); `file`
-- is the entry from git.changes. A row is { kind, old, new, label, target =
-- line in the new file, changed, quote = diff lines shown there }.
function M.lines(files, file)
  local lines, rows = {}, {}
  local function add(text, row)
    lines[#lines + 1], rows[#rows + 1] = text, row
  end
  for _, parsed in ipairs(files) do
    for _, hunk in ipairs(parsed.hunks) do
      local target = hunk.start
      if #rows > 0 or target > 1 then add("", { kind = "hunk", label = "⋯ " .. hunk.header, target = target }) end
      local added = {} -- of the current run of changes, shown after its removed lines
      local function flush()
        for _, row in ipairs(added) do
          add(row[4], { kind = "add", new = row[3], target = row[3], changed = true, quote = { "+" .. row[4] } })
          target = row[3] + 1
        end
        added = {}
      end
      for _, row in ipairs(hunk.rows) do
        if row.changed then
          if row[2] then
            add(row[2], { kind = "del", old = row[1], target = target, changed = true, quote = { "-" .. row[2] } })
          end
          if row[4] then added[#added + 1] = row end
        else
          flush()
          add(row[2], { kind = "context", old = row[1], new = row[3], target = row[3], quote = { " " .. row[2] } })
          target = row[3] + 1
        end
      end
      flush()
    end
  end
  if #lines == 0 then
    local note = files[1] and files[1].note
    if not file then note = "No changes."
    elseif file.binary then note = "Binary file, not shown"
    elseif file.from then note = "Renamed from " .. file.from .. ", content unchanged" end
    add("", { kind = "note", label = note or "No changes to the content" })
  end
  return lines, rows
end

-- The 'statuscolumn' of a diff: old number, new number, sign.
function M.gutter()
  local gutter = gutters[vim.api.nvim_win_get_buf(vim.g.statusline_winid)]
  local row = gutter and gutter.rows[vim.v.lnum]
  if not row then return "" end
  local digits = gutter.digits
  if not signs[row.kind] then
    return "%#" .. (backgrounds[row.kind] or "Normal") .. "#" .. string.rep(" ", row.kind == "hunk" and digits * 2 + 4 or 1)
  end
  local text = vim.v.virtnum ~= 0 and string.rep(" ", digits * 2 + 4)
    or ("%" .. digits .. "s %" .. digits .. "s %s "):format(row.old or "", row.new or "", signs[row.kind])
  return "%#" .. (row.changed and backgrounds[row.kind] .. "Gutter" or "AviDim") .. "#" .. text
end

M._gutters = gutters

-- For a buffer that is gone, or about to be.
function M.forget(buffer) gutters[buffer] = nil end

function M.clear(buffer, window)
  gutters[buffer] = nil
  vim.api.nvim_buf_clear_namespace(buffer, namespace, 0, -1)
  vim.wo[window].statuscolumn = ""
end

-- Colours, gutter and wrapping for a buffer that holds M.lines.
function M.decorate(buffer, window, rows, path)
  local digits = 3
  for index, row in ipairs(rows) do
    digits = math.max(digits, #tostring(math.max(row.old or 0, row.new or 0)))
    if row.label or row.changed then
      vim.api.nvim_buf_set_extmark(buffer, namespace, index - 1, 0, {
        line_hl_group = backgrounds[row.kind], hl_mode = "combine",
        virt_text = row.label and { { row.label, "AviDim" } } or nil, virt_text_pos = row.label and "overlay" or nil,
      })
    end
  end
  gutters[buffer] = { rows = rows, digits = digits }
  vim.bo[buffer].syntax = path and vim.filetype.match({ buf = buffer, filename = path }) or ""
  -- A hunk starts in the middle of the code, so what looks like a syntax error is not one.
  vim.wo[window].winhighlight = "Error:NormalFloat"
  vim.wo[window].wrap = true
  vim.wo[window].breakindent = false -- its indent would be a gap in the line's colour
  vim.wo[window].statuscolumn = "%!v:lua.require'avi.ui.unified'.gutter()"
end

return M
