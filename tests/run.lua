-- Test runner: nvim --headless -u NONE -l tests/run.lua [file_test.lua [name-filter]]
-- Without arguments every tests/*_test.lua runs in its own Neovim process.
local here = vim.fs.dirname(vim.fs.normalize(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p")))
local root = vim.fs.dirname(here)
vim.opt.runtimepath:prepend(root)
vim.env.AVI_ROOT = root
package.path = here .. "/?.lua;" .. package.path

local file, filter = arg[1], arg[2]
if not file then
  local failed = 0
  local files = vim.fn.glob(here .. "/*_test.lua", false, true)
  table.sort(files)
  for _, path in ipairs(files) do
    local result = vim.system({ vim.v.progpath, "--headless", "-u", "NONE", "-l", here .. "/run.lua", path },
      { text = true }):wait()
    io.stdout:write(result.stdout or "", result.stderr or "")
    if result.code ~= 0 then failed = failed + 1 end
  end
  io.stdout:write(failed == 0 and "\nALL PASSED\n" or ("\n" .. failed .. " FILE(S) FAILED\n"))
  os.exit(failed == 0 and 0 or 1)
end

local t = require("helpers")
local tests = dofile(file)
local names = vim.tbl_keys(tests)
table.sort(names)
local failures = 0
for _, name in ipairs(names) do
  if not filter or name:find(filter, 1, true) then
    t.reset()
    local ok, err = xpcall(tests[name], debug.traceback)
    t.cleanup()
    if ok then
      io.stdout:write("  ok    " .. vim.fs.basename(file) .. " :: " .. name .. "\n")
    else
      failures = failures + 1
      io.stdout:write("  FAIL  " .. vim.fs.basename(file) .. " :: " .. name .. "\n" .. tostring(err) .. "\n")
    end
  end
end
os.exit(failures == 0 and 0 or 1)
