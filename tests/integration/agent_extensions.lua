local support = dofile("tests/support.lua")
support.configure({ output = { cmux = { enabled = true, dispatch_timeout_ms = 200 } } })

local ae = require("s2t.core.agent_extensions")
local receiver_manager = require("s2t.output.receiver_manager")
local doctor = require("s2t.core.doctor")

local function await(call, timeout)
  local done, result = false, nil
  call(function(res)
    result = res
    done = true
  end)
  support.wait(function() return done end, timeout or 3000)
  return result
end

local function fake_receiver(overrides)
  local base = {
    enabled = true,
    backend = "go",
    state_file = support.root .. "/agent-state.json",
    url = "http://127.0.0.1:39271",
    state_url = "http://127.0.0.1:39271",
    configured = true,
    legacy = false,
    control_token = "CTRL-TOKEN-MUST-NOT-LEAK",
    bootstrap_token = "BOOT-TOKEN-MUST-NOT-LEAK",
    go_binary = "/nonexistent/go-binary",
    python = "python3",
    hub_script = "/nonexistent/hub.py",
  }
  return vim.tbl_extend("force", base, overrides or {})
end

local function mode_of(path)
  local uv = vim.uv or vim.loop
  local st = assert(uv.fs_lstat(path), "missing " .. path)
  return bit.band(st.mode, 511)
end

local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, "p")
-- Default extension dirs stay distinct when no environment override is set.
do
  local saved = vim.env.PI_CODING_AGENT_DIR
  vim.env.PI_CODING_AGENT_DIR = nil
  local pi_s = ae.settings("pi", { receiver = fake_receiver() })
  local omp_s = ae.settings("omp", { receiver = fake_receiver() })
  if saved ~= nil then
    vim.env.PI_CODING_AGENT_DIR = saved
  end
  support.truthy(pi_s.install_dir:find(".pi/agent/extensions/s2t-receiver", 1, true) ~= nil,
    "Pi default extension dir")
  support.truthy(omp_s.install_dir:find(".omp/agent/extensions/s2t-receiver", 1, true) ~= nil,
    "OMP default extension dir")
  support.truthy(pi_s.install_dir ~= omp_s.install_dir, "Pi/OMP default extension dirs differ")
end
support.configure({
  output = {
    cmux = {
      enabled = true,
      dispatch_timeout_ms = 200,
      agent_extensions = {
        pi_dir = tmp .. "/pi-extensions",
        omp_dir = tmp .. "/omp-extensions",
      },
    },
  },
})
local calls = { setup = {}, hub = {} }
local function make_opts(agent, extra)
  local receiver = fake_receiver((extra and extra.receiver) or nil)
  local opts = {
    receiver = receiver,
    extensions_dir = tmp .. "/" .. agent .. "-extensions",
    cli_version = agent == "pi" and "0.73.1" or "19.7.0",
    run_setup_agent = function(settings, action)
      table.insert(calls.setup, { agent = settings.agent, action = action })
      if action == "remove" then
        return { ok = true, removed = true }
      end
      return {
        ok = true,
        agent = settings.agent,
        secret = "AGENT-" .. string.upper(settings.agent) .. "-SECRET-123",
        url = "http://127.0.0.1:39271",
        configured = true,
      }
    end,
    hub_control = function(settings, path, payload, cb)
      table.insert(calls.hub, { agent = settings.agent, path = path, payload = payload })
      if extra and extra.hub_error then
        cb({ error = "hub_control_failed", detail = "boom" })
        return
      end
      if extra and extra.hub_skip then
        cb({ skipped = true, reason = "hub_unavailable" })
        return
      end
      cb({ ok = true, data = payload })
    end,
  }
  if extra then
    for k, v in pairs(extra) do
      if k ~= "receiver" and k ~= "hub_error" and k ~= "hub_skip" then
        opts[k] = v
      end
    end
  end
  return opts
end

-- 1. Install Pi/OMP renders isolated private copy and enables hub.
for _, agent in ipairs({ "pi", "omp" }) do
  calls.setup, calls.hub = {}, {}
  local opts = make_opts(agent)
  local res = await(function(cb) ae.install(agent, opts, cb) end)
  support.truthy(res and res.ok, "install ok for " .. agent)
  support.eq(res.client_version, agent == "pi" and "0.73.1" or "19.7.0", "client version recorded")
  local dir = opts.extensions_dir .. "/s2t-receiver"
  support.eq(vim.fn.isdirectory(dir), 1, "install dir exists")
  support.eq(mode_of(dir), 448, "install dir 0700")
  local index = support.read_file(dir .. "/index.ts")
  local shared = support.read_file(dir .. "/shared.ts")
  support.truthy(index ~= nil and shared ~= nil, "rendered files exist")
  support.eq(mode_of(dir .. "/index.ts"), 384, "index.ts 0600")
  support.eq(mode_of(dir .. "/shared.ts"), 384, "shared.ts 0600")
  support.eq(mode_of(dir .. "/.s2t-install.json"), 384, "marker 0600")
  support.truthy(index:find("http://127.0.0.1:39271", 1, true) ~= nil, "hub url rendered")
  support.truthy(index:find("AGENT-" .. string.upper(agent) .. "-SECRET-123", 1, true) ~= nil,
    "agent secret rendered into its copy")
  support.truthy(index:find("__S2T_", 1, true) == nil, "no placeholders remain")
  support.truthy(index:find("CTRL-TOKEN-MUST-NOT-LEAK", 1, true) == nil,
    "control token not rendered into extension")
  support.truthy(index:find("BOOT-TOKEN-MUST-NOT-LEAK", 1, true) == nil,
    "bootstrap token not rendered into extension")
  support.eq(#calls.setup, 1, "setup-agent called once")
  support.eq(calls.setup[1].action, "ensure", "setup-agent ensures secret without unnecessary rotation")
  support.eq(#calls.hub, 1, "hub enable called once")
  support.eq(calls.hub[1].path, "/control/enable_agent", "hub enable path")
  support.eq(calls.hub[1].payload.agent, agent, "hub enable agent")
  local st = ae.status(agent, opts)
  support.eq(st.installed, true, "status installed")
  support.eq(st.owned, true, "status owned")
  support.eq(st.files_private, true, "status private")
  support.eq(st.client_version, agent == "pi" and "0.73.1" or "19.7.0", "status client version")
  support.truthy(support.read_file(dir .. "/.s2t-install.json"):find("AGENT-", 1, true) == nil,
    "marker contains no secret")

  -- Uninstall revokes/disables the agent, removes files and secret.
  calls.setup, calls.hub = {}, {}
  local un = await(function(cb) ae.uninstall(agent, opts, cb) end)
  support.truthy(un and un.ok, "uninstall ok for " .. agent)
  support.eq(un.removed, true, "uninstall removed flag")
  support.eq(un.secret_removed, true, "uninstall removed secret")
  support.eq(vim.fn.isdirectory(dir), 0, "install dir deleted")
  support.eq(#calls.hub, 1, "hub revoke called once")
  support.eq(calls.hub[1].path, "/control/revoke_agent", "hub revoke path")
  support.eq(calls.hub[1].payload.agent, agent, "hub revoke agent")
  support.eq(calls.hub[1].payload.disable, true, "hub revoke disables agent")
  support.eq(#calls.setup, 1, "remove secret called once")
  support.eq(calls.setup[1].action, "remove", "setup-agent remove action")
  local after = ae.status(agent, opts)
  support.eq(after.installed, false, "status not installed after uninstall")
end

-- 2. Uninstall failure to revoke leaves files present (no false disabled state).
do
  local opts = make_opts("pi")
  await(function(cb) ae.install("pi", opts, cb) end)
  local fail_opts = make_opts("pi", { hub_error = true })
  fail_opts.extensions_dir = opts.extensions_dir
  local res = await(function(cb) ae.uninstall("pi", fail_opts, cb) end)
  support.eq(res.ok, false, "uninstall revoke failure reported")
  support.eq(res.error, "revoke_failed", "uninstall revoke failure code")
  support.eq(vim.fn.isdirectory(opts.extensions_dir .. "/s2t-receiver"), 1,
    "files preserved when revoke fails")
  local clean = await(function(cb) ae.uninstall("pi", opts, cb) end)
  support.truthy(clean.ok, "cleanup uninstall ok")
end

-- 3. Non-owned directory refusal for install and uninstall.
do
  local opts = make_opts("omp", { extensions_dir = tmp .. "/omp-nonowned" })
  vim.fn.mkdir(opts.extensions_dir .. "/s2t-receiver", "p")
  support.write_file(opts.extensions_dir .. "/s2t-receiver/unrelated.txt", "keep\n")
  local res = await(function(cb) ae.install("omp", opts, cb) end)
  support.eq(res.ok, false, "non-owned install refused")
  support.eq(res.error, "refusing_to_overwrite_non_owned_directory", "non-owned install code")
  support.eq(support.read_file(opts.extensions_dir .. "/s2t-receiver/unrelated.txt"), "keep\n",
    "unrelated file preserved")
  local un = await(function(cb) ae.uninstall("omp", opts, cb) end)
  support.eq(un.ok, false, "non-owned uninstall refused")
  support.eq(un.error, "refusing_to_remove_non_owned_directory", "non-owned uninstall code")
  support.eq(support.read_file(opts.extensions_dir .. "/s2t-receiver/unrelated.txt"), "keep\n",
    "non-owned dir preserved on uninstall")
end

-- 4. Python backend and missing CLI are refused without writing anything.
do
  local opts = make_opts("pi", { receiver = { backend = "python" } })
  local res = await(function(cb) ae.install("pi", opts, cb) end)
  support.eq(res.ok, false, "python backend install refused")
  support.eq(res.error, "backend_not_go", "python backend error")
  support.eq(vim.fn.isdirectory(opts.extensions_dir .. "/s2t-receiver"), 0, "no files written for refused backend")

  local missing = make_opts("pi", { cli = "/nonexistent/s2t-pi-cli" })
  missing.cli_version = nil
  missing.run_setup_agent = function() error("should not run setup when CLI missing") end
  local mres = await(function(cb) ae.install("pi", missing, cb) end)
  support.eq(mres.ok, false, "missing CLI refused")
  support.eq(mres.error, "cli_missing", "missing CLI error")
  support.eq(vim.fn.isdirectory(missing.extensions_dir .. "/s2t-receiver"), 0,
    "no files written when CLI missing")
end

-- 5. Hub unavailable still installs files/secret and reports warning; hub skipped.
do
  local opts = make_opts("omp", { hub_skip = true })
  local res = await(function(cb) ae.install("omp", opts, cb) end)
  support.truthy(res.ok, "install ok while hub unavailable")
  support.truthy(res.hub and res.hub.skipped, "hub skipped result retained")
  await(function(cb) ae.uninstall("omp", opts, cb) end)
end

-- 6. Doctor reports multi-agent capability and per-agent install/session state.
do
  local opts = make_opts("pi")
  await(function(cb) ae.install("pi", opts, cb) end)
  local lines = await(function(cb)
    doctor.collect({
      settings = {
        enabled = true,
        compatibility = "strict",
        backend = "go",
        fallback_to_python = true,
        auto_start = true,
        state_file = support.root .. "/doctor-agent-state.json",
        configured = true,
      },
      receiver_inspect = {
        status = "verified",
        reason = "ok",
        next_step = "可发送请求",
        capabilities = { "signed_auth", "long_poll", "drain", "challenge", "multi_agent_v1" },
        health = {
          backend = "go", protocol = 2, version = "2.0.0", pid = 42, port = 39271,
          managed = true, draining = false,
          capabilities = { "signed_auth", "long_poll", "drain", "challenge", "multi_agent_v1" },
        },
        sessions = {
          { agent = "pi", surface_id = "surf-pi-12345678", session_id = "sess-pi-1",
            live = true, waiting = true, actions = { "fill", "submit" }, last_poll_age_ms = 5 },
          { agent = "pi", surface_id = "surf-pi-87654321", session_id = "sess-pi-2",
            live = true, waiting = false, actions = {}, capability_reason = "extension_version_unverified",
            last_poll_age_ms = 10 },
        },
      },
    }, cb)
  end)
  local joined = table.concat(lines or {}, "\n")
  support.truthy(joined:find("多端接收能力: 已启用", 1, true) ~= nil, "doctor shows multi-agent enabled")
  support.truthy(joined:find("Pi 接收扩展: 已安装 client=0.73.1", 1, true) ~= nil,
    "doctor shows Pi extension installed")
  support.truthy(joined:find("Pi Hub 会话: 2", 1, true) ~= nil, "doctor shows Pi hub session count")
  support.truthy(joined:find("1 个会话无可用动作", 1, true) ~= nil, "doctor notes session without actions")
  support.truthy(joined:find("原因=extension_version_unverified", 1, true) ~= nil,
    "doctor shows blocked session reason")
  support.truthy(joined:find("动作 fill,submit", 1, true) ~= nil, "doctor shows Pi actions")
  support.truthy(joined:find("OMP 接收扩展: 未安装", 1, true) ~= nil, "doctor shows OMP not installed")
  support.truthy(joined:find("CTRL-TOKEN-MUST-NOT-LEAK", 1, true) == nil, "doctor leaks no control token")
  support.truthy(joined:find("BOOT-TOKEN-MUST-NOT-LEAK", 1, true) == nil, "doctor leaks no bootstrap token")
  support.truthy(joined:find("AGENT-PI-SECRET-123", 1, true) == nil, "doctor leaks no agent secret")
  -- Old/Python-like hub capability list shows multi-agent disabled.
  local lines2 = await(function(cb)
    doctor.collect({
      settings = {
        enabled = true, compatibility = "strict", backend = "python",
        fallback_to_python = true, auto_start = true, state_file = support.root .. "/doctor-agent-state.json",
        configured = true,
      },
      receiver_inspect = {
        status = "verified", reason = "ok", next_step = "可发送请求",
        capabilities = { "signed_auth", "long_poll", "drain", "challenge" },
        health = { backend = "python", protocol = 2, version = "2.0.0", pid = 42, port = 39271,
          managed = true, draining = false, capabilities = { "signed_auth", "long_poll", "drain", "challenge" } },
        sessions = {},
      },
    }, cb)
  end)
  support.truthy(table.concat(lines2 or {}, "\n"):find("多端接收能力: 未启用", 1, true) ~= nil,
    "doctor shows multi-agent disabled for Python/old hub")
  await(function(cb) ae.uninstall("pi", opts, cb) end)
end

-- 7. Explicit uninstall still removes/revokes when local cmux integration is disabled.
do
  support.configure({
    output = {
      cmux = {
        enabled = false,
        dispatch_timeout_ms = 200,
        agent_extensions = {
          pi_dir = tmp .. "/pi-extensions",
          omp_dir = tmp .. "/omp-extensions",
        },
      },
    },
  })
  local opts = make_opts("omp")
  local install = await(function(cb) ae.install("omp", opts, cb) end)
  support.truthy(install.ok, "install ok while disabled before uninstall")
  local revoke_calls = {}
  opts.hub_control = function(settings, path, payload, cb)
    table.insert(revoke_calls, { path = path, payload = payload })
    cb({ ok = true, data = { ok = true } })
  end
  local un = await(function(cb) ae.uninstall("omp", opts, cb) end)
  support.truthy(un.ok and un.removed, "disabled uninstall ok")
  support.eq(#revoke_calls, 1, "disabled uninstall still calls hub revoke")
  support.eq(revoke_calls[1].path, "/control/revoke_agent", "disabled uninstall revoke path")
  support.eq(revoke_calls[1].payload.agent, "omp", "disabled uninstall revoke agent")
  support.eq(revoke_calls[1].payload.disable, true, "disabled uninstall disables agent")
  support.eq(vim.fn.isdirectory(opts.extensions_dir .. "/s2t-receiver"), 0,
    "disabled uninstall removes files")
end

-- 9. Unconfirmed revoke transport errors fail uninstall and preserve files.
do
  local opts = make_opts("omp")
  local install = await(function(cb) ae.install("omp", opts, cb) end)
  support.truthy(install.ok, "install ok before unconfirmed revoke")
  local http = require("s2t.output.receiver_http")
  local orig_signed = http.signed_request
  local opts_no_fake = make_opts("omp")
  opts_no_fake.hub_control = nil
  http.signed_request = function(_req, cb)
    cb({ transport_error = "read_failed" })
  end
  local unconfirmed = await(function(cb) ae.uninstall("omp", opts_no_fake, cb) end)
  support.eq(unconfirmed.ok, false, "unconfirmed revoke fails uninstall")
  support.eq(unconfirmed.error, "revoke_failed", "unconfirmed revoke error")
  support.eq(vim.fn.isdirectory(opts.extensions_dir .. "/s2t-receiver"), 1,
    "unconfirmed revoke preserves files")
  http.signed_request = function(_req, cb)
    cb({ transport_error = "connect_failed" })
  end
  local unavailable = await(function(cb) ae.uninstall("omp", opts_no_fake, cb) end)
  http.signed_request = orig_signed
  support.truthy(unavailable.ok and unavailable.removed, "connect_failed allows offline removal")
end

-- 10. Auto refresh updates an owned stale extension copy, then reports up_to_date.
do
  local opts = make_opts("omp")
  local install = await(function(cb) ae.install("omp", opts, cb) end)
  support.truthy(install and install.ok, "install ok before auto refresh")
  local marker_path = opts.extensions_dir .. "/s2t-receiver/.s2t-install.json"
  local marker = vim.json.decode(support.read_file(marker_path))
  marker.template_version = "1.0.0"
  support.write_file(marker_path, vim.json.encode(marker) .. "\n")
  local stale = ae.status("omp", opts)
  support.eq(stale.needs_update, true, "stale marker detected")
  support.eq(stale.update_reason, "template_version_stale", "stale reason")
  local astale = ae.status("pi", make_opts("pi"))
  support.truthy(astale.installed == false, "non-installed agent skipped")
  calls.setup, calls.hub = {}, {}
  local refresh_opts = make_opts("omp")
  refresh_opts.extensions_dir = nil
  refresh_opts.agents = { "omp", "pi" }
  local refreshed = await(function(cb) ae.auto_refresh(refresh_opts, cb) end, 5000)
  support.eq(#refreshed.updated, 1, "one extension auto refreshed")
  support.eq(refreshed.updated[1].agent, "omp", "auto refreshed agent")
  support.eq(#calls.hub, 1, "auto refresh enabled hub once")
  local fresh = ae.status("omp", opts)
  support.eq(fresh.needs_update, false, "extension current after auto refresh")
  local noop = await(function(cb) ae.auto_refresh(refresh_opts, cb) end, 3000)
  support.eq(#noop.updated, 0, "up-to-date extension not rewritten")
  local saw_pi = false
  for _, item in ipairs(noop.results) do
    if item.agent == "pi" and item.skipped and item.reason == "not_installed" then
      saw_pi = true
    end
  end
  support.truthy(saw_pi, "missing extension is not auto installed")
  await(function(cb) ae.uninstall("omp", opts, cb) end)
end

-- 11. Shared PI_CODING_AGENT_DIR requires explicit distinct extension dirs.
do
  local cfg = require("s2t.config").get()
  local ext = cfg.output.cmux.agent_extensions
  local saved_pi, saved_omp = ext.pi_dir, ext.omp_dir
  local saved_env = vim.env.PI_CODING_AGENT_DIR
  ext.pi_dir, ext.omp_dir = nil, nil
  vim.env.PI_CODING_AGENT_DIR = tmp .. "/shared-agent-dir"
  local opts = { receiver = fake_receiver(), cli_version = "0.73.1" }
  local res = await(function(cb) ae.install("pi", opts, cb) end)
  support.eq(res.ok, false, "shared env dir install refused without explicit dirs")
  support.eq(res.error, "shared_agent_dir_requires_config", "shared env dir error code")
  support.eq(vim.fn.isdirectory(tmp .. "/shared-agent-dir/extensions/s2t-receiver"), 0,
    "shared env refusal writes no files")
  ext.pi_dir, ext.omp_dir = saved_pi, saved_omp
  if saved_env ~= nil then
    vim.env.PI_CODING_AGENT_DIR = saved_env
  else
    vim.env.PI_CODING_AGENT_DIR = nil
  end
end

-- 12. Uninstalling one agent revokes only that agent and leaves the other usable.
do
  local pi_opts = make_opts("pi")
  local omp_opts = make_opts("omp")
  local pi_install = await(function(cb) ae.install("pi", pi_opts, cb) end)
  local omp_install = await(function(cb) ae.install("omp", omp_opts, cb) end)
  support.truthy(pi_install.ok and omp_install.ok, "both agents installed before single-side uninstall")
  calls.setup, calls.hub = {}, {}
  local pi_un = await(function(cb) ae.uninstall("pi", pi_opts, cb) end)
  support.truthy(pi_un.ok and pi_un.removed, "pi uninstall ok")
  support.eq(vim.fn.isdirectory(pi_opts.extensions_dir .. "/s2t-receiver"), 0,
    "pi extension directory removed")
  support.eq(#calls.hub, 1, "only one revoke call for single-side uninstall")
  support.eq(calls.hub[1].payload.agent, "pi", "revoke targeted pi only")
  support.eq(#calls.setup, 1, "only pi secret removal invoked")
  support.eq(calls.setup[1].agent, "pi", "secret removal targeted pi only")
  local pi_st = ae.status("pi", pi_opts)
  support.eq(pi_st.installed, false, "pi no longer installed")
  local omp_st = ae.status("omp", omp_opts)
  support.eq(omp_st.installed, true, "omp extension remains installed")
  support.eq(omp_st.owned, true, "omp extension remains owned")
  support.eq(omp_st.files_private, true, "omp extension permissions unchanged")
  support.truthy(support.read_file(omp_opts.extensions_dir .. "/s2t-receiver/index.ts")
    :find("AGENT-OMP-SECRET-123", 1, true) ~= nil, "omp extension copy unchanged and usable")
  await(function(cb) ae.uninstall("omp", omp_opts, cb) end)
end

vim.fn.delete(tmp, "rf")
print("PASS agent extensions install/doctor suite")
