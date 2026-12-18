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
  table.insert(lines, "cmux 集成: " .. (settings.enabled and "已启用" or "已禁用（output.cmux.enabled=false）"))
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
      table.insert(lines, string.format(
        "  - surface=%s session=%s %s%s age_ms=%s",
        short_id(s.surface_id), short_id(s.session_id),
        s.live and "在线" or "未活跃",
        s.waiting and " 等待中" or "",
        tostring(s.last_poll_age_ms or "-")
      ))
    end
  elseif inspect.sessions_error then
    table.insert(lines, "会话列表不可用: " .. tostring(inspect.sessions_error))
  end
  if inst_meta then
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
    else
      table.insert(lines, "Claude 用户级插件: 未检测到（运行 :S2TClaudeInstall 安装）")
    end
  end
  local ok_bind, target_mod = pcall(require, "s2t.core.target")
  if ok_bind and target_mod and type(target_mod.get) == "function" then
    local binding = target_mod.get()
    if binding then
      local readiness = receiver_manager.readiness_for_target(inspect, binding, settings)
      local display = receiver_manager.display_readiness(readiness, {
        visible = binding.visible ~= nil and binding.visible or (binding.preview_status == "ok"),
        hidden_reason = binding.preview_reason,
      })
      table.insert(lines, "当前 Tab 绑定: " .. tostring(binding.label or "-")
        .. "（surface=" .. short_id(binding.surface_id) .. "）"
        .. " | 接收状态: " .. tostring(display.status_text)
        .. " [" .. tostring(display.status) .. "]")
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
