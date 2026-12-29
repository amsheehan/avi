-- The slash command menu and the suggested prompt, driven by real keystrokes
-- in a second Neovim.
local t = require("helpers")
local T = {}

local function start()
  local repo = t.repo()
  vim.env.AVI_SOCKET = "avi-slash-test-" .. vim.fn.getpid()
  t.defer(function() require("avi.tmux").run({ "kill-server" }) end)
  t.write(vim.env.AVI_CONFIG, vim.json.encode({ dev_autostart = false, notify = false }))
  local job = vim.fn.jobstart({ vim.v.progpath, "--embed", "--headless", "-u", "NONE" }, {
    rpc = true,
    env = {
      AVI_INPROCESS = "1", AVI_WORKSPACE = repo, FAKE_CLAUDE_DIR = t.tmp(),
      AVI_CLAUDE = vim.env.AVI_ROOT .. "/tests/bin/claude", AVI_CODEX = vim.env.AVI_ROOT .. "/tests/bin/codex",
      AVI_GEMINI = vim.env.AVI_ROOT .. "/tests/bin/agy",
    },
  })
  t.defer(function() vim.fn.jobstop(job) end)
  local child = {}
  function child.lua(code) return vim.rpcrequest(job, "nvim_exec_lua", code, {}) end
  function child.type(keys)
    vim.rpcrequest(job, "nvim_input", keys)
    vim.wait(60)
  end
  function child.screen()
    return child.lua([[
      vim.cmd.redraw()
      local rows = {}
      for row = 1, vim.o.lines do
        local cells = {}
        for col = 1, vim.o.columns do cells[col] = vim.fn.screenstring(row, col) end
        rows[row] = table.concat(cells)
      end
      return table.concat(rows, "\n")
    ]])
  end
  function child.composer()
    return child.lua([[return table.concat(vim.api.nvim_buf_get_lines(require("avi.ui.chat").active().composer, 0, -1, false), "\n")]])
  end
  function child.shows(pattern, message)
    t.wait(function() return child.screen():find(pattern) end, 5000, message or ("the screen never showed " .. pattern))
  end
  function child.hides(pattern, message)
    t.wait(function() return not child.screen():find(pattern) end, 5000, message or ("the screen still shows " .. pattern))
  end
  child.lua([[
    vim.o.columns, vim.o.lines = 120, 40
    vim.opt.runtimepath:prepend(vim.env.AVI_ROOT)
    require("avi").setup()
  ]])
  vim.wait(100)
  child.lua([[require("avi").new_session()]])
  vim.wait(100)
  return child
end

function T.typing_a_slash_lists_the_commands_and_narrows_them()
  local child = start()
  child.type("/")
  child.shows("/model +Pick")
  child.shows("/effort +Pick")
  child.shows("INSERT", "the menu leaves the composer's status line visible")
  t.ok(not child.screen():find("/clear", 1, true), "a draft has nothing to clear")
  child.type("e")
  child.hides("/model")
  child.shows("/effort +Pick")
  child.type("x")
  child.hides("/effort")
  child.type("<BS>")
  child.shows("/effort +Pick")
  child.type("<Esc>")
  child.hides("/effort")
end

function T.a_slash_inside_a_prompt_shows_no_menu()
  local child = start()
  child.type("look at /")
  child.shows("look at /")
  t.ok(not child.screen():find("/effort", 1, true))
end

function T.tab_completes_the_highlighted_command()
  local child = start()
  child.type("/e")
  child.shows("/effort +Pick")
  child.type("<Tab>")
  t.eq("/effort", child.composer())
  child.type("<CR>")
  child.shows(" Effort ")
  t.eq("", child.composer())
end

function T.tab_still_inserts_a_tab_without_a_menu()
  local child = start()
  child.type("a<Tab>b")
  t.eq("a\tb", child.composer())
end

function T.arrows_move_through_the_menu_and_enter_runs_the_command()
  local child = start()
  child.type("/")
  child.shows("/effort +Pick")
  child.type("<Down><CR>")
  child.shows(" Effort ")
  child.hides("/model")
  t.eq("", child.composer())
end

function T.model_switches_to_another_agents_model_from_the_keyboard()
  local child = start()
  child.type("/mo<CR>")
  child.shows("codex +gpt%-fake")
  child.shows("claude +opus")
  child.type("fake")
  child.hides("claude +opus")
  child.type("<CR>")
  child.shows("codex gpt%-fake")
end

function T.the_palette_signs_in_to_any_agent()
  local child = start()
  child.lua([[vim.fn.termopen = function(command) _G.ran = command return 1 end]])
  child.type("<Esc><C-p>")
  child.type("Sign in to")
  child.shows("Sign in to an agent")
  child.type("<CR>")
  child.shows("Gemini")
  t.ok(not child.screen():find("GitHub", 1, true), "GitHub is for cloud machines")
  child.type("<CR>")
  t.wait(function() return child.lua("return _G.ran ~= nil") end, 3000)
  t.eq({ vim.env.AVI_ROOT .. "/tests/bin/claude", "auth", "login" }, child.lua("return _G.ran"))
end

function T.clear_is_offered_once_the_session_exists()
  local child = start()
  child.type("ECHO one<CR>")
  child.shows("PROMPT%[")
  child.type("<Esc>i/c")
  child.shows("/clear +Start")
end

function T.a_suggested_prompt_is_a_placeholder_that_tab_accepts()
  local child = start()
  child.type("SUGGEST<CR>")
  child.shows("write tests for it")
  t.eq("", child.composer(), "it is not typed text")
  child.type("<CR>")
  child.shows("write tests for it")
  child.type("ia")
  child.hides("write tests for it")
  child.type("<BS>")
  child.shows("write tests for it")
  child.type("<Tab>")
  t.eq("write tests for it", child.composer())
  child.type(" too")
  t.eq("write tests for it too", child.composer(), "the cursor is after the accepted text")
end

function T.tab_accepts_a_suggested_prompt_in_normal_mode()
  local child = start()
  child.type("SUGGEST<CR>")
  child.shows("write tests for it")
  child.type("<Esc><Tab>")
  t.eq("write tests for it", child.composer())
end

return T
