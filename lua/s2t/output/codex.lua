local M = {}

M.name = "codex"
M.agent = "codex"
M.probed_version = "0.179.0"
M.supported = false
M.fill_supported = false
M.submit_supported = false
M.send_only_supported = false
M.send_only_default = false
M.reason = "Codex support dropped (CLI 0.179.0): no composer draft/fill/guard API; shared app-server turn/start and thread/queue/add start a new turn even with an existing draft, `codex queue --message` puts text in process argv and returns only a queued id without a matched action receipt, and thread identity is not continuously bound to the cmux surface; see tests/e2e/codex.md"

--- Unsupported verdicts by verified Codex CLI version (U1/U5 evidence table).
M.blocked_versions = {
  ["0.179.0"] = {
    evidence = "real TUI + app-server + hooks; queue argv; no composer API",
    reason = M.reason,
  },
  ["0.177.4"] = {
    evidence = "historical real TUI: queue starts a new turn while draft remains",
    reason = "Codex support dropped (CLI 0.177.4): `codex queue` starts a new turn even with an unsent draft, no fill/composer API, no matched receipt",
  },
  ["0.160.0"] = {
    evidence = "CLI help and app-server schema: queue --message only; 167 methods with no composer API",
    reason = "Codex support dropped (CLI 0.160.0): `queue --message` conveys text via process args; schema exposes no composer read/fill/submit API",
  },
}

--- Decide the exposed actions for a version and available identity evidence.
--- Every verified Codex version is unsupported; unknown versions and missing thread
--- mapping are refused separately so diagnostics/tests cannot rely on command
--- exit codes or PID/title guesses.
--- @param version string|nil
--- @param opts table|nil { thread_mapping = boolean }
--- @return table
function M.version_capabilities(version, opts)
  opts = opts or {}
  if type(version) ~= "string" or version == "" then
    return {
      supported = false, fill = false, submit = false, send_only = false,
      code = "version_unknown",
      reason = "Codex 客户端版本缺失或未知；仅保留诊断与复制",
    }
  end
  local normalized = version:match("(%d+%.%d+%.%d+)") or version
  local entry = M.blocked_versions[normalized]
  if not entry then
    return {
      supported = false, fill = false, submit = false, send_only = false,
      code = "version_unverified",
      reason = "未验证的 Codex CLI 版本 " .. tostring(version) .. "；仅保留诊断与复制",
    }
  end
  if opts.thread_mapping ~= true then
    return {
      supported = false, fill = false, submit = false, send_only = false,
      code = "missing_thread_mapping",
      reason = "缺少与当前 TUI 视图持续绑定的线程映射；仅保留诊断与复制",
      evidence = entry.evidence,
    }
  end
  return {
    supported = false, fill = false, submit = false, send_only = false,
    code = "unsupported_channel",
    reason = entry.reason,
    evidence = entry.evidence,
  }
end

local ENV_KEYS = {
  CMUX_TUI_TERMINAL_ID = true,
  CMUX_SURFACE_ID = true,
  CMUX_WORKSPACE_ID = true,
  CMUX_TAB_ID = true,
  CODEX_HOME = true,
}

local SKIP_SUBCOMMANDS = {
  ["app-server"] = true,
  ["daemon"] = true,
  ["exec"] = true,
  ["e"] = true,
  ["review"] = true,
  ["login"] = true,
  ["logout"] = true,
  ["mcp"] = true,
  ["plugin"] = true,
  ["remote-control"] = true,
  ["app"] = true,
  ["completion"] = true,
  ["update"] = true,
  ["doctor"] = true,
  ["sandbox"] = true,
  ["debug"] = true,
  ["resume"] = true,
  ["queue"] = true,
  ["archive"] = true,
  ["delete"] = true,
  ["fork"] = true,
  ["migrate-rollouts"] = true,
  ["migrate-nfs-db"] = true,
  ["unarchive"] = true,
  ["agents"] = true,
  ["exec-server"] = true,
  ["features"] = true,
  ["help"] = true,
}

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
    if key and ENV_KEYS[key] then
      tokens[key] = value
    end
  end
  return tokens
end

local function is_codex_tui(args)
  if type(args) ~= "string" or args == "" then
    return false
  end
  local first, rest = args:match("^(%S+)%s*(.*)$")
  if not first then
    return false
  end
  if vim.fn.fnamemodify(first, ":t") ~= "codex" then
    return false
  end
  if rest == "" then
    return true
  end
  for token in rest:gmatch("%S+") do
    if not token:match("^%-") then
      if SKIP_SUBCOMMANDS[token] then
        return false
      end
      -- A positional prompt still runs the interactive TUI.
    end
  end
  return true
end

--- Discover live Codex TUI processes mapped to cmux surfaces by process env.
--- Codex does not expose the TUI thread id or composer state to external
--- callers; session_id is the live process identity and is invalidated on exit.
---@param opts table|nil
---@return table
function M.discover_sessions(opts)
  opts = opts or {}
  local sessions = {}
  local ok, obj = pcall(vim.system, { "ps", "-axww", "-o", "pid=,args=" }, { text = true, timeout = 1500 })
  if not ok or not obj then
    return { ok = false, error = "ps_failed", sessions = sessions }
  end
  local res
  local wait_ok, wait_res = pcall(obj.wait, obj, 1500)
  if wait_ok then
    res = wait_res
  else
    res = obj
  end
  if not res or res.code ~= 0 then
    return { ok = false, error = "ps_failed", sessions = sessions }
  end
  for line in (res.stdout or ""):gmatch("[^\r\n]+") do
    local pid_s, args = line:match("^%s*(%d+)%s+(.-)%s*$")
    if pid_s and is_codex_tui(args) then
      local pid = tonumber(pid_s)
      local env = read_env_tokens(pid)
      local surface_id = env and (env.CMUX_TUI_TERMINAL_ID ~= "" and env.CMUX_TUI_TERMINAL_ID
        or (env.CMUX_SURFACE_ID ~= "" and env.CMUX_SURFACE_ID or nil)) or nil
      if surface_id then
        if not opts.codex_home or env.CODEX_HOME == opts.codex_home then
          table.insert(sessions, {
            agent = M.agent,
            session_id = "pid:" .. tostring(pid),
            pid = pid,
            status = "unknown",
            surface_id = surface_id,
            workspace_id = env.CMUX_WORKSPACE_ID,
            codex_home = env.CODEX_HOME,
          })
        end
      end
    end
  end
  return { ok = true, sessions = sessions }
end

--- Delivery is permanently disabled: Codex support is dropped.
---@param req table
---@param cb fun(result: table)
function M.request(req, cb)
  cb = cb or function() end
  vim.schedule(function()
    cb({
      ok = false,
      status = "failed",
      definite = true,
      code = "unsupported_channel",
      reason = M.reason,
      request_id = req and req.request_id,
      target_version = req and req.target_version,
      action = req and req.action,
    })
  end)
end

return M
