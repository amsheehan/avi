-- Colour and timing for the animations. Everything is worked out from the
-- clock, so a late frame skips ahead instead of slowing things down, and
-- animations are painted as highlights: the text under them never changes.
local M = {}

M.enabled = true
M.now = vim.uv.now
M.namespace = vim.api.nvim_create_namespace("avi-motion")
M.glow_time = 1600 -- how long a glow takes to fade, in milliseconds

local steps = 8    -- shades between a colour and where it is heading
local groups = {}  -- highlight groups made so far, by name
local glows = {}   -- key -> { started, group }

function M.setup(enabled)
  M.enabled = enabled
  groups, glows = {}, {}
  vim.api.nvim_create_autocmd("ColorScheme", {
    group = vim.api.nvim_create_augroup("avi-motion", {}),
    callback = function() groups = {} end,
  })
end

local function color(group, field)
  return vim.api.nvim_get_hl(0, { name = group, link = false })[field]
end

local function background()
  return color("Normal", "bg") or (vim.o.background == "light" and 0xffffff or 0)
end

local function blend(from, to, amount)
  local mixed = 0
  for _, unit in ipairs({ 0x10000, 0x100, 1 }) do
    local a, b = math.floor(from / unit) % 256, math.floor(to / unit) % 256
    mixed = mixed + math.floor(a + (b - a) * amount + 0.5) * unit
  end
  return mixed
end

local function define(name, make)
  if not groups[name] then
    vim.api.nvim_set_hl(0, name, make())
    groups[name] = true
  end
  return name
end

-- `group` with its text moved `amount` (0 to 1) toward the background ("dim")
-- or away from it ("bright").
function M.tint(group, toward, amount)
  local step = math.floor(amount * steps + 0.5)
  if step <= 0 then return group end
  return define("AviTint" .. group .. toward .. step, function()
    local target = toward == "dim" and background() or (vim.o.background == "light" and 0 or 0xffffff)
    return { fg = blend(color(group, "fg") or color("Normal", "fg") or 0x808080, target, step / steps) }
  end)
end

-- Light up whatever draws `key` in the colour of `group`, once.
function M.flash(key, group)
  if M.enabled then glows[key] = { started = M.now(), group = group } end
end

-- The background highlight for `key` right now, or nil.
function M.glow(key)
  local glow = glows[key]
  local left = glow and 1 - (M.now() - glow.started) / M.glow_time or 0
  if left <= 0 then return nil end
  local step = math.ceil(left * steps)
  return define("AviGlow" .. glow.group .. step, function()
    local ground = background()
    return { bg = blend(ground, color(glow.group, "fg") or ground, 0.28 * step / steps) }
  end)
end

-- Whether anything glows, or did until just now and needs clearing.
function M.glowing()
  local any = next(glows) ~= nil
  for key, glow in pairs(glows) do
    if M.now() - glow.started >= M.glow_time then glows[key] = nil end
  end
  return any
end

-- One of `frames`, each shown for `time` milliseconds.
function M.frame(frames, time)
  return frames[math.floor(M.now() / time) % #frames + 1]
end

M.spinner = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }
local turning = { "◐", "◓", "◑", "◒" }

function M.icon(buffer, line, column, group, frames, time)
  pcall(vim.api.nvim_buf_set_extmark, buffer, M.namespace, line, column, {
    virt_text = { { M.frame(frames, time), group } }, virt_text_pos = "overlay", priority = 200,
  })
end

-- A band of light passing over `text`, with a turning icon before it.
-- sweep: { icon = column, from = column, text, group }.
function M.sweep(buffer, line, sweep)
  M.icon(buffer, line, sweep.icon, sweep.group, turning, 180)
  local starts = vim.str_utf_pos(sweep.text)
  local band = 6
  local head = (M.now() % 1800) / 1800 * (#starts + 3 * band) - band
  for index, start in ipairs(starts) do
    local light = math.max(0, 1 - math.abs(index - head) / band)
    pcall(vim.api.nvim_buf_set_extmark, buffer, M.namespace, line, sweep.from + start - 1, {
      end_col = sweep.from + (starts[index + 1] or #sweep.text + 1) - 1,
      hl_group = M.tint(sweep.group, "dim", 0.45 * (1 - light)), priority = 200,
    })
  end
end

return M
