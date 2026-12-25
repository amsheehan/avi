-- A small floating list. Short lists are plain menus (j/k, Enter, hotkeys);
-- long ones get a fuzzy filter line.
local M = {}

local function close(windows)
  for _, window in ipairs(windows) do
    if vim.api.nvim_win_is_valid(window) then vim.api.nvim_win_close(window, true) end
  end
end

-- options: title, items, format(item) -> string, on_choice(item),
-- filter (default: more than 12 items), keys = { [key] = function(item) end },
-- on_cancel(), footer.
function M.open(options)
  local items = options.items
  local format = options.format or tostring
  local labels = vim.tbl_map(format, items)
  local filter = options.filter
  if filter == nil then filter = #items > 12 end
  local visible = {}
  local width = math.max(30, vim.fn.strdisplaywidth(options.title or "") + 6,
    vim.fn.strdisplaywidth(options.footer or "") + 6)
  for _, label in ipairs(labels) do width = math.max(width, vim.fn.strdisplaywidth(label) + 4) end
  width = math.max(1, math.min(width, 90, vim.o.columns - 4))
  local height = math.max(1, math.min(#items, 16, vim.o.lines - 8))
  local row = math.max(0, math.floor((vim.o.lines - height) / 3))
  local col = math.max(0, math.floor((vim.o.columns - width) / 2))

  -- Closing the floats must put focus back here, not on whichever window
  -- Neovim falls back to, or the chosen action runs against the wrong pane.
  local origin = vim.api.nvim_get_current_win()
  if not filter then vim.cmd.stopinsert() end
  local list = vim.api.nvim_create_buf(false, true)
  vim.bo[list].bufhidden = "wipe"
  local list_window = vim.api.nvim_open_win(list, true, {
    relative = "editor", row = row + (filter and 3 or 0), col = col, width = width, height = height,
    style = "minimal", border = "rounded", title = filter and "" or (" " .. (options.title or "") .. " "),
    footer = options.footer and (" " .. options.footer .. " ") or nil,
  })
  vim.wo[list_window].cursorline = true
  vim.wo[list_window].wrap = false
  local windows = { list_window }

  local function draw(query)
    visible = {}
    if query and query ~= "" then
      local entries = {}
      for index, label in ipairs(labels) do entries[index] = { index = index, label = label } end
      for _, entry in ipairs(vim.fn.matchfuzzy(entries, query, { key = "label" })) do
        visible[#visible + 1] = entry.index
      end
    else
      for index = 1, #items do visible[index] = index end
    end
    local lines = {}
    for _, index in ipairs(visible) do lines[#lines + 1] = "  " .. labels[index] end
    vim.bo[list].modifiable = true
    vim.api.nvim_buf_set_lines(list, 0, -1, false, #lines > 0 and lines or { "  No matches" })
    vim.bo[list].modifiable = false
    vim.api.nvim_win_set_cursor(list_window, { 1, 0 })
  end

  local function current()
    local index = visible[vim.api.nvim_win_get_cursor(list_window)[1]]
    return index and items[index]
  end

  local done = false
  local function finish(handler, item)
    if done then return end
    done = true
    vim.cmd.stopinsert()
    close(windows)
    if vim.api.nvim_win_is_valid(origin) then vim.api.nvim_set_current_win(origin) end
    if handler and item ~= nil then
      vim.schedule(function() handler(item) end)
    elseif not handler and options.on_cancel then
      vim.schedule(options.on_cancel)
    end
  end
  local function choose() local item = current() if item ~= nil then finish(options.on_choice, item) end end
  local function cancel() finish(nil) end
  local function move(delta)
    local line = vim.api.nvim_win_get_cursor(list_window)[1] + delta
    line = math.max(1, math.min(line, vim.api.nvim_buf_line_count(list)))
    vim.api.nvim_win_set_cursor(list_window, { line, 0 })
  end

  draw()
  if filter then
    local prompt = vim.api.nvim_create_buf(false, true)
    vim.bo[prompt].bufhidden = "wipe"
    local prompt_window = vim.api.nvim_open_win(prompt, true, {
      relative = "editor", row = row, col = col, width = width, height = 1,
      style = "minimal", border = "rounded", title = " " .. (options.title or "") .. " ",
    })
    windows[#windows + 1] = prompt_window
    vim.api.nvim_create_autocmd({ "TextChangedI", "TextChanged" }, {
      buffer = prompt,
      callback = function() draw(vim.api.nvim_buf_get_lines(prompt, 0, 1, false)[1]) end,
    })
    local function map(modes, key, action)
      vim.keymap.set(modes, key, action, { buffer = prompt, nowait = true })
    end
    map({ "i", "n" }, "<CR>", choose)
    map({ "i", "n" }, "<C-c>", cancel)
    map("n", "<Esc>", cancel)
    map("n", "q", cancel)
    map("i", "<Esc>", cancel)
    map({ "i", "n" }, "<C-n>", function() move(1) end)
    map({ "i", "n" }, "<C-p>", function() move(-1) end)
    map({ "i", "n" }, "<Down>", function() move(1) end)
    map({ "i", "n" }, "<Up>", function() move(-1) end)
    map("n", "j", function() move(1) end)
    map("n", "k", function() move(-1) end)
    vim.api.nvim_create_autocmd("WinLeave", { buffer = prompt, once = true, callback = function() vim.schedule(cancel) end })
    vim.cmd.startinsert()
  else
    local function map(key, action)
      vim.keymap.set("n", key, action, { buffer = list, nowait = true })
    end
    map("<CR>", choose)
    map("<Esc>", cancel)
    map("q", cancel)
    for index = 1, math.min(9, #items) do
      map(tostring(index), function()
        if options.keys and options.keys[tostring(index)] then return end
        finish(options.on_choice, items[index])
      end)
    end
    vim.api.nvim_create_autocmd("WinLeave", { buffer = list, once = true, callback = function() vim.schedule(cancel) end })
  end
  for key, action in pairs(options.keys or {}) do
    vim.keymap.set("n", key, function()
      local item = current()
      if item ~= nil then finish(action, item) end
    end, { buffer = list, nowait = true })
  end
  return { close = cancel, choose = choose, move = move, buffer = list, window = list_window }
end

-- One line of text from the user, in a float.
function M.input(options, callback)
  vim.ui.input({ prompt = options.prompt, default = options.default, completion = options.completion }, function(value)
    vim.schedule(function()
      vim.cmd.redraw({ bang = true })
      if value ~= nil then callback(value) end
    end)
  end)
end

function M.confirm(question, on_yes)
  M.open({
    title = question, items = { "Yes", "No" }, filter = false,
    keys = { y = function() on_yes() end, n = function() end },
    on_choice = function(choice) if choice == "Yes" then on_yes() end end,
  })
end

return M
