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
  t.write(dir .. "/running-avi-finch", "")
  local ok, why = browser.open("avi-finch")
  t.eq(false, ok)
  t.eq("The shared browser is already open.", why)
end

function T.open_says_what_is_missing()
  setup()
  vim.env.FAKE_OPEN_EXIT = "1"
  local ok, why = browser.open("avi-finch")
  t.eq(false, ok)
  t.match("Could not open a Ghostty window: Unable to find application", why)
  vim.env.AVI_KB = "/nonexistent/kb"
  ok, why = browser.open("avi-finch")
  t.eq(false, ok)
  t.eq("The shared browser needs kittybrowser. Install it with: brew install graiz/tap/kittybrowser", why)
end

function T.the_agent_is_told_the_name_and_how_to_open_the_window()
  setup()
  local text = browser.instructions("avi-finch")
  t.match("kb ctl %-i avi%-finch", text)
  t.match("%-na Ghostty %-%-args %-e .*kb %-%-name avi%-finch", text)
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

function T.on_a_cloud_machine_the_agent_starts_a_hidden_browser()
  setup()
  vim.env.AVI_CLOUD = "1"
  t.defer(function() vim.env.AVI_CLOUD = nil end)
  local text = browser.instructions("avi-finch")
  t.match("kb %-%-headless %-%-name avi%-finch <url>", text)
  t.ok(not text:find("Ghostty", 1, true))
  t.match("press O", text)
end

function T.only_plain_names_and_web_addresses_are_valid()
  t.ok(browser.valid("avi-finch"))
  t.ok(browser.valid("avi-finch-2", "http://localhost:3000/a?b=c"))
  t.ok(browser.valid("avi-finch", ""))
  for _, name in ipairs({ "finch", "avi-", "avi-Finch", "avi-a b", "avi-a;b", "avi-" .. ("x"):rep(40), "avi-a\n" }) do
    t.ok(not browser.valid(name), name)
  end
  for _, url in ipairs({ "file:///etc/passwd", "javascript:1", "http://a b", "http://a;b", "http://a\27]", "-e" }) do
    t.ok(not browser.valid("avi-finch", url), url)
  end
end

function T.state_tells_hidden_from_shown()
  local dir = setup()
  t.eq(nil, browser.state("avi-finch"))
  t.write(dir .. "/list", "avi-finch\thttps://example.com/\tnone (headless; it quits after 10 minutes without a command)\tavi-finch\n")
  t.eq("hidden", browser.state("avi-finch"))
  t.write(dir .. "/list", "avi-finch-2\thttps://a/\t\tavi-finch-2\navi-finch\thttps://example.com/\t\tavi-finch\n")
  t.eq("shown", browser.state("avi-finch"))
  t.eq(nil, browser.state("avi-fin"))
end

function T.the_request_is_one_escape_sequence()
  t.eq("\27]7770;avi-browser;avi-finch;http://localhost:3000\27\\", browser.request("avi-finch", "http://localhost:3000"))
  t.eq("\27]7770;avi-browser;avi-finch;\27\\", browser.request("avi-finch"))
end

function T.only_a_whole_valid_request_is_parsed()
  t.eq({ "avi-finch", "http://localhost:3000" }, { browser.parse_request("\27]7770;avi-browser;avi-finch;http://localhost:3000") })
  t.eq({ "avi-finch", "" }, { browser.parse_request(browser.request("avi-finch")) })
  for _, bad in ipairs({
    "\27]52;c;aGk=", "\27]7770;avi-browser;avi-finch", "\27]7770;avi-browser;avi-a b;",
    "\27]7770;avi-browser;avi-finch;file:///etc/passwd", "\27]7770;avi-browser;avi-finch;http://a;extra",
    "\27]7770;other;avi-finch;", "x\27]7770;avi-browser;avi-finch;",
  }) do
    t.eq(nil, (browser.parse_request(bad)), vim.inspect(bad))
  end
end

function T.the_cloud_window_runs_avi_cloud_browser_in_the_projects_directory()
  setup()
  t.eq({ vim.env.AVI_OPEN, "-na", "Ghostty", "--args", "--working-directory=/tmp/my app", "-e",
    vim.env.AVI_ROOT .. "/avi", "cloud", "browser", "avi-finch", "http://localhost:3000" },
    browser.cloud_window_command("/tmp/my app", "avi-finch", "http://localhost:3000"))
  local bare = browser.cloud_window_command("/tmp/app", "avi-finch")
  t.eq("avi-finch", bare[#bare])
end

function T.forget_does_nothing_without_a_profile()
  local dir = setup()
  browser.forget("avi-finch")
  vim.wait(200)
  t.eq(nil, vim.uv.fs_stat(dir .. "/kb.log"))
end

return T
