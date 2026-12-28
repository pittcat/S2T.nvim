local log = require("s2t.util.log")
local uuid = require("s2t.util.uuid")

local uv = vim.uv or vim.loop

local M = {}

local ACTIONS = {
  fill = true,
  submit = true,
}

local active_by_id = {}
local inflight_by_target = {}
local unknown_locks = {}
local next_seq = 0

local function short(s, n)
  if type(s) ~= "string" then
    return "00000000"
  end
  local compact = s:gsub("%-", "")
  return compact:sub(1, n or 8)
end

local function target_source(target)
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

--- Full target identity key: source/host/server instance/pane/session/agent/
--- generation for tmux-family targets; location_id for Hub-verified ssh_tty;
--- historical workspace/surface/session for cmux targets.
local function target_key(target)
  if type(target) ~= "table" then
    return "?"
  end
  local source = target_source(target)
  if source == "cmux" then
    return table.concat({
      tostring(target.workspace_id or ""),
      tostring(target.surface_id or ""),
      tostring(target.session_id or ""),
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
    tostring(target.agent or target.kind or ""),
    tostring(target.generation or ""),
  }, ":")
end

local function target_log_id(target)
  if type(target) ~= "table" then
    return "00000000"
  end
  local loc = type(target.location) == "table" and target.location or nil
  local raw = (loc and (loc.pane_id or loc.location_id)) or target.pane_id
    or target.surface_id or (loc and loc.tty)
  return short(raw)
end

local function safe_log(level, phase, fields)
  local ok, fn = pcall(function()
    return log[level]
  end)
  if ok and type(fn) == "function" then
    pcall(fn, "Dispatch", phase, fields)
  end
end

local function schedule_call(cb, result)
  cb = cb or function() end
  vim.schedule(function()
    pcall(cb, result)
  end)
end

local function stop_timer(timer)
  if timer and not timer:is_closing() then
    timer:stop()
    timer:close()
  end
end

--- Validate text before it can enter a structured receiver request.
--- Allows UTF-8, Chinese, Markdown, multiline (LF) and literal backslashes.
---@param text any
---@return boolean ok
---@return string|nil code
---@return string|nil message
function M.validate_text(text)
  if type(text) ~= "string" or text == "" then
    return false, "empty_text", "文本为空"
  end
  local has_non_space = false
  for i = 1, #text do
    local b = text:byte(i)
    if b == 0 then
      return false, "invalid_control", "文本包含不可表示的 NUL 控制字符"
    end
    if b == 13 then
      return false, "invalid_control", "文本包含不可表示的回车控制字符 (CR)"
    end
    if b == 127 then
      return false, "invalid_control", "文本包含不可表示的 DEL 控制字符"
    end
    if b < 32 and b ~= 10 and b ~= 9 then
      return false, "invalid_control", string.format("文本包含不可表示的控制字符 0x%02x", b)
    end
    if b ~= 32 and b ~= 9 and b ~= 10 then
      has_non_space = true
    end
  end
  if not has_non_space then
    return false, "empty_text", "文本仅包含空白字符"
  end
  -- Ensure the structured data channel can encode it losslessly.
  local ok_encode = pcall(vim.json.encode, { text = text })
  if not ok_encode then
    return false, "invalid_text", "文本无法编码为结构化数据"
  end
  return true, nil, nil
end

--- Normalize a capability action list/map into { fill = bool, submit = bool }.
--- Accepts {"fill","submit"} arrays or { fill = true, submit = true } maps.
function M.normalize_actions(raw)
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

--- Return the action set available for a target and an optional blocking reason.
--- Targets without an explicit capability table keep legacy Claude behavior;
--- non-Claude Hub targets always carry the Hub-intersected actions array.
function M.actions_info(target)
	local norm = M.normalize_actions(type(target) == "table" and target.actions or nil)
	if norm then
		if not norm.fill and not norm.submit then
			local reason = type(target) == "table"
				and (target.capability_reason or target.reason or target.blocked_reason)
				or "no_verified_action"
			return norm, reason or "no_verified_action"
		end
		return norm, nil
	end
	return { fill = true, submit = true }, nil
end

function M.action_allowed(target, action)
	local actions, reason = M.actions_info(target)
	return actions[action] == true, reason
end

function M.adapter_for(target)
	local source = target_source(target)
	if source == "ssh" then
		local ok, ssh = pcall(require, "s2t.output.ssh")
		if ok and type(ssh) == "table" then
			return ssh
		end
		return nil
	end
	local agent = target and (target.agent or target.kind)
	if agent == "claude" or agent == "pi" or agent == "omp" then
		return require("s2t.output.claude")
	elseif agent == "codex" then
		return require("s2t.output.codex")
	end
	return nil
end

function M.target_key(target)
  return target_key(target)
end

function M.has_unknown_lock(target)
  return unknown_locks[target_key(target)] ~= nil
end

function M.clear_unknown(target)
  if type(target) == "table" then
    unknown_locks[target_key(target)] = nil
  end
end

function M.is_request_active(request_id)
  if request_id == nil then
    return false
  end
  local entry = active_by_id[request_id]
  return entry ~= nil and entry.active == true
end

function M.get_inflight(target)
  if type(target) ~= "table" then
    return nil
  end
  local entry = inflight_by_target[target_key(target)]
  if not entry then
    return nil
  end
  return {
    request_id = entry.request_id,
    action = entry.action,
    target_version = entry.target_version,
    tabpage = entry.tabpage,
  }
end

local function is_authorized(opts, target)
  if target.auth_id == nil then
    return true
  end
  local ok, target_mod = pcall(require, "s2t.core.target")
  if not ok or type(target_mod) ~= "table" or type(target_mod.is_authorized) ~= "function" then
    return false
  end
  return target_mod.is_authorized(opts.tabpage, target.auth_id, target) == true
end

local function clean_target(target)
	local loc = type(target.location) == "table" and vim.deepcopy(target.location) or nil
	return {
		source = target_source(target),
		host = target.host,
		host_label = target.host_label,
		workspace_id = target.workspace_id,
		legacy_workspace_id = target.legacy_workspace_id,
		surface_id = target.surface_id,
		session_id = target.session_id,
		location = loc,
		workspace_title = target.workspace_title,
		surface_title = target.surface_title,
		session_title = target.session_title,
		session_name = target.session_name,
		window_title = target.window_title,
		window_name = target.window_name,
		pane_id = target.pane_id,
		tty = target.tty or (loc and loc.tty),
		short_id = target.short_id,
		label = target.label,
		version = target.version,
		target_version = target.version,
		agent = target.agent or target.kind,
		generation = target.generation,
		auth_id = target.auth_id,
	}
end

local function valid_target(target)
	if type(target) ~= "table" then
		return false, "invalid_target"
	end
	local source = target_source(target)
	if source == "cmux" then
		if type(target.surface_id) ~= "string" or target.surface_id == ""
			or type(target.workspace_id) ~= "string" or target.workspace_id == "" then
			return false, "invalid_target"
		end
		return true, nil
	end
	local loc = target.location
	if type(loc) ~= "table" then
		return false, "invalid_target"
	end
	if loc.type == "ssh_tty" then
		if source ~= "ssh"
			or type(loc.location_id) ~= "string" or loc.location_id == ""
			or type(loc.tty) ~= "string" or loc.tty == ""
			or target.generation == nil or target.generation == "" then
			return false, "invalid_target"
		end
	else
		if loc.type ~= "tmux"
			or type(loc.pane_id) ~= "string" or loc.pane_id == ""
			or type(loc.socket) ~= "string" or loc.socket == ""
			or type(loc.server_pid) ~= "number"
			or type(loc.server_start) ~= "string" or loc.server_start == "" then
			return false, "invalid_target"
		end
	end
	if type(target.session_id) ~= "string" or target.session_id == "" then
		return false, "invalid_target"
	end
	if source == "ssh" then
		local ok, target_mod = pcall(require, "s2t.core.target")
		if not ok or type(target_mod) ~= "table"
			or type(target_mod.is_valid_ssh_alias) ~= "function"
			or not target_mod.is_valid_ssh_alias(target.host) then
			return false, "invalid_host"
		end
		if loc.type == "ssh_tty" and type(target_mod.provider_enabled_for) == "function" then
			local enabled = target_mod.provider_enabled_for(target)
			if not enabled then
				return false, "invalid_host"
			end
		end
	end
	return true, nil
end

local function finish_entry(entry)
  entry.active = false
  stop_timer(entry.timer)
  entry.timer = nil
  active_by_id[entry.request_id] = nil
  if inflight_by_target[entry.target_key] == entry then
    inflight_by_target[entry.target_key] = nil
  end
end

local function complete(entry, result)
  if not entry.active then
    return
  end
  finish_entry(entry)
  local elapsed = 0
  if entry.started_hrtime then
    elapsed = math.floor((uv.hrtime() - entry.started_hrtime) / 1e6)
  end
  result.request_id = entry.request_id
  result.target_version = entry.target_version
  result.action = entry.action
  result.status = result.status or (result.ok and "ok" or "failed")
  result.definite = result.definite == nil and true or result.definite
  result.elapsed_ms = elapsed
  safe_log(result.ok and "info" or "debug", "request completed", {
    phase = result.status,
    latency_ms = elapsed,
    target = target_log_id(entry.target),
    request = short(entry.request_id),
    action = entry.action,
    version = entry.target_version,
    error_code = result.code,
    definite = result.definite,
  })
  schedule_call(entry.cb, result)
end

local function mark_review_required(entry, status, code, message)
	if not entry.active then
		return
	end
	finish_entry(entry)
	unknown_locks[entry.target_key] = {
		request_id = entry.request_id,
		text = entry.text,
		tabpage = entry.tabpage,
		target = vim.deepcopy(entry.request.target),
		code = code,
		status = status,
	}
	local elapsed = 0
	if entry.started_hrtime then
		elapsed = math.floor((uv.hrtime() - entry.started_hrtime) / 1e6)
	end
	safe_log("warn", status == "accepted" and "request accepted" or "request unknown", {
		phase = status,
		latency_ms = elapsed,
		target = target_log_id(entry.target),
		request = short(entry.request_id),
		action = entry.action,
		version = entry.target_version,
		error_code = code,
		definite = false,
	})
	schedule_call(entry.cb, {
		ok = false,
		status = status,
		definite = false,
		code = code,
		message = message or (status == "accepted"
			and "目标已受理但未确认完成，请先核对接收端；禁止自动重发"
			or "写入结果未知，请先核对接收端；禁止自动重试"),
		request_id = entry.request_id,
		target_version = entry.target_version,
		action = entry.action,
		elapsed_ms = elapsed,
	})
end

local function mark_unknown(entry, code, message)
	mark_review_required(entry, "unknown", code or "unknown", message)
end

local function mark_accepted(entry, code, message)
	mark_review_required(entry, "accepted", code or "accepted", message)
end

local function process_receipt(entry, receipt)
  if type(receipt) ~= "table" then
    return
  end
  if not entry.active then
    safe_log("debug", "stale receipt ignored", {
      phase = "stale_receipt",
      request = short(receipt.request_id),
      target = target_log_id(entry.target),
    })
    return
  end
  if receipt.request_id ~= entry.request_id then
    safe_log("debug", "stale receipt ignored", {
      phase = "stale_receipt",
      request = short(receipt.request_id),
      expected = short(entry.request_id),
      target = target_log_id(entry.target),
    })
    return
  end
  if receipt.target_version ~= nil
    and tostring(receipt.target_version) ~= tostring(entry.target_version) then
    safe_log("warn", "stale receipt ignored", {
      phase = "stale_version",
      request = short(entry.request_id),
      target = target_log_id(entry.target),
    })
    return
  end
  if receipt.action ~= nil and receipt.action ~= entry.action then
    safe_log("warn", "stale receipt ignored", {
      phase = "stale_action",
      request = short(entry.request_id),
      target = target_log_id(entry.target),
    })
    return
  end
  local entry_source = target_source(entry.target)
  local entry_loc = type(entry.target.location) == "table" and entry.target.location or nil
  if receipt.source ~= nil and tostring(receipt.source) ~= entry_source then
    safe_log("warn", "stale receipt ignored", {
      phase = "stale_source",
      request = short(entry.request_id),
      target = target_log_id(entry.target),
    })
    return
  end
  if receipt.host ~= nil and tostring(receipt.host) ~= tostring(entry.target.host or "") then
    safe_log("warn", "stale receipt ignored", {
      phase = "stale_host",
      request = short(entry.request_id),
      target = target_log_id(entry.target),
    })
    return
  end
  local receipt_loc = type(receipt.location) == "table" and receipt.location or nil
  local receipt_pane = receipt.pane_id or (receipt_loc and receipt_loc.pane_id)
  if receipt_pane ~= nil and entry_loc ~= nil and tostring(receipt_pane) ~= tostring(entry_loc.pane_id) then
    safe_log("warn", "stale receipt ignored", {
      phase = "stale_pane",
      request = short(entry.request_id),
      target = target_log_id(entry.target),
    })
    return
  end

	local code = receipt.code or receipt.reason
	if receipt.status == "accepted" or receipt.receipt == "accepted" then
		mark_accepted(entry, code or "accepted", receipt.message or receipt.reason)
		return
	end
	if receipt.ok ~= false
		and receipt.status ~= "failed"
		and receipt.status ~= "unknown"
		and (receipt.ok == true
			or receipt.status == "ok"
			or receipt.status == "filled"
			or receipt.status == "submitted"
			or (receipt.receipt == entry.action)) then
		complete(entry, {
			ok = true,
			status = entry.action == "fill" and "filled" or "submitted",
			definite = true,
			code = nil,
			receipt_action = receipt.receipt,
		})
		return
	end

	if receipt.definite == false
		or receipt.status == "unknown"
		or code == "receipt_lost"
		or code == "timeout" then
		mark_unknown(entry, code or "unknown", receipt.message or receipt.reason)

		return
	end

  -- Explicit rejection (or a malformed matching reply) is a definite failure.
  local err_code = code or "rejected"
  if receipt.receipt == "rejected" then
    err_code = "rejected"
  end
  complete(entry, {
    ok = false,
    status = "failed",
    definite = true,
    code = err_code,
    message = receipt.message or receipt.reason or "目标拒绝写入",
  })
end

local function on_transport_response(entry, receipt)
  vim.schedule(function()
    process_receipt(entry, receipt)
  end)
end

local function invoke_transport(entry, opts, control)
  local request = entry.request
  local transport = opts.transport
  if transport == nil and type(opts.adapter) == "table" then
    transport = opts.adapter
  end
  if transport == nil then
    transport = M.adapter_for(request.target)
  end
  if transport == nil then
    vim.schedule(function()
      process_receipt(entry, {
        ok = false,
        status = "failed",
        definite = true,
        code = "unsupported_agent",
        reason = "未提供该目标的接收端适配器",
        request_id = entry.request_id,
        target_version = entry.target_version,
        action = entry.action,
      })
    end)
    return
  end
  entry.transport = transport
  local fn = transport.request
  if type(fn) ~= "function" then
    vim.schedule(function()
      process_receipt(entry, {
        ok = false,
        status = "failed",
        definite = true,
        code = "unsupported_channel",
        reason = transport.reason or "接收端未提供 request 接口",
        request_id = entry.request_id,
        target_version = entry.target_version,
        action = entry.action,
      })
    end)
    return
  end
  local ok_call, err_call = pcall(fn, request, function(receipt)
    on_transport_response(entry, receipt)
  end, control)
  if not ok_call then
    local boundary_lost = transport.boundary_enforced == true and entry.body_maybe_written == true
    vim.schedule(function()
      process_receipt(entry, {
        ok = false,
        status = boundary_lost and "unknown" or "failed",
        definite = not boundary_lost,
        code = boundary_lost and "receipt_lost" or "transport_error",
        reason = tostring(err_call),
        request_id = entry.request_id,
        target_version = entry.target_version,
        action = entry.action,
      })
    end)
  end
end

--- Submit a guarded fill/submit request.
---@param opts table { target, action, text, tabpage?, timeout_ms?, transport?, adapter?, acknowledge_unknown? }
---@param cb fun(result: table)
---@return table handle
function M.request(opts, cb)
  opts = opts or {}
  cb = cb or function() end
  local action = opts.action
  local text = opts.text
  local target = opts.target
  local tabpage = opts.tabpage

  next_seq = next_seq + 1
  local request_id = uuid.v4()

  local function reject(code, message, status, definite)
    local result = {
      ok = false,
      status = status or "failed",
      definite = definite ~= false,
      code = code,
      message = message,
      request_id = request_id,
      target_version = type(target) == "table" and (target.version or target.target_version) or nil,
      action = action,
    }
    safe_log("debug", "request rejected before send", {
      phase = "rejected",
      request = short(request_id),
      target = target_log_id(target),
      action = action,
      error_code = code,
    })
    schedule_call(cb, result)
    return { request_id = request_id, state = "failed", result = result }
  end

  if not ACTIONS[action] then
    return reject("invalid_action", "不支持的动作", "failed", true)
  end
  local text_ok, text_code, text_msg = M.validate_text(text)
  if not text_ok then
    return reject(text_code, text_msg, "failed", true)
  end
  local target_valid, target_err = valid_target(target)
  if not target_valid then
    local msg = target_err == "invalid_host" and "SSH 主机别名无效或未配置" or "目标信息不完整"
    return reject(target_err or "invalid_target", msg, "failed", true)
  end
  local target_version = target.version or target.target_version
  if target_version == nil or target_version == "" then
    return reject("invalid_target_version", "目标版本缺失", "failed", true)
  end
	if not is_authorized(opts, target) then
		return reject("authorization_revoked", "该目标的远端授权已撤销，请重新确认目标", "failed", true)
	end
	local action_ok, action_reason = M.action_allowed(target, action)
	if not action_ok then
		local message
		if action_reason == "no_verified_action"
			or action_reason == "capability_unknown"
			or action_reason == nil then
			message = "目标当前没有可用的动作（版本未验证或能力未声明）"
		else
			message = "该目标不支持此动作：" .. tostring(action_reason)
		end
		return reject("unsupported_action", message, "failed", true)
	end
	local agent = target.agent or target.kind
	local is_tty = type(target.location) == "table" and target.location.type == "ssh_tty"
	if (agent == "pi" or agent == "omp" or is_tty)
		and (target.generation == nil or target.generation == "") then
		return reject("identity_invalid", "目标缺少注册代次，已停止写入；请重新选择目标", "failed", true)
	end

	local key = target_key(target)
	if inflight_by_target[key] then
		return reject("in_flight", "该目标已有发送中的请求，已屏蔽重复确认", "failed", false)
	end
	local existing_lock = unknown_locks[key]
	if existing_lock and not opts.acknowledge_unknown then
		if existing_lock.status == "accepted" then
			return reject("accepted_requires_review", "目标已受理待核对，请先核对接收端；禁止自动重发", "accepted", false)
		end
		return reject("unknown_requires_review", "结果未知，请先核对接收端；禁止自动重试", "unknown", false)
	end
	if opts.acknowledge_unknown then
		unknown_locks[key] = nil
	end

  local request = {
    id = request_id,
    request_id = request_id,
    seq = next_seq,
    target = clean_target(target),
    target_version = target_version,
    action = action,
    text = text,
    tabpage = tabpage,
    managed_by_dispatch = true,
    created_at_ms = math.floor(uv.hrtime() / 1e6),
  }
  local entry = {
    request_id = request_id,
    target_key = key,
    target = request.target,
    target_version = target_version,
    action = action,
    text = text,
    tabpage = tabpage,
    cb = cb,
    request = request,
    active = true,
    started_hrtime = uv.hrtime(),
    transport = nil,
    timer = nil,
    body_maybe_written = false,
  }
  active_by_id[request_id] = entry
  inflight_by_target[key] = entry

  local timeout_ms = opts.timeout_ms
  if not timeout_ms then
    local cfg = require("s2t.config").get()
    local source = target_source(target)
    if source ~= "cmux" and cfg.output and cfg.output.tmux
      and type(cfg.output.tmux.dispatch_timeout_ms) == "number" then
      timeout_ms = cfg.output.tmux.dispatch_timeout_ms
    else
      timeout_ms = (cfg.output and cfg.output.cmux and cfg.output.cmux.dispatch_timeout_ms) or 5000
    end
  end
  if type(timeout_ms) ~= "number" or timeout_ms <= 0 then
    timeout_ms = 5000
  end

  local control = {
    timeout_ms = timeout_ms,
    is_active = function()
      return entry.active == true
    end,
    mark_body_written = function()
      entry.body_maybe_written = true
    end,
  }
  local timer = uv.new_timer()
  entry.timer = timer
  if timer then
    timer:start(timeout_ms, 0, function()
      vim.schedule(function()
        if not entry.active then
          return
        end
        local transport = entry.transport
        if transport and transport.boundary_enforced == true and entry.body_maybe_written ~= true then
          -- The transport has not written the body frame: timeout is a safe,
          -- definite pre-delivery failure rather than an unknown result (KTD5).
          if type(transport.cancel) == "function" then
            pcall(transport.cancel, entry.request_id)
          end
          complete(entry, {
            ok = false,
            status = "failed",
            definite = true,
            code = "timeout_before_delivery",
            message = "等待目标就绪超时，未发送；可重新确认",
          })
          return
        end
        if transport and type(transport.cancel) == "function" then
          -- Release transport resources (e.g. timed-out SSH helper child) promptly.
          pcall(transport.cancel, entry.request_id)
        end
        mark_unknown(entry, "timeout", "等待接收回执超时，结果未知；请先核对接收端，禁止自动重试")
      end)
    end)
  end

  safe_log("info", "request sending", {
    phase = "sending",
    target = target_log_id(target),
    request = short(request_id),
    action = action,
    version = target_version,
  })

  invoke_transport(entry, opts, control)

  return {
    request_id = request_id,
    state = "sending",
    request = request,
  }
end

--- Revoke any still-pending requests owned by a tabpage (called when its
--- target binding is cleared or the tabpage is closed).
function M.revoke_tab(tabpage)
  if tabpage == nil then
    return
  end
  for _, entry in pairs(active_by_id) do
    if entry.tabpage == tabpage and entry.active then
      local transport = entry.transport
      if transport and type(transport.cancel) == "function" then
        pcall(transport.cancel, entry.request_id)
      end
      if transport and transport.boundary_enforced == true and entry.body_maybe_written ~= true then
        complete(entry, {
          ok = false,
          status = "failed",
          definite = true,
          code = "authorization_revoked",
          message = "目标授权已撤销，正文尚未发送",
        })
      else
        mark_unknown(entry, "authorization_revoked", "目标授权已撤销，结果未知；请先核对接收端")
      end
    end
  end
end

function M.reset()
  for _, entry in pairs(active_by_id) do
    if entry.active then
      stop_timer(entry.timer)
      entry.timer = nil
      entry.active = false
    end
  end
  active_by_id = {}
  inflight_by_target = {}
  unknown_locks = {}
  next_seq = 0
end

return M
