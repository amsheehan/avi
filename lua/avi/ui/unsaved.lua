-- The files that IDEs have not saved, shown before avi stops those IDEs. Like the
-- changes view: the files on the left, and on the right what saving the selected
-- one would change on disk. The caller decides what saving and discarding do.
local changes = require("avi.ui.changes")
local sidebyside = require("avi.ui.sidebyside")
local unified = require("avi.ui.unified")
local util = require("avi.util")
local M = {}

local namespace = vim.api.nvim_create_namespace("avi-unsaved")
local group = vim.api.nvim_create_augroup("avi-unsaved", { clear = true })
-- The open pane, or nil: { options, origin, tree_buffer, diff_buffer, tree_window,
-- diff_window, note, entries (every file, in tree order), index (the selected
-- one), rows (tree line -> index) }
local view

-- A file's text as a buffer that holds `lines` would have read it. How lines end
-- is not an edit.
local function on_disk(path, lines)
  local stat = path ~= "" and vim.uv.fs_stat(path)
  if not stat or stat.type ~= "file" then return "" end -- untitled, new, or a plugin's address
  local text = util.read_file(path) or ""
  local dos = not text:find("[^\r]\n") and not text:find("^\n") and not (lines[1] or ""):find("\r$")
  if dos then text = text:gsub("\r\n", "\n") end
  return (text == "" or vim.endswith(text, "\n")) and text or text .. "\n"
end

-- The diff that saving a file (see ide.unsaved) would make, as Git would print it.
function M.diff(file)
  local text = ""
  if #file.lines > 1 or file.lines[1] ~= "" then -- Neovim writes an empty buffer as an empty file
    -- In a buffer's lines a newline stands for a NUL.
    text = table.concat(vim.tbl_map(function(line) return (line:gsub("\n", "\0")) end, file.lines), "\n") .. "\n"
  end
  local diff = vim.text.diff(on_disk(file.path, file.lines), text, { ctxlen = 3 })
  return vim.list_extend({ "diff --git a/" .. file.name .. " b/" .. file.name },
    vim.split(diff, "\n", { trimempty = true }))
end

-- What does not fit is cut from its start, and that is the key to save. A terminal of
-- 80 columns has room for it without the spaces.
local function footer(width)
  local keys = " s save all · x " .. (view.options.quitting and "quit" or "go on") .. " without saving · q cancel "
  return vim.fn.strdisplaywidth(keys) <= width and keys or vim.trim(keys)
end

local function is_open()
  return view and vim.api.nvim_win_is_valid(view.tree_window) and vim.api.nvim_win_is_valid(view.diff_window)
end

-- The end of a path says most, so what does not fit is cut from its start.
local function clip(path, width)
  if vim.fn.strdisplaywidth(path) <= width then return path end
  while path ~= "" and vim.fn.strdisplaywidth(path) > width - 1 do path = vim.fn.strcharpart(path, 1) end
  return "…" .. path
end

local function set_lines(buffer, lines)
  vim.bo[buffer].modifiable = true
  vim.api.nvim_buf_set_lines(buffer, 0, -1, false, lines)
  vim.bo[buffer].modifiable = false
end

local function draw_tree()
  local width = vim.api.nvim_win_get_width(view.tree_window)
  local lines, marks = {}, {}
  local function add(text, name)
    lines[#lines + 1] = text:gsub("%c", " ")
    if name then marks[#marks + 1] = { #lines - 1, 0, #lines[#lines], name } end
  end
  if view.note then
    add(" " .. view.note, "AviWarn")
    add("")
  end
  view.rows = {}
  local above
  for index, entry in ipairs(view.entries) do
    if entry.group ~= above then add(" " .. clip(entry.group.name, width - 2), "AviDim") end
    above = entry.group
    if entry.diff then
      local added, deleted = "+" .. entry.parsed.added, "−" .. entry.parsed.deleted
      local stats = added .. " " .. deleted
      local room = width - vim.fn.strdisplaywidth(stats) - 5
      local name = clip(entry.name, math.max(4, room))
      local start = "   " .. name .. string.rep(" ", math.max(1, room - vim.fn.strdisplaywidth(name) + 1))
      add(start .. stats)
      marks[#marks + 1] = { #lines - 1, #start, #start + #added, "AviAdd" }
      marks[#marks + 1] = { #lines - 1, #start + #added + 1, #start + #stats, "AviDel" }
    else
      add("   " .. entry.name, "AviWarn")
    end
    view.rows[#lines] = index
  end
  set_lines(view.tree_buffer, lines)
  vim.api.nvim_buf_clear_namespace(view.tree_buffer, namespace, 0, -1)
  for _, mark in ipairs(marks) do
    vim.api.nvim_buf_set_extmark(view.tree_buffer, namespace, mark[1], mark[2], { end_col = mark[3], hl_group = mark[4] })
  end
end

local function select_file(index)
  view.index = index
  for row, one in pairs(view.rows) do
    if one == index then vim.api.nvim_win_set_cursor(view.tree_window, { row, 0 }) end
  end
  local entry, buffer, window = view.entries[index], view.diff_buffer, view.diff_window
  unified.clear(buffer, window)
  vim.wo[window].linebreak = not entry.diff
  if entry.diff then
    local lines, rows = unified.lines({ entry.parsed }, entry)
    set_lines(buffer, lines)
    unified.decorate(buffer, window, rows, entry.path ~= "" and entry.path or nil)
  else
    vim.bo[buffer].syntax = ""
    vim.wo[window].wrap = true
    set_lines(buffer, { entry.note })
  end
  local title = { { " " .. entry.name:gsub("%c", " ") .. " ", "AviTitle" } }
  if entry.diff then
    vim.list_extend(title, { { " +" .. entry.parsed.added, "AviAdd" }, { " −" .. entry.parsed.deleted .. " ", "AviDel" } })
  end
  vim.api.nvim_win_set_config(window, { title = title })
  vim.api.nvim_win_call(window, function() vim.fn.winrestview({ lnum = 1, col = 0, topline = 1, leftcol = 0 }) end)
end

-- Show other groups, with a line of explanation above them.
function M.set(groups, note)
  if not is_open() then return end
  local selected = view.entries and view.entries[view.index]
  view.note, view.entries, view.index = note, {}, 1
  for _, one in ipairs(groups) do
    for _, file in ipairs(one.files or { { name = "not answering" } }) do
      local entry = { group = one, name = file.name, path = file.path }
      if one.files then
        entry.diff = M.diff(file)
        entry.parsed = sidebyside.parse(entry.diff)[1]
      else
        entry.note = view.options.quitting and "Files may be unsaved in this IDE. It is left running."
          or "This IDE is not answering, so its unsaved edits cannot be shown."
            .. " Going on without saving removes its directory."
      end
      view.entries[#view.entries + 1] = entry
      if selected and selected.group.name == one.name and selected.name == file.name then view.index = #view.entries end
    end
  end
  draw_tree()
  select_file(view.index)
end

function M.close()
  if not view then return end
  local closing = view
  view = nil
  vim.api.nvim_clear_autocmds({ group = group })
  local current = vim.api.nvim_get_current_win()
  local inside = current == closing.tree_window or current == closing.diff_window
  unified.forget(closing.diff_buffer)
  for _, window in ipairs({ closing.tree_window, closing.diff_window }) do
    if vim.api.nvim_win_is_valid(window) then vim.api.nvim_win_close(window, true) end
  end
  if inside and vim.api.nvim_win_is_valid(closing.origin) then vim.api.nvim_set_current_win(closing.origin) end
end

local function map_keys()
  local function map_in(buffer, key, action, description)
    vim.keymap.set("n", key, action, { buffer = buffer, nowait = true, desc = description })
  end
  local function focus(name) return function() vim.api.nvim_set_current_win(view[name]) end end
  for key, direction in pairs({ j = 1, k = -1, ["<Down>"] = 1, ["<Up>"] = -1 }) do
    map_in(view.tree_buffer, key, function()
      select_file(math.max(1, math.min(view.index + direction * vim.v.count1, #view.entries)))
    end)
  end
  map_in(view.tree_buffer, "<Tab>", focus("diff_window"), "Go to the diff")
  map_in(view.diff_buffer, "<Tab>", focus("tree_window"), "Go to the files")
  for _, key in ipairs({ "<C-d>", "<C-u>" }) do -- the diff has these anyway
    local scroll = "normal! " .. vim.api.nvim_replace_termcodes(key, true, false, true)
    map_in(view.tree_buffer, key, function()
      vim.api.nvim_win_call(view.diff_window, function() vim.cmd(scroll) end)
    end, "Scroll the diff")
  end
  for _, buffer in ipairs({ view.tree_buffer, view.diff_buffer }) do
    map_in(buffer, "s", function() view.options.on_save() end, "Save all")
    map_in(buffer, "x", function() view.options.on_discard() end, "Do not save")
    map_in(buffer, "q", M.close, "Cancel")
    map_in(buffer, "<Esc>", M.close, "Cancel")
  end
end

-- options: title, quitting (whether avi quits next), groups = { { name, files (see
-- ide.unsaved), or nil for an IDE that does not answer } }, on_save(), on_discard().
-- Closing the pane calls neither.
function M.open(options)
  M.close()
  view = { options = options, origin = vim.api.nvim_get_current_win() }
  vim.cmd.stopinsert()
  for _, name in ipairs({ "tree_buffer", "diff_buffer" }) do
    view[name] = vim.api.nvim_create_buf(false, true)
    vim.bo[view[name]].bufhidden = "wipe"
  end
  vim.bo[view.diff_buffer].tabstop = 4
  local tree, diff = changes.layout()
  local style = { style = "minimal", border = "rounded", zindex = 40 }
  view.tree_window = vim.api.nvim_open_win(view.tree_buffer, true, vim.tbl_extend("force", tree, style, {
    title = " " .. options.title .. " ", footer = " Tab diff ",
  }))
  view.diff_window = vim.api.nvim_open_win(view.diff_buffer, false, vim.tbl_extend("force", diff, style, {
    title = " Diff ", footer = footer(diff.width),
  }))
  vim.wo[view.tree_window].cursorline = true
  vim.wo[view.tree_window].wrap = false
  map_keys()
  M.set(options.groups)
  -- However the cursor got to a file (mouse, search, G), show it.
  vim.api.nvim_create_autocmd("CursorMoved", { group = group, buffer = view.tree_buffer, callback = function()
    local index = is_open() and view.rows[vim.api.nvim_win_get_cursor(view.tree_window)[1]]
    if index and index ~= view.index then select_file(index) end
  end })
  vim.api.nvim_create_autocmd("WinEnter", { group = group, callback = vim.schedule_wrap(function()
    -- Going to another pane of avi puts the float away; a picker does not.
    if vim.api.nvim_win_get_config(0).relative == "" then M.close() end
  end) })
  vim.api.nvim_create_autocmd("WinClosed", {
    group = group, pattern = { tostring(view.tree_window), tostring(view.diff_window) },
    callback = vim.schedule_wrap(function() if not is_open() then M.close() end end),
  })
  vim.api.nvim_create_autocmd("VimResized", { group = group, callback = function()
    local left, right = changes.layout()
    vim.api.nvim_win_set_config(view.tree_window, left)
    vim.api.nvim_win_set_config(view.diff_window, vim.tbl_extend("force", right, { footer = footer(right.width) }))
    draw_tree()
    select_file(view.index)
  end })
end

return M
