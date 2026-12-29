-- Literal phrase matching for conversation titles and messages.
local M = {}

local function normalize(text)
  return vim.trim((text or ""):gsub("%s+", " "))
end

function M.matcher(query)
  local needle = normalize(query)
  if needle == "" then return function() end end
  local pattern = vim.regex([[\c\V]] .. vim.fn.escape(needle, [[\]]))
  return function(text)
    local line = normalize(text)
    local first = pattern:match_str(line)
    if not first then return end
    -- Start the preview near the match, keeping UTF-8 characters intact.
    local start = math.max(0, vim.fn.charidx(line, first) - 18)
    local preview = vim.fn.strcharpart(line, start, 120)
    return (start > 0 and "…" or "") .. preview .. (vim.fn.strchars(line) > start + 120 and "…" or "")
  end
end

return M
