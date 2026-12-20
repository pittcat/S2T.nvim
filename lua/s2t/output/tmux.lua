-- Local tmux target provider (KTD1/KTD2).
-- Enumerates all tmux windows/panes without switching focus, resolves stored
-- bindings against live topology (server PID + start generation + pane ID),
-- and provides preview/revalidation helpers used by target.lua.
local log = require("s2t.util.log")

local M = {}

local uv = vim.uv or vim.loop

local PANE_FORMAT = table.concat({
  "#{pane_id}",
  "#{pane_tty}",
  "#{session_id}",
  "#{window_id}",
  "#{pane_pid}",
  "#{session_name}",
  "#{window_name}",
  "#{window_index}",
  "#{pane_index}",
  "#{session_attached}",
  "#{window_active}",
  "#{pane_active}",
  "#{pane_current_command}",
  "#{pane_current_path}",
  "#{pane_title}",
}, "\t")

local DISPLAY_FORMAT = "#{pid}\t#{socket_path}"

local function tmux_config()
  local ok, cfg_mod = pcall(require, "s2t.config")
  if not ok then
    return {}
  end
  local cfg = cfg_mod.get()
  return (cfg.output and cfg.output.tmux) or {}
end

function M.is_enabled()
  local cfg = tmux_config()
  return cfg.enabled == true
end

function M.local_enabled()
  local cfg = tmux_config()
  return cfg.enabled == true and cfg.local_enabled ~= false
end

local function trim(s)
  if type(s) ~= "string" then
    return ""
  end
  return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function normalize_ws(s)
  return trim((s or ""):gsub("%s+", " "))
end

local function resolve_bin(opts)
  opts = opts or {}
  if type(opts.tmux_bin) == "string" and opts.tmux_bin ~= "" then
    return opts.tmux_bin
  end
  if type(vim.env.S2T_TMUX_BIN) == "string" and vim.env.S2T_TMUX_BIN ~= "" then
    return vim.env.S2T_TMUX_BIN
  end
  local exe = vim.fn.exepath("tmux")
  if exe ~= "" then
    return exe
  end
  for _, candidate in ipairs({ "/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux" }) do
    if vim.fn.executable(candidate) == 1 then
      return candidate
    end
  end
  return "tmux"
end

--- Build the tmux client argv prefix selecting the configured socket.
local function base_cmd(opts)
  opts = opts or {}
  local cfg = tmux_config()
  local bin = resolve_bin(opts)
  local socket = opts.socket
  if socket == nil then
    socket = cfg.socket
  end
  local argv = { bin }
  if type(socket) == "string" and socket ~= "" then
    if socket:sub(1, 1) == "/" then
      table.insert(argv, "-S")
      table.insert(argv, socket)
    else
      table.insert(argv, "-L")
      table.insert(argv, socket)
    end
  end
  return argv
end

local function run(argv, timeout_ms, cb)
  local ok, proc = pcall(vim.system, argv, { text = true, timeout = timeout_ms }, function(obj)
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

local function run_sync(argv, timeout_ms, env)
  local opts = { text = true, timeout = timeout_ms or 1500 }
  if type(env) == "table" then
    opts.env = env
  end
  local ok, proc = pcall(vim.system, argv, opts)
  if not ok or not proc then
    return nil, nil
  end
  local ok_wait, res = pcall(proc.wait, proc, timeout_ms or 1500)
  if not ok_wait or not res then
    return nil, nil
  end
  return res.code, res.stdout or ""
end

function M.normalize_tty(raw)
  local value = trim(raw)
  if value == "" or value == "?" or value == "??" or value == "-" then
    return ""
  end
  if value:sub(1, 5) == "/dev/" then
    return value
  end
  if value:sub(1, 4) == "pts/" or value:sub(1, 3) == "tty" then
    return "/dev/" .. value
  end
  return ""
end

local function parse_int(value)
  return tonumber(trim(tostring(value or ""))) or nil
end

local function visibility(attached_n, window_active, pane_active)
  if attached_n <= 0 then
    return false, "detached"
  end
  if not window_active then
    return false, "window_background"
  end
  if not pane_active then
    return false, "pane_background"
  end
  return true, nil
end

-- `ps -o lstart=` is locale-dependent (zh_CN prints a localized weekday/date,
-- en_US prints English). The Hub and remote helpers compare this string for
-- identity, so force the C locale to keep one canonical format everywhere.
local PS_LOCALE_ENV = { LC_ALL = "C", LC_TIME = "C", LANG = "C" }

local function server_start_for(pid, opts)
  if opts and type(opts.server_start) == "string" and opts.server_start ~= "" then
    return opts.server_start
  end
  local code, stdout = run_sync({ "ps", "-o", "lstart=", "-p", tostring(pid) }, 1200, PS_LOCALE_ENV)
  if code ~= 0 then
    return ""
  end
  local start = normalize_ws(stdout)
  if start == "" then
    return ""
  end
  return start
end

M.server_start_for = server_start_for

--- Parse raw tmux command outputs into a normalized state table.
---@param display_out string
---@param panes_out string
---@param opts table|nil { server_start? }
function M.parse_state(display_out, panes_out, opts)
  opts = opts or {}
  if type(display_out) ~= "string" or type(panes_out) ~= "string" then
    return nil, "invalid_topology"
  end
  local first = display_out:match("[^\r\n]+")
  if not first then
    return nil, "invalid_topology"
  end
  local pid_str, socket_path = first:match("^([^\t]+)\t([^\t]+)$")
  local server_pid = parse_int(pid_str)
  if not server_pid or server_pid <= 0 or type(socket_path) ~= "string" or socket_path == "" then
    return nil, "invalid_topology"
  end
  local server_start = opts.server_start or ""
  local order = {}
  local by_pane = {}
  local by_session_key = {}
  for line in panes_out:gmatch("[^\r\n]+") do
    local cols = vim.split(line, "\t", { plain = true })
    if #cols >= 15 then
      local pane_id = cols[1]
      local pane_tty = M.normalize_tty(cols[2])
      local tmux_session_id = cols[3]
      local window_id = cols[4]
      local pane_pid = parse_int(cols[5])
      local session_name = cols[6]
      local window_name = cols[7]
      local window_index = parse_int(cols[8]) or 0
      local pane_index = parse_int(cols[9]) or 0
      local attached_n = parse_int(cols[10]) or 0
      local window_active = cols[11] == "1"
      local pane_active = cols[12] == "1"
      local current_command = cols[13]
      local pane_cwd = trim(cols[14])
      local title = table.concat(cols, "\t", 15)
      if pane_id ~= "" and tmux_session_id ~= "" and window_id ~= "" then
        local visible, reason = visibility(attached_n, window_active, pane_active)
        local entry = {
          pane_id = pane_id,
          pane_tty = pane_tty,
          tmux_session_id = tmux_session_id,
          window_id = window_id,
          pane_pid = pane_pid,
          session_name = session_name,
          window_name = window_name,
          window_index = window_index,
          pane_index = pane_index,
          session_attached = attached_n,
          attached = attached_n > 0,
          window_active = window_active,
          pane_active = pane_active,
          visible = visible,
          hidden_reason = reason,
          current_command = current_command,
          cwd = pane_cwd ~= "" and pane_cwd or nil,
          title = title,
        }
        local existing = by_pane[pane_id]
        if existing then
          -- A window linked into multiple sessions appears once per session.
          -- Keep exactly one deterministic row: visible > attached > smaller id.
          local function rank(row)
            if row.visible then return 3 end
            if row.attached then return 2 end
            return 1
          end
          local replace = rank(entry) > rank(existing)
            or (rank(entry) == rank(existing)
              and tmux_session_id < existing.tmux_session_id)
          if replace then
            by_pane[pane_id] = entry
            for i, id in ipairs(order) do
              if id == pane_id then
                order[i] = pane_id
                break
              end
            end
          end
        else
          by_pane[pane_id] = entry
          order[#order + 1] = pane_id
        end
        by_session_key[tmux_session_id] = by_session_key[tmux_session_id] or tmux_session_id
      end
    end
  end
  -- Preserve deterministic listing order: pane id numerically when possible.
  table.sort(order, function(a, b)
    local na = tonumber(a:match("^%%(%d+)$"))
    local nb = tonumber(b:match("^%%(%d+)$"))
    if na and nb then
      return na < nb
    end
    return a < b
  end)
  return {
    source = "tmux",
    socket = socket_path,
    server_pid = server_pid,
    server_start = server_start,
    panes = by_pane,
    order = order,
  }, nil
end

function M.format_label(state, pane, opts)
  opts = opts or {}
  local host_label = opts.host_label or "本机"
  local session = pane.session_name
  if type(session) ~= "string" or session == "" then
    session = "?"
  end
  local window = pane.window_name
  if type(window) ~= "string" or window == "" then
    window = "?"
  end
  return string.format("%s · %s · %s · %s", host_label, session, window, pane.pane_id)
end

local function location_from(state, pane)
  return {
    type = "tmux",
    pane_id = pane.pane_id,
    tmux_session_id = pane.tmux_session_id,
    window_id = pane.window_id,
    pane_tty = pane.pane_tty,
    socket = state.socket,
    server_pid = state.server_pid,
    server_start = state.server_start,
  }
end

--- Build a candidate target object for a pane (no hub enrichment).
function M.pane_target(state, pane, opts)
  opts = opts or {}
  local location = location_from(state, pane)
  local target = {
    source = opts.source or state.source or "tmux",
    host = opts.host,
    host_label = opts.host_label or "本机",
    location = location,
    pane_id = pane.pane_id,
    pane_tty = pane.pane_tty,
    session_title = pane.session_name,
    session_name = pane.session_name,
    window_title = pane.window_name,
    window_name = pane.window_name,
    window_index = pane.window_index,
    pane_index = pane.pane_index,
    attached = pane.attached == true,
    visible = pane.visible == true,
    hidden_reason = pane.hidden_reason,
    cwd = pane.cwd,
    terminal = {
      kind = "tmux",
      session = pane.session_name,
      window = pane.window_name,
      window_index = pane.window_index,
      pane = pane.pane_id,
      pane_index = pane.pane_index,
    },
  }
  target.short_id = pane.pane_id
  target.label = M.format_label(state, pane, opts)
  return target
end

--- Fetch local tmux topology asynchronously.
--- Signature matches target.lua provider adapter: (binding, opts, cb).
function M.fetch_state(binding, opts, cb)
  if type(binding) == "function" then
    cb = binding
    binding = nil
    opts = {}
  end
  if type(opts) == "function" then
    cb = opts
    opts = {}
  end
  opts = opts or {}
  cb = cb or function() end
  local state_override = opts.state or opts.tmux_state
  if state_override and type(state_override.panes) == "table" and state_override.server_pid then
    vim.schedule(function()
      cb({ ok = true, state = state_override })
    end)
    return nil
  end
  if state_override then
    vim.schedule(function()
      local ok, err = M.parse_state(
        tostring(state_override.server_pid) .. "\t" .. tostring(state_override.socket),
        state_override.panes_raw or "",
        { server_start = state_override.server_start }
      )
      if ok and state_override.server_start then
        ok.server_start = state_override.server_start
      end
      if ok then
        cb({ ok = true, state = ok })
      else
        cb({ ok = false, error = err })
      end
    end)
    return nil
  end
  if binding and (opts.remote or (binding.source == "ssh")) then
    local ok_ssh, ssh = pcall(require, "s2t.output.ssh")
    if ok_ssh and type(ssh) == "table" and type(ssh.fetch_tmux_state) == "function" then
      return ssh.fetch_tmux_state(binding.host, opts, cb)
    end
    vim.schedule(function()
      cb({ ok = false, error = "provider_unavailable" })
    end)
    return nil
  end
  local cfg = tmux_config()
  local timeout_ms = opts.timeout_ms or cfg.dispatch_timeout_ms or 3000
  local prefix = base_cmd(opts)
  local display_argv = vim.list_extend(vim.deepcopy(prefix), { "display-message", "-p", DISPLAY_FORMAT })
  run(display_argv, timeout_ms, function(obj)
    if obj.code ~= 0 then
      local err = obj.code == 127 and "cli_missing" or (obj.signal and obj.signal ~= 0 and "timeout" or "tmux_unavailable")
      cb({ ok = false, error = err })
      return
    end
    local line = (obj.stdout or ""):match("[^\r\n]+")
    local pid_str, socket_path = (line or ""):match("^([^\t]+)\t([^\t]+)$")
    local server_pid = parse_int(pid_str)
    if not server_pid or server_pid <= 0 or not socket_path or socket_path == "" then
      cb({ ok = false, error = "invalid_topology" })
      return
    end
    local list_argv = vim.list_extend(vim.deepcopy(prefix), { "list-panes", "-a", "-F", PANE_FORMAT })
    run(list_argv, timeout_ms, function(obj2)
      if obj2.code ~= 0 then
        local err = obj2.code == 127 and "cli_missing"
          or (obj2.signal and obj2.signal ~= 0 and "timeout" or "tmux_unavailable")
        cb({ ok = false, error = err })
        return
      end
      local start = server_start_for(server_pid, opts)
      local state, perr = M.parse_state(line, obj2.stdout or "", { server_start = start })
      if not state then
        cb({ ok = false, error = perr or "invalid_topology" })
        return
      end
      cb({ ok = true, state = state })
    end)
  end)
  return nil
end

--- Resolve a stored binding against freshly observed state.
function M.resolve_binding(state, binding)
  if type(state) ~= "table" or type(state.panes) ~= "table" then
    return { status = "error", reason = "invalid_topology", visible = false }
  end
  if type(binding) ~= "table" or type(binding.location) ~= "table"
    or binding.location.type ~= "tmux" then
    return {
      status = "missing", reason = "target_missing", visible = false,
      label = binding and binding.label or "未绑定目标",
    }
  end
  local loc = binding.location
  if binding.source == "ssh" and binding.host ~= nil and state.host ~= nil
    and binding.host ~= state.host then
    return {
      status = "identity_changed", reason = "host_changed", visible = false,
      label = binding.label or M.format_label(state, { pane_id = loc.pane_id or "?" }, {}),
    }
  end
  if state.socket ~= loc.socket or tostring(state.server_pid) ~= tostring(loc.server_pid) then
    return {
      status = "identity_changed", reason = "server_changed", visible = false,
      label = binding.label or M.format_label(state, { pane_id = loc.pane_id or "?" }, {}),
    }
  end
  if type(loc.server_start) == "string" and loc.server_start ~= ""
    and state.server_start ~= "" and loc.server_start ~= state.server_start then
    return {
      status = "identity_changed", reason = "server_generation_changed", visible = false,
      label = binding.label or M.format_label(state, { pane_id = loc.pane_id or "?" }, {}),
    }
  end
  local pane = state.panes[loc.pane_id]
  if not pane then
    return {
      status = "missing", reason = "target_missing", visible = false,
      label = binding.label or M.format_label(state, { pane_id = loc.pane_id or "?" }, {}),
    }
  end
  local opts = {
    source = binding.source,
    host = binding.host,
    host_label = binding.host_label or (binding.source == "ssh" and binding.host or "本机"),
  }
  local target = M.pane_target(state, pane, opts)
  -- Preserve stable display fields from the stored binding when the pane moved
  -- between sessions/windows; identity is pane ID + server instance.
  target.session_id = binding.session_id
  target.agent = binding.agent or binding.kind
  target.generation = binding.generation
  target.actions = binding.actions
  target.capability_reason = binding.capability_reason
  target.version = binding.version
  target.label = M.format_label(state, pane, opts)
  return {
    status = "ok",
    reason = pane.hidden_reason,
    visible = pane.visible == true,
    target = target,
    label = target.label,
  }
end

--- Preview a target: verify it is live and optionally show a non-focus-stealing
--- status-line hint on a visible attached pane. Detached/background panes return
--- status ok with visible=false and an explicit position reason.
function M.preview(target, opts, cb)
  if type(opts) == "function" then
    cb = opts
    opts = {}
  end
  opts = opts or {}
  cb = cb or function() end
  if type(target) ~= "table" then
    vim.schedule(function()
      cb({ status = "missing", visible = false, flashed = false, reason = "target_missing",
        label = "未绑定目标" })
    end)
    return nil
  end
  if target.source == "ssh" or (target.host ~= nil and target.host ~= "") then
    local ok_ssh, ssh = pcall(require, "s2t.output.ssh")
    if ok_ssh and type(ssh) == "table" and type(ssh.preview_target) == "function" then
      return ssh.preview_target(target, opts, cb)
    end
    vim.schedule(function()
      cb({ status = "error", visible = false, flashed = false,
        error = "provider_unavailable", reason = "provider_unavailable",
        label = target.label or "ssh", target = vim.deepcopy(target) })
    end)
    return nil
  end
  M.fetch_state(target, opts, function(res)
    if not res.ok or not res.state then
      cb({
        status = "error", visible = false, flashed = false,
        error = res.error or "invalid_topology",
        reason = res.error or "invalid_topology",
        label = target.label or "tmux",
      })
      return
    end
    local state = res.state
    local resolved = M.resolve_binding(state, target)
    if resolved.status ~= "ok" then
      cb({
        status = resolved.status,
        visible = false,
        flashed = false,
        reason = resolved.reason,
        label = resolved.label or target.label or "tmux",
        target = resolved.target,
      })
      return
    end
    local fresh = resolved.target
    local base = {
      status = "ok",
      visible = resolved.visible == true,
      flashed = false,
      background = resolved.visible ~= true,
      reason = resolved.reason,
      label = resolved.label or fresh.label,
      target = fresh,
      terminal = fresh.terminal,
    }
    if resolved.visible ~= true then
      -- Never focus/attach background panes; position-only preview.
      cb(base)
      return
    end
    if opts.flash == false then
      cb(base)
      return
    end
    if opts.flash_runner then
      opts.flash_runner(fresh, function(fr)
        cb(vim.tbl_extend("force", base, fr or {}))
      end)
      return
    end
    local prefix = base_cmd({
      tmux_bin = opts.tmux_bin,
      socket = opts.socket,
    })
    local hint = "S2T 目标: " .. tostring(base.label)
    local argv = vim.list_extend(prefix, {
      "display-message", "-t", fresh.pane_id, "-d", "1500", hint,
    })
    local timeout_ms = opts.timeout_ms or tmux_config().dispatch_timeout_ms or 1500
    run(argv, timeout_ms, function(obj)
      if obj.code == 0 then
        cb(vim.tbl_extend("force", base, { flashed = true }))
      else
        local detail = trim(obj.stderr or ""):sub(1, 120)
        if detail == "" then
          detail = obj.signal and obj.signal ~= 0 and "timeout" or "highlight_unavailable"
        end
        cb(vim.tbl_extend("force", base, {
          flashed = false,
          flash_failed = true,
          flash_error = detail,
          reason = detail,
        }))
      end
    end)
    return nil
  end)
  return nil
end

local function capabilities_has_tmux(inspect)
  local caps = type(inspect) == "table" and inspect.capabilities or nil
  if type(caps) ~= "table" and type(inspect) == "table" and type(inspect.health) == "table" then
    caps = inspect.health.capabilities
  end
  if type(caps) ~= "table" then
    return false
  end
  for _, name in ipairs(caps) do
    if name == "tmux_v1" then
      return true
    end
  end
  return false
end

--- Re-validate a frozen target selection immediately before delivery:
--- checks live tmux topology/server generation and Hub session identity for the
--- tmux location. Detached/background panes are allowed.
function M.revalidate(target_snapshot, opts, cb)
  if type(opts) == "function" then
    cb = opts
    opts = {}
  end
  opts = opts or {}
  cb = cb or function() end
  if type(target_snapshot) ~= "table" or type(target_snapshot.location) ~= "table" then
    vim.schedule(function()
      cb({ ok = false, status = "error", reason = "invalid_target" })
    end)
    return nil
  end
  if target_snapshot.source == "ssh" or (target_snapshot.host ~= nil and target_snapshot.host ~= "") then
    local ok_ssh, ssh = pcall(require, "s2t.output.ssh")
    if ok_ssh and type(ssh) == "table" and type(ssh.revalidate_target) == "function" then
      return ssh.revalidate_target(target_snapshot, opts, cb)
    end
    vim.schedule(function()
      cb({ ok = false, status = "error", reason = "provider_unavailable",
        target = vim.deepcopy(target_snapshot) })
    end)
    return nil
  end
  M.fetch_state(target_snapshot, opts, function(res)
    if not res.ok or not res.state then
      cb({ ok = false, status = "error", reason = res.error or "invalid_topology" })
      return
    end
    local resolved = M.resolve_binding(res.state, target_snapshot)
    if resolved.status ~= "ok" then
      cb({
        ok = false,
        status = resolved.status,
        reason = resolved.reason or resolved.status or "preview_failed",
        target = resolved.target or vim.deepcopy(target_snapshot),
      })
      return
    end
    local fresh = resolved.target or target_snapshot
    local snap_loc = target_snapshot.location
    local fresh_loc = fresh.location or {}
    if snap_loc.type ~= "tmux" or fresh_loc.type ~= "tmux"
      or fresh_loc.pane_id ~= snap_loc.pane_id
      or fresh_loc.socket ~= snap_loc.socket
      or tostring(fresh_loc.server_pid) ~= tostring(snap_loc.server_pid)
      or tostring(fresh_loc.server_start) ~= tostring(snap_loc.server_start) then
      cb({
        ok = false,
        status = "identity_changed",
        reason = "target_changed",
        target = fresh,
      })
      return
    end
    local function handle_inspect(inspect)
      inspect = inspect or {}
      local ok_rm, receiver_manager = pcall(require, "s2t.output.receiver_manager")
      if not ok_rm or type(receiver_manager) ~= "table"
        or type(receiver_manager.readiness_for_target) ~= "function" then
        cb({ ok = false, status = "unregistered", reason = "manager_unavailable", target = fresh })
        return
      end
      if not capabilities_has_tmux(inspect) then
        cb({
          ok = false,
          status = "capability_blocked",
          reason = "hub_tmux_unsupported",
          target = fresh,
        })
        return
      end
      local settings = receiver_manager.settings()
      local readiness_target = vim.deepcopy(target_snapshot)
      readiness_target.visible = true
      local readiness = receiver_manager.readiness_for_target(inspect, readiness_target, settings)
      if readiness.status ~= "connected" or readiness.receiver_ready ~= true then
        cb({
          ok = false,
          status = readiness.status or "unregistered",
          reason = readiness.reason or readiness.status or "not_connected",
          readiness = readiness,
          target = fresh,
        })
        return
      end
      local sess = readiness.session or {}
      local snap_agent = target_snapshot.agent or target_snapshot.kind
      local sess_agent = sess.agent
      if snap_agent ~= nil and snap_agent ~= "" and sess_agent ~= nil and sess_agent ~= ""
        and snap_agent ~= sess_agent then
        cb({
          ok = false, status = "identity_stale", reason = "agent_changed",
          readiness = readiness, target = fresh,
        })
        return
      end
      local snap_sid = target_snapshot.session_id
      if snap_sid == nil or snap_sid == "" or (sess.session_id ~= nil and snap_sid ~= sess.session_id) then
        cb({
          ok = false, status = "identity_stale", reason = "session_changed",
          readiness = readiness, target = fresh,
        })
        return
      end
      local effective_agent = snap_agent
      if effective_agent == nil or effective_agent == "" then
        effective_agent = sess_agent or "claude"
      end
      local snap_gen = target_snapshot.generation
      local ready_gen = readiness.generation
      if ready_gen ~= nil then
        if snap_gen ~= nil and tostring(snap_gen) ~= tostring(ready_gen) then
          cb({
            ok = false, status = "identity_stale", reason = "generation_changed",
            readiness = readiness, target = fresh,
          })
          return
        end
        if snap_gen == nil and effective_agent ~= "claude" then
          cb({
            ok = false, status = "identity_stale", reason = "generation_missing",
            readiness = readiness, target = fresh,
          })
          return
        end
      elseif snap_gen ~= nil or effective_agent ~= "claude" then
        cb({
          ok = false, status = "identity_stale", reason = "generation_missing",
          readiness = readiness, target = fresh,
        })
        return
      end
      cb({
        ok = true,
        status = "ok",
        reason = "ok",
        target = fresh,
        actions = vim.deepcopy(readiness.actions),
        generation = ready_gen ~= nil and ready_gen or snap_gen,
        capability_reason = readiness.capability_reason,
        readiness = readiness,
        session = vim.deepcopy(sess),
      })
    end
    if opts.receiver_inspect ~= nil then
      if type(opts.receiver_inspect) == "function" then
        opts.receiver_inspect(handle_inspect)
      else
        vim.schedule(function()
          handle_inspect(opts.receiver_inspect)
        end)
      end
      return
    end
    local ok_rm, receiver_manager = pcall(require, "s2t.output.receiver_manager")
    if ok_rm and receiver_manager then
      receiver_manager.inspect({
        timeout_ms = opts.receiver_timeout_ms,
        status_timeout_ms = opts.receiver_status_timeout_ms,
      }, handle_inspect)
    else
      handle_inspect({ status = "unconfigured", sessions = {}, reason = "manager_unavailable" })
    end
  end)
  return nil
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

--- Build tmux candidates from observed state plus Hub / local discovery data.
--- Pure function (no external calls) for unit tests and target integration.
function M.build_candidates(state, opts)
  opts = opts or {}
  local hub_sessions = opts.hub_sessions
  if hub_sessions == nil and type(opts.receiver_inspect) == "table" then
    hub_sessions = opts.receiver_inspect.sessions
  end
  hub_sessions = type(hub_sessions) == "table" and hub_sessions or {}
  local local_sessions = opts.local_sessions
  if local_sessions == nil then
    local ok, claude = pcall(require, "s2t.output.claude")
    if ok and type(claude) == "table" and type(claude.discover_tmux_sessions) == "function" then
      local d = claude.discover_tmux_sessions(opts)
      local_sessions = d and d.sessions or {}
    else
      local_sessions = {}
    end
  end
  local hub_by_pane = {}
  for _, session in ipairs(hub_sessions) do
    if type(session) == "table" then
      local loc = session.location
      if type(loc) == "table" and loc.type == "tmux" then
        local key = table.concat({
          tostring(loc.socket or ""), tostring(loc.server_pid or ""),
          tostring(loc.server_start or ""), tostring(loc.pane_id or ""),
        }, "|")
        if hub_by_pane[key] == nil then
          hub_by_pane[key] = session
        end
      end
    end
  end
  local local_by_tty = {}
  for _, session in ipairs(local_sessions or {}) do
    local tty = type(session) == "table" and M.normalize_tty(session.tty or "") or ""
    if tty ~= "" and local_by_tty[tty] == nil then
      local_by_tty[tty] = session
    end
  end
  local candidates = {}
  local pane_opts = {
    source = state.source or "tmux",
    host = state.host,
    host_label = opts.host_label or (state.host and opts.host_label or "本机"),
  }
  for _, pane_id in ipairs(state.order or {}) do
    local pane = state.panes[pane_id]
    if pane then
      local key = table.concat({
        tostring(state.socket or ""), tostring(state.server_pid or ""),
        tostring(state.server_start or ""), tostring(pane.pane_id or ""),
      }, "|")
      local hub_session = hub_by_pane[key]
      local local_session = pane.pane_tty ~= "" and local_by_tty[pane.pane_tty] or nil
      if hub_session or local_session then
        local candidate = M.pane_target(state, pane, pane_opts)
        candidate.available = true
        candidate.visible = pane.visible == true
        candidate.attached = pane.attached == true
        candidate.reason = pane.hidden_reason
        candidate.require_reselect = false
        candidate.terminal = candidate.terminal
        if hub_session then
          candidate.agent = hub_session.agent or "claude"
          candidate.session_id = hub_session.session_id
          candidate.generation = hub_session.generation
          candidate.actions = normalize_actions(hub_session.actions)
          candidate.capability_reason = hub_session.capability_reason
          candidate.receiver_status_hint = hub_session.live == true and "connected" or "identity_stale"
          if type(hub_session.location) == "table" then
            candidate.location = vim.deepcopy(hub_session.location)
          end
          if type(hub_session.cwd) == "string" and hub_session.cwd ~= "" then
            candidate.cwd = hub_session.cwd
          end
        else
          candidate.agent = local_session.agent or "claude"
          candidate.session_id = local_session.session_id
          candidate.generation = local_session.generation
          candidate.actions = normalize_actions(local_session.actions)
          candidate.capability_reason = local_session.capability_reason
        end
        if local_session then
          candidate.session_name = local_session.name or candidate.session_name
          candidate.session_status = local_session.status
          candidate.session_pid = local_session.pid
          if type(local_session.cwd) == "string" and local_session.cwd ~= "" then
            candidate.cwd = local_session.cwd
          end
        end
        candidates[#candidates + 1] = candidate
      end
    end
  end
  return candidates
end

--- Enrich a tmux candidate with receiver readiness fields (same shape as cmux).
function M.enrich_candidate(candidate, inspect, settings)
  local ok_rm, receiver_manager = pcall(require, "s2t.output.receiver_manager")
  if not ok_rm or type(receiver_manager) ~= "table" then
    return candidate
  end
  local readiness = receiver_manager.readiness_for_target(inspect or {}, candidate, settings or receiver_manager.settings())
  local display = receiver_manager.display_readiness(readiness, {
    visible = candidate.visible,
    hidden_reason = candidate.reason,
  })
  -- tmux allows detached/background delivery: visibility is informational.
  if candidate.source ~= "cmux" and readiness.status == "connected" then
    display.status = "connected"
    display.status_text = receiver_manager.status_text("connected")
    display.reason = "ok"
  end
  candidate.receiver_status = readiness.status
  candidate.receiver_ready = readiness.receiver_ready == true
  candidate.receiver_reason = readiness.reason
  candidate.receiver_next_step = readiness.next_step
  candidate.receiver_status_text = receiver_manager.status_text(readiness.status)
  candidate.delivery_status = display.status
  candidate.delivery_status_text = display.status_text
  candidate.delivery_reason = display.reason
  candidate.delivery_next_step = display.next_step
  if readiness.actions ~= nil then
    candidate.actions = vim.deepcopy(readiness.actions)
  end
  if readiness.generation ~= nil then
    candidate.generation = readiness.generation
  end
  if readiness.capability_reason ~= nil then
    candidate.capability_reason = readiness.capability_reason
  end
  if readiness.session then
    local hs = readiness.session
    if hs.agent ~= nil and hs.agent ~= "" then
      candidate.agent = hs.agent
    end
    if hs.session_id ~= nil then
      candidate.session_id = hs.session_id
    end
    if hs.pid ~= nil then
      candidate.session_pid = hs.pid
    end
  end
  return candidate
end

return M
