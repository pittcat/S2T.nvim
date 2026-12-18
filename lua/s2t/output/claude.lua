local fs = require("s2t.util.fs")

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
  CMUX_SURFACE_ID = true,
  CMUX_WORKSPACE_ID = true,
  CMUX_TAB_ID = true,
}

local function read_env_tokens(pid)
  local ok, obj = pcall(vim.system, { "ps", "eww", "-p", tostring(pid) }, { text = true, timeout = 1000 })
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
        if env and env.CMUX_SURFACE_ID and env.CMUX_SURFACE_ID ~= "" then
          table.insert(sessions, {
            agent = M.agent,
            session_id = data.sessionId,
            pid = pid,
            name = data.name,
            status = data.status or "unknown",
            cwd = data.cwd,
            surface_id = env.CMUX_SURFACE_ID,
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

local function receiver_settings()
  local cfg = require("s2t.config").get()
  local cmux_cfg = (cfg.output and cfg.output.cmux) or {}
  local rc = cmux_cfg.claude_receiver or {}
  local state_path = rc.state_file
  if not state_path and cfg.paths and cfg.paths.base_dir then
    state_path = fs.join(cfg.paths.base_dir, "claude-receiver.json")
  end
  local state = {}
  if state_path and fs.exists(state_path) then
    local ok, decoded = pcall(fs.read_json, state_path)
    if ok and type(decoded) == "table" then
      state = decoded
    end
  end
  local url = rc.url or state.url
  local port = state.port
  if not url and port then
    url = "http://127.0.0.1:" .. tostring(port)
  end
  url = url or "http://127.0.0.1:39271"
  local token = rc.token or rc.control_token or state.control_token
  local dispatch_timeout = cmux_cfg.dispatch_timeout_ms or 5000
  local hub_timeout = rc.timeout_ms
  if not hub_timeout then
    hub_timeout = math.max(100, dispatch_timeout - math.min(600, math.floor(dispatch_timeout / 4)))
  end
  return {
    url = url,
    token = token,
    hub_timeout_ms = hub_timeout,
    state_file = state_path,
  }
end

function M.receiver_settings()
  return receiver_settings()
end

local function parse_loopback_url(url)
  local host, port = tostring(url or ""):match("^http://([^/:]+):(%d+)/*$")
  if not host or (host ~= "127.0.0.1" and host ~= "localhost") then
    return nil
  end
  port = tonumber(port)
  if not port or port < 1 or port > 65535 then
    return nil
  end
  return host, port
end

local function post_json(url, token, payload, timeout_ms, cb)
  local host, port = parse_loopback_url(url)
  if not host then
    vim.schedule(function()
      cb({ transport_error = "invalid_url", definite = true, code = "receiver_unconfigured" })
    end)
    return
  end
  if type(token) ~= "string" or token == "" or token:find("[\r\n]") then
    vim.schedule(function()
      cb({ transport_error = "invalid_token", definite = true, code = "receiver_unconfigured" })
    end)
    return
  end
  local body = vim.json.encode(payload)
  local request = table.concat({
    "POST /request HTTP/1.1",
    "Host: " .. host .. ":" .. tostring(port),
    "Content-Type: application/json",
    "Content-Length: " .. tostring(#body),
    "X-S2T-Control-Token: " .. token,
    "Connection: close",
    "",
    body,
  }, "\r\n")

  local tcp = uv.new_tcp()
  local timer = uv.new_timer()
  local chunks = {}
  local finished = false
  local connected = false
  local wrote = false

  local function close_all()
    if not timer:is_closing() then
      timer:stop()
      timer:close()
    end
    if tcp and not tcp:is_closing() then
      pcall(tcp.read_stop, tcp)
      tcp:close()
    end
  end

  local function finish(result)
    if finished then
      return
    end
    finished = true
    close_all()
    vim.schedule(function()
      cb(result)
    end)
  end

  local function parse_response(raw)
    local head, rest = raw:match("^(.-)\r\n\r\n(.*)$")
    if not head then
      return nil, nil
    end
    local status = tonumber(head:match("^HTTP/%d%.%d%s+(%d+)"))
    local data = nil
    if rest and rest ~= "" then
      local ok, decoded = pcall(vim.json.decode, rest)
      if ok and type(decoded) == "table" then
        data = decoded
      end
    end
    return status, data
  end

  timer:start(timeout_ms, 0, function()
    finish({
      transport_error = connected and wrote and "receipt_lost" or "connect_timeout",
      definite = not (connected and wrote),
      code = connected and wrote and "receipt_lost" or "hub_unavailable",
    })
  end)

  local ok_connect, connect_err = pcall(tcp.connect, tcp, host, port, function(err)
    if err then
      finish({ transport_error = "connect_failed", definite = true, code = "hub_unavailable" })
      return
    end
    connected = true
    wrote = true
    local ok_write, write_err = pcall(tcp.write, tcp, request, function(werr)
      if werr then
        finish({ transport_error = "write_failed", definite = false, code = "receipt_lost" })
      end
    end)
    if not ok_write then
      finish({ transport_error = "write_failed", definite = false, code = "receipt_lost", detail = tostring(write_err) })
    end
    tcp:read_start(function(rerr, chunk)
      if rerr then
        finish({ transport_error = "read_failed", definite = false, code = "receipt_lost" })
        return
      end
      if chunk and chunk ~= "" then
        table.insert(chunks, chunk)
        return
      end
      local raw = table.concat(chunks)
      local status, data = parse_response(raw)
      if not status then
        finish({ transport_error = "invalid_response", definite = false, code = "receipt_lost" })
        return
      end
      if status == 401 or status == 403 then
        finish({
          transport_error = "auth_failed",
          definite = true,
          code = "receiver_auth_failed",
          http_status = status,
        })
        return
      end
      if type(data) ~= "table" then
        finish({ transport_error = "invalid_body", definite = true, code = "hub_bad_response", http_status = status })
        return
      end
      finish({ http_status = status, data = data })
    end)
  end)
  if not ok_connect then
    finish({ transport_error = "connect_failed", definite = true, code = "hub_unavailable", detail = tostring(connect_err) })
  end
end

--- Send a guarded fill/submit request to the local Claude receiver hub.
--- The hub routes it to the live in-session plugin bound to the target session.
---@param req table
---@param cb fun(result: table)
function M.request(req, cb)
  cb = cb or function() end
  local settings = receiver_settings()
  local function reject(code, message, definite)
    vim.schedule(function()
      cb({
        ok = false,
        status = "failed",
        definite = definite ~= false,
        code = code,
        message = message,
        request_id = req and req.request_id,
        target_version = req and req.target_version,
        action = req and req.action,
      })
    end)
  end
  if not settings.token or settings.token == "" then
    reject(
      "receiver_not_configured",
      "Claude 接收端未配置：请运行 claude_receiver_hub.py setup 并启动 serve，重启会话时使用 --plugin-dir 加载生成的插件",
      true
    )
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
      workspace_id = target.workspace_id,
    },
    timeout_ms = settings.hub_timeout_ms,
  }
  local adapter_timeout = settings.hub_timeout_ms + 1000
  post_json(settings.url, settings.token, payload, adapter_timeout, function(res)
    if res.transport_error then
      local definite = res.definite ~= false
      cb({
        ok = false,
        status = definite and "failed" or "unknown",
        definite = definite,
        code = res.code,
        message = definite and "本地 Claude 接收端不可用，未发送"
          or "本地 Claude 接收端回执丢失，结果未知；请先核对接收端",
        request_id = req.request_id,
        target_version = req.target_version,
        action = req.action,
      })
      return
    end
    local data = res.data
    if type(data) ~= "table" then
      cb({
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
    if res.http_status and res.http_status >= 400 then
      cb({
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
    cb(data)
  end)
end

return M
