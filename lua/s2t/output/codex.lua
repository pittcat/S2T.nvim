local M = {}

M.name = "codex"
M.agent = "codex"
M.probed_version = "0.177.4"
M.supported = false
M.fill_supported = false
M.submit_supported = false
M.reason = "U1 blocked: Codex CLI 0.177.4 `codex queue` starts a turn even with an unsent composer draft, has no fill-only/composer API, no state guard or matching receipt; see docs/cmux-compatibility.md"

local ENV_KEYS = {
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
      if env and env.CMUX_SURFACE_ID and env.CMUX_SURFACE_ID ~= "" then
        if not opts.codex_home or env.CODEX_HOME == opts.codex_home then
          table.insert(sessions, {
            agent = M.agent,
            session_id = "pid:" .. tostring(pid),
            pid = pid,
            status = "unknown",
            surface_id = env.CMUX_SURFACE_ID,
            workspace_id = env.CMUX_WORKSPACE_ID,
            codex_home = env.CODEX_HOME,
          })
        end
      end
    end
  end
  return { ok = true, sessions = sessions }
end

--- Delivery is intentionally disabled until U1's receiver conditions are met.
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
