-- A floating pane for looking around a workspace: find a file by name or
-- search the text of every file, with a preview of the result under the cursor.
local M = {}
local git = require("avi.git")
local remote = require("avi.remote")

local limit = 500
local titles = { files = "Find a file", text = "Find text" }
local nouns = { files = { "file", "files" }, text = { "match", "matches" } }
local namespace = vim.api.nvim_create_namespace("avi-explore")

local function find_files(state, query, done)
  if not state.files and remote.split(state.dir) then
    done({}, 0, "Loading…")
    if state.loading then return end
    state.loading = true
    return remote.background(function()
      local ok, files = pcall(git.files, state.dir)
      state.loading = nil
      if ok then state.files = files end
      vim.schedule(function()
        if ok and not state.closed then state.update() elseif not ok then done({}, 0, "The files could not be listed") end
      end)
      if not ok then error(files, 0) end
    end)
  end
  state.files = state.files or git.files(state.dir)
  local found = query == "" and state.files or vim.fn.matchfuzzy(state.files, query)
  local results = {}
  for index = 1, math.min(#found, limit) do results[index] = { path = found[index], label = found[index] } end
  done(results, #found)
end

-- Literal text, ignoring case unless the query has a capital letter.
local function find_text(state, query, done)
  if #query < 2 then return done({}, 0, "Type at least two characters") end
  local machine, directory = remote.split(state.dir)
  local argv = { "git", "-C", directory, "-c", "core.hooksPath=/dev/null", "grep", "-n", "-I", "-z", "--untracked", "--no-color", "-F" }
  if query == query:lower() then argv[#argv + 1] = "-i" end
  vim.list_extend(argv, { "-e", query })
  local job
  local function finish(result)
    if state.job ~= job then return end
    state.job = nil
    local results, total = {}, 0
    for row in (result.stdout or ""):gmatch("[^\n]+") do
      local path, line, text = row:match("^(.-)%z(%d+)%z(.*)$")
      if path then
        total = total + 1
        if total <= limit then
          local where = path .. ":" .. line
          results[total] = {
            path = path, line = tonumber(line), where = #where,
            label = where .. "  " .. vim.trim(text):sub(1, 200),
          }
        end
      end
    end
    done(results, total)
  end
  if machine then
    job = { kill = function() end } -- its answer is ignored
    remote.exec(machine, argv, finish)
  else
    job = vim.system(argv, { text = true }, vim.schedule_wrap(finish))
  end
  state.job = job
end

-- options: dir, name, mode ("files" or "text"), on_open(path, line).
function M.open(options)
  local state = { dir = options.dir, mode = options.mode or "files", results = {} }
  local origin = vim.api.nvim_get_current_win()
  local width = math.max(20, math.min(vim.o.columns - 6, 160))
  local height = math.max(3, math.min(vim.o.lines - 10, 36))
  local row = math.max(0, math.floor((vim.o.lines - height - 5) / 2))
  local col = math.max(0, math.floor((vim.o.columns - width - 2) / 2))
  local with_preview = width >= 80
  local list_width = with_preview and math.floor(width * 0.4) or width

  local function float(enter, config)
    local buffer = vim.api.nvim_create_buf(false, true)
    vim.bo[buffer].bufhidden = "wipe"
    local window = vim.api.nvim_open_win(buffer, enter, vim.tbl_extend("force", {
      relative = "editor", style = "minimal", border = "rounded",
    }, config))
    vim.wo[window].wrap = false
    return buffer, window
  end
  local list, list_window = float(false, {
    row = row + 3, col = col, width = list_width, height = height, title = "",
    footer = " Enter open · Tab files/text · Ctrl-D/U scroll preview ",
  })
  vim.wo[list_window].cursorline = true
  local preview, preview_window
  if with_preview then
    preview, preview_window = float(false, {
      row = row + 3, col = col + list_width + 2, width = width - list_width - 2, height = height, title = "",
    })
    vim.wo[preview_window].number = true
  end
  local prompt, prompt_window = float(true, { row = row, col = col, width = width, height = 1, title = "" })

  local function current()
    return state.results[vim.api.nvim_win_get_cursor(list_window)[1]]
  end

  local function fill_preview(lines, syntax)
    vim.bo[preview].modifiable = true
    vim.api.nvim_buf_set_lines(preview, 0, -1, false, lines)
    vim.bo[preview].modifiable = false
    pcall(function() vim.bo[preview].syntax = syntax end)
  end

  local function preview_text(path, text)
    if not text then return fill_preview({ "  Nothing to show" }, "") end
    if text:find("\0", 1, true) then return fill_preview({ "  Binary file" }, "") end
    fill_preview(vim.split(text, "\n", { plain = true }), vim.filetype.match({ filename = path }) or "")
  end

  local function show_preview()
    if not with_preview then return end
    local item = current()
    if state.previewed ~= (item and item.path) then
      state.previewed = item and item.path
      local path = item and state.dir .. "/" .. item.path
      if not item then
        fill_preview({}, "")
      elseif remote.split(path) then
        fill_preview({}, "")
        local text, arrived
        local function here() return not state.closed and state.previewed == item.path end
        vim.defer_fn(function() if here() and not arrived then fill_preview({ "  Loading…" }, "") end end, 100)
        remote.background(function()
          text = remote.read(path, 512 * 1024)
          arrived = true
          vim.schedule(function()
            if not here() then return end
            preview_text(path, text)
            show_preview() -- go to the line
          end)
        end)
      else
        local file = io.open(path, "rb")
        preview_text(path, file and file:read(512 * 1024))
        if file then file:close() end
      end
      vim.api.nvim_win_set_config(preview_window, { title = item and (" " .. item.path .. " ") or "" })
    end
    local line = math.min(item and item.line or 1, vim.api.nvim_buf_line_count(preview))
    vim.wo[preview_window].cursorline = item ~= nil and item.line ~= nil
    vim.api.nvim_win_set_cursor(preview_window, { line, 0 })
    vim.api.nvim_win_call(preview_window, function() vim.cmd("normal! zz") end)
  end

  local function update()
    if state.job then
      state.job:kill("sigterm")
      state.job = nil
    end
    local mode = state.mode
    vim.api.nvim_win_set_config(prompt_window, {
      title = " " .. titles[mode] .. (options.name and (" in " .. options.name) or "") .. " ",
    })
    local query = vim.api.nvim_buf_get_lines(prompt, 0, 1, false)[1]
    local find = mode == "files" and find_files or find_text
    find(state, query, function(results, total, hint)
      if state.closed or state.mode ~= mode then return end
      state.results = results
      local lines = {}
      for index, item in ipairs(results) do lines[index] = "  " .. item.label end
      vim.bo[list].modifiable = true
      vim.api.nvim_buf_set_lines(list, 0, -1, false, #lines > 0 and lines or { "  " .. (hint or "No matches") })
      vim.bo[list].modifiable = false
      for index, item in ipairs(results) do
        if item.where then vim.api.nvim_buf_add_highlight(list, namespace, "AviTool", index - 1, 2, 2 + item.where) end
      end
      vim.api.nvim_win_set_cursor(list_window, { 1, 0 })
      vim.api.nvim_win_set_config(list_window, {
        title = hint and "" or (" %d%s %s "):format(total, total > limit and (", first " .. limit) or "",
          nouns[mode][total == 1 and 1 or 2]),
      })
      show_preview()
    end)
  end

  state.update = update

  local function finish(item)
    if state.closed then return end
    state.closed = true
    if state.job then state.job:kill("sigterm") end
    vim.cmd.stopinsert()
    for _, window in ipairs({ prompt_window, list_window, preview_window }) do
      if vim.api.nvim_win_is_valid(window) then vim.api.nvim_win_close(window, true) end
    end
    if vim.api.nvim_win_is_valid(origin) then vim.api.nvim_set_current_win(origin) end
    if item then vim.schedule(function() options.on_open(state.dir .. "/" .. item.path, item.line) end) end
  end
  local function cancel() finish() end
  local function move(delta)
    local line = vim.api.nvim_win_get_cursor(list_window)[1] + delta
    vim.api.nvim_win_set_cursor(list_window, { math.max(1, math.min(line, vim.api.nvim_buf_line_count(list))), 0 })
    show_preview()
  end
  local function scroll(key)
    if not with_preview then return end
    key = vim.api.nvim_replace_termcodes(key, true, false, true)
    vim.api.nvim_win_call(preview_window, function() vim.cmd("normal! " .. key) end)
  end

  local function map(key, action)
    vim.keymap.set({ "i", "n" }, key, action, { buffer = prompt, nowait = true })
  end
  map("<CR>", function()
    local item = current()
    if item then finish(item) end
  end)
  map("<Esc>", cancel)
  map("<C-c>", cancel)
  map("<Tab>", function()
    state.mode = state.mode == "files" and "text" or "files"
    update()
  end)
  map("<C-n>", function() move(1) end)
  map("<C-p>", function() move(-1) end)
  map("<Down>", function() move(1) end)
  map("<Up>", function() move(-1) end)
  map("<C-d>", function() scroll("<C-d>") end)
  map("<C-u>", function() scroll("<C-u>") end)
  vim.api.nvim_create_autocmd({ "TextChangedI", "TextChanged" }, { buffer = prompt, callback = update })
  vim.api.nvim_create_autocmd("WinLeave", { buffer = prompt, once = true, callback = function() vim.schedule(cancel) end })
  update()
  vim.cmd.startinsert()
  return { prompt = prompt, list = list, preview = preview, close = cancel }
end

return M
