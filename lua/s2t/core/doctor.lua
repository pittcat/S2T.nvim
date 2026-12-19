-- :S2TDoctor read-only diagnostics. Never starts a hub and never prints secrets/text/env.
local receiver_manager = require("s2t.output.receiver_manager")
local claude_install = require("s2t.core.claude_install")

local M = {}

local function short_id(value)
  if type(value) ~= "string" then
    return "-"
  end
  local compact = value:gsub("%-", "")
  return compact:sub(1, 8)
end

local function echo_lines(lines)
  if #lines == 0 then
    return
  end
  vim.api.nvim_echo({ { table.concat(lines, "\n"), "Normal" } }, true, {})
end

local function build_lines(settings, inspect, inst_meta)
  local lines = {}
  table.insert(lines, "S2T.nvim Doctor（只读诊断；不会启动或修改服务）")
  local providers = settings.providers or {}
  local tmux_cfg = settings.tmux or {}
  table.insert(lines, "cmux 集成: " .. (providers.cmux and "已启用" or "已禁用（output.cmux.enabled=false）"))
  local host_count = type(tmux_cfg.hosts) == "table" and #tmux_cfg.hosts or 0
  table.insert(lines, string.format(
    "tmux 集成: %s（本机 %s，SSH 主机 %d%s）",
    settings.tmux_enabled and "已启用" or "已禁用（output.tmux.enabled=false）",
    settings.tmux_local_enabled and "已启用" or "已禁用",
    host_count,
    type(tmux_cfg.socket) == "string" and tmux_cfg.socket ~= "" and (", socket=" .. tmux_cfg.socket) or ""))
  do
    local tmux_hosts = type(tmux_cfg.hosts) == "table" and tmux_cfg.hosts or {}
    if #tmux_hosts > 0 then
      local aliases = {}
      for _, host in ipairs(tmux_hosts) do
        if type(host) == "table" and (host.alias or host.ssh) then
          aliases[#aliases + 1] = tostring(host.alias or host.ssh)
        end
      end
      table.insert(lines, "SSH 主机: " .. table.concat(aliases, ",")
        .. "（维护用 :S2TRemoteDoctor / :S2TRemoteInstall / :S2TRemoteUpdate / :S2TRemoteUninstall）")
    else
      table.insert(lines, "SSH 主机: 未配置")
    end
  end
  table.insert(lines, "本地接收端: " .. (settings.enabled and "已启用" or "已禁用")
    .. "（" .. ((providers.cmux or providers.tmux_local) and "本机目标需要 Hub" or "仅远端/未启用") .. "）")
  table.insert(lines, "接收端兼容模式: " .. tostring(settings.compatibility or "strict"))
  table.insert(lines, "配置后端: " .. tostring(settings.backend or "python")
    .. "（回退 Python: " .. (settings.fallback_to_python and "是" or "否")
    .. "，按需启动: " .. (settings.auto_start and "是" or "否") .. "）")
  table.insert(lines, "状态文件: " .. tostring(settings.state_file or "未配置")
    .. (settings.configured and "（已配置）" or "（未配置或不可用）"))
  if settings.state_reason and settings.state_error then
    table.insert(lines, "状态文件问题: " .. tostring(settings.state_error) .. " / " .. tostring(settings.state_reason))
  end
  table.insert(lines, "接收端状态: " .. tostring(inspect.status_text or inspect.status)
    .. " [" .. tostring(inspect.status) .. "]")
  if inspect.reason and inspect.reason ~= inspect.status then
    table.insert(lines, "阻断原因: " .. tostring(inspect.reason))
  end
  table.insert(lines, "下一步: " .. tostring(inspect.next_step or receiver_manager.next_step(inspect.status)))
  if inspect.health then
    local h = inspect.health
    table.insert(lines, string.format(
      "Hub 实例: backend=%s protocol=%s version=%s pid=%s port=%s managed=%s draining=%s",
      tostring(h.backend), tostring(h.protocol), tostring(h.version), tostring(h.pid),
      tostring(h.port), tostring(h.managed), tostring(h.draining)
    ))
  end
  do
    local caps = type(inspect.capabilities) == "table" and inspect.capabilities
      or (inspect.health and type(inspect.health.capabilities) == "table" and inspect.health.capabilities)
      or nil
    local has_tmux = false
    if type(caps) == "table" then
      for _, name in ipairs(caps) do
        if name == "tmux_v1" then
          has_tmux = true
          break
        end
      end
    end
    local cap_names = {}
    if type(caps) == "table" then
      for _, name in ipairs(caps) do
        cap_names[#cap_names + 1] = tostring(name)
      end
    end
    table.insert(lines, "Hub 能力: " .. (#cap_names > 0 and table.concat(cap_names, ",") or "无")
      .. "；tmux 目标校验: " .. (has_tmux and "支持" or "不可用（需升级 Hub 与接收端插件/扩展）"))
  end
  do
    local ok_ae, ae = pcall(require, "s2t.core.agent_extensions")
    if ok_ae and type(ae) == "table" then
      local caps = inspect.capabilities
      if type(caps) ~= "table" and inspect.health and type(inspect.health.capabilities) == "table" then
        caps = inspect.health.capabilities
      end
      local multi = false
      if type(caps) == "table" then
        for _, name in ipairs(caps) do
          if name == "multi_agent_v1" then
            multi = true
            break
          end
        end
      end
      table.insert(lines, "多端接收能力: "
        .. (multi and "已启用（Go Hub multi_agent_v1；Pi/OMP 可注册）"
          or "未启用（当前 Hub 无 multi_agent_v1 或为 Python/旧 Hub；Pi/OMP 仅诊断）"))
      for _, agent in ipairs({ "pi", "omp" }) do
        local ok_st, st = pcall(ae.status, agent)
        if not ok_st or type(st) ~= "table" then
          table.insert(lines, tostring(agent) .. " 接收扩展: 状态读取失败")
        else
          if st.installed then
            local update_note = st.needs_update
              and ("；需要更新(" .. tostring(st.update_reason or "stale") .. "，期望 template="
                .. tostring(ae.TEMPLATE_VERSION) .. ")")
              or ""
            table.insert(lines, string.format(
              "%s 接收扩展: 已安装 client=%s template=%s path=%s 私密权限=%s%s",
              tostring(st.label), tostring(st.client_version), tostring(st.template_version),
              tostring(st.path), st.files_private and "是" or "否", update_note))
          else
            local cmd = agent == "pi" and ":S2TPiInstall" or ":S2TOmpInstall"
            table.insert(lines, string.format("%s 接收扩展: 未安装（%s；运行 %s）",
              tostring(st.label), tostring(st.reason or "not_installed"), cmd))
          end
          local count, live = 0, 0
          local action_set = {}
          local no_action_sessions = 0
          for _, s in ipairs(inspect.sessions or {}) do
            if type(s) == "table" and tostring(s.agent or "claude") == agent then
              count = count + 1
              if s.live == true then
                live = live + 1
              end
              local has_action = false
              if type(s.actions) == "table" then
                for _, a in ipairs(s.actions) do
                  local name = tostring(a)
                  if name ~= "" then
                    action_set[name] = true
                    has_action = true
                  end
                end
              end
              if not has_action then
                no_action_sessions = no_action_sessions + 1
              end
            end
          end
          if count > 0 then
            local action_names = {}
            for _, name in ipairs({ "fill", "submit" }) do
              if action_set[name] then
                action_names[#action_names + 1] = name
                action_set[name] = nil
              end
            end
            local extra = {}
            for name in pairs(action_set) do
              extra[#extra + 1] = name
            end
            table.sort(extra)
            for _, name in ipairs(extra) do
              action_names[#action_names + 1] = name
            end
            local note = no_action_sessions > 0
              and ("；" .. tostring(no_action_sessions) .. " 个会话无可用动作") or ""
            table.insert(lines, string.format("  %s Hub 会话: %d（在线 %d，动作 %s%s）",
              tostring(st.label), count, live,
              #action_names > 0 and table.concat(action_names, ",") or "无", note))
          end
        end
      end
    end
  end
  if type(inspect.sessions) == "table" and #inspect.sessions > 0 then
    local live = 0
    local waiting = 0
    for _, s in ipairs(inspect.sessions) do
      if s.live == true then
        live = live + 1
      end
      if s.waiting == true then
        waiting = waiting + 1
      end
    end
    table.insert(lines, string.format("已登记会话: %d（在线 %d，长轮询等待 %d）",
      #inspect.sessions, live, waiting))
    for _, s in ipairs(inspect.sessions) do
      local reason_note = ""
      if type(s.capability_reason) == "string" and s.capability_reason ~= "" then
        reason_note = " 原因=" .. s.capability_reason
      end
      table.insert(lines, string.format(
        "  - surface=%s session=%s %s%s age_ms=%s%s",
        short_id(s.surface_id), short_id(s.session_id),
        s.live and "在线" or "未活跃",
        s.waiting and " 等待中" or "",
        tostring(s.last_poll_age_ms or "-"),
        reason_note
      ))
    end
  elseif inspect.sessions_error then
    table.insert(lines, "会话列表不可用: " .. tostring(inspect.sessions_error))
  end
  if inst_meta then
    local claude_status = nil
    pcall(function()
      claude_status = claude_install.status(settings)
    end)
    if inst_meta.marker then
      table.insert(lines, "本地 marketplace: 已渲染（手持版本 "
        .. tostring(inst_meta.marker.template_version or "unknown") .. "） " .. tostring(inst_meta.marketplace_dir))
    else
      table.insert(lines, "本地 marketplace: 未检测到（运行 :S2TClaudeInstall 安装）")
    end
    if inst_meta.installed then
      table.insert(lines, "Claude 用户级插件: 已安装 scope="
        .. tostring(inst_meta.installed.scope or "user")
        .. " version=" .. tostring(inst_meta.installed.version or "unknown")
        .. " path=" .. tostring(inst_meta.installed.installPath or "-"))
      if claude_status and claude_status.needs_update then
        table.insert(lines, "Claude 接收插件需要更新: 当前 template="
          .. tostring(claude_status.version or "unknown")
          .. "，期望 template=" .. tostring(claude_status.expected_version or "unknown")
          .. "（运行 :S2TClaudeUpdate 或重新打开 :S2TTarget 自动刷新）")
      end
    else
      table.insert(lines, "Claude 用户级插件: 未检测到（运行 :S2TClaudeInstall 安装）")
    end
  end
  local ok_bind, target_mod = pcall(require, "s2t.core.target")
  if ok_bind and target_mod and type(target_mod.get) == "function" then
    local binding = target_mod.get()
    if binding then
      local binding_source = binding.source
        or ((type(binding.location) == "table" and binding.location.type == "tmux")
          and (binding.host and "ssh" or "tmux") or "cmux")
      local readiness = receiver_manager.readiness_for_target(inspect, binding, settings)
      local display
      if binding_source == "cmux" then
        display = receiver_manager.display_readiness(readiness, {
          visible = binding.visible ~= nil and binding.visible or (binding.preview_status == "ok"),
          hidden_reason = binding.preview_reason,
        })
      else
        display = {
          status = readiness.status,
          status_text = receiver_manager.status_text(readiness.status),
          reason = readiness.reason,
          next_step = readiness.next_step or receiver_manager.next_step(readiness.status),
          actions = readiness.actions,
        }
        if readiness.status == "connected" then
          display.reason = "ok"
        end
      end
      local action_names = {}
      if type(display.actions) == "table" then
        for _, action in ipairs({ "fill", "submit" }) do
          if display.actions[action] == true then
            action_names[#action_names + 1] = action
          end
        end
      end
      local host_label = tostring(binding.host_label or binding.host
        or (binding_source == "cmux" and "cmux" or "本机"))
      local terminal_label
      if binding_source == "cmux" then
        terminal_label = "surface=" .. short_id(binding.surface_id)
      else
        local loc = type(binding.location) == "table" and binding.location or {}
        terminal_label = string.format("tmux=%s:%s.%s",
          tostring(binding.session_name or binding.session_title or "?"),
          tostring(binding.window_name or binding.window_title or "?"),
          tostring(loc.pane_id or binding.pane_id or "?"))
      end
      local visibility_note = ""
      if binding_source ~= "cmux" then
        local visible = binding.visible
        if binding.preview_status == "ok" and visible == nil then
          visible = true
        end
        if visible == false then
          visibility_note = " | 可见性: 后台（" .. tostring(binding.preview_reason or binding.hidden_reason or "detached") .. "）"
        elseif visible == true then
          visibility_note = " | 可见性: 前台"
        end
      end
      table.insert(lines, "当前 Tab 绑定: " .. tostring(binding.label or "-")
        .. "（主机=" .. host_label
        .. "，来源=" .. tostring(binding_source)
        .. "，" .. terminal_label
        .. "，client=" .. tostring(binding.agent or binding.kind or "unknown")
        .. "，session=" .. short_id(binding.session_id) .. "）"
        .. " | 接收状态: " .. tostring(display.status_text)
        .. " [" .. tostring(display.status) .. "]"
        .. " | 可用动作: " .. (#action_names > 0 and table.concat(action_names, ",") or "无")
        .. visibility_note)
      if display.reason and display.reason ~= "ok" then
        table.insert(lines, "绑定阻断原因: " .. tostring(display.reason))
      end
      table.insert(lines, "绑定下一步: " .. tostring(display.next_step))
    else
      table.insert(lines, "当前 Tab 绑定: 未绑定（:S2TTarget 选择目标）")
    end
  end
  return lines
end

--- Read-only doctor report. Calls cb(lines) when complete.
function M.collect(opts, cb)
  if type(opts) == "function" then
    cb = opts
    opts = {}
  end
  opts = opts or {}
  cb = cb or function() end
  local settings = opts.settings or receiver_manager.settings()
  local inst_meta = claude_install.install_metadata(settings)
  local function finish(inspect)
    local lines = build_lines(settings, inspect, inst_meta)
    cb(lines, inspect, settings)
  end
  if opts.receiver_inspect ~= nil then
    if type(opts.receiver_inspect) == "function" then
      opts.receiver_inspect(finish)
    else
      vim.schedule(function()
        finish(opts.receiver_inspect)
      end)
    end
    return
  end
  receiver_manager.inspect({
    settings = settings,
    timeout_ms = opts.timeout_ms or settings.probe_timeout_ms,
    status_timeout_ms = opts.status_timeout_ms or settings.status_timeout_ms,
  }, finish)
end

function M.show(opts)
  M.collect(opts, function(lines)
    echo_lines(lines)
  end)
end

return M
