-- Provider, model and effort choices.
local picker = require("avi.ui.picker")
local rpc = require("avi.rpc")
local common = require("avi.provider.common")
local util = require("avi.util")
local M = {}

local default_choice, custom_choice = "Use CLI default", "Enter custom model…"
local claude_models = { "sonnet", "opus", "haiku", "fable" }
local efforts = {
  claude = { "low", "medium", "high", "xhigh", "max" },
  codex = { "none", "minimal", "low", "medium", "high", "xhigh" },
  gemini = { "low", "medium", "high", "xhigh" },
}

function M.is_effort(provider, effort)
  return vim.tbl_contains(efforts[provider] or {}, effort)
end

-- Ask for an effort; callback(effort), "" for the CLI's default. `details` is
-- the model's catalog entry, when known.
function M.choose_effort(provider, details, callback)
  local choices = { default_choice }
  if details and details.supportedReasoningEfforts then
    for _, effort in ipairs(details.supportedReasoningEfforts) do table.insert(choices, effort.reasoningEffort) end
  else
    vim.list_extend(choices, efforts[provider] or {})
  end
  picker.open({
    title = "Effort", items = choices, filter = false,
    on_choice = function(effort) callback(effort == default_choice and "" or effort) end,
  })
end

local function installed(provider)
  return vim.fn.executable(common.command(provider)) == 1
end

-- The installed agents, and `current` even when it is not.
function M.available(current)
  return vim.tbl_filter(function(provider) return provider == current or installed(provider) end, { "claude", "codex", "gemini" })
end

-- "gpt-6.3-astra" is version 6.3 of "gpt--astra"; nil for a name without a version.
local function version_of(name)
  local version = name:match("%d[%d.]*")
  return version and vim.version.parse(version), (name:gsub("%d[%d.]*", "", 1))
end

-- The catalog without the models that have a newer version in it.
local function latest(catalog)
  local newest = {}
  for _, model in ipairs(catalog) do
    local version, family = version_of(model.model or "")
    if version and (not newest[family] or version > newest[family]) then newest[family] = version end
  end
  return vim.tbl_filter(function(model)
    local version, family = version_of(model.model or "")
    return not version or version == newest[family]
  end, catalog)
end

-- Gemini's models. `agy models` lists each once per effort, as in
-- "gemini-4-hydrogen-low": gather those into the shape of Codex's catalog.
local function list_gemini(callback)
  util.exec({ common.command("gemini"), "models" }, { timeout = 10000 }, function(result)
    local catalog, known = {}, {}
    for line in result.stdout:gmatch("[^\n]+") do
      local id = line:match("^(%S+)\t")
      local name, effort = (id or ""):match("^(.+)%-(%l+)$")
      if not vim.tbl_contains(efforts.gemini, effort) then name, effort = id, nil end
      if name and not known[name] then
        known[name] = { model = name, supportedReasoningEfforts = effort and {} }
        catalog[#catalog + 1] = known[name]
      end
      if effort then table.insert(known[name].supportedReasoningEfforts, { reasoningEffort = effort }) end
    end
    for _, model in ipairs(catalog) do
      table.sort(model.supportedReasoningEfforts or {}, function(a, b)
        return vim.fn.index(efforts.gemini, a.reasoningEffort) < vim.fn.index(efforts.gemini, b.reasoningEffort)
      end)
    end
    callback(catalog)
  end)
end

-- Ask for a model of one of `providers`; callback(provider, model, details),
-- model "" for the CLI's default.
function M.choose_model(providers, directory, callback)
  local several = #providers > 1
  local catalogs = {}
  local function show()
    local items = {}
    for _, provider in ipairs(providers) do
      local default, seen = { provider = provider, model = "", label = default_choice }, {}
      items[#items + 1] = default
      local catalog = catalogs[provider] or {}
      for _, model in ipairs(latest(catalog)) do
        if model.model and not seen[model.model] then
          seen[model.model] = true
          items[#items + 1] = { provider = provider, model = model.model, label = model.model, details = model }
        end
      end
      for _, model in ipairs(catalog) do
        if model.isDefault then default.details = model end
      end
      for _, model in ipairs(provider == "claude" and claude_models or {}) do
        items[#items + 1] = { provider = provider, model = model, label = model }
      end
      items[#items + 1] = { provider = provider, label = custom_choice }
    end
    picker.open({
      title = "Model", items = items, filter = several,
      format = function(item) return several and string.format("%-6s  %s", item.provider, item.label) or item.label end,
      on_choice = function(choice)
        if choice.model then return callback(choice.provider, choice.model, choice.details) end
        picker.input({ prompt = "Model ID: " }, function(model)
          model = vim.trim(model)
          -- An older version is not listed, but its efforts are still known.
          local known = vim.tbl_filter(function(entry) return entry.model == model end, catalogs[choice.provider] or {})[1]
          callback(choice.provider, model, known)
        end)
      end,
    })
  end
  local loaders = {
    codex = function(done) rpc.list_models(directory, done) end,
    gemini = list_gemini,
  }
  local wanted = vim.tbl_filter(function(provider) return loaders[provider] and installed(provider) end, providers)
  local waiting = #wanted
  if waiting == 0 then return show() end
  vim.api.nvim_echo({ { "Loading models…", "Comment" } }, false, {})
  for _, provider in ipairs(wanted) do
    loaders[provider](function(catalog)
      catalogs[provider], waiting = catalog, waiting - 1
      if waiting > 0 then return end
      vim.api.nvim_echo({}, false, {})
      show()
    end)
  end
end

-- Ask for a model and effort; callback(model, effort).
function M.choose(provider, directory, callback)
  M.choose_model({ provider }, directory, function(_, model, details)
    M.choose_effort(provider, details, function(effort) callback(model, effort) end)
  end)
end

-- Ask for a provider, then model and effort; callback(provider, model, effort).
function M.choose_provider(directory, callback)
  picker.open({
    title = "Agent", items = { "claude", "codex", "gemini" }, filter = false,
    on_choice = function(provider)
      M.choose(provider, directory, function(model, effort) callback(provider, model, effort) end)
    end,
  })
end

return M
