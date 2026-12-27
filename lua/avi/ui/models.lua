-- Provider, model and effort choices.
local picker = require("avi.ui.picker")
local rpc = require("avi.rpc")
local M = {}

local default_choice, custom_choice = "Use CLI default", "Enter custom model…"
local claude_models = { "sonnet", "opus", "haiku", "fable" }
local efforts = {
  claude = { "low", "medium", "high", "xhigh", "max" },
  codex = { "none", "minimal", "low", "medium", "high", "xhigh" },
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

-- Ask for a model; callback(model, details), "" for the CLI's default.
function M.choose_model(provider, directory, callback)
  local function show(catalog)
    local choices, entries, default_model = { default_choice }, {}, nil
    for _, model in ipairs(catalog or {}) do
      if model.model and not entries[model.model] then
        entries[model.model] = model
        table.insert(choices, model.model)
        if model.isDefault then default_model = model end
      end
    end
    if provider == "claude" then vim.list_extend(choices, claude_models) end
    table.insert(choices, custom_choice)
    picker.open({
      title = "Model", items = choices, filter = false,
      on_choice = function(choice)
        if choice == custom_choice then
          picker.input({ prompt = "Model ID: " }, function(model)
            model = vim.trim(model)
            callback(model, entries[model])
          end)
        elseif choice == default_choice then
          callback("", default_model)
        else
          callback(choice, entries[choice])
        end
      end,
    })
  end
  if provider ~= "codex" or vim.fn.executable(vim.env.AVI_CODEX or "codex") ~= 1 then return show() end
  vim.api.nvim_echo({ { "Loading Codex models…", "Comment" } }, false, {})
  rpc.list_models(directory, function(models)
    vim.api.nvim_echo({}, false, {})
    show(models)
  end)
end

-- Ask for a model and effort; callback(model, effort).
function M.choose(provider, directory, callback)
  M.choose_model(provider, directory, function(model, details)
    M.choose_effort(provider, details, function(effort) callback(model, effort) end)
  end)
end

-- Ask for a provider, then model and effort; callback(provider, model, effort).
function M.choose_provider(directory, callback)
  picker.open({
    title = "Agent", items = { "claude", "codex" }, filter = false,
    on_choice = function(provider)
      M.choose(provider, directory, function(model, effort) callback(provider, model, effort) end)
    end,
  })
end

return M
