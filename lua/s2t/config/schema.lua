local M = {}

local function is_nonempty_string(value)
  return type(value) == "string" and value:gsub("%s+", "") ~= ""
end

function M.validate_config(cfg)
  local errors = {}

  if cfg.doubao then
    if cfg.doubao.app_key ~= nil and not is_nonempty_string(cfg.doubao.app_key) then
      table.insert(errors, "doubao.app_key must be a non-empty string")
    end
    if cfg.doubao.access_key ~= nil and not is_nonempty_string(cfg.doubao.access_key) then
      table.insert(errors, "doubao.access_key must be a non-empty string")
    end
    if cfg.doubao.secret_key ~= nil and not is_nonempty_string(cfg.doubao.secret_key) then
      table.insert(errors, "doubao.secret_key must be a non-empty string")
    end
  end

  if cfg.deepseek then
    if cfg.deepseek.api_key ~= nil and not is_nonempty_string(cfg.deepseek.api_key) then
      table.insert(errors, "deepseek.api_key must be a non-empty string")
    end
    if cfg.deepseek.base_url ~= nil and not is_nonempty_string(cfg.deepseek.base_url) then
      table.insert(errors, "deepseek.base_url must be a non-empty string")
    end
    if cfg.deepseek.model ~= nil and not is_nonempty_string(cfg.deepseek.model) then
      table.insert(errors, "deepseek.model must be a non-empty string")
    end
  end

  if cfg.minimax then
    if cfg.minimax.api_key ~= nil and not is_nonempty_string(cfg.minimax.api_key) then
      table.insert(errors, "minimax.api_key must be a non-empty string")
    end
    if cfg.minimax.base_url ~= nil and not is_nonempty_string(cfg.minimax.base_url) then
      table.insert(errors, "minimax.base_url must be a non-empty string")
    end
    if cfg.minimax.model ~= nil and not is_nonempty_string(cfg.minimax.model) then
      table.insert(errors, "minimax.model must be a non-empty string")
    end
  end

  if cfg.system_notify then
    if cfg.system_notify.backend ~= nil and not is_nonempty_string(cfg.system_notify.backend) then
      table.insert(errors, "system_notify.backend must be a non-empty string")
    end
    if cfg.system_notify.sound ~= nil and cfg.system_notify.sound ~= false and not is_nonempty_string(cfg.system_notify.sound) then
      table.insert(errors, "system_notify.sound must be a non-empty string or false")
    end
    if cfg.system_notify.title_prefix ~= nil and not is_nonempty_string(cfg.system_notify.title_prefix) then
      table.insert(errors, "system_notify.title_prefix must be a non-empty string")
    end
    if cfg.system_notify.voice ~= nil and cfg.system_notify.voice ~= "" and type(cfg.system_notify.voice) ~= "string" then
      table.insert(errors, "system_notify.voice must be a string")
    end
  end

  return errors
end

return M
