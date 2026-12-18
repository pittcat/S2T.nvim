local log = require("s2t.util.log")
local uuid = require("s2t.util.uuid")

local M = {}

local bindings = {} -- tabpage -> binding
local pending_auth = {} -- tabpage -> { [auth_id] = true }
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

local function normalize_binding_fields(candidate)
  local target = {
    surface_id = candidate.surface_id,
    workspace_id = candidate.workspace_id,
    session_id = candidate.session_id,
    agent = candidate.agent or candidate.kind,
    workspace_title = candidate.workspace_title,
    surface_title = candidate.surface_title,
    short_id = candidate.short_id,
    label = candidate.label,
    version = candidate.version,
    window_id = candidate.window_id,
    pane_id = candidate.pane_id,
  }
  if not target.short_id and type(target.surface_id) == "string" then
    local compact = target.surface_id:gsub("-", ""):lower()
    target.short_id = compact:sub(1, 8)
  end
  if not target.label then
    target.label = cmux().format_label(target)
  end
  return target
end

--- Bind a target to a tabpage. Returns a copy of the stored binding.
function M.bind(tabpage, candidate)
  tabpage = tabpage or vim.api.nvim_get_current_tabpage()
  if type(candidate) ~= "table"
    or type(candidate.surface_id) ~= "string" or candidate.surface_id == ""
    or type(candidate.workspace_id) ~= "string" or candidate.workspace_id == "" then
    return nil, "invalid_target"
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
--- remote authorization token. Does not call cmux when disabled or unbound.
function M.snapshot(tabpage)
  tabpage = tabpage or vim.api.nvim_get_current_tabpage()
  if not cmux().is_enabled() then
    return nil
  end
  local binding = bindings[tabpage]
  if not binding then
    return nil
  end
  local snap = copy(binding)
  local auth_id = uuid.v4()
  pending_auth[tabpage] = pending_auth[tabpage] or {}
  pending_auth[tabpage][auth_id] = true
  snap.auth_id = auth_id
  snap.version = binding.version
  return snap
end

function M.is_authorized(tabpage, auth_id)
  if tabpage == nil or auth_id == nil then
    return false
  end
  local tokens = pending_auth[tabpage]
  return tokens ~= nil and tokens[auth_id] == true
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

local function resolve_binding_parsed(tabpage, binding, parsed, emit_update)
  local resolved = cmux().resolve_binding(parsed, binding)
  local res_status = resolved.status
  if res_status == "ok" or res_status == "hidden" then
    local target = resolved.target
    if target then
      binding.workspace_title = target.workspace_title or binding.workspace_title
      binding.surface_title = target.surface_title or binding.surface_title
      binding.short_id = target.short_id or binding.short_id
      binding.label = target.label or binding.label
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
  return load_topology(opts, function(res)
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
    if not res.ok or not res.parsed then
      local reason = res.error or "invalid_topology"
      current.preview_status = "error"
      current.preview_reason = reason
      log.debug("Target", "refresh error", { reason = reason, tabpage = tabpage })
      cb(normalized_info(current, "error", false, reason, current.label, nil))
      return
    end
    local info = resolve_binding_parsed(tabpage, current, res.parsed, true)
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

--- List candidate Claude Code / Codex terminals, including hidden targets
--- marked with a reason; browser surfaces and the caller's own terminal are
--- excluded.
function M.list_candidates(opts, cb)
  if type(opts) == "function" then
    cb = opts
    opts = {}
  end
  opts = opts or {}
  cb = cb or function() end
  if not opts.force and not cmux().is_enabled() then
    vim.schedule(function()
      cb({ ok = false, error = "disabled", candidates = {} })
    end)
    return nil
  end
  return load_topology(opts, function(res)
    if not res.ok or not res.parsed then
      cb({ ok = false, error = res.error or "invalid_topology", candidates = {} })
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
        for _, candidate in ipairs(candidates) do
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
        end
        base.receiver_status = inspect and inspect.status or nil
        base.receiver_status_text = inspect and receiver_manager.status_text(inspect.status) or nil
        base.receiver_reason = inspect and inspect.reason or nil
        base.receiver_next_step = inspect and inspect.next_step or nil
      end
      cb(base)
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

function M.show_info(tabpage, opts)
  tabpage = tabpage or vim.api.nvim_get_current_tabpage()
  return require("s2t.ui.fzf.targets").info(tabpage, opts)
end

return M
