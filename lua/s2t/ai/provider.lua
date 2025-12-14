local deepseek = require("s2t.ai.deepseek")
local minimax = require("s2t.ai.minimax")

local M = {}

local default_provider = nil

local function is_available(provider)
  local cfg = require("s2t.config").get()
  if provider == "deepseek" then
    return cfg.deepseek and cfg.deepseek.enabled and cfg.deepseek.api_key and cfg.deepseek.api_key ~= ""
  elseif provider == "minimax" then
    return cfg.minimax and cfg.minimax.enabled and cfg.minimax.api_key and cfg.minimax.api_key ~= ""
  end
  return false
end

local function available_providers()
  local cfg = require("s2t.config").get()
  local list = {}
  if cfg.deepseek and cfg.deepseek.enabled and cfg.deepseek.api_key then
    table.insert(list, { key = "deepseek", name = "DeepSeek", description = "DeepSeek API" })
  end
  if cfg.minimax and cfg.minimax.enabled and cfg.minimax.api_key then
    table.insert(list, { key = "minimax", name = "MiniMax", description = "MiniMax API" })
  end
  return list
end

function M.set_default_provider(provider)
  default_provider = provider
end

function M.get_default_provider()
  if default_provider and is_available(default_provider) then
    return default_provider
  end
  local avail = available_providers()
  return avail[1] and avail[1].key or nil
end

function M.select_provider_interactive()
  local avail = available_providers()
  if #avail == 0 then
    require("s2t.ui.notify").error("No AI providers available. Configure DeepSeek or MiniMax in credentials.json")
    return nil
  end

  if default_provider and is_available(default_provider) then
    return default_provider
  end

  if #avail == 1 then
    return avail[1].key
  end

  local items = {}
  for _, p in ipairs(avail) do
    table.insert(items, string.format("%s (%s)", p.name, p.key))
  end

  local choice = nil
  vim.ui.select(items, { prompt = "Choose AI provider: " }, function(selected)
    if not selected then
      return
    end
    local key = selected:match("%((.-)%)")
    choice = key
  end)

  return choice
end

local function ensure_provider(provider)
  if provider == "deepseek" or provider == "minimax" then
    if not is_available(provider) then
      error(string.format("Provider '%s' is not available. Configure credentials and enable it.", provider))
    end
    return
  end
  error("Unknown provider: " .. tostring(provider))
end

function M.process_text(text, provider, options)
  local chosen = provider or M.get_default_provider()
  if not chosen then
    error("No AI providers available. Please configure DeepSeek or MiniMax in credentials.json")
  end
  ensure_provider(chosen)

  if chosen == "deepseek" then
    return deepseek.process_text(text, options)
  elseif chosen == "minimax" then
    return minimax.process_text(text, options)
  end

  error("Unsupported provider: " .. tostring(chosen))
end

return M
