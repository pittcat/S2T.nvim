local M = {}

local function is_nonempty_string(value)
  return type(value) == "string" and value:gsub("%s+", "") ~= ""
end

function M.validate_config(cfg)
  local errors = {}

  if cfg.doubao then
    -- 新版 REST API 的 api_key
    if cfg.doubao.api_key ~= nil and not is_nonempty_string(cfg.doubao.api_key) then
      table.insert(errors, "doubao.api_key must be a non-empty string")
    end
    -- 旧版 WebSocket API 的 app_key 和 access_key（保留向后兼容）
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


  if cfg.output and cfg.output.cmux then
    local cmux = cfg.output.cmux
    if cmux.enabled ~= nil and type(cmux.enabled) ~= "boolean" then
      table.insert(errors, "output.cmux.enabled must be a boolean")
    end
    if cmux.cli ~= nil and not is_nonempty_string(cmux.cli) then
      table.insert(errors, "output.cmux.cli must be a non-empty string")
    end
    if cmux.dispatch_timeout_ms ~= nil
      and (type(cmux.dispatch_timeout_ms) ~= "number" or cmux.dispatch_timeout_ms <= 0) then
      table.insert(errors, "output.cmux.dispatch_timeout_ms must be a positive number")
    end
    if cmux.claude_receiver ~= nil then
      if type(cmux.claude_receiver) ~= "table" then
        table.insert(errors, "output.cmux.claude_receiver must be a table")
      else
        local cr = cmux.claude_receiver
        for _, key in ipairs({ "url", "token", "state_file" }) do
          if cr[key] ~= nil and (type(cr[key]) ~= "string" or cr[key] == "") then
            table.insert(errors, "output.cmux.claude_receiver." .. key .. " must be a non-empty string")
          end
        end
        if cr.timeout_ms ~= nil and (type(cr.timeout_ms) ~= "number" or cr.timeout_ms <= 0) then
          table.insert(errors, "output.cmux.claude_receiver.timeout_ms must be a positive number")
        end
      end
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
