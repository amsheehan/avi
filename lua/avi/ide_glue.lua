-- avi's part inside an IDE: the user's own Neovim, which loads this file with
-- --cmd before its configuration. avi is not on its runtimepath, so nothing
-- here may require avi's modules. avi calls these functions over the IDE's
-- socket (see ide.lua); each takes one JSON string and returns a string.
AviIde = {}

local function decode(json)
  return vim.json.decode(json, { luanil = { object = true, array = true } })
end

-- What avi said when it last showed this IDE.
AviIde.state = decode(vim.g.avi_ide)

function AviIde.unsaved()
  local files = {}
  for _, buffer in ipairs(vim.api.nvim_list_bufs()) do
    -- Other buffer types are plugins' windows, prompts and terminals.
    if vim.bo[buffer].modified and vim.bo[buffer].buftype == "" then
      local path = vim.api.nvim_buf_get_name(buffer)
      files[#files + 1] = {
        path = path,
        name = path == "" and "[No Name]" or vim.fn.fnamemodify(path, ":."),
        lines = vim.api.nvim_buf_get_lines(buffer, 0, -1, false),
      }
    end
  end
  -- An empty table would encode as an object.
  return #files == 0 and "[]" or vim.json.encode(files)
end

function AviIde.save()
  vim.cmd("silent! wall")
  -- silent! also hides why a file could not be written.
  return AviIde.unsaved() == "[]" and "ok" or "unsaved"
end

function AviIde.stop()
  -- Later, so this reply gets out first.
  vim.schedule(function() vim.cmd("qa!") end)
  return "ok"
end
