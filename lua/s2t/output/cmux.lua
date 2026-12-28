local log = require("s2t.util.log")

local M = {}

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
    not_foreground = "目标终端当前不在前台",
    identity_unobservable = "目标身份暂时无法核实",
    hub_unavailable = "远端接收 Hub 离线或未运行",
    session_not_registered = "目标未在远端 Hub 注册",
    session_not_live = "目标会话已不活跃",
    generation_changed = "目标注册代次已变化，需要重选",
    generation_missing = "目标缺少注册代次，需要重选",
    session_replaced = "原位置已被新会话替换，需要重选",
    location_replaced = "终端位置已被新实例替换，需要重选",
    location_mismatch = "目标位置标识不匹配，需要重选",
    hub_ssh_tty_unsupported = "远端 Hub 不支持普通 SSH 终端目标（需升级）",
    hub_tmux_unsupported = "远端 Hub 不支持 tmux 目标（需升级）",
    helper_status_unsupported = "远端 helper 不支持只读状态查询（需升级）",
    ssh_login_unavailable = "未核验到 SSH 登录会话",
    host_timeout = "远端主机响应超时",
  }
  return map[reason] or tostring(reason or "未知原因")
end

local function decode_json(value)
  if value == nil then
    return nil, nil
  end
  if type(value) == "table" then
    return value, nil
  end
  if type(value) == "string" then
    if value == "" then
      return nil, nil
    end
    local ok, decoded = pcall(vim.json.decode, value)
    if not ok or type(decoded) ~= "table" then
      return nil, "invalid_json"
    end
    return decoded, nil
  end
  return nil, "invalid_topology"
end

local function normalize_inputs(input, opts)
  local data, derr = decode_json(input)
  if not data then
    return nil, nil, derr or "invalid_topology"
  end
  opts = type(opts) == "table" and opts or {}
  local inputs = {
    identify = opts.identify,
    windows = opts.windows,
    workspaces = opts.workspaces,
  }
  local snapshot = data
  if data.snapshot ~= nil then
    if inputs.identify == nil then
      inputs.identify = data.identify
    end
    if inputs.windows == nil then
      inputs.windows = data.windows
    end
    if inputs.workspaces == nil then
      inputs.workspaces = data.workspaces
    end
    snapshot = data.snapshot
  end
  local snapshot_data, snapshot_err = decode_json(snapshot)
  if type(snapshot_data) ~= "table" then
    return nil, nil, snapshot_err or "invalid_topology"
  end
  local function optional(value)
    if value == nil or value == "" then
      return nil
    end
    local decoded = decode_json(value)
    if type(decoded) == "table" then
      return decoded
    end
    return nil
  end
  inputs.identify = optional(inputs.identify)
  inputs.windows = optional(inputs.windows)
  inputs.workspaces = optional(inputs.workspaces)
  return snapshot_data, inputs, nil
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

-- Collect layout panes in visual order and the active tab of each pane.
-- cmux 2.x layouts include split nodes (first/second/children), viewport
-- containers (columns/rows with nested roots) and dock wrappers.
local function collect_layout(node, order, active_tabs, seen, depth)
  if type(node) ~= "table" or depth > 64 then
    return
  end
  local pane_id = nonempty(node.pane_id)
  if pane_id then
    if not seen[pane_id] then
      seen[pane_id] = true
      order[#order + 1] = pane_id
    end
    if active_tabs[pane_id] == nil then
      local active = nonempty(node.active_tab_id)
      if active then
        active_tabs[pane_id] = active
      end
    end
    return
  end
  collect_layout(node.first, order, active_tabs, seen, depth + 1)
  collect_layout(node.second, order, active_tabs, seen, depth + 1)
  if type(node.children) == "table" then
    for _, child in ipairs(node.children) do
      collect_layout(child, order, active_tabs, seen, depth + 1)
    end
  end
  for _, key in ipairs({ "columns", "rows", "items" }) do
    local list = node[key]
    if type(list) == "table" then
      for _, child in ipairs(list) do
        if type(child) == "table" and child.root ~= nil then
          collect_layout(child.root, order, active_tabs, seen, depth + 1)
        else
          collect_layout(child, order, active_tabs, seen, depth + 1)
        end
      end
    end
  end
  if node.root ~= nil then
    collect_layout(node.root, order, active_tabs, seen, depth + 1)
  end
end

local function normalize_windows(inputs, resolve_workspace)
  local raw_windows = inputs.windows
  if type(raw_windows) ~= "table" then
    return nil
  end
  local list = raw_windows
  if #list == 0 and type(raw_windows.windows) == "table" then
    list = raw_windows.windows
  end
  local windows = {}
  for index, w in ipairs(list) do
    if type(w) == "table" then
      local ws_set, ws_list = {}, {}
      local raw_ws = type(w.workspaces) == "table" and w.workspaces or {}
      for _, item in ipairs(raw_ws) do
        local id = resolve_workspace(item)
          or (type(item) == "string" and item ~= "" and item or nil)
        if id and not ws_set[id] then
          ws_set[id] = true
          ws_list[#ws_list + 1] = id
        end
      end
      local current = resolve_workspace(w.workspace)
        or (type(w.workspace) == "string" and w.workspace ~= "" and w.workspace or nil)
      if current and not ws_set[current] then
        ws_set[current] = true
        ws_list[#ws_list + 1] = current
      end
      windows[#windows + 1] = {
        id = nonempty(w.id),
        workspace_id = current,
        focused_pane_id = nonempty(w.focused_pane),
        visible = w.visible ~= false,
        key_window = w.key_window == true,
        workspace_set = ws_set,
        workspaces = ws_list,
        index = index,
      }
    end
  end
  if #windows == 0 then
    return nil
  end
  return windows
end

local function find_focused_window_workspace(workspace_list, resolve_workspace)
  if type(workspace_list) ~= "table" then
    return nil, false
  end
  local list = workspace_list
  if #list == 0 and type(workspace_list.workspaces) == "table" then
    list = workspace_list.workspaces
  end
  local present = type(workspace_list) == "table"
  for _, item in ipairs(list) do
    if type(item) == "table" then
      present = true
      if item.focused == true then
        local id = resolve_workspace(item.id)
          or (type(item.id) == "string" and item.id ~= "" and item.id or nil)
        if id then
          return id, true
        end
      end
    end
  end
  return nil, present
end

local function build_focus(snapshot, inputs, resolve_workspace,
  panes, screens, screens_by_workspace, pane_screen_id)
  local windows = normalize_windows(inputs, resolve_workspace)
  local focus = {
    source = "snapshot",
    workspace_id = nil,
    screen_id = nil,
    pane_id = nil,
    key_window = nil,
    windows = windows,
  }

  local function pick_window(pred)
    for _, w in ipairs(windows or {}) do
      if pred(w) then
        return w
      end
    end
    return nil
  end

  if windows then
    focus.source = "window_list"
    local key_window = pick_window(function(w) return w.key_window and w.visible end)
      or pick_window(function(w) return w.visible end)
      or pick_window(function(w) return w.key_window end)
      or windows[1]
    focus.key_window = key_window
    focus.workspace_id = key_window and key_window.workspace_id or nil
    focus.pane_id = key_window and key_window.focused_pane_id or nil
    if focus.pane_id then
      focus.screen_id = pane_screen_id[focus.pane_id]
    end
    if not focus.screen_id and focus.workspace_id then
      local list = screens_by_workspace[focus.workspace_id] or {}
      if #list == 1 then
        focus.screen_id = list[1].id
      end
    end
    return focus
  end

  local ws_focused, ws_present = find_focused_window_workspace(inputs.workspaces, resolve_workspace)
  if ws_present then
    focus.source = "workspace_list"
    focus.workspace_id = ws_focused
    if focus.workspace_id then
      local list = screens_by_workspace[focus.workspace_id] or {}
      local selected = nil
      for _, screen in ipairs(list) do
        if screen.focused == true then
          selected = screen.id
          break
        end
      end
      if not selected and #list == 1 then
        selected = list[1].id
      end
      focus.screen_id = selected
    end
    return focus
  end

  for _, ws in ipairs(snapshot.workspaces or {}) do
    if type(ws) == "table" and ws.focused == true and nonempty(ws.id) then
      focus.workspace_id = ws.id
      break
    end
  end
  for _, screen in ipairs(screens) do
    if type(screen) == "table" and screen.focused == true and nonempty(screen.id) then
      focus.screen_id = screen.id
      break
    end
  end
  for _, pane in ipairs(panes) do
    if type(pane) == "table" and pane.focused == true and nonempty(pane.id) then
      focus.pane_id = pane.id
      break
    end
  end
  return focus
end

local function window_for_workspace(windows, ws_id)
  for _, w in ipairs(windows or {}) do
    if w.workspace_id == ws_id or w.workspace_set[ws_id] then
      return w
    end
  end
  return nil
end

local function snapshot_visibility(ws, screen, pane, layout, focus, is_selected)
  if focus.source == "window_list" then
    local owning = window_for_workspace(focus.windows, ws.id)
    if owning then
      if owning.visible == false then
        return false, "window_hidden"
      end
      if owning ~= focus.key_window then
        return false, "window_inactive"
      end
    end
    if focus.workspace_id == nil or ws.id ~= focus.workspace_id then
      return false, "workspace_hidden"
    end
    if focus.screen_id ~= nil and screen.id ~= focus.screen_id then
      return false, "screen_hidden"
    end
  elseif focus.source == "workspace_list" then
    if focus.workspace_id == nil or ws.id ~= focus.workspace_id then
      return false, "workspace_hidden"
    end
    if focus.screen_id ~= nil and screen.id ~= focus.screen_id then
      return false, "screen_hidden"
    end
  else
    if ws.focused ~= true then
      return false, "workspace_hidden"
    end
    if screen.focused ~= true then
      return false, "screen_hidden"
    end
  end
  local zoomed = type(layout) == "table" and nonempty(layout.zoomed_pane_id) or nil
  if zoomed and zoomed ~= pane.id then
    return false, "pane_hidden"
  end
  if not is_selected then
    return false, "surface_hidden"
  end
  return true, nil
end

--- Parse a cmux 2.x `session current snapshot` structure (table or JSON
--- string) together with identify/window-list/workspace-list evidence.
--- A wrapper `{ snapshot, identify, windows, workspaces }` is also accepted so
--- callers (and fixtures) can supply the complete 2.x evidence in one value.
---@param input string|table
---@param opts table|nil
---@return table|nil parsed
---@return string|nil err
function M.parse_topology(input, opts)
  local snapshot, inputs, err = normalize_inputs(input, opts)
  if not snapshot then
    return nil, err
  end
  if type(snapshot.workspaces) ~= "table" then
    return nil, "invalid_topology"
  end
  if type(snapshot.tabs) ~= "table" and type(snapshot.terminals) ~= "table"
    and type(snapshot.screens) ~= "table" then
    return nil, "invalid_topology"
  end

  local workspaces = snapshot.workspaces
  local screens = type(snapshot.screens) == "table" and snapshot.screens or {}
  local panes = type(snapshot.panes) == "table" and snapshot.panes or {}
  local tabs = type(snapshot.tabs) == "table" and snapshot.tabs or {}
  local terminals = type(snapshot.terminals) == "table" and snapshot.terminals or {}

  local workspace_by_id, workspace_by_key = {}, {}
  for _, ws in ipairs(workspaces) do
    if type(ws) == "table" and nonempty(ws.id) then
      workspace_by_id[ws.id] = ws
      if type(ws.extra) == "table" and nonempty(ws.extra.key) then
        workspace_by_key[ws.extra.key:lower()] = ws.id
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
    return workspace_by_key[raw:lower()]
  end

  local terminal_by_id = {}
  for _, term in ipairs(terminals) do
    if type(term) == "table" and nonempty(term.id) then
      terminal_by_id[term.id] = term
    end
  end

  local pane_by_id, panes_by_screen, pane_screen_id = {}, {}, {}
  for _, pane in ipairs(panes) do
    if type(pane) == "table" and nonempty(pane.id) then
      pane_by_id[pane.id] = pane
      local screen_id = nonempty(pane.screen_id)
      if screen_id then
        pane_screen_id[pane.id] = screen_id
        panes_by_screen[screen_id] = panes_by_screen[screen_id] or {}
        panes_by_screen[screen_id][#panes_by_screen[screen_id] + 1] = pane
      end
    end
  end

  local tabs_by_pane = {}
  for pos, tab in ipairs(tabs) do
    if type(tab) == "table" and nonempty(tab.pane_id) then
      tabs_by_pane[tab.pane_id] = tabs_by_pane[tab.pane_id] or {}
      tabs_by_pane[tab.pane_id][#tabs_by_pane[tab.pane_id] + 1] = { tab = tab, pos = pos }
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
  for pos, screen in ipairs(screens) do
    if type(screen) == "table" and nonempty(screen.id) then
      local workspace_id = resolve_workspace(screen.workspace_id)
        or (type(screen.workspace_id) == "string" and screen.workspace_id ~= ""
          and screen.workspace_id or nil)
      if workspace_id then
        screens_by_workspace[workspace_id] = screens_by_workspace[workspace_id] or {}
        screens_by_workspace[workspace_id][#screens_by_workspace[workspace_id] + 1] = {
          screen = screen,
          pos = pos,
        }
      end
    end
  end
  for _, list in pairs(screens_by_workspace) do
    table.sort(list, function(a, b)
      local ai = type(a.screen.index) == "number" and a.screen.index or a.pos
      local bi = type(b.screen.index) == "number" and b.screen.index or b.pos
      if ai == bi then
        return a.pos < b.pos
      end
      return ai < bi
    end)
  end

  local layout_info = {}
  for _, screen in ipairs(screens) do
    if type(screen) == "table" and nonempty(screen.id) then
      local layout = type(screen.layout) == "table" and screen.layout or {}
      local order, active_tabs, seen = {}, {}, {}
      collect_layout(layout.root, order, active_tabs, seen, 0)
      for _, pane in ipairs(panes_by_screen[screen.id] or {}) do
        if nonempty(pane.id) and not seen[pane.id] then
          seen[pane.id] = true
          order[#order + 1] = pane.id
        end
      end
      layout_info[screen.id] = {
        order = order,
        active_tabs = active_tabs,
        zoomed_pane_id = nonempty(layout.zoomed_pane_id),
      }
    end
  end

  local focus = build_focus(snapshot, inputs, resolve_workspace,
    panes, screens, screens_by_workspace, pane_screen_id)

  local state = {
    targets = {},
    by_surface = {},
    seen_surface = {},
    seen_short = {},
    seen_order = {},
  }

  for wsi, ws in ipairs(workspaces) do
    if type(ws) == "table" and nonempty(ws.id) then
      local workspace_legacy = nil
      if type(ws.extra) == "table" then
        workspace_legacy = nonempty(ws.extra.key)
      end
      local owning_window = window_for_workspace(focus.windows, ws.id)
      local screen_entries = screens_by_workspace[ws.id] or {}
      for sci, item in ipairs(screen_entries) do
        local screen = item.screen
        local info = layout_info[screen.id] or { order = {}, active_tabs = {}, zoomed_pane_id = nil }
        for pi, pane_id in ipairs(info.order) do
          local pane = pane_by_id[pane_id] or { id = pane_id, screen_id = screen.id }
          local pane_tabs = tabs_by_pane[pane_id] or {}
          for si, tab_item in ipairs(pane_tabs) do
            local tab = tab_item.tab
            local content_kind = nonempty(tab.content_kind) or "terminal"
            local surface_type = content_kind == "terminal" and "terminal" or "browser"
            local content_id = nonempty(tab.content_id)
            local term = content_id and terminal_by_id[content_id] or nil
            local surface_id
            if surface_type == "terminal" then
              surface_id = nonempty(term and term.id) or content_id or nonempty(tab.id)
            else
              surface_id = content_id or nonempty(tab.id)
            end
            if surface_id then
              local surface_title = nonempty(tab.name) or ""
              if surface_title == "" and term then
                surface_title = nonempty(term.title) or ""
              end
              local active_tab_id = info.active_tabs[pane_id]
              local is_selected
              if active_tab_id ~= nil then
                is_selected = active_tab_id == tab.id
              else
                is_selected = tab.focused == true
              end
              local visible, reason = snapshot_visibility(ws, screen, pane,
                screen.layout, focus, is_selected)
              local workspace_index = type(ws.index) == "number" and ws.index or wsi
              local window_index = type(screen.index) == "number" and screen.index or sci
              local surface_index = type(tab.index) == "number" and tab.index or si
              local entry = {
                surface_id = surface_id,
                tab_id = nonempty(tab.id),
                workspace_id = ws.id,
                legacy_workspace_id = workspace_legacy,
                window_id = owning_window and owning_window.id or nil,
                pane_id = pane_id,
                surface_title = surface_title,
                workspace_title = nonempty(ws.name) or "",
                surface_type = surface_type,
                cwd = term and nonempty(term.cwd) or nil,
                visible = visible,
                hidden_reason = reason,
                visible_reason = reason,
                available = visible and surface_type ~= "browser",
                selected = is_selected,
                selected_in_pane = is_selected,
                focused = is_selected and focus.pane_id == pane_id,
                active = ws.focused == true,
                here = false,
                window_index = window_index,
                workspace_index = workspace_index,
                pane_index = pi,
                surface_index = surface_index,
                index_in_pane = surface_index,
                order = { window_index, workspace_index, pi, surface_index },
              }
              local _, add_err = add_entry(state, entry)
              if add_err then
                return nil, add_err
              end
            end
          end
        end
      end
    end
  end

  local identify = inputs.identify
  local caller = type(identify) == "table" and type(identify.caller) == "table"
    and identify.caller or {}
  local caller_surface_id = nonempty(caller.terminal_id)
    or nonempty(caller.surface_id)
    or nonempty(caller.terminal)
  local caller_workspace_input = nonempty(caller.workspace)
    or nonempty(caller.workspace_id)
    or nonempty(caller.workspace_legacy)
  local caller_workspace_id = resolve_workspace(caller_workspace_input)
  if caller_workspace_id == nil and caller_workspace_input ~= nil then
    caller_workspace_id = caller_workspace_input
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
    focus = focus,
    raw = snapshot,
  }, nil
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

local function topology_failure(obj)
  local err = "socket_refused"
  if obj.signal and obj.signal ~= 0 then
    err = "timeout"
  elseif obj.code == 127 then
    err = "cli_missing"
  end
  log.debug("Cmux", "command failed", { error = err, code = obj.code })
  return {
    ok = false,
    error = err,
    code = obj.code,
    signal = obj.signal,
    stderr = safe_trim(obj.stderr),
  }
end

local function env_identify()
  local terminal_id = nonempty(vim.env.CMUX_TUI_TERMINAL_ID)
    or nonempty(vim.env.CMUX_SURFACE_ID)
  local workspace = nonempty(vim.env.CMUX_WORKSPACE_ID)
  if terminal_id == nil and workspace == nil then
    return nil
  end
  return {
    caller = {
      terminal_id = terminal_id,
      workspace = workspace,
    },
  }
end

local function merge_identify(identify)
  local env = env_identify()
  if type(identify) ~= "table" then
    return env
  end
  local caller = type(identify.caller) == "table" and identify.caller or {}
  local has_terminal = nonempty(caller.terminal_id) ~= nil
    or nonempty(caller.surface_id) ~= nil
  local has_workspace = nonempty(caller.workspace) ~= nil
    or nonempty(caller.workspace_id) ~= nil
  if has_terminal and has_workspace then
    return identify
  end
  if env then
    local merged = vim.deepcopy(identify)
    merged.caller = merged.caller or {}
    if not has_terminal and nonempty(env.caller.terminal_id) then
      merged.caller.terminal_id = env.caller.terminal_id
    end
    if not has_workspace and nonempty(env.caller.workspace) then
      merged.caller.workspace = env.caller.workspace
    end
    return merged
  end
  return identify
end

--- Asynchronously read structured cmux 2.x topology:
--- `session current snapshot` for topology, `identify` for caller location,
--- and `window list` for authoritative window/workspace/pane focus.
--- When window list is unavailable/empty, `workspace list` is used as the
--- session-scoped focus fallback.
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

  local function run_json(args, after)
    return run_cli(args, timeout_ms, function(obj)
      if not obj or obj.spawn_failed then
        after(nil, nil, { ok = false, error = "spawn_failed" })
        return
      end
      if obj.code ~= 0 then
        after(nil, obj, topology_failure(obj))
        return
      end
      local ok_dec, decoded = pcall(vim.json.decode, obj.stdout or "")
      if not ok_dec or type(decoded) ~= "table" then
        after(nil, obj, { ok = false, error = "invalid_json" })
        return
      end
      after(decoded, obj, nil)
    end)
  end

  local function parse_and_finish(snapshot, identify, windows, workspaces)
    local parsed, perr = M.parse_topology(snapshot, {
      identify = merge_identify(identify),
      windows = windows,
      workspaces = workspaces,
    })
    if not parsed then
      log.debug("Cmux", "topology invalid", { error = perr })
      cb({ ok = false, error = perr or "invalid_topology" })
      return
    end
    cb({ ok = true, parsed = parsed, topology = parsed })
  end

  local function has_windows(windows)
    if type(windows) ~= "table" then
      return false
    end
    if #windows > 0 then
      return true
    end
    return type(windows.windows) == "table" and #windows.windows > 0
  end

  return run_json({ cli, "--json", "session", "current", "snapshot" }, function(snapshot, _, snapshot_err)
    if not snapshot then
      log.debug("Cmux", "topology failed", { error = snapshot_err and snapshot_err.error or "invalid_topology" })
      cb(snapshot_err or { ok = false, error = "invalid_topology" })
      return
    end
    run_json({ cli, "--json", "identify" }, function(identify)
      run_json({ cli, "--json", "window", "list" }, function(windows, _, windows_err)
        local function fallback_workspaces()
          run_json({ cli, "--json", "workspace", "list" }, function(workspace_list, _, ws_err)
            if workspace_list then
              parse_and_finish(snapshot, identify, nil, workspace_list)
              return
            end
            if windows_err then
              cb(windows_err)
              return
            end
            if ws_err and type(windows) == "table" and #windows == 0 then
              -- No window list entry and no workspace list: degrade to
              -- snapshot focused flags (session without window focus data).
              parse_and_finish(snapshot, identify, nil, nil)
              return
            end
            cb(ws_err or windows_err or { ok = false, error = "invalid_topology" })
          end)
        end
        if has_windows(windows) then
          parse_and_finish(snapshot, identify, windows, nil)
          return
        end
        if windows_err then
          fallback_workspaces()
          return
        end
        if type(windows) == "table" then
          fallback_workspaces()
          return
        end
        parse_and_finish(snapshot, identify, nil, nil)
      end)
    end)
  end)
end

--- Asynchronously trigger the unread flash on a specific target pane using
--- the cmux 2.x app action `action run triggerFlash --target <pane_id>`.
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
  local pane_id = nonempty(opts.pane_id)
  if not pane_id or not is_valid_handle(pane_id) then
    vim.schedule(function()
      cb({ ok = false, flashed = false, error = "invalid_target" })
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

  local args = {
    cli,
    "--json",
    "action",
    "run",
    "triggerFlash",
    "--target",
    pane_id,
  }
  return run_cli(args, timeout_ms, function(obj)
    if not obj or obj.spawn_failed then
      cb({ ok = false, flashed = false, error = "spawn_failed" })
      return
    end
    if obj.code ~= 0 then
      flash_failed(obj, "flash_failed")
      return
    end
    local ok_dec, decoded = pcall(vim.json.decode, obj.stdout or "")
    if ok_dec and type(decoded) == "table" then
      if decoded.ran == false or decoded.ok == false then
        flash_failed(obj, "flash_failed")
        return
      end
    end
    cb({ ok = true, flashed = true })
  end)
end

return M
