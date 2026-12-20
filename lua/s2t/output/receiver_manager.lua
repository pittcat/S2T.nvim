-- Shared on-demand Claude receiver hub lifecycle manager (protocol v2).
-- Owns: state-file permission checks, verified challenge authentication, in-process coalesced
-- startup, backend selection/fallback, drain+switch, and read-only diagnostics.
local fs = require("s2t.util.fs")
local http = require("s2t.output.receiver_http")
local log = require("s2t.util.log")

local uv = vim.uv or vim.loop

local M = {}

local SERVICE = "s2t-claude-receiver"
local PROTOCOL_VERSION = 2

local switching = {} -- state_path -> { backend = ... }
local waiters = {} -- key -> { callbacks = {}, running = true }
local procs = {} -- state_path -> { pid, handle, backend }
local uid_cache = nil

local STATUS_TEXT = {
  disabled = "集成已禁用",
  provider_disabled = "目标提供方未启用",
  tmux_disabled = "本机 tmux 目标已禁用",
  tmux_local_disabled = "本机 tmux 目标未启用",
  host_not_configured = "SSH 主机未配置",
  invalid_host = "SSH 主机别名无效",
  provider_unavailable = "目标提供方不可用",
  unconfigured = "未配置",
  state_insecure = "状态文件权限不安全",
  state_corrupt = "状态文件损坏",
  legacy_state = "旧版状态文件未升级",
  legacy_hub = "旧版 Hub 不支持挑战认证",
  legacy_mode = "旧版兼容模式",
  legacy_connected = "旧版兼容模式（已检测到服务）",
  legacy_unreachable = "旧版兼容模式（服务不可达）",
  hub_unavailable = "服务未启动/不可达",
  unknown_listener = "端口被未知监听者占用",
  identity_mismatch = "服务身份不匹配",
  draining = "服务正在停止/切换",
  verified = "服务已验证",
  connected = "已连接",
  unregistered = "未注册",
  identity_stale = "会话身份失效",
  hidden = "目标隐藏",
  hub_switching = "服务正在切换后端",
  capability_blocked = "接收端版本或能力不兼容，动作已禁用",
}

local NEXT_STEPS = {
  disabled = "设置 output.cmux.enabled = true 或 output.tmux.enabled = true（本机）并重启 Neovim",
  unconfigured = "运行 :S2TClaudeInstall 完成一次性用户级安装",
  state_insecure = "修正状态文件权限为 0600、所在目录为 0700，再重试",
  state_corrupt = "检查状态文件内容；不要覆盖凭据，必要时运行 :S2TClaudeRotate 重新生成",
  legacy_state = "运行 :S2TClaudeInstall 升级状态文件，或在配置中显式设置 compatibility = 'legacy'",
  legacy_hub = "停止旧版 Hub 后重新使用按需启动，或在配置中显式设置 compatibility = 'legacy'",
  hub_unavailable = "首次查目标或发送前会自动按需启动；若持续失败请查看 :checkhealth s2t 与 :S2TDoctor",
  unknown_listener = "端口被未知进程占用；不会杀进程或发送控制令牌，请更换端口或手动排查",
  identity_mismatch = "端口上的服务与状态文件不匹配；请确认并停止冲突服务后重试",
  draining = "等待服务停止/切换完成后重新确认请求",
  unregistered = "确认运行 :S2TClaudeInstall 后重启 Claude 会话，再重新 :S2TTarget",
  identity_stale = "目标会话已退出或被替换；重新 :S2TTarget 选择新会话，原文不会自动重发",
  hidden = "切换到目标所在工作区/窗口并重新预览确认",
  capability_blocked = "更新接收端扩展/插件并重启对应客户端会话，或仅复制文本/重选目标",
}

local CAPABILITY_NEXT_STEPS = {
  protocol_version_unverified = "更新 S2T.nvim 与接收端 Hub/扩展后重启客户端会话；或仅复制文本",
  plugin_version_unverified = "运行 :S2TClaudeUpdate（或重新打开 :S2TTarget 自动刷新）后重启 Claude 会话；或仅复制文本",
  extension_version_unverified = "重新打开 :S2TTarget 自动刷新扩展（或运行 :S2TPiInstall / :S2TOmpInstall）后重启对应客户端会话；或仅复制文本",
  no_verified_declared_action = "当前客户端未声明可用的 fill/submit 能力，更新客户端或扩展；或仅复制文本",
  no_verified_action = "匹配兼容的接收端扩展/插件，或仅复制文本",
  hub_multi_agent_unsupported = "更新并切换到支持 multi_agent_v1 的 Go Hub，或仅复制文本",
  hub_tmux_unsupported = "更新 S2T.nvim 的本地 Hub 与接收端插件/扩展以支持 tmux 版本校验，重启客户端会话后重新选择目标；或仅复制文本",
}

local function capability_next_step(reason, agent)
  if type(reason) == "string" and CAPABILITY_NEXT_STEPS[reason] then
    return CAPABILITY_NEXT_STEPS[reason]
  end
  if agent == "pi" or agent == "omp" then
    local cmd = agent == "pi" and ":S2TPiInstall" or ":S2TOmpInstall"
    return "匹配兼容的接收扩展后重启客户端（可运行 " .. cmd .. " 刷新）；或仅复制文本"
  end
  return "更新接收端插件并重启客户端会话（可运行 :S2TClaudeUpdate）；或仅复制文本"
end

local function schedule(cb, result)
  cb = cb or function()
    return nil
  end
  vim.schedule(function()
    pcall(cb, result)
  end)
end

local function stop_timer(timer)
  if timer and not timer:is_closing() then
    pcall(timer.stop, timer)
    pcall(timer.close, timer)
  end
end

function M.status_text(status)
  return STATUS_TEXT[status] or tostring(status or "未知状态")
end

function M.next_step(status)
  return NEXT_STEPS[status] or "运行 :S2TDoctor 查看详细诊断"
end

local function current_uid()
  if uid_cache ~= nil then
    return uid_cache
  end
  if type(uv.getuid) == "function" then
    local ok, uid = pcall(uv.getuid)
    if ok and type(uid) == "number" then
      uid_cache = uid
      return uid
    end
  end
  local out = vim.fn.system({ "id", "-u" })
  uid_cache = tonumber(vim.trim(out)) or -1
  return uid_cache
end

local function default_hub_script()
  local source = debug.getinfo(1, "S").source or ""
  if source:sub(1, 1) == "@" then
    source = source:sub(2)
  end
  local dir = vim.fn.fnamemodify(source, ":p:h")
  local root = vim.fn.fnamemodify(dir, ":h:h:h")
  local candidate = fs.join(root, "lua", "s2t", "output", "claude_receiver_hub.py")
  if vim.fn.filereadable(candidate) == 1 then
    return candidate
  end
  return fs.join(vim.fn.getcwd(), "lua", "s2t", "output", "claude_receiver_hub.py")
end

local function expand_path(p)
  if type(p) ~= "string" or p == "" then
    return p
  end
  return vim.fn.expand(p)
end

function M.read_state(path)
  if type(path) ~= "string" or path == "" then
    return nil, "unconfigured", "state_path_missing"
  end
  local lstat = uv.fs_lstat(path)
  if not lstat then
    return nil, "unconfigured", "missing"
  end
  if lstat.type == "link" then
    return nil, "state_insecure", "state_file_is_symlink"
  end
  if lstat.type ~= "file" then
    return nil, "state_insecure", "state_not_regular_file"
  end
  local mode = lstat.mode or 0
  if bit.band(mode, 63) ~= 0 then
    return nil, "state_insecure", "state_file_world_or_group_accessible"
  end
  if lstat.uid and lstat.uid ~= current_uid() then
    return nil, "state_insecure", "state_file_not_owned"
  end
  local ok, data = pcall(fs.read_json, path)
  if not ok or type(data) ~= "table" then
    return nil, "state_corrupt", "invalid_json"
  end
  return data, nil, nil
end

function M.settings(opts)
  opts = opts or {}
  local cfg = require("s2t.config").get()
  local cmux_cfg = (cfg.output and cfg.output.cmux) or {}
  local rc = cmux_cfg.claude_receiver or {}
  local compatibility = rc.compatibility or "strict"
  if compatibility ~= "legacy" then
    compatibility = "strict"
  end
  local legacy = compatibility == "legacy"
  local state_path = rc.state_file
  if not state_path and cfg.paths and cfg.paths.base_dir then
    state_path = fs.join(cfg.paths.base_dir, "claude-receiver.json")
  end
  state_path = expand_path(state_path)
  local tmux_cfg = (cfg.output and cfg.output.tmux) or {}
  local tmux_enabled = tmux_cfg.enabled == true
  local tmux_local = tmux_enabled and tmux_cfg.local_enabled ~= false
  local tmux_remote = tmux_enabled and type(tmux_cfg.hosts) == "table" and #tmux_cfg.hosts > 0
  -- Local hub is used by cmux and/or local tmux targets. Remote-only setups do
  -- not start a local hub (KTD4: the remote helper manages the remote hub).
  local enabled = cmux_cfg.enabled == true or tmux_local
  local dispatch_timeout = cmux_cfg.dispatch_timeout_ms or 5000
  local hub_timeout = rc.timeout_ms
  if not hub_timeout then
    hub_timeout = math.max(100, dispatch_timeout - math.min(600, math.floor(dispatch_timeout / 4)))
  end
  local backend = rc.backend or "python"
  if backend ~= "go" then
    backend = "python"
  end
  local base_dir = cfg.paths and cfg.paths.base_dir or vim.fn.stdpath("data")
  local go_binary = rc.go_binary or fs.join(base_dir, "bin", "s2t-receiver-hub")
  local settings = {
    enabled = enabled,
    compatibility = compatibility,
    legacy = legacy,
    configured = false,
    state_file = state_path,
    state = nil,
    state_error = nil,
    state_reason = nil,
    url = nil,
    port = nil,
    bootstrap_token = nil,
    control_token = nil,
    instance_id = nil,
    backend = backend,
    fallback_to_python = rc.fallback_to_python ~= false,
    auto_start = rc.auto_start ~= false,
    hub_script = expand_path(rc.hub_script or default_hub_script()),
    go_binary = expand_path(go_binary),
    python = (cfg.bridge and cfg.bridge.python) or "python3",
    hub_timeout_ms = hub_timeout,
    start_timeout_ms = rc.start_timeout_ms or 8000,
    probe_timeout_ms = rc.probe_timeout_ms or 500,
    status_timeout_ms = rc.status_timeout_ms or 1200,
    claude_config_dir = rc.claude_config_dir,
    claude_cli = rc.claude_cli,
    marketplace_dir = rc.marketplace_dir,
    managed_by_config = (rc.url == nil and rc.token == nil),
    config = cfg,
    cmux = cmux_cfg,
    tmux = tmux_cfg,
    tmux_enabled = tmux_enabled,
    tmux_local_enabled = tmux_local,
    tmux_remote_enabled = tmux_remote,
    providers = {
      cmux = cmux_cfg.enabled == true,
      tmux_local = tmux_local,
      tmux_remote = tmux_remote,
    },
  }
  if legacy then
    local state = {}
    local data = nil
    if state_path and uv.fs_lstat(state_path) then
      local ok, decoded = pcall(fs.read_json, state_path)
      if ok and type(decoded) == "table" then
        data = decoded
      end
    end
    state = data or {}
    local port = tonumber(state.port) or 39271
    settings.url = rc.url or state.url or ("http://127.0.0.1:" .. tostring(port))
    settings.port = tonumber((settings.url:match(":(%d+)/*$"))) or port
    settings.control_token = rc.token or rc.control_token or state.control_token
    settings.bootstrap_token = state.bootstrap_token
    settings.configured = settings.control_token ~= nil or rc.url ~= nil
    settings.state = state
    return settings
  end
  local state, state_error, state_reason = M.read_state(state_path)
  if state_error then
    settings.state_error = state_error
    settings.state_reason = state_reason
    return settings
  end
  if state.protocol ~= PROTOCOL_VERSION then
    settings.state_error = "legacy_state"
    settings.state_reason = "protocol_missing_or_old"
    return settings
  end
  if (type(state.port) ~= "number") or (type(state.url) ~= "string")
    or (type(state.bootstrap_token) ~= "string" or state.bootstrap_token == "")
    or (type(state.control_token) ~= "string" or state.control_token == "")
    or (type(state.instance_id) ~= "string" or state.instance_id == "") then
    settings.state_error = "state_corrupt"
    settings.state_reason = "missing_required_fields"
    return settings
  end
  settings.configured = true
  settings.state = state
  settings.url = state.url
  settings.port = state.port
  settings.bootstrap_token = state.bootstrap_token
  settings.control_token = state.control_token
  settings.instance_id = state.instance_id
  return settings
end

local function sanitize_health(h)
  if type(h) ~= "table" then
    return nil
  end
  return {
    pid = h.pid,
    port = h.port,
    protocol = h.protocol,
    version = h.version,
    backend = h.backend,
    instance_id = h.instance_id,
    managed = h.managed == true,
    draining = h.draining == true,
    capabilities = h.capabilities,
    template_version = h.template_version,
    agent_extension_version = h.agent_extension_version,
  }
end

local function probe_settings(settings, timeout_ms, cb)
  cb = cb or function() end
  timeout_ms = tonumber(timeout_ms) or settings.probe_timeout_ms or 500
  if not settings.enabled then
    return schedule(cb, {
      status = "disabled",
      reachable = false,
      verified = false,
      error = "disabled",
      reason = "disabled",
    })
  end
  if settings.legacy then
    local url = settings.url
    http.request({
      url = url,
      method = "GET",
      path = "/health",
      timeout_ms = timeout_ms,
    }, function(res)
      if res.transport_error or res.status ~= 200 then
        cb({
          status = "legacy_unreachable",
          reachable = false,
          verified = false,
          legacy = true,
          error = "hub_unavailable",
          reason = res.transport_error or "legacy_unreachable",
        })
        return
      end
      local data = res.data or {}
      if data.service ~= SERVICE then
        cb({
          status = "unknown_listener",
          reachable = true,
          verified = false,
          legacy = true,
          error = "unknown_listener",
          reason = "service_mismatch",
        })
        return
      end
      cb({
        status = "legacy_connected",
        reachable = true,
        verified = false,
        legacy = true,
        health = sanitize_health(data),
      })
    end)
    return
  end
  if settings.state_error then
    return schedule(cb, {
      status = settings.state_error,
      reachable = false,
      verified = false,
      error = settings.state_error,
      reason = settings.state_reason or settings.state_error,
    })
  end
  local challenge = http.random_hex(16)
  local expected_proof = http.proof(settings.control_token, challenge)
  http.request({
    url = settings.url,
    method = "GET",
    path = "/health?challenge=" .. challenge,
    timeout_ms = timeout_ms,
  }, function(res)
    if res.transport_error then
      if res.connected then
        cb({
          status = "unknown_listener",
          reachable = true,
          verified = false,
          error = "unknown_listener",
          reason = res.transport_error,
          detail = res.transport_error,
        })
      else
        cb({
          status = "hub_unavailable",
          reachable = false,
          verified = false,
          error = "hub_unavailable",
          reason = res.transport_error,
        })
      end
      return
    end
    if res.status ~= 200 or type(res.data) ~= "table" then
      cb({
        status = "unknown_listener",
        reachable = true,
        verified = false,
        error = "unknown_listener",
        reason = "invalid_health_response",
        http_status = res.status,
      })
      return
    end
    local data = res.data
    if data.service ~= SERVICE then
      cb({
        status = "unknown_listener",
        reachable = true,
        verified = false,
        error = "unknown_listener",
        reason = "service_mismatch",
      })
      return
    end
    if data.protocol ~= PROTOCOL_VERSION then
      cb({
        status = "legacy_hub",
        reachable = true,
        verified = false,
        error = "legacy_hub",
        reason = "protocol_" .. tostring(data.protocol or "missing"),
      })
      return
    end
    if data.instance_id ~= settings.instance_id
      or data.challenge ~= challenge
      or data.proof ~= expected_proof then
      cb({
        status = "identity_mismatch",
        reachable = true,
        verified = false,
        error = "identity_mismatch",
        reason = "challenge_proof_mismatch",
      })
      return
    end
    cb({
      status = "verified",
      reachable = true,
      verified = true,
      health = sanitize_health(data),
    })
  end)
end

-- Expose for tests.
M.probe = probe_settings

local function get_status_sessions(settings, timeout_ms, cb)
  http.signed_request({
    url = settings.url,
    path = "/status",
    payload = {},
    role = "control",
    secret = settings.control_token,
    timeout_ms = timeout_ms or settings.status_timeout_ms or 1200,
  }, function(res)
    if res.transport_error or res.status ~= 200 or type(res.data) ~= "table" or not res.data.ok then
      cb(nil, res.transport_error or ("http_" .. tostring(res.status)))
      return
    end
    local data = res.data
    cb({
      sessions = type(data.sessions) == "table" and data.sessions or {},
      draining = data.draining == true,
      managed = data.managed == true,
      backend = data.backend,
      capabilities = type(data.capabilities) == "table" and data.capabilities or nil,
      instance_id = data.instance_id,
      pid = data.pid,
      port = data.port,
      protocol = data.protocol,
      version = data.version,
    }, nil)
  end)
end

--- Read-only inspection. Never starts a process and never contains secrets.
function M.inspect(opts, cb)
  if type(opts) == "function" then
    cb = opts
    opts = {}
  end
  opts = opts or {}
  cb = cb or function() end
  local settings = opts.settings or M.settings()
  local function base_result(status, extra)
    extra = extra or {}
    return vim.tbl_extend("force", {
      status = status,
      status_text = M.status_text(status),
      enabled = settings.enabled == true,
      configured = settings.configured == true,
      reachable = false,
      verified = false,
      legacy = settings.legacy == true,
      auto_start = settings.auto_start == true,
      backend = settings.backend,
      state_file = settings.state_file,
      state_error = settings.state_error,
      reason = extra.reason or status,
      next_step = M.next_step(status),
      sessions = {},
      capabilities = nil,
      health = nil,
      instance = nil,
    }, extra)
  end
  if not settings.enabled then
    return schedule(cb, base_result("disabled", { reason = "disabled" }))
  end
  if settings.legacy then
    probe_settings(settings, opts.timeout_ms or settings.probe_timeout_ms, function(pr)
      local res = base_result(pr.status, {
        reachable = pr.reachable,
        verified = false,
        legacy = true,
        health = pr.health,
        reason = pr.reason or pr.status,
      })
      if pr.status == "legacy_connected" then
        res.next_step = "旧版兼容模式由用户手动管理 Hub；建议升级到新协议以启用长轮询与诊断"
      else
        res.next_step = "请手动启动旧版 Hub，或在配置中修复 url/token"
      end
      cb(res)
    end)
    return
  end
  if settings.state_error then
    local res = base_result(settings.state_error, {
      reason = settings.state_reason or settings.state_error,
    })
    if settings.state_error == "hub_unavailable" and settings.auto_start then
      res.next_step = M.next_step("hub_unavailable")
    end
    return schedule(cb, res)
  end
  probe_settings(settings, opts.timeout_ms or settings.probe_timeout_ms, function(pr)
    if pr.status ~= "verified" then
      local res = base_result(pr.status, {
        reachable = pr.reachable == true,
        verified = false,
        reason = pr.reason or pr.error or pr.status,
        detail = pr.detail,
        http_status = pr.http_status,
      })
      if pr.status == "hub_unavailable" and settings.auto_start then
        res.next_step = "首次查目标或发送前会自动按需启动（当前未启动）"
      end
      cb(res)
      return
    end
    local health = pr.health or {}
    local res = base_result(health.draining and "draining" or "verified", {
      reachable = true,
      verified = true,
      health = health,
      instance = health,
      managed = health.managed == true,
      backend = health.backend or settings.backend,
      capabilities = type(health.capabilities) == "table" and health.capabilities or nil,
      draining = health.draining == true,
      reason = health.draining and "draining" or "ok",
    })
    res.next_step = health.draining and M.next_step("draining") or "可发送请求"
    if opts.with_status == false then
      cb(res)
      return
    end
    get_status_sessions(settings, opts.status_timeout_ms, function(status_info, err)
      if status_info then
        res.sessions = status_info.sessions or {}
        res.managed = status_info.managed == true
        res.backend = status_info.backend or res.backend
        if type(status_info.capabilities) == "table" then
          res.capabilities = status_info.capabilities
        end
        if status_info.draining then
          res.status = "draining"
          res.status_text = M.status_text("draining")
          res.draining = true
        end
        res.session_count = #res.sessions
      else
        res.sessions_error = err
        res.sessions = {}
      end
      cb(res)
    end)
  end)
end

local function normalize_actions(raw)
  if type(raw) ~= "table" then
    return nil
  end
  local out = { fill = false, submit = false }
  for k, v in pairs(raw) do
    if type(k) == "number" and type(v) == "string" then
      if v == "fill" or v == "submit" then
        out[v] = true
      end
    elseif (k == "fill" or k == "submit") and v == true then
      out[k] = true
    end
  end
  return out
end

M.normalize_actions = normalize_actions

local function has_capability(inspect_result, capability)
  local caps = inspect_result and inspect_result.capabilities
  if type(caps) ~= "table" and inspect_result and type(inspect_result.health) == "table" then
    caps = inspect_result.health.capabilities
  end
  if type(caps) ~= "table" then
    return false
  end
  for _, name in ipairs(caps) do
    if name == capability then
      return true
    end
  end
  return false
end

local function session_actions(session, inspect_result)
  local agent = session.agent
  if agent == nil or agent == "" then
    agent = "claude"
  end
  if agent ~= "claude" and not has_capability(inspect_result, "multi_agent_v1") then
    return { fill = false, submit = false }, "hub_multi_agent_unsupported"
  end
  if type(session.actions) == "table" then
    local normalized = normalize_actions(session.actions)
    if normalized and (normalized.fill or normalized.submit) then
      return normalized, nil
    end
    return { fill = false, submit = false }, session.capability_reason or "no_verified_action"
  end
  if agent == "claude" then
    -- Old/Claude-only hub sessions do not carry an actions field; the verified
    -- plugin supports fill and submit. Non-Claude agents require an explicit
    -- registered capability list from the Go hub.
    return { fill = true, submit = true }, nil
  end
  return { fill = false, submit = false }, session.capability_reason or "no_verified_action"
end

local function is_tmux_target(target)
  return type(target) == "table" and type(target.location) == "table"
    and target.location.type == "tmux"
end

local function tmux_location_matches(session, target)
  local sloc = type(session) == "table" and session.location or nil
  local tloc = target.location
  if type(sloc) ~= "table" or sloc.type ~= "tmux" then
    return false
  end
  return sloc.pane_id == tloc.pane_id
    and sloc.socket == tloc.socket
    and tostring(sloc.server_pid) == tostring(tloc.server_pid)
    and tostring(sloc.server_start) == tostring(tloc.server_start)
end

local function workspace_matches(session_workspace, target)
  if target.workspace_id == nil or target.workspace_id == "" then
    return true
  end
  if session_workspace == nil or session_workspace == "" then
    return true
  end
  if session_workspace == target.workspace_id then
    return true
  end
  local legacy = target.legacy_workspace_id
  if type(legacy) == "string" and legacy ~= ""
    and tostring(session_workspace):lower() == legacy:lower() then
    return true
  end
  return false
end

local function find_matching_session(sessions, target)
  local best = nil
  local target_agent = target.agent
  local tmux = is_tmux_target(target)
  for _, s in ipairs(sessions or {}) do
    if type(s) == "table" then
      local session_match = target.session_id ~= nil and s.session_id == target.session_id
      local agent_match = target_agent == nil or target_agent == ""
        or s.agent == nil or s.agent == ""
        or s.agent == target_agent
      local location_match, workspace_match
      if tmux then
        location_match = tmux_location_matches(s, target)
        workspace_match = true
      else
        local sloc = type(s.location) == "table" and s.location or nil
        if sloc and sloc.type == "tmux" then
          location_match = false
          workspace_match = false
        else
          location_match = s.surface_id == target.surface_id
          workspace_match = workspace_matches(s.workspace_id, target)
        end
      end
      if session_match and location_match and workspace_match and agent_match then
        if s.live == true then
          return s, "matched_live"
        end
        best = s
      end
    end
  end
  if best then
    return best, "matched_stale"
  end
  return nil, nil
end

local function classify_target_against_sessions(inspect_result, target)
  if is_tmux_target(target) and not has_capability(inspect_result, "tmux_v1") then
    return {
      status = "capability_blocked",
      reason = "hub_tmux_unsupported",
      next_step = capability_next_step("hub_tmux_unsupported", target.agent),
      actions = { fill = false, submit = false },
      capability_reason = "hub_tmux_unsupported",
    }
  end
  local sessions = inspect_result.sessions or {}
  local match, how = find_matching_session(sessions, target)
  if match and target.generation ~= nil and target.generation ~= ""
    and match.generation ~= nil and tostring(match.generation) ~= tostring(target.generation) then
    return {
      status = "identity_stale",
      reason = "generation_changed",
      next_step = M.next_step("identity_stale"),
    }
  end
  if match and how == "matched_live" then
    local actions, action_reason = session_actions(match, inspect_result)
    local generation = match.generation
    local capability_reason = match.capability_reason
    if not actions.fill and not actions.submit then
      local blocked_reason = action_reason or capability_reason or "no_verified_action"
      return {
        status = "capability_blocked",
        reason = blocked_reason,
        next_step = capability_next_step(blocked_reason, match.agent),
        actions = actions,
        generation = generation,
        capability_reason = capability_reason or blocked_reason,
        session = match,
      }
    end
    return {
      status = "connected",
      reason = "ok",
      next_step = "可发送 Ctrl+S 填入 / Enter 提交",
      actions = actions,
      generation = generation,
      capability_reason = capability_reason,
      session = match,
    }
  end
  if match and how == "matched_stale" then
    return {
      status = "identity_stale",
      reason = "session_not_live",
      next_step = M.next_step("identity_stale"),
    }
  end
  -- Distinguish a replaced session on the same surface/pane (AE2) from never registered.
  for _, s in ipairs(sessions) do
    if type(s) == "table" and s.session_id ~= target.session_id then
      local same_location
      if is_tmux_target(target) then
        same_location = tmux_location_matches(s, target)
      else
        local sloc = type(s.location) == "table" and s.location or nil
        same_location = not (sloc and sloc.type == "tmux")
          and s.surface_id == target.surface_id
          and workspace_matches(s.workspace_id, target)
      end
      if same_location then
        return {
          status = "identity_stale",
          reason = "session_replaced",
          next_step = M.next_step("identity_stale"),
        }
      end
    end
  end
  if target.session_id == nil or target.session_id == "" then
    return {
      status = "unregistered",
      reason = "no_session",
      next_step = "在目标中启动 Claude Code 交互会话并加载接收插件，再重新选择目标",
    }
  end
  return {
    status = "unregistered",
    reason = "session_not_registered",
    next_step = M.next_step("unregistered"),
  }
end

--- Compute receiver readiness for a candidate/bound target from an inspect result.
function M.readiness_for_target(inspect_result, target, settings)
  inspect_result = inspect_result or {}
  target = target or {}
  local status = inspect_result.status
  if status == "verified" then
    if inspect_result.draining then
      return {
        status = "draining",
        reason = "hub_draining",
        next_step = M.next_step("draining"),
        receiver_ready = false,
      }
    end
    local r = classify_target_against_sessions(inspect_result, target)
    r.receiver_ready = r.status == "connected"
    return r
  end
  if status == "legacy_connected" or status == "legacy_unreachable" then
    return {
      status = status,
      reason = inspect_result.reason or status,
      next_step = inspect_result.next_step or M.next_step(status),
      receiver_ready = false,
    }
  end
  return {
    status = status or "unknown",
    reason = inspect_result.reason or status or "unknown",
    next_step = inspect_result.next_step or M.next_step(status or "unknown"),
    receiver_ready = false,
  }
end

--- Combine receiver readiness with visibility; independent fields remain available on callers.
function M.display_readiness(readiness, target)
  readiness = readiness or {}
  target = target or {}
  local status = readiness.status or "unknown"
  local reason = readiness.reason
  local next_step = readiness.next_step or M.next_step(status)
  if status == "connected" and target.visible == false then
    status = "hidden"
    reason = target.hidden_reason or target.reason or "hidden"
    next_step = M.next_step("hidden")
  end
  return {
    status = status,
    status_text = M.status_text(status),
    reason = reason,
    next_step = next_step,
    receiver_status = readiness.status,
    receiver_ready = readiness.receiver_ready == true,
    actions = readiness.actions,
    generation = readiness.generation,
    capability_reason = readiness.capability_reason,
  }
end

-- ---------- Go binary trust/version validation ----------
local function validate_go_binary(settings)
  local path = settings.go_binary
  if type(path) ~= "string" or path == "" then
    return { ok = false, error = "binary_missing", detail = "go_binary not configured" }
  end
  local lstat = uv.fs_lstat(path)
  if not lstat then
    return { ok = false, error = "binary_missing", detail = path }
  end
  if lstat.type == "link" then
    return { ok = false, error = "binary_untrusted", detail = "symlink_not_allowed" }
  end
  if lstat.type ~= "file" then
    return { ok = false, error = "binary_untrusted", detail = "not_regular_file" }
  end
  if lstat.uid and lstat.uid ~= current_uid() then
    return { ok = false, error = "binary_untrusted", detail = "not_owned_by_current_user" }
  end
  if bit.band(lstat.mode or 0, 18) ~= 0 then
    return { ok = false, error = "binary_untrusted", detail = "group_or_world_writable" }
  end
  if bit.band(lstat.mode or 0, 73) == 0 then
    return { ok = false, error = "binary_not_executable", detail = "missing_exec_bit" }
  end
  local ok_sys, proc = pcall(vim.system, { path, "version" }, { text = true, timeout = 1200 })
  if not ok_sys or not proc then
    return { ok = false, error = "binary_exec_failed", detail = tostring(proc or "spawn_error") }
  end
  local ok_wait, res = pcall(proc.wait, proc, 1200)
  if not ok_wait or not res then
    return { ok = false, error = "binary_exec_failed", detail = "version_timeout" }
  end
  if res.code ~= 0 then
    local detail = vim.trim((res.stderr or "") .. " " .. (res.stdout or ""))
    if detail:find("exec format error", 1, true) or detail:find("Bad CPU type", 1, true)
      or detail:find("cannot execute", 1, true) or detail:find("Exec format", 1, true) then
      return { ok = false, error = "binary_arch_mismatch", detail = detail:sub(1, 200) }
    end
    return { ok = false, error = "binary_exec_failed", detail = (detail ~= "" and detail:sub(1, 200)) or ("exit_" .. tostring(res.code)) }
  end
  local parsed = nil
  for line in tostring(res.stdout or ""):gmatch("[^\r\n]+") do
    local ok_json, obj = pcall(vim.json.decode, line)
    if ok_json and type(obj) == "table" then
      parsed = obj
    end
  end
  if not parsed then
    return { ok = false, error = "binary_version_incompatible", detail = "invalid_version_output" }
  end
  if parsed.ok ~= true or parsed.backend ~= "go" then
    return { ok = false, error = "binary_version_incompatible", detail = "unexpected_backend" }
  end
  if tonumber(parsed.protocol) ~= PROTOCOL_VERSION then
    return {
      ok = false,
      error = "binary_version_incompatible",
      detail = "protocol_" .. tostring(parsed.protocol),
    }
  end
  return { ok = true, info = parsed }
end

local function extract_failure_reason(stderr, stdout)
  local text = tostring(stderr or "") .. "\n" .. tostring(stdout or "")
  local token = text:match("FAIL%s+([%w_%-]+)")
  local line = ""
  for l in (stderr or ""):gmatch("[^\r\n]+") do
    if l:find("FAIL", 1, true) then
      line = l
      break
    end
  end
  if #line > 300 then
    line = line:sub(1, 300)
  end
  -- Keep only a short diagnostic line; hub never prints secrets/text.
  line = line:gsub("[%c]", " ")
  return token, line
end

local function finish_waiters(key, result)
  local entry = waiters[key]
  if not entry then
    return
  end
  waiters[key] = nil
  local cbs = entry.callbacks
  for _, cb in ipairs(cbs) do
    schedule(cb, result)
  end
end

local function spawn_backend_process(settings, backend, cb)
  local exe, args
  if backend == "go" then
    exe = settings.go_binary
    args = { "serve", "--state-file", settings.state_file, "--managed" }
  else
    exe = settings.python
    args = { settings.hub_script, "serve", "--state-file", settings.state_file, "--managed" }
  end
  local out_pipe = uv.new_pipe(false)
  local err_pipe = uv.new_pipe(false)
  local stdout_buf = ""
  local stderr_buf = ""
  local exited = nil
  local handle = nil
  local pid = nil
  local ok_spawn, spawn_handle, spawned_pid = pcall(uv.spawn, exe, {
    args = args,
    stdio = { nil, out_pipe, err_pipe },
    detached = true,
  }, function(code, _sig)
    exited = code or -1
    if handle and not handle:is_closing() then
      pcall(handle.close, handle)
    end
  end)
  if not ok_spawn or not spawn_handle then
    pcall(function() out_pipe:close() end)
    pcall(function() err_pipe:close() end)
    cb({
      ok = false,
      error = "spawn_failed",
      reason = "spawn_failed",
      detail = tostring(spawn_handle or "spawn_error"):sub(1, 300),
    })
    return
  end
  handle = spawn_handle
  pid = tonumber(spawned_pid)
  if handle then
    pcall(handle.unref, handle)
  end
  procs[settings.state_file] = { handle = handle, pid = pid, backend = backend }

  pcall(function()
    out_pipe:read_start(function(_, chunk)
      if chunk then
        stdout_buf = stdout_buf .. chunk
        if #stdout_buf > 8192 then
          stdout_buf = stdout_buf:sub(-8192)
        end
      end
    end)
  end)
  pcall(function()
    err_pipe:read_start(function(_, chunk)
      if chunk then
        stderr_buf = stderr_buf .. chunk
        if #stderr_buf > 8192 then
          stderr_buf = stderr_buf:sub(-8192)
        end
      end
    end)
  end)

  local finished = false
  local probing = false
  local deadline = uv.now() + (tonumber(settings.start_timeout_ms) or 8000)
  local timer = uv.new_timer()

  local function close_pipes()
    pcall(function()
      if not out_pipe:is_closing() then
        pcall(out_pipe.read_stop, out_pipe)
        out_pipe:close()
      end
    end)
    pcall(function()
      if not err_pipe:is_closing() then
        pcall(err_pipe.read_stop, err_pipe)
        err_pipe:close()
      end
    end)
  end

  local function finish(result)
    if finished then
      return
    end
    finished = true
    stop_timer(timer)
    close_pipes()
    if result.ok then
      result.started = true
      result.backend = backend
    else
      local token, line = extract_failure_reason(stderr_buf, stdout_buf)
      result.reason = result.reason or token
      result.detail = result.detail or line
    end
    cb(result)
  end

  local function probe_once()
    if finished or probing then
      return
    end
    probing = true
    probe_settings(settings, 200, function(pr)
      probing = false
      if finished then
        return
      end
      if pr.status == "verified" then
        local h = pr.health or {}
        if backend == "go" and h.backend ~= "go" then
          finish({
            ok = false,
            error = "binary_version_incompatible",
            reason = "backend_mismatch",
            detail = tostring(h.backend or "unknown"),
          })
          return
        end
        finish({ ok = true, health = h, verified = true, managed = h.managed == true })
        return
      end
      if exited ~= nil then
        -- A competing start that lost the lock exits 0 after observing a ready hub.
        if exited == 0 then
          probing = true
          probe_settings(settings, 250, function(pr2)
            probing = false
            if pr2.status == "verified" then
              finish({ ok = true, health = pr2.health, verified = true,
                managed = pr2.health and pr2.health.managed == true })
            else
              finish({
                ok = false,
                error = "hub_start_exited",
                reason = "already_running_but_not_ready",
                detail = stdout_buf:sub(-200),
              })
            end
          end)
        else
          finish({
            ok = false,
            error = "hub_start_failed",
            reason = nil,
            detail = stderr_buf:sub(-300),
          })
        end
      end
    end)
  end

  timer:start(25, 60, function()
    vim.schedule(function()
      if finished then
        return
      end
      if uv.now() > deadline then
        -- Only our freshly spawned child is targeted; never kill unknown listeners.
        if pid then
          pcall(uv.kill, pid, "sigterm")
        end
        finish({
          ok = false,
          error = "hub_start_timeout",
          reason = "hub_start_timeout",
          detail = "health verification timed out",
        })
        return
      end
      probe_once()
    end)
  end)
end

local function start_backend_choice(settings, requested_backend, cb)
  if requested_backend == "go" then
    local v = validate_go_binary(settings)
    if not v.ok then
      if settings.fallback_to_python then
        spawn_backend_process(settings, "python", function(res)
          if res.ok then
            res.requested_backend = "go"
            res.fallback_reason = v.error
            res.fallback_detail = v.detail
          else
            local python_error = res.error
            res.error = "fallback_failed"
            res.fallback_reason = v.error
            res.cause = python_error
          end
          cb(res)
        end)
      else
        cb({
          ok = false,
          error = v.error,
          reason = v.error,
          detail = v.detail,
          definite = true,
          requested_backend = "go",
        })
      end
      return
    end
    spawn_backend_process(settings, "go", function(res)
      if res.ok then
        res.requested_backend = "go"
        cb(res)
        return
      end
      if settings.fallback_to_python then
        spawn_backend_process(settings, "python", function(res2)
          local go_error = res.error
          local go_detail = res.detail or res.reason
          if res2.ok then
            res2.requested_backend = "go"
            res2.fallback_reason = go_error
            res2.fallback_detail = go_detail
            res2.primary_failure = go_error
          else
            local python_error = res2.error
            res2.error = "fallback_failed"
            res2.fallback_reason = go_error
            res2.cause = python_error
          end
          cb(res2)
        end)
      else
        cb(res)
      end
    end)
    return
  end
  if settings.backend == "python" or requested_backend == "python" then
    -- Validate the hub script before spawning for a clearer diagnostic.
    local script = settings.hub_script
    if type(script) ~= "string" or vim.fn.filereadable(script) ~= 1 then
      cb({
        ok = false,
        error = "hub_script_missing",
        reason = "hub_script_missing",
        detail = tostring(script or ""),
        definite = true,
      })
      return
    end
  end
  spawn_backend_process(settings, "python", cb)
end

local function failure_result(pr)
  local status = pr.status or pr.error or "unknown"
  return {
    ok = false,
    error = status,
    reason = pr.reason or status,
    detail = pr.detail,
    definite = true,
    message = M.next_step(status),
    status = status,
  }
end

--- Ensure a verified hub is ready, coalescing concurrent starts and starting on demand.
---@param opts table|nil { backend? }
---@param cb fun(result: table)
function M.ensure_ready(opts, cb)
  if type(opts) == "function" then
    cb = opts
    opts = {}
  end
  opts = opts or {}
  cb = cb or function() end
  local settings = opts.settings or M.settings()
  if not settings.enabled then
    return schedule(cb, {
      ok = false,
      error = "disabled",
      reason = "disabled",
      definite = true,
      message = "local receiver integration is disabled (cmux/tmux targets not enabled)",
    })
  end
  if settings.legacy then
    return schedule(cb, { ok = true, legacy = true, settings = settings, verified = false })
  end
  if settings.state_error then
    return schedule(cb, failure_result({
      status = settings.state_error,
      reason = settings.state_reason or settings.state_error,
    }))
  end
  local state_key = settings.state_file
  if switching[state_key] then
    return schedule(cb, {
      ok = false,
      error = "hub_switching",
      reason = "hub_switching",
      definite = true,
      message = "本地接收端正在切换后端或停止，未发送；请稍后重新确认",
      status = "hub_switching",
    })
  end
  local requested_backend = opts.backend or settings.backend

  local key = state_key .. "|" .. tostring(requested_backend)
  local entry = waiters[key]
  if entry then
    table.insert(entry.callbacks, cb)
    return
  end
  entry = { callbacks = { cb } }
  waiters[key] = entry

  local function resolve(result)
    local e = waiters[key]
    if not e then
      return
    end
    waiters[key] = nil
    for _, waiter_cb in ipairs(e.callbacks) do
      schedule(waiter_cb, result)
    end
  end

  probe_settings(settings, settings.probe_timeout_ms, function(pr)
    if pr.status == "verified" then
      local h = pr.health or {}
      if h.draining then
        resolve({
          ok = false,
          error = "hub_draining",
          reason = "draining",
          definite = true,
          message = M.next_step("draining"),
          status = "draining",
        })
        return
      end
      resolve({
        ok = true,
        settings = settings,
        verified = true,
        health = h,
        managed = h.managed == true,
        backend = h.backend or settings.backend,
        started = false,
      })
      return
    end
    if pr.status == "hub_unavailable" then
      if not settings.auto_start then
        resolve(failure_result(pr))
        return
      end
      start_backend_choice(settings, requested_backend, function(res)
        if not res.ok then
          res.definite = true
          res.status = res.error
          local fallback_reason = res.fallback_reason
          res.message = fallback_reason
            and ("后端回退失败（" .. tostring(fallback_reason) .. "）")
            or M.next_step(res.error or "hub_unavailable")
          if fallback_reason then
            res.error = "fallback_failed"
          end
          resolve(res)
          return
        end
        resolve({
          ok = true,
          settings = settings,
          verified = true,
          health = res.health,
          managed = res.managed ~= false,
          backend = res.backend,
          requested_backend = res.requested_backend,
          fallback_reason = res.fallback_reason,
          fallback_detail = res.fallback_detail,
          primary_failure = res.primary_failure,
          started = true,
        })
      end)
      return
    end
    resolve(failure_result(pr))
  end)
end

local function wait_until_down(settings, timeout_ms, cb)
  local deadline = uv.now() + (timeout_ms or 8000)
  local timer = uv.new_timer()
  local done = false
  local probing = false
  local function finish(ok)
    if done then
      return
    end
    done = true
    stop_timer(timer)
    cb(ok)
  end
  timer:start(50, 80, function()
    vim.schedule(function()
      if done then
        return
      end
      if uv.now() > deadline then
        finish(false)
        return
      end
      if probing then
        return
      end
      probing = true
      probe_settings(settings, 150, function(pr)
        probing = false
        if done then
          return
        end
        if pr.status == "hub_unavailable" then
          finish(true)
        end
      end)
    end)
  end)
end

--- Explicit backend switch (used by tests and optional command). Blocks new ensure_ready
--- callers during switch, drains in-flight requests, waits for shutdown, then starts target.
function M.switch_backend(backend, opts, cb)
  if type(opts) == "function" then
    cb = opts
    opts = {}
  end
  opts = opts or {}
  cb = cb or function() end
  if backend ~= "python" and backend ~= "go" then
    return schedule(cb, { ok = false, error = "invalid_backend", definite = true })
  end
  local settings = opts.settings or M.settings()
  if not settings.enabled then
    return schedule(cb, { ok = false, error = "disabled", definite = true })
  end
  if settings.legacy then
    return schedule(cb, { ok = false, error = "legacy_mode", definite = true })
  end
  if settings.state_error then
    return schedule(cb, failure_result({
      status = settings.state_error,
      reason = settings.state_reason or settings.state_error,
    }))
  end
  local key = settings.state_file
  if switching[key] then
    return schedule(cb, { ok = false, error = "switch_in_progress", definite = true })
  end
  switching[key] = { backend = backend }

  local function finish(result)
    switching[key] = nil
    cb(result)
  end

  local function start_target()
    start_backend_choice(settings, backend, function(res)
      if not res.ok then
        if backend == "go" and res.fallback_reason then
          -- Fallback already attempted and failed inside start_backend_choice.
          finish({
            ok = false,
            error = res.fallback_reason,
            reason = res.fallback_reason,
            detail = res.detail or res.fallback_detail,
            fallback = true,
            recovered = false,
            active_backend = "none",
            definite = true,
          })
          return
        end
        res.definite = true
        finish(res)
        return
      end
      if backend == "go" and res.backend == "python" then
        finish({
          ok = false,
          error = res.fallback_reason or res.primary_failure or "go_unavailable",
          reason = res.fallback_reason or res.primary_failure or "go_unavailable",
          detail = res.fallback_detail,
          fallback = true,
          recovered = true,
          active_backend = "python",
          health = res.health,
          verified = true,
          definite = true,
          message = "Go 后端不可用，已恢复经验证的 Python 实例",
        })
        return
      end
      finish({
        ok = true,
        backend = res.backend,
        health = res.health,
        verified = true,
        managed = res.managed ~= false,
        switched = true,
      })
    end)
  end

  probe_settings(settings, settings.probe_timeout_ms, function(pr)
    if pr.status == "hub_unavailable" then
      start_target()
      return
    end
    if pr.status ~= "verified" then
      finish(failure_result(pr))
      return
    end
    local h = pr.health or {}
    if h.managed ~= true then
      finish({
        ok = false,
        error = "manual_instance",
        reason = "manual_instance",
        detail = "unmanaged hub instance is not stopped automatically",
        definite = true,
        message = "检测到手动管理的 Hub 实例；不会自动停止或接管",
      })
      return
    end
    http.signed_request({
      url = settings.url,
      path = "/control/shutdown",
      payload = { drain_ms = 1500 },
      role = "control",
      secret = settings.control_token,
      timeout_ms = 3000,
    }, function(res)
      if res.transport_error or res.status ~= 200 or type(res.data) ~= "table" or not res.data.ok then
        finish({
          ok = false,
          error = "shutdown_failed",
          reason = res.transport_error or ("http_" .. tostring(res.status)),
          detail = res.transport_error,
          definite = false,
        })
        return
      end
      wait_until_down(settings, 8000, function(down)
        if not down then
          finish({
            ok = false,
            error = "drain_timeout",
            reason = "hub_did_not_stop",
            definite = false,
          })
          return
        end
        start_target()
      end)
    end)
  end)
end

function M.reset()
  waiters = {}
  switching = {}
  for _, proc in pairs(procs) do
    if proc.handle and not proc.handle:is_closing() then
      pcall(proc.handle.close, proc.handle)
    end
  end
  procs = {}
end

return M
