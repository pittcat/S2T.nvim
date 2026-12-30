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


  if cfg.output and cfg.output.target_scope ~= nil then
    if type(cfg.output.target_scope) ~= "string"
      or (cfg.output.target_scope ~= "context" and cfg.output.target_scope ~= "all") then
      table.insert(errors, "output.target_scope must be 'context' or 'all'")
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
    if cmux.agent_extensions ~= nil then
      if type(cmux.agent_extensions) ~= "table" then
        table.insert(errors, "output.cmux.agent_extensions must be a table")
      else
        local ae = cmux.agent_extensions
        for _, key in ipairs({ "pi_cli", "omp_cli", "pi_dir", "omp_dir" }) do
          if ae[key] ~= nil and (type(ae[key]) ~= "string" or ae[key] == "") then
            table.insert(errors, "output.cmux.agent_extensions." .. key .. " must be a non-empty string")
          end
        end
      end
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
        if cr.compatibility ~= nil and cr.compatibility ~= "strict" and cr.compatibility ~= "legacy" then
          table.insert(errors, "output.cmux.claude_receiver.compatibility must be 'strict' or 'legacy'")
        end
        if cr.backend ~= nil and cr.backend ~= "python" and cr.backend ~= "go" then
          table.insert(errors, "output.cmux.claude_receiver.backend must be 'python' or 'go'")
        end
        for _, key in ipairs({ "fallback_to_python", "auto_start" }) do
          if cr[key] ~= nil and type(cr[key]) ~= "boolean" then
            table.insert(errors, "output.cmux.claude_receiver." .. key .. " must be a boolean")
          end
        end
        for _, key in ipairs({ "start_timeout_ms", "probe_timeout_ms", "status_timeout_ms" }) do
          if cr[key] ~= nil and (type(cr[key]) ~= "number" or cr[key] <= 0) then
            table.insert(errors, "output.cmux.claude_receiver." .. key .. " must be a positive number")
          end
        end
        for _, key in ipairs({ "hub_script", "go_binary", "claude_config_dir", "claude_cli", "marketplace_dir" }) do
          if cr[key] ~= nil and (type(cr[key]) ~= "string" or cr[key] == "") then
            table.insert(errors, "output.cmux.claude_receiver." .. key .. " must be a non-empty string")
          end
        end
      end
    end
  end

  if cfg.output and cfg.output.tmux ~= nil then
    local tmux = cfg.output.tmux
    if type(tmux) ~= "table" then
      table.insert(errors, "output.tmux must be a table")
    else
      for _, key in ipairs({ "enabled", "local_enabled" }) do
        if tmux[key] ~= nil and type(tmux[key]) ~= "boolean" then
          table.insert(errors, "output.tmux." .. key .. " must be a boolean")
        end
      end
      if tmux.socket ~= nil and (type(tmux.socket) ~= "string" or tmux.socket == ""
        or tmux.socket:find("[%s%c]")) then
        table.insert(errors, "output.tmux.socket must be a non-empty string without whitespace or control characters")
      end
      if tmux.dispatch_timeout_ms ~= nil
        and (type(tmux.dispatch_timeout_ms) ~= "number" or tmux.dispatch_timeout_ms <= 0) then
        table.insert(errors, "output.tmux.dispatch_timeout_ms must be a positive number")
      end
      if tmux.hosts ~= nil then
        if type(tmux.hosts) ~= "table" then
          table.insert(errors, "output.tmux.hosts must be a table")
        else
          for i, host in ipairs(tmux.hosts) do
            local prefix = "output.tmux.hosts[" .. tostring(i) .. "]"
            if type(host) ~= "table" then
              table.insert(errors, prefix .. " must be a table")
            else
              if type(host.ssh) ~= "string" or host.ssh == ""
                or host.ssh:sub(1, 1) == "-"
                or host.ssh:find("[%s%c]") ~= nil
                or not host.ssh:match("^[%w][%w%._@:%-]*$") then
                table.insert(errors, prefix .. ".ssh must be a safe SSH alias (no option prefix, whitespace or control characters)")
              end
              if host.alias ~= nil and (type(host.alias) ~= "string" or host.alias == ""
                or host.alias:find("[%c]")) then
                table.insert(errors, prefix .. ".alias must be a string without control characters")
              end
              if host.socket ~= nil and (type(host.socket) ~= "string" or host.socket == ""
                or host.socket:find("[%s%c]")) then
                table.insert(errors, prefix .. ".socket must be a non-empty string without whitespace or control characters")
              end
              if host.dispatch_timeout_ms ~= nil
                and (type(host.dispatch_timeout_ms) ~= "number" or host.dispatch_timeout_ms <= 0) then
                table.insert(errors, prefix .. ".dispatch_timeout_ms must be a positive number")
              end
            end
          end
        end
      end
    end
  end

  if cfg.memory ~= nil then
    if type(cfg.memory) ~= "table" then
      table.insert(errors, "memory must be a table")
    else
      local memory = cfg.memory
      if memory.mode ~= nil and memory.mode ~= "off" and memory.mode ~= "observe" and memory.mode ~= "active" then
        table.insert(errors, "memory.mode must be 'off', 'observe', or 'active'")
      end
      if memory.bin ~= nil and not is_nonempty_string(memory.bin) then
        table.insert(errors, "memory.bin must be a non-empty string")
      end
      if memory.data_dir ~= nil and not is_nonempty_string(memory.data_dir) then
        table.insert(errors, "memory.data_dir must be a non-empty string")
      end
      for _, key in ipairs({ "timeout_ms", "learn_timeout_ms", "manage_timeout_ms" }) do
        if memory[key] ~= nil and (type(memory[key]) ~= "number" or memory[key] <= 0) then
          table.insert(errors, "memory." .. key .. " must be a positive number")
        end
      end
      if memory.highlight ~= nil and type(memory.highlight) ~= "boolean" then
        table.insert(errors, "memory.highlight must be a boolean")
      end
      for _, key in ipairs({ "suggestions", "smart_format" }) do
        if memory[key] ~= nil and type(memory[key]) ~= "boolean" then
          table.insert(errors, "memory." .. key .. " must be a boolean")
        end
      end
      if memory.context ~= nil then
        if type(memory.context) ~= "table" then
          table.insert(errors, "memory.context must be a table")
        else
          for _, key in ipairs({ "project", "document", "session" }) do
            if memory.context[key] ~= nil and type(memory.context[key]) ~= "boolean" then
              table.insert(errors, "memory.context." .. key .. " must be a boolean")
            end
          end
        end
      end
      if memory.cli_mode ~= nil
        and memory.cli_mode ~= "off"
        and memory.cli_mode ~= "suggest"
        and memory.cli_mode ~= "protect" then
        table.insert(errors, "memory.cli_mode must be 'off', 'suggest', or 'protect'")
      end
      if memory.enhance ~= nil then
        if type(memory.enhance) ~= "string" then
          table.insert(errors, "memory.enhance must be a comma-separated string")
        else
          local trimmed = memory.enhance:match("^%s*(.-)%s*$")
          if trimmed ~= "" then
            local known = { unicode = true, pinyin = true, spelling = true, index = true }
            for part in (trimmed .. ","):gmatch("([^,]*),") do
              local token = part:match("^%s*(.-)%s*$")
              if token == "" or not known[token] then
                table.insert(errors, "memory.enhance contains invalid option: " .. tostring(token))
                break
              end
            end
          end
        end
      end
      if memory.resources_dir ~= nil and type(memory.resources_dir) ~= "string" then
        table.insert(errors, "memory.resources_dir must be a string")
      end
    end
  end

  if cfg.ai ~= nil then
    if type(cfg.ai) ~= "table" then
      table.insert(errors, "ai must be a table")
    elseif cfg.ai.provider ~= nil and cfg.ai.provider ~= "deepseek" and cfg.ai.provider ~= "agent" then
      table.insert(errors, "ai.provider must be 'deepseek', 'agent', or nil")
    end
  end

  if cfg.agent ~= nil then
    if type(cfg.agent) ~= "table" then
      table.insert(errors, "agent must be a table")
    else
      local agent = cfg.agent
      for _, key in ipairs({ "enabled", "search" }) do
        if agent[key] ~= nil and type(agent[key]) ~= "boolean" then
          table.insert(errors, "agent." .. key .. " must be a boolean")
        end
      end
      if agent.bin ~= nil and type(agent.bin) ~= "string" then
        table.insert(errors, "agent.bin must be a string")
      end
      if agent.bun_bin ~= nil and type(agent.bun_bin) ~= "string" then
        table.insert(errors, "agent.bun_bin must be a string")
      end
      if agent.model ~= nil and not is_nonempty_string(agent.model) then
        table.insert(errors, "agent.model must be a non-empty string or nil")
      end
      if agent.base_url ~= nil and not is_nonempty_string(agent.base_url) then
        table.insert(errors, "agent.base_url must be a non-empty string or nil")
      end
      for _, key in ipairs({ "timeout_ms", "max_parallel", "queue_limit" }) do
        if agent[key] ~= nil and (type(agent[key]) ~= "number" or agent[key] <= 0) then
          table.insert(errors, "agent." .. key .. " must be a positive number")
        end
      end
      if agent.context ~= nil then
        if type(agent.context) ~= "table" then
          table.insert(errors, "agent.context must be a table")
        else
          for _, key in ipairs({ "model_context", "memory_terms_model" }) do
            if agent.context[key] ~= nil and type(agent.context[key]) ~= "boolean" then
              table.insert(errors, "agent.context." .. key .. " must be a boolean")
            end
          end
          if agent.context.kinds ~= nil then
            if type(agent.context.kinds) ~= "table" then
              table.insert(errors, "agent.context.kinds must be a table")
            else
              local known = { session = true, document = true, dictionary = true, project = true }
              for _, kind in ipairs(agent.context.kinds) do
                if not known[kind] then
                  table.insert(errors, "agent.context.kinds contains invalid kind: " .. tostring(kind))
                  break
                end
              end
            end
          end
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
