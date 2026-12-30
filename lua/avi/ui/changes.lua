-- The changes view: what a workspace changed, in a float over everything else.
-- A tree of the changed files on the left, the selected file's diff on the
-- right, with commit, revert, push and pull request actions.
local client = require("avi.client")
local git = require("avi.git")
local picker = require("avi.ui.picker")
local remote = require("avi.remote")
local sidebyside = require("avi.ui.sidebyside")
local unified = require("avi.ui.unified")
local M = {}

local namespace = vim.api.nvim_create_namespace("avi-changes")
local group = vim.api.nvim_create_augroup("avi-changes", { clear = true })
-- workspace id -> { tree_buffer, diff_buffer, tree_window, diff_window, scope,
-- split, files (in tree order), index (the selected one), file_rows, rows }
local views = {}
local actions = {}

M.prompts = {
  create_pr = "Create a pull request for this session branch. Push any required commits, open the PR against "
    .. "the repository's normal merge target, and report the PR link.",
  merge_pr = "Merge the pull request for this session branch. Verify it is ready to merge, merge it using the "
    .. "repository's normal strategy, and report the result.",
  sync = "Bring this branch up to date with %s: fetch, merge the latest %s into this branch, resolve any "
    .. "conflicts, and make sure the project still builds and its tests pass.",
  commit = "Commit the current changes with a short, descriptive message. Do not push.",
}

function M.setup(options)
  actions = options
end

local function workspace_of(view)
  return client.state.workspaces[view.workspace]
end

local function is_open(view)
  return view.tree_window and vim.api.nvim_win_is_valid(view.tree_window) and vim.api.nvim_win_is_valid(view.diff_window)
end

-- Run something that asks Git. On a cloud machine that takes a while, so there
-- it runs beside everything else.
local function with_git(view, fn)
  if workspace_of(view).cloud then remote.background(fn) else fn() end
end

-- Rows of a file tree: { depth, name } for a directory, { depth, file } for a
-- file. Directories come first; one that only holds another shares its row.
local function tree_rows(files)
  local root = { dirs = {}, files = {} }
  for _, file in ipairs(files) do
    local node = root
    for name in file.path:gmatch("([^/]+)/") do
      node.dirs[name] = node.dirs[name] or { dirs = {}, files = {} }
      node = node.dirs[name]
    end
    table.insert(node.files, file)
  end
  local rows = {}
  local function walk(node, depth)
    local names = vim.tbl_keys(node.dirs)
    table.sort(names)
    for _, name in ipairs(names) do
      local child = node.dirs[name]
      while #child.files == 0 and vim.tbl_count(child.dirs) == 1 do
        local only = next(child.dirs)
        name, child = name .. "/" .. only, child.dirs[only]
      end
      rows[#rows + 1] = { depth = depth, name = name .. "/" }
      walk(child, depth + 1)
    end
    for _, file in ipairs(node.files) do rows[#rows + 1] = { depth = depth, file = file } end
  end
  walk(root, 0)
  return rows
end

-- What the header shows of a workspace, to tell when it is stale.
local function seen(workspace)
  return { workspace.git or false, workspace.pr or false, workspace.branch or false, workspace.pr_error or false }
end

-- What stands above the tree: { text, highlight group } per line.
local function header(workspace, view)
  local lines = {}
  local summary = workspace.git or {}
  lines[1] = { (workspace.branch or "(no branch)") .. (workspace.base and ("  →  " .. workspace.base) or ""), "AviTitle" }
  local sync = {}
  if summary.ahead then sync[1] = "↑" .. summary.ahead .. " ↓" .. (summary.behind or 0) end
  if summary.pushed and (summary.unpushed or 0) > 0 then sync[#sync + 1] = summary.unpushed .. " unpushed" end
  if not summary.pushed and view.has_remote then sync[#sync + 1] = "not pushed" end
  if #sync > 0 then lines[#lines + 1] = { table.concat(sync, "  ·  "), "AviDim" } end
  local pr = workspace.pr
  if pr then
    lines[#lines + 1] = { "PR #" .. tostring(pr.number) .. "  " .. pr.state .. (pr.checks and ("  ·  checks " .. pr.checks) or "")
      .. (pr.review and ("  ·  " .. pr.review:gsub("_", " ")) or ""), "AviAccent" }
  end
  if workspace.pr_error then
    lines[#lines + 1] = { workspace.pr_error, "AviWarn" }
    lines[#lines + 1] = { "run `gh auth login`", "AviWarn" }
  end
  lines[#lines + 1] = { view.scope == "branch" and ("all changes since " .. (workspace.base or "the base branch"))
    or "uncommitted changes", "AviDim" }
  local added, deleted = 0, 0
  for _, file in ipairs(view.files) do added, deleted = added + file.added, deleted + file.deleted end
  lines[#lines + 1] = { #view.files .. (#view.files == 1 and " file" or " files") .. "  +" .. added .. " −" .. deleted }
  return lines
end

local function clip(text, width)
  if vim.fn.strdisplaywidth(text) <= width then return text end
  while text ~= "" and vim.fn.strdisplaywidth(text) > width - 1 do
    text = vim.fn.strcharpart(text, 0, vim.fn.strchars(text) - 1)
  end
  return text .. "…"
end

local function set_lines(buffer, lines)
  vim.bo[buffer].modifiable = true
  vim.api.nvim_buf_set_lines(buffer, 0, -1, false, lines)
  vim.bo[buffer].modifiable = false
end

local function draw_tree(view, workspace, rows)
  local width = vim.api.nvim_win_get_width(view.tree_window)
  local lines, marks = {}, {}
  local function mark(first, last, name) marks[#marks + 1] = { #lines - 1, first, last, name } end
  for _, line in ipairs(header(workspace, view)) do
    lines[#lines + 1] = " " .. clip(line[1], width - 2)
    if line[2] then mark(0, #lines[#lines], line[2]) end
  end
  lines[#lines + 1] = ""
  view.file_rows = {}
  local index = 0
  for _, row in ipairs(rows) do
    local indent = string.rep("  ", row.depth) .. " "
    local file = row.file
    if file then
      index = index + 1
      local added, deleted = "+" .. file.added, "−" .. file.deleted
      local stats = file.binary and "binary" or (added .. " " .. deleted)
      local room = width - #indent - 2 - vim.fn.strdisplaywidth(stats) - 2
      local name = clip(vim.fs.basename(file.path), math.max(4, room))
      local start = indent .. file.status .. " " .. name
      start = start .. string.rep(" ", math.max(1, width - vim.fn.strdisplaywidth(start) - vim.fn.strdisplaywidth(stats) - 1))
      lines[#lines + 1] = start .. stats
      view.file_rows[index] = #lines
      mark(#indent, #indent + 1, file.status == "D" and "AviDel" or file.status == "A" and "AviAdd" or "AviTool")
      if file.binary then
        mark(#start, #start + #stats, "AviDim")
      else
        mark(#start, #start + #added, "AviAdd")
        mark(#start + #added + 1, #start + #stats, "AviDel")
      end
    else
      lines[#lines + 1] = indent .. clip(row.name, width - #indent - 1)
      mark(0, #lines[#lines], "AviDim")
    end
  end
  if #view.files == 0 then
    lines[#lines + 1] = " No changes."
    mark(0, #lines[#lines], "AviDim")
  end
  set_lines(view.tree_buffer, lines)
  vim.api.nvim_buf_clear_namespace(view.tree_buffer, namespace, 0, -1)
  for _, item in ipairs(marks) do
    vim.api.nvim_buf_set_extmark(view.tree_buffer, namespace, item[1], item[2], { end_col = item[3], hl_group = item[4] })
  end
end

-- Put a file's diff in the right pane, at its top unless it is the file
-- already there or the one that was there when the float was closed.
local function show_diff(view, file, diff)
  local window, buffer = view.diff_window, view.diff_buffer
  local kept = file and view.shown == file.path and vim.api.nvim_win_call(window, vim.fn.winsaveview)
  view.shown = file and file.path
  vim.api.nvim_buf_clear_namespace(buffer, namespace, 0, -1)
  unified.clear(buffer, window)
  local parsed = sidebyside.parse(diff)
  if view.split and parsed[1] and #parsed[1].hunks > 0 then
    local lines, marks, rows = sidebyside.render(diff, vim.api.nvim_win_get_width(window), true)
    set_lines(buffer, lines)
    vim.bo[buffer].syntax = ""
    vim.wo[window].wrap = false
    for _, item in ipairs(marks) do
      local last = item[3] == -1 and #lines[item[1] + 1] or item[3]
      vim.api.nvim_buf_set_extmark(buffer, namespace, item[1], item[2], { end_col = last, hl_group = item[4] })
    end
    view.rows = rows
  else
    local lines, rows = unified.lines(parsed, file)
    set_lines(buffer, lines)
    unified.decorate(buffer, window, rows, file and file.path)
    view.rows = rows
  end
  local title = { { file and (" " .. (file.from and (file.from .. " → ") or "") .. file.path .. " ") or " Diff ", "AviTitle" } }
  if file and not file.binary then
    vim.list_extend(title, { { " +" .. file.added, "AviAdd" }, { " −" .. file.deleted .. " ", "AviDel" } })
  end
  vim.api.nvim_win_set_config(window, { title = title })
  if view.position and view.position.path == view.shown then kept = view.position.view end
  view.position = nil
  vim.api.nvim_win_call(window, function() vim.fn.winrestview(kept or { lnum = 1, col = 0, topline = 1, leftcol = 0 }) end)
end

-- Say something in a pane instead of what belongs there.
local function show_note(view, pane, text)
  local buffer = view[pane .. "_buffer"]
  vim.api.nvim_buf_clear_namespace(buffer, namespace, 0, -1)
  if pane == "diff" then unified.clear(buffer, view.diff_window) end
  set_lines(buffer, { text and "  " .. text or "" })
end

local function draw_diff(view)
  local file = view.files[view.index]
  if not file then return show_diff(view, nil, {}) end
  local diffs, workspace = view.diffs, workspace_of(view)
  local function read()
    diffs[file.path] = vim.split(git.diff(workspace.dir, view.base_ref, file.path, file.from), "\n", { trimempty = true })
  end
  if not workspace.cloud and not diffs[file.path] then read() end
  if diffs[file.path] then return show_diff(view, file, diffs[file.path]) end
  local function wanted() return is_open(view) and view.diffs == diffs and view.files[view.index] == file end
  if view.shown ~= file.path then
    view.shown, view.rows = nil, {} -- what is on screen is another file's
    vim.defer_fn(function() if wanted() and not diffs[file.path] then show_note(view, "diff", "Loading…") end end, 100)
  end
  remote.background(function()
    local ok, why = pcall(read)
    vim.schedule(function()
      if not wanted() then return end
      if ok then show_diff(view, file, diffs[file.path]) else show_note(view, "diff", "The diff could not be read. r tries again.") end
    end)
    if not ok then error(why, 0) end
  end)
end

local function select_file(view, index)
  if not view.files[index] then return end
  view.index = index
  vim.api.nvim_win_set_cursor(view.tree_window, { view.file_rows[index], 0 })
  draw_diff(view)
end

local function draw(view, workspace, files)
  local selected = view.files[view.index]
  view.diffs = {}
  local rows = tree_rows(files)
  view.files = {}
  for _, row in ipairs(rows) do view.files[#view.files + 1] = row.file end
  view.index = math.max(1, math.min(view.index or 1, #view.files))
  for index, file in ipairs(view.files) do
    if selected and file.path == selected.path then view.index = index end
  end
  draw_tree(view, workspace, rows)
  if #view.files > 0 then select_file(view, view.index) else draw_diff(view) end
end

-- Read the changes again and redraw both panes, keeping the selected file.
function M.render(view)
  local workspace = workspace_of(view)
  if not workspace or not is_open(view) then return end
  view.base_ref = view.scope == "branch" and workspace.base_ref or nil
  view.seen = vim.deepcopy(seen(workspace))
  local function read()
    local files = git.changes(workspace.dir, view.base_ref)
    view.has_remote = not (workspace.git or {}).pushed and git.has_remote(workspace.dir)
    return files
  end
  if not workspace.cloud then return draw(view, workspace, read()) end
  if #view.files == 0 then
    show_note(view, "tree", "Loading…")
    show_note(view, "diff")
  end
  view.reading = (view.reading or 0) + 1
  local reading = view.reading
  remote.background(function()
    local ok, files = pcall(read)
    vim.schedule(function()
      if view.reading ~= reading or not is_open(view) or not workspace_of(view) then return end
      if ok then return draw(view, workspace_of(view), files) end
      if #view.files == 0 then show_note(view, "tree", "The changes could not be read. r tries again.") end
    end)
    if not ok then error(files, 0) end
  end)
end

-- The selected file and the line of its new version at a row of the diff.
function M.locate(view, row)
  local file = view.files[view.index]
  if not file then return nil end
  local found = view.rows[row]
  return file.path, math.max(1, found and found.target or 1)
end

-- Where a pane goes: the tree takes about a quarter of the float.
function M.layout()
  local width, height = math.max(20, vim.o.columns - 8), math.max(3, vim.o.lines - 6)
  local tree = math.min(44, math.max(math.min(26, math.floor(width / 2)), math.floor(width * 0.27)))
  local base = { relative = "editor", row = 1, height = height }
  return vim.tbl_extend("force", base, { col = 2, width = tree }),
    vim.tbl_extend("force", base, { col = tree + 4, width = width - tree })
end

local function close(view)
  if not view.tree_window then return end
  vim.api.nvim_clear_autocmds({ group = group })
  local current = vim.api.nvim_get_current_win()
  local inside = current == view.tree_window or current == view.diff_window
  if vim.api.nvim_win_is_valid(view.diff_window) then
    view.position = { path = view.shown, view = vim.api.nvim_win_call(view.diff_window, vim.fn.winsaveview) }
  end
  local windows = { view.tree_window, view.diff_window }
  view.tree_window, view.diff_window = nil, nil
  for _, window in ipairs(windows) do
    if vim.api.nvim_win_is_valid(window) then vim.api.nvim_win_close(window, true) end
  end
  if inside and vim.api.nvim_win_is_valid(view.origin) then vim.api.nvim_set_current_win(view.origin) end
end

local function refresh(view)
  client.later("refresh", { workspace = view.workspace }, function() M.render(view) end)
end

-- A commit or a push would run hooks that can come from the checkout.
local function someone_elses(workspace)
  if workspace.untrusted then
    vim.notify("This workspace holds someone else's code, so avi does not commit or push from it.", vim.log.levels.ERROR)
  end
  return workspace.untrusted
end

-- Every prompt here has the agent commit, merge or push.
local function ask_agent(workspace, prompt)
  if someone_elses(workspace) then return end
  local ok, err = actions.prompt(prompt)
  if not ok then return vim.notify(tostring(err), vim.log.levels.ERROR) end
  -- The answer appears in the conversation, so uncover it.
  for _, view in pairs(views) do close(view) end
end

-- Open the selected file in the IDE: at the diff line under the cursor, or
-- from the tree at the first change.
local function edit(view)
  local row = 1
  if vim.api.nvim_get_current_win() == view.diff_window then
    row = vim.api.nvim_win_get_cursor(view.diff_window)[1]
  else
    for index = 1, vim.api.nvim_buf_line_count(view.diff_buffer) do
      if view.rows[index] and view.rows[index].changed then
        row = index
        break
      end
    end
  end
  local path, line = M.locate(view, row)
  if not path then return end
  local full = workspace_of(view).dir .. "/" .. path
  if not workspace_of(view).cloud and not vim.uv.fs_stat(full) then return vim.notify(path .. " no longer exists.") end
  close(view)
  actions.edit(full, line, workspace_of(view).dir)
end

local function commit(view)
  local workspace = workspace_of(view)
  if someone_elses(workspace) then return end
  with_git(view, function()
    if not git.is_dirty(workspace.dir) then return vim.notify("Nothing to commit.") end
    if not is_open(view) then return end
    picker.open({
      title = "Commit", filter = false,
      items = { "Write a message and commit everything", "Ask the agent to commit" },
      on_choice = function(choice)
        if choice:match("^Ask") then return ask_agent(workspace, M.prompts.commit) end
        picker.input({ prompt = "Commit message: ", default = "Update files from avi" }, function(message)
          if vim.trim(message) == "" then return end
          with_git(view, function()
            local ok, err = git.commit_all(workspace.dir, message)
            if not ok then vim.notify(err, vim.log.levels.ERROR) end
            refresh(view)
          end)
        end)
      end,
    })
  end)
end

local function revert(view)
  local path = M.locate(view, 1)
  if not path then return vim.notify("No file is selected.") end
  local workspace = workspace_of(view)
  with_git(view, function()
    local uncommitted
    for _, file in ipairs(git.changes(workspace.dir)) do
      if file.path == path then uncommitted = file end
    end
    if not uncommitted then return vim.notify(path .. " has no uncommitted changes to discard.") end
    if not is_open(view) then return end
    picker.confirm("Discard uncommitted changes to " .. path .. "?", function()
      with_git(view, function()
        local ok, err = git.revert_file(workspace.dir, path, uncommitted.untracked, uncommitted.from)
        if not ok then vim.notify(err, vim.log.levels.ERROR) end
        refresh(view)
      end)
    end)
  end)
end

local function push(view)
  local workspace = workspace_of(view)
  if someone_elses(workspace) then return end
  vim.notify("Pushing " .. (workspace.branch or "") .. "…")
  require("avi.util").async(function()
    local ok, err = git.push(workspace.dir)
    vim.notify(ok and "Pushed." or err, ok and vim.log.levels.INFO or vim.log.levels.ERROR)
    if views[view.workspace] == view then refresh(view) end
  end)
end

function M.pull_request(workspace_id)
  local workspace = client.state.workspaces[workspace_id]
  if not workspace then return end
  local pr = workspace.pr
  local items = {}
  if pr then
    items[#items + 1] = { "Open #" .. tostring(pr.number) .. " in the browser", function()
      if pr.url:match("^https?://") then vim.ui.open(pr.url) end
    end }
    if pr.state == "open" then items[#items + 1] = { "Ask the agent to merge it", function() ask_agent(workspace, M.prompts.merge_pr) end } end
  else
    items[#items + 1] = { "Ask the agent to create a pull request", function() ask_agent(workspace, M.prompts.create_pr) end }
  end
  items[#items + 1] = { "Check for a pull request now", function() client.later("refresh", { workspace = workspace_id }, function() end) end }
  picker.open({
    title = workspace.pr_error and (workspace.pr_error .. ": run `gh auth login`") or "Pull request", items = items, filter = false, format = function(item) return item[1] end,
    on_choice = function(item) item[2]() end,
  })
end

local function quote(view)
  local _, first, last = require("avi.ui.chat").selection()
  local path, line = M.locate(view, first)
  local lines = {}
  for row = first, last do vim.list_extend(lines, view.rows[row] and view.rows[row].quote or {}) end
  close(view)
  actions.quote(lines, path and (path .. ":" .. line) or nil)
end

local function create(workspace_id)
  local view = { workspace = workspace_id, scope = "branch", files = {}, file_rows = {}, rows = {}, index = 1 }
  for _, name in ipairs({ "tree", "diff" }) do
    local buffer = vim.api.nvim_create_buf(false, true)
    view[name .. "_buffer"] = buffer
    vim.bo[buffer].bufhidden = "hide"
    vim.bo[buffer].modifiable = false
    vim.b[buffer].avi_cloud = client.state.workspaces[workspace_id].cloud
  end
  vim.bo[view.diff_buffer].tabstop = 4
  local function map_in(buffer, modes, key, action, description)
    vim.keymap.set(modes, key, action, { buffer = buffer, nowait = true, desc = description })
  end
  local function map(key, action, description)
    map_in(view.tree_buffer, "n", key, action, description)
    map_in(view.diff_buffer, "n", key, action, description)
  end
  local function step(direction)
    return function()
      if #view.files > 0 then
        select_file(view, math.max(1, math.min(view.index + direction * vim.v.count1, #view.files)))
      end
    end
  end
  local function focus(window) return function() vim.api.nvim_set_current_win(view[window]) end end
  local function scroll(key)
    key = vim.api.nvim_replace_termcodes(key, true, false, true)
    return function() vim.api.nvim_win_call(view.diff_window, function() vim.cmd("normal! " .. key) end) end
  end
  for key, direction in pairs({ j = 1, k = -1, ["<Down>"] = 1, ["<Up>"] = -1 }) do
    map_in(view.tree_buffer, "n", key, step(direction))
  end
  map_in(view.tree_buffer, "n", "<CR>", focus("diff_window"), "Go to the diff")
  map_in(view.tree_buffer, "n", "<Tab>", focus("diff_window"), "Go to the diff")
  map_in(view.tree_buffer, "n", "<C-d>", scroll("<C-d>"), "Scroll the diff down")
  map_in(view.tree_buffer, "n", "<C-u>", scroll("<C-u>"), "Scroll the diff up")
  map_in(view.diff_buffer, "n", "<CR>", function() edit(view) end, "Open the file at this line")
  map_in(view.diff_buffer, "n", "<Tab>", focus("tree_window"), "Go to the file tree")
  map_in(view.diff_buffer, "x", "gq", function() quote(view) end, "Quote into the composer")
  map("e", function() edit(view) end, "Open the file")
  map("]f", step(1), "Next file")
  map("[f", step(-1), "Previous file")
  map("t", function()
    view.split = not view.split
    view.shown = nil -- the two layouts have different rows
    draw_diff(view)
  end, "Toggle unified and side by side")
  map("b", function()
    view.scope = view.scope == "branch" and "uncommitted" or "branch"
    M.render(view)
  end, "Toggle branch and uncommitted changes")
  map("c", function() commit(view) end, "Commit")
  map("x", function() revert(view) end, "Discard changes to a file")
  map("P", function() push(view) end, "Push")
  map("p", function() M.pull_request(view.workspace) end, "Pull request")
  map("S", function()
    local workspace = workspace_of(view)
    local base = workspace.base or "the base branch"
    ask_agent(workspace, M.prompts.sync:format(base, base))
  end, "Ask the agent to sync with the base branch")
  map("r", function() refresh(view) end, "Refresh")
  for _, key in ipairs({ "q", "<Esc>", "gd" }) do map(key, function() close(view) end, "Close") end
  -- However the cursor got to a file in the tree (mouse, search, G), show it.
  vim.api.nvim_create_autocmd("CursorMoved", {
    buffer = view.tree_buffer,
    callback = function()
      if not is_open(view) then return end
      local row = vim.api.nvim_win_get_cursor(view.tree_window)[1]
      for index, file_row in pairs(view.file_rows) do
        if file_row == row and index ~= view.index then return select_file(view, index) end
      end
    end,
  })
  return view
end

function M.open(workspace_id)
  local view = views[workspace_id]
  if view and is_open(view) then return vim.api.nvim_set_current_win(view.tree_window) end
  for _, other in pairs(views) do close(other) end
  if not view or not vim.api.nvim_buf_is_valid(view.tree_buffer) or not vim.api.nvim_buf_is_valid(view.diff_buffer) then
    view = create(workspace_id)
    views[workspace_id] = view
  end
  local workspace = client.state.workspaces[workspace_id]
  if not workspace.repository then view.scope = "uncommitted" end
  view.origin = vim.api.nvim_get_current_win()
  vim.cmd.stopinsert()
  -- Under the pickers and prompts that its keys open.
  local tree, diff = M.layout()
  local style = { style = "minimal", border = "rounded", zindex = 40 }
  view.tree_window = vim.api.nvim_open_win(view.tree_buffer, true, vim.tbl_extend("force", tree, style, {
    title = " Changes · " .. (workspace.name or workspace_id) .. " ", footer = " Tab diff · b scope · t split ",
  }))
  view.diff_window = vim.api.nvim_open_win(view.diff_buffer, false, vim.tbl_extend("force", diff, style, {
    title = " Diff ",
    footer = " Enter open · gq quote · c commit · x discard · P push · p PR · S sync · q close ",
  }))
  vim.wo[view.tree_window].cursorline = true
  vim.wo[view.tree_window].wrap = false
  M.render(view)
  vim.api.nvim_create_autocmd("WinEnter", {
    group = group,
    callback = vim.schedule_wrap(function()
      -- Going to another pane of avi puts the float away; a picker does not.
      if vim.api.nvim_win_get_config(0).relative == "" then close(view) end
    end),
  })
  vim.api.nvim_create_autocmd("WinClosed", {
    group = group, pattern = { tostring(view.tree_window), tostring(view.diff_window) },
    callback = vim.schedule_wrap(function() if not is_open(view) then close(view) end end),
  })
  vim.api.nvim_create_autocmd("VimResized", {
    group = group,
    callback = function()
      local left, right = M.layout()
      vim.api.nvim_win_set_config(view.tree_window, left)
      vim.api.nvim_win_set_config(view.diff_window, right)
      M.render(view)
    end,
  })
  return view
end

function M.on_state()
  for id, view in pairs(views) do
    local workspace = client.state.workspaces[id]
    if not workspace then
      close(view)
      pcall(vim.api.nvim_buf_delete, view.tree_buffer, { force = true })
      pcall(vim.api.nvim_buf_delete, view.diff_buffer, { force = true })
      views[id] = nil
    elseif is_open(view)
        and not vim.deep_equal(view.seen, seen(workspace)) then
      -- Branch, ahead/behind or pull request changed: the header is stale.
      M.render(view)
    end
  end
end

M._views = views

return M
