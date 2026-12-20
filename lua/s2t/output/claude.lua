local fs = require("s2t.util.fs")
local http = require("s2t.output.receiver_http")
local receiver_manager = require("s2t.output.receiver_manager")

local uv = vim.uv or vim.loop

local M = {}

M.name = "claude"
M.agent = "claude"
M.probed_version = "2.1.348"
M.supported = true
M.fill_supported = true
M.submit_supported = true
M.channel = "plugin-function-hooks"
M.reason = nil

local ENV_KEYS = {
  CMUX_TUI_TERMINAL_ID = true,
  CMUX_SURFACE_ID = true,
  CMUX_WORKSPACE_ID = true,
  CMUX_TAB_ID = true,
  TMUX = true,
  TMUX_PANE = true,
}

local function process_tty(pid)
  if type(pid) ~= "number" or pid <= 0 then
    return nil
  end
  local ok, obj = pcall(vim.system, { "ps", "-o", "tty=", "-p", tostring(pid) }, { text = true, timeout = 1000 })
  if not ok or not obj then
    return nil
  end
  local wait_ok, res = pcall(obj.wait, obj, 1000)
  if not wait_ok then
    res = obj
  end
  if not res or res.code ~= 0 then
    return nil
  end
  local value = vim.trim(res.stdout or "")
  if value == "" or value == "?" or value == "??" or value == "-" then
    return nil
  end
  if value:sub(1, 5) == "/dev/" then
    return value
  end
  if value:sub(1, 4) == "pts/" or value:sub(1, 3) == "tty" then
    return "/dev/" .. value
  end
  return nil
end

local function ps_env_command(pid)
  if vim.fn.has("mac") == 1 then
    return { "ps", "-E", "-ww", "-p", tostring(pid) }
  end
  return { "ps", "eww", "-p", tostring(pid) }
end

local function read_env_tokens(pid)
  local ok, obj = pcall(vim.system, ps_env_command(pid), { text = true, timeout = 1000 })
  if not ok or not obj then
    return nil
  end
  local res
  local wait_ok, wait_res = pcall(obj.wait, obj, 1000)
  if wait_ok then
    res = wait_res
  else
    res = obj
  end
  if not res or res.code ~= 0 then
    return nil
  end
  local tokens = {}
  for token in (res.stdout or ""):gmatch("%S+") do
    local key, value = token:match("^([%w_]+)=(.+)$")
    -- Only retain cmux identity values; discard every other env var.
    if key and ENV_KEYS[key] then
      tokens[key] = value
    end
  end
  return tokens
end

local function pid_alive(pid)
  if type(pid) ~= "number" then
    return false
  end
  local ok, res = pcall(uv.kill, pid, 0)
  return ok and res == 0
end

local function sessions_dir(opts)
  if opts and opts.sessions_dir then
    return opts.sessions_dir
  end
  return vim.fn.expand("~/.claude/sessions")
end

--- Discover live interactive Claude Code sessions mapped to cmux surfaces.
--- The mapping uses the live process environment (CMUX_SURFACE_ID) so a
--- session disappears as soon as its process exits.
---@param opts table|nil
---@return table
local function in_tmux(env)
  return env ~= nil and type(env.TMUX) == "string" and env.TMUX ~= ""
    and type(env.TMUX_PANE) == "string" and env.TMUX_PANE ~= ""
end

local function cmux_surface_id(env)
  if type(env) ~= "table" then
    return nil
  end
  local terminal_id = env.CMUX_TUI_TERMINAL_ID
  if type(terminal_id) == "string" and terminal_id ~= "" then
    return terminal_id
  end
  local surface_id = env.CMUX_SURFACE_ID
  if type(surface_id) == "string" and surface_id ~= "" then
    return surface_id
  end
  return nil
end

--- Discover live interactive Claude Code sessions mapped to cmux surfaces.
--- Sessions nested inside tmux prefer the tmux location and are not reported
--- as cmux surfaces (R3).
function M.discover_sessions(opts)
  opts = opts or {}
  local dir = sessions_dir(opts)
  local files = vim.fn.glob(dir .. "/*.json", false, true)
  local sessions = {}
  if type(files) ~= "table" then
    return { ok = true, sessions = sessions }
  end
  for _, path in ipairs(files) do
    local ok, data = pcall(fs.read_json, path)
    if ok and type(data) == "table" and data.kind == "interactive" then
      local pid = tonumber(data.pid)
      if pid and pid_alive(pid) then
        local env = read_env_tokens(pid)
        local surface_id = cmux_surface_id(env)
        if env and not in_tmux(env) and surface_id then
          table.insert(sessions, {
            agent = M.agent,
            session_id = data.sessionId,
            pid = pid,
            name = data.name,
            status = data.status or "unknown",
            cwd = data.cwd,
            surface_id = surface_id,
            workspace_id = env.CMUX_WORKSPACE_ID,
            version = data.version,
            protocol = data.peerProtocol,
            messaging_socket = data.messagingSocketPath,
            features = data.peerFeatures,
          })
        end
      end
    end
  end
  return { ok = true, sessions = sessions }
end

--- Discover live Claude Code sessions running inside tmux panes. The hub
--- remains authoritative for delivery; this is for candidate enumeration.
function M.discover_tmux_sessions(opts)
  opts = opts or {}
  if opts.local_sessions then
    return { ok = true, sessions = vim.deepcopy(opts.local_sessions) }
  end
  local dir = sessions_dir(opts)
  local files = vim.fn.glob(dir .. "/*.json", false, true)
  local sessions = {}
  if type(files) ~= "table" then
    return { ok = true, sessions = sessions }
  end
  for _, path in ipairs(files) do
    local ok, data = pcall(fs.read_json, path)
    if ok and type(data) == "table" and data.kind == "interactive" then
      local pid = tonumber(data.pid)
      if pid and pid_alive(pid) then
        local env = read_env_tokens(pid)
        if in_tmux(env) then
          local tty = process_tty(pid)
          if tty then
            table.insert(sessions, {
              agent = M.agent,
              session_id = data.sessionId,
              pid = pid,
              name = data.name,
              status = data.status or "unknown",
              cwd = data.cwd,
              tty = tty,
              version = data.version,
            })
          end
        end
      end
    end
  end
  return { ok = true, sessions = sessions }
end

function M.receiver_settings()
  local s = receiver_manager.settings()
  return {
    url = s.url,
    token = s.control_token,
    hub_timeout_ms = s.hub_timeout_ms,
    state_file = s.state_file,
    enabled = s.enabled,
    legacy = s.legacy,
    compatibility = s.compatibility,
    backend = s.backend,
  }
end

local function schedule_reject(cb, req, code, message, definite, status)
  vim.schedule(function()
    cb({
      ok = false,
      status = status or (definite == false and "unknown" or "failed"),
      definite = definite ~= false,
      code = code,
      message = message,
      request_id = req and req.request_id,
      target_version = req and req.target_version,
      action = req and req.action,
    })
  end)
end

local function map_response(req, res, settings, on_done)
  if res.transport_error then
    local connected_and_wrote = res.connected == true and res.wrote == true
    local definite = not (connected_and_wrote and res.transport_error ~= "write_failed")
    if res.transport_error == "invalid_url" then
      on_done({
        ok = false, status = "failed", definite = true,
        code = "receiver_unconfigured",
        message = "Claude 接收端地址无效，未发送",
        request_id = req.request_id,
        target_version = req.target_version,
        action = req.action,
      })
      return
    end
    if res.transport_error == "receipt_lost" or res.transport_error == "write_failed"
      or res.transport_error == "read_failed" then
      definite = false
    end
    local proof_failure = res.transport_error == "server_proof_failed"
    on_done({
      ok = false,
      status = definite and "failed" or "unknown",
      definite = definite,
      code = proof_failure and "server_proof_failed"
        or (definite and (res.code or "hub_unavailable") or "receipt_lost"),
      message = proof_failure and "本地 Claude 接收端身份验证失败，正文未发送"
        or (definite
          and "本地 Claude 接收端不可用，未发送"
          or "本地 Claude 接收端回执丢失，结果未知；请先核对接收端"),
      request_id = req.request_id,
      target_version = req.target_version,
      action = req.action,
    })
    return
  end
  local status = res.status or res.http_status
  local data = res.data
  if status == 401 or status == 403 then
    local code = "receiver_auth_failed"
    on_done({
      ok = false,
      status = "failed",
      definite = true,
      code = code,
      http_error = type(data) == "table" and data.error or nil,
      message = "本地 Claude 接收端拒绝了控制认证（请确认状态文件与 Hub 一致）",
      request_id = req.request_id,
      target_version = req.target_version,
      action = req.action,
    })
    return
  end
  if type(data) ~= "table" then
    on_done({
      ok = false,
      status = "failed",
      definite = true,
      code = "hub_bad_response",
      message = "本地 Claude 接收端响应格式无效",
      request_id = req.request_id,
      target_version = req.target_version,
      action = req.action,
    })
    return
  end
  if status and status >= 400 then
    on_done({
      ok = false,
      status = "failed",
      definite = true,
      code = data.error or "hub_error",
      message = "本地 Claude 接收端拒绝了该请求",
      request_id = req.request_id,
      target_version = req.target_version,
      action = req.action,
    })
    return
  end
  if data.request_id == nil then
    data.request_id = req.request_id
  end
  if data.target_version == nil then
    data.target_version = req.target_version
  end
  if data.action == nil then
    data.action = req.action
  end
  on_done(data)
end

local function request_revoked(req)
  if type(req) ~= "table" then
    return true
  end
  if req.managed_by_dispatch == true then
    local ok_d, dispatch_mod = pcall(require, "s2t.output.dispatch")
    if not ok_d or type(dispatch_mod) ~= "table"
      or type(dispatch_mod.is_request_active) ~= "function"
      or dispatch_mod.is_request_active(req.request_id) ~= true then
      return true
    end
  end
  local target = req.target or {}
  if target.auth_id ~= nil then
    local ok_t, target_mod = pcall(require, "s2t.core.target")
    if not ok_t or type(target_mod) ~= "table"
      or type(target_mod.is_authorized) ~= "function"
      or target_mod.is_authorized(req.tabpage, target.auth_id) ~= true then
      return true
    end
  end
  return false
end

--- Send a guarded fill/submit request to the local Claude receiver hub.
--- The hub routes it to the live in-session plugin bound to the target session.
--- @param req table
--- @param cb fun(result: table)
function M.request(req, cb)
  cb = cb or function() end
  if req and req.managed_by_dispatch == true and request_revoked(req) then
    schedule_reject(cb, req, "authorization_revoked", "目标授权已撤销，未发送", true)
    return
  end
  local settings = receiver_manager.settings()
  if not settings.enabled then
    schedule_reject(cb, req, "cmux_disabled",
      "本地接收端未启用（cmux 与本机 tmux 均已关闭），未发送", true)
    return
  end
  if settings.legacy then
    local token = settings.control_token
    if not token or token == "" then
      schedule_reject(cb, req, "receiver_not_configured",
        "Claude 旧版兼容模式缺少控制凭据，未发送", true)
      return
    end
    local target = (req and req.target) or {}
    local payload = {
      request_id = req.request_id,
      target_version = req.target_version,
      action = req.action,
      text = req.text,
      target = {
        session_id = target.session_id,
        surface_id = target.surface_id,
        workspace_id = target.legacy_workspace_id or target.workspace_id,
        agent = target.agent,
        generation = target.generation,
        source = target.source,
        location = target.location,
      },
      timeout_ms = settings.hub_timeout_ms,
    }
    local raw = http.encode_body(payload)
    local adapter_timeout = settings.hub_timeout_ms + 1000
    http.request({
      url = settings.url,
      method = "POST",
      path = "/request",
      headers = {
        ["Content-Type"] = "application/json",
        ["X-S2T-Control-Token"] = tostring(token),
      },
      body = raw,
      timeout_ms = adapter_timeout,
    }, function(res)
      map_response(req, res, settings, cb)
    end)
    return
  end

  receiver_manager.ensure_ready(function(ready)
    if not ready or not ready.ok then
      local code = (ready and ready.error) or "hub_unavailable"
      local message = (ready and ready.message)
        or (ready and ready.reason) or "本地 Claude 接收端不可用，未发送"
      if code == "unconfigured" then
        code = "receiver_not_configured"
      end
      schedule_reject(cb, req, code, message, true)
      return
    end
    if request_revoked(req) then
      schedule_reject(cb, req, "authorization_revoked", "目标授权已撤销，未发送", true)
      return
    end
    local active = ready.settings or settings
    local target = (req and req.target) or {}
    local payload = {
      request_id = req.request_id,
      target_version = req.target_version,
      action = req.action,
      text = req.text,
      target = {
        session_id = target.session_id,
        surface_id = target.surface_id,
        workspace_id = target.legacy_workspace_id or target.workspace_id,
        agent = target.agent,
        generation = target.generation,
        source = target.source,
        location = target.location,
      },
      timeout_ms = active.hub_timeout_ms,
    }
    local adapter_timeout = active.hub_timeout_ms + 1000
    http.request_with_server_proof({
      url = active.url,
      method = "POST",
      path = "/request",
      payload = payload,
      role = "control",
      secret = active.control_token,
      timeout_ms = adapter_timeout,
    }, function(res)
      map_response(req, res, active, cb)
    end)
  end)
end

--- Expose helpers used by commands/tests for signed control operations.
function M.signed_request(path, payload, timeout_ms, cb)
  local settings = receiver_manager.settings()
  if settings.legacy or not settings.configured then
    vim.schedule(function()
      cb({ transport_error = "not_configured", definite = true, status = 0, data = nil })
    end)
    return
  end
  http.signed_request({
    url = settings.url,
    path = path,
    payload = payload or {},
    role = "control",
    secret = settings.control_token,
    timeout_ms = timeout_ms or 1500,
  }, cb)
end

return M
