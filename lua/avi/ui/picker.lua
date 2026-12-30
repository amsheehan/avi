-- A small floating list. Short lists are plain menus (j/k, Enter, hotkeys);
-- long ones get a fuzzy filter line.
local M = {}

local namespace = vim.api.nvim_create_namespace("avi-picker")

function M.max_width() return math.min(90, vim.o.columns - 4) end

local function close(windows)
  for _, window in ipairs(windows) do
    if vim.api.nvim_win_is_valid(window) then vim.api.nvim_win_close(window, true) end
  end
end

-- options: title, items, format(item) -> string, on_choice(item),
-- filter (default: more than 12 items), keys = { [key] = function(item) end },
-- on_cancel(), footer.
-- With `stay` the list stays open whatever is chosen or pressed, and has no
-- filter: `update` changes it and `close` closes it. Its keys also work where
-- there is no item. Such a list can have rows that are only text, which the
-- cursor passes over: is_text(item). id(item) tells what the cursor is to stay
-- on, and format(item) may add highlights: { { start, end, group }, ... }.
function M.open(options)
  local items = options.items
  local is_text = options.is_text or function() return false end
  local labels, marks
  local function read_items()
    labels, marks = {}, {}
    for index, item in ipairs(items) do labels[index], marks[index] = (options.format or tostring)(item) end
  end
  read_items()
  local filter = options.filter
  if filter == nil then filter = not options.stay and #items > 12 end
  local visible = {}
  local function layout()
    local width = math.max(30, vim.fn.strdisplaywidth(options.title or "") + 6,
      vim.fn.strdisplaywidth(options.footer or "") + 6)
    for _, label in ipairs(labels) do width = math.max(width, vim.fn.strdisplaywidth(label) + 4) end
    width = math.max(1, math.min(width, M.max_width()))
    local height = math.max(1, math.min(#items, 16, vim.o.lines - 8))
    return width, height, math.max(0, math.floor((vim.o.lines - height) / 3)),
      math.max(0, math.floor((vim.o.columns - width) / 2))
  end
  local width, height, row, col = layout()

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
  if options.stay then vim.wo[list_window].scrolloff = 1 end -- so that a heading above the cursor is seen
  vim.w[list_window].avi_picker = true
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
    for _, index in ipairs(visible) do lines[#lines + 1] = (is_text(items[index]) and " " or "  ") .. labels[index] end
    vim.bo[list].modifiable = true
    vim.api.nvim_buf_set_lines(list, 0, -1, false, #lines > 0 and lines or { "  No matches" })
    vim.bo[list].modifiable = false
    vim.api.nvim_buf_clear_namespace(list, namespace, 0, -1)
    for line, index in ipairs(visible) do
      local indent = #lines[line] - #labels[index]
      for _, mark in ipairs(marks[index] or {}) do
        vim.api.nvim_buf_set_extmark(list, namespace, line - 1, indent + mark[1], { end_col = indent + mark[2], hl_group = mark[3] })
      end
    end
  end

  -- The first row from `line` on that is not only text, looking down (1) or up
  -- (-1), and else the other way.
  local function landing(line, direction)
    for _, step in ipairs({ direction, -direction }) do
      local candidate = line
      while visible[candidate] do
        if not is_text(items[visible[candidate]]) then return candidate end
        candidate = candidate + step
      end
    end
    return line
  end

  local function current()
    local index = visible[vim.api.nvim_win_get_cursor(list_window)[1]]
    if index and not is_text(items[index]) then return items[index] end
  end

  local done = false
  local function finish(handler, item, left)
    if done then return end
    done = true
    if not left then vim.cmd.stopinsert() end
    close(windows)
    if not left and vim.api.nvim_win_is_valid(origin) then vim.api.nvim_set_current_win(origin) end
    if handler and item ~= nil then
      vim.schedule(function() handler(item) end)
    elseif not handler and not left and options.on_cancel then
      vim.schedule(options.on_cancel)
    end
  end
  local function act(handler, item)
    if options.stay then handler(item) else finish(handler, item) end
  end
  local function choose() local item = current() if item ~= nil then act(options.on_choice, item) end end
  local function cancel() finish(nil) end
  local function leave() vim.schedule(function() finish(nil, nil, true) end) end
  local function move(delta)
    local line = vim.api.nvim_win_get_cursor(list_window)[1] + delta
    line = math.max(1, math.min(line, vim.api.nvim_buf_line_count(list)))
    vim.api.nvim_win_set_cursor(list_window, { landing(line, delta), 0 })
  end
  -- Show other items, with the cursor on the one it was on.
  local function update(new, title)
    local before, view = current(), vim.api.nvim_win_call(list_window, vim.fn.winsaveview)
    items, options.title = new, title
    read_items()
    draw()
    view.lnum = landing(math.min(view.lnum, math.max(1, #items)), 1)
    for index, item in ipairs(items) do
      if before and not is_text(item) and options.id(item) == options.id(before) then view.lnum = index end
    end
    local width, height, row, col = layout()
    vim.api.nvim_win_set_config(list_window, {
      relative = "editor", row = row, col = col, width = width, height = height, title = " " .. title .. " ",
    })
    vim.api.nvim_win_call(list_window, function() vim.fn.winrestview(view) end)
  end

  draw()
  vim.api.nvim_win_set_cursor(list_window, { landing(1, 1), 0 })
  if filter then
    local prompt = vim.api.nvim_create_buf(false, true)
    vim.bo[prompt].bufhidden = "wipe"
    local prompt_window = vim.api.nvim_open_win(prompt, true, {
      relative = "editor", row = row, col = col, width = width, height = 1,
      style = "minimal", border = "rounded", title = " " .. (options.title or "") .. " ",
    })
    vim.w[prompt_window].avi_picker = true
    windows[#windows + 1] = prompt_window
    vim.api.nvim_create_autocmd({ "TextChangedI", "TextChanged" }, {
      buffer = prompt,
      callback = function()
        draw(vim.api.nvim_buf_get_lines(prompt, 0, 1, false)[1])
        vim.api.nvim_win_set_cursor(list_window, { 1, 0 })
      end,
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
    vim.api.nvim_create_autocmd("WinLeave", { buffer = prompt, once = true, callback = leave })
    vim.cmd.startinsert()
  else
    local function map(key, action)
      vim.keymap.set("n", key, action, { buffer = list, nowait = true })
    end
    map("<CR>", choose)
    map("<Esc>", cancel)
    map("q", cancel)
    if options.stay then
      for key, delta in pairs({ j = 1, k = -1, ["<Down>"] = 1, ["<Up>"] = -1 }) do
        map(key, function() for _ = 1, vim.v.count1 do move(delta) end end)
      end
      -- For the other ways to move.
      vim.api.nvim_create_autocmd("CursorMoved", { buffer = list, callback = function()
        local line = vim.api.nvim_win_get_cursor(list_window)[1]
        local target = landing(line, 1)
        if target ~= line then vim.api.nvim_win_set_cursor(list_window, { target, 0 }) end
      end })
      vim.api.nvim_create_autocmd("WinLeave", { buffer = list, callback = vim.schedule_wrap(function()
        if done or vim.w.avi_picker then return end -- a question on top of it leaves it open
        done = true
        close(windows) -- and leave the focus where the user went
      end) })
    else
      for index = 1, math.min(9, #items) do
        map(tostring(index), function()
          if options.keys and options.keys[tostring(index)] then return end
          finish(options.on_choice, items[index])
        end)
      end
      vim.api.nvim_create_autocmd("WinLeave", { buffer = list, once = true, callback = leave })
    end
  end
  for key, action in pairs(options.keys or {}) do
    vim.keymap.set("n", key, function()
      local item = current()
      if item ~= nil or options.stay then act(action, item) end
    end, { buffer = list, nowait = true })
  end
  return { close = cancel, choose = choose, move = move, update = update, buffer = list, window = list_window }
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

-- options: default = "No" puts the cursor on "No", for a question that can
-- appear while the user is typing.
function M.confirm(question, on_yes, options)
  local box = M.open({
    title = question, items = { "Yes", "No" }, filter = false,
    keys = { y = function() on_yes() end, n = function() end },
    on_choice = function(choice) if choice == "Yes" then on_yes() end end,
  })
  if options and options.default == "No" then box.move(1) end
end

return M
