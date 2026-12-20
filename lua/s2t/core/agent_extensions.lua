-- Install/uninstall/diagnose Pi and OMP receiver extensions (Go hub only).
-- Secrets are rendered only into that agent's owned 0700/0600 extension copy and
-- never echoed, logged, or placed in process arguments.
local fs = require("s2t.util.fs")
local http = require("s2t.output.receiver_http")
local receiver_manager = require("s2t.output.receiver_manager")

local uv = vim.uv or vim.loop

local M = {}

M.TEMPLATE_VERSION = "1.2.0"
M.AGENTS = {
  pi = {
    label = "Pi",
    cli_key = "pi_cli",
    dir_key = "pi_dir",
    entry = "pi.ts",
    default_cli = "pi",
    default_extensions_dir = "~/.pi/agent/extensions",
    env_agent_dir = "~/.pi/agent",
  },
  omp = {
    label = "OMP",
    cli_key = "omp_cli",
    dir_key = "omp_dir",
    entry = "omp.ts",
    default_cli = "omp",
    default_extensions_dir = "~/.omp/agent/extensions",
    env_agent_dir = "~/.omp/agent",
  },
}

local function echo_lines(lines)
  if type(lines) == "string" then
    lines = { lines }
  end
  if not lines or #lines == 0 then
    return
  end
  vim.api.nvim_echo({ { table.concat(lines, "\n"), "Normal" } }, true, {})
end

local function expand_path(path)
  if type(path) ~= "string" or path == "" then
    return path
  end
  return vim.fn.expand(path)
end

local function repo_extensions_dir()
  local source = debug.getinfo(1, "S").source or ""
  if source:sub(1, 1) == "@" then
    source = source:sub(2)
  end
  local dir = vim.fn.fnamemodify(source, ":p:h")
  local root = vim.fn.fnamemodify(dir, ":h:h:h")
  local candidate = fs.join(root, "receiver", "extensions")
  if vim.fn.isdirectory(candidate) == 1 then
    return candidate
  end
  return fs.join(vim.fn.getcwd(), "receiver", "extensions")
end

local function default_extensions_dir(agent)
  local spec = M.AGENTS[agent]
  -- Pi and OMP honor PI_CODING_AGENT_DIR as their agent-directory override; explicit
  -- output.cmux.agent_extensions.pi_dir/omp_dir keeps isolated installs apart.
  local env_dir = vim.env.PI_CODING_AGENT_DIR
  if type(env_dir) == "string" and env_dir ~= "" then
    return fs.join(expand_path(env_dir), "extensions")
  end
  return expand_path(spec.default_extensions_dir)
end

function M.settings(agent, opts)
  opts = opts or {}
  local spec = assert(M.AGENTS[agent], "unsupported agent: " .. tostring(agent))
  local cfg = require("s2t.config").get()
  local cmux_cfg = (cfg.output and cfg.output.cmux) or {}
  local ext_cfg = cmux_cfg.agent_extensions or {}
  local receiver = opts.receiver or receiver_manager.settings()
  local extensions_dir = opts.extensions_dir or ext_cfg[spec.dir_key]
  if type(extensions_dir) ~= "string" or extensions_dir == "" then
    extensions_dir = default_extensions_dir(agent)
  else
    extensions_dir = expand_path(extensions_dir)
  end
  local install_dir = opts.install_dir or fs.join(extensions_dir, "s2t-receiver")
  local cli = opts.cli or ext_cfg[spec.cli_key] or spec.default_cli
  if type(cli) ~= "string" or cli == "" then
    cli = spec.default_cli
  end
  return {
    agent = agent,
    label = spec.label,
    cli = cli,
    extensions_dir = extensions_dir,
    install_dir = install_dir,
    source_dir = opts.source_dir or repo_extensions_dir(),
    extension_version = M.TEMPLATE_VERSION,
    enabled = cmux_cfg.enabled == true,
    backend = receiver.backend,
    state_file = receiver.state_file,
    state_url = receiver.state and receiver.state.url or nil,
    go_binary = receiver.go_binary,
    python = receiver.python,
    hub_script = receiver.hub_script,
    receiver = receiver,
    config = cfg,
  }
end

local function run_command(cmd, timeout_ms)
  local ok_sys, proc = pcall(vim.system, cmd, { text = true, timeout = timeout_ms or 8000 })
  if not ok_sys or not proc then
    return { code = -1, stdout = "", stderr = tostring(proc or "spawn_failed") }
  end
  local ok_wait, res = pcall(proc.wait, proc, timeout_ms or 8000)
  if not ok_wait or not res then
    return { code = -1, stdout = "", stderr = "wait_failed" }
  end
  return {
    code = res.code or -1,
    stdout = res.stdout or "",
    stderr = res.stderr or "",
  }
end

local function detect_cli_version(settings, opts)
  if type(opts.cli_version) == "string" and opts.cli_version ~= "" then
    return opts.cli_version, nil
  end
  if type(opts.run_command) == "function" then
    local res = opts.run_command({ settings.cli, "--version" }, 5000)
    if res and res.code == 0 then
      local combined = tostring(res.stdout or "") .. "\n" .. tostring(res.stderr or "")
      local version = combined:match("(%d+%.%d+%.%d+)")
      if version then
        return version, nil
      end
      return nil, "cli_version_unparsed"
    end
    return nil, "cli_missing"
  end
  local res = run_command({ settings.cli, "--version" }, 5000)
  local combined = tostring(res.stdout or "") .. "\n" .. tostring(res.stderr or "")
  if res.code ~= 0 then
    -- A configured path that does not exist or fails to execute.
    if res.code == 127 or combined:find("ENOENT", 1, true)
      or combined:find("No such file", 1, true) then
      return nil, "cli_missing"
    end
    local version = combined:match("(%d+%.%d+%.%d+)")
    if version then
      return version, nil
    end
    return nil, "cli_missing"
  end
  local version = combined:match("(%d+%.%d+%.%d+)")
  if not version then
    return nil, "cli_version_unparsed"
  end
  return version, nil
end

local function run_setup_agent(settings, secret_action, opts)
  if type(opts.run_setup_agent) == "function" then
    return opts.run_setup_agent(settings, secret_action)
  end
  local cmd = {
    settings.go_binary,
    "setup-agent",
    "--state-file",
    settings.state_file,
    "--agent",
    settings.agent,
    "--json",
  }
  if secret_action == "remove" then
    table.insert(cmd, "--remove")
  elseif secret_action == "ensure" then
    table.insert(cmd, "--ensure")
  end
  local res = run_command(cmd, 10000)
  if res.code ~= 0 then
    local first = ""
    for line in (res.stderr or ""):gmatch("[^\r\n]+") do
      first = line
      break
    end
    return {
      ok = false,
      error = "setup_agent_failed",
      detail = (first ~= "" and first:sub(1, 240)) or ("exit_" .. tostring(res.code)),
    }
  end
  local parsed = nil
  for line in (res.stdout or ""):gmatch("[^\r\n]+") do
    local ok_json, obj = pcall(vim.json.decode, line)
    if ok_json and type(obj) == "table" then
      parsed = obj
    end
  end
  if not parsed then
    return { ok = false, error = "setup_agent_invalid_reply" }
  end
  if parsed.ok ~= true then
    return {
      ok = false,
      error = tostring(parsed.error or "setup_agent_failed"),
      detail = parsed.detail,
    }
  end
  return parsed
end

local function lstat(path)
  local ok, st = pcall(uv.fs_lstat, path)
  if ok and st then
    return st
  end
  return nil
end

local function path_mode(st)
  return st and st.mode or 0
end

local function is_private_dir(path)
  local st = lstat(path)
  return st ~= nil and st.type == "directory" and bit.band(path_mode(st), 511) == 448
end

local function is_private_file(path)
  local st = lstat(path)
  return st ~= nil and st.type == "file" and bit.band(path_mode(st), 511) == 384
end

local function read_owned_marker(install_dir, agent)
  local marker_path = fs.join(install_dir, ".s2t-install.json")
  local st = lstat(marker_path)
  if not st or st.type ~= "file" then
    return nil, "marker_missing"
  end
  local ok, data = pcall(fs.read_json, marker_path)
  if not ok or type(data) ~= "table" then
    return nil, "marker_invalid"
  end
  if data.owned_by ~= "s2t-nvim" or data.agent ~= agent then
    return nil, "not_owned"
  end
  return data, nil
end

function M.status(agent, opts)
  local settings = M.settings(agent, opts)
  local result = {
    agent = agent,
    label = settings.label,
    path = settings.install_dir,
    extensions_dir = settings.extensions_dir,
    source_dir = settings.source_dir,
    template_version = settings.extension_version,
    installed = false,
    owned = false,
    reason = nil,
    client_version = nil,
    files_private = nil,
  }
  local dir_st = lstat(settings.install_dir)
  if not dir_st then
    result.reason = "not_installed"
    return result
  end
  if dir_st.type == "link" then
    result.reason = "install_dir_is_symlink"
    return result
  end
  if dir_st.type ~= "directory" then
    result.reason = "install_path_not_directory"
    return result
  end
  local marker, marker_err = read_owned_marker(settings.install_dir, agent)
  if not marker then
    result.reason = marker_err
    return result
  end
  result.owned = true
  local index_path = fs.join(settings.install_dir, "index.ts")
  local shared_path = fs.join(settings.install_dir, "shared.ts")
  if vim.fn.filereadable(index_path) ~= 1 or vim.fn.filereadable(shared_path) ~= 1 then
    result.reason = "files_missing"
    return result
  end
  result.installed = true
  result.client_version = marker.client_version
  result.template_version = marker.template_version or settings.extension_version
  result.files_private = is_private_dir(settings.install_dir)
    and is_private_file(index_path) and is_private_file(shared_path)
  result.needs_update = false
  result.update_reason = nil
  if result.template_version ~= settings.extension_version then
    result.needs_update = true
    result.update_reason = "template_version_stale"
  else
    local source_shared = fs.read_file(fs.join(settings.source_dir, "shared.ts"))
    local installed_shared = fs.read_file(shared_path)
    if source_shared and installed_shared and source_shared ~= installed_shared then
      result.needs_update = true
      result.update_reason = "extension_source_changed"
    end
  end
  if not result.files_private then
    result.needs_update = true
    result.update_reason = result.update_reason or "permissions_not_private"
  end
  return result
end

function M.metadata(agent, opts)
  return M.status(agent, opts)
end

local function write_private_file(path, content)
  local fd, err = uv.fs_open(path, "w", 384)
  if not fd then
    return nil, tostring(err or "open_failed")
  end
  local ok, werr = uv.fs_write(fd, content, 0)
  uv.fs_close(fd)
  if not ok then
    return nil, tostring(werr or "write_failed")
  end
  local chmod_ok = uv.fs_chmod(path, 384)
  if not chmod_ok then
    return nil, "chmod_failed"
  end
  return true, nil
end

local function render_source(source, replacements)
  local out = source
  for key, value in pairs(replacements) do
    out = out:gsub(key, function()
      return tostring(value)
    end)
  end
  return out
end

local function hub_control(settings, path, payload, opts, cb)
  if type(opts.hub_control) == "function" then
    return opts.hub_control(settings, path, payload, cb)
  end
  if not settings.enabled then
    return cb({ skipped = true, reason = "disabled" })
  end
  local rec = settings.receiver
  if rec.legacy then
    return cb({ skipped = true, reason = "legacy_mode" })
  end
  if not rec.configured then
    return cb({ skipped = true, reason = rec.state_error or "unconfigured" })
  end
  receiver_manager.inspect({ with_status = false, timeout_ms = 280 }, function(inspect)
    if not inspect or not inspect.verified or not inspect.health then
      return cb({
        skipped = true,
        reason = (inspect and (inspect.reason or inspect.status)) or "hub_unavailable",
      })
    end
    if inspect.health.backend ~= "go" then
      return cb({ error = "active_hub_not_go", backend = inspect.health.backend })
    end
    http.signed_request({
      url = rec.url,
      path = path,
      payload = payload or {},
      role = "control",
      secret = rec.control_token,
      timeout_ms = 2500,
    }, function(res)
      if res.transport_error or res.status ~= 200 or type(res.data) ~= "table" or not res.data.ok then
        return cb({
          error = "hub_control_failed",
          detail = res.transport_error or ("http_" .. tostring(res.status)),
          data = res.data,
        })
      end
      cb({ ok = true, data = res.data })
    end)
  end)
end

-- Immediate revocation for explicit uninstall even when the local cmux
-- integration is disabled: another editor may share the same running Go hub.
-- Only a signed HMAC request (never control token plaintext or prompt text) is
-- sent to the configured loopback state URL; no service is started.
local function hub_revoke(settings, agent, opts, cb)
  if type(opts.hub_control) == "function" then
    return opts.hub_control(settings, "/control/revoke_agent", { agent = agent, disable = true }, cb)
  end
  local rec = settings.receiver
  if rec.legacy then
    return cb({ skipped = true, reason = "legacy_mode" })
  end
  if not rec.configured then
    return cb({ skipped = true, reason = rec.state_error or "unconfigured" })
  end
  local url = rec.url or settings.state_url or (rec.state and rec.state.url)
  local token = rec.control_token
  if type(url) ~= "string" or url == "" or type(token) ~= "string" or token == "" then
    return cb({ skipped = true, reason = "unconfigured" })
  end
  http.signed_request({
    url = url,
    path = "/control/revoke_agent",
    payload = { agent = agent, disable = true },
    role = "control",
    secret = token,
    timeout_ms = 2500,
  }, function(res)
    if res and res.transport_error then
      if res.transport_error == "connect_failed" then
        return cb({ skipped = true, reason = "hub_unavailable", detail = res.transport_error })
      end
      return cb({
        error = "revocation_unconfirmed",
        detail = res.transport_error,
        status = res.status or res.http_status,
      })
    end
    local status = res and (res.status or res.http_status)
    local data = res and res.data
    if status == 200 and type(data) == "table" and data.ok == true then
      return cb({ ok = true, data = data })
    end
    local err = type(data) == "table" and data.error or nil
    if status == 404 or status == 405 or err == "not_found" or err == "unknown_path" then
      return cb({ skipped = true, reason = "active_hub_not_go" })
    end
    return cb({
      error = "hub_control_failed",
      detail = (res and res.transport_error) or ("http_" .. tostring(status)),
      status = status,
      data = data,
    })
  end)
end

function M.install(agent, opts, cb)
  if type(opts) == "function" then
    cb = opts
    opts = {}
  end
  opts = opts or {}
  cb = cb or function() end
  if not M.AGENTS[agent] then
    return cb({ ok = false, error = "invalid_agent" })
  end
  local settings = M.settings(agent, opts)
  local cfg_out = settings.config and settings.config.output or {}
  local ext_cfg = (cfg_out.cmux and cfg_out.cmux.agent_extensions) or {}
  local explicit_dir = opts.extensions_dir or ext_cfg[M.AGENTS[agent].dir_key]
  local shared_env = vim.env.PI_CODING_AGENT_DIR
  if (type(explicit_dir) ~= "string" or explicit_dir == "")
    and type(shared_env) == "string" and shared_env ~= "" then
    return cb({
      ok = false,
      error = "shared_agent_dir_requires_config",
      detail = "PI_CODING_AGENT_DIR is shared by Pi and OMP; set output.cmux.agent_extensions.pi_dir and omp_dir to distinct directories",
    })
  end
  if settings.backend ~= "go" then
    return cb({
      ok = false,
      error = "backend_not_go",
      detail = "output.cmux.claude_receiver.backend must be 'go' for multi-agent extensions",
    })
  end
  if settings.receiver.state_error then
    return cb({
      ok = false,
      error = settings.receiver.state_error,
      detail = settings.receiver.state_reason,
    })
  end
  if not settings.receiver.configured then
    return cb({ ok = false, error = "receiver_unconfigured" })
  end
  local source_dir = settings.source_dir
  local entry_src = fs.read_file(fs.join(source_dir, M.AGENTS[agent].entry))
  local shared_src = fs.read_file(fs.join(source_dir, "shared.ts"))
  if not entry_src or not shared_src then
    return cb({ ok = false, error = "extension_source_missing", detail = source_dir })
  end
  local client_version, verr = detect_cli_version(settings, opts)
  if not client_version then
    return cb({ ok = false, error = verr or "cli_version_unavailable", detail = settings.cli })
  end
  local install_dir = settings.install_dir
  local dir_st = lstat(install_dir)
  if dir_st then
    if dir_st.type == "link" then
      return cb({ ok = false, error = "refusing_to_overwrite_non_owned_directory",
        detail = "install_dir_is_symlink" })
    end
    if dir_st.type ~= "directory" then
      return cb({ ok = false, error = "refusing_to_overwrite_non_owned_directory",
        detail = "install_path_not_directory" })
    end
    local marker, marker_err = read_owned_marker(install_dir, agent)
    if not marker then
      return cb({ ok = false, error = "refusing_to_overwrite_non_owned_directory",
        detail = marker_err })
    end
  end
  -- Reuse an existing agent secret on update so re-running the installer
  -- (from Neovim or scripts/install-receiver-plugins.sh) does not rotate
  -- credentials or invalidate a live client needlessly.
  local setup = run_setup_agent(settings, "ensure", opts)
  if not setup.ok then
    return cb({ ok = false, error = setup.error or "setup_agent_failed", detail = setup.detail })
  end
  local secret = setup.secret
  if type(secret) ~= "string" or secret == "" then
    return cb({ ok = false, error = "setup_agent_missing_secret" })
  end
  local hub_url = setup.url or settings.state_url or settings.receiver.url
  if type(hub_url) ~= "string" or hub_url == "" then
    return cb({ ok = false, error = "missing_hub_url" })
  end
  local rendered = render_source(entry_src, {
    __S2T_HUB_URL__ = hub_url,
    __S2T_AGENT_SECRET__ = secret,
    __S2T_CLIENT_VERSION__ = client_version,
    __S2T_EXTENSION_VERSION__ = settings.extension_version,
  })
  if rendered:find("__S2T_", 1, true) then
    return cb({ ok = false, error = "template_placeholder_unreplaced" })
  end
  local ctrl = settings.receiver.control_token
  local boot = settings.receiver.bootstrap_token
  if (type(ctrl) == "string" and #ctrl >= 8 and rendered:find(ctrl, 1, true))
    or (type(boot) == "string" and #boot >= 8 and rendered:find(boot, 1, true)) then
    return cb({ ok = false, error = "secret_isolation_violation" })
  end
  local parent = vim.fn.fnamemodify(install_dir, ":h")
  vim.fn.mkdir(parent, "p")
  vim.fn.mkdir(install_dir, "p")
  pcall(uv.fs_chmod, install_dir, 448) -- 0700
  local ok_index, err_index = write_private_file(fs.join(install_dir, "index.ts"), rendered)
  if not ok_index then
    return cb({ ok = false, error = "write_failed", detail = err_index })
  end
  local ok_shared, err_shared = write_private_file(fs.join(install_dir, "shared.ts"), shared_src)
  if not ok_shared then
    return cb({ ok = false, error = "write_failed", detail = err_shared })
  end
  local marker = {
    owned_by = "s2t-nvim",
    agent = agent,
    template_version = settings.extension_version,
    client_version = client_version,
    installed_at = os.time(),
  }
  local ok_marker, err_marker = write_private_file(fs.join(install_dir, ".s2t-install.json"),
    vim.json.encode(marker) .. "\n")
  if not ok_marker then
    return cb({ ok = false, error = "write_failed", detail = err_marker })
  end
  if not is_private_dir(install_dir) then
    return cb({ ok = false, error = "permissions_not_private" })
  end
  hub_control(settings, "/control/enable_agent", { agent = agent }, opts, function(hub_res)
    local result = {
      ok = true,
      agent = agent,
      label = settings.label,
      install_dir = install_dir,
      client_version = client_version,
      template_version = settings.extension_version,
      hub = hub_res,
    }
    if hub_res and hub_res.error then
      result.warning = hub_res.error
      result.hub_error = hub_res.detail or hub_res.error
    end
    cb(result)
  end)
end

local auto_refresh_running = false

--- Refresh owned Pi/OMP extension copies when their template or shared source
--- is stale. Never auto-installs a missing extension or touches non-owned dirs.
function M.auto_refresh(opts, cb)
  if type(opts) == "function" then
    cb = opts
    opts = {}
  end
  opts = opts or {}
  cb = cb or function() end
  if auto_refresh_running then
    return cb({ ok = true, skipped = true, reason = "refresh_in_progress", updated = {}, results = {} })
  end
  auto_refresh_running = true
  local agents = opts.agents or { "pi", "omp" }
  local results = {}
  local updated = {}
  local index = 0

  local function finish()
    auto_refresh_running = false
    cb({ ok = true, updated = updated, results = results })
  end

  local function step()
    index = index + 1
    local agent = agents[index]
    if not agent then
      return finish()
    end
    local ok_settings, settings = pcall(M.settings, agent, opts)
    if not ok_settings or settings.backend ~= "go"
      or not settings.receiver.configured then
      results[#results + 1] = { agent = agent, skipped = true, reason = "receiver_unavailable" }
      return step()
    end
    local st = M.status(agent, opts)
    if not st.installed then
      results[#results + 1] = { agent = agent, skipped = true, reason = st.reason or "not_installed" }
      return step()
    end
    if not st.owned then
      results[#results + 1] = { agent = agent, skipped = true, reason = st.reason or "not_owned" }
      return step()
    end
    if not st.needs_update then
      results[#results + 1] = { agent = agent, skipped = true, reason = "up_to_date" }
      return step()
    end
    M.install(agent, opts, function(res)
      if res and res.ok then
        updated[#updated + 1] = {
          agent = agent,
          label = st.label or agent,
          template_version = res.template_version,
        }
        results[#results + 1] = { agent = agent, updated = true, result = res }
      else
        results[#results + 1] = {
          agent = agent,
          updated = false,
          error = (res and res.error) or "install_failed",
          detail = res and res.detail or nil,
        }
      end
      step()
    end)
  end

  step()
end

function M.uninstall(agent, opts, cb)
  if type(opts) == "function" then
    cb = opts
    opts = {}
  end
  opts = opts or {}
  cb = cb or function() end
  if not M.AGENTS[agent] then
    return cb({ ok = false, error = "invalid_agent" })
  end
  local settings = M.settings(agent, opts)
  local status = M.status(agent, opts)
  local dir_st = lstat(settings.install_dir)
  if not dir_st then
    return cb({ ok = false, error = "not_installed" })
  end
  if dir_st.type == "link" then
    return cb({ ok = false, error = "refusing_to_remove_non_owned_directory",
      detail = "install_dir_is_symlink" })
  end
  if dir_st.type ~= "directory" then
    return cb({ ok = false, error = "refusing_to_remove_non_owned_directory",
      detail = "install_path_not_directory" })
  end
  if not status.owned then
    return cb({ ok = false, error = "refusing_to_remove_non_owned_directory",
      detail = status.reason or "not_owned" })
  end
  local function remove_files_and_secret(revoke_info)
    local ok_rm = vim.fn.delete(settings.install_dir, "rf")
    if ok_rm ~= 0 then
      return cb({ ok = false, error = "remove_failed", detail = settings.install_dir })
    end
    local secret_removed = false
    local secret_error = nil
    local rm = run_setup_agent(settings, "remove", opts)
    if rm.ok then
      secret_removed = true
    else
      secret_error = rm.error or "setup_agent_failed"
    end
    cb({
      ok = true,
      agent = agent,
      label = settings.label,
      removed = true,
      secret_removed = secret_removed,
      secret_error = secret_error,
      hub = revoke_info,
    })
  end
  hub_revoke(settings, agent, opts, function(res)
    if res and res.error and res.error ~= "hub_unavailable" and res.error ~= "active_hub_not_go" then
      return cb({ ok = false, error = "revoke_failed", detail = res.detail or res.error, hub = res })
    end
    remove_files_and_secret(res)
  end)
end

function M.echo_result(result)
  local lines = {}
  if not result or not result.ok then
    lines[#lines + 1] = "S2T 扩展操作失败："
      .. tostring((result and (result.error or result.detail)) or "unknown_error")
    if result and result.detail and result.detail ~= result.error then
      lines[#lines + 1] = "详情：" .. tostring(result.detail)
    end
    echo_lines(lines)
    return
  end
  if result.removed then
    lines[#lines + 1] = string.format("%s 接收扩展已停用并移除：%s",
      tostring(result.label or result.agent), tostring(result.agent))
    if result.secret_error then
      lines[#lines + 1] = "凭据清理警告：" .. tostring(result.secret_error)
    else
      lines[#lines + 1] = "安装密钥已从状态文件移除；Claude 凭据保持不变。"
    end
    if result.hub and result.hub.skipped then
      lines[#lines + 1] = "当前 Hub 未运行（" .. tostring(result.hub.reason) .. "），下次启动将不加载该扩展密钥。"
    end
    echo_lines(lines)
    return
  end
  lines[#lines + 1] = string.format("%s 接收扩展已安装：client=%s template=%s",
    tostring(result.label or result.agent), tostring(result.client_version),
    tostring(result.template_version))
  lines[#lines + 1] = "安装目录：" .. tostring(result.install_dir) .. "（目录 0700 / 文件 0600）"
  if result.warning then
    lines[#lines + 1] = "Hub 刷新警告：" .. tostring(result.warning)
      .. (result.hub_error and (" / " .. tostring(result.hub_error)) or "")
      .. "；重启 Go Hub 后生效。"
  elseif result.hub and result.hub.ok then
    lines[#lines + 1] = "Hub 已加载该扩展的安装密钥；重启或新开目标会话后即可在 :S2TTarget 选择。"
  else
    lines[#lines + 1] = "Hub 未运行；下次启动 Go Hub 时会读取该扩展密钥。"
  end
  echo_lines(lines)
end

function M.command(agent, action, opts)
  local fn = action == "uninstall" and M.uninstall or M.install
  fn(agent, opts or {}, function(result)
    M.echo_result(result)
  end)
end

return M
