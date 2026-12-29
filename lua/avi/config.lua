-- Settings: built-in defaults, then ~/.config/avi/config.json (optionally with
-- per-repository overrides under "repos"), then <repo>/.avi.json.
local util = require("avi.util")
local M = {}

M.defaults = {
  provider = "claude",      -- claude | codex | gemini
  model = "",               -- empty: the CLI's default
  effort = "",
  permission = "edits",     -- ask | edits | auto
  worktree = true,          -- new workspaces get their own git worktree
  base = nil,               -- base branch; nil: the repository default
  setup = nil,              -- shell command run once in a new worktree; false disables detection
  dev = nil,                -- dev server command; false disables detection
  dev_autostart = true,     -- start the dev server as soon as a workspace is ready
  max_dev_servers = 3,      -- the least recently used server stops beyond this
  copy = { ".env", ".env.*" }, -- git-ignored files copied into new worktrees
  autosave = "commit",      -- worktree sessions save their work: commit | push | off
  suggestions = true,       -- suggest the next prompt after a turn
  auto_archive_merged = true,
  notify = true,
  sound = false,            -- macOS sound when a session needs you, such as "Glass"; false: silent
  animations = true,        -- read from the user's own file only: the UI is shared by every repository
}

function M.user_path()
  return vim.env.AVI_CONFIG or ((vim.env.XDG_CONFIG_HOME or (vim.env.HOME .. "/.config")) .. "/avi/config.json")
end

-- The lockfile may sit above the package, at the root of a monorepo.
local function package_manager(directory, root)
  local locks = {
    { "pnpm-lock.yaml", "pnpm" }, { "bun.lockb", "bun" }, { "bun.lock", "bun" },
    { "yarn.lock", "yarn" }, { "package-lock.json", "npm" },
  }
  local current = directory
  while current do
    for _, lock in ipairs(locks) do
      if vim.uv.fs_stat(current .. "/" .. lock[1]) then return lock[2] end
    end
    if current == root or not root or not vim.startswith(current, root .. "/") then break end
    current = vim.fs.dirname(current)
  end
  return "npm"
end

-- Guess setup and dev commands from the project files.
function M.detect(directory, root)
  local detected = {}
  local package = util.read_json(directory .. "/package.json")
  if package then
    local manager = package_manager(directory, root)
    if vim.fn.executable(manager) ~= 1 then return detected end
    detected.setup = manager .. " install"
    local scripts = type(package.scripts) == "table" and package.scripts or {}
    for _, name in ipairs({ "dev", "start" }) do
      if type(scripts[name]) == "string" then
        detected.dev = manager .. " run " .. name
        break
      end
    end
  end
  return detected
end

-- Effective settings for a repository. `directory` is where commands will
-- run (the worktree), used for detection; it defaults to the repository.
function M.load(repository, directory)
  local config = vim.deepcopy(M.defaults)
  local function merge(source)
    if type(source) ~= "table" then return end
    for key, value in pairs(source) do
      if key ~= "repos" then config[key] = value end
    end
  end
  local user = util.read_json(M.user_path())
  merge(user)
  if repository then
    if user and type(user.repos) == "table" then
      merge(user.repos[repository] or user.repos[vim.fn.fnamemodify(repository, ":~")])
    end
    merge(util.read_json(repository .. "/.avi.json"))
    local detected = M.detect(directory or repository, repository)
    if config.setup == nil then config.setup = detected.setup end
    if config.dev == nil then config.dev = detected.dev end
  end
  if config.setup == false or config.setup == "" then config.setup = nil end
  if config.dev == false or config.dev == "" then config.dev = nil end
  return config
end

return M
