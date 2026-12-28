local log = require("s2t.util.log")
local uuid = require("s2t.util.uuid")

local M = {}

local bindings = {} -- tabpage -> binding
local pending_auth = {} -- tabpage -> { [auth_id] = { version, target_key } }
local listeners = {}
local refresh_seq = {}
local next_binding_version = 0

local function copy(tbl)
  if tbl == nil then
    return nil
  end
  return vim.deepcopy(tbl)
end

local function cmux()
  return require("s2t.output.cmux")
end

local function tmux_config()
  local ok, cfg_mod = pcall(require, "s2t.config")
  if not ok or type(cfg_mod) ~= "table" or type(cfg_mod.get) ~= "function" then
    return {}
  end
  local cfg = cfg_mod.get()
  local tmux = cfg and cfg.output and cfg.output.tmux
  if type(tmux) ~= "table" then
    return {}
  end
  return tmux
end

--- Validate an SSH alias from trusted configuration (KTD5): reject option
--- prefixes, whitespace and control characters; only safe alias characters.
function M.is_valid_ssh_alias(alias)
  if type(alias) ~= "string" or alias == "" or #alias > 255 then
    return false
  end
  if alias:sub(1, 1) == "-" then
    return false
  end
  if alias:find("[%s%c]") ~= nil then
    return false
  end
  return alias:match("^[%w][%w%._@:%-]*$") ~= nil
end

--- Normalized configured SSH hosts (only safe, unique entries are kept).
function M.tmux_hosts()
  local cfg = tmux_config()
  local hosts = {}
  if cfg.enabled ~= true then
    return hosts
  end
  for _, host in ipairs(type(cfg.hosts) == "table" and cfg.hosts or {}) do
    if type(host) == "table" and M.is_valid_ssh_alias(host.ssh) then
      local entry = {
        ssh = host.ssh,
        alias = type(host.alias) == "string" and host.alias ~= "" and host.alias or host.ssh,
        socket = type(host.socket) == "string" and host.socket ~= "" and host.socket or nil,
        dispatch_timeout_ms = host.dispatch_timeout_ms,
      }
      hosts[#hosts + 1] = entry
    end
  end
  return hosts
end

--- Detect the terminal environment this Neovim process is running in.
--- Returns "tmux", "cmux" or "none". TMUX takes precedence when both are set
--- (e.g. a tmux session launched from a cmux terminal): the pane's current
--- context is tmux, so cmux targets are hidden there.
function M.detect_environment(env)
  if type(env) ~= "table" then
    env = vim.env
  end
  if type(env.TMUX) == "string" and env.TMUX ~= "" then
    return "tmux"
  end
  for _, key in ipairs({ "CMUX_TUI_TERMINAL_ID", "CMUX_SURFACE_ID", "CMUX_WORKSPACE_ID", "CMUX_TAB_ID", "CMUX_SOCKET_PATH" }) do
    local value = env[key]
    if type(value) == "string" and value ~= "" then
      return "cmux"
    end
  end
  return "none"
end

--- Provider routing table (KTD1). Never invokes external CLIs.
--- Local providers are mutually exclusive with the current terminal
--- environment: tmux hides cmux targets, cmux hides local tmux targets.
--- SSH targets are independent of the local environment and always remain
--- available when configured and enabled.
function M.providers(opts)
  opts = type(opts) == "table" and opts or {}
  local runtime = opts.runtime or M.detect_environment(opts.env)
  local cmux_enabled = false
  local ok_cmux, cmux_mod = pcall(cmux)
  if ok_cmux and type(cmux_mod) == "table" and type(cmux_mod.is_enabled) == "function" then
    cmux_enabled = cmux_mod.is_enabled() == true
  end
  local cfg = tmux_config()
  local tmux_enabled = cfg.enabled == true
  local cmux_local = cmux_enabled and runtime ~= "tmux"
  local local_tmux = tmux_enabled and cfg.local_enabled ~= false and runtime ~= "cmux"
  local hosts = tmux_enabled and M.tmux_hosts() or {}
  local remote = #hosts > 0
  return {
    runtime = runtime,
    cmux = cmux_local,
    tmux = tmux_enabled,
    tmux_local = local_tmux,
    tmux_remote = remote,
    any = cmux_local or local_tmux or remote,
    local_hub = cmux_local or local_tmux,
    hosts = hosts,
  }
end

function M.source_of(target)
  if type(target) ~= "table" then
    return "cmux"
  end
  if target.source == "tmux" or target.source == "ssh" then
    return target.source
  end
  if type(target.location) == "table" and target.location.type == "ssh_tty" then
    return "ssh"
  end
  if type(target.location) == "table" and target.location.type == "tmux" then
    return target.host and "ssh" or "tmux"
  end
  return "cmux"
end

--- Whether the configured providers allow a target of this source/host.
function M.provider_enabled_for(target)
  local source = M.source_of(target)
  local providers = M.providers()
  if source == "cmux" then
    return providers.cmux == true, "cmux_disabled"
  end
  if source == "tmux" then
    if not providers.tmux then
      return false, "tmux_disabled"
    end
    if not providers.tmux_local then
      return false, "tmux_local_disabled"
    end
    return true, nil
  end
  if source == "ssh" then
    if not providers.tmux then
      return false, "tmux_disabled"
    end
    local host = target and target.host
    if not M.is_valid_ssh_alias(host) then
      return false, "invalid_host"
    end
    for _, configured in ipairs(providers.hosts) do
      if configured.ssh == host then
        return true, nil
      end
    end
    return false, "host_not_configured"
  end
  return false, "unsupported_source"
end

local function emit(event)
  for _, fn in ipairs(listeners) do
    pcall(fn, event)
  end
end

function M.subscribe(fn)
  if type(fn) ~= "function" then
    return function() end
  end
  table.insert(listeners, fn)
  return function()
    for i, item in ipairs(listeners) do
      if item == fn then
        table.remove(listeners, i)
        break
      end
    end
  end
end

function M.reset()
  bindings = {}
  pending_auth = {}
  listeners = {}
  refresh_seq = {}
  next_binding_version = 0
end

local function next_version()
  next_binding_version = next_binding_version + 1
  return next_binding_version
end

local function revoke_tab_auth(tabpage)
  pending_auth[tabpage] = nil
  pcall(function()
    require("s2t.output.dispatch").revoke_tab(tabpage)
  end)
end

local function session_short(value)
  if type(value) ~= "string" or value == "" then
    return nil
  end
  local compact = value:gsub("[^%w]", "")
  if compact == "" then
    return nil
  end
  return compact:sub(1, 8)
end

local function target_identity_key(target)
  if type(target) ~= "table" then
    return "?"
  end
  local source = M.source_of(target)
  if source == "cmux" then
    return table.concat({
      "cmux", tostring(target.workspace_id or ""), tostring(target.surface_id or ""),
      tostring(target.session_id or ""), tostring(target.agent or ""),
      tostring(target.generation or ""),
    }, ":")
  end
  local loc = type(target.location) == "table" and target.location or {}
  if loc.type == "ssh_tty" then
    return table.concat({
      "ssh_tty",
      tostring(target.host or ""),
      tostring(loc.location_id or ""),
      tostring(target.session_id or ""),
      tostring(target.agent or target.kind or ""),
      tostring(target.generation or ""),
    }, ":")
  end
  return table.concat({
    source,
    tostring(target.host or "local"),
    tostring(loc.socket or ""),
    tostring(loc.server_pid or ""),
    tostring(loc.server_start or ""),
    tostring(loc.pane_id or target.pane_id or ""),
    tostring(target.session_id or ""),
    tostring(target.agent or ""),
    tostring(target.generation or ""),
  }, ":")
end

M.target_identity_key = target_identity_key

local function ssh_tty_label(target, loc)
  local host = target.host_label or target.alias or target.host or "?"
  local tty = tostring(loc.tty or target.tty or "?"):gsub("^/dev/", "")
  local agent = target.agent or target.kind or "agent"
  local agent_label = agent == "claude" and "Claude" or agent == "pi" and "Pi"
    or agent == "omp" and "OMP" or tostring(agent)
  local sid = tostring(target.session_id or ""):gsub("[^%w]", ""):sub(1, 8)
  return string.format("%s · SSH · %s · %s · %s",
    tostring(host), tty, agent_label, sid ~= "" and sid or "-")
end

local function format_tmux_label(target)
  local loc = type(target.location) == "table" and target.location or {}
  if loc.type == "ssh_tty" then
    return ssh_tty_label(target, loc)
  end
  local host = target.host_label or target.alias or target.host
  local host_prefix = (type(host) == "string" and host ~= "") and (host .. " · ") or ""
  local session = target.session_title or target.session_name or "?"
  local window = target.window_title or target.window_name or "?"
  local pane = target.pane_id or target.location and target.location.pane_id or "?"
  return string.format("%s%s · %s · %s", host_prefix, tostring(session), tostring(window), tostring(pane))
end

local function normalize_binding_fields(candidate)
  local source = M.source_of(candidate)
  local target = {
    source = source,
    surface_id = candidate.surface_id,
    workspace_id = candidate.workspace_id,
    legacy_workspace_id = candidate.legacy_workspace_id,
    session_id = candidate.session_id,
    agent = candidate.agent or candidate.kind,
    generation = candidate.generation,
    actions = type(candidate.actions) == "table" and copy(candidate.actions) or nil,
    capability_reason = candidate.capability_reason,
    workspace_title = candidate.workspace_title,
    surface_title = candidate.surface_title,
    short_id = candidate.short_id,
    label = candidate.label,
    version = candidate.version,
    window_id = candidate.window_id,
    pane_id = candidate.pane_id,
    host = candidate.host,
    host_label = candidate.host_label or candidate.alias,
    location = type(candidate.location) == "table" and copy(candidate.location) or nil,
    session_name = candidate.session_name,
    session_title = candidate.session_title,
    session_status = candidate.session_status,
    window_title = candidate.window_title,
    window_name = candidate.window_name,
    window_index = candidate.window_index,
    pane_index = candidate.pane_index,
    pane_tty = candidate.pane_tty,
    tty = candidate.tty,
    attached = candidate.attached,
    visible = candidate.visible,
    hidden_reason = candidate.hidden_reason,
    terminal = type(candidate.terminal) == "table" and copy(candidate.terminal) or nil,
    server_pid = candidate.server_pid,
    server_start = candidate.server_start,
    socket = candidate.socket,
    cwd = candidate.cwd,
    metadata_only = candidate.metadata_only,
    foreground = candidate.foreground,
    screen_preview = candidate.screen_preview,
  }
  if type(target.location) == "table" and target.location.type == "ssh_tty" then
    target.pane_id = nil
    target.pane_tty = nil
    target.visible = nil
    target.attached = nil
    target.hidden_reason = nil
    target.metadata_only = true
    target.screen_preview = false
    target.tty = target.tty or target.location.tty
    if type(target.location) == "table" then
      target.location.pane_id = nil
    end
    target.label = ssh_tty_label(target, target.location)
  end
  if not target.short_id then
    if type(target.location) == "table" and target.location.type == "ssh_tty"
      and type(target.location.tty) == "string" then
      target.short_id = (target.location.tty:gsub("^/dev/", ""))
    elseif type(target.surface_id) == "string" and target.surface_id ~= "" then
      local compact = target.surface_id:gsub("-", ""):lower()
      target.short_id = compact:sub(1, 8)
    elseif source ~= "cmux" then
      local pane = target.location and target.location.pane_id or target.pane_id
      if type(pane) == "string" and pane ~= "" then
        target.short_id = pane
      elseif type(target.session_id) == "string" and target.session_id ~= "" then
        target.short_id = session_short and session_short(target.session_id) or target.session_id:sub(1, 8)
      end
    end
  end
  if not target.label then
    if source == "cmux" then
      target.label = cmux().format_label(target)
    else
      target.label = format_tmux_label(target)
    end
  end
  return target
end

local function valid_location(location)
  if type(location) ~= "table" then
    return false
  end
  if location.type == "ssh_tty" then
    return type(location.location_id) == "string" and location.location_id ~= ""
      and type(location.tty) == "string" and location.tty ~= ""
  end
  return location.type == "tmux"
    and type(location.pane_id) == "string" and location.pane_id ~= ""
    and type(location.socket) == "string" and location.socket ~= ""
    and type(location.server_pid) == "number"
    and type(location.server_start) == "string" and location.server_start ~= ""
end

--- Bind a target to a tabpage. Returns a copy of the stored binding.
function M.bind(tabpage, candidate)
  tabpage = tabpage or vim.api.nvim_get_current_tabpage()
  if type(candidate) ~= "table" then
    return nil, "invalid_target"
  end
  local source = M.source_of(candidate)
  if source == "cmux" then
    if type(candidate.surface_id) ~= "string" or candidate.surface_id == ""
      or type(candidate.workspace_id) ~= "string" or candidate.workspace_id == "" then
      return nil, "invalid_target"
    end
  else
    if not valid_location(candidate.location) then
      return nil, "invalid_target"
    end
    if candidate.location.type == "ssh_tty"
      and (source ~= "ssh" or candidate.generation == nil) then
      return nil, "invalid_target"
    end
    if type(candidate.session_id) ~= "string" or candidate.session_id == "" then
      return nil, "invalid_target"
    end
    if source == "ssh" and not M.is_valid_ssh_alias(candidate.host) then
      return nil, "invalid_host"
    end
    if source == "tmux" and candidate.host ~= nil and candidate.host ~= "" then
      return nil, "invalid_target"
    end
  end
  local enabled, why = M.provider_enabled_for(candidate)
  if not enabled and not (source == "cmux" and not M.providers().any) then
    -- Binding disabled providers is refused so stale bindings cannot arm delivery.
    return nil, why or "provider_disabled"
  end
  revoke_tab_auth(tabpage)
  local binding = normalize_binding_fields(candidate)
  binding.version = next_version()
  binding.bound_at = os.time()
  binding.preview_status = nil
  binding.preview_reason = nil
  bindings[tabpage] = binding
  local payload = copy(binding)
  emit({ type = "bind", tabpage = tabpage, binding = payload })
  return payload
end

function M.get(tabpage)
  tabpage = tabpage or vim.api.nvim_get_current_tabpage()
  return copy(bindings[tabpage])
end

function M.list_bindings()
  local out = {}
  for tab, binding in pairs(bindings) do
    out[tab] = copy(binding)
  end
  return out
end

--- Snapshot the current tab binding for one request and issue a pending
--- remote authorization token. Does not probe or start any provider/hub.
function M.snapshot(tabpage)
  tabpage = tabpage or vim.api.nvim_get_current_tabpage()
  local binding = bindings[tabpage]
  if not binding then
    return nil
  end
  local enabled = M.provider_enabled_for(binding)
  if not enabled then
    return nil
  end
  local snap = copy(binding)
  local auth_id = uuid.v4()
  pending_auth[tabpage] = pending_auth[tabpage] or {}
  pending_auth[tabpage][auth_id] = {
    version = binding.version,
    target_key = target_identity_key(binding),
  }
  snap.auth_id = auth_id
  snap.version = binding.version
  return snap
end

function M.is_authorized(tabpage, auth_id, target)
  if tabpage == nil or auth_id == nil then
    return false
  end
  local tokens = pending_auth[tabpage]
  local entry = tokens ~= nil and tokens[auth_id] or nil
  if entry == nil then
    return false
  end
  if type(target) == "table" then
    if target.version ~= nil and entry.version ~= target.version then
      return false
    end
    if target_identity_key(target) ~= entry.target_key then
      return false
    end
  end
  return true
end

function M.release_auth(tabpage, auth_id)
  if tabpage == nil or auth_id == nil then
    return
  end
  local tokens = pending_auth[tabpage]
  if tokens then
    tokens[auth_id] = nil
    if next(tokens) == nil then
      pending_auth[tabpage] = nil
    end
  end
end

--- Clear a tabpage binding and revoke any unsubmitted remote authorization
--- issued for that tabpage.
function M.clear(tabpage)
  tabpage = tabpage or vim.api.nvim_get_current_tabpage()
  local had = bindings[tabpage] ~= nil
  bindings[tabpage] = nil
  revoke_tab_auth(tabpage)
  emit({ type = "clear", tabpage = tabpage })
  return had
end

function M.prune_invalid()
  local removed = {}
  for tab in pairs(bindings) do
    if not vim.api.nvim_tabpage_is_valid(tab) then
      table.insert(removed, tab)
    end
  end
  for tab in pairs(pending_auth) do
    if not vim.api.nvim_tabpage_is_valid(tab) then
      local exists = false
      for _, tab2 in ipairs(removed) do
        if tab2 == tab then
          exists = true
          break
        end
      end
      if not exists then
        table.insert(removed, tab)
      end
    end
  end
  for _, tab in ipairs(removed) do
    local had = bindings[tab] ~= nil
    bindings[tab] = nil
    revoke_tab_auth(tab)
    if had then
      emit({ type = "clear", tabpage = tab, closed = true })
    end
  end
  return #removed
end

--- Fetch/parse topology using an injected fixture or the real cmux CLI.
---@return any proc|nil
local function load_topology(opts, cb)
  opts = opts or {}
  if opts.parsed then
    vim.schedule(function()
      cb({ ok = true, parsed = opts.parsed })
    end)
    return nil
  end
  if opts.topology_json then
    local parsed, err = cmux().parse_topology(opts.topology_json)
    vim.schedule(function()
      if parsed then
        cb({ ok = true, parsed = parsed })
      else
        cb({ ok = false, error = err or "invalid_topology", parsed = nil })
      end
    end)
    return nil
  end
  if type(opts.fetch) == "function" then
    local ok, proc = pcall(opts.fetch, opts, cb)
    if not ok then
      vim.schedule(function()
        cb({ ok = false, error = "fetch_failed" })
      end)
      return nil
    end
    return proc
  end
  if not opts.force and not cmux().is_enabled() then
    vim.schedule(function()
      cb({ ok = false, error = "disabled" })
    end)
    return nil
  end
  return cmux().fetch_topology(opts, cb)
end

local function normalized_info(binding, status, visible, reason, label, target)
  local b = copy(binding)
  if b then
    b.preview_status = status
    b.preview_reason = reason
  end
  return {
    bound = binding ~= nil,
    binding = b,
    status = status,
    visible = visible == true,
    reason = reason,
    label = label or (binding and binding.label) or "未绑定目标",
    target = copy(target),
  }
end

local function tmux_provider()
  local ok, mod = pcall(require, "s2t.output.tmux")
  if ok and type(mod) == "table" then
    return mod
  end
  return nil
end

local function load_provider_state(source, binding, opts, cb)
  if source == "cmux" then
    return load_topology(opts, cb)
  end
  local mod = tmux_provider()
  if not mod or type(mod.fetch_state) ~= "function" then
    vim.schedule(function()
      cb({ ok = false, error = "provider_unavailable" })
    end)
    return nil
  end
  local invoked, proc = pcall(mod.fetch_state, binding, opts, function(res)
    cb({
      ok = res and res.ok == true,
      error = res and res.error or nil,
      state = res and (res.state or res) or nil,
    })
  end)
  if not invoked then
    vim.schedule(function()
      cb({ ok = false, error = "provider_error" })
    end)
    return nil
  end
  return proc
end

local function resolve_provider_binding(source, state, binding)
  if source == "cmux" then
    return cmux().resolve_binding(state, binding)
  end
  local mod = tmux_provider()
  if not mod or type(mod.resolve_binding) ~= "function" then
    return { status = "error", reason = "provider_unavailable", visible = false }
  end
  local ok, resolved = pcall(mod.resolve_binding, state, binding)
  if not ok or type(resolved) ~= "table" then
    return { status = "error", reason = "provider_error", visible = false }
  end
  return resolved
end

local function resolve_binding_parsed(tabpage, binding, parsed, emit_update, source)
  local resolved = resolve_provider_binding(source or "cmux", parsed, binding)
  local res_status = resolved.status
  if res_status == "ok" or res_status == "hidden" then
    local target = resolved.target
    if target then
      for _, field in ipairs({
        "workspace_title", "surface_title", "short_id", "label", "legacy_workspace_id",
        "session_title", "session_name", "window_title", "window_name",
        "window_index", "pane_index", "pane_tty", "tty", "attached", "visible",
        "hidden_reason", "server_pid", "server_start", "socket", "pane_id",
      }) do
        if target[field] ~= nil then
          binding[field] = target[field]
        end
      end
    end
    binding.preview_status = res_status
    binding.preview_reason = resolved.reason
    if emit_update then
      emit({ type = "update", tabpage = tabpage, binding = copy(binding) })
    end
    return normalized_info(binding, res_status, resolved.visible, resolved.reason,
      resolved.label or binding.label, target), resolved
  end
  binding.preview_status = res_status
  binding.preview_reason = resolved.reason
  return normalized_info(binding, res_status, false, resolved.reason,
    resolved.label or binding.label, resolved.target), resolved
end

--- Refresh a stored binding against fresh topology. Never implicitly rebinds
--- after invalid JSON, duplicate short ids, socket errors, removal or identity
--- changes; labels are refreshed on rename.
function M.refresh(tabpage, opts, cb)
  if type(opts) == "function" then
    cb = opts
    opts = {}
  end
  opts = opts or {}
  cb = cb or function() end
  tabpage = tabpage or vim.api.nvim_get_current_tabpage()
  local binding = bindings[tabpage]
  if not binding then
    vim.schedule(function()
      cb({ bound = false, status = "unbound", visible = false, reason = "unbound" })
    end)
    return nil
  end
  refresh_seq[tabpage] = (refresh_seq[tabpage] or 0) + 1
  local seq = refresh_seq[tabpage]
  local bound_version = binding.version
  local source = M.source_of(binding)
  local enabled, why = M.provider_enabled_for(binding)
  if not enabled then
    binding.preview_status = "error"
    binding.preview_reason = why or "provider_disabled"
    vim.schedule(function()
      cb(normalized_info(binding, "error", false, why or "provider_disabled",
        binding.label, nil))
    end)
    return nil
  end
  if source == "ssh" then
    local ok_ssh, ssh = pcall(require, "s2t.output.ssh")
    if not ok_ssh or type(ssh.inspect_target) ~= "function" then
      vim.schedule(function()
        cb(normalized_info(binding, "error", false, "provider_unavailable", binding.label, nil))
      end)
      return nil
    end
    return ssh.inspect_target(binding, opts, function(res)
      local current = bindings[tabpage]
      if not current then
        cb({ bound = false, status = "unbound", visible = false, reason = "unbound" })
        return
      end
      if seq ~= refresh_seq[tabpage] or current.version ~= bound_version then
        local stale = copy(current)
        local info = normalized_info(stale, stale.preview_status or "stale", false,
          "stale_refresh", stale.label, nil)
        info.stale = true
        cb(info)
        return
      end
      local is_tty = type(current.location) == "table" and current.location.type == "ssh_tty"
      if res and res.ok == true and res.status == "ok" and type(res.target) == "table" then
        local fresh = res.target
        for _, field in ipairs({
          "label", "location", "actions", "generation", "capability_reason", "tty",
          "terminal", "short_id", "cwd", "foreground", "metadata_only", "screen_preview",
          "visible", "session_name", "window_name", "pane_tty",
        }) do
          if fresh[field] ~= nil then
            current[field] = copy(fresh[field])
          end
        end
        current.preview_status = "ok"
        current.preview_reason = res.reason or "ok"
        emit({ type = "update", tabpage = tabpage, binding = copy(current) })
        local info = normalized_info(current, "ok", current.visible == true,
          res.reason or "ok", current.label, fresh)
        info.ready = true
        info.actions = copy(current.actions)
        info.generation = current.generation
        info.capability_reason = current.capability_reason
        info.hub = copy(res.hub)
        info.hub_online = res.hub_online ~= false
        info.hub_capabilities = copy(res.hub_capabilities)
        info.helper_capabilities = copy(res.helper_capabilities)
        info.metadata_only = is_tty or res.metadata_only == true
        info.screen_preview = is_tty and false or res.screen_preview
        info.foreground = res.foreground
        cb(info)
        return
      end
      local status = (res and res.status) or "error"
      local reason = (res and res.reason) or (res and res.error) or "refresh_failed"
      current.preview_status = status
      current.preview_reason = reason
      local info = normalized_info(current, status, false, reason, current.label, nil)
      info.ready = false
      info.ok = res and res.ok == true or false
      info.actions = (res and copy(res.actions)) or copy(current.actions)
      info.generation = current.generation
      info.observed_generation = res and res.observed_generation or nil
      info.capability_reason = (res and res.capability_reason) or current.capability_reason
      info.next_step = res and res.next_step or nil
      info.hub = res and copy(res.hub) or nil
      info.hub_online = res and res.hub_online or false
      info.hub_error = res and res.hub_error or nil
      info.hub_capabilities = res and copy(res.hub_capabilities) or nil
      info.metadata_only = is_tty or (res and res.metadata_only == true) or false
      info.screen_preview = is_tty and false or (res and res.screen_preview)
      info.foreground = res and res.foreground
      info.transport_error = res and res.transport_error or nil
      cb(info)
    end)
  end
  return load_provider_state(source, binding, opts, function(res)
    local current = bindings[tabpage]
    if not current then
      cb({ bound = false, status = "unbound", visible = false, reason = "unbound" })
      return
    end
    -- Ignore stale/out-of-order refreshes (rebind, clear, or a newer refresh started).
    if seq ~= refresh_seq[tabpage] or current.version ~= bound_version then
      local stale = copy(current)
      local info = normalized_info(stale, stale.preview_status or "stale", false,
        "stale_refresh", stale.label, nil)
      info.stale = true
      cb(info)
      return
    end
    local state = res.state or res.parsed
    if not res.ok or not state then
      local reason = res.error or "invalid_topology"
      current.preview_status = "error"
      current.preview_reason = reason
      log.debug("Target", "refresh error", { reason = reason, tabpage = tabpage })
      cb(normalized_info(current, "error", false, reason, current.label, nil))
      return
    end
    local info = resolve_binding_parsed(tabpage, current, state, true, source)
    cb(info)
  end)
end

--- Preview a target snapshot/candidate: validate against live topology, refresh
--- labels and (when visible) trigger the cmux flash without changing focus.
function M.preview(target, opts, cb)
  if type(opts) == "function" then
    cb = opts
    opts = {}
  end
  opts = opts or {}
  cb = cb or function() end
  if type(target) ~= "table" then
    vim.schedule(function()
      cb({
        status = "missing",
        visible = false,
        flashed = false,
        reason = "target_missing",
        label = "未绑定目标",
      })
    end)
    return nil
  end

  local source = M.source_of(target)
  if source ~= "cmux" then
    local enabled, why = M.provider_enabled_for(target)
    if not enabled then
      vim.schedule(function()
        cb({
          status = "error",
          visible = false,
          flashed = false,
          error = why or "provider_disabled",
          reason = why or "provider_disabled",
          label = target.label or format_tmux_label(target),
        })
      end)
      return nil
    end
    local mod = tmux_provider()
    if not mod or type(mod.preview) ~= "function" then
      vim.schedule(function()
        cb({
          status = "error",
          visible = false,
          flashed = false,
          error = "provider_unavailable",
          reason = "provider_unavailable",
          label = target.label or format_tmux_label(target),
        })
      end)
      return nil
    end
    return mod.preview(target, opts, cb)
  end

  local function finish_from_parsed(parsed)
    local resolved = cmux().resolve_binding(parsed, target)
    if resolved.status ~= "ok" and resolved.status ~= "hidden" then
      cb({
        status = resolved.status,
        visible = false,
        flashed = false,
        reason = resolved.reason,
        label = resolved.label or target.label or cmux().format_label(target),
        target = copy(resolved.target),
      })
      return
    end
    local fresh = resolved.target or target
    local label = resolved.label or fresh.label or target.label
    if resolved.status == "hidden" then
      cb({
        status = "hidden",
        visible = false,
        flashed = false,
        reason = resolved.reason,
        label = label,
        target = copy(fresh),
      })
      return
    end
    if opts.flash == false then
      cb({
        status = "ok",
        visible = true,
        flashed = false,
        label = label,
        target = copy(fresh),
      })
      return
    end
    local workspace_id = fresh.workspace_id or target.workspace_id
    local surface_id = fresh.surface_id or target.surface_id
    local function on_flash(fr)
      if fr and fr.ok then
        cb({
          status = "ok",
          visible = true,
          flashed = true,
          label = label,
          target = copy(fresh),
        })
      else
        cb({
          status = "ok",
          visible = true,
          flashed = false,
          flash_failed = true,
          flash_error = (fr and fr.error) or "flash_failed",
          reason = (fr and fr.error) or "flash_failed",
          label = label,
          target = copy(fresh),
        })
      end
    end
    if workspace_id == nil or surface_id == nil then
      on_flash({ ok = false, error = "invalid_target" })
      return
    end
    local flash_opts = vim.tbl_extend("force", {}, opts.flash_opts or {})
    if flash_opts.pane_id == nil then
      flash_opts.pane_id = fresh.pane_id or target.pane_id
    end
    if flash_opts.cli == nil and opts.cli ~= nil then
      flash_opts.cli = opts.cli
    end
    if flash_opts.force == nil and opts.force ~= nil then
      flash_opts.force = opts.force
    end
    if flash_opts.config == nil and opts.config ~= nil then
      flash_opts.config = opts.config
    end
    if flash_opts.timeout_ms == nil and opts.timeout_ms ~= nil then
      flash_opts.timeout_ms = opts.timeout_ms
    end
    local ok_flash = pcall(cmux().flash, workspace_id, surface_id, flash_opts, on_flash)
    if not ok_flash then
      on_flash({ ok = false, error = "flash_failed" })
    end
  end

  return load_topology(opts, function(res)
    if not res.ok or not res.parsed then
      cb({
        status = "error",
        visible = false,
        flashed = false,
        error = res.error or "invalid_topology",
        reason = res.error or "invalid_topology",
        label = target.label or cmux().format_label(target),
      })
      return
    end
    finish_from_parsed(res.parsed)
  end)
end

local function sessions_by_surface(sessions)
  local map = {}
  if type(sessions) ~= "table" then
    return map
  end
  for _, session in ipairs(sessions) do
    if type(session) == "table" and type(session.surface_id) == "string" then
      if map[session.surface_id] == nil then
        map[session.surface_id] = session
      end
    end
  end
  -- Also accept a direct surface_id -> session map for fixtures.
  for k, v in pairs(sessions) do
    if type(k) == "string" and type(v) == "table" and v.surface_id == nil then
      local copy_v = copy(v)
      copy_v.surface_id = k
      map[k] = copy_v
    end
  end
  return map
end

local function live_discovery(opts)
  local ok1, c = pcall(function()
    return require("s2t.output.claude").discover_sessions(opts)
  end)
  local ok2, x = pcall(function()
    return require("s2t.output.codex").discover_sessions(opts)
  end)
  local sessions = {}
  local any_ok = false
  if ok1 and type(c) == "table" then
    any_ok = any_ok or c.ok == true
    for _, s in ipairs(c.sessions or {}) do
      table.insert(sessions, s)
    end
  end
  if ok2 and type(x) == "table" then
    any_ok = any_ok or x.ok == true
    for _, s in ipairs(x.sessions or {}) do
      table.insert(sessions, s)
    end
  end
  return { ok = any_ok, sessions = sessions }
end

local function invoke_inspect(opts, cb)
  if opts.receiver_inspect ~= nil then
    if type(opts.receiver_inspect) == "function" then
      opts.receiver_inspect(cb)
    else
      vim.schedule(function()
        cb(opts.receiver_inspect)
      end)
    end
    return
  end
  local ok_rm, receiver_manager = pcall(require, "s2t.output.receiver_manager")
  if ok_rm and receiver_manager and type(receiver_manager.inspect) == "function" then
    receiver_manager.inspect({
      timeout_ms = opts.receiver_timeout_ms,
      status_timeout_ms = opts.receiver_status_timeout_ms,
    }, cb)
  else
    cb({ status = "unconfigured", sessions = {}, reason = "manager_unavailable" })
  end
end

local MAX_REMOTE_HOST_CONCURRENCY = 4

--- Query configured SSH hosts concurrently with bounded concurrency and
--- per-host timeouts. Provider errors are isolated per host.
local function collect_remote_candidates(opts, hosts, cb)
  cb = cb or function() end
  hosts = type(hosts) == "table" and hosts or {}
  if #hosts == 0 then
    vim.schedule(function()
      cb({ candidates = {}, errors = {}, hosts = {} })
    end)
    return
  end
  local ok_ssh, ssh = pcall(require, "s2t.output.ssh")
  if not ok_ssh or type(ssh) ~= "table" or type(ssh.list_candidates) ~= "function" then
    vim.schedule(function()
      cb({
        candidates = {},
        errors = { { host = hosts[1] and hosts[1].alias or "?", error = "provider_unavailable" } },
        hosts = hosts,
      })
    end)
    return
  end
  local combined = {}
  local errors = {}
  local next_index = 1
  local completed = 0
  local total = #hosts
  local function finish_one()
    completed = completed + 1
    if completed >= total then
      vim.schedule(function()
        cb({ candidates = combined, errors = errors, hosts = hosts })
      end)
    end
  end
  local function launch_next()
    local idx = next_index
    if idx > total then
      return
    end
    next_index = idx + 1
    local host = hosts[idx]
    local ok_call, call_err = pcall(ssh.list_candidates, host, opts, function(res)
      if type(res) == "table" and res.ok and type(res.candidates) == "table" then
        for _, cand in ipairs(res.candidates) do
          combined[#combined + 1] = cand
        end
      else
        errors[#errors + 1] = {
          host = host.alias or host.ssh,
          ssh = host.ssh,
          error = type(res) == "table" and res.error or "remote_error",
        }
      end
      finish_one()
      launch_next()
    end)
    if not ok_call then
      errors[#errors + 1] = {
        host = host.alias or host.ssh,
        ssh = host.ssh,
        error = "provider_error",
        detail = tostring(call_err),
      }
      finish_one()
      launch_next()
    end
  end
  for _ = 1, math.min(MAX_REMOTE_HOST_CONCURRENCY, total) do
    launch_next()
  end
end

--- Merge provider candidate lists: nested receiving sessions appear once and--- Merge provider candidate lists: nested receiving sessions appear once and
--- tmux rows supersede outer cmux rows for the same session identity (even if
--- the inner row is blocked, so the outer surface cannot be used as fallback).
local function dedupe_merged_candidates(candidates)
  local tmux_sessions = {}
  for _, c in ipairs(candidates) do
    if c.source ~= "cmux" and type(c.session_id) == "string" and c.session_id ~= "" then
      local host_scope = c.source == "ssh" and tostring(c.host or "") or "local"
      tmux_sessions[host_scope .. "|" .. c.session_id .. "|" .. tostring(c.agent or "")] = true
    end
  end
  local out = {}
  local seen = {}
  for _, c in ipairs(candidates) do
    local drop = false
    if c.source == "cmux" and type(c.session_id) == "string" and c.session_id ~= "" then
      local host_scope = "local"
      if tmux_sessions[host_scope .. "|" .. c.session_id .. "|" .. tostring(c.agent or "")] then
        drop = true
      end
    end
    if not drop then
      local loc = type(c.location) == "table" and c.location or {}
      local place = loc.location_id or loc.pane_id or (loc.type == "ssh_tty" and loc.tty) or ""
      local loc_kind = loc.type or ""
      local host_key = tostring(c.host or "")
      local dedupe_key = table.concat({
        tostring(c.source or "cmux"), host_key, loc_kind,
        tostring(c.surface_id or place or ""),
        tostring(c.session_id or ""), tostring(c.agent or ""),
      }, "|")
      if c.session_id ~= nil and c.session_id ~= "" and seen[dedupe_key] then
        drop = true
      elseif c.session_id ~= nil and c.session_id ~= "" then
        seen[dedupe_key] = true
      end
      if not drop then
        out[#out + 1] = c
      end
    end
  end
  return out
end

local function tmux_candidate_batch(opts, inspect, cb)
  local tmux_mod = tmux_provider()
  if not tmux_mod or type(tmux_mod.fetch_state) ~= "function"
    or type(tmux_mod.build_candidates) ~= "function" then
    cb({ ok = false, error = "provider_unavailable", candidates = {} })
    return
  end
  local function build(state)
    local local_sessions = opts.local_sessions
    if local_sessions == nil then
      local okc, claude = pcall(require, "s2t.output.claude")
      if okc and type(claude.discover_tmux_sessions) == "function" then
        local d = claude.discover_tmux_sessions(opts)
        local_sessions = d and d.sessions or {}
      else
        local_sessions = {}
      end
    end
    local cands = tmux_mod.build_candidates(state, {
      hub_sessions = type(inspect) == "table" and inspect.sessions or {},
      local_sessions = local_sessions,
      receiver_inspect = inspect,
      host_label = opts.host_label,
    })
    local settings = nil
    pcall(function()
      settings = require("s2t.output.receiver_manager").settings()
    end)
    for _, cand in ipairs(cands) do
      if type(tmux_mod.enrich_candidate) == "function" then
        tmux_mod.enrich_candidate(cand, inspect or {}, settings)
      end
    end
    cb({
      ok = true,
      candidates = cands,
      state = state,
      topology = state,
      discovery_ok = true,
    })
  end
  if opts.tmux_state then
    vim.schedule(function()
      build(opts.tmux_state)
    end)
    return
  end
  tmux_mod.fetch_state(nil, opts, function(res)
    if not res or not res.ok or not res.state then
      cb({
        ok = true,
        candidates = {},
        provider_error = res and res.error or "invalid_topology",
        discovery_ok = false,
      })
      return
    end
    build(res.state)
  end)
end

local function target_scope_mode(opts)
  local override = opts and opts.target_scope
  if override == "all" or override == "context" then
    return override
  end
  local ok, cfg_mod = pcall(require, "s2t.config")
  if ok and type(cfg_mod) == "table" and type(cfg_mod.get) == "function" then
    local cfg = cfg_mod.get()
    local scope = cfg and cfg.output and cfg.output.target_scope
    if scope == "all" then
      return "all"
    end
  end
  return "context"
end

local function canonical_dir(path)
  if type(path) ~= "string" then
    return nil
  end
  local value = vim.trim(path)
  if value == "" then
    return nil
  end
  if value == "~" or value:sub(1, 2) == "~/" then
    value = vim.fn.expand(value)
  end
  local uv = vim.uv or vim.loop
  if uv and type(uv.fs_realpath) == "function" then
    local ok, resolved = pcall(uv.fs_realpath, value)
    if ok and type(resolved) == "string" and resolved ~= "" then
      value = resolved
    end
  end
  value = value:gsub("/+$", "")
  if value == "" then
    value = "/"
  end
  return value
end

--- A candidate stays visible when it is in the current cmux workspace, shares
--- the current working directory, or when context is unknown (fail-open).
--- Configured remote targets are never filtered by local directory.
local function candidate_in_scope(candidate, ctx)
  local source = M.source_of(candidate)
  local host = candidate.host
  if source == "ssh" or (type(host) == "string" and host ~= "") then
    return true
  end
  local cand_dir = canonical_dir(candidate.cwd)
  local same_dir = cand_dir ~= nil and ctx.cwd ~= nil and cand_dir == ctx.cwd
  local dir_diff = cand_dir ~= nil and ctx.cwd ~= nil and cand_dir ~= ctx.cwd
  if source == "cmux" then
    local cand_ws = type(candidate.workspace_id) == "string" and candidate.workspace_id ~= ""
      and candidate.workspace_id or nil
    if ctx.cmux_workspace ~= nil and cand_ws ~= nil then
      if cand_ws == ctx.cmux_workspace then
        return true
      end
      if same_dir then
        return true
      end
      if dir_diff then
        return false
      end
      return true
    end
  end
  if same_dir then
    return true
  end
  if dir_diff then
    return false
  end
  return true
end

local function apply_target_scope(res, opts)
  if type(res) ~= "table" or res.ok ~= true or type(res.candidates) ~= "table" then
    return res
  end
  local mode = target_scope_mode(opts)
  res.scope = mode
  res.scope_hidden_count = 0
  if mode == "all" then
    return res
  end
  local parsed = type(res.parsed) == "table" and res.parsed or nil
  local workspace_id = opts.cmux_workspace_id
  if type(workspace_id) ~= "string" or workspace_id == "" then
    workspace_id = parsed and parsed.caller_workspace_id or nil
  end
  if type(workspace_id) ~= "string" or workspace_id == "" then
    workspace_id = nil
  end
  local current_cwd = opts.current_cwd
  if type(current_cwd) ~= "string" or current_cwd == "" then
    current_cwd = vim.fn.getcwd()
  end
  local ctx = {
    cmux_workspace = workspace_id,
    cwd = canonical_dir(current_cwd),
  }
  local binding = opts.binding
  if binding == nil and opts.tabpage ~= nil then
    binding = M.get(opts.tabpage)
  end
  local binding_key = type(binding) == "table" and target_identity_key(binding) or nil
  local kept = {}
  local hidden = 0
  for _, candidate in ipairs(res.candidates) do
    if type(candidate) ~= "table" then
      kept[#kept + 1] = candidate
    elseif candidate_in_scope(candidate, ctx) then
      candidate.out_of_scope = nil
      kept[#kept + 1] = candidate
    else
      local key = target_identity_key(candidate)
      if binding_key ~= nil and key == binding_key then
        candidate.out_of_scope = true
        kept[#kept + 1] = candidate
      else
        hidden = hidden + 1
      end
    end
  end
  res.candidates = kept
  res.scope_hidden_count = hidden
  return res
end

--- List candidate Claude Code / Pi / OMP terminals across enabled providers
--- (cmux, local tmux, and remote hosts in later units), including hidden or
--- detached targets marked with a reason. By default only targets in the
--- current cmux workspace or same working directory are returned
--- (output.target_scope = "context"; "all" disables filtering).
function M.list_candidates(opts, cb)
  if type(opts) == "function" then
    cb = opts
    opts = {}
  end
  opts = opts or {}
  cb = cb or function() end
  local function finish(res)
    cb(apply_target_scope(res, opts))
  end
  local providers = M.providers(opts)
  if not opts.force and not providers.any then
    vim.schedule(function()
      finish({ ok = false, error = "disabled", candidates = {} })
    end)
    return nil
  end
  local fixture_cmux = opts.force and (opts.parsed ~= nil or opts.topology_json ~= nil
    or type(opts.fetch) == "function")
  if not providers.cmux and not fixture_cmux then
    if not providers.tmux_local and providers.tmux_remote then
      collect_remote_candidates(opts, providers.hosts, function(rres)
        finish({
          ok = true,
          candidates = dedupe_merged_candidates(rres.candidates or {}),
          discovery_ok = #(rres.errors or {}) < #providers.hosts,
          remote_errors = rres.errors,
          receiver_status = "remote",
        })
      end)
      return nil
    end
    if providers.tmux_local then
      invoke_inspect(opts, function(inspect)
        tmux_candidate_batch(opts, inspect, function(tres)
          local base = {
            ok = true,
            candidates = tres.candidates or {},
            parsed = tres.state,
            targets = tres.state,
            discovery_ok = tres.discovery_ok ~= false,
            provider_error = tres.provider_error,
            receiver_status = inspect and inspect.status or nil,
            receiver_capabilities = inspect and inspect.capabilities or nil,
          }
          if not providers.tmux_remote then
            finish(base)
            return
          end
          collect_remote_candidates(opts, providers.hosts, function(rres)
            for _, cand in ipairs(rres.candidates or {}) do
              base.candidates[#base.candidates + 1] = cand
            end
            base.candidates = dedupe_merged_candidates(base.candidates)
            base.remote_errors = rres.errors
            finish(base)
          end)
        end)
      end)
      return nil
    end
    vim.schedule(function()
      finish({ ok = false, error = "provider_unavailable", candidates = {} })
    end)
    return nil
  end
  return load_topology(opts, function(res)
    if not res.ok or not res.parsed then
      finish({ ok = false, error = res.error or "invalid_topology", candidates = {} })
      return
    end
    local raw = cmux().list_candidates(res.parsed, opts)
    local sessions = opts.sessions
    local discovery_ok = opts.sessions ~= nil
    if sessions == nil and type(opts.discover_sessions) == "function" then
      local d = opts.discover_sessions(opts)
      if type(d) == "table" then
        sessions = d.sessions or d
        discovery_ok = d.ok ~= false
      end
    elseif sessions == nil then
      local d = live_discovery(opts)
      sessions = d.sessions
      discovery_ok = d.ok
    end
    local by_surface = sessions_by_surface(sessions or {})
    local require_agent = opts.require_agent ~= false
    local candidates = {}
    for _, target in ipairs(raw) do
      local session = by_surface[target.surface_id]
      if (not require_agent) or session or (not discovery_ok) then
        local candidate = copy(target)
        if session then
          candidate.agent = session.agent
          candidate.session_id = session.session_id
          candidate.session_name = session.name
          candidate.session_status = session.status
          candidate.session_pid = session.pid
          candidate.cwd = session.cwd
          candidate.generation = session.generation
          candidate.actions = type(session.actions) == "table" and copy(session.actions) or nil
          candidate.capability_reason = session.capability_reason
        else
          candidate.agent = candidate.agent or "unknown"
          candidate.session_id = nil
          candidate.session_status = "unknown"
        end
        candidate.available = target.surface_type == "terminal"
        candidate.visible = target.visible == true
        candidate.reason = target.hidden_reason
        candidate.require_reselect = false
        candidates[#candidates + 1] = candidate
      end
    end
    local base = {
      ok = true,
      candidates = candidates,
      parsed = res.parsed,
      targets = res.parsed.targets,
      discovery_ok = discovery_ok,
    }
    local function apply_receiver(inspect)
      local ok_rm, receiver_manager = pcall(require, "s2t.output.receiver_manager")
      if ok_rm and receiver_manager and type(receiver_manager.readiness_for_target) == "function" then
        local settings = receiver_manager.settings()
        local inspect_sessions = type(inspect) == "table" and type(inspect.sessions) == "table"
          and inspect.sessions or {}
        local existing = {}
        for _, candidate in ipairs(candidates) do
          existing[candidate.surface_id] = candidate
        end
        local raw_by_id = {}
        for _, raw_target in ipairs(raw) do
          raw_by_id[raw_target.surface_id] = raw_target
        end
        local function nonempty(value)
          if type(value) == "string" and value ~= "" then
            return value
          end
          return nil
        end
        local self_surface = opts.self_surface_id or res.parsed.caller_surface_id
          or nonempty(vim.env.CMUX_TUI_TERMINAL_ID)
          or nonempty(vim.env.CMUX_SURFACE_ID)
        local exclude = opts.exclude_surface_ids or {}
        for _, session in ipairs(inspect_sessions) do
          if type(session) == "table" and type(session.surface_id) == "string" then
            local sid = session.surface_id
            local candidate = existing[sid]
            if not candidate then
              local raw_target = raw_by_id[sid]
              if raw_target and raw_target.surface_type ~= "browser"
                and sid ~= self_surface and not exclude[sid] then
                candidate = copy(raw_target)
                candidate.agent = session.agent or "claude"
                candidate.session_id = session.session_id
                candidate.session_name = session.name
                candidate.session_status = session.status
                candidate.session_pid = session.pid
                candidate.cwd = session.cwd
                candidate.available = raw_target.surface_type == "terminal"
                candidate.visible = raw_target.visible == true
                candidate.reason = raw_target.hidden_reason
                candidate.require_reselect = false
                candidates[#candidates + 1] = candidate
                existing[sid] = candidate
              end
            elseif candidate.session_id == nil and session.session_id then
              candidate.agent = session.agent or candidate.agent
              candidate.session_id = session.session_id
              candidate.session_name = session.name
              candidate.session_pid = session.pid
            end
            if candidate ~= nil and candidate.cwd == nil and session.cwd ~= nil then
              candidate.cwd = session.cwd
            end
          end
        end
        for _, candidate in ipairs(candidates) do
          candidate.source = candidate.source or "cmux"
          local readiness = receiver_manager.readiness_for_target(inspect or {}, candidate, settings)
          local display = receiver_manager.display_readiness(readiness, {
            visible = candidate.visible,
            hidden_reason = candidate.reason,
          })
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
            candidate.actions = copy(readiness.actions)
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
        end
        base.receiver_status = inspect and inspect.status or nil
        base.receiver_status_text = inspect and receiver_manager.status_text(inspect.status) or nil
        base.receiver_reason = inspect and inspect.reason or nil
        base.receiver_next_step = inspect and inspect.next_step or nil
        base.receiver_capabilities = inspect and inspect.capabilities or nil
      end
      local function collect_remote_finish()
        if not providers.tmux_remote then
          base.candidates = dedupe_merged_candidates(base.candidates)
          finish(base)
          return
        end
        collect_remote_candidates(opts, providers.hosts, function(rres)
          for _, cand in ipairs(rres.candidates or {}) do
            base.candidates[#base.candidates + 1] = cand
          end
          base.remote_errors = rres.errors
          base.candidates = dedupe_merged_candidates(base.candidates)
          finish(base)
        end)
      end
      local function finish()
        collect_remote_finish()
      end
      if providers.tmux_local then
        tmux_candidate_batch(opts, inspect, function(tres)
          if tres and tres.ok and type(tres.candidates) == "table" and #tres.candidates > 0 then
            for _, cand in ipairs(tres.candidates) do
              base.candidates[#base.candidates + 1] = cand
            end
          end
          finish()
        end)
        return
      end
      finish()
    end
    if opts.receiver_inspect ~= nil then
      if type(opts.receiver_inspect) == "function" then
        opts.receiver_inspect(apply_receiver)
      else
        vim.schedule(function()
          apply_receiver(opts.receiver_inspect)
        end)
      end
      return
    end
    local ok_rm, receiver_manager = pcall(require, "s2t.output.receiver_manager")
    if ok_rm and receiver_manager then
      receiver_manager.inspect({
        timeout_ms = opts.receiver_timeout_ms,
        status_timeout_ms = opts.receiver_status_timeout_ms,
      }, apply_receiver)
    else
      apply_receiver({ status = "unconfigured", sessions = {}, reason = "manager_unavailable" })
    end
  end)
end

--- Re-validate a frozen target selection immediately before delivery:
--- checks fresh cmux topology/visibility and Hub session identity/generation
--- without focusing or flashing. Returns { ok, status, reason, actions,
--- generation, session, target }.
function M.revalidate(target_snapshot, opts, cb)
  if type(opts) == "function" then
    cb = opts
    opts = {}
  end
  opts = opts or {}
  cb = cb or function() end
  if type(target_snapshot) ~= "table" then
    vim.schedule(function()
      cb({ ok = false, status = "error", reason = "invalid_target" })
    end)
    return
  end
  local source = M.source_of(target_snapshot)
  if source ~= "cmux" then
    local enabled, why = M.provider_enabled_for(target_snapshot)
    if not enabled then
      vim.schedule(function()
        cb({ ok = false, status = "error", reason = why or "provider_disabled" })
      end)
      return
    end
    local mod = tmux_provider()
    if not mod or type(mod.revalidate) ~= "function" then
      vim.schedule(function()
        cb({ ok = false, status = "error", reason = "provider_unavailable" })
      end)
      return
    end
    return mod.revalidate(target_snapshot, opts, cb)
  end
  if type(target_snapshot.surface_id) ~= "string" then
    vim.schedule(function()
      cb({ ok = false, status = "error", reason = "invalid_target" })
    end)
    return
  end
  local preview_opts = vim.tbl_extend("force", {}, opts.preview_opts or {})
  preview_opts.flash = false
  M.preview(target_snapshot, preview_opts, function(res)
    if not res or res.status ~= "ok" or res.visible ~= true then
      local status = (res and res.status) or "error"
      local reason = (res and (res.reason or res.status)) or "preview_failed"
      cb({
        ok = false,
        status = status,
        reason = reason,
        preview = res,
        target = copy(target_snapshot),
      })
      return
    end
    local fresh = res.target or target_snapshot
    if fresh.surface_id ~= target_snapshot.surface_id
      or (fresh.workspace_id ~= nil and target_snapshot.workspace_id ~= nil
        and fresh.workspace_id ~= target_snapshot.workspace_id) then
      cb({
        ok = false,
        status = "identity_changed",
        reason = "target_changed",
        preview = res,
        target = copy(fresh),
      })
      return
    end

    local function handle_inspect(inspect)
      local ok_rm, receiver_manager = pcall(require, "s2t.output.receiver_manager")
      if not ok_rm or type(receiver_manager) ~= "table"
        or type(receiver_manager.readiness_for_target) ~= "function" then
        cb({
          ok = false,
          status = "unregistered",
          reason = "manager_unavailable",
          preview = res,
          target = copy(fresh),
        })
        return
      end
      local settings = receiver_manager.settings()
      local readiness_target = copy(target_snapshot)
      readiness_target.visible = true
      local readiness = receiver_manager.readiness_for_target(inspect or {}, readiness_target, settings)
      if readiness.status ~= "connected" or readiness.receiver_ready ~= true then
        cb({
          ok = false,
          status = readiness.status or "unregistered",
          reason = readiness.reason or readiness.status or "not_connected",
          preview = res,
          target = copy(fresh),
          readiness = readiness,
        })
        return
      end
      local sess = readiness.session or {}
      local snap_agent = target_snapshot.agent or target_snapshot.kind
      local sess_agent = sess.agent
      if snap_agent ~= nil and snap_agent ~= "" and sess_agent ~= nil and sess_agent ~= ""
        and snap_agent ~= sess_agent then
        cb({
          ok = false,
          status = "identity_stale",
          reason = "agent_changed",
          preview = res,
          target = copy(fresh),
          readiness = readiness,
        })
        return
      end
      local snap_sid = target_snapshot.session_id
      if snap_sid == nil or snap_sid == "" or (sess.session_id ~= nil and snap_sid ~= sess.session_id) then
        cb({
          ok = false,
          status = "identity_stale",
          reason = "session_changed",
          preview = res,
          target = copy(fresh),
          readiness = readiness,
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
            ok = false,
            status = "identity_stale",
            reason = "generation_changed",
            preview = res,
            target = copy(fresh),
            readiness = readiness,
          })
          return
        end
        if snap_gen == nil and effective_agent ~= "claude" then
          cb({
            ok = false,
            status = "identity_stale",
            reason = "generation_missing",
            preview = res,
            target = copy(fresh),
            readiness = readiness,
          })
          return
        end
      elseif snap_gen ~= nil or effective_agent ~= "claude" then
        cb({
          ok = false,
          status = "identity_stale",
          reason = "generation_missing",
          preview = res,
          target = copy(fresh),
          readiness = readiness,
        })
        return
      end
      cb({
        ok = true,
        status = "ok",
        reason = "ok",
        target = copy(fresh),
        actions = copy(readiness.actions),
        generation = ready_gen ~= nil and ready_gen or snap_gen,
        capability_reason = readiness.capability_reason,
        readiness = readiness,
        session = copy(sess),
        preview = res,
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
end

function M.show_info(tabpage, opts)
  tabpage = tabpage or vim.api.nvim_get_current_tabpage()
  return require("s2t.ui.fzf.targets").info(tabpage, opts)
end

return M
