-- The changes view: what a workspace changed, as a file list above one
-- unified diff, with commit, revert, push and pull request actions.
local client = require("avi.client")
local git = require("avi.git")
local picker = require("avi.ui.picker")
local M = {}

local namespace = vim.api.nvim_create_namespace("avi-changes")
local views = {} -- workspace id -> { buffer, scope, files, file_lines, sections }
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

local function header(workspace, view, files)
  local lines, marks = {}, {}
  local summary = workspace.git or {}
  local title = "  " .. (workspace.branch or "(no branch)")
  if workspace.base then title = title .. "  →  " .. workspace.base end
  if summary.ahead then title = title .. "   ↑" .. summary.ahead .. " ↓" .. (summary.behind or 0) end
  if summary.pushed and (summary.unpushed or 0) > 0 then title = title .. "   " .. summary.unpushed .. " unpushed" end
  if not summary.pushed and git.has_remote(workspace.dir) then title = title .. "   not pushed" end
  lines[#lines + 1] = title
  marks[#marks + 1] = { #lines, "AviTitle" }
  local pr = workspace.pr
  if pr then
    lines[#lines + 1] = "  PR #" .. tostring(pr.number) .. "  " .. pr.state .. (pr.checks and ("  · checks " .. pr.checks) or "")
      .. (pr.review and ("  · " .. pr.review:gsub("_", " ")) or "") .. "  " .. pr.url
    marks[#marks + 1] = { #lines, "AviAccent" }
  end
  local added, deleted = 0, 0
  for _, file in ipairs(files) do added, deleted = added + file.added, deleted + file.deleted end
  local scope = view.scope == "branch" and ("all changes since " .. (workspace.base or "the base branch")) or "uncommitted changes"
  lines[#lines + 1] = "  " .. #files .. (#files == 1 and " file" or " files") .. "  +" .. added .. " −" .. deleted .. "   ·   " .. scope
  marks[#marks + 1] = { #lines, "AviDim" }
  lines[#lines + 1] = ""
  return lines, marks
end

local help = {
  "  Enter open  ·  ]f [f next/previous file  ·  b branch/uncommitted  ·  r refresh  ·  q back",
  "  c commit  ·  x discard file  ·  P push  ·  p pull request  ·  S sync with base  ·  gq quote selection to the agent",
}

function M.render(view)
  local workspace = workspace_of(view)
  if not workspace or not vim.api.nvim_buf_is_valid(view.buffer) then return end
  local directory = workspace.dir
  local base = view.scope == "branch" and workspace.base_ref or nil
  local files = git.changes(directory, base)
  local lines, marks = header(workspace, view, files)
  view.files, view.file_lines, view.sections = files, {}, {}
  view.seen = vim.deepcopy({ workspace.git or false, workspace.pr or false, workspace.branch or false })
  local width = 20
  for _, file in ipairs(files) do width = math.max(width, vim.fn.strdisplaywidth(file.path)) end
  for _, file in ipairs(files) do
    local stats = file.binary and "binary" or ("+" .. file.added .. " −" .. file.deleted)
    local name = file.path .. string.rep(" ", width - vim.fn.strdisplaywidth(file.path))
    lines[#lines + 1] = "  " .. file.status .. "  " .. name .. "  " .. stats
    view.file_lines[#lines] = file
    marks[#marks + 1] = { #lines, file.status == "D" and "AviDel" or file.status == "A" and "AviAdd" or "AviTool", 2, 3 }
  end
  if #files == 0 then
    lines[#lines + 1] = "  No changes."
    marks[#marks + 1] = { #lines, "AviDim" }
  end
  lines[#lines + 1] = ""
  for _, line in ipairs(help) do
    lines[#lines + 1] = line
    marks[#marks + 1] = { #lines, "AviDim" }
  end
  lines[#lines + 1] = ""
  local diff = vim.split(git.diff(directory, base), "\n", { plain = true })
  if diff[#diff] == "" then table.remove(diff) end
  local first_diff_line = #lines
  for index, line in ipairs(diff) do
    local path = line:match("^diff %-%-git a/.- b/(.+)$")
    if path then view.sections[#view.sections + 1] = { line = first_diff_line + index, path = path } end
  end
  vim.list_extend(lines, diff)
  local cursor = vim.fn.bufwinid(view.buffer) ~= -1 and vim.api.nvim_win_get_cursor(vim.fn.bufwinid(view.buffer))
  vim.bo[view.buffer].modifiable = true
  vim.api.nvim_buf_set_lines(view.buffer, 0, -1, false, lines)
  vim.bo[view.buffer].modifiable = false
  vim.api.nvim_buf_clear_namespace(view.buffer, namespace, 0, -1)
  for _, mark in ipairs(marks) do
    local text = lines[mark[1]]
    pcall(vim.api.nvim_buf_set_extmark, view.buffer, namespace, mark[1] - 1, mark[3] or 0, {
      end_col = mark[4] or #text, hl_group = mark[2], priority = 150,
    })
  end
  if cursor then
    pcall(vim.api.nvim_win_set_cursor, vim.fn.bufwinid(view.buffer), { math.min(cursor[1], #lines), cursor[2] })
  end
end

-- The file and new-file line number that a line of the view refers to.
function M.locate(view, row)
  local file = view.file_lines[row]
  if file then return file.path, 1 end
  local section
  for _, candidate in ipairs(view.sections) do
    if candidate.line <= row then section = candidate end
  end
  if not section then return nil end
  local lines = vim.api.nvim_buf_get_lines(view.buffer, section.line - 1, row, false)
  local target
  for index = #lines, 1, -1 do
    local start = lines[index]:match("^@@ %-%d+,?%d* %+(%d+)")
    if start and index == #lines then
      target = tonumber(start)
      break
    elseif start then
      target = tonumber(start) - 1
      for inner = index + 1, #lines do
        local prefix = lines[inner]:sub(1, 1)
        if prefix ~= "-" and prefix ~= "\\" then target = target + 1 end
      end
      if lines[#lines]:sub(1, 1) == "-" then target = target + 1 end
      break
    end
  end
  return section.path, math.max(1, target or 1)
end

local function refresh(view)
  client.call("refresh", { workspace = view.workspace })
  M.render(view)
end

local function ask_agent(prompt)
  local ok, err = actions.prompt(prompt)
  if not ok then vim.notify(tostring(err), vim.log.levels.ERROR) end
end

local function jump_file(view, direction)
  local row = vim.api.nvim_win_get_cursor(0)[1]
  local target
  for _, section in ipairs(view.sections) do
    if direction > 0 and section.line > row then
      target = section.line
      break
    elseif direction < 0 and section.line < row then
      target = section.line
    end
  end
  if target then vim.api.nvim_win_set_cursor(0, { target, 0 }) end
end

local function open(view)
  local row = vim.api.nvim_win_get_cursor(0)[1]
  local file = view.file_lines[row]
  if file then
    for _, section in ipairs(view.sections) do
      if section.path == file.path then
        vim.api.nvim_win_set_cursor(0, { section.line, 0 })
        return vim.cmd.normal({ args = { "zt" }, bang = true })
      end
    end
  end
  local path, line = M.locate(view, row)
  if not path then return end
  local workspace = workspace_of(view)
  local full = workspace.dir .. "/" .. path
  if not vim.uv.fs_stat(full) then return vim.notify(path .. " no longer exists.") end
  actions.edit(full, line)
end

local function commit(view)
  local workspace = workspace_of(view)
  if not git.is_dirty(workspace.dir) then return vim.notify("Nothing to commit.") end
  picker.open({
    title = "Commit", filter = false,
    items = { "Write a message and commit everything", "Ask the agent to commit" },
    on_choice = function(choice)
      if choice:match("^Ask") then return ask_agent(M.prompts.commit) end
      picker.input({ prompt = "Commit message: ", default = "Update files from avi" }, function(message)
        if vim.trim(message) == "" then return end
        local ok, err = git.commit_all(workspace.dir, message)
        if not ok then vim.notify(err, vim.log.levels.ERROR) end
        refresh(view)
      end)
    end,
  })
end

local function revert(view)
  local row = vim.api.nvim_win_get_cursor(0)[1]
  local path = M.locate(view, row)
  if not path then return vim.notify("Put the cursor on a file.") end
  local workspace = workspace_of(view)
  local uncommitted
  for _, file in ipairs(git.changes(workspace.dir)) do
    if file.path == path then uncommitted = file end
  end
  if not uncommitted then return vim.notify(path .. " has no uncommitted changes to discard.") end
  picker.confirm("Discard uncommitted changes to " .. path .. "?", function()
    local ok, err = git.revert_file(workspace.dir, path, uncommitted.untracked, uncommitted.from)
    if not ok then vim.notify(err, vim.log.levels.ERROR) end
    refresh(view)
  end)
end

local function push(view)
  local workspace = workspace_of(view)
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
    items[#items + 1] = { "Open #" .. tostring(pr.number) .. " in the browser", function() vim.ui.open(pr.url) end }
    if pr.state == "open" then items[#items + 1] = { "Ask the agent to merge it", function() ask_agent(M.prompts.merge_pr) end } end
  else
    items[#items + 1] = { "Ask the agent to create a pull request", function() ask_agent(M.prompts.create_pr) end }
  end
  items[#items + 1] = { "Check for a pull request now", function() client.call("refresh", { workspace = workspace_id }) end }
  picker.open({
    title = "Pull request", items = items, filter = false, format = function(item) return item[1] end,
    on_choice = function(item) item[2]() end,
  })
end

local function quote(view)
  local lines, first = require("avi.ui.chat").selection()
  local path, line = M.locate(view, first)
  actions.quote(lines, path and (path .. ":" .. line) or nil)
end

function M.open(workspace_id, window)
  local view = views[workspace_id]
  if not view or not vim.api.nvim_buf_is_valid(view.buffer) then
    view = { workspace = workspace_id, buffer = vim.api.nvim_create_buf(false, true), scope = "branch" }
    views[workspace_id] = view
    vim.bo[view.buffer].bufhidden = "hide"
    vim.bo[view.buffer].modifiable = false
    vim.bo[view.buffer].syntax = "diff"
    pcall(vim.api.nvim_buf_set_name, view.buffer, "avi://" .. workspace_id .. "/changes")
    local function map(modes, key, action, description)
      vim.keymap.set(modes, key, action, { buffer = view.buffer, nowait = true, desc = description })
    end
    map("n", "<CR>", function() open(view) end, "Jump to the diff, or open the file")
    map("n", "e", function() open(view) end)
    map("n", "]f", function() jump_file(view, 1) end, "Next file")
    map("n", "[f", function() jump_file(view, -1) end, "Previous file")
    map("n", "b", function()
      view.scope = view.scope == "branch" and "uncommitted" or "branch"
      M.render(view)
    end, "Toggle branch and uncommitted changes")
    map("n", "c", function() commit(view) end, "Commit")
    map("n", "x", function() revert(view) end, "Discard changes to a file")
    map("n", "P", function() push(view) end, "Push")
    map("n", "p", function() M.pull_request(view.workspace) end, "Pull request")
    map("n", "S", function()
      local base = workspace_of(view).base or "the base branch"
      ask_agent(M.prompts.sync:format(base, base))
    end, "Ask the agent to sync with the base branch")
    map("n", "r", function() refresh(view) end, "Refresh")
    map("x", "gq", function() quote(view) end, "Quote into the composer")
    map("n", "q", function() actions.back() end, "Back to the conversation")
    map("n", "gd", function() actions.back() end)
    map("n", "<C-]>", function() actions.focus_sidebar() end)
  end
  local workspace = client.state.workspaces[workspace_id]
  if not workspace.repository then view.scope = "uncommitted" end
  vim.api.nvim_win_set_buf(window, view.buffer)
  vim.wo[window].wrap = false
  vim.wo[window].winbar = "  Changes  ·  " .. (workspace.name or workspace_id):gsub("%%", "%%%%")
  M.render(view)
  vim.api.nvim_set_current_win(window)
  return view
end

function M.on_state()
  for id, view in pairs(views) do
    local workspace = client.state.workspaces[id]
    if not workspace then
      pcall(vim.api.nvim_buf_delete, view.buffer, { force = true })
      views[id] = nil
    elseif vim.fn.bufwinid(view.buffer) ~= -1
        and not vim.deep_equal(view.seen, { workspace.git or false, workspace.pr or false, workspace.branch or false }) then
      -- Branch, ahead/behind or pull request changed: the header is stale.
      M.render(view)
    end
  end
end

M._views = views

return M
