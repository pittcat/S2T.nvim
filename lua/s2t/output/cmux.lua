local log = require("s2t.util.log")

local M = {}

local uv = vim.uv or vim.loop

local default_timeout_ms = 5000

local function cmux_config(opts)
  if opts and opts.config then
    return opts.config
  end
  local cfg = require("s2t.config").get()
  return (cfg.output and cfg.output.cmux) or {}
end

function M.is_enabled()
  local cfg = require("s2t.config").get()
  return cfg.output ~= nil and cfg.output.cmux ~= nil and cfg.output.cmux.enabled == true
end

function M.cli(opts)
  local cfg = cmux_config(opts)
  return (opts and opts.cli) or cfg.cli or "cmux"
end

local function safe_trim(s)
  if type(s) ~= "string" then
    return ""
  end
  s = s:gsub("%s+$", "")
  if #s > 200 then
    s = s:sub(1, 200)
  end
  return s
end

local function nonempty(value)
  if type(value) == "string" and value ~= "" then
    return value
  end
  return nil
end

local function is_valid_handle(value)
  if type(value) ~= "string" or value == "" then
    return false
  end
  if value:sub(1, 1) == "-" then
    return false
  end
  return value:match("^[%w%-_%.]+$") ~= nil
end

local function short_id_from(surface_id)
  local compact = surface_id:lower()
  -- cmux 2.x resource ids are prefixed (term_<hex>, browser_<hex>, ...);
  -- the short label should use the distinct hex stem, not the shared prefix.
  local stem = compact:match("^[%a][%w]*_(.+)$")
  if stem then
    compact = stem
  end
  compact = compact:gsub("-", "")
  if #compact >= 8 then
    return compact:sub(1, 8)
  end
  return compact
end

local function has_surface_selected(surface)
  if surface.selected_in_pane ~= nil then
    return surface.selected_in_pane == true
  end
  return surface.selected == true
end

local function visibility(w, ws, surface)
  if w.visible == false then
    return false, "window_hidden"
  end
  if w.active ~= true then
    return false, "window_inactive"
  end
  local ws_selected = ws.selected
  if ws_selected == nil then
    ws_selected = ws.active
  end
  if ws_selected ~= true then
    return false, "workspace_hidden"
  end
  if not has_surface_selected(surface) then
    return false, "surface_hidden"
  end
  return true, nil
end

local function snapshot_visibility(ws, screen, pane, tab, layout)
  if ws.focused ~= true then
    return false, "workspace_hidden"
  end
  if screen.focused ~= true then
    return false, "screen_hidden"
  end
  local zoomed = type(layout) == "table" and layout.zoomed_pane_id or nil
  if nonempty(zoomed) and zoomed ~= pane.id then
    return false, "pane_hidden"
  end
  if tab.focused ~= true then
    return false, "surface_hidden"
  end
  return true, nil
end

function M.format_label(target)
  local ws = target.workspace_title
  if type(ws) ~= "string" or ws == "" then
    ws = "?"
  end
  local title = target.surface_title
  if type(title) ~= "string" or title == "" then
    title = "terminal"
  end
  local short = target.short_id or (type(target.surface_id) == "string"
    and short_id_from(target.surface_id) or "?")
  return string.format("%s · %s · %s", ws, title, short)
end

function M.hidden_reason_text(reason)
  local map = {
    window_hidden = "窗口不可见",
    window_inactive = "窗口不在前台",
    workspace_hidden = "工作区未选中",
    screen_hidden = "工作区屏幕未选中",
    pane_hidden = "窗格未显示",
    surface_hidden = "终端标签未选中",
    target_missing = "目标已消失",
    workspace_changed = "目标工作区已变化，需要重选",
    identity_changed = "目标身份已变化，需要重选",
  }
  return map[reason] or tostring(reason or "未知原因")
end

local function add_entry(state, entry)
  local surface_id = entry.surface_id
  if state.seen_surface[surface_id] then
    return nil, "duplicate_target"
  end
  state.seen_surface[surface_id] = true
  local short = short_id_from(surface_id)
  if state.seen_short[short] then
    return nil, "duplicate_short_id"
  end
  state.seen_short[short] = true
  entry.short_id = short
  entry.label = M.format_label(entry)
  entry.display = entry.label
  if not entry.visible then
    entry.display = entry.label .. " [" .. M.hidden_reason_text(entry.hidden_reason) .. "]"
  end
  table.insert(state.targets, entry)
  state.seen_order[surface_id] = #state.targets
  state.by_surface[surface_id] = entry
  return entry, nil
end

local function parse_legacy_topology(data)
  local state = {
    targets = {},
    by_surface = {},
    seen_surface = {},
    seen_short = {},
    seen_order = {},
  }

  for wi, w in ipairs(data.windows) do
    if type(w) == "table" and type(w.workspaces) == "table" then
      for wsi, ws in ipairs(w.workspaces) do
        if type(ws) == "table" and type(ws.panes) == "table" then
          for pi, pane in ipairs(ws.panes) do
            if type(pane) == "table" and type(pane.surfaces) == "table" then
              for si, surface in ipairs(pane.surfaces) do
                if type(surface) == "table" and type(surface.id) == "string" and surface.id ~= "" then
                  local visible, reason = visibility(w, ws, surface)
                  local workspace_id = type(ws.id) == "string" and ws.id
                    or ("workspace-index-" .. tostring(wsi))
                  local workspace_title = type(ws.title) == "string" and ws.title or ""
                  local surface_title = type(surface.title) == "string" and surface.title or ""
                  local entry = {
                    surface_id = surface.id,
                    workspace_id = workspace_id,
                    window_id = type(w.id) == "string" and w.id or nil,
                    pane_id = type(pane.id) == "string" and pane.id
                      or (type(surface.pane_id) == "string" and surface.pane_id or nil),
                    surface_title = surface_title,
                    workspace_title = workspace_title,
                    surface_type = type(surface.type) == "string" and surface.type or "terminal",
                    visible = visible,
                    hidden_reason = reason,
                    visible_reason = reason,
                    available = visible and surface.type ~= "browser",
                    selected = surface.selected == true,
                    selected_in_pane = surface.selected_in_pane == true,
                    focused = surface.focused == true,
                    active = surface.active == true,
                    here = surface.here == true,
                    window_index = w.index or wi,
                    workspace_index = ws.index or wsi,
                    pane_index = pane.index or pi,
                    surface_index = surface.index or si,
                    index_in_pane = surface.index_in_pane or si,
                    order = { w.index or wi, ws.index or wsi, pane.index or pi,
                      surface.index or si },
                  }
                  local _, err = add_entry(state, entry)
                  if err then
                    return nil, err
                  end
                end
              end
            end
          end
        end
      end
    end
  end

  local caller = type(data.caller) == "table" and data.caller or {}
  local active = type(data.active) == "table" and data.active or {}
  local caller_surface_id = type(caller.surface_id) == "string" and caller.surface_id ~= ""
    and caller.surface_id or nil
  if type(active.surface_id) == "string" and active.surface_id ~= "" then
    caller_surface_id = caller_surface_id or active.surface_id
  end
  local caller_workspace_id = nil
  for _, value in ipairs({ caller.workspace_id, active.workspace_id }) do
    if type(value) == "string" and value ~= "" then
      caller_workspace_id = value
      break
    end
  end
  if caller_workspace_id == nil and caller_surface_id ~= nil then
    local self_target = state.by_surface[caller_surface_id]
    local ws = self_target and self_target.workspace_id
    if type(ws) == "string" and ws ~= "" then
      caller_workspace_id = ws
    end
  end
  return {
    targets = state.targets,
    by_surface = state.by_surface,
    order = state.seen_order,
    caller_surface_id = caller_surface_id,
    caller_workspace_id = caller_workspace_id,
    raw = data,
  }, nil
end

local function layout_pane_order(screen, panes)
  local order = {}
  local seen = {}
  local function visit(node)
    if type(node) ~= "table" then
      return
    end
    if type(node.pane_id) == "string" and node.pane_id ~= "" then
      if not seen[node.pane_id] then
        seen[node.pane_id] = true
        order[#order + 1] = node.pane_id
      end
      return
    end
    visit(node.first)
    visit(node.second)
    if type(node.children) == "table" then
      for _, child in ipairs(node.children) do
        visit(child)
      end
    end
  end
  if type(screen) == "table" and type(screen.layout) == "table" then
    visit(screen.layout.root)
  end
  for _, pane in ipairs(panes or {}) do
    if type(pane) == "table" and type(pane.id) == "string" and not seen[pane.id] then
      seen[pane.id] = true
      order[#order + 1] = pane.id
    end
  end
  return order
end

local function parse_snapshot_topology(data)
  local state = {
    targets = {},
    by_surface = {},
    seen_surface = {},
    seen_short = {},
    seen_order = {},
  }
  local workspaces = type(data.workspaces) == "table" and data.workspaces or {}
  local screens = type(data.screens) == "table" and data.screens or {}
  local panes = type(data.panes) == "table" and data.panes or {}
  local tabs = type(data.tabs) == "table" and data.tabs or {}
  local terminals = type(data.terminals) == "table" and data.terminals or {}

  local workspace_by_id = {}
  for _, ws in ipairs(workspaces) do
    if type(ws) == "table" and type(ws.id) == "string" and ws.id ~= "" then
      workspace_by_id[ws.id] = ws
    end
  end

  local terminal_by_id = {}
  for _, term in ipairs(terminals) do
    if type(term) == "table" and type(term.id) == "string" and term.id ~= "" then
      terminal_by_id[term.id] = term
    end
  end

  local pane_by_id = {}
  local panes_by_screen = {}
  for _, pane in ipairs(panes) do
    if type(pane) == "table" and type(pane.id) == "string" and pane.id ~= "" then
      pane_by_id[pane.id] = pane
      local screen_id = nonempty(pane.screen_id)
      if screen_id then
        panes_by_screen[screen_id] = panes_by_screen[screen_id] or {}
        table.insert(panes_by_screen[screen_id], pane)
      end
    end
  end

  local tabs_by_pane = {}
  for pos, tab in ipairs(tabs) do
    if type(tab) == "table" and type(tab.pane_id) == "string" and tab.pane_id ~= "" then
      tabs_by_pane[tab.pane_id] = tabs_by_pane[tab.pane_id] or {}
      table.insert(tabs_by_pane[tab.pane_id], { tab = tab, pos = pos })
    end
  end
  for _, list in pairs(tabs_by_pane) do
    table.sort(list, function(a, b)
      local ai = type(a.tab.index) == "number" and a.tab.index or a.pos
      local bi = type(b.tab.index) == "number" and b.tab.index or b.pos
      if ai == bi then
        return a.pos < b.pos
      end
      return ai < bi
    end)
  end

  local screens_by_workspace = {}
  for _, screen in ipairs(screens) do
    if type(screen) == "table" and type(screen.workspace_id) == "string"
      and screen.workspace_id ~= "" then
      screens_by_workspace[screen.workspace_id] = screens_by_workspace[screen.workspace_id] or {}
      table.insert(screens_by_workspace[screen.workspace_id], screen)
    end
  end

  for wsi, ws in ipairs(workspaces) do
    if type(ws) == "table" and type(ws.id) == "string" and ws.id ~= "" then
      local workspace_legacy = nil
      if type(ws.extra) == "table" then
        workspace_legacy = nonempty(ws.extra.key)
      end
      local ws_screens = screens_by_workspace[ws.id] or {}
      for sci, screen in ipairs(ws_screens) do
        if type(screen) == "table" then
          local pane_ids = layout_pane_order(screen, panes_by_screen[screen.id])
          for pi, pane_id in ipairs(pane_ids) do
            local pane = pane_by_id[pane_id] or { id = pane_id }
            for si, item in ipairs(tabs_by_pane[pane_id] or {}) do
              local tab = item.tab
              local content_kind = nonempty(tab.content_kind) or "terminal"
              local surface_type = content_kind == "terminal" and "terminal" or "browser"
              local content_id = nonempty(tab.content_id)
              local term = content_id and terminal_by_id[content_id] or nil
              local surface_id
              if surface_type == "terminal" then
                surface_id = nonempty(term and term.id)
                  or content_id
                  or nonempty(tab.id)
              else
                surface_id = content_id or nonempty(tab.id)
              end
              if surface_id then
                local surface_title = nonempty(tab.name) or ""
                if surface_title == "" and term then
                  surface_title = nonempty(term.title) or ""
                end
                local visible, reason = snapshot_visibility(ws, screen, pane, tab,
                  screen.layout)
                local workspace_index = type(ws.index) == "number" and ws.index or wsi
                local window_index = type(screen.index) == "number" and screen.index or sci
                local surface_index = type(tab.index) == "number" and tab.index or si
                local entry = {
                  surface_id = surface_id,
                  workspace_id = ws.id,
                  legacy_workspace_id = workspace_legacy,
                  pane_id = pane_id,
                  surface_title = surface_title,
                  workspace_title = nonempty(ws.name) or "",
                  surface_type = surface_type,
                  visible = visible,
                  hidden_reason = reason,
                  visible_reason = reason,
                  available = visible and surface_type ~= "browser",
                  selected = tab.focused == true,
                  selected_in_pane = tab.focused == true,
                  focused = tab.focused == true and pane.focused == true,
                  active = ws.focused == true and screen.focused == true,
                  here = false,
                  window_index = window_index,
                  workspace_index = workspace_index,
                  pane_index = pi,
                  surface_index = surface_index,
                  index_in_pane = surface_index,
                  order = { window_index, workspace_index, pi, surface_index },
                }
                local _, err = add_entry(state, entry)
                if err then
                  return nil, err
                end
              end
            end
          end
        end
      end
    end
  end

  local function resolve_workspace(value)
    local raw = nonempty(value)
    if not raw then
      return nil
    end
    if workspace_by_id[raw] then
      return raw
    end
    local needle = raw:lower()
    for _, ws in ipairs(workspaces) do
      if type(ws) == "table" and type(ws.id) == "string" and type(ws.extra) == "table"
        and type(ws.extra.key) == "string" and ws.extra.key:lower() == needle then
        return ws.id
      end
    end
    return nil
  end

  local caller = type(data.caller) == "table" and data.caller or {}
  local active = type(data.active) == "table" and data.active or {}
  local caller_surface_id = nonempty(caller.terminal_id)
    or nonempty(caller.surface_id)
    or nonempty(caller.terminal)
    or nonempty(active.terminal_id)
    or nonempty(active.surface_id)
    or nonempty(data.caller_surface_id)
  local caller_workspace_id = resolve_workspace(caller.workspace)
    or resolve_workspace(caller.workspace_id)
    or resolve_workspace(caller.workspace_legacy)
    or resolve_workspace(active.workspace)
    or resolve_workspace(active.workspace_id)
    or resolve_workspace(data.caller_workspace_id)
  if caller_workspace_id == nil and caller_surface_id ~= nil then
    local self_target = state.by_surface[caller_surface_id]
    local ws = self_target and self_target.workspace_id
    if type(ws) == "string" and ws ~= "" then
      caller_workspace_id = ws
    end
  end
  return {
    targets = state.targets,
    by_surface = state.by_surface,
    order = state.seen_order,
    caller_surface_id = caller_surface_id,
    caller_workspace_id = caller_workspace_id,
    raw = data,
  }, nil
end

--- Parse a legacy `cmux --json --id-format uuids tree --all` structure or a
--- cmux 2.x `session snapshot` structure (table or JSON string).
---@param input string|table
---@return table|nil parsed
---@return string|nil err
function M.parse_topology(input)
  local data = input
  if type(input) == "string" then
    local ok, decoded = pcall(vim.json.decode, input)
    if not ok or type(decoded) ~= "table" then
      return nil, "invalid_json"
    end
    data = decoded
  end
  if type(data) ~= "table" then
    return nil, "invalid_topology"
  end
  if type(data.windows) == "table" then
    return parse_legacy_topology(data)
  end
  if type(data.workspaces) == "table"
    and (type(data.tabs) == "table" or type(data.terminals) == "table" or type(data.screens) == "table") then
    return parse_snapshot_topology(data)
  end
  return nil, "invalid_topology"
end

--- Return selectable terminal targets excluding self and browsers.
---@param parsed table
---@param opts table|nil
---@return table[]
function M.list_candidates(parsed, opts)
  opts = opts or {}
  local self_surface = opts.self_surface_id
    or parsed.caller_surface_id
    or nonempty(vim.env.CMUX_TUI_TERMINAL_ID)
    or nonempty(vim.env.CMUX_SURFACE_ID)
  local exclude = opts.exclude_surface_ids or {}
  local out = {}
  for _, target in ipairs(parsed.targets or {}) do
    if target.surface_type ~= "browser"
      and target.surface_id ~= self_surface
      and not exclude[target.surface_id] then
      local copy = vim.deepcopy(target)
      copy.available = target.surface_type == "terminal" and target.visible
      table.insert(out, copy)
    end
  end
  return out
end

--- Resolve a binding against fresh topology without implicitly rebinding.
---@param parsed table
---@param binding table
---@return table
function M.resolve_binding(parsed, binding)
  if type(binding) ~= "table" or type(binding.surface_id) ~= "string" then
    return {
      status = "missing",
      reason = "target_missing",
      visible = false,
      label = "未绑定目标",
    }
  end
  local target = parsed.by_surface and parsed.by_surface[binding.surface_id] or nil
  if not target then
    return {
      status = "missing",
      reason = "target_missing",
      visible = false,
      label = binding.label or M.format_label(binding),
    }
  end
  if binding.workspace_id and binding.workspace_id ~= ""
    and target.workspace_id ~= binding.workspace_id then
    return {
      status = "identity_changed",
      reason = "workspace_changed",
      visible = false,
      target = target,
      label = M.format_label(target),
    }
  end
  if target.surface_type ~= "terminal" then
    return {
      status = "identity_changed",
      reason = "identity_changed",
      visible = false,
      target = target,
      label = M.format_label(target),
    }
  end
  local status = target.visible and "ok" or "hidden"
  return {
    status = status,
    reason = target.visible and nil or target.hidden_reason,
    visible = target.visible,
    target = target,
    label = target.label,
  }
end

local function run_cli(args, timeout_ms, cb)
  local ok_spawn, proc = pcall(vim.system, args, { text = true, timeout = timeout_ms }, function(obj)
    vim.schedule(function()
      cb(obj)
    end)
  end)
  if not ok_spawn or not proc then
    vim.schedule(function()
      cb({ spawn_failed = true })
    end)
    return nil
  end
  return proc
end

local function is_usage_invalid(obj)
  local text = tostring(obj and obj.stderr or "") .. "\n" .. tostring(obj and obj.stdout or "")
  return text:find("usage.invalid", 1, true) ~= nil
    or text:find("unknown resource scope", 1, true) ~= nil
end

local function topology_failure(obj)
  local err = "socket_refused"
  if obj.signal and obj.signal ~= 0 then
    err = "timeout"
  elseif obj.code == 127 then
    err = "cli_missing"
  end
  log.debug("Cmux", "topology failed", { error = err, code = obj.code })
  return {
    ok = false,
    error = err,
    code = obj.code,
    signal = obj.signal,
    stderr = safe_trim(obj.stderr),
  }
end

--- Asynchronously read structured cmux topology.
--- Supports both the classic `tree --all` CLI and the cmux 2.x snapshot CLI.
---@param opts table|nil
---@param cb fun(result: table)
function M.fetch_topology(opts, cb)
  opts = opts or {}
  if type(opts) == "function" then
    cb = opts
    opts = {}
  end
  cb = cb or function() end

  local cfg = cmux_config(opts)
  if not opts.force and cfg.enabled ~= true then
    vim.schedule(function()
      cb({ ok = false, error = "disabled", parsed = nil })
    end)
    return nil
  end

  local cli = M.cli(opts)
  local timeout_ms = opts.timeout_ms or cfg.dispatch_timeout_ms or default_timeout_ms

  local function finish_parsed(parsed)
    if not parsed then
      log.debug("Cmux", "topology invalid", { error = "invalid_topology" })
      cb({ ok = false, error = "invalid_topology" })
      return
    end
    cb({ ok = true, parsed = parsed, topology = parsed })
  end

  local function fetch_snapshot()
    local args = { cli, "--json", "session", "current", "snapshot" }
    return run_cli(args, timeout_ms, function(obj)
      if obj.spawn_failed then
        cb({ ok = false, error = "spawn_failed" })
        return
      end
      if obj.code ~= 0 then
        cb(topology_failure(obj))
        return
      end
      local ok_dec, data = pcall(vim.json.decode, obj.stdout or "")
      if not ok_dec or type(data) ~= "table" then
        log.debug("Cmux", "topology invalid", { error = "invalid_json" })
        cb({ ok = false, error = "invalid_json" })
        return
      end
      local function finish_with_identify(identify)
        local caller = type(identify) == "table" and type(identify.caller) == "table"
          and identify.caller or nil
        if type(caller) ~= "table" then
          caller = type(data.caller) == "table" and vim.deepcopy(data.caller) or {}
        else
          caller = vim.deepcopy(caller)
        end
        if nonempty(caller.terminal_id) == nil and nonempty(caller.surface_id) == nil then
          local terminal_id = nonempty(vim.env.CMUX_TUI_TERMINAL_ID)
          if terminal_id then
            caller.terminal_id = terminal_id
          end
        end
        if nonempty(caller.workspace) == nil and nonempty(caller.workspace_id) == nil
          and nonempty(caller.workspace_legacy) == nil then
          local workspace_legacy = nonempty(vim.env.CMUX_WORKSPACE_ID)
          if workspace_legacy then
            caller.workspace_legacy = workspace_legacy
          end
        end
        if next(caller) ~= nil then
          data.caller = caller
        end
        local parsed, perr = M.parse_topology(data)
        if not parsed then
          log.debug("Cmux", "topology invalid", { error = perr })
          cb({ ok = false, error = perr or "invalid_topology" })
          return
        end
        finish_parsed(parsed)
      end
      local identify_args = { cli, "--json", "identify" }
      return run_cli(identify_args, timeout_ms, function(idobj)
        local identify = nil
        if idobj and not idobj.spawn_failed and idobj.code == 0 then
          local ok_id, decoded = pcall(vim.json.decode, idobj.stdout or "")
          if ok_id and type(decoded) == "table" then
            identify = decoded
          end
        end
        finish_with_identify(identify)
      end)
    end)
  end

  if opts.args then
    local cmd = { cli }
    for _, arg in ipairs(opts.args) do
      table.insert(cmd, arg)
    end
    return run_cli(cmd, timeout_ms, function(obj)
      if obj.spawn_failed then
        cb({ ok = false, error = "spawn_failed" })
        return
      end
      if obj.code ~= 0 then
        cb(topology_failure(obj))
        return
      end
      local parsed, perr = M.parse_topology(obj.stdout or "")
      if not parsed then
        log.debug("Cmux", "topology invalid", { error = perr })
        cb({ ok = false, error = perr or "invalid_topology" })
        return
      end
      cb({ ok = true, parsed = parsed, topology = parsed })
    end)
  end

  local legacy_args = { cli, "--json", "--id-format", "uuids", "tree", "--all" }
  return run_cli(legacy_args, timeout_ms, function(obj)
    if obj.spawn_failed then
      cb({ ok = false, error = "spawn_failed" })
      return
    end
    if obj.code == 0 then
      local parsed, perr = M.parse_topology(obj.stdout or "")
      if not parsed then
        log.debug("Cmux", "topology invalid", { error = perr })
        cb({ ok = false, error = perr or "invalid_topology" })
        return
      end
      cb({ ok = true, parsed = parsed, topology = parsed })
      return
    end
    if is_usage_invalid(obj) then
      -- cmux 2.x no longer exposes the legacy `tree` scope; use its snapshot.
      fetch_snapshot()
      return
    end
    cb(topology_failure(obj))
  end)
end

--- Asynchronously trigger the unread flash on a specific surface.
---@param workspace_id string
---@param surface_id string
---@param opts table|nil
---@param cb fun(result: table)|nil
function M.flash(workspace_id, surface_id, opts, cb)
  if type(opts) == "function" then
    cb = opts
    opts = {}
  end
  opts = opts or {}
  cb = cb or function() end

  local cfg = cmux_config(opts)
  if not opts.force and cfg.enabled ~= true then
    vim.schedule(function()
      cb({ ok = false, error = "disabled" })
    end)
    return nil
  end
  if not is_valid_handle(workspace_id) or not is_valid_handle(surface_id) then
    vim.schedule(function()
      cb({ ok = false, error = "invalid_target" })
    end)
    return nil
  end

  local cli = M.cli(opts)
  local timeout_ms = opts.timeout_ms or cfg.dispatch_timeout_ms or default_timeout_ms

  local function flash_failed(obj, err)
    if obj and obj.signal and obj.signal ~= 0 then
      err = "flash_timeout"
    elseif obj and obj.code == 127 then
      err = "cli_missing"
    end
    err = err or "flash_failed"
    log.debug("Cmux", "flash failed", { error = err, code = obj and obj.code or nil })
    cb({
      ok = false,
      flashed = false,
      error = err,
      code = obj and obj.code or nil,
      stderr = safe_trim(obj and obj.stderr or ""),
    })
  end

  local function flash_snapshot()
    local pane_id = nonempty(opts.pane_id)
    if not pane_id or not is_valid_handle(pane_id) then
      flash_failed(nil, "flash_failed")
      return nil
    end
    local args = { cli, "--json", "action", "run", "triggerFlash", "--target", pane_id }
    return run_cli(args, timeout_ms, function(obj)
      if obj.spawn_failed then
        cb({ ok = false, flashed = false, error = "spawn_failed" })
        return
      end
      if obj.code == 0 then
        local ok_dec, decoded = pcall(vim.json.decode, obj.stdout or "")
        if ok_dec and type(decoded) == "table" and decoded.ran == false then
          flash_failed(obj, "flash_failed")
          return
        end
        cb({ ok = true, flashed = true })
        return
      end
      flash_failed(obj, "flash_failed")
    end)
  end

  local cmd = {
    cli,
    "trigger-flash",
    "--workspace",
    workspace_id,
    "--surface",
    surface_id,
  }
  return run_cli(cmd, timeout_ms, function(obj)
    if obj.spawn_failed then
      cb({ ok = false, flashed = false, error = "spawn_failed" })
      return
    end
    if obj.code == 0 then
      cb({ ok = true, flashed = true })
      return
    end
    if is_usage_invalid(obj) then
      flash_snapshot()
      return
    end
    flash_failed(obj, "flash_failed")
  end)
end

return M
