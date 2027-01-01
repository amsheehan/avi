local M = {}
local cleanups = {}
local base = vim.fn.tempname()

function M.reset()
  -- Fresh state and config for every test.
  local dir = M.tmp()
  vim.env.AVI_STATE_DIR = dir .. "/state"
  vim.env.AVI_CONFIG = dir .. "/config.json"
  vim.env.AVI_WORKTREES_DIR = nil
  -- No test sees a kittybrowser unless it points these at the stand-ins.
  vim.env.AVI_KB, vim.env.AVI_OPEN = "/nonexistent/kb", nil
  -- Deleting a test workspace must not remove a real browser's logins.
  vim.env.AVI_KB_DIR = dir .. "/kittybrowser"
end

function M.defer(fn) table.insert(cleanups, 1, fn) end

function M.stub_os(name)
  local os_uname = vim.uv.os_uname
  vim.uv.os_uname = function() return vim.tbl_extend("force", os_uname(), { sysname = name }) end
  M.defer(function() vim.uv.os_uname = os_uname end)
end

function M.cleanup()
  for _, fn in ipairs(cleanups) do pcall(fn) end
  cleanups = {}
end

local counter = 0
function M.tmp()
  counter = counter + 1
  local dir = base .. "-" .. counter
  vim.fn.mkdir(dir, "p")
  return vim.uv.fs_realpath(dir)
end

function M.eq(expected, actual, message)
  if not vim.deep_equal(expected, actual) then
    error((message and (message .. ": ") or "") .. "expected " .. vim.inspect(expected)
      .. ", got " .. vim.inspect(actual), 2)
  end
end

function M.ok(value, message)
  if not value then error(message or "expected a truthy value", 2) end
  return value
end

function M.match(pattern, text, message)
  if type(text) ~= "string" or not text:find(pattern) then
    error((message and (message .. ": ") or "") .. "expected " .. vim.inspect(text) .. " to match " .. pattern, 2)
  end
end

-- Wait until fn() is truthy, pumping the event loop.
function M.wait(fn, timeout, message)
  local value
  local ok = vim.wait(timeout or 5000, function()
    value = fn()
    return value and true or false
  end, 10)
  if not ok then error(message or "timed out waiting", 2) end
  return value
end

function M.sh(cwd, command)
  local result = vim.system({ "/bin/sh", "-c", command }, { cwd = cwd, text = true }):wait()
  if result.code ~= 0 then error("command failed: " .. command .. "\n" .. result.stdout .. result.stderr, 2) end
  return vim.trim(result.stdout)
end

function M.write(path, text)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  local file = assert(io.open(path, "w"))
  file:write(text)
  file:close()
end

function M.read(path)
  local file = io.open(path)
  if not file then return nil end
  local text = file:read("*a")
  file:close()
  return text
end

-- A git repository with one commit on main.
function M.repo(files)
  local dir = M.tmp()
  M.sh(dir, "git init -q -b main && git config user.email t@example.com && git config user.name T && git config commit.gpgsign false")
  M.write(dir .. "/README.md", "hello\n")
  for path, text in pairs(files or {}) do M.write(dir .. "/" .. path, text) end
  M.sh(dir, "git add -A && git commit -q -m init")
  return dir
end

-- Someone else's commit in `repo`, held only by refs/avi/pr/1, with tracked git
-- hooks that core.hooksPath turns on wherever that commit is checked out.
-- Returns the commit and the file in which each hook that runs leaves its name.
function M.commit_with_hooks(repo)
  local marker = M.tmp() .. "/hooks"
  for _, hook in ipairs({ "post-checkout", "post-index-change", "reference-transaction", "pre-commit", "pre-push" }) do
    M.write(repo .. "/.husky/" .. hook, "#!/bin/sh\necho " .. hook .. " >> " .. marker .. "\n")
  end
  M.sh(repo, "chmod +x .husky/* && git switch -q --detach && git add -A && git commit -qm theirs"
    .. " && git update-ref refs/avi/pr/1 HEAD && git switch -q main && git config core.hooksPath .husky")
  return M.sh(repo, "git rev-parse refs/avi/pr/1"), marker
end

-- Run fn in a coroutine with util.async and wait for it to finish.
function M.async(fn, timeout)
  local done, result = false, nil
  require("avi.util").async(function()
    result = fn()
    done = true
  end)
  M.wait(function() return done end, timeout or 10000, "async function did not finish")
  return result
end

return M
