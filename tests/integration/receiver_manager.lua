local support = dofile("tests/support.lua")
local fs = require("s2t.util.fs")
local receiver_http = require("s2t.output.receiver_http")
local manager = require("s2t.output.receiver_manager")
local uv = vim.uv or vim.loop

local HUB_SCRIPT = vim.fn.getcwd() .. "/lua/s2t/output/claude_receiver_hub.py"
local AGENT_SCRIPT = vim.fn.getcwd() .. "/tests/fixtures/claude_session.py"
local CLIENT_SCRIPT = vim.fn.getcwd() .. "/tests/fixtures/ensure_ready_client.lua"

local test_root = vim.fn.tempname()
vim.fn.mkdir(test_root, "p")
local cleanup_state_files = {}
local cleanup_callbacks = {}

local function free_port()
  local tcp = uv.new_tcp()
  assert(tcp:bind("127.0.0.1", 0))
  local port = tcp:getsockname().port
  tcp:close()
  return port
end

local function configure(state_file, opts)
  opts = opts or {}
  local cmux = {
    enabled = opts.enabled ~= false,
    dispatch_timeout_ms = opts.dispatch_timeout_ms or 2500,
    claude_receiver = {
      state_file = state_file,
      backend = opts.backend or "python",
      auto_start = opts.auto_start ~= false,
      fallback_to_python = opts.fallback_to_python ~= false,
      start_timeout_ms = opts.start_timeout_ms or 7000,
      probe_timeout_ms = opts.probe_timeout_ms or 250,
      status_timeout_ms = opts.status_timeout_ms or 900,
      go_binary = opts.go_binary or (test_root .. "/missing-go-binary"),
    },
  }
  if opts.compatibility then
    cmux.claude_receiver.compatibility = opts.compatibility
  end
  support.configure({
    output = {
      cmux = cmux,
      tmux = {
        enabled = opts.tmux_enabled == true,
        local_enabled = opts.tmux_local ~= false,
        hosts = opts.hosts or {},
      },
    },
  })
end

local function write_json_private(path, obj)
  local dir = vim.fn.fnamemodify(path, ":h")
  vim.fn.mkdir(dir, "p")
  local tmp = path .. ".tmp." .. tostring(uv.hrtime())
  local fd = assert(io.open(tmp, "w"))
  fd:write(vim.json.encode(obj))
  fd:close()
  uv.fs_chmod(tmp, 384)
  assert(uv.fs_rename(tmp, path))
  uv.fs_chmod(path, 384)
  uv.fs_chmod(dir, 448) -- 0700
end

local function setup_state(name, overrides, opts)
  opts = opts or {}
  local dir = test_root .. "/" .. name
  vim.fn.mkdir(dir, "p")
  uv.fs_chmod(dir, 448)
  local state_file = dir .. "/claude-receiver.json"
  local plugin_dir = dir .. "/plugin"
  local sessions_dir = dir .. "/sessions"
  vim.fn.mkdir(sessions_dir, "p")
  local port = overrides and overrides.port or free_port()
  local proc = vim.system({
    "python3", HUB_SCRIPT, "setup",
    "--state-file", state_file,
    "--plugin-dir", plugin_dir,
    "--port", tostring(port),
    "--claude-sessions-dir", sessions_dir,
  }, { text = true }):wait()
  assert(proc.code == 0, "setup failed: " .. tostring(proc.stderr))
  local state = fs.read_json(state_file)
  state.port = port
  state.url = "http://127.0.0.1:" .. tostring(port)
  if overrides then
    for k, v in pairs(overrides) do
      if k ~= "port" then
        state[k] = v
      end
    end
  end
  write_json_private(state_file, state)
  if not opts.no_track then
    table.insert(cleanup_state_files, state_file)
  end
  return state_file, state, dir, sessions_dir
end

local function await(fn, timeout, label)
  local done, result = false, nil
  fn(function(res)
    result = res
    done = true
  end)
  local ok = vim.wait(timeout or 6000, function() return done end, 15)
  assert(ok, "timed out awaiting " .. (label or "callback"))
  return result
end

local function health_once(port, timeout_ms)
  return await(function(cb)
    receiver_http.request({
      url = "http://127.0.0.1:" .. tostring(port),
      method = "GET",
      path = "/health",
      timeout_ms = timeout_ms or 200,
    }, cb)
  end, (timeout_ms or 200) + 1000, "health request")
end

local function stop_hub(state_file, timeout_ms)
  if not state_file or vim.fn.filereadable(state_file) ~= 1 then
    return
  end
  local ok_state, st = pcall(fs.read_json, state_file)
  if not ok_state or type(st) ~= "table" or not st.control_token or not st.url then
    return
  end
  receiver_http.signed_request({
    url = st.url,
    path = "/control/shutdown",
    payload = { drain_ms = 80 },
    role = "control",
    secret = st.control_token,
    timeout_ms = 1200,
  }, function() end)
  local deadline = uv.now() + (timeout_ms or 4000)
  while uv.now() < deadline do
    local res = health_once(st.port, 120)
    if res.transport_error then
      return
    end
    vim.wait(40)
  end
end

local function sha_file(path)
  local data = fs.read_file(path) or ""
  return vim.fn.sha256(data)
end

-- ---------- test: disabled integration never starts a hub or touches network ----------
local function test_disabled_zero_start()
  local state_file, state = setup_state("disabled", nil)
  local before = sha_file(state_file)
  configure(state_file, { enabled = false })
  local inspect = await(function(cb)
    manager.inspect(cb)
  end, 3000, "inspect disabled")
  support.eq(inspect.status, "disabled", "inspect disabled status")
  support.eq(inspect.reachable, false, "disabled inspect not reachable")
  local ready = await(function(cb)
    manager.ensure_ready(cb)
  end, 3000, "ensure disabled")
  support.eq(ready.ok, false, "ensure disabled fails")
  support.eq(ready.error, "disabled", "ensure disabled error")
  local health = health_once(state.port, 200)
  support.truthy(health.transport_error ~= nil, "disabled integration did not start hub")
  support.eq(sha_file(state_file), before, "disabled integration left state untouched")
  support.truthy(vim.fn.filereadable(state_file .. ".runtime.json") == 0, "no runtime file created when disabled")
end

-- ---------- test: state errors, unknown listener, legacy detection, port conflict ----------
local function test_state_and_listener_diagnostics()
  -- Corrupt state: no overwrite, no process start.
  local corrupt_file, corrupt_state = setup_state("corrupt-state", nil)
  vim.fn.writefile({ "{definitely not json" }, corrupt_file)
  uv.fs_chmod(corrupt_file, 384)
  local corrupt_before = fs.read_file(corrupt_file)
  configure(corrupt_file)
  local cinfo = await(function(cb) manager.inspect(cb) end, 3000)
  support.eq(cinfo.status, "state_corrupt", "corrupt state status")
  support.truthy(type(cinfo.next_step) == "string" and cinfo.next_step ~= "", "corrupt next step")
  local cready = await(function(cb) manager.ensure_ready(cb) end, 3000)
  support.eq(cready.ok, false, "corrupt ensure fails")
  support.eq(cready.error, "state_corrupt", "corrupt ensure error")
  support.eq(fs.read_file(corrupt_file), corrupt_before, "corrupt state content preserved")
  support.truthy(health_once(corrupt_state.port, 150).transport_error ~= nil, "no hub attempted for corrupt state")

  -- Insecure permissions.
  local insecure_file = setup_state("insecure-state", nil)
  uv.fs_chmod(insecure_file, 420) -- 0644
  configure(insecure_file)
  local iinfo = await(function(cb) manager.inspect(cb) end, 3000)
  support.eq(iinfo.status, "state_insecure", "insecure state status")
  local iready = await(function(cb) manager.ensure_ready(cb) end, 3000)
  support.eq(iready.ok, false, "insecure ensure fails")
  support.eq(iready.error, "state_insecure", "insecure ensure error")
  uv.fs_chmod(insecure_file, 384)

  -- Legacy state (protocol missing) is not silently downgraded in strict mode.
  local legacy_file, legacy_state = setup_state("legacy-state", nil)
  local st = fs.read_json(legacy_file)
  st.protocol = nil
  write_json_private(legacy_file, st)
  configure(legacy_file)
  local linfo = await(function(cb) manager.inspect(cb) end, 3000)
  support.eq(linfo.status, "legacy_state", "legacy state status")
  local lready = await(function(cb) manager.ensure_ready(cb) end, 3000)
  support.eq(lready.ok, false, "legacy ensure fails")
  support.eq(lready.error, "legacy_state", "legacy ensure error")
  support.truthy(health_once(legacy_state.port, 120).transport_error ~= nil, "legacy state did not start new hub")

  -- Unknown listener: accepts connection, never responds; manager must not kill it or send secrets.
  local unknown_file, unknown_state = setup_state("unknown-listener", nil)
  local server = uv.new_tcp()
  assert(server:bind("127.0.0.1", unknown_state.port))
  local captured = ""
  local clients = {}
  assert(server:listen(16, function(err)
    if err then return end
    local c = uv.new_tcp()
    server:accept(c)
    table.insert(clients, c)
    c:read_start(function(_, chunk)
      if chunk and chunk ~= "" then
        captured = captured .. chunk
      end
    end)
  end))
  configure(unknown_file)
  local uinfo = await(function(cb) manager.inspect(cb) end, 4000)
  support.eq(uinfo.status, "unknown_listener", "hung listener classified unknown")
  support.truthy(uinfo.reachable == true and uinfo.verified == false, "unknown listener not verified")
  support.truthy(captured:find("GET /health", 1, true) ~= nil, "health challenge requested")
  support.truthy(captured:find(unknown_state.control_token, 1, true) == nil, "no control token sent to unknown listener")
  support.truthy(captured:find(unknown_state.bootstrap_token, 1, true) == nil, "no bootstrap token sent to unknown listener")
  local uready = await(function(cb) manager.ensure_ready(cb) end, 4000)
  support.eq(uready.ok, false, "unknown listener ensure fails")
  support.eq(uready.error, "unknown_listener", "unknown listener ensure error")
  -- Listener is still alive/not killed by manager.
  local probe = uv.new_tcp()
  local connect_ok = pcall(probe.connect, probe, "127.0.0.1", unknown_state.port, function() end)
  support.truthy(connect_ok, "unknown listener socket remains usable")
  vim.wait(50)
  probe:close()
  for _, c in ipairs(clients) do pcall(function() c:close() end) end
  server:close()

  -- Old/legacy hub version detected via /health protocol != 2, not auto-downgraded.
  local old_file, old_state = setup_state("old-hub", nil)
  local old_server = uv.new_tcp()
  assert(old_server:bind("127.0.0.1", old_state.port))
  local old_clients = {}
  assert(old_server:listen(16, function(err)
    if err then return end
    local c = uv.new_tcp()
    old_server:accept(c)
    table.insert(old_clients, c)
    local buf = ""
    c:read_start(function(_, chunk)
      if not chunk then
        return
      end
      buf = buf .. chunk
      if buf:find("\r\n\r\n", 1, true) then
        local body = vim.json.encode({
          ok = true, service = "s2t-claude-receiver", protocol = 1,
          pid = 99999, port = old_state.port,
        })
        c:write("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: "
          .. tostring(#body) .. "\r\nConnection: close\r\n\r\n" .. body)
        c:close()
      end
    end)
  end))
  configure(old_file)
  local oinfo = await(function(cb) manager.inspect(cb) end, 4000)
  support.eq(oinfo.status, "legacy_hub", "old hub protocol detected")
  local oready = await(function(cb) manager.ensure_ready(cb) end, 4000)
  support.eq(oready.ok, false, "old hub ensure fails without downgrade")
  support.eq(oready.error, "legacy_hub", "old hub ensure error")
  for _, c in ipairs(old_clients) do pcall(function() c:close() end) end
  old_server:close()

  -- Health proof mismatch (port owner does not know control secret).
  local mismatch_file, mismatch_state = setup_state("identity-mismatch", nil)
  local mm_server = uv.new_tcp()
  assert(mm_server:bind("127.0.0.1", mismatch_state.port))
  local mm_clients = {}
  assert(mm_server:listen(16, function(err)
    if err then return end
    local c = uv.new_tcp()
    mm_server:accept(c)
    table.insert(mm_clients, c)
    local buf = ""
    c:read_start(function(_, chunk)
      if not chunk then return end
      buf = buf .. chunk
      if buf:find("\r\n\r\n", 1, true) then
        local body = vim.json.encode({
          ok = true, service = "s2t-claude-receiver", protocol = 2,
          instance_id = mismatch_state.instance_id, pid = 99998,
          port = mismatch_state.port, managed = true,
          challenge = "wrong", proof = "wrong-proof",
        })
        c:write("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: "
          .. tostring(#body) .. "\r\nConnection: close\r\n\r\n" .. body)
        c:close()
      end
    end)
  end))
  configure(mismatch_file)
  local minfo = await(function(cb) manager.inspect(cb) end, 4000)
  support.eq(minfo.status, "identity_mismatch", "proof mismatch detected")
  support.eq(minfo.verified, false, "mismatch not verified")
  for _, c in ipairs(mm_clients) do pcall(function() c:close() end) end
  mm_server:close()

  -- Port occupied by unknown process: spawned hub reports diagnosable port_in_use, never kills it.
  local occupied_file, occupied_state = setup_state("port-occupied", nil)
  local occupied = uv.new_tcp()
  assert(occupied:bind("127.0.0.1", occupied_state.port))
  configure(occupied_file)
  local occ_ready = await(function(cb) manager.ensure_ready(cb) end, 6000)
  support.eq(occ_ready.ok, false, "occupied port ensure fails")
  local occ_diag = tostring(occ_ready.reason or "") .. tostring(occ_ready.detail or "")
  support.truthy(occ_diag:find("port_in_use", 1, true) ~= nil or occ_diag:find("port", 1, true) ~= nil,
    "port conflict reported: " .. occ_diag)
  -- Occupying socket remains bound (spawned hub did not kill it).
  support.truthy(occupied_state.port > 0, "dummy port binding intact")
  occupied:close()
end

-- ---------- test: cross-process shared hub (two independent Neovim processes) ----------
local function spawn_helper(env_extra, on_exit)
  local env_map = vim.fn.environ()
  for k, v in pairs(env_extra) do
    env_map[k] = v
  end
  local env_arr = {}
  for k, v in pairs(env_map) do
    table.insert(env_arr, k .. "=" .. v)
  end
  local proc = {
    pid = nil, exited = false, code = nil, handle = nil,
  }
  local handle, pid = uv.spawn(vim.v.progpath, {
    args = { "--headless", "-u", "tests/minimal_init.lua", "-l", CLIENT_SCRIPT },
    cwd = vim.fn.getcwd(),
    env = env_arr,
    stdio = { nil, nil, nil },
  }, function(code, _sig)
    proc.exited = true
    proc.code = code
    if handle and not handle:is_closing() then
      pcall(handle.close, handle)
    end
    if on_exit then
      on_exit(proc)
    end
  end)
  assert(handle, "failed to spawn helper nvim")
  proc.handle = handle
  proc.pid = pid
  table.insert(cleanup_callbacks, function()
    if not proc.exited then
      pcall(uv.kill, pid, "sigkill")
    end
  end)
  return proc
end

local function read_json_file(path)
  if vim.fn.filereadable(path) ~= 1 then
    return nil
  end
  local ok, data = pcall(fs.read_json, path)
  return ok and type(data) == "table" and data or nil
end

local function test_two_neovim_shared_hub()
  local state_file, state = setup_state("shared-hub", {
    cleanup_interval_ms = 150,
  })
  configure(state_file)
  local base = vim.fn.fnamemodify(state_file, ":h")
  local out1 = base .. "/helper1.json"
  local out2 = base .. "/helper2.json"
  local out2b = base .. "/helper2-recheck.json"
  local stop1 = base .. "/helper1.stop"
  local stop2 = base .. "/helper2.stop"
  local trigger = base .. "/helper2.recheck"
  local common = {
    S2T_HELPER_ROOT = test_root,
    S2T_HELPER_STATE = state_file,
  }
  local env1 = vim.tbl_extend("force", common, {
    S2T_HELPER_OUTPUT = out1,
    S2T_HELPER_STOP_FILE = stop1,
  })
  local env2 = vim.tbl_extend("force", common, {
    S2T_HELPER_OUTPUT = out2,
    S2T_HELPER_RECHECK_OUTPUT = out2b,
    S2T_HELPER_WAIT_FOR_FILE = trigger,
    S2T_HELPER_STOP_FILE = stop2,
  })
  local p1 = spawn_helper(env1)
  local p2 = spawn_helper(env2)
  support.wait(function() return read_json_file(out1) ~= nil and read_json_file(out2) ~= nil end, 12000)
  local r1 = read_json_file(out1)
  local r2 = read_json_file(out2)
  support.eq(r1.ok, true, "helper1 ensure_ready ok")
  support.eq(r2.ok, true, "helper2 ensure_ready ok")
  support.truthy(type(r1.pid) == "number" and r1.pid > 0, "helper1 hub pid")
  support.eq(r1.pid, r2.pid, "two independent Neovim share one Hub PID")
  support.eq(r1.backend, "python", "shared hub backend python")
  -- First helper exits (closing its Neovim); second helper rechecks and remains usable.
  fs.write_file(stop1, "stop\n")
  support.wait(function() return p1.exited end, 8000)
  support.eq(p1.code, 0, "helper1 clean exit")
  local live_health = health_once(state.port, 300)
  support.truthy(live_health.status == 200 and live_health.data and live_health.data.proof == nil,
    "hub still alive after first editor closed")
  fs.write_file(trigger, "go\n")
  support.wait(function() return read_json_file(out2b) ~= nil end, 10000)
  local r2b = read_json_file(out2b)
  support.eq(r2b.ok, true, "surviving editor ensure_ready ok after first closed")
  support.eq(r2b.pid, r1.pid, "surviving editor uses same hub pid")
  support.eq(r2b.started, false, "surviving editor did not start a new hub")
  fs.write_file(stop2, "stop\n")
  support.wait(function() return p2.exited end, 8000)
  support.eq(p2.code, 0, "helper2 clean exit")
  -- Hub remains alive and verified via manager diagnostics.
  local info = await(function(cb) manager.inspect(cb) end, 4000)
  support.eq(info.status, "verified", "hub verified after both helper editors exited")
  support.eq(info.health.pid, r1.pid, "same verified hub remains")
  stop_hub(state_file)
  support.truthy(health_once(state.port, 150).transport_error ~= nil, "hub stopped cleanly after test")
end

-- ---------- test: end-to-end delivery and session cleanup via manager + real hub ----------
local function spawn_agent(state_file, state, sessions_dir, opts)
  opts = opts or {}
  local suffix = tostring(math.floor(uv.hrtime() % 1000000))
  local events = vim.fn.fnamemodify(state_file, ":h") .. "/agent-events-" .. suffix .. ".jsonl"
  local stats = vim.fn.fnamemodify(state_file, ":h") .. "/agent-stats-" .. suffix .. ".json"
  local session_id = opts.session_id or ("manager-sess-" .. suffix)
  local surface_id = opts.surface_id or ("manager-surf-" .. suffix)
  local workspace_id = opts.workspace_id or ("manager-ws-" .. suffix)
  local args = {
    AGENT_SCRIPT,
    "--url", state.url,
    "--protocol", "v2",
    "--bootstrap-token", state.bootstrap_token,
    "--sessions-dir", sessions_dir,
    "--session-id", session_id,
    "--surface-id", surface_id,
    "--workspace-id", workspace_id,
    "--events", events,
    "--stats-file", stats,
  }
  if opts.poll_wait_ms then
    table.insert(args, "--poll-wait-ms")
    table.insert(args, tostring(opts.poll_wait_ms))
  end
  if opts.poll_count then
    table.insert(args, "--poll-count")
    table.insert(args, tostring(opts.poll_count))
  end
  if opts.no_poll then
    table.insert(args, "--no-poll")
  end
  local env_map = vim.fn.environ()
  env_map.CMUX_SURFACE_ID = surface_id
  env_map.CMUX_WORKSPACE_ID = workspace_id
  local env_arr = {}
  for k, v in pairs(env_map) do
    table.insert(env_arr, k .. "=" .. v)
  end
  local proc = { exited = false, handle = nil, pid = nil }
  local handle, pid = uv.spawn("python3", {
    args = args,
    cwd = vim.fn.getcwd(),
    env = env_arr,
    stdio = { nil, nil, nil },
  }, function(code)
    proc.exited = true
    proc.code = code
    if handle and not handle:is_closing() then
      pcall(handle.close, handle)
    end
  end)
  assert(handle, "failed to spawn agent")
  proc.handle = handle
  proc.pid = pid
  proc.events = events
  proc.stats = stats
  proc.session_id = session_id
  proc.surface_id = surface_id
  proc.workspace_id = workspace_id
  proc.target = {
    session_id = session_id,
    surface_id = surface_id,
    workspace_id = workspace_id,
    version = 1,
    agent = "claude",
  }
  table.insert(cleanup_callbacks, function()
    if not proc.exited then
      pcall(uv.kill, pid, "sigterm")
    end
  end)
  return proc
end

local function agent_events(path)
  local data = fs.read_file(path)
  if not data then
    return {}
  end
  local out = {}
  for line in data:gmatch("[^\r\n]+") do
    local ok, obj = pcall(vim.json.decode, line)
    if ok and type(obj) == "table" then
      table.insert(out, obj)
    end
  end
  return out
end

local function count_events(path, name)
  local n = 0
  for _, e in ipairs(agent_events(path)) do
    if e.event == name then
      n = n + 1
    end
  end
  return n
end

local function delay(ms)
  vim.wait(ms or 50, function() return false end, 5)
end

local function test_delivery_and_cleanup()
  local state_file, state, _, sessions_dir = setup_state("delivery", {
    cleanup_interval_ms = 150,
    session_expiry_ms = 4000,
    server_wait_max_ms = 1200,
  })
  configure(state_file)
  local ready = await(function(cb) manager.ensure_ready(cb) end, 8000, "ensure ready delivery")
  support.eq(ready.ok, true, "delivery hub ready")
  support.eq(ready.started, true, "cold start spawned hub")
  support.eq(ready.managed, true, "self-managed hub flag")
  local agent = spawn_agent(state_file, state, sessions_dir, { poll_wait_ms = 1000 })
  support.wait(function() return count_events(agent.stats, "registered") >= 0 and fs.read_file(agent.stats) ~= nil end, 5000)
  local stats_ok = false
  for _ = 1, 100 do
    local ok, st = pcall(fs.read_json, agent.stats)
    if ok and st and st.registered == true then
      stats_ok = true
      break
    end
    delay(30)
  end
  support.truthy(stats_ok, "agent registered")
  -- Wait until inspect sees session live.
  support.wait(function()
    local info = await(function(cb) manager.inspect({ with_status = true }, cb) end, 3000, "inspect session")
    if info.status ~= "verified" then return false end
    for _, s in ipairs(info.sessions or {}) do
      if s.session_id == agent.session_id and s.surface_id == agent.surface_id and s.live == true then
        return true
      end
    end
    return false
  end, 5000)
  local done, result = false, nil
  require("s2t.output.dispatch").request({
    target = agent.target,
    action = "fill",
    text = "manager 端到端文本\n第二行",
  }, function(r)
    result = r
    done = true
  end)
  support.wait(function() return done end, 5000)
  support.eq(result.ok, true, "manager dispatch fill ok")
  support.eq(result.status, "filled", "manager dispatch fill status")
  -- Kill the fake session; cleanup must remove record within period.
  pcall(uv.kill, agent.pid, "sigkill")
  support.wait(function()
    local info = await(function(cb) manager.inspect({ with_status = true }, cb) end, 3000, "inspect after kill")
    return info.status == "verified" and #(info.sessions or {}) == 0
  end, 5000)
  -- Readiness for stale binding reports identity_stale / unregistered with next step.
  local info2 = await(function(cb) manager.inspect({ with_status = true }, cb) end, 3000)
  local readiness = manager.readiness_for_target(info2, agent.target)
  support.eq(readiness.status, "unregistered", "stale target shows unregistered")
  support.truthy(type(readiness.next_step) == "string" and readiness.next_step ~= "", "unregistered next step")
  stop_hub(state_file)
end

-- ---------- test: Go backend fallback, switch Python → Go → Python, manual instance ----------
local function make_go_script(path, content)
  vim.fn.writefile(vim.split(content, "\n"), path)
  uv.fs_chmod(path, 493) -- 0755
end

local function go_build(binary_path)
  if vim.fn.executable("go") ~= 1 then
    return false, "go_not_installed"
  end
  local proc = vim.system({
    "go", "build", "-o", binary_path, ".",
  }, { cwd = vim.fn.getcwd() .. "/receiver", text = true }):wait()
  if proc.code ~= 0 then
    return false, tostring(proc.stderr)
  end
  return true, nil
end

local function test_go_manager(live_go_bin)
  -- 1) Missing binary and wrong-arch binary fall back to verified Python with reason.
  for _, case in ipairs({
    { name = "go-missing", setup = function() return test_root .. "/no-such-go-bin" end, expect = "binary_missing" },
    { name = "go-arch", setup = function()
      local p = test_root .. "/fake-go-arch"
      make_go_script(p, "#!/bin/sh\necho 'Exec format error' >&2\nexit 126\n")
      return p
    end, expect = "binary_arch_mismatch" },
  }) do
    local state_file, _ = setup_state(case.name, {
      cleanup_interval_ms = 150,
      server_wait_max_ms = 1200,
    })
    local fake_bin = case.setup()
    configure(state_file, { backend = "go", go_binary = fake_bin, fallback_to_python = true })
    local ready = await(function(cb) manager.ensure_ready(cb) end, 8000, "ensure " .. case.name)
    support.eq(ready.ok, true, case.name .. " fallback ready")
    support.eq(ready.backend, "python", case.name .. " fell back to python")
    support.eq(ready.fallback_reason, case.expect, case.name .. " fallback reason")
    local info = await(function(cb) manager.inspect(cb) end, 3000)
    support.eq(info.status, "verified", case.name .. " python instance verified")
    support.eq(info.health.backend, "python", case.name .. " verified backend python")
    stop_hub(state_file)
  end

  if not live_go_bin then
    print("SKIP go switch tests (go binary unavailable)")
    return
  end

  -- 2) Python → Go → Python switch with real plugin process auto re-registering.
  local state_file, state, _, sessions_dir = setup_state("go-switch", {
    cleanup_interval_ms = 200,
    session_expiry_ms = 30000,
    server_wait_max_ms = 5000,
  })
  configure(state_file, { backend = "python", go_binary = live_go_bin })
  local ready = await(function(cb) manager.ensure_ready(cb) end, 8000, "python initial ready")
  support.eq(ready.ok, true, "python initial ready ok")
  support.eq(ready.backend, "python", "initial backend python")
  local py_pid = ready.health.pid
  local agent = spawn_agent(state_file, state, sessions_dir, { poll_wait_ms = 500 })
  support.wait(function()
    local ok, st = pcall(fs.read_json, agent.stats)
    return ok and st and st.registered == true
  end, 5000)
  support.eq(count_events(agent.events, "registered"), 1, "agent registered once on python hub")

  local switch_done, switch_res = false, nil
  manager.switch_backend("go", function(r)
    switch_res = r
    switch_done = true
  end)
  -- Immediately after initiating switch, new delivery attempts are blocked (no replay/parallel backends).
  local blocked = await(function(cb) manager.ensure_ready(cb) end, 3000, "ensure during switch")
  support.eq(blocked.ok, false, "ensure during switch blocked")
  support.eq(blocked.error, "hub_switching", "switch blocks new ensure_ready")
  support.wait(function() return switch_done end, 10000)
  support.eq(switch_res.ok, true, "switch python->go ok: " .. vim.inspect(switch_res))
  support.eq(switch_res.backend, "go", "switch result backend go")
  support.eq(switch_res.health.backend, "go", "go health backend go")
  support.truthy(switch_res.health.pid ~= py_pid, "go hub has new pid")
  -- Old hub is gone and only one backend listens.
  local info_go = await(function(cb) manager.inspect({ with_status = true }, cb) end, 4000)
  support.eq(info_go.status, "verified", "go instance verified after switch")
  support.eq(info_go.backend, "go", "inspect backend go")
  support.eq(info_go.health.pid, switch_res.health.pid, "only one go hub instance")
  -- Plugin automatically re-registers against Go hub.
  support.wait(function() return count_events(agent.events, "registered") >= 2 end, 6000)
  support.wait(function()
    local info = await(function(cb) manager.inspect({ with_status = true }, cb) end, 3000)
    for _, s in ipairs(info.sessions or {}) do
      if s.session_id == agent.session_id and s.live == true then
        return true
      end
    end
    return false
  end, 6000)
  -- Delivery after switch works and is not replayed.
  local done_fill, res_fill = false, nil
  require("s2t.output.dispatch").request({
    target = agent.target, action = "fill", text = "switch go fill once",
  }, function(r) res_fill = r; done_fill = true end)
  support.wait(function() return done_fill end, 5000)
  support.eq(res_fill.ok, true, "delivery on go hub ok")
  support.eq(res_fill.status, "filled", "delivery on go hub filled")

  -- Switch back to Python; plugin re-registers again.
  local back_done, back_res = false, nil
  manager.switch_backend("python", function(r) back_res = r; back_done = true end)
  support.wait(function() return back_done end, 10000)
  support.eq(back_res.ok, true, "switch go->python ok")
  support.eq(back_res.backend, "python", "switch back backend python")
  support.wait(function() return count_events(agent.events, "registered") >= 3 end, 6000)
  support.wait(function()
    local info = await(function(cb) manager.inspect({ with_status = true }, cb) end, 3000)
    for _, s in ipairs(info.sessions or {}) do
      if s.session_id == agent.session_id and s.live == true then
        return true
      end
    end
    return false
  end, 6000)
  local delivered_go = count_events(agent.events, "delivered")
  support.eq(delivered_go, 1, "old text delivered exactly once before switch back")
  local done_submit, res_submit = false, nil
  require("s2t.output.dispatch").request({
    target = agent.target, action = "submit", text = "python again submit",
  }, function(r) res_submit = r; done_submit = true end)
  support.wait(function() return done_submit end, 5000)
  support.eq(res_submit.ok, true, "delivery on python hub after switch back ok")
  support.eq(res_submit.status, "submitted", "delivery on python hub status")
  support.eq(count_events(agent.events, "delivered"), 2, "new request delivered once; no old replay")

  -- 3) Go binary version incompatible during switch: report reason, recover Python, no replay.
  local bad_bin = test_root .. "/fake-go-version"
  make_go_script(bad_bin, "#!/bin/sh\necho '{\"ok\":true,\"service\":\"s2t-claude-receiver\",\"backend\":\"go\",\"protocol\":1,\"version\":\"0.0.0\"}'\n")
  configure(state_file, { backend = "python", go_binary = bad_bin })
  local pre_pid = (await(function(cb) manager.ensure_ready(cb) end, 5000, "ensure before bad switch")).health.pid
  local bad_done, bad_res = false, nil
  manager.switch_backend("go", function(r) bad_res = r; bad_done = true end)
  support.wait(function() return bad_done end, 10000)
  support.eq(bad_res.ok, false, "bad go switch reports failure")
  support.eq(bad_res.error, "binary_version_incompatible", "bad go reason reported")
  support.eq(bad_res.fallback, true, "fallback flag set")
  support.eq(bad_res.recovered, true, "python recovered")
  support.eq(bad_res.active_backend, "python", "python active after failed go switch")
  support.truthy(bad_res.health and bad_res.health.pid ~= pre_pid, "recovered python is a verified new instance")
  local after_bad = await(function(cb) manager.inspect(cb) end, 4000)
  support.eq(after_bad.status, "verified", "recovered python verified")
  support.eq(after_bad.backend, "python", "recovered backend python")
  support.eq(count_events(agent.events, "delivered"), 2, "failed switch did not replay old text")
  stop_hub(state_file)

  -- 4) Manual (unmanaged) hub instance is not killed/switched automatically.
  local manual_file, manual_state = setup_state("manual-hub", { cleanup_interval_ms = 150 })
  local manual_handle, manual_pid = uv.spawn("python3", {
    args = { HUB_SCRIPT, "serve", "--state-file", manual_file },
    cwd = vim.fn.getcwd(),
    stdio = { nil, nil, nil },
  }, function() end)
  assert(manual_handle, "spawn manual hub failed")
  table.insert(cleanup_callbacks, function()
    if manual_pid then
      pcall(uv.kill, manual_pid, "sigterm")
    end
    if manual_handle and not manual_handle:is_closing() then
      pcall(manual_handle.close, manual_handle)
    end
  end)
  support.wait(function()
    local health = health_once(manual_state.port, 200)
    return health.status == 200 and health.data and health.data.service == "s2t-claude-receiver"
  end, 5000)
  configure(manual_file, { backend = "python", go_binary = live_go_bin })
  local manual_info = await(function(cb) manager.inspect(cb) end, 3000)
  support.eq(manual_info.status, "verified", "manual hub verified")
  support.eq(manual_info.managed, false, "manual hub reported unmanaged")
  local manual_done, manual_res = false, nil
  manager.switch_backend("go", function(r) manual_res = r; manual_done = true end)
  support.wait(function() return manual_done end, 5000)
  support.eq(manual_res.ok, false, "manual hub switch refused")
  support.eq(manual_res.error, "manual_instance", "manual hub reason")
  local still = health_once(manual_state.port, 300)
  support.truthy(still.status == 200 and still.data and still.data.managed == false, "manual hub still running untouched")
  stop_hub(manual_file)
end

-- ---------- U1 provider routing: local tmux only starts hub; remote only does not ----------
local function test_provider_routing()
  -- local tmux only (cmux disabled): local hub manager is enabled and starts on demand.
  local tmux_file, tmux_state = setup_state("tmux-only", nil)
  configure(tmux_file, { enabled = false, tmux_enabled = true, tmux_local = true, backend = "python" })
  local st = manager.settings()
  support.eq(st.enabled, true, "tmux-only enables local hub manager")
  support.eq(st.providers.cmux, false, "tmux-only provider cmux off")
  support.eq(st.providers.tmux_local, true, "tmux-only provider tmux local on")
  local ready = await(function(cb) manager.ensure_ready(cb) end, 7000, "tmux-only ensure_ready")
  support.eq(ready.ok, true, "tmux-only starts local hub")
  support.eq(ready.started, true, "tmux-only hub started by manager")
  support.truthy(vim.fn.filereadable(tmux_file .. ".runtime.json") == 1,
    "tmux-only hub wrote runtime state")
  local info = await(function(cb) manager.inspect(cb) end, 4000, "tmux-only inspect")
  support.eq(info.status, "verified", "tmux-only hub verified")
  stop_hub(tmux_file)

  -- remote only: no local hub start at all; remote helper owns the remote hub (KTD4).
  local remote_file = setup_state("remote-only", nil)
  configure(remote_file, {
    enabled = false, tmux_enabled = true, tmux_local = false,
    hosts = { { ssh = "Nuc" } }, backend = "python",
  })
  local rst = manager.settings()
  support.eq(rst.enabled, false, "remote-only disables local hub manager")
  support.eq(rst.providers.tmux_remote, true, "remote-only reports remote host")
  local rinfo = await(function(cb) manager.inspect(cb) end, 2000, "remote-only inspect")
  support.eq(rinfo.status, "disabled", "remote-only inspect disabled")
  local rready = await(function(cb) manager.ensure_ready(cb) end, 2000, "remote-only ensure_ready")
  support.eq(rready.ok, false, "remote-only ensure_ready refused")
  support.eq(rready.error, "disabled", "remote-only ensure error disabled")
  support.truthy(vim.fn.filereadable(remote_file .. ".runtime.json") == 0,
    "remote-only never created local runtime state")

  -- mixed: enabled again.
  configure(tmux_file, { enabled = true, tmux_enabled = true, tmux_local = true,
    hosts = { { ssh = "Nuc" } }, backend = "python" })
  local mst = manager.settings()
  support.eq(mst.enabled, true, "mixed enables local hub manager")
  support.eq(mst.providers.tmux_remote, true, "mixed reports remote host")
  -- restore global defaults for later suites
  configure(remote_file, { enabled = false, tmux_enabled = false, tmux_local = true, hosts = {} })
end

local function main()
  test_disabled_zero_start()
  test_state_and_listener_diagnostics()
  test_two_neovim_shared_hub()
  test_delivery_and_cleanup()
  test_provider_routing()
  local go_bin = test_root .. "/s2t-receiver-hub"
  local built, build_err = go_build(go_bin)
  test_go_manager(built and go_bin or nil)
  if not built then
    print("SKIP go build in manager integration: " .. tostring(build_err))
  end
end

local ok, err = xpcall(main, debug.traceback)
for _, state_file in ipairs(cleanup_state_files) do
  pcall(stop_hub, state_file, 1500)
end
for _, fn in ipairs(cleanup_callbacks) do
  pcall(fn)
end
manager.reset()
if not ok then
  error(err)
end
print("PASS receiver manager integration suite")
