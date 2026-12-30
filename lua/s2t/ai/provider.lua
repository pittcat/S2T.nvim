local deepseek = require("s2t.ai.deepseek")

local M = {}

local default_provider = nil

local function is_agent_bin_available(agent_cfg)
  local bin = agent_cfg.bin or "s2t-agent"
  if type(bin) ~= "string" or bin == "" then
    return false
  end
  if bin:match("%.ts$") or bin:match("%.js$") then
    local bun = agent_cfg.bun_bin or "bun"
    return vim.fn.executable(bun) == 1
      and (vim.fn.filereadable(bin) == 1 or vim.fn.executable(bin) == 1)
  end
  return vim.fn.executable(bin) == 1
end

local function is_available(provider)
  local cfg = require("s2t.config").get()
  if provider == "deepseek" then
    return cfg.deepseek and cfg.deepseek.enabled and cfg.deepseek.api_key and cfg.deepseek.api_key ~= ""
  end
  if provider == "agent" then
    return cfg.agent ~= nil and cfg.agent.enabled == true and is_agent_bin_available(cfg.agent) or false
  end
  return false
end

M.is_available = is_available

local function available_providers()
  local cfg = require("s2t.config").get()
  local list = {}
  if cfg.deepseek and cfg.deepseek.enabled and cfg.deepseek.api_key then
    table.insert(list, { key = "deepseek", name = "DeepSeek", description = "DeepSeek API" })
  end
  if cfg.agent and cfg.agent.enabled then
    table.insert(list, { key = "agent", name = "s2t-agent", description = "s2t-agent JSONL polish CLI" })
  end
  return list
end

function M.available_providers()
  return available_providers()
end

function M.set_default_provider(provider)
  default_provider = provider
end

function M.get_default_provider()
  if default_provider and is_available(default_provider) then
    return default_provider
  end
  local cfg = require("s2t.config").get()
  local configured = cfg.ai and cfg.ai.provider or nil
  if configured and is_available(configured) then
    return configured
  end
  local avail = available_providers()
  return avail[1] and avail[1].key or nil
end

function M.select_provider_interactive()
  local avail = available_providers()
  if #avail == 0 then
    require("s2t.ui.notify").error("No AI providers available. Configure DeepSeek in credentials.json")
    return nil
  end

  if default_provider and is_available(default_provider) then
    return default_provider
  end

  local cfg = require("s2t.config").get()
  local configured = cfg.ai and cfg.ai.provider or nil
  if configured and is_available(configured) then
    return configured
  end

  if #avail == 1 then
    return avail[1].key
  end

  if is_available("deepseek") then
    return "deepseek"
  end
  return avail[1].key
end

local function ensure_provider(provider)
  if provider == "deepseek" or provider == "agent" then
    if not is_available(provider) then
      error(string.format("Provider '%s' is not available. Configure credentials/bin and enable it.", provider))
    end
    return
  end
  error("Unknown provider: " .. tostring(provider))
end

function M.process_text(text, provider, options)
  local chosen = provider or M.get_default_provider()
  if not chosen then
    error("No AI providers available. Please configure DeepSeek in credentials.json")
  end
  ensure_provider(chosen)

  if chosen == "deepseek" then
    return deepseek.process_text(text, options)
  end

  if chosen == "agent" then
    return require("s2t.ai.agent").process_text(text, options)
  end

  error("Unsupported provider: " .. tostring(chosen))
end

return M
