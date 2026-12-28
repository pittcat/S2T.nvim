-- SSH transport and remote provider client (KTD4/KTD5).
-- Invokes a fixed user-level remote helper over OpenSSH without a PTY using
-- length-limited stdio JSON frames. The confirmed body is only written to the
-- channel after a correlated ready frame for the same target binding; once the
-- body frame is handed to the transport any timeout/disconnect/mismatch is
-- reported as unknown and locked by dispatch (no automatic replay).
local log = require("s2t.util.log")
local fs = require("s2t.util.fs")
local uuid = require("s2t.util.uuid")

local uv = vim.uv or vim.loop

local M = {}

M.name = "ssh"
M.channel = "ssh-stdio-helper"
M.boundary_enforced = true
M.supported = true
M.fill_supported = true
M.submit_supported = true
M.reason = nil

local MAX_FRAME_BYTES = 65536
local REMOTE_HELPER_COMMAND =
  'exec python3 -I -B "$HOME/.local/share/nvim/s2t/bin/s2t-remote.py" serve'

local function tmux_config()
  local ok, cfg_mod = pcall(require, "s2t.config")
  if not ok then
    return {}
  end
  local cfg = cfg_mod.get()
  return (cfg.output and cfg.output.tmux) or {}
end

local function valid_alias(alias)
  local ok, target_mod = pcall(require, "s2t.core.target")
  if ok and type(target_mod) == "table" and type(target_mod.is_valid_ssh_alias) == "function" then
    return target_mod.is_valid_ssh_alias(alias)
  end
  return type(alias) == "string" and alias ~= "" and alias:sub(1, 1) ~= "-"
    and alias:find("[%s%c]") == nil
end

function M.host_config(alias)
  if not valid_alias(alias) then
    return nil
  end
  local cfg = tmux_config()
  if cfg.enabled ~= true then
    return nil
  end
  for _, host in ipairs(type(cfg.hosts) == "table" and cfg.hosts or {}) do
    if type(host) == "table" and host.ssh == alias then
      return {
        ssh = alias,
        alias = type(host.alias) == "string" and host.alias ~= "" and host.alias or alias,
        socket = host.socket,
        dispatch_timeout_ms = host.dispatch_timeout_ms,
      }
    end
  end
  return nil
end

local function host_timeout_ms(host_cfg, opts)
  opts = opts or {}
  if type(opts.timeout_ms) == "number" and opts.timeout_ms > 0 then
    return opts.timeout_ms
  end
  if host_cfg and type(host_cfg.dispatch_timeout_ms) == "number" then
    return host_cfg.dispatch_timeout_ms
  end
  local cfg = tmux_config()
  if type(cfg.dispatch_timeout_ms) == "number" then
    return cfg.dispatch_timeout_ms
  end
  return 5000
end

local function current_uid()
  if type(uv.getuid) == "function" then
    local ok, uid = pcall(uv.getuid)
    if ok and type(uid) == "number" then
      return uid
    end
  end
  return tonumber(vim.fn.system({ "id", "-u" })) or 0
end

local function control_dir()
  -- ControlPath has a ~104 byte socket limit; use a short per-user path under
  -- the OS temp dir with a home-derived suffix and verify ownership. %C in
  -- the pattern hashes user, host and port so reuse is isolated per destination.
  local ok, cfg_mod = pcall(require, "s2t.config")
  local cfg = ok and cfg_mod.get() or {}
  local base = cfg.paths and cfg.paths.base_dir
  if type(base) ~= "string" or base == "" then
    base = fs.join(vim.fn.stdpath("data"), "s2t")
  end
  local home = type(vim.env.HOME) == "string" and vim.env.HOME or base
  local suffix = vim.fn.sha256(home):sub(1, 8)
  local tmp_root = vim.fn.isdirectory("/tmp") == 1 and "/tmp"
    or vim.fn.fnamemodify(vim.fn.tempname(), ":h")
  local dir = string.format("%s/s2t-ssh-%d-%s", tmp_root, current_uid(), suffix)
  local st = uv.fs_lstat(dir)
  if st and (st.type == "link" or st.type ~= "directory" or (st.uid ~= nil and st.uid ~= current_uid())) then
    -- Unsafe pre-existing path: fail closed via a uniquely named directory.
    dir = fs.join(vim.fn.tempname(), "ssh-mux")
  end
  fs.ensure_dir(dir)
  fs.chmod(dir, 448) -- 0700
  return dir
end

--- Build the OpenSSH argv array for a configured alias (KTD5). No shell
--- interpolation is used; options force BatchMode, strict host key checking,
--- connect timeout, no PTY and per-user/destination control multiplexing.
function M.ssh_argv(alias, opts)
  opts = opts or {}
  local binary = "ssh"
  if type(vim.env.S2T_SSH_BIN) == "string" and vim.env.S2T_SSH_BIN ~= "" then
    binary = vim.env.S2T_SSH_BIN
  end
  local connect_s = math.max(1, math.floor((opts.connect_timeout_ms or 4000) / 1000))
  local control_path = fs.join(control_dir(), "%r-%C")
  local remote_command = opts.remote_command or REMOTE_HELPER_COMMAND
  return {
    binary,
    "-T",
    "-o", "BatchMode=yes",
    "-o", "StrictHostKeyChecking=yes",
    "-o", "ConnectTimeout=" .. tostring(connect_s),
    "-o", "ControlMaster=auto",
    "-o", "ControlPersist=60",
    "-o", "ControlPath=" .. control_path,
    alias,
    remote_command,
  }
end

local function encode_frame(obj)
  local ok, raw = pcall(vim.json.encode, obj)
  if not ok or type(raw) ~= "string" then
    return nil, "encode_failed"
  end
  if #raw > MAX_FRAME_BYTES then
    return nil, "frame_too_large"
  end
  return raw .. "\n", nil
end

local function decode_frame(line)
  if type(line) ~= "string" then
    return nil, "invalid_frame"
  end
  if #line > MAX_FRAME_BYTES then
    return nil, "frame_too_large"
  end
  if vim.trim(line) == "" then
    return nil, "empty_frame"
  end
  local ok, obj = pcall(vim.json.decode, line)
  if not ok or type(obj) ~= "table" then
    return nil, "invalid_json"
  end
  return obj, nil
end

local function classify_ssh_exit(code, signal, stderr)
  if signal and signal ~= 0 then
    return "ssh_timeout", "SSH 连接超时"
  end
  local lower = tostring(stderr or ""):lower()
  if lower:find("remote host identification has changed", 1, true)
    or lower:find("host key verification failed", 1, true)
    or lower:find("offending", 1, true) then
    return "host_key_changed", "SSH 主机密钥校验失败或已变更，未发送"
  end
  if lower:find("permission denied", 1, true) then
    return "ssh_auth_failed", "SSH 认证失败，未发送"
  end
  if lower:find("could not resolve hostname", 1, true)
    or lower:find("connection timed out", 1, true)
    or lower:find("connection refused", 1, true)
    or lower:find("no route to host", 1, true)
    or lower:find("operation timed out", 1, true)
    or lower:find("network is unreachable", 1, true) then
    return "ssh_unreachable", "SSH 主机不可达，未发送"
  end
  if lower:find("command not found", 1, true)
    or lower:find("no such file or directory", 1, true)
    or lower:find("not found", 1, true) then
    return "helper_missing", "远端代理缺失或未安装，未发送"
  end
  return "ssh_failed", "SSH 通道失败，未发送"
end

local function stop_timer(timer)
  if timer and not timer:is_closing() then
    pcall(timer.stop, timer)
    pcall(timer.close, timer)
  end
end

local function short_text(text)
  text = tostring(text or "")
  if #text > 200 then
    text = text:sub(1, 200)
  end
  return text:gsub("[%c]", " ")
end

--- Spawn the remote helper channel. hooks: on_frame(frame), on_exit(code,
--- signal, stderr), on_protocol_error(code), on_write_error(err).
local function start_channel(alias, opts, hooks)
  hooks = hooks or {}
  local argv = M.ssh_argv(alias, opts)
  local in_pipe = uv.new_pipe(false)
  local out_pipe = uv.new_pipe(false)
  local err_pipe = uv.new_pipe(false)
  if not in_pipe or not out_pipe or not err_pipe then
    if in_pipe then pcall(in_pipe.close, in_pipe) end
    if out_pipe then pcall(out_pipe.close, out_pipe) end
    if err_pipe then pcall(err_pipe.close, err_pipe) end
    vim.schedule(function()
      if hooks.on_protocol_error then
        hooks.on_protocol_error("spawn_failed")
      end
    end)
    return nil
  end
  local channel = {
    alias = alias,
    argv = argv,
    finished = false,
    closed = false,
    stderr = "",
    stdout_buf = "",
    pid = nil,
    handle = nil,
    timer = nil,
  }
  local function close_pipes()
    for _, pipe in ipairs({ in_pipe, out_pipe, err_pipe }) do
      if pipe and not pipe:is_closing() then
        pcall(function()
          pcall(pipe.read_stop, pipe)
        end)
        pcall(pipe.close, pipe)
      end
    end
  end
  channel.close = function()
    if channel.closed then
      return
    end
    channel.closed = true
    stop_timer(channel.timer)
    if channel.handle and not channel.handle:is_closing() then
      pcall(channel.handle.close, channel.handle)
    end
    close_pipes()
  end
  channel.kill = function()
    if channel.finished then
      return
    end
    if channel.pid then
      pcall(uv.kill, channel.pid, "sigterm")
      channel.timer = uv.new_timer()
      if channel.timer then
        channel.timer:start(400, 0, function()
          vim.schedule(function()
            if not channel.finished and channel.pid then
              pcall(uv.kill, channel.pid, "sigkill")
            end
            stop_timer(channel.timer)
          end)
        end)
      end
    end
  end
  local ok_spawn, spawn_handle, spawned_pid = pcall(uv.spawn, argv[1], {
    args = vim.list_slice(argv, 2),
    stdio = { in_pipe, out_pipe, err_pipe },
  }, function(code, sig)
    vim.schedule(function()
      if not channel.finished then
        channel.finished = true
        stop_timer(channel.timer)
        if channel.handle and not channel.handle:is_closing() then
          pcall(channel.handle.close, channel.handle)
        end
        close_pipes()
        if hooks.on_exit then
          hooks.on_exit(code, sig, channel.stderr)
        end
      end
    end)
  end)
  if not ok_spawn or not spawn_handle then
    pcall(close_pipes)
    vim.schedule(function()
      if hooks.on_protocol_error then
        hooks.on_protocol_error("spawn_failed")
      end
    end)
    return nil
  end
  channel.handle = spawn_handle
  channel.pid = spawned_pid
  channel.send = function(obj)
    if channel.closed or channel.finished then
      return false, "channel_closed"
    end
    local raw, err = encode_frame(obj)
    if not raw then
      return false, err
    end
    local ok_write = pcall(function()
      in_pipe:write(raw, function(write_err)
        if write_err then
          vim.schedule(function()
            if not channel.finished and hooks.on_write_error then
              hooks.on_write_error(write_err)
            end
          end)
        end
      end)
    end)
    if not ok_write then
      return false, "write_failed"
    end
    return true, nil
  end
  local function fail_protocol(code)
    if channel.finished then
      return
    end
    if hooks.on_protocol_error then
      hooks.on_protocol_error(code)
    else
      channel.kill()
    end
  end
  pcall(function()
    out_pipe:read_start(function(err, chunk)
      if err then
        vim.schedule(function()
          fail_protocol("stream_error")
        end)
        return
      end
      if not chunk then
        return
      end
      vim.schedule(function()
        if channel.finished then
          return
        end
        channel.stdout_buf = channel.stdout_buf .. chunk
        while true do
          local nl = channel.stdout_buf:find("\n", 1, true)
          if not nl then
            if #channel.stdout_buf > MAX_FRAME_BYTES then
              channel.stdout_buf = ""
              fail_protocol("frame_too_large")
            end
            break
          end
          local line = channel.stdout_buf:sub(1, nl - 1)
          channel.stdout_buf = channel.stdout_buf:sub(nl + 1)
          if #line > MAX_FRAME_BYTES then
            fail_protocol("frame_too_large")
            break
          end
          local frame, derr = decode_frame(line)
          if not frame then
            fail_protocol("ssh_bad_frame")
            break
          end
          if hooks.on_frame then
            hooks.on_frame(frame)
          end
          if channel.finished then
            break
          end
        end
      end)
    end)
  end)
  pcall(function()
    err_pipe:read_start(function(_, chunk)
      if chunk then
        channel.stderr = channel.stderr .. chunk
        if #channel.stderr > 4096 then
          channel.stderr = channel.stderr:sub(-4096)
        end
      end
    end)
  end)
  return channel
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

local function is_ssh_tty_location(loc)
  return type(loc) == "table" and loc.type == "ssh_tty"
end

local function tty_short(tty)
  if type(tty) ~= "string" or tty == "" then
    return "?"
  end
  return (tty:gsub("^/dev/", ""))
end

local function session_short(value)
  if type(value) ~= "string" or value == "" then
    return "-"
  end
  local compact = value:gsub("[^%w]", "")
  if compact == "" then
    return value:sub(1, 8)
  end
  return compact:sub(1, 8)
end

local function agent_display(agent)
  if agent == "claude" then return "Claude" end
  if agent == "pi" then return "Pi" end
  if agent == "omp" then return "OMP" end
  return tostring(agent or "Agent")
end

local function location_matches(a, b)
  if type(a) ~= "table" or type(b) ~= "table" then
    return false
  end
  if a.type ~= b.type then
    return false
  end
  if a.type == "ssh_tty" then
    return type(a.location_id) == "string" and a.location_id ~= ""
      and type(b.location_id) == "string" and b.location_id ~= ""
      and a.location_id == b.location_id
      and type(a.tty) == "string" and a.tty ~= ""
      and a.tty == b.tty
  end
  if a.type ~= "tmux" then
    return false
  end
  return tostring(a.pane_id) == tostring(b.pane_id)
    and tostring(a.socket) == tostring(b.socket)
    and tostring(a.server_pid) == tostring(b.server_pid)
    and tostring(a.server_start) == tostring(b.server_start)
end

local function target_payload(target)
  return {
    session_id = target.session_id,
    agent = target.agent or target.kind,
    generation = target.generation,
    location = vim.deepcopy(target.location),
    source = "ssh",
    host = target.host,
  }
end

local function build_label(host_alias, binding, fallback)
  if type(binding) ~= "table" then
    return fallback
  end
  local loc = type(binding.location) == "table" and binding.location or {}
  if loc.type == "ssh_tty" then
    return string.format("%s · SSH · %s · %s · %s",
      tostring(host_alias or binding.host or "?"),
      tty_short(loc.tty or binding.tty),
      agent_display(binding.agent or binding.kind),
      session_short(binding.session_id))
  end
  local pane = loc.pane_id or binding.pane_id or "?"
  return string.format("%s · %s · %s · %s", tostring(host_alias or "?"),
    tostring(binding.session_name or binding.session_title or "?"),
    tostring(binding.window_name or binding.window_title or "?"),
    tostring(pane))
end

local function target_from_binding(original, host_cfg, binding)
  local fresh = vim.deepcopy(original)
  fresh.source = "ssh"
  fresh.host = host_cfg.ssh
  fresh.host_label = host_cfg.alias
  fresh.session_id = binding.session_id or original.session_id
  fresh.agent = binding.agent or original.agent
  fresh.generation = binding.generation ~= nil and binding.generation or original.generation
  fresh.location = vim.deepcopy(binding.location or original.location)
  fresh.actions = normalize_actions(binding.actions) or original.actions
  fresh.capability_reason = binding.capability_reason or original.capability_reason
  fresh.terminal = binding.terminal or original.terminal
  if is_ssh_tty_location(fresh.location) then
    fresh.tty = binding.tty or fresh.location.tty or original.tty
    if type(fresh.terminal) ~= "table" or fresh.terminal.kind ~= "ssh_tty" then
      fresh.terminal = { kind = "ssh_tty", tty = fresh.tty }
    end
    fresh.session_name = nil
    fresh.session_title = nil
    fresh.window_name = nil
    fresh.window_title = nil
    fresh.pane_id = nil
    fresh.pane_tty = nil
    fresh.visible = nil
    fresh.attached = nil
    fresh.hidden_reason = nil
    fresh.metadata_only = true
    fresh.screen_preview = false
    fresh.foreground = binding.foreground
  else
    fresh.session_name = binding.session_name or original.session_name
    fresh.session_title = binding.session_name or original.session_title
    fresh.window_name = binding.window_name or original.window_name
    fresh.window_title = binding.window_name or original.window_title
    fresh.window_index = binding.window_index or original.window_index
    fresh.pane_index = binding.pane_index or original.pane_index
    fresh.pane_id = binding.location and binding.location.pane_id or original.pane_id
    fresh.pane_tty = binding.pane_tty or original.pane_tty
    fresh.visible = binding.visible == true
    fresh.attached = binding.attached == true
    fresh.hidden_reason = binding.hidden_reason
  end
  fresh.label = binding.label or build_label(host_cfg.alias, binding, original.label)
  if is_ssh_tty_location(fresh.location) then
    fresh.label = build_label(host_cfg.alias, fresh, original.label)
  end
  return fresh
end

-- ---------- generic one-shot helper RPC (non-dispatch operations) ----------
local function rpc(host_cfg, frame, opts, cb)
  opts = opts or {}
  cb = cb or function() end
  local timeout_ms = host_timeout_ms(host_cfg, opts)
  local channel
  local done = false
  local timer
  local function finish_error(code, message)
    if done then
      return
    end
    done = true
    stop_timer(timer)
    if channel then
      channel.kill()
    end
    vim.schedule(function()
      cb({ ok = false, error = code, message = message or code })
    end)
  end
  timer = uv.new_timer()
  if timer then
    timer:start(timeout_ms, 0, function()
      vim.schedule(function()
        finish_error("host_timeout", "远端主机响应超时，未发送")
      end)
    end)
  end
  channel = start_channel(host_cfg.ssh, opts, {
    on_frame = function(resp)
      if done then
        return
      end
      done = true
      stop_timer(timer)
      channel.finished = true
      if channel.handle and not channel.handle:is_closing() then
        pcall(channel.handle.close, channel.handle)
      end
      if channel.pid then
        pcall(uv.kill, channel.pid, "sigterm")
      end
      if channel.close then
        pcall(channel.close)
      end
      vim.schedule(function()
        cb({ ok = true, response = resp })
      end)
    end,
    on_exit = function(code, signal, stderr)
      if done then
        return
      end
      local err_code, message = classify_ssh_exit(code, signal, stderr)
      finish_error(err_code, message)
    end,
    on_protocol_error = function(code)
      finish_error(code == "ssh_bad_frame" and "ssh_bad_frame" or code,
        "远端代理输出无效或帧过长，未发送")
    end,
    on_write_error = function()
      finish_error("write_failed", "远端通道写入失败，未发送")
    end,
  })
  if not channel then
    finish_error("spawn_failed", "无法启动 SSH 通道，未发送")
    return
  end
  local sent, send_err = channel.send(frame)
  if not sent then
    done = true
    stop_timer(timer)
    channel.kill()
    vim.schedule(function()
      cb({ ok = false, error = send_err or "send_failed", message = "远端请求帧无法发送，未发送" })
    end)
  end
end

-- ---------- remote provider operations ----------
local function receiver_status_text(status)
  local ok, rm = pcall(require, "s2t.output.receiver_manager")
  if ok and type(rm) == "table" and type(rm.status_text) == "function" then
    return rm.status_text(status)
  end
  return tostring(status or "unknown")
end

local function transform_remote_candidate(raw, host_cfg)
  local cand = vim.deepcopy(raw)
  cand.source = "ssh"
  cand.host = host_cfg.ssh
  cand.host_label = host_cfg.alias
  local loc = type(cand.location) == "table" and cand.location or {}
  if loc.type == "ssh_tty" then
    cand.tty = loc.tty or cand.tty
    cand.pane_id = nil
    cand.session_name = nil
    cand.session_title = nil
    cand.window_name = nil
    cand.window_title = nil
    cand.visible = nil
    cand.attached = nil
    cand.hidden_reason = nil
    cand.metadata_only = true
    cand.screen_preview = false
    cand.short_id = tty_short(cand.tty)
    if type(cand.terminal) ~= "table" or cand.terminal.kind ~= "ssh_tty" then
      cand.terminal = { kind = "ssh_tty", tty = cand.tty }
    end
    cand.label = build_label(host_cfg.alias, cand, cand.label)
  else
    cand.session_title = cand.session_title or cand.session_name
    cand.window_title = cand.window_title or cand.window_name
    cand.label = build_label(host_cfg.alias, cand, cand.label)
    if not cand.short_id then
      cand.short_id = loc.pane_id or cand.pane_id
    end
  end
  cand.receiver_status_text = cand.receiver_status_text
    or receiver_status_text(cand.receiver_status)
  cand.delivery_status_text = cand.delivery_status_text
    or cand.receiver_status_text
  return cand
end

function M.list_candidates(host_cfg, opts, cb)
  if type(opts) == "function" then
    cb = opts
    opts = {}
  end
  opts = opts or {}
  cb = cb or function() end
  local rid = uuid.v4()
  rpc(host_cfg, { op = "list", rid = rid, protocol = 1 }, opts, function(res)
    if not res.ok then
      cb({ ok = false, error = res.error, message = res.message, candidates = {} })
      return
    end
    local resp = res.response
    if resp.rid ~= rid or resp.op ~= "list" then
      cb({ ok = false, error = "rid_mismatch", candidates = {} })
      return
    end
    if resp.ok ~= true then
      cb({ ok = false, error = resp.code or resp.reason or "remote_error", candidates = {} })
      return
    end
    if type(resp.host) ~= "string" or resp.host == "" then
      cb({ ok = false, error = "invalid_host_instance", candidates = {} })
      return
    end
    if type(resp.instance_id) ~= "string" or resp.instance_id == "" then
      cb({ ok = false, error = "invalid_host_instance", candidates = {} })
      return
    end
    local raw_candidates = type(resp.candidates) == "table" and resp.candidates or {}
    if resp.provider_error and not resp.partial and #raw_candidates == 0 then
      cb({
        ok = false, error = resp.provider_error, candidates = {},
        instance_id = resp.instance_id, host = resp.host,
      })
      return
    end
    local out = {}
    for _, raw in ipairs(raw_candidates) do
      if type(raw) == "table" and type(raw.location) == "table"
        and (raw.location.type == "tmux" or raw.location.type == "ssh_tty") then
        out[#out + 1] = transform_remote_candidate(raw, host_cfg)
      end
    end
    cb({
      ok = true,
      candidates = out,
      topology = resp.topology,
      host = resp.host,
      instance_id = resp.instance_id,
      hub_capabilities = resp.hub_capabilities,
      helper_capabilities = resp.helper_capabilities,
      partial = resp.partial == true,
      tmux_error = resp.tmux_error,
    })
  end)
end

function M.fetch_tmux_state(host_alias, opts, cb)
  if type(opts) == "function" then
    cb = opts
    opts = {}
  end
  opts = opts or {}
  cb = cb or function() end
  local host_cfg = M.host_config(host_alias)
  if not host_cfg then
    vim.schedule(function()
      cb({ ok = false, error = "host_not_configured" })
    end)
    return
  end
  local rid = uuid.v4()
  rpc(host_cfg, { op = "preview", rid = rid, protocol = 1 }, opts, function(res)
    if not res.ok then
      cb({ ok = false, error = res.error })
      return
    end
    local resp = res.response
    if resp.rid ~= rid or resp.op ~= "preview" then
      cb({ ok = false, error = "rid_mismatch" })
      return
    end
    if resp.ok ~= true then
      cb({ ok = false, error = resp.code or resp.reason or "remote_error" })
      return
    end
    local state = resp.state
    if type(state) ~= "table" or type(state.panes) ~= "table" then
      cb({ ok = false, error = "invalid_topology" })
      return
    end
    state.source = "ssh"
    state.host = host_alias
    cb({ ok = true, state = state })
  end)
end

--- Read-only target status query against the remote Hub via the remote helper
--- (`op="status"`). Never starts the local Hub and never calls local
--- receiver_manager.inspect. For ssh_tty targets it never depends on tmux.
function M.inspect_target(target, opts, cb)
  if type(opts) == "function" then
    cb = opts
    opts = {}
  end
  opts = opts or {}
  cb = cb or function() end
  local host_cfg = target and M.host_config(target.host)
  local tty_target = is_ssh_tty_location(target and target.location)
  if not host_cfg or type(target) ~= "table" then
    vim.schedule(function()
      cb({
        ok = false, status = "error", reason = "host_not_configured",
        target = vim.deepcopy(target), metadata_only = tty_target,
      })
    end)
    return nil
  end
  local rid = uuid.v4()
  return rpc(host_cfg, {
    op = "status", rid = rid, protocol = 1, target = target_payload(target),
  }, opts, function(res)
    if not res.ok then
      cb({
        ok = false, status = "offline", ready = false,
        reason = res.error or "ssh_failed",
        next_step = "无法连接远端主机或远端响应超时；请检查 SSH 连接与远端主机状态",
        error = res.error, transport_error = res.error,
        hub_online = false, target = vim.deepcopy(target),
        actions = normalize_actions(target.actions),
        label = target.label, metadata_only = tty_target,
        screen_preview = not tty_target and nil or false,
      })
      return
    end
    local resp = res.response
    if type(resp) ~= "table" or resp.rid ~= rid or resp.op ~= "status" then
      cb({
        ok = false, status = "error", ready = false, reason = "rid_mismatch",
        target = vim.deepcopy(target), metadata_only = tty_target,
      })
      return
    end
    if resp.ok ~= true then
      local code = resp.code or resp.reason or "remote_error"
      local unsupported = code == "unsupported_op" or code == "unsupported_protocol"
      cb({
        ok = false,
        status = unsupported and "upgrade_required" or "error",
        ready = false,
        reason = unsupported and "helper_status_unsupported" or code,
        next_step = unsupported
          and "远端 helper 不支持只读状态查询，请更新远端组件后重试"
          or ("远端状态查询失败：" .. tostring(code)),
        target = vim.deepcopy(target),
        actions = normalize_actions(target.actions),
        label = target.label, metadata_only = tty_target,
        screen_preview = not tty_target and nil or false,
      })
      return
    end
    if type(resp.host) ~= "string" or resp.host == ""
      or type(resp.instance_id) ~= "string" or resp.instance_id == "" then
      cb({
        ok = false, status = "error", ready = false, reason = "invalid_host_instance",
        target = vim.deepcopy(target), metadata_only = tty_target,
      })
      return
    end
    local hub_online = resp.hub_online ~= false
    local status = resp.status or (hub_online and "ok" or "offline")
    local reason = resp.reason or (status == "ok" and "ok" or resp.hub_error or status)
    local hub = (hub_online and type(resp.hub) == "table") and resp.hub or nil
    local binding = type(resp.binding) == "table" and resp.binding or nil
    local fresh = binding and target_from_binding(target, host_cfg, binding)
      or vim.deepcopy(target)
    local actions = (binding and normalize_actions(binding.actions))
      or normalize_actions(resp.actions)
    local ready = resp.ready == true and status == "ok" and binding ~= nil
    local foreground = resp.foreground
    if foreground == nil then
      foreground = fresh.foreground
    end
    if status == "offline" then
      hub_online = false
      hub = nil
    end
    cb({
      ok = true,
      status = status,
      ready = ready,
      reason = reason,
      next_step = resp.next_step,
      target = fresh,
      binding = binding,
      actions = actions or (ready and fresh.actions or nil),
      generation = (binding and binding.generation) or fresh.generation,
      observed_generation = resp.observed_generation,
      capability_reason = (binding and binding.capability_reason) or resp.capability_reason,
      foreground = foreground,
      hub = hub,
      hub_online = hub_online,
      hub_error = resp.hub_error,
      hub_capabilities = resp.hub_capabilities,
      helper_capabilities = resp.helper_capabilities,
      label = fresh.label or target.label,
      metadata_only = tty_target or resp.metadata_only == true,
      screen_preview = tty_target and false or resp.screen_preview,
    })
  end)
end

function M.preview_target(target, opts, cb)
  if type(opts) == "function" then
    cb = opts
    opts = {}
  end
  opts = opts or {}
  cb = cb or function() end
  local host_cfg = target and M.host_config(target.host)
  if not host_cfg then
    vim.schedule(function()
      cb({
        status = "error", visible = false, flashed = false,
        error = "host_not_configured", reason = "host_not_configured",
        label = target and target.label or "ssh",
      })
    end)
    return
  end
  local tty_target = is_ssh_tty_location(target.location)
  local rid = uuid.v4()
  local frame = {
    op = "preview", rid = rid, protocol = 1, flash = opts.flash ~= false and not tty_target,
    target = target_payload(target), label = target.label,
  }
  rpc(host_cfg, frame, opts, function(res)
    if not res.ok then
      cb({
        status = "error", visible = tty_target and nil or false, flashed = false,
        metadata_only = tty_target, screen_preview = tty_target and false or nil,
        error = res.error, reason = res.error,
        label = target.label or "ssh", target = vim.deepcopy(target),
      })
      return
    end
    local resp = res.response
    if resp.rid ~= rid or resp.op ~= "preview" then
      cb({
        status = "error", visible = tty_target and nil or false, flashed = false,
        metadata_only = tty_target,
        error = "rid_mismatch", reason = "rid_mismatch",
        label = target.label or "ssh", target = vim.deepcopy(target),
      })
      return
    end
    if resp.ok ~= true then
      cb({
        status = resp.status or "error", visible = tty_target and nil or false, flashed = false,
        metadata_only = tty_target,
        error = resp.code or resp.reason, reason = resp.code or resp.reason or "preview_failed",
        label = target.label or "ssh", target = vim.deepcopy(target),
      })
      return
    end
    local metadata_only = tty_target or resp.metadata_only == true
    if resp.ready ~= true then
      cb({
        status = resp.status or "error", visible = metadata_only and nil or false,
        flashed = false, metadata_only = metadata_only,
        screen_preview = metadata_only and false or nil,
        error = resp.code or resp.reason, reason = resp.reason or resp.code or "target_unavailable",
        next_step = resp.next_step,
        label = target.label or "ssh", target = vim.deepcopy(target),
      })
      return
    end
    local fresh = resp.binding and target_from_binding(target, host_cfg, resp.binding)
      or vim.deepcopy(target)
    local visible = not metadata_only and (resp.visible == true) or nil
    cb({
      status = "ok",
      metadata_only = metadata_only,
      screen_preview = metadata_only and false or nil,
      visible = visible,
      flashed = not metadata_only and (resp.flashed == true) or false,
      background = not metadata_only and (visible ~= true) or false,
      reason = resp.reason,
      flash_failed = not metadata_only and (resp.flash_failed == true) or false,
      flash_error = resp.flash_error,
      label = fresh.label,
      target = fresh,
      terminal = fresh.terminal,
      foreground = fresh.foreground,
    })
  end)
end

function M.revalidate_target(target_snapshot, opts, cb)
  if type(opts) == "function" then
    cb = opts
    opts = {}
  end
  opts = opts or {}
  cb = cb or function() end
  local host_cfg = target_snapshot and M.host_config(target_snapshot.host)
  if not host_cfg then
    vim.schedule(function()
      cb({ ok = false, status = "error", reason = "host_not_configured" })
    end)
    return
  end
  local rid = uuid.v4()
  rpc(host_cfg, {
    op = "verify", rid = rid, protocol = 1, target = target_payload(target_snapshot),
  }, opts, function(res)
    if not res.ok then
      local status = res.error == "host_key_changed" and "failed" or "error"
      cb({
        ok = false, status = status, reason = res.error or "ssh_failed",
        target = vim.deepcopy(target_snapshot),
      })
      return
    end
    local resp = res.response
    if resp.rid ~= rid or resp.op ~= "verify" then
      cb({ ok = false, status = "error", reason = "rid_mismatch",
        target = vim.deepcopy(target_snapshot) })
      return
    end
    if resp.ok ~= true then
      cb({
        ok = false,
        status = resp.status or "error",
        reason = resp.code or resp.reason or "remote_error",
        target = vim.deepcopy(target_snapshot),
      })
      return
    end
    if type(resp.host) ~= "string" or resp.host == ""
      or type(resp.instance_id) ~= "string" or resp.instance_id == "" then
      cb({ ok = false, status = "error", reason = "invalid_host_instance",
        target = vim.deepcopy(target_snapshot) })
      return
    end
    if resp.ready ~= true then
      cb({
        ok = false,
        status = resp.status or "failed",
        reason = resp.reason or resp.code or "target_unavailable",
        next_step = resp.next_step,
        actions = normalize_actions(resp.actions),
        generation = resp.generation,
        capability_reason = resp.capability_reason,
        target = vim.deepcopy(target_snapshot),
      })
      return
    end
    local binding = resp.binding
    if type(binding) ~= "table" or not location_matches(binding.location, target_snapshot.location)
      or binding.session_id ~= target_snapshot.session_id then
      cb({ ok = false, status = "identity_changed", reason = "target_changed",
        target = vim.deepcopy(target_snapshot) })
      return
    end
    local snap_agent = target_snapshot.agent or target_snapshot.kind
    if snap_agent and snap_agent ~= "" and binding.agent and binding.agent ~= ""
      and snap_agent ~= binding.agent then
      cb({ ok = false, status = "identity_stale", reason = "agent_changed",
        target = vim.deepcopy(target_snapshot) })
      return
    end
    local tty_snapshot = is_ssh_tty_location(target_snapshot.location)
    if target_snapshot.generation ~= nil and binding.generation ~= nil
      and tostring(target_snapshot.generation) ~= tostring(binding.generation) then
      cb({ ok = false, status = "identity_stale", reason = "generation_changed",
        target = vim.deepcopy(target_snapshot) })
      return
    end
    if tty_snapshot and (target_snapshot.generation == nil or binding.generation == nil) then
      cb({ ok = false, status = "identity_stale", reason = "generation_missing",
        target = vim.deepcopy(target_snapshot) })
      return
    end
    local actions = normalize_actions(binding.actions)
    if not actions or (not actions.fill and not actions.submit) then
      cb({ ok = false, status = "capability_blocked",
        reason = binding.capability_reason or "no_verified_action",
        target = vim.deepcopy(target_snapshot) })
      return
    end
    local fresh = target_from_binding(target_snapshot, host_cfg, binding)
    fresh.actions = actions
    cb({
      ok = true,
      status = "ok",
      reason = "ok",
      target = fresh,
      actions = actions,
      generation = binding.generation ~= nil and binding.generation or target_snapshot.generation,
      capability_reason = binding.capability_reason,
      session = {
        session_id = binding.session_id,
        agent = binding.agent or snap_agent or "claude",
        generation = binding.generation,
        location = vim.deepcopy(binding.location),
        actions = actions,
        capability_reason = binding.capability_reason,
        live = true,
      },
    })
  end)
end

-- ---------- dispatch transport ----------
local active_channels = {}

function M.cancel(request_id)
  local channel = active_channels[request_id]
  if channel then
    active_channels[request_id] = nil
    channel.cancelled = true
    pcall(channel.kill)
  end
end

local function respond_once(state, result)
  if state.done then
    return
  end
  state.done = true
  if state.timer then
    stop_timer(state.timer)
    state.timer = nil
  end
  local channel = state.channel
  if state.request_id then
    local cur = active_channels[state.request_id]
    if cur == channel then
      active_channels[state.request_id] = nil
    end
  end
  if channel then
    channel.finished = true
    if channel.handle and not channel.handle:is_closing() then
      pcall(channel.handle.close, channel.handle)
    end
    if channel.pid then
      pcall(uv.kill, channel.pid, "sigterm")
    end
    if channel.closed == false then
      pcall(channel.close)
    end
  end
  vim.schedule(function()
    if state.cb then
      state.cb(result)
    end
  end)
end

local function pre_body_failure(state, code, message)
  if state.body_written then
    respond_once(state, {
      ok = false, status = "unknown", definite = false, code = "receipt_lost",
      message = "正文写出后连接异常，结果未知；请先核对接收端，禁止自动重试",
      request_id = state.req.request_id, target_version = state.req.target_version,
      action = state.req.action,
    })
    return
  end
  respond_once(state, {
    ok = false, status = "failed", definite = true, code = code,
    message = message or "远端目标未就绪，未发送",
    request_id = state.req.request_id, target_version = state.req.target_version,
    action = state.req.action,
  })
end

local function post_body_unknown(state, code, message)
  respond_once(state, {
    ok = false, status = "unknown", definite = false, code = code or "receipt_lost",
    message = message or "正文写出后回执丢失或连接中断，结果未知；请先核对接收端，禁止自动重试",
    request_id = state.req.request_id, target_version = state.req.target_version,
    action = state.req.action,
  })
end

function M.request(req, cb, control)
  cb = cb or function() end
  control = control or {}
  local target = req and req.target or {}
  local host_cfg = M.host_config(target.host)
  local function reject(code, message)
    vim.schedule(function()
      cb({
        ok = false, status = "failed", definite = true, code = code, message = message,
        request_id = req and req.request_id, target_version = req and req.target_version,
        action = req and req.action,
      })
    end)
  end
  if not host_cfg then
    reject("host_not_configured", "SSH 主机未配置或别名无效，未发送")
    return
  end
  local req_loc = type(target.location) == "table" and target.location or nil
  local loc_kind_ok = req_loc ~= nil and (req_loc.type == "tmux" or req_loc.type == "ssh_tty")
  if target.source ~= "ssh" or not loc_kind_ok then
    reject("invalid_target", "SSH 目标信息不完整，未发送")
    return
  end
  if req_loc.type == "ssh_tty"
    and (type(req_loc.location_id) ~= "string" or req_loc.location_id == ""
      or type(req_loc.tty) ~= "string" or req_loc.tty == ""
      or target.generation == nil) then
    reject("invalid_target", "SSH 普通终端目标缺少已核验位置标识或代次，未发送")
    return
  end
  local rid = req.request_id
  if type(rid) ~= "string" or rid == "" then
    reject("invalid_request", "请求关联缺失，未发送")
    return
  end
  local timeout_ms = control.timeout_ms or host_timeout_ms(host_cfg)
  local state = {
    req = req, cb = cb, request_id = rid, control = control,
    phase = "verify", body_written = false, done = false, timer = nil, channel = nil,
  }
  local function mark_body()
    if not state.body_written then
      state.body_written = true
      if type(control.mark_body_written) == "function" then
        pcall(control.mark_body_written)
      end
    end
  end
  local function handle_frame(frame)
    if state.done then
      return
    end
    if state.phase == "verify" then
      if frame.type ~= nil and frame.op ~= "verify" then
        pre_body_failure(state, "ssh_bad_frame", "远端代理响应不匹配，未发送")
        return
      end
      if type(frame.rid) ~= "string" or frame.rid ~= rid then
        pre_body_failure(state, "rid_mismatch", "远端响应请求关联不匹配，未发送")
        return
      end
      if frame.ok ~= true then
        pre_body_failure(state, frame.code or frame.reason or "remote_error",
          "远端复核失败，未发送：" .. tostring(frame.code or frame.reason or "error"))
        return
      end
      if frame.ready ~= true then
        local code = frame.code or frame.reason or "target_unavailable"
        local msg = "远端目标未就绪，未发送：" .. tostring(code)
        if frame.next_step then
          msg = msg .. "；" .. tostring(frame.next_step)
        end
        pre_body_failure(state, code, msg)
        return
      end
      if type(frame.host) ~= "string" or frame.host == ""
        or type(frame.instance_id) ~= "string" or frame.instance_id == "" then
        pre_body_failure(state, "invalid_host_instance", "远端主机实例信息无效，未发送")
        return
      end
      if type(frame.auth_token) ~= "string" or frame.auth_token == "" then
        pre_body_failure(state, "authorization_invalid", "远端通道授权缺失，未发送")
        return
      end
      local binding = frame.binding
      if type(binding) ~= "table"
        or binding.session_id ~= target.session_id
        or not location_matches(binding.location, target.location)
        or (target.agent and binding.agent and target.agent ~= binding.agent) then
        pre_body_failure(state, "target_mismatch", "远端绑定与目标不一致，未发送")
        return
      end
      if target.generation ~= nil or is_ssh_tty_location(target.location) then
        if binding.generation == nil or target.generation == nil
          or tostring(binding.generation) ~= tostring(target.generation) then
          pre_body_failure(state, "generation_changed", "远端目标注册代次已变化，未发送；请重新选择目标")
          return
        end
      end
      local actions = normalize_actions(binding.actions)
      if is_ssh_tty_location(target.location) then
        if not actions or not actions[req.action] then
          pre_body_failure(state, "unsupported_action", "目标不支持该动作，未发送")
          return
        end
      elseif actions and not actions[req.action] then
        pre_body_failure(state, "unsupported_action", "目标不支持该动作，未发送")
        return
      end
      local deliver_frame = {
        op = "deliver", rid = rid, auth_token = frame.auth_token,
        request_id = rid, target_version = req.target_version, action = req.action,
        text = req.text, timeout_ms = timeout_ms,
      }
      local encoded, enc_err = encode_frame(deliver_frame)
      if not encoded then
        pre_body_failure(state, enc_err == "frame_too_large" and "frame_too_large" or "encode_failed",
          "正文帧过大或无法编码，未发送")
        return
      end
      state.phase = "deliver"
      mark_body()
      local sent, send_err = state.channel.send(deliver_frame)
      if not sent then
        post_body_unknown(state, "write_failed", "正文帧写入远端通道失败，结果未知；请先核对接收端")
      end
      return
    end
    -- deliver phase: every outcome after body write must be correlated.
    if type(frame.rid) ~= "string" or frame.rid ~= rid then
      post_body_unknown(state, "receipt_mismatch", "远端回执关联不匹配，结果未知；请先核对接收端")
      return
    end
    if frame.ok ~= true then
      if frame.request_id ~= nil and frame.request_id ~= rid then
        post_body_unknown(state, "receipt_mismatch", "远端回执关联不匹配，结果未知；请先核对接收端")
        return
      end
      -- Every ok=false reply from helper deliver is an error_reply emitted
      -- before any POST /request (post-POST outcomes are always ok=true with a
      -- receipt). definite=true therefore proves no body reached the Hub.
      if frame.definite == true then
        respond_once(state, {
          ok = false, status = "failed", definite = true,
          code = frame.code, message = frame.message or "远端拒绝了该请求，未发送",
          request_id = req.request_id, target_version = req.target_version, action = req.action,
        })
      else
        post_body_unknown(state, frame.code or "receipt_lost",
          "远端返回无法确认的结果，结果未知；请先核对接收端")
      end
      return
    end
    if type(frame.request_id) ~= "string" or frame.request_id ~= rid then
      post_body_unknown(state, "receipt_mismatch", "远端回执关联不匹配，结果未知；请先核对接收端")
      return
    end
    if type(frame.host) ~= "string" or frame.host == ""
      or type(frame.instance_id) ~= "string" or frame.instance_id == "" then
      post_body_unknown(state, "receipt_mismatch", "远端主机实例信息缺失，结果未知")
      return
    end
    local receipt = frame.receipt
    if type(receipt) ~= "table" then
      post_body_unknown(state, "receipt_mismatch", "远端回执格式无效，结果未知")
      return
    end
    if receipt.request_id ~= rid
      or (receipt.target_version ~= nil
        and tostring(receipt.target_version) ~= tostring(req.target_version))
      or (receipt.action ~= nil and receipt.action ~= req.action) then
      post_body_unknown(state, "receipt_mismatch", "远端回执与请求不匹配，结果未知")
      return
    end
    receipt.source = "ssh"
    receipt.host = target.host
    if target.location then
      if target.location.pane_id ~= nil then
        receipt.pane_id = target.location.pane_id
      else
        receipt.pane_id = nil
      end
      if target.location.tty ~= nil then
        receipt.tty = target.location.tty
      end
      receipt.location = vim.deepcopy(target.location)
    end
    receipt.request_id = rid
    respond_once(state, receipt)
  end
  local channel = start_channel(host_cfg.ssh, { timeout_ms = timeout_ms }, {
    on_frame = handle_frame,
    on_exit = function(code, signal, stderr)
      if state.done then
        return
      end
      if state.phase == "verify" and not state.body_written then
        local err_code, message = classify_ssh_exit(code, signal, stderr)
        pre_body_failure(state, err_code, message)
      else
        post_body_unknown(state, "receipt_lost",
          "远端连接中断，结果未知；请先核对接收端，禁止自动重试")
      end
    end,
    on_protocol_error = function(code)
      if state.phase == "verify" and not state.body_written then
        pre_body_failure(state, code == "ssh_bad_frame" and "ssh_bad_frame" or code,
          "远端输出无效或帧过长，未发送")
      else
        post_body_unknown(state, "receipt_mismatch",
          "远端回执无效或帧过长，结果未知；请先核对接收端")
      end
    end,
    on_write_error = function()
      if state.phase == "verify" and not state.body_written then
        pre_body_failure(state, "write_failed", "远端通道写入失败，未发送")
      else
        post_body_unknown(state, "receipt_lost", "远端通道写入失败，结果未知；请先核对接收端")
      end
    end,
  })
  if not channel then
    reject("spawn_failed", "无法启动 SSH 通道，未发送")
    return
  end
  state.channel = channel
  active_channels[rid] = channel
  local verify_frame = {
    op = "verify", rid = rid, protocol = 1, target = target_payload(target),
  }
  local sent, send_err = channel.send(verify_frame)
  if not sent then
    pre_body_failure(state, send_err or "send_failed", "远端复核请求无法发送，未发送")
    return
  end
  -- Fallback cleanup timer slightly after the dispatch timeout; dispatch owns
  -- the protocol outcome so this only releases channel resources.
  local fallback_ms = timeout_ms + 750
  state.timer = uv.new_timer()
  if state.timer then
    state.timer:start(fallback_ms, 0, function()
      vim.schedule(function()
        if not state.done then
          if state.phase == "verify" and not state.body_written then
            pre_body_failure(state, "timeout_before_delivery", "等待远端目标就绪超时，未发送")
          else
            post_body_unknown(state, "timeout", "等待远端回执超时，结果未知；请先核对接收端")
          end
        end
      end)
    end)
  end
end

-- ---------- remote lifecycle (KTD6) ----------
local BOOTSTRAP_PY = [==[
import sys,os,json,base64,hashlib,tarfile,tempfile,subprocess,shutil,socket,platform
from pathlib import Path
def out(o):
 sys.stdout.write(json.dumps(o,ensure_ascii=False,separators=(",",":"))+"\n"); sys.stdout.flush()
first=None;rid=None;op=None
try:
 line=sys.stdin.buffer.readline(65538)
 if not line or len(line)>65537: raise SystemExit(2)
 first=json.loads(line.decode())
 if not isinstance(first,dict): raise SystemExit(2)
 rid=first.get("rid");op=first.get("op")
 home=Path.home()
 data=Path(os.environ.get("XDG_DATA_HOME") or home/".local/share/nvim")/"s2t"
 data.mkdir(parents=True,exist_ok=True);os.chmod(data,0o700)
 helper=data/"bin"/"s2t-remote.py"
 def run_installed(args):
  try:
   if helper.is_file() and not helper.is_symlink() and (helper.lstat().st_mode & 0o077)==0:
    return subprocess.run([sys.executable,"-I","-B",str(helper),"lifecycle",*args],capture_output=True,text=True,stdin=subprocess.DEVNULL,timeout=180)
  except Exception:
   return None
  return None
 if op in ("doctor","uninstall"):
  p=run_installed(["--op",op,"--rid",rid,"--data-dir",str(data),"--json"])
  if p is not None:
   if p.stdout.strip(): sys.stdout.write(p.stdout);sys.stdout.flush()
   else: out({"ok":False,"rid":rid,"op":op,"code":"lifecycle_failed","error":(p.stderr or "")[-200:]})
   raise SystemExit(0)
  if op=="doctor":
   tb=shutil.which("tmux");tmux=""
   if tb:
    try: tmux=subprocess.run([tb,"-V"],capture_output=True,text=True,timeout=1.5).stdout.strip()
    except Exception: pass
   m=platform.machine().lower();m={"x86_64":"amd64","aarch64":"arm64"}.get(m,m)
   out({"ok":True,"rid":rid,"op":"doctor","host":socket.gethostname(),"read_only":True,"system":{"platform":platform.system().lower(),"machine":m,"python":platform.python_version(),"tmux":tmux,"home":str(home)},"installed":{"installed":False,"hub_state_present":(data/"claude-receiver.json").is_file()},"restart_required":False})
   raise SystemExit(0)
  out({"ok":True,"rid":rid,"op":"uninstall","uninstalled":False,"reason":"not_installed","state_preserved":(data/"claude-receiver.json").exists(),"credentials_preserved":True});raise SystemExit(0)
 tdir=Path(tempfile.mkdtemp(prefix="s2t-install-",dir=str(data)));os.chmod(tdir,0o700)
 tar_path=tdir/"package.tar.gz";h=hashlib.sha256();frame=first
 with open(tar_path,"wb") as f:
  while True:
   if not isinstance(frame,dict): raise SystemExit(2)
   try: chunk=base64.b64decode(frame.get("data") or "")
   except Exception: raise SystemExit(2)
   f.write(chunk);h.update(chunk)
   if frame.get("last"): break
   line=sys.stdin.buffer.readline(65538)
   if not line or len(line)>65537: raise SystemExit(2)
   frame=json.loads(line.decode())
 if first.get("sha256") and h.hexdigest()!=first.get("sha256"):
  out({"ok":False,"rid":rid,"op":op,"code":"checksum_mismatch","error":"package checksum mismatch"});raise SystemExit(0)
 pkg=tdir/"pkg";pkg.mkdir(mode=0o700)
 with tarfile.open(tar_path,"r:gz") as tf:
  for m in tf.getmembers():
   name=m.name
   if not name or name.startswith("/") or ".." in Path(name).parts or m.issym() or m.islnk() or not (m.isfile() or m.isdir()): raise SystemExit(3)
   dst=pkg/name
   if m.isdir():
    dst.mkdir(parents=True,exist_ok=True);os.chmod(dst,0o700)
   else:
    dst.parent.mkdir(parents=True,exist_ok=True);os.chmod(dst.parent,0o700)
    src=tf.extractfile(m)
    with open(dst,"wb") as outf: shutil.copyfileobj(src,outf)
    os.chmod(dst,0o700 if (name.startswith("bin/") or name=="scripts/s2t-remote.py") else 0o600)
 p=subprocess.run([sys.executable,"-I","-B",str(pkg/"scripts"/"s2t-remote.py"),"lifecycle","--op",op,"--rid",rid,"--package-dir",str(pkg),"--data-dir",str(data),"--json"],capture_output=True,text=True,stdin=subprocess.DEVNULL,timeout=180)
 if p.stdout.strip(): sys.stdout.write(p.stdout);sys.stdout.flush()
 else: out({"ok":False,"rid":rid,"op":op,"code":"installer_failed","error":(p.stderr or "")[-200:]})
except SystemExit: raise
except Exception as e:
 out({"ok":False,"rid":rid,"op":op,"code":"bootstrap_error","error":str(e)[:200]})
]==]

local function shell_quote(value)
  return "'" .. tostring(value):gsub("'", "'\\''") .. "'"
end

local function bootstrap_command()
  return "python3 -I -B -c " .. shell_quote(BOOTSTRAP_PY)
end

local function repo_root()
  local source = debug.getinfo(1, "S").source or ""
  if source:sub(1, 1) == "@" then
    source = source:sub(2)
  end
  local dir = vim.fn.fnamemodify(source, ":p:h")
  return vim.fn.fnamemodify(dir, ":h:h:h")
end

local function run_local(argv, opts, cb)
  local env = vim.fn.environ()
  for k, v in pairs(opts.env or {}) do
    env[k] = v
  end
  local ok, proc = pcall(vim.system, argv, {
    text = true, cwd = opts.cwd, env = env, timeout = opts.timeout_ms or 120000,
  }, function(obj)
    vim.schedule(function()
      cb(obj or { code = -1, stderr = "spawn_error" })
    end)
  end)
  if not ok or not proc then
    vim.schedule(function()
      cb({ code = -1, stderr = tostring(proc) })
    end)
  end
end

local function parse_last_json(stdout)
  local parsed = nil
  for line in tostring(stdout or ""):gmatch("[^\r\n]+") do
    local ok, obj = pcall(vim.json.decode, line)
    if ok and type(obj) == "table" then
      parsed = obj
    end
  end
  return parsed
end

local function run_bootstrap(host_cfg, frames, timeout_ms, rid, op, cb)
  cb = cb or function() end
  local channel
  local done = false
  local timer
  local function finish(result)
    if done then
      return
    end
    done = true
    stop_timer(timer)
    if channel then
      channel.finished = true
      if channel.handle and not channel.handle:is_closing() then
        pcall(channel.handle.close, channel.handle)
      end
      if channel.pid then
        pcall(uv.kill, channel.pid, "sigterm")
      end
      if channel.close then
        pcall(channel.close)
      end
    end
    vim.schedule(function()
      cb(result)
    end)
  end
  timer = uv.new_timer()
  if timer then
    timer:start(timeout_ms, 0, function()
      vim.schedule(function()
        finish({ ok = false, rid = rid, op = op, code = "host_timeout",
          error = "远端主机操作超时", definite = true })
      end)
    end)
  end
  channel = start_channel(host_cfg.ssh, {
    timeout_ms = timeout_ms,
    remote_command = bootstrap_command(),
  }, {
    on_frame = function(resp)
      if done then
        return
      end
      if type(resp) ~= "table" then
        finish({ ok = false, rid = rid, op = op, code = "ssh_bad_frame",
          error = "远端响应无效" })
        return
      end
      if resp.rid ~= nil and resp.rid ~= rid then
        finish({ ok = false, rid = rid, op = op, code = "rid_mismatch",
          error = "远端响应关联不匹配" })
        return
      end
      if resp.op ~= nil and resp.op ~= op then
        finish({ ok = false, rid = rid, op = op, code = "rid_mismatch",
          error = "远端响应操作不匹配" })
        return
      end
      finish(resp)
    end,
    on_exit = function(code, signal, stderr)
      if done then
        return
      end
      local err_code, message = classify_ssh_exit(code, signal, stderr)
      finish({ ok = false, rid = rid, op = op, code = err_code, error = message })
    end,
    on_protocol_error = function(code)
      finish({ ok = false, rid = rid, op = op, code = code == "ssh_bad_frame" and "ssh_bad_frame" or code,
        error = "远端输出无效或帧过长" })
    end,
    on_write_error = function()
      finish({ ok = false, rid = rid, op = op, code = "write_failed", error = "远端通道写入失败" })
    end,
  })
  if not channel then
    finish({ ok = false, rid = rid, op = op, code = "spawn_failed", error = "无法启动 SSH 通道" })
    return
  end
  for _, frame in ipairs(frames) do
    if done then
      return
    end
    local sent, err = channel.send(frame)
    if not sent then
      finish({ ok = false, rid = rid, op = op, code = err or "send_failed", error = "远端请求帧无法发送" })
      return
    end
  end
end

local function build_local_package(platform, arch, opts, cb)
  local root = repo_root()
  local tmp = vim.fn.tempname()
  vim.fn.mkdir(tmp, "p", 448)
  local go_bin = fs.join(tmp, "s2t-receiver-hub")
  local package_dir = fs.join(tmp, "package")
  local build_script = fs.join(root, "scripts", "build-receiver-hub.sh")
  if vim.fn.filereadable(build_script) ~= 1 then
    cb({ ok = false, code = "build_script_missing", error = "构建脚本缺失" })
    return
  end
  run_local({ build_script }, {
    cwd = root,
    env = {
      S2T_GO_BINARY = go_bin,
      S2T_GOOS = platform,
      S2T_GOARCH = arch,
    },
    timeout_ms = 120000,
  }, function(build_res)
    if not build_res or build_res.code ~= 0 then
      vim.fn.delete(tmp, "rf")
      cb({ ok = false, code = "go_build_failed",
        error = short_text(build_res and build_res.stderr or "go build failed") })
      return
    end
    local pkg_script = fs.join(root, "scripts", "s2t-remote.py")
    run_local({
      "python3", pkg_script, "package", "--out", package_dir,
      "--goos", platform, "--goarch", arch, "--go-binary", go_bin, "--json",
    }, { cwd = root, timeout_ms = 60000 }, function(pkg_res)
      if not pkg_res or pkg_res.code ~= 0 then
        vim.fn.delete(tmp, "rf")
        cb({ ok = false, code = "package_failed",
          error = short_text(pkg_res and pkg_res.stderr or "package failed") })
        return
      end
      local parsed = parse_last_json(pkg_res.stdout)
      if not parsed or parsed.ok ~= true or type(parsed.archive_path) ~= "string" then
        vim.fn.delete(tmp, "rf")
        cb({ ok = false, code = "package_failed", error = "package manifest invalid" })
        return
      end
      local data = fs.read_file(parsed.archive_path)
      if not data then
        vim.fn.delete(tmp, "rf")
        cb({ ok = false, code = "package_read_failed", error = "无法读取安装包" })
        return
      end
      cb({
        ok = true,
        archive_bytes = data,
        sha256 = parsed.sha256,
        package_digest = parsed.package_digest,
        manifest = parsed.manifest,
        cleanup = function()
          vim.fn.delete(tmp, "rf")
        end,
      })
    end)
  end)
end

local function build_package_frames(op, rid, pkg)
  local frames = {}
  local bytes = pkg.archive_bytes
  local chunk_size = 32768
  local offset = 1
  local first = true
  while offset <= #bytes do
    local last_end = math.min(#bytes, offset + chunk_size - 1)
    local chunk = bytes:sub(offset, last_end)
    local is_last = last_end >= #bytes
    local encoded = vim.base64.encode(chunk)
    if first then
      frames[#frames + 1] = {
        op = op, rid = rid, protocol = 1, sha256 = pkg.sha256,
        data = encoded, last = is_last,
      }
      first = false
    else
      frames[#frames + 1] = {
        op = "package_chunk", rid = rid, protocol = 1,
        data = encoded, last = is_last,
      }
    end
    offset = last_end + 1
  end
  if first then
    frames[#frames + 1] = {
      op = op, rid = rid, protocol = 1, sha256 = pkg.sha256,
      data = "", last = true,
    }
  end
  return frames
end

--- Run a remote lifecycle operation (doctor/install/update/uninstall).
function M.remote_operation(op, host_alias, opts, cb)
  if type(opts) == "function" then
    cb = opts
    opts = {}
  end
  opts = opts or {}
  cb = cb or function() end
  local host_cfg = M.host_config(host_alias)
  if not host_cfg then
    vim.schedule(function()
      cb({ ok = false, code = "host_not_configured", error = "SSH 主机未配置或别名无效" })
    end)
    return
  end
  local rid = uuid.v4()
  if op == "doctor" then
    local timeout = opts.timeout_ms or 15000
    run_bootstrap(host_cfg, { { op = "doctor", rid = rid, protocol = 1 } },
      timeout, rid, "doctor", function(res)
        if res.ok == true then
          res.host_alias = host_cfg.alias
          res.ssh = host_cfg.ssh
        end
        cb(res)
      end)
    return
  end
  if op == "uninstall" then
    local timeout = opts.timeout_ms or 90000
    run_bootstrap(host_cfg, { { op = "uninstall", rid = rid, protocol = 1 } },
      timeout, rid, "uninstall", function(res)
        if res.ok == true then
          res.host_alias = host_cfg.alias
          res.ssh = host_cfg.ssh
        end
        cb(res)
      end)
    return
  end
  if op ~= "install" and op ~= "update" then
    vim.schedule(function()
      cb({ ok = false, code = "unsupported_op", error = "不支持的远端维护操作" })
    end)
    return
  end
  -- Discover remote platform/arch read-only, then build a matching package.
  local doc_rid = uuid.v4()
  run_bootstrap(host_cfg, { { op = "doctor", rid = doc_rid, protocol = 1 } },
    15000, doc_rid, "doctor", function(doc)
      if not doc or doc.ok ~= true or type(doc.system) ~= "table" then
        cb({ ok = false, code = doc and doc.code or "doctor_failed",
          error = doc and doc.error or "远端诊断失败" })
        return
      end
      if op == "update" and not (doc.installed and doc.installed.installed == true) then
        cb({ ok = false, code = "not_installed", error = "远端尚未安装；请先运行 S2TRemoteInstall" })
        return
      end
      local platform = doc.system.platform
      local arch = doc.system.machine
      build_local_package(platform, arch, opts, function(pkg)
        if not pkg.ok then
          cb({ ok = false, code = pkg.code, error = pkg.error })
          return
        end
        local frames = build_package_frames(op, rid, pkg)
        local timeout = opts.timeout_ms or 180000
        run_bootstrap(host_cfg, frames, timeout, rid, op, function(res)
          pkg.cleanup()
          if res.ok == true then
            res.host_alias = host_cfg.alias
            res.ssh = host_cfg.ssh
          end
          cb(res)
        end)
      end)
    end)
  return
end

function M.remote_install(host_alias, opts, cb)
  return M.remote_operation("install", host_alias, opts, cb)
end

function M.remote_update(host_alias, opts, cb)
  return M.remote_operation("update", host_alias, opts, cb)
end

function M.remote_doctor(host_alias, opts, cb)
  return M.remote_operation("doctor", host_alias, opts, cb)
end

function M.remote_uninstall(host_alias, opts, cb)
  return M.remote_operation("uninstall", host_alias, opts, cb)
end

--- Select a configured host (single host directly, otherwise via fzf/ui.select).
function M.select_host(cb)
  local ok_t, target_mod = pcall(require, "s2t.core.target")
  local hosts = ok_t and type(target_mod.tmux_hosts) == "function" and target_mod.tmux_hosts() or {}
  if #hosts == 0 then
    vim.schedule(function()
      cb(nil, "no_remote_hosts")
    end)
    return
  end
  if #hosts == 1 then
    vim.schedule(function()
      cb(hosts[1], nil)
    end)
    return
  end
  local items = {}
  local by_label = {}
  for _, host in ipairs(hosts) do
    local label = host.alias == host.ssh and host.alias or (host.alias .. " (" .. host.ssh .. ")")
    items[#items + 1] = label
    by_label[label] = host
  end
  if pcall(require, "fzf-lua") then
    require("fzf-lua").fzf_exec(items, {
      prompt = "S2T SSH 主机> ",
      actions = {
        ["default"] = function(selected)
          local host = selected and by_label[selected[1]]
          cb(host, host and nil or "invalid_host")
        end,
      },
    })
    return
  end
  vim.ui.select(items, { prompt = "S2T SSH 主机" }, function(choice)
    local host = choice and by_label[choice] or nil
    cb(host, host and nil or "canceled")
  end)
end

function M.reset()
  for request_id, channel in pairs(active_channels) do
    active_channels[request_id] = nil
    pcall(channel.kill)
  end
  active_channels = {}
end

return M
