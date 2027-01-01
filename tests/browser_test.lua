-- The shared browser, against stand-ins for `kb` and `open`.
local t = require("helpers")
local browser = require("avi.browser")
local T = {}

local function setup()
  local dir = t.tmp()
  vim.env.AVI_KB = vim.env.AVI_ROOT .. "/tests/bin/kb"
  vim.env.AVI_OPEN = vim.env.AVI_ROOT .. "/tests/bin/open"
  vim.env.FAKE_KB_DIR = dir
  t.defer(function() vim.env.FAKE_OPEN_EXIT = nil end)
  return dir
end

function T.names_are_ones_kb_accepts()
  t.eq("avi-finch", browser.name("finch"))
  t.eq("avi-finch-2", browser.name("finch-2"))
  local odd = browser.name("Some.Odd Id " .. ("x"):rep(40))
  t.ok(#odd <= 32 and odd:match("^[a-z][a-z0-9_-]*$") ~= nil, odd)
end

function T.the_window_command_runs_kb_in_ghostty()
  setup()
  t.eq({ vim.env.AVI_OPEN, "-na", "Ghostty", "--args", "-e", vim.env.AVI_KB, "--name", "avi-finch", "http://localhost:3000" },
    browser.window_command("avi-finch", "http://localhost:3000"))
  local bare = browser.window_command("avi-finch")
  t.eq("avi-finch", bare[#bare])
  local odd = browser.window_command("avi-finch", "file:///etc/passwd")
  t.eq("avi-finch", odd[#odd], "only web addresses are passed on")
end

function T.open_starts_a_window_once()
  local dir = setup()
  t.eq(true, (browser.open("avi-finch", "http://localhost:3000")))
  t.match("%-na Ghostty %-%-args %-e .*kb %-%-name avi%-finch http://localhost:3000", t.read(dir .. "/open.log"))
  local first_launch = t.read(dir .. "/open.log")
  local ok, why = browser.open("avi-finch")
  t.eq(false, ok, "a second request arrives before kb answers status")
  t.eq("The shared browser is opening.", why)
  t.eq(first_launch, t.read(dir .. "/open.log"), "Ghostty was launched only once")
  t.eq(true, (browser.open("avi-lark")), "another workspace can open its own window")

  t.write(dir .. "/running-avi-finch", "")
  ok, why = browser.open("avi-finch")
  t.eq(false, ok)
  t.eq("The shared browser is already open.", why)
  os.remove(dir .. "/running-avi-finch")
  t.eq(true, (browser.open("avi-finch")), "once kb has run and quit it can be opened again")
end

function T.open_says_what_is_missing()
  setup()
  vim.env.FAKE_OPEN_EXIT = "1"
  local ok, why = browser.open("avi-wren")
  t.eq(false, ok)
  t.match("Could not open a Ghostty window: Unable to find application", why)
  vim.env.FAKE_OPEN_EXIT = "0"
  t.eq(true, (browser.open("avi-wren")), "a failed open can be retried immediately")
  vim.env.AVI_KB = "/nonexistent/kb"
  ok, why = browser.open("avi-wren")
  t.eq(false, ok)
  t.eq("The shared browser needs kittybrowser. Install it with: brew install graiz/tap/kittybrowser", why)
end

function T.open_refuses_an_address_it_would_not_pass_on()
  local dir = setup()
  for _, url in ipairs({ "localhost:3000", "/tmp/report.html" }) do
    local ok, why = browser.open("avi-robin", url)
    t.eq(false, ok)
    t.match("must start with http", why)
  end
  t.eq(nil, vim.uv.fs_stat(dir .. "/open.log"), "no window opens without the page")
end

function T.the_agent_is_told_the_name_and_how_to_open_the_window()
  setup()
  t.stub_os("Darwin")
  local text = browser.instructions("finch")
  t.match("kb ctl %-i avi%-finch", text)
  local command = vim.fn.shellescape(vim.env.AVI_ROOT .. "/avi") .. " browser " .. vim.fn.shellescape("finch")
  t.ok(text:find(command .. " <url>", 1, true), "agents use the same launcher as O")
end

function T.forget_stops_the_browser_and_removes_its_logins()
  local dir = setup()
  local profile = vim.env.AVI_KB_DIR .. "/profiles/avi-finch"
  vim.fn.mkdir(profile, "p")
  t.write(dir .. "/running-avi-finch", "")
  browser.forget("avi-finch")
  t.wait(function() return vim.uv.fs_stat(profile) == nil end)
  t.match("ctl %-i avi%-finch quit", t.read(dir .. "/kb.log"))
end

function T.forget_waits_for_the_browser_to_finish_writing()
  local dir = setup()
  vim.env.FAKE_KB_SLOW_QUIT = "1"
  t.defer(function() vim.env.FAKE_KB_SLOW_QUIT = nil end)
  local profile = vim.env.AVI_KB_DIR .. "/profiles/avi-finch"
  vim.fn.mkdir(profile, "p")
  t.write(dir .. "/running-avi-finch", "")
  browser.forget("avi-finch")
  vim.wait(2000)
  t.eq(nil, vim.uv.fs_stat(profile), "what the browser wrote while quitting is gone too")
end

function T.tests_keep_out_of_the_real_profiles()
  t.ok(vim.env.AVI_KB_DIR and not vim.startswith(vim.env.AVI_KB_DIR, vim.env.HOME .. "/.kittybrowser"))
  local profile = vim.env.AVI_KB_DIR .. "/profiles/avi-finch"
  vim.fn.mkdir(profile, "p")
  browser.forget("avi-finch")
  t.wait(function() return vim.uv.fs_stat(profile) == nil end, 2000, "forget looked somewhere else")
end

function T.forget_does_nothing_without_a_profile()
  local dir = setup()
  browser.forget("avi-finch")
  vim.wait(200)
  t.eq(nil, vim.uv.fs_stat(dir .. "/kb.log"))
end

return T
