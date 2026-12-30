local t = require("helpers")

local T = {}

-- Run `avi` with the given PATH, so the test decides which Neovim the launcher finds.
local function run(path, args)
  local command = { vim.env.AVI_ROOT .. "/avi" }
  vim.list_extend(command, args)
  return vim.system(command, { env = { PATH = path }, text = true }):wait()
end

-- A fake `nvim` in a temporary directory, first on PATH, that prints the given first line for --version
-- and "ran" for anything else. /usr/bin and /bin stay on PATH for the tools the launcher itself uses.
local function run_with_fake(first_line, args)
  local dir = t.tmp()
  t.write(dir .. "/nvim", "#!/bin/sh\n"
    .. 'if [ "${1:-}" = --version ]; then\n'
    .. "  printf '%s\\n' '" .. first_line .. "' 'Build type: Release'\n"
    .. "else\n"
    .. "  echo ran\n"
    .. "fi\n")
  vim.uv.fs_chmod(dir .. "/nvim", tonumber("755", 8))
  return run(dir .. ":/usr/bin:/bin", args)
end

local function refused(version)
  local result = run_with_fake("NVIM v" .. version, { "ls" })
  t.eq(1, result.code, version)
  t.eq("", result.stdout, version)
  t.eq("avi needs Neovim 0.13 or newer; found " .. version .. ".\n", result.stderr)
end

function T.an_old_neovim_is_refused()
  refused("0.10.4")
end

function T.eleven_and_twelve_are_refused()
  refused("0.11.2")
  refused("0.12.9")
end

function T.newer_versions_are_accepted()
  for _, version in ipairs({ "0.13.0", "0.13.2", "0.14.0-dev-123+gabc", "1.0.0" }) do
    local result = run_with_fake("NVIM v" .. version, { "ls" })
    t.eq(0, result.code, version)
    t.eq("ran\n", result.stdout, version)
    t.eq("", result.stderr, version)
  end
end

function T.a_missing_neovim_is_reported()
  -- Not /usr/bin:/bin, where a system may have its own Neovim: only the tools the launcher uses.
  local dir = t.tmp()
  for _, tool in ipairs({ "dirname", "readlink", "sed" }) do
    -- From the system directories, whatever the caller's PATH holds.
    local found = vim.uv.fs_stat("/usr/bin/" .. tool) and "/usr/bin/" or "/bin/"
    assert(vim.uv.fs_symlink(found .. tool, dir .. "/" .. tool))
  end
  local result = run(dir, { "ls" })
  t.eq(1, result.code)
  t.eq("avi needs Neovim 0.13 or newer; found none.\n", result.stderr)
end

return T
