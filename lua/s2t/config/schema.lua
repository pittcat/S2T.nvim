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

  return errors
end

return M
