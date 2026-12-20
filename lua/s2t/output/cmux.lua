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
  local compact = surface_id:gsub("-", ""):lower()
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
    surface_hidden = "终端标签未选中",
    target_missing = "目标已消失",
    workspace_changed = "目标工作区已变化，需要重选",
    identity_changed = "目标身份已变化，需要重选",
  }
  return map[reason] or tostring(reason or "未知原因")
end

--- Parse a `cmux --json --id-format uuids tree --all` structure or JSON string.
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
  if type(data) ~= "table" or type(data.windows) ~= "table" then
    return nil, "invalid_topology"
  end

  local targets = {}
  local by_surface = {}
  local seen_surface = {}
  local seen_short = {}
  local seen_order = {}

  for wi, w in ipairs(data.windows) do
    if type(w) == "table" and type(w.workspaces) == "table" then
      for wsi, ws in ipairs(w.workspaces) do
        if type(ws) == "table" and type(ws.panes) == "table" then
          for pi, pane in ipairs(ws.panes) do
            if type(pane) == "table" and type(pane.surfaces) == "table" then
              for si, surface in ipairs(pane.surfaces) do
                if type(surface) == "table" and type(surface.id) == "string" and surface.id ~= "" then
                  local surface_id = surface.id
                  if seen_surface[surface_id] then
                    return nil, "duplicate_target"
                  end
                  seen_surface[surface_id] = true
                  local short = short_id_from(surface_id)
                  if seen_short[short] then
                    return nil, "duplicate_short_id"
                  end
                  seen_short[short] = true
                  local visible, reason = visibility(w, ws, surface)
                  local workspace_id = type(ws.id) == "string" and ws.id
                    or ("workspace-index-" .. tostring(wsi))
                  local workspace_title = type(ws.title) == "string" and ws.title or ""
                  local surface_title = type(surface.title) == "string" and surface.title or ""
                  local entry = {
                    surface_id = surface_id,
                    workspace_id = workspace_id,
                    window_id = type(w.id) == "string" and w.id or nil,
                    pane_id = type(pane.id) == "string" and pane.id
                      or (type(surface.pane_id) == "string" and surface.pane_id or nil),
                    surface_title = surface_title,
                    workspace_title = workspace_title,
                    surface_type = type(surface.type) == "string" and surface.type or "terminal",
                    short_id = short,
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
                  entry.label = M.format_label(entry)
                  entry.display = entry.label
                  if not visible then
                    entry.display = entry.label .. " [" .. M.hidden_reason_text(reason) .. "]"
                  end
                  table.insert(targets, entry)
                  seen_order[surface_id] = (#targets)
                  by_surface[surface_id] = entry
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
    local self_target = by_surface[caller_surface_id]
    local ws = self_target and self_target.workspace_id
    if type(ws) == "string" and ws ~= "" then
      caller_workspace_id = ws
    end
  end
  local parsed = {
    targets = targets,
    by_surface = by_surface,
    order = seen_order,
    caller_surface_id = caller_surface_id,
    caller_workspace_id = caller_workspace_id,
    raw = data,
  }
  return parsed, nil
end

--- Return selectable terminal targets excluding self and browsers.
---@param parsed table
---@param opts table|nil
---@return table[]
function M.list_candidates(parsed, opts)
  opts = opts or {}
  local self_surface = opts.self_surface_id
    or parsed.caller_surface_id
    or vim.env.CMUX_SURFACE_ID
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

--- Asynchronously read structured cmux topology.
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
  local args = opts.args or { "--json", "--id-format", "uuids", "tree", "--all" }
  local cmd = { cli }
  for _, arg in ipairs(args) do
    table.insert(cmd, arg)
  end

  local timeout_ms = opts.timeout_ms or cfg.dispatch_timeout_ms or default_timeout_ms
  local ok_spawn, proc = pcall(vim.system, cmd, { text = true, timeout = timeout_ms }, function(obj)
    vim.schedule(function()
      if obj.code ~= 0 then
        local err = "socket_refused"
        if obj.signal and obj.signal ~= 0 then
          err = "timeout"
        elseif obj.code == 127 then
          err = "cli_missing"
        end
        log.debug("Cmux", "topology failed", { error = err, code = obj.code })
        cb({
          ok = false,
          error = err,
          code = obj.code,
          signal = obj.signal,
          stderr = safe_trim(obj.stderr),
        })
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
  end)
  if not ok_spawn or not proc then
    vim.schedule(function()
      cb({ ok = false, error = "spawn_failed" })
    end)
    return nil
  end
  return proc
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

  local cmd = {
    M.cli(opts),
    "trigger-flash",
    "--workspace",
    workspace_id,
    "--surface",
    surface_id,
  }
  local timeout_ms = opts.timeout_ms or cfg.dispatch_timeout_ms or default_timeout_ms
  local ok_spawn, proc = pcall(vim.system, cmd, { text = true, timeout = timeout_ms }, function(obj)
    vim.schedule(function()
      if obj.code == 0 then
        cb({ ok = true, flashed = true })
        return
      end
      local err = "flash_failed"
      if obj.signal and obj.signal ~= 0 then
        err = "flash_timeout"
      elseif obj.code == 127 then
        err = "cli_missing"
      end
      log.debug("Cmux", "flash failed", { error = err, code = obj.code })
      cb({
        ok = false,
        flashed = false,
        error = err,
        code = obj.code,
        stderr = safe_trim(obj.stderr),
      })
    end)
  end)
  if not ok_spawn or not proc then
    vim.schedule(function()
      cb({ ok = false, flashed = false, error = "spawn_failed" })
    end)
    return nil
  end
  return proc
end

return M
