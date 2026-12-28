local t = require("helpers")
local motion = require("avi.ui.motion")
local render = require("avi.ui.render")
local T = {}

local function at(time) motion.now = function() return time end end

local function setup(enabled)
  t.defer(function() motion.now = vim.uv.now end)
  render.setup_highlights()
  motion.setup(enabled)
  at(1000)
end

function T.a_glow_fades_and_ends()
  setup(true)
  motion.flash("row", "AviOk")
  local first = t.ok(motion.glow("row"))
  at(1000 + motion.glow_time / 2)
  local second = t.ok(motion.glow("row"))
  t.ok(first ~= second, "it fades")
  t.ok(vim.api.nvim_get_hl(0, { name = first }).bg, "it colours the background")
  t.eq(nil, motion.glow("other"))
  at(1000 + motion.glow_time)
  t.eq(nil, motion.glow("row"))
  t.ok(motion.glowing(), "one more redraw, to clear the last of it")
  t.ok(not motion.glowing())
end

function T.nothing_glows_when_turned_off()
  setup(false)
  motion.flash("row", "AviOk")
  t.eq(nil, motion.glow("row"))
  t.ok(not motion.glowing())
end

function T.a_tint_moves_a_colour_toward_the_background()
  setup(true)
  vim.api.nvim_set_hl(0, "Normal", { fg = "#ffffff", bg = "#000000" })
  vim.api.nvim_set_hl(0, "AviInfo", { fg = "#808080" })
  t.eq("AviInfo", motion.tint("AviInfo", "dim", 0))
  t.eq(0x404040, vim.api.nvim_get_hl(0, { name = motion.tint("AviInfo", "dim", 0.5) }).fg)
  t.eq(0xc0c0c0, vim.api.nvim_get_hl(0, { name = motion.tint("AviInfo", "bright", 0.5) }).fg)
end

function T.a_meter_shows_a_little_as_soon_as_there_is_something()
  t.eq({ "", "▱▱▱▱▱" }, { render.meter(0, 5) })
  t.eq({ "▰", "▱▱▱▱" }, { render.meter(0.01, 5) })
  t.eq({ "▰▰▰▰", "▱" }, { render.meter(0.99, 5) }, "full only when it is full")
  t.eq({ "▰▰▰▰▰", "" }, { render.meter(1, 5) })
end

function T.tasks_show_how_many_are_done()
  local footer = render.footer({ session = { agent = "active", provider = "claude" }, now = 0, todos = {
    { text = "a", status = "completed" }, { text = "b", status = "in_progress" },
  } })
  t.eq("  Tasks  ▰▰▰▰▱▱▱▱ 1/2", footer.lines[1])
end

return T
