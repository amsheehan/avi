local M = {}
local state = vim.env.AVI_STATE_DIR or (vim.fn.stdpath("state") .. "/avi")
local inline_limit = 64 * 1024
local image_extensions = { png = true, jpg = true, jpeg = true, gif = true, webp = true }
local text_prefix = "[Avi attachment: "

local function filename(path)
  return vim.fn.fnamemodify(path, ":t"):gsub("[%c]", " ")
end

function M.add(attachments, path, directory, label)
  if path == "~" or vim.startswith(path, "~/") then
    path = vim.env.HOME .. path:sub(2)
  elseif not vim.startswith(path, "/") then
    path = directory .. "/" .. path
  end
  path = vim.uv.fs_realpath(path)
  local stat = path and vim.uv.fs_stat(path)
  if not stat or stat.type ~= "file" then
    return false, "Choose a readable regular file."
  end
  if vim.fn.filereadable(path) ~= 1 then
    return false, "Cannot read " .. path
  end
  for _, attachment in ipairs(attachments) do
    if attachment.path == path then return true end
  end
  table.insert(attachments, { path = path, label = label or filename(path) })
  return true
end

local function as_text(path, remaining)
  local file, err = vim.uv.fs_open(path, "r", 0)
  if not file then return nil, err end
  local bytes, read_error = vim.uv.fs_read(file, remaining + 1, 0)
  vim.uv.fs_close(file)
  if not bytes then return nil, read_error end
  if #bytes > remaining or bytes:find("[%z\1-\8\11\12\14-\31]") then return nil end
  if vim.fn.list2str(vim.fn.str2list(bytes, true), true) ~= bytes then return nil end
  return bytes
end

-- What to send to the agent for the attachments. An agent elsewhere cannot open
-- files here: `place` copies one to it and returns the path there.
function M.inputs(attachments, place)
  local result = {}
  local remaining = inline_limit
  for _, attachment in ipairs(attachments) do
    local path = attachment.path
    if vim.fn.filereadable(path) ~= 1 then
      return nil, "Attachment is no longer readable: " .. attachment.label
    end
    if image_extensions[vim.fn.fnamemodify(path, ":e"):lower()] then
      local there, why = path, nil
      if place then there, why = place(path) end
      if not there then return nil, "Could not copy " .. attachment.label .. ": " .. why end
      table.insert(result, { type = "localImage", path = there })
    else
      local text, err = as_text(path, remaining)
      if err then return nil, "Could not read " .. attachment.label .. ": " .. err end
      local header = text_prefix .. vim.json.encode(attachment.label) .. "]\n"
      if text then
        remaining = remaining - #text
        table.insert(result, { type = "text", text = header .. text })
      else
        local there, why = path, nil
        if place then there, why = place(path) end
        if not there then return nil, "Could not copy " .. attachment.label .. ": " .. why end
        table.insert(result, {
          type = "text",
          text = header .. "Local file path: " .. vim.json.encode(there)
            .. "\nUse available file tools to inspect this attachment if supported.",
        })
      end
    end
  end
  return result
end

function M.describe(input)
  if input.type == "localImage" then
    return "Image · " .. filename(input.path)
  elseif input.type == "image" then
    return "Image attachment"
  elseif input.type == "text" and vim.startswith(input.text, text_prefix) then
    local header = input.text:match("^([^\n]*)") or ""
    local ok, label = pcall(vim.json.decode, header:sub(#text_prefix + 1, -2))
    if ok and type(label) == "string" then return "File · " .. label end
  end
end

function M.clipboard(callback)
  if vim.fn.has("mac") ~= 1 or vim.fn.executable("osascript") ~= 1 then
    local lines = vim.fn.getreg("+", 1, true)
    return callback({ text = table.concat(lines, "\n") })
  end
  local cache = state .. "/attachments"
  vim.fn.mkdir(cache, "p", 448)
  local image = cache .. "/clipboard-" .. vim.fn.getpid() .. "-" .. tostring(vim.uv.hrtime()) .. ".png"
  vim.system({ "osascript", "-l", "JavaScript", vim.env.AVI_ROOT .. "/scripts/clipboard.js", image },
    { text = true }, vim.schedule_wrap(function(result)
      if result.code ~= 0 then
        return callback(nil, vim.trim(result.stderr or "Could not read the clipboard."))
      end
      local ok, payload = pcall(vim.json.decode, result.stdout)
      if not ok then return callback(nil, "Could not read the clipboard response.") end
      callback(payload)
    end))
end

return M
