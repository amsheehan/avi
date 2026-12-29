-- The floating list of every worktree avi made, with the workspace it belongs
-- to. Leftovers, which no active workspace uses, can be deleted from it.
local client = require("avi.client")
local git = require("avi.git")
local picker = require("avi.ui.picker")
local sidebar = require("avi.ui.sidebar")
local util = require("avi.util")
local worktree = require("avi.worktree")
local M = {}

local function owner(tree)
  for _, workspace in pairs(client.state.workspaces) do
    if workspace.managed and not workspace.cloud and worktree.root(workspace.repository) .. "/" .. workspace.slug == tree.path then
      return workspace
    end
  end
end

local function is_leftover(tree)
  local workspace = owner(tree)
  return not workspace or workspace.archived_at ~= nil
end

local function label(tree, slug_width, repository_width)
  local function pad(text, width) return text .. string.rep(" ", width - vim.fn.strdisplaywidth(text)) end
  local workspace = owner(tree)
  local about = workspace and sidebar.truncate(workspace.name or workspace.id, 40) or "no workspace"
  if workspace and workspace.archived_at then about = about .. " (archived)" end
  if tree.size then about = about .. " · " .. tree.size end
  return (is_leftover(tree) and "! " or "  ") .. pad(tree.slug, slug_width) .. "  "
    .. pad(tree.name, repository_width) .. "  " .. about
end

local function remove(tree, force)
  util.async(function()
    if not tree.repository then
      return vim.notify("Its repository is gone, so git cannot remove it. Delete it yourself: " .. tree.path,
        vim.log.levels.ERROR)
    end
    if not force and git.is_dirty(tree.path) then
      return picker.confirm(tree.slug .. " has uncommitted changes. Discard them?", function() remove(tree, true) end)
    end
    local removed, why = worktree.remove(tree.repository, tree.path, { force = force })
    if not removed then
      return vim.notify("Could not delete " .. tree.path .. ": " .. why, vim.log.levels.ERROR)
    end
    vim.notify("Deleted the worktree " .. tree.slug .. ".")
  end)
end

local function delete(tree)
  if not is_leftover(tree) then
    return vim.notify(tree.slug .. " is in use. Archive its workspace to remove it.")
  end
  picker.confirm("Delete the leftover worktree " .. tree.slug .. "?", function() remove(tree) end)
end

function M.open()
  util.async(function()
    local trees = worktree.list()
    if #trees == 0 then return vim.notify("No worktrees.") end
    local slug_width, repository_width = 0, 0
    for _, tree in ipairs(trees) do
      tree.name = tree.repository and vim.fs.basename(tree.repository) or "?"
      if is_leftover(tree) then
        tree.size = util.exec({ "du", "-sh", tree.path }, { timeout = 10000 }).stdout:match("%S+")
      end
      slug_width = math.max(slug_width, vim.fn.strdisplaywidth(tree.slug))
      repository_width = math.max(repository_width, vim.fn.strdisplaywidth(tree.name))
    end
    table.sort(trees, function(a, b)
      if is_leftover(a) ~= is_leftover(b) then return is_leftover(a) end
      if a.name ~= b.name then return a.name < b.name end
      return a.path < b.path
    end)
    picker.open({
      title = "Worktrees", items = trees, filter = false, footer = "D delete leftover",
      format = function(tree) return label(tree, slug_width, repository_width) end,
      keys = { D = delete },
    })
  end)
end

return M
